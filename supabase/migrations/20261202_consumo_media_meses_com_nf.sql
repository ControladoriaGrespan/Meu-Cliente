-- Meu Cliente — Grespan
-- Indicador "Consumo líquido/mês" das solicitações.
--
-- Antes: venda e bonificação eram divididas por TODOS os meses de NF importados (ex.: 10),
-- mesmo para cliente que começou a comprar há 2 ou 3 meses, o que derrubava a média.
--
-- Agora: o divisor é a quantidade de meses em que o PRÓPRIO cliente teve NF emitida
-- (venda ou bonificação) dentro dos meses importados. A coluna "meses" passa a trazer esse
-- divisor e a nova coluna "meses_importados" traz a cobertura total, para a legenda da tela.
-- Preço kg francês e total bonificado não mudam.
--
-- Idempotente. Não altera dados. Mantém as permissões da função.

begin;

drop function if exists public.mc_resumo_consumo_solicitacoes(uuid[]);

create function public.mc_resumo_consumo_solicitacoes(p_clientes uuid[])
returns table (
  cliente_id uuid, meses integer, vendas_rs numeric, vendas_kg numeric,
  bonificacoes_rs numeric, bonificacoes_kg numeric, total_bonificado_rs numeric, preco_kg_frances numeric,
  itens_sem_peso bigint, preco_kg_frances_origem text, meses_importados integer
)
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
begin
  if p_clientes is null or cardinality(p_clientes) not between 1 and 100 then
    raise exception 'Informe de 1 a 100 clientes';
  end if;
  return query
  with cobertura as (
    select count(*)::integer as meses from public.vt_faturamento_publicado
  ), clientes_alvo as (
    select distinct cli.id, cli.cnpj_cpf
    from unnest(p_clientes) x(id)
    join public.clientes cli on cli.id = x.id
    where public.mc_indicadores_cliente_autorizado(cli.id)
  ), agregados as (
    select f.cliente_id,
      coalesce(sum(f.valor_documento) filter (where f.tipo = 'venda'), 0) as venda,
      coalesce(sum(f.valor_documento) filter (where f.tipo = 'bonificacao'), 0) as bonificacao,
      coalesce(sum(f.kg) filter (where f.tipo = 'venda'), 0) as kg_venda,
      coalesce(sum(f.kg) filter (where f.tipo = 'bonificacao'), 0) as kg_bonificacao,
      count(*) filter (where f.kg is null) as sem_peso,
      count(distinct f.mes)::integer as meses_cli
    from public.vt_faturamento_mensal f
    join public.vt_faturamento_publicado p using (mes, carga_id)
    where f.cliente_id in (select id from clientes_alvo)
    group by f.cliente_id
  )
  select c.id, coalesce(a.meses_cli, 0),
    case when a.meses_cli > 0 then round(coalesce(a.venda, 0) / a.meses_cli, 2) end,
    case when a.meses_cli > 0 and coalesce(a.sem_peso, 0) = 0 then round((coalesce(a.kg_venda, 0)) / a.meses_cli, 3) end,
    case when a.meses_cli > 0 then round(coalesce(a.bonificacao, 0) / a.meses_cli, 2) end,
    case when a.meses_cli > 0 and coalesce(a.sem_peso, 0) = 0 then round(coalesce(a.kg_bonificacao, 0) / a.meses_cli, 3) end,
    coalesce(a.bonificacao, 0),
    coalesce(round(tab.preco_pacote / 8.0, 2), nf.preco_kg, outros.preco_kg),
    coalesce(a.sem_peso, 0),
    case when tab.preco_pacote is not null then 'tabela'
         when nf.preco_kg is not null then 'nf_10000122'
         when outros.preco_kg is not null then 'nf_outros' end,
    cb.meses
  from clientes_alvo c
  join public.clientes cliente on cliente.id = c.id
  cross join cobertura cb
  left join agregados a on a.cliente_id = c.id
  left join lateral (
    select tpi.preco_unitario as preco_pacote
    from public.tabela_preco_itens tpi
    join public.produtos produto on produto.id = tpi.produto_id
    where tpi.tabela_id = cliente.tabela_preco_id
      and produto.codigo::text = '10000122'
      and tpi.preco_unitario > 0
    limit 1
  ) tab on true
  left join lateral (
    select case when count(*) > 0 and count(*) filter (where fat.kg is null) = 0
      and sum(fat.kg) > 0
      then round(sum(fat.valor_documento) / sum(fat.kg), 2) end as preco_kg
    from public.vt_faturamento_mensal fat
    join public.vt_faturamento_publicado pub using (mes, carga_id)
    join public.produtos produto on produto.id = fat.produto_id
    where fat.cliente_id = c.id
      and fat.tipo = 'venda'
      and produto.codigo::text = '10000122'
  ) nf on true
  left join lateral (
    -- Demais SKUs de massa de pão francês (sem amostra, cevadinha e fibras).
    select case when count(*) > 0 and count(*) filter (where fat.kg is null) = 0
      and sum(fat.kg) > 0
      then round(sum(fat.valor_documento) / sum(fat.kg), 2) end as preco_kg
    from public.vt_faturamento_mensal fat
    join public.vt_faturamento_publicado pub using (mes, carga_id)
    join public.produtos produto on produto.id = fat.produto_id
    where fat.cliente_id = c.id
      and fat.tipo = 'venda'
      and produto.codigo::text <> '10000122'
      and produto.descricao ilike '%PAO FRANCES%'
      and produto.descricao not ilike '%AMOSTRA%'
      and produto.descricao not ilike '%CEVADINHA%'
      and produto.descricao not ilike '%FIBRAS%'
  ) outros on true;
end $fn$;

revoke all on function public.mc_resumo_consumo_solicitacoes(uuid[]) from public, anon;
grant execute on function public.mc_resumo_consumo_solicitacoes(uuid[]) to authenticated, service_role;

notify pgrst, 'reload schema';

commit;
