-- =====================================================================
-- Ação Promocional (rebaixo de preço por cliente, produto e período)
--
-- Vendas solicita um preço promocional para um produto de um cliente, com
-- data de início e fim e uma contrapartida (ex.: aumento de volume). A
-- solicitação passa por Supervisor -> Coordenador -> Gestão Adm. de Vendas
-- -> Diretoria. Depois de aprovada, o preço promocional vale no Pedido para
-- as datas do período, e as demais solicitações do cliente feitas no período
-- ganham uma marca para o aprovador.
--
-- Liberação: por enquanto somente o Administrador cria, acompanha e decide.
-- A leitura das ações APROVADAS (mc_acoes_promocionais_vigentes) é aberta a
-- qualquer usuário ativo, porque o Pedido e as marcas dependem dela.
--
-- As tabelas ficam com RLS ligado e sem políticas: todo acesso passa pelas
-- funções abaixo. Idempotente; não altera dados existentes.
-- =====================================================================

create sequence if not exists public.seq_codigo_acao_promocional;

create table if not exists public.acoes_promocionais (
  id uuid primary key default gen_random_uuid(),
  codigo text not null unique,
  cliente_id uuid not null references public.clientes(id),
  produto_id uuid not null references public.produtos(id),
  solicitante_id uuid not null references public.usuarios(id),
  tabela_preco_id uuid,
  preco_tabela numeric not null check (preco_tabela > 0),
  preco_promocional numeric not null check (preco_promocional > 0),
  data_inicio date not null,
  data_fim date not null,
  contrapartida text not null,
  unidade text,
  volume_atual_mes numeric,          -- média mensal de venda (faturamento importado) na criação
  volume_meses_base integer,         -- quantos meses entraram na média
  volume_mes_referencia date,        -- mês mais recente usado na média
  volume_esperado numeric,           -- total esperado no período da ação
  observacoes text,
  status text not null default 'em_aprovacao',
  aprovada_em timestamptz,
  cancelada_em timestamptz,
  cancelada_por uuid,
  cancelamento_motivo text,
  created_at timestamptz not null default now(),
  constraint acoes_promocionais_periodo_check check (data_fim >= data_inicio),
  constraint acoes_promocionais_status_check check (status in ('em_aprovacao', 'aprovada', 'reprovada', 'cancelada')),
  constraint acoes_promocionais_contrapartida_check check (contrapartida in ('aumento_volume')),
  constraint acoes_promocionais_volume_check check (contrapartida <> 'aumento_volume' or volume_esperado > 0)
);

create index if not exists acoes_promocionais_cliente_idx on public.acoes_promocionais (cliente_id, data_inicio, data_fim);

create table if not exists public.acao_promocional_aprovacoes (
  id uuid primary key default gen_random_uuid(),
  acao_id uuid not null references public.acoes_promocionais(id) on delete cascade,
  etapa text not null,
  ordem integer not null,
  responsavel_id uuid,
  aprovador_id uuid,
  status text not null default 'aguardando',
  observacao text,
  decidido_em timestamptz,
  criado_em timestamptz not null default now(),
  constraint acao_promocional_aprovacoes_status_check check (status in ('pendente', 'aguardando', 'aprovado', 'reprovado', 'nao_aplica')),
  constraint acao_promocional_aprovacoes_etapa_check check (etapa in ('supervisor', 'coordenador', 'gestao_adm_vendas', 'diretoria')),
  unique (acao_id, ordem)
);

alter table public.acoes_promocionais enable row level security;
alter table public.acao_promocional_aprovacoes enable row level security;
revoke all on public.acoes_promocionais, public.acao_promocional_aprovacoes from anon, authenticated;
revoke all on sequence public.seq_codigo_acao_promocional from anon, authenticated;

-- Quem pode criar, acompanhar e decidir ações promocionais.
-- POR ENQUANTO somente o Administrador. Para liberar aos demais perfis,
-- é esta função (e as regras de carteira em cada RPC) que deve ser revista.
create or replace function public.mc_acao_promocional_liberada()
returns boolean
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $fn$
  select exists (select 1 from public.usuarios u
                 where u.id = auth.uid() and u.ativo is true and u.papel::text = 'admin');
$fn$;

-- Preço de tabela do cliente, volume atual (média dos 3 últimos meses de
-- faturamento publicado) e ações do mesmo cliente/produto que ainda contam.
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
  if v_contra <> 'aumento_volume' then raise exception 'Contrapartida inválida.'; end if;
  if v_esperado is null or v_esperado <= 0 then
    raise exception 'Informe o volume esperado de vendas no período.';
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
    volume_atual_mes, volume_meses_base, volume_mes_referencia, volume_esperado, observacoes)
  values ('ACP-' || lpad(nextval('public.seq_codigo_acao_promocional')::text, 6, '0'),
    v_cliente, v_produto, v_uid, c.tabela_preco_id,
    v_tabela, round(v_preco, 2), v_inicio, v_fim, v_contra, p.unidade,
    (v_ctx->>'volume_atual_mes')::numeric, (v_ctx->>'volume_meses_base')::integer,
    (v_ctx->>'volume_mes_referencia')::date, v_esperado,
    nullif(btrim(coalesce(p_dados->>'observacoes', '')), ''))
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

create or replace function public.mc_decidir_acao_promocional(p_aprovacao uuid, p_status text, p_observacao text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_uid uuid := auth.uid();
  v_papel text;
  v_acao uuid;
  a public.acoes_promocionais%rowtype;
  ap public.acao_promocional_aprovacoes%rowtype;
  prox public.acao_promocional_aprovacoes%rowtype;
begin
  if p_status not in ('aprovado', 'reprovado') then raise exception 'Decisão inválida.'; end if;
  if not public.mc_acao_promocional_liberada() then
    raise exception 'Ação Promocional liberada somente para o Administrador.' using errcode = '42501';
  end if;
  select u.papel::text into v_papel from public.usuarios u where u.id = v_uid;

  select acao_id into v_acao from public.acao_promocional_aprovacoes where id = p_aprovacao;
  if v_acao is null then raise exception 'Etapa de aprovação não localizada.'; end if;
  select * into a from public.acoes_promocionais where id = v_acao for update;
  if a.status <> 'em_aprovacao' then raise exception 'Esta ação não está mais em aprovação.'; end if;
  select * into ap from public.acao_promocional_aprovacoes where id = p_aprovacao for update;
  if ap.status <> 'pendente' then raise exception 'Esta etapa não está disponível para decisão.'; end if;
  if v_papel <> 'admin' and not (ap.responsavel_id = v_uid or (ap.responsavel_id is null and ap.etapa = v_papel)) then
    raise exception 'Você não é o responsável por esta etapa.';
  end if;
  if p_status = 'reprovado' and nullif(btrim(coalesce(p_observacao, '')), '') is null then
    raise exception 'Informe o motivo da reprovação.';
  end if;

  update public.acao_promocional_aprovacoes
     set status = p_status, observacao = nullif(btrim(coalesce(p_observacao, '')), ''),
         aprovador_id = v_uid, decidido_em = now()
   where id = ap.id;

  if p_status = 'reprovado' then
    update public.acao_promocional_aprovacoes set status = 'nao_aplica'
     where acao_id = a.id and status = 'aguardando';
    update public.acoes_promocionais set status = 'reprovada' where id = a.id;
    return jsonb_build_object('acao', 'reprovada', 'etapa', ap.etapa);
  end if;

  select * into prox from public.acao_promocional_aprovacoes
   where acao_id = a.id and status = 'aguardando' order by ordem limit 1;
  if found then
    update public.acao_promocional_aprovacoes set status = 'pendente' where id = prox.id;
    return jsonb_build_object('acao', 'proxima_etapa', 'proxima_etapa', prox.etapa, 'responsavel_id', prox.responsavel_id);
  end if;

  update public.acoes_promocionais set status = 'aprovada', aprovada_em = now() where id = a.id;
  return jsonb_build_object('acao', 'aprovada');
end
$fn$;

-- Cancelar (ou encerrar antes do fim) uma ação: o preço promocional deixa de valer.
create or replace function public.mc_cancelar_acao_promocional(p_acao uuid, p_motivo text)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  a public.acoes_promocionais%rowtype;
  v_motivo text := btrim(coalesce(p_motivo, ''));
begin
  if not public.mc_acao_promocional_liberada() then
    raise exception 'Somente o Administrador pode cancelar ações promocionais.' using errcode = '42501';
  end if;
  if length(v_motivo) < 6 then raise exception 'Informe o motivo do cancelamento (mínimo de 6 caracteres).'; end if;
  select * into a from public.acoes_promocionais where id = p_acao for update;
  if not found then raise exception 'Ação não localizada.'; end if;
  if a.status not in ('em_aprovacao', 'aprovada') then raise exception 'Esta ação já está encerrada.'; end if;
  update public.acao_promocional_aprovacoes set status = 'nao_aplica'
   where acao_id = a.id and status in ('pendente', 'aguardando');
  update public.acoes_promocionais
     set status = 'cancelada', cancelada_em = now(), cancelada_por = auth.uid(), cancelamento_motivo = left(v_motivo, 1000)
   where id = a.id;
  return jsonb_build_object('id', a.id, 'status_anterior', a.status);
end
$fn$;

-- Lista para acompanhamento, aprovação e análise. O realizado vem das duas
-- fontes: pedidos do sistema (por data) e faturamento importado (por mês).
create or replace function public.mc_listar_acoes_promocionais()
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_res jsonb;
begin
  if not public.mc_acao_promocional_liberada() then
    raise exception 'Ação Promocional liberada somente para o Administrador.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(x.linha order by x.criada desc), '[]'::jsonb) into v_res
  from (
    select a.created_at as criada,
      to_jsonb(a) || jsonb_build_object(
        'cliente', (select jsonb_build_object('codigo_totvs', c.codigo_totvs, 'razao_social', c.razao_social,
                      'nome_fantasia', c.nome_fantasia, 'cidade', c.cidade, 'estado', c.estado)
                    from public.clientes c where c.id = a.cliente_id),
        'produto', (select jsonb_build_object('codigo', p.codigo, 'descricao', p.descricao, 'unidade', p.unidade)
                    from public.produtos p where p.id = a.produto_id),
        'solicitante', (select u.nome from public.usuarios u where u.id = a.solicitante_id),
        'tabela_preco', (select t.codigo from public.tabelas_preco t where t.id = a.tabela_preco_id),
        'aprovacoes', (select coalesce(jsonb_agg(jsonb_build_object(
                           'id', ap.id, 'etapa', ap.etapa, 'ordem', ap.ordem, 'status', ap.status,
                           'observacao', ap.observacao, 'decidido_em', ap.decidido_em,
                           'responsavel_id', ap.responsavel_id,
                           'responsavel', (select u.nome from public.usuarios u where u.id = ap.responsavel_id),
                           'aprovador', (select u.nome from public.usuarios u where u.id = ap.aprovador_id)
                         ) order by ap.ordem), '[]'::jsonb)
                       from public.acao_promocional_aprovacoes ap where ap.acao_id = a.id),
        'pedidos', (select jsonb_build_object(
                        'quantidade', coalesce(sum(pi.quantidade), 0),
                        'valor', coalesce(sum(pi.quantidade * pi.valor_unitario), 0),
                        'pedidos', count(distinct pd.id),
                        'quantidade_preco_acao', coalesce(sum(pi.quantidade) filter (where round(pi.valor_unitario, 2) = round(a.preco_promocional, 2)), 0))
                    from public.pedido_itens pi
                    join public.pedidos pd on pd.id = pi.pedido_id
                    where pd.cliente_id = a.cliente_id and pi.produto_id = a.produto_id
                      and coalesce(pi.tipo_item, 'venda') = 'venda'
                      and pd.data_pedido between a.data_inicio and a.data_fim),
        'faturamento', (select jsonb_build_object(
                            'quantidade', coalesce(sum(f.quantidade), 0),
                            'valor', coalesce(sum(f.valor_documento), 0),
                            'meses_no_periodo', (select count(*) from generate_series(date_trunc('month', a.data_inicio), date_trunc('month', a.data_fim), interval '1 month')),
                            'meses_importados', (select count(*) from public.vt_faturamento_publicado vp
                                                 where vp.mes between date_trunc('month', a.data_inicio)::date and date_trunc('month', a.data_fim)::date),
                            'meses_inteiros', a.data_inicio = date_trunc('month', a.data_inicio)::date
                                              and a.data_fim = (date_trunc('month', a.data_fim) + interval '1 month - 1 day')::date)
                        from public.vt_faturamento_mensal f
                        join public.vt_faturamento_publicado pub using (mes, carga_id)
                        where f.cliente_id = a.cliente_id and f.produto_id = a.produto_id and f.tipo = 'venda'
                          and f.mes between date_trunc('month', a.data_inicio)::date and date_trunc('month', a.data_fim)::date)
      ) as linha
    from public.acoes_promocionais a
    order by a.created_at desc
    limit 2000
  ) x;
  return v_res;
end
$fn$;

-- Ações APROVADAS dos clientes informados. Usada pelo Pedido (preço na data)
-- e pelas marcas nas demais solicitações. Aberta a qualquer usuário ativo.
create or replace function public.mc_acoes_promocionais_vigentes(p_clientes uuid[])
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $fn$
begin
  if auth.uid() is null or not exists (select 1 from public.usuarios u where u.id = auth.uid() and u.ativo is true) then
    raise exception 'Usuário sem acesso ativo.';
  end if;
  if p_clientes is null or cardinality(p_clientes) = 0 then return '[]'::jsonb; end if;
  if cardinality(p_clientes) > 1000 then raise exception 'Informe até 1.000 clientes por consulta.'; end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
        'id', a.id, 'codigo', a.codigo, 'cliente_id', a.cliente_id, 'produto_id', a.produto_id,
        'produto_codigo', p.codigo, 'produto_descricao', p.descricao,
        'preco_tabela', a.preco_tabela, 'preco_promocional', a.preco_promocional,
        'data_inicio', a.data_inicio, 'data_fim', a.data_fim) order by a.data_inicio), '[]'::jsonb)
    from public.acoes_promocionais a
    join public.produtos p on p.id = a.produto_id
    where a.status = 'aprovada' and a.cliente_id = any (p_clientes));
end
$fn$;

revoke all on function public.mc_acao_promocional_liberada() from public, anon;
revoke all on function public.mc_acao_promocional_contexto(uuid, uuid) from public, anon;
revoke all on function public.mc_criar_acao_promocional(jsonb) from public, anon;
revoke all on function public.mc_decidir_acao_promocional(uuid, text, text) from public, anon;
revoke all on function public.mc_cancelar_acao_promocional(uuid, text) from public, anon;
revoke all on function public.mc_listar_acoes_promocionais() from public, anon;
revoke all on function public.mc_acoes_promocionais_vigentes(uuid[]) from public, anon;
grant execute on function public.mc_acao_promocional_liberada() to authenticated;
grant execute on function public.mc_acao_promocional_contexto(uuid, uuid) to authenticated;
grant execute on function public.mc_criar_acao_promocional(jsonb) to authenticated;
grant execute on function public.mc_decidir_acao_promocional(uuid, text, text) to authenticated;
grant execute on function public.mc_cancelar_acao_promocional(uuid, text) to authenticated;
grant execute on function public.mc_listar_acoes_promocionais() to authenticated;
grant execute on function public.mc_acoes_promocionais_vigentes(uuid[]) to authenticated;
