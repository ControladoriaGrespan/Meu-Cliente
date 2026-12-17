-- Previsão de Vendas: escolha da base (último pedido, média dos 2 últimos ou média dos 3 últimos).
-- Só leitura: não grava nada. Respeita o acesso (RLS) de quem consulta.
-- A versão de 2 parâmetros continua existindo e responde com a média de 3, como antes.
begin;

create or replace function public.mc_previsao_vendas(p_dia integer, p_ate date, p_pedidos integer)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $fn$
declare v_res jsonb;
begin
  if coalesce(public.meu_papel(),'') not in ('admin','adm_vendas','gestao_adm_vendas') then
    raise exception 'Acesso restrito à Administração de Vendas.';
  end if;
  if p_pedidos is null or p_pedidos not between 1 and 3 then
    raise exception 'Escolha o último pedido, a média dos 2 últimos ou a média dos 3 últimos.';
  end if;
  with rc as materialized (
    select cr.cliente_id, r.dia_semana dia, string_agg(distinct r.nome, ' / ' order by r.nome) rota
    from cliente_rotas cr join rotas r on r.id = cr.rota_id and r.ativo
    group by 1, 2
  ), alvo as materialized (
    select c.id, c.codigo_totvs, c.loja_totvs, c.razao_social, rc.rota
    from rc join clientes c on c.id = rc.cliente_id
    where rc.dia = p_dia and c.ativo is not false and public.mc_cliente_liberado(c)
  ), dias as materialized (
    select cliente_id, array_agg(dia) dias from rc where cliente_id in (select id from alvo) group by 1
  ), base as materialized (
    select p.id, p.cliente_id, p.data_pedido, p.origem, p.created_at, d.dias, rp.dia_semana dia_rota,
      extract(isodow from p.data_pedido)::int dow
    from pedidos p join dias d on d.cliente_id = p.cliente_id
    left join rotas rp on rp.id = p.rota_id
    where p.data_pedido <= p_ate
      and exists (select 1 from pedido_itens i where i.pedido_id = p.id and i.quantidade > 0
        and coalesce(i.tipo_item,'venda') <> 'bonificacao' and coalesce(i.codigo_operacao,'01') = '01')
  ), com_dia as materialized (
    -- Dia de rota do pedido: o da rota gravada; sem rota, o dia útil seguinte ao pedido, depois o próprio dia.
    select b.*, coalesce(b.dia_rota,
      min(b.dia_rota) over (partition by b.cliente_id, b.data_pedido),
      case when (case when b.dow >= 5 then 1 else b.dow + 1 end) = any(b.dias) then (case when b.dow >= 5 then 1 else b.dow + 1 end)
           when b.dow = any(b.dias) then b.dow
           when cardinality(b.dias) = 1 then b.dias[1] end) dia
    from base b
  ), unicos as materialized (
    -- O mesmo pedido pode existir duas vezes (lançado aqui e importado do Protheus): conta uma só, a do Protheus.
    select distinct on (cliente_id, data_pedido) id, cliente_id, data_pedido
    from com_dia where dia = p_dia
    order by cliente_id, data_pedido, (origem = 'totvs') desc, created_at desc
  ), ult as materialized (
    select * from (select u.*, row_number() over (partition by cliente_id order by data_pedido desc) n from unicos u) x where n <= p_pedidos
  ), itens as materialized (
    select u.cliente_id, i.produto_id, sum(i.quantidade) total, count(distinct u.id) em_pedidos
    from ult u join pedido_itens i on i.pedido_id = u.id and i.quantidade > 0
      and coalesce(i.tipo_item,'venda') <> 'bonificacao' and coalesce(i.codigo_operacao,'01') = '01'
    group by 1, 2
  ), tes as materialized (
    -- A TES depende do cliente e do grupo tributário do produto: consulta a regra oficial uma vez por grupo.
    select g.cliente_id, g.grupo, public.resolver_tes_inteligente(g.cliente_id, g.produto_id, '01') tes
    from (select distinct on (it.cliente_id, trim(coalesce(p.grupo_tributario_tes,'')))
            it.cliente_id, trim(coalesce(p.grupo_tributario_tes,'')) grupo, it.produto_id
          from itens it join produtos p on p.id = it.produto_id
          order by it.cliente_id, trim(coalesce(p.grupo_tributario_tes,'')), it.produto_id) g
  ), resumo as materialized (
    select cliente_id, count(*) n, jsonb_agg(data_pedido order by data_pedido desc) datas from ult group by 1
  ), sugestao as materialized (
    select it.cliente_id, jsonb_agg(jsonb_build_object(
      'codigo', p.codigo, 'descricao', p.descricao, 'peso_kg', p.peso_kg,
      'qtd', greatest(1, round(it.total / r.n)), 'em_pedidos', it.em_pedidos,
      'bloqueado', (p.ativo is false),
      'tes', t.tes
    ) order by p.codigo) itens
    from itens it join resumo r on r.cliente_id = it.cliente_id join produtos p on p.id = it.produto_id
      join tes t on t.cliente_id = it.cliente_id and t.grupo = trim(coalesce(p.grupo_tributario_tes,''))
    group by 1
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'cliente_id', a.id, 'codigo', a.codigo_totvs, 'loja', a.loja_totvs, 'razao_social', a.razao_social, 'rota', a.rota,
    'n', coalesce(r.n, 0), 'datas', coalesce(r.datas, '[]'::jsonb), 'itens', coalesce(s.itens, '[]'::jsonb)
  ) order by a.rota, a.razao_social), '[]'::jsonb) into v_res
  from alvo a left join resumo r on r.cliente_id = a.id left join sugestao s on s.cliente_id = a.id;
  return v_res;
end;
$fn$;

-- Telas abertas antes desta versão continuam com a média dos últimos 3 pedidos.
create or replace function public.mc_previsao_vendas(p_dia integer, p_ate date default current_date)
returns jsonb
language sql
stable
security invoker
set search_path = public
as $fn$
  select public.mc_previsao_vendas(p_dia, p_ate, 3);
$fn$;

revoke all on function public.mc_previsao_vendas(integer, date, integer) from public, anon;
grant execute on function public.mc_previsao_vendas(integer, date, integer) to authenticated;
revoke all on function public.mc_previsao_vendas(integer, date) from public, anon;
grant execute on function public.mc_previsao_vendas(integer, date) to authenticated;

notify pgrst,'reload schema';
commit;
