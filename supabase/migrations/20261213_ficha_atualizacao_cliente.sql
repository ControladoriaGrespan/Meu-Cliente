-- Ficha de Atualização de Cliente (módulo Vendas) — 09/12/2026, Controladoria.
--
-- O comercial passa a poder emitir, para um cliente que já existe, uma ficha de
-- atualização da negociação (preço do Francês, verba, bonificação, técnico, consumo,
-- contrato). Ela percorre a MESMA fila de aprovação da ficha de cliente novo
-- (Supervisor > Coordenador > Análise de Crédito > Financeiro > Diretoria) e fica
-- guardada como histórico do cliente.
--
-- Desenho: a atualização é uma linha de fichas_clientes com tipo = 'atualizacao' e
-- cliente_id preenchido. Assim reaproveita fila, pendências, análise de crédito,
-- ajuste/reenvio e cancelamento. Os gatilhos que só fazem sentido para cliente novo
-- (criar o cadastro, avisar a Logística) passam a ignorar a atualização.
--
-- Ao ser aprovada pela Diretoria:
--   * a verba informada vira um novo compromisso no Conta Corrente de bonificações;
--   * a bonificação de negociação (%) substitui a vigente, se for diferente;
--   * o cliente passa para a tabela de preço do novo Francês quando existe exatamente
--     uma tabela ativa com esse preço; senão a ficha fica marcada como
--     "tabela de preço a definir" para a Adm. de Vendas.
--
-- Idempotente. Não altera nem apaga nenhum dado existente.

-- ---------------------------------------------------------------------------
-- 1) Colunas
-- ---------------------------------------------------------------------------
alter table public.fichas_clientes
  add column if not exists tipo text not null default 'novo',
  add column if not exists cliente_id uuid,
  add column if not exists tabela_preco_pendente boolean not null default false;

-- cliente_id fica SEM chave estrangeira de propósito: uma segunda relação entre
-- clientes e fichas_clientes tornaria ambíguas as consultas incorporadas que o
-- aplicativo já faz (clientes -> fichas_clientes(*) e fichas_clientes -> clientes(...)).
-- A integridade é garantida pela função mc_criar_ficha_atualizacao e pelo gatilho abaixo.
comment on column public.fichas_clientes.cliente_id is
  'Cliente atualizado (somente tipo = atualizacao). Sem FK de propósito: ver migração 20261213.';

do $do$
begin
  if not exists (select 1 from pg_constraint
                 where conname = 'fichas_clientes_tipo_check' and conrelid = 'public.fichas_clientes'::regclass) then
    alter table public.fichas_clientes
      add constraint fichas_clientes_tipo_check check (tipo in ('novo', 'atualizacao'));
  end if;
  if not exists (select 1 from pg_constraint
                 where conname = 'fichas_clientes_atualizacao_cliente_check' and conrelid = 'public.fichas_clientes'::regclass) then
    alter table public.fichas_clientes
      add constraint fichas_clientes_atualizacao_cliente_check check ((tipo = 'atualizacao') = (cliente_id is not null));
  end if;
end
$do$;

create index if not exists fichas_clientes_cliente_id_idx
  on public.fichas_clientes (cliente_id) where cliente_id is not null;

-- ---------------------------------------------------------------------------
-- 2) Proteção: atualização só nasce pela função; tipo e cliente não mudam depois
-- ---------------------------------------------------------------------------
create or replace function public.mc_proteger_ficha_atualizacao()
returns trigger
language plpgsql
set search_path to 'public', 'pg_temp'
as $fn$
begin
  if tg_op = 'INSERT' then
    if new.tipo = 'atualizacao'
       and coalesce(current_setting('mc.ficha_atualizacao', true), '') <> 'rpc' then
      raise exception 'A ficha de atualização deve ser emitida pela tela Atualização de Cliente.';
    end if;
  elsif new.tipo is distinct from old.tipo or new.cliente_id is distinct from old.cliente_id then
    raise exception 'O tipo da ficha e o cliente vinculado não podem ser alterados.';
  end if;
  return new;
end
$fn$;

drop trigger if exists aaa_mc_proteger_ficha_atualizacao on public.fichas_clientes;
create trigger aaa_mc_proteger_ficha_atualizacao
  before insert or update of tipo, cliente_id on public.fichas_clientes
  for each row execute function public.mc_proteger_ficha_atualizacao();

-- ---------------------------------------------------------------------------
-- 3) Gatilhos de cliente novo passam a ignorar a atualização
--    (edição pontual do código vigente, preservando cabeçalho e permissões)
-- ---------------------------------------------------------------------------
do $do$
declare
  v_def text;
begin
  -- 3a) Não cria cadastro de cliente: o cliente já existe.
  select pg_get_functiondef('public.criar_cliente_da_ficha()'::regprocedure) into v_def;
  if position('atualizacao' in v_def) = 0 then
    if position(E'begin\n  insert into public.clientes' in replace(v_def, E'\r', '')) = 0 then
      raise exception 'criar_cliente_da_ficha mudou: revise a migração antes de aplicar.';
    end if;
    execute replace(replace(v_def, E'\r', ''),
      E'begin\n  insert into public.clientes',
      E'begin\n  -- Ficha de atualização: o cliente já existe (migração 20261213).\n  if new.tipo = ''atualizacao'' then return new; end if;\n  insert into public.clientes');
  end if;

  -- 3b) Não gera aviso à Logística: não há ponto de entrega novo.
  select pg_get_functiondef('public.gerar_aviso_logistica_ficha()'::regprocedure) into v_def;
  if position('atualizacao' in v_def) = 0 then
    if position(E'  -- Apenas a primeira etapa efetiva da ficha' in replace(v_def, E'\r', '')) = 0 then
      raise exception 'gerar_aviso_logistica_ficha mudou: revise a migração antes de aplicar.';
    end if;
    execute replace(replace(v_def, E'\r', ''),
      E'  -- Apenas a primeira etapa efetiva da ficha',
      E'  -- Ficha de atualização de cliente não gera aviso à Logística (migração 20261213).\n'
      || E'  IF EXISTS (SELECT 1 FROM public.fichas_clientes fa\n'
      || E'             WHERE fa.id = NEW.ficha_id AND fa.tipo = ''atualizacao'') THEN\n'
      || E'    RETURN NEW;\n  END IF;\n\n'
      || E'  -- Apenas a primeira etapa efetiva da ficha');
  end if;

  -- 3c) Gamificação: "fichas" continua significando cliente novo.
  select pg_get_functiondef('public.ranking_gamificacao_comercial(date,date)'::regprocedure) into v_def;
  if position('f.tipo' in v_def) = 0 then
    if position('WHERE f.vendedor_id=e.id AND f.created_at' in v_def) = 0 then
      raise exception 'ranking_gamificacao_comercial mudou: revise a migração antes de aplicar.';
    end if;
    execute replace(replace(v_def, E'\r', ''),
      'WHERE f.vendedor_id=e.id AND f.created_at',
      'WHERE f.tipo=''novo'' AND f.vendedor_id=e.id AND f.created_at');
  end if;

  select pg_get_functiondef('public.ranking_gamificacao_metricas(date,date)'::regprocedure) into v_def;
  if position('f.tipo' in v_def) = 0 then
    if position('WHERE f.created_at >= p_inicio::timestamptz' in v_def) = 0 then
      raise exception 'ranking_gamificacao_metricas mudou: revise a migração antes de aplicar.';
    end if;
    execute replace(replace(v_def, E'\r', ''),
      'WHERE f.created_at >= p_inicio::timestamptz',
      'WHERE f.tipo=''novo'' AND f.created_at >= p_inicio::timestamptz');
  end if;
end
$do$;

-- ---------------------------------------------------------------------------
-- 4) Emissão da ficha de atualização
-- ---------------------------------------------------------------------------
create or replace function public.mc_criar_ficha_atualizacao(p_cliente uuid, p_dados jsonb)
returns public.fichas_clientes
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_uid   uuid := auth.uid();
  v_papel text;
  c public.clientes%rowtype;
  b public.fichas_clientes%rowtype;   -- última ficha do cliente (base dos dados cadastrais)
  d public.fichas_clientes%rowtype;   -- dados informados na tela
  n public.fichas_clientes%rowtype;
  v_verba   numeric;
  v_pct     numeric;
  v_tecnico boolean;
begin
  select u.papel::text into v_papel from public.usuarios u where u.id = v_uid and u.ativo is true;
  if v_papel is null or v_papel not in ('vendedor', 'supervisor', 'coordenador', 'admin') then
    raise exception 'Seu perfil não pode emitir ficha de atualização de cliente.';
  end if;

  select * into c from public.clientes where id = p_cliente;
  if not found then
    raise exception 'Cliente não localizado.';
  end if;
  if c.ativo is false then
    raise exception 'Este cliente está inativo.';
  end if;
  if v_papel <> 'admin'
     and (c.vendedor_id is null or not public.pode_emitir_ficha_para(c.vendedor_id)) then
    raise exception 'Este cliente não pertence à sua carteira.';
  end if;

  if p_dados is null or jsonb_typeof(p_dados) <> 'object' then
    raise exception 'Dados da atualização não informados.';
  end if;
  d := jsonb_populate_record(null::public.fichas_clientes, p_dados);
  v_verba   := coalesce(d.verba_introducao, 0);
  v_pct     := coalesce(d.bonificacao_percentual, 0);
  v_tecnico := d.tecnico_panificacao;

  if d.preco_kg is null or d.preco_kg <= 0 or d.preco_kg > 9.99 then
    raise exception 'Informe o Preço do Kg do Francês (até 9,99).';
  end if;
  if d.consumo_previsto is null or d.consumo_previsto < 1 or d.consumo_previsto <> trunc(d.consumo_previsto) then
    raise exception 'Informe o Consumo em pães por dia, número inteiro.';
  end if;
  if d.contrato is null then
    raise exception 'Informe se há Contrato.';
  end if;
  if d.contrato and (d.contrato_prazo_meses is null or d.contrato_prazo_meses < 1) then
    raise exception 'Informe o prazo do contrato em meses.';
  end if;
  if v_tecnico is null then
    raise exception 'Informe se há Técnico de Panificação.';
  end if;
  if v_tecnico and (nullif(btrim(coalesce(d.senioridade_tecnico, '')), '') is null
                    or nullif(btrim(coalesce(d.tecnico_periodicidade, '')), '') is null) then
    raise exception 'Informe a senioridade e a periodicidade do Técnico.';
  end if;
  if v_verba < 0 then
    raise exception 'A verba não pode ser negativa.';
  end if;
  if v_verba > 0 and not (btrim(coalesce(d.duracao_verba, '')) ~ '^[0-9]{1,3}$'
                          and btrim(d.duracao_verba)::integer between 1 and 120) then
    raise exception 'Informe o prazo da verba em meses (1 a 120).';
  end if;
  if v_pct < 0 or v_pct > 100 then
    raise exception 'A bonificação deve estar entre 0 e 100 por cento.';
  end if;
  if v_pct > 0 and nullif(btrim(coalesce(d.bonificacao_periodicidade, '')), '') is null then
    raise exception 'Informe a periodicidade da bonificação.';
  end if;

  -- Base cadastral: a ficha mais recente do cliente (a de origem ou uma atualização),
  -- dando preferência às aprovadas. Cliente vindo do TOTVS não tem ficha: usa o cadastro.
  select f.* into b
  from public.fichas_clientes f
  where (f.id = c.ficha_id or f.cliente_id = c.id) and f.cancelada_em is null
  order by exists (select 1 from public.ficha_aprovacoes a
                   where a.ficha_id = f.id and a.etapa = 'diretoria' and a.status = 'aprovado') desc,
           f.created_at desc
  limit 1;

  perform set_config('mc.ficha_atualizacao', 'rpc', true);
  insert into public.fichas_clientes (
    vendedor_id, tipo, cliente_id,
    razao_social, nome_fantasia, cnpj_cpf, representante_nome, representante_cpf,
    rua, numero, bairro, cidade, estado, cep,
    entrega_rua, entrega_numero, entrega_bairro, entrega_cidade, entrega_estado, entrega_cep,
    telefone, email, numero_checkouts, numero_lojas, prazo_pagamento,
    contrato, contrato_prazo_meses, preco_kg, consumo_previsto,
    verba_introducao, verba_manutencao_cliente, verba_negociacao_cliente, verbas_acordo, duracao_verba,
    tecnico_panificacao, senioridade_tecnico, tecnico_periodicidade,
    precisa_equipamento, equipamentos_quantidades,
    bonificacao_percentual, bonificacao_periodicidade, bonificacao_modalidade, observacoes)
  values (
    v_uid, 'atualizacao', c.id,
    coalesce(nullif(btrim(c.razao_social), ''), b.razao_social, 'CLIENTE'),
    coalesce(nullif(btrim(c.nome_fantasia), ''), b.nome_fantasia),
    coalesce(nullif(btrim(c.cnpj_cpf), ''), b.cnpj_cpf, ''),
    b.representante_nome, b.representante_cpf,
    coalesce(b.rua, c.endereco_logradouro), coalesce(b.numero, c.endereco_numero),
    coalesce(b.bairro, c.endereco_bairro), coalesce(b.cidade, c.cidade),
    coalesce(b.estado, c.estado), coalesce(b.cep, c.endereco_cep),
    coalesce(nullif(btrim(c.endereco_logradouro), ''), b.entrega_rua),
    coalesce(nullif(btrim(c.endereco_numero), ''), b.entrega_numero),
    coalesce(nullif(btrim(c.endereco_bairro), ''), b.entrega_bairro),
    coalesce(nullif(btrim(c.cidade), ''), b.entrega_cidade),
    coalesce(nullif(btrim(c.estado), ''), b.entrega_estado),
    coalesce(nullif(btrim(c.endereco_cep), ''), b.entrega_cep),
    coalesce(nullif(btrim(c.telefone), ''), b.telefone),
    coalesce(nullif(btrim(c.email), ''), b.email),
    b.numero_checkouts, b.numero_lojas,
    coalesce(nullif(btrim(b.prazo_pagamento), ''), nullif(btrim(c.condicao_pagamento), '')),
    d.contrato, case when d.contrato then d.contrato_prazo_meses end,
    d.preco_kg, d.consumo_previsto,
    v_verba, 0, 0, v_verba, case when v_verba > 0 then btrim(d.duracao_verba) end,
    v_tecnico,
    case when v_tecnico then d.senioridade_tecnico end,
    case when v_tecnico then d.tecnico_periodicidade end,
    false, '{}'::jsonb,
    v_pct,
    case when v_pct > 0 then d.bonificacao_periodicidade end,
    case when v_pct > 0 then coalesce(d.bonificacao_modalidade, 'Produto') end,
    nullif(btrim(coalesce(d.observacoes, '')), ''))
  returning * into n;
  perform set_config('mc.ficha_atualizacao', '', true);

  return n;
end
$fn$;

revoke all on function public.mc_criar_ficha_atualizacao(uuid, jsonb) from public, anon;
grant execute on function public.mc_criar_ficha_atualizacao(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 5) Histórico de fichas e bonificações do cliente
-- ---------------------------------------------------------------------------
create or replace function public.mc_historico_fichas_cliente(p_cliente uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  c public.clientes%rowtype;
  v_fichas jsonb;
  v_bonif  jsonb;
begin
  if auth.uid() is null or public.meu_papel() is null then
    raise exception 'Usuário sem acesso ativo.';
  end if;
  select * into c from public.clientes where id = p_cliente;
  if not found then
    raise exception 'Cliente não localizado.';
  end if;
  -- Mesma visibilidade da tela de Clientes.
  if not (c.vendedor_id = auth.uid()
          or public.pode_ver_cliente(c.vendedor_id)
          or public.pode_ver_cliente_modular(c.vendedor_id)) then
    raise exception 'Você não tem acesso a este cliente.';
  end if;

  select coalesce(jsonb_agg(x.linha order by x.criada_em desc), '[]'::jsonb) into v_fichas
  from (
    select f.created_at as criada_em,
      jsonb_build_object(
        'id', f.id, 'codigo', f.codigo, 'tipo', f.tipo, 'created_at', f.created_at,
        'vendedor', (select u.nome from public.usuarios u where u.id = f.vendedor_id),
        'preco_kg', f.preco_kg, 'consumo_previsto', f.consumo_previsto,
        'faturamento_previsto', f.faturamento_previsto,
        'contrato', f.contrato, 'contrato_prazo_meses', f.contrato_prazo_meses,
        'verba_introducao', f.verba_introducao, 'duracao_verba', f.duracao_verba,
        'bonificacao_percentual', f.bonificacao_percentual,
        'bonificacao_periodicidade', f.bonificacao_periodicidade,
        'bonificacao_modalidade', f.bonificacao_modalidade,
        'tecnico_panificacao', f.tecnico_panificacao,
        'senioridade_tecnico', f.senioridade_tecnico,
        'tecnico_periodicidade', f.tecnico_periodicidade,
        'prazo_pagamento', f.prazo_pagamento,
        'observacoes', f.observacoes,
        'tabela_preco_pendente', f.tabela_preco_pendente,
        'aprovada_em', (select max(a.decidido_em) from public.ficha_aprovacoes a
                        where a.ficha_id = f.id and a.etapa = 'diretoria' and a.status = 'aprovado'),
        'etapa_atual', (select a.etapa from public.ficha_aprovacoes a
                        where a.ficha_id = f.id and a.status = 'pendente' order by a.ordem limit 1),
        'situacao', case
          when f.cancelada_em is not null then 'cancelada'
          when exists (select 1 from public.ficha_aprovacoes a
                       where a.ficha_id = f.id and a.status = 'reprovado' and a.ajuste_solicitado_em is not null) then 'ajuste'
          when exists (select 1 from public.ficha_aprovacoes a
                       where a.ficha_id = f.id and a.status = 'reprovado') then 'reprovada'
          when exists (select 1 from public.ficha_aprovacoes a
                       where a.ficha_id = f.id and a.etapa = 'diretoria' and a.status = 'aprovado') then 'aprovada'
          else 'em_aprovacao' end
      ) as linha
    from public.fichas_clientes f
    where f.id = c.ficha_id or f.cliente_id = c.id
  ) x;

  select coalesce(jsonb_agg(jsonb_build_object(
      'id', k.id, 'tipo', k.tipo, 'ativo', k.ativo, 'data_inicio', k.data_inicio,
      'valor_acordado', k.valor_acordado, 'meses', k.meses,
      'percentual', k.percentual, 'periodicidade', k.periodicidade, 'modalidade', k.modalidade,
      'ficha_codigo', (select f.codigo from public.fichas_clientes f where f.id = k.ficha_id),
      'ficha_tipo', (select f.tipo from public.fichas_clientes f where f.id = k.ficha_id),
      'realizado', (select coalesce(sum(ap.valor), 0) from public.bonificacao_apropriacoes ap
                    where ap.compromisso_id = k.id and ap.estornado_em is null)
    ) order by k.criado_em desc), '[]'::jsonb) into v_bonif
  from public.bonificacao_compromissos k
  where k.cliente_id = c.id;

  return jsonb_build_object(
    'cliente', jsonb_build_object(
      'id', c.id, 'codigo_totvs', c.codigo_totvs, 'razao_social', c.razao_social,
      'nome_fantasia', c.nome_fantasia, 'cnpj_cpf', c.cnpj_cpf, 'cidade', c.cidade, 'estado', c.estado,
      'tabela_preco', (select t.codigo from public.tabelas_preco t where t.id = c.tabela_preco_id)),
    'fichas', v_fichas,
    'bonificacoes', v_bonif);
end
$fn$;

revoke all on function public.mc_historico_fichas_cliente(uuid) from public, anon;
grant execute on function public.mc_historico_fichas_cliente(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 6) Conta Corrente de bonificações: a atualização aprovada gera os compromissos
--    no cliente vinculado (antes só a ficha de origem do cliente gerava)
-- ---------------------------------------------------------------------------
create or replace function public.bonif_v2_sincronizar_ficha(p_ficha_id uuid)
returns void
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
DECLARE f public.fichas_clientes%ROWTYPE; c record;
        v_periodo text; v_modalidade text; v_inicio date; v_aprovada timestamptz;
        v_tem_pct boolean; v_criar boolean;
BEGIN
 SELECT * INTO f FROM public.fichas_clientes WHERE id=p_ficha_id;
 IF NOT FOUND THEN RETURN; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ficha_aprovacoes WHERE ficha_id=p_ficha_id AND etapa='diretoria' AND status='aprovado') THEN RETURN; END IF;
 -- Não adivinhar o cliente por CNPJ; vínculo exclusivo ficha_id (ficha de cliente novo)
 -- ou cliente_id (ficha de atualização).
 FOR c IN SELECT id FROM public.clientes
          WHERE (f.tipo='atualizacao' AND id=f.cliente_id)
             OR (f.tipo IS DISTINCT FROM 'atualizacao' AND ficha_id=p_ficha_id) LOOP
   SELECT MAX(ap.decidido_em) INTO v_aprovada
   FROM public.ficha_aprovacoes ap WHERE ap.ficha_id=p_ficha_id AND ap.etapa='diretoria' AND ap.status='aprovado';
   v_inicio := date_trunc('month',COALESCE(v_aprovada,now()))::date;
   IF COALESCE(f.verba_introducao,0) > 0 AND (CASE WHEN btrim(f.duracao_verba::text) ~ '^[0-9]{1,3}$' THEN f.duracao_verba::integer BETWEEN 1 AND 120 ELSE false END) THEN
     INSERT INTO public.bonificacao_compromissos(cliente_id,ficha_id,tipo,valor_acordado,meses,data_inicio)
     VALUES(c.id,f.id,'introducao',f.verba_introducao,f.duracao_verba::integer,v_inicio)
     ON CONFLICT (ficha_id,tipo) WHERE ficha_id IS NOT NULL DO NOTHING;
   END IF;
   v_tem_pct := COALESCE(f.bonificacao_percentual,0) BETWEEN 0.01 AND 100;
   v_periodo := CASE f.bonificacao_periodicidade
     WHEN 'Mensal' THEN 'mensal' WHEN '1 Pedido do mês' THEN 'mensal'
     WHEN 'Bonificação única' THEN 'unica' WHEN '1 parcela' THEN 'unica'
     ELSE 'todos' END;
   v_modalidade := CASE WHEN f.bonificacao_modalidade IN ('Desconto','Desconto financeiro') THEN 'Desconto' ELSE 'Produto' END;
   v_criar := v_tem_pct;
   -- Atualização: a negociação (%) informada substitui a que estava vigente.
   -- Igual à vigente: nada muda. Diferente (ou zerada): a anterior é encerrada.
   -- Só alcança compromissos criados antes da aprovação desta ficha, para que uma
   -- nova sincronização da mesma ficha nunca encerre uma negociação posterior.
   IF f.tipo='atualizacao'
      AND NOT EXISTS(SELECT 1 FROM public.bonificacao_compromissos k WHERE k.ficha_id=f.id AND k.tipo='negociacao') THEN
     IF v_tem_pct AND EXISTS(
          SELECT 1 FROM public.bonificacao_compromissos k
          WHERE k.cliente_id=c.id AND k.tipo='negociacao' AND k.ativo
            AND k.percentual=f.bonificacao_percentual AND k.periodicidade=v_periodo AND k.modalidade=v_modalidade) THEN
       v_criar := false;
     ELSE
       UPDATE public.bonificacao_compromissos k SET ativo=false
       WHERE k.cliente_id=c.id AND k.tipo='negociacao' AND k.ativo
         AND k.criado_em < COALESCE(v_aprovada,now());
     END IF;
   END IF;
   IF v_criar THEN
     INSERT INTO public.bonificacao_compromissos
       (cliente_id,ficha_id,tipo,percentual,periodicidade,modalidade,faturamento_previsto,kg_previsto_mes,data_inicio)
     VALUES(c.id,f.id,'negociacao',f.bonificacao_percentual,v_periodo,v_modalidade,
       COALESCE(f.faturamento_previsto,0),COALESCE(f.consumo_previsto,0)*0.080*26,v_inicio)
     ON CONFLICT (ficha_id,tipo) WHERE ficha_id IS NOT NULL DO NOTHING;
   END IF;
 END LOOP;
END;
$fn$;

-- ---------------------------------------------------------------------------
-- 7) Tabela de preço do cliente ao aprovar a atualização
-- ---------------------------------------------------------------------------
create or replace function public.mc_aplicar_ficha_atualizacao()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  f public.fichas_clientes%rowtype;
  v_atual uuid;
  v_qtd integer;
  v_tabela uuid;
  v_pendente boolean := false;
begin
  if new.etapa <> 'diretoria' or new.status <> 'aprovado' or old.status is not distinct from new.status then
    return new;
  end if;
  select * into f from public.fichas_clientes where id = new.ficha_id;
  if not found or f.tipo <> 'atualizacao' or f.cliente_id is null or f.preco_kg is null or f.preco_kg <= 0 then
    return new;
  end if;

  select c.tabela_preco_id into v_atual from public.clientes c where c.id = f.cliente_id;

  -- Mesma regra da ficha de cliente novo: tabelas ativas em que o Francês (10000122,
  -- pacote de 8 kg) custa o preço por kg negociado.
  select count(distinct t.id), (array_agg(distinct t.id))[1],
         coalesce(bool_or(t.id = v_atual), false)
    into v_qtd, v_tabela, v_pendente   -- v_pendente guarda, por ora, "a tabela atual já serve"
  from public.tabelas_preco t
  join public.tabela_preco_itens i on i.tabela_id = t.id
  join public.produtos p on p.id = i.produto_id
  where p.codigo = '10000122' and t.ativo is true
    and round(i.preco_unitario::numeric, 2) = round(f.preco_kg * 8, 2);

  if v_pendente then
    v_pendente := false;                       -- a tabela atual do cliente já tem esse preço
  elsif v_qtd = 1 then
    update public.clientes set tabela_preco_id = v_tabela where id = f.cliente_id;
    v_pendente := false;
  else
    v_pendente := true;                        -- nenhuma ou mais de uma: Adm. de Vendas define
  end if;

  update public.fichas_clientes set tabela_preco_pendente = v_pendente
  where id = f.id and tabela_preco_pendente is distinct from v_pendente;
  return new;
end
$fn$;

drop trigger if exists zzz_mc_aplicar_ficha_atualizacao on public.ficha_aprovacoes;
create trigger zzz_mc_aplicar_ficha_atualizacao
  after update of status on public.ficha_aprovacoes
  for each row execute function public.mc_aplicar_ficha_atualizacao();

-- Quando a tabela do cliente é definida (pela Adm. de Vendas ou pela regra acima),
-- a pendência das fichas de atualização dele é baixada.
create or replace function public.mc_baixar_tabela_pendente_ficha()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
begin
  if new.tabela_preco_id is distinct from old.tabela_preco_id and new.tabela_preco_id is not null then
    update public.fichas_clientes set tabela_preco_pendente = false
    where cliente_id = new.id and tabela_preco_pendente;
  end if;
  return new;
end
$fn$;

drop trigger if exists trg_mc_baixar_tabela_pendente_ficha on public.clientes;
create trigger trg_mc_baixar_tabela_pendente_ficha
  after update of tabela_preco_id on public.clientes
  for each row execute function public.mc_baixar_tabela_pendente_ficha();

revoke all on function public.mc_proteger_ficha_atualizacao() from public, anon;
revoke all on function public.mc_aplicar_ficha_atualizacao() from public, anon;
revoke all on function public.mc_baixar_tabela_pendente_ficha() from public, anon;
