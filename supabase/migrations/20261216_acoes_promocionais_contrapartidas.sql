-- Ação Promocional — conclusão do recurso.
--  * Contrapartidas: Aumento de Volume, Rebaixo de Preço e Ação da Concorrência.
--  * Estoque inicial/final do cliente, giro médio, concorrente e preço do concorrente.
--  * Situação da campanha (Em aprovação, Aprovada, Iniciada, Em Execução, Concluída) e
--    efetividade calculadas na listagem, para a tela, o relatório e os dashboards.
-- Idempotente; preserva os dados. Continua liberada só para o Administrador.

alter table public.acoes_promocionais
  add column if not exists estoque_inicial numeric,
  add column if not exists giro_medio numeric,          -- giro médio mensal do produto no cliente
  add column if not exists concorrente text,
  add column if not exists preco_concorrente numeric,
  add column if not exists estoque_final numeric,
  add column if not exists estoque_final_em timestamptz,
  add column if not exists estoque_final_por uuid;

alter table public.acoes_promocionais drop constraint if exists acoes_promocionais_contrapartida_check;
alter table public.acoes_promocionais add constraint acoes_promocionais_contrapartida_check
  check (contrapartida in ('aumento_volume', 'rebaixo_preco', 'acao_concorrencia'));
alter table public.acoes_promocionais drop constraint if exists acoes_promocionais_dados_contrapartida_check;
alter table public.acoes_promocionais add constraint acoes_promocionais_dados_contrapartida_check
  check ((contrapartida <> 'rebaixo_preco' or (estoque_inicial >= 0 and giro_medio > 0))
     and (contrapartida <> 'acao_concorrencia' or (estoque_inicial >= 0 and preco_concorrente > 0 and concorrente is not null and concorrente = upper(concorrente)))
     and (estoque_final is null or estoque_final >= 0));

create or replace function public.mc_acao_promocional_contexto(p_cliente uuid, p_produto uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  c public.clientes%rowtype;
  p public.produtos%rowtype;
  v_preco numeric;
  v_tabela text;
  v_meses date[];
  v_total numeric;
begin
  if not public.mc_acao_promocional_liberada() then
    raise exception 'Ação Promocional liberada somente para o Administrador.' using errcode = '42501';
  end if;
  select * into c from public.clientes where id = p_cliente;
  if not found then raise exception 'Cliente não localizado.'; end if;
  select * into p from public.produtos where id = p_produto;
  if not found then raise exception 'Produto não localizado.'; end if;

  select t.codigo, i.preco_unitario into v_tabela, v_preco
  from public.tabelas_preco t
  left join public.tabela_preco_itens i on i.tabela_id = t.id and i.produto_id = p.id
  where t.id = c.tabela_preco_id;

  select coalesce(array_agg(m.mes order by m.mes desc), '{}') into v_meses
  from (select distinct mes from public.vt_faturamento_publicado order by mes desc limit 3) m;

  select coalesce(sum(f.quantidade), 0) into v_total
  from public.vt_faturamento_mensal f
  join public.vt_faturamento_publicado pub using (mes, carga_id)
  where f.cliente_id = c.id and f.produto_id = p.id and f.tipo = 'venda' and f.mes = any (v_meses);

  return jsonb_build_object(
    'tabela_preco', v_tabela,
    'preco_tabela', case when v_preco > 0 then v_preco end,
    'unidade', p.unidade,
    'volume_meses_base', cardinality(v_meses),
    'volume_mes_referencia', v_meses[1],
    'volume_mes_inicial', v_meses[cardinality(v_meses)],
    'volume_atual_mes', case when cardinality(v_meses) > 0 then round(v_total / cardinality(v_meses), 3) end,
    -- Venda do produto em cada um dos meses da média (do mais antigo para o mais recente).
    'volume_meses', (select coalesce(jsonb_agg(jsonb_build_object('mes', m.mes, 'quantidade',
                        (select coalesce(sum(f.quantidade), 0)
                         from public.vt_faturamento_mensal f
                         join public.vt_faturamento_publicado pub using (mes, carga_id)
                         where f.cliente_id = c.id and f.produto_id = p.id and f.tipo = 'venda' and f.mes = m.mes))
                       order by m.mes), '[]'::jsonb)
                     from unnest(v_meses) as m(mes)),
    'acoes', (select coalesce(jsonb_agg(jsonb_build_object('codigo', a.codigo, 'status', a.status,
                 'data_inicio', a.data_inicio, 'data_fim', a.data_fim, 'preco_promocional', a.preco_promocional)
                 order by a.data_inicio desc), '[]'::jsonb)
              from public.acoes_promocionais a
              where a.cliente_id = c.id and a.produto_id = p.id and a.status in ('em_aprovacao', 'aprovada')));
end
$fn$;

create or replace function public.mc_criar_acao_promocional(p_dados jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_uid uuid := auth.uid();
  v_papel text;
  v_cliente uuid := nullif(p_dados->>'cliente_id', '')::uuid;
  v_produto uuid := nullif(p_dados->>'produto_id', '')::uuid;
  v_preco numeric := nullif(p_dados->>'preco_promocional', '')::numeric;
  v_inicio date := nullif(p_dados->>'data_inicio', '')::date;
  v_fim date := nullif(p_dados->>'data_fim', '')::date;
  v_contra text := nullif(btrim(coalesce(p_dados->>'contrapartida', '')), '');
  v_esperado numeric := nullif(p_dados->>'volume_esperado', '')::numeric;
  v_estoque numeric := nullif(p_dados->>'estoque_inicial', '')::numeric;
  v_giro numeric := nullif(p_dados->>'giro_medio', '')::numeric;
  v_concorrente text := nullif(upper(btrim(coalesce(p_dados->>'concorrente', ''))), '');
  v_preco_conc numeric := nullif(p_dados->>'preco_concorrente', '')::numeric;
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  c public.clientes%rowtype;
  p public.produtos%rowtype;
  v_ctx jsonb;
  v_tabela numeric;
  v_sup uuid; v_coord uuid;
  v_conflito text;
  n public.acoes_promocionais%rowtype;
  v_etapas text[] := array['supervisor', 'coordenador', 'gestao_adm_vendas', 'diretoria'];
  v_ini integer; v_i integer; v_ord integer := 0; v_res uuid;
begin
  if not public.mc_acao_promocional_liberada() then
    raise exception 'Ação Promocional liberada somente para o Administrador.' using errcode = '42501';
  end if;
  select u.papel::text into v_papel from public.usuarios u where u.id = v_uid;

  if v_cliente is null then raise exception 'Selecione o cliente.'; end if;
  if v_produto is null then raise exception 'Selecione o produto.'; end if;
  select * into c from public.clientes where id = v_cliente;
  if not found then raise exception 'Cliente não localizado.'; end if;
  if c.ativo is false then raise exception 'Este cliente está inativo.'; end if;
  select * into p from public.produtos where id = v_produto;
  if not found then raise exception 'Produto não localizado.'; end if;
  if p.ativo is false then raise exception 'Este produto está inativo.'; end if;

  v_ctx := public.mc_acao_promocional_contexto(v_cliente, v_produto);
  v_tabela := (v_ctx->>'preco_tabela')::numeric;
  if v_tabela is null then
    raise exception 'O produto não tem preço na tabela de preço do cliente. Ajuste a tabela antes de solicitar a ação.';
  end if;
  if v_preco is null or v_preco <= 0 then raise exception 'Informe o preço promocional.'; end if;
  if v_preco >= v_tabela then
    raise exception 'O preço promocional deve ser menor que o preço de tabela do cliente.';
  end if;
  if v_inicio is null or v_fim is null then raise exception 'Informe o início e o fim da ação.'; end if;
  if v_fim < v_inicio then raise exception 'A data final não pode ser anterior à inicial.'; end if;
  if v_fim < v_hoje then raise exception 'O período da ação já terminou.'; end if;
  if v_contra is null then raise exception 'Selecione a contrapartida.'; end if;
  if v_contra = 'aumento_volume' then
    if v_esperado is null or v_esperado <= 0 then
      raise exception 'Informe o volume proposto de vendas no período.';
    end if;
    v_estoque := null; v_giro := null; v_concorrente := null; v_preco_conc := null;
  elsif v_contra = 'rebaixo_preco' then
    if v_estoque is null or v_estoque < 0 then
      raise exception 'Informe o estoque do produto no cliente (zero, se não houver).';
    end if;
    if v_giro is null or v_giro <= 0 then
      raise exception 'Informe o giro médio mensal do produto no cliente.';
    end if;
    v_esperado := null; v_concorrente := null; v_preco_conc := null;
  elsif v_contra = 'acao_concorrencia' then
    if v_concorrente is null then raise exception 'Informe o concorrente.'; end if;
    if v_preco_conc is null or v_preco_conc <= 0 then
      raise exception 'Informe o preço que o concorrente está oferecendo.';
    end if;
    if v_estoque is null or v_estoque < 0 then
      raise exception 'Informe o estoque inicial do produto no cliente (zero, se não houver).';
    end if;
    v_esperado := null; v_giro := null;
  else
    raise exception 'Contrapartida inválida.';
  end if;

  -- Serializa por cliente/produto para duas ações não se sobreporem.
  perform pg_advisory_xact_lock(hashtextextended('acao_promocional:' || v_cliente::text || ':' || v_produto::text, 0));
  select a.codigo into v_conflito
  from public.acoes_promocionais a
  where a.cliente_id = v_cliente and a.produto_id = v_produto
    and a.status in ('em_aprovacao', 'aprovada')
    and a.data_inicio <= v_fim and a.data_fim >= v_inicio
  limit 1;
  if v_conflito is not null then
    raise exception 'Já existe a ação % para este cliente e produto em período que se sobrepõe.', v_conflito;
  end if;

  -- Hierarquia: a do vendedor do cliente; na falta, a de quem solicita.
  select u.supervisor_id, u.coordenador_id into v_sup, v_coord from public.usuarios u where u.id = c.vendedor_id;
  if v_sup is null and v_papel in ('vendedor') then
    select u.supervisor_id into v_sup from public.usuarios u where u.id = v_uid;
  end if;
  if v_papel = 'supervisor' then v_sup := v_uid; end if;
  if v_coord is null and v_sup is not null then
    select u.coordenador_id into v_coord from public.usuarios u where u.id = v_sup;
  end if;
  if v_papel = 'coordenador' then v_coord := v_uid; end if;

  -- Quem solicita já se manifestou: a fila começa na etapa seguinte à dele.
  v_ini := case v_papel when 'supervisor' then 2 when 'coordenador' then 3 else 1 end;
  if v_ini <= 1 and v_sup is null then
    raise exception 'Não foi possível identificar o Supervisor deste cliente (cliente sem vendedor vinculado ou vendedor sem Supervisor).';
  end if;
  if v_ini <= 2 and v_coord is null then
    raise exception 'Não foi possível identificar o Coordenador deste cliente.';
  end if;

  insert into public.acoes_promocionais (codigo, cliente_id, produto_id, solicitante_id, tabela_preco_id,
    preco_tabela, preco_promocional, data_inicio, data_fim, contrapartida, unidade,
    volume_atual_mes, volume_meses_base, volume_mes_referencia, volume_esperado, observacoes,
    estoque_inicial, giro_medio, concorrente, preco_concorrente)
  values ('ACP-' || lpad(nextval('public.seq_codigo_acao_promocional')::text, 6, '0'),
    v_cliente, v_produto, v_uid, c.tabela_preco_id,
    v_tabela, round(v_preco, 2), v_inicio, v_fim, v_contra, p.unidade,
    (v_ctx->>'volume_atual_mes')::numeric, (v_ctx->>'volume_meses_base')::integer,
    (v_ctx->>'volume_mes_referencia')::date, v_esperado,
    nullif(btrim(coalesce(p_dados->>'observacoes', '')), ''),
    v_estoque, v_giro, left(v_concorrente, 120), round(v_preco_conc, 2))
  returning * into n;

  for v_i in v_ini..array_length(v_etapas, 1) loop
    v_ord := v_ord + 1;
    v_res := case v_etapas[v_i] when 'supervisor' then v_sup when 'coordenador' then v_coord end;
    insert into public.acao_promocional_aprovacoes (acao_id, etapa, ordem, responsavel_id, status)
    values (n.id, v_etapas[v_i], v_ord, v_res, case when v_ord = 1 then 'pendente' else 'aguardando' end);
  end loop;

  return jsonb_build_object('id', n.id, 'codigo', n.codigo,
    'proxima_etapa', v_etapas[v_ini], 'responsavel_id', case v_etapas[v_ini] when 'supervisor' then v_sup when 'coordenador' then v_coord end);
end
$fn$;

-- Estoque final do produto no cliente, informado a partir do último dia da ação.
create or replace function public.mc_informar_estoque_final_acao_promocional(p_acao uuid, p_estoque numeric)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  a public.acoes_promocionais%rowtype;
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not public.mc_acao_promocional_liberada() then
    raise exception 'Ação Promocional liberada somente para o Administrador.' using errcode = '42501';
  end if;
  if p_estoque is null or p_estoque < 0 then raise exception 'Informe o estoque final (zero, se não houver).'; end if;
  select * into a from public.acoes_promocionais where id = p_acao for update;
  if not found then raise exception 'Ação não localizada.'; end if;
  if a.status <> 'aprovada' then raise exception 'O estoque final só é informado em ação aprovada.'; end if;
  if a.contrapartida not in ('rebaixo_preco', 'acao_concorrencia') then
    raise exception 'Esta contrapartida não pede estoque final.';
  end if;
  if v_hoje < a.data_fim then
    raise exception 'O estoque final é informado a partir do último dia da ação (%).', to_char(a.data_fim, 'DD/MM/YYYY');
  end if;
  update public.acoes_promocionais
     set estoque_final = p_estoque, estoque_final_em = now(), estoque_final_por = auth.uid()
   where id = a.id;
  return jsonb_build_object('id', a.id, 'estoque_final', p_estoque);
end
$fn$;

create or replace function public.mc_listar_acoes_promocionais()
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_res jsonb;
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not public.mc_acao_promocional_liberada() then
    raise exception 'Ação Promocional liberada somente para o Administrador.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(
      to_jsonb(d.a) || jsonb_build_object(
        'cliente', (select jsonb_build_object('codigo_totvs', c.codigo_totvs, 'razao_social', c.razao_social,
                      'nome_fantasia', c.nome_fantasia, 'cidade', c.cidade, 'estado', c.estado)
                    from public.clientes c where c.id = (d.a).cliente_id),
        'vendedor', (select u.nome from public.clientes c join public.usuarios u on u.id = c.vendedor_id where c.id = (d.a).cliente_id),
        'supervisor', (select sp.nome from public.clientes c join public.usuarios u on u.id = c.vendedor_id
                       join public.usuarios sp on sp.id = u.supervisor_id where c.id = (d.a).cliente_id),
        'produto', (select jsonb_build_object('codigo', p.codigo, 'descricao', p.descricao, 'unidade', p.unidade)
                    from public.produtos p where p.id = (d.a).produto_id),
        'solicitante', (select u.nome from public.usuarios u where u.id = (d.a).solicitante_id),
        'tabela_preco', (select t.codigo from public.tabelas_preco t where t.id = (d.a).tabela_preco_id),
        'aprovacoes', (select coalesce(jsonb_agg(jsonb_build_object(
                           'id', ap.id, 'etapa', ap.etapa, 'ordem', ap.ordem, 'status', ap.status,
                           'observacao', ap.observacao, 'decidido_em', ap.decidido_em,
                           'responsavel_id', ap.responsavel_id,
                           'responsavel', (select u.nome from public.usuarios u where u.id = ap.responsavel_id),
                           'aprovador', (select u.nome from public.usuarios u where u.id = ap.aprovador_id)
                         ) order by ap.ordem), '[]'::jsonb)
                       from public.acao_promocional_aprovacoes ap where ap.acao_id = (d.a).id),
        'pedidos', jsonb_build_object('quantidade', d.ped_qtd, 'valor', d.ped_valor, 'pedidos', d.ped_n, 'quantidade_preco_acao', d.ped_qtd_acao),
        'faturamento', jsonb_build_object('quantidade', d.fat_qtd, 'valor', d.fat_valor, 'meses_no_periodo', d.meses_periodo,
                          'meses_importados', d.meses_importados, 'meses_inteiros', d.meses_inteiros),
        'dias', d.dias,
        'fonte', case when d.fat_exato then 'faturamento' else 'pedidos' end,
        'vendido', d.vendido,
        'valor_vendido', case when d.fat_exato then d.fat_valor else d.ped_valor end,
        'base_periodo', d.base_periodo,
        'giro_periodo', d.giro_periodo,
        'saida_cliente', d.saida_cliente,
        'situacao', d.situacao,
        'aguarda_estoque_final', d.aguarda,
        -- Efetiva (só depois de concluída):
        --   Aumento de Volume: vendeu no período pelo menos o volume proposto;
        --   Rebaixo de Preço: a saída do cliente (estoque inicial + compras - estoque final) superou o giro médio no período;
        --   Ação da Concorrência: comprou no período pelo menos a média dos 3 meses anteriores.
        'efetiva', case when d.situacao = 'concluida' then
                     case (d.a).contrapartida
                       when 'aumento_volume' then d.vendido >= (d.a).volume_esperado
                       when 'rebaixo_preco' then d.saida_cliente > d.giro_periodo
                       when 'acao_concorrencia' then case when d.base_periodo > 0 then d.vendido >= d.base_periodo end
                     end end
      ) order by (d.a).created_at desc), '[]'::jsonb) into v_res
  from (
    select c2.*,
      case when c2.estoque_final is not null then c2.estoque_inicial + c2.vendido - c2.estoque_final end as saida_cliente,
      c2.st = 'aprovada' and v_hoje > c2.fim and c2.contra <> 'aumento_volume' and c2.estoque_final is null as aguarda,
      case
        when c2.st <> 'aprovada' then c2.st
        when v_hoje < c2.ini then 'aprovada'
        when v_hoje <= c2.fim or (c2.contra <> 'aumento_volume' and c2.estoque_final is null)
          then case when c2.ped_qtd > 0 then 'em_execucao' else 'iniciada' end
        else 'concluida'
      end as situacao
    from (
      select b.*,
        case when b.fat_exato then b.fat_qtd else b.ped_qtd end as vendido,
        case when (b.a).volume_meses_base > 0 and (b.a).volume_atual_mes is not null then round((b.a).volume_atual_mes / 30.0 * b.dias, 3) end as base_periodo,
        case when (b.a).giro_medio is not null then round((b.a).giro_medio / 30.0 * b.dias, 3) end as giro_periodo
      from (
        select a, a.status as st, a.data_inicio as ini, a.data_fim as fim, a.contrapartida as contra,
          a.estoque_inicial, a.estoque_final,
          (a.data_fim - a.data_inicio + 1) as dias,
          ped.qtd as ped_qtd, ped.valor as ped_valor, ped.n as ped_n, ped.qtd_acao as ped_qtd_acao,
          fat.qtd as fat_qtd, fat.valor as fat_valor, per.meses_periodo, per.meses_importados, per.meses_inteiros,
          (per.meses_periodo > 0 and per.meses_importados >= per.meses_periodo and per.meses_inteiros) as fat_exato
        from public.acoes_promocionais a
        cross join lateral (
          select coalesce(sum(pi.quantidade), 0) as qtd,
                 coalesce(sum(pi.quantidade * pi.valor_unitario), 0) as valor,
                 count(distinct pd.id) as n,
                 coalesce(sum(pi.quantidade) filter (where round(pi.valor_unitario, 2) = round(a.preco_promocional, 2)), 0) as qtd_acao
          from public.pedido_itens pi
          join public.pedidos pd on pd.id = pi.pedido_id
          where pd.cliente_id = a.cliente_id and pi.produto_id = a.produto_id
            and coalesce(pi.tipo_item, 'venda') = 'venda'
            and pd.data_pedido between a.data_inicio and a.data_fim
        ) ped
        cross join lateral (
          select coalesce(sum(f.quantidade), 0) as qtd, coalesce(sum(f.valor_documento), 0) as valor
          from public.vt_faturamento_mensal f
          join public.vt_faturamento_publicado pub using (mes, carga_id)
          where f.cliente_id = a.cliente_id and f.produto_id = a.produto_id and f.tipo = 'venda'
            and f.mes between date_trunc('month', a.data_inicio)::date and date_trunc('month', a.data_fim)::date
        ) fat
        cross join lateral (
          select (select count(*) from generate_series(date_trunc('month', a.data_inicio), date_trunc('month', a.data_fim), interval '1 month')) as meses_periodo,
                 (select count(*) from public.vt_faturamento_publicado vp
                  where vp.mes between date_trunc('month', a.data_inicio)::date and date_trunc('month', a.data_fim)::date) as meses_importados,
                 (a.data_inicio = date_trunc('month', a.data_inicio)::date
                  and a.data_fim = (date_trunc('month', a.data_fim) + interval '1 month - 1 day')::date) as meses_inteiros
        ) per
        order by a.created_at desc
        limit 2000
      ) b
    ) c2
  ) d;
  return v_res;
end
$fn$;

revoke all on function public.mc_informar_estoque_final_acao_promocional(uuid, numeric) from public, anon;
grant execute on function public.mc_informar_estoque_final_acao_promocional(uuid, numeric) to authenticated;
notify pgrst, 'reload schema';
