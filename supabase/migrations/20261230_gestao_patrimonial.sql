-- Gestão Patrimonial (Comodatos): auditoria de inventário de equipamentos por cliente.
--  * saldo possível por cliente, importado pelo Administrador (base comparativa);
--  * contagem em campo (na visita técnica ou avulsa), com foto de cada equipamento;
--  * painel comparando o saldo importado com a última contagem enviada.
-- Fase de testes: tudo restrito ao Administrador (funções gp_pode_gerir e gp_pode_contar).
-- Só cria objetos novos; pode ser executada mais de uma vez.
begin;

create table if not exists public.gp_cargas (
  id uuid primary key default gen_random_uuid(),
  arquivo text,
  linhas integer not null default 0,
  clientes integer not null default 0,
  nao_localizadas integer not null default 0,
  criado_por uuid not null references public.usuarios(id),
  criado_em timestamptz not null default now()
);

create table if not exists public.gp_produtos (
  codigo text primary key,
  nome text not null,
  controla_patrimonio boolean not null default true,
  atualizado_em timestamptz not null default now()
);

create table if not exists public.gp_saldo (
  id uuid primary key default gen_random_uuid(),
  carga_id uuid not null references public.gp_cargas(id),
  cliente_id uuid not null references public.clientes(id),
  produto_codigo text not null,
  produto_nome text not null,
  patrimonio text,
  quantidade numeric not null check (quantidade > 0),
  criado_em timestamptz not null default now()
);
create index if not exists gp_saldo_cliente_idx on public.gp_saldo(cliente_id);

create table if not exists public.gp_contagens (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references public.clientes(id),
  visita_id uuid references public.visitas_tecnicas(id),
  status text not null default 'rascunho' check (status in ('rascunho','enviada')),
  sem_equipamentos boolean not null default false,
  observacao text,
  latitude double precision,
  longitude double precision,
  contado_por uuid not null references public.usuarios(id),
  iniciado_em timestamptz not null default now(),
  enviado_em timestamptz
);
create index if not exists gp_contagens_cliente_idx on public.gp_contagens(cliente_id, enviado_em desc);

create table if not exists public.gp_contagem_itens (
  id uuid primary key default gen_random_uuid(),
  contagem_id uuid not null references public.gp_contagens(id) on delete cascade,
  ordem integer not null,
  produto_codigo text,
  descricao text not null,
  patrimonio text,
  sem_plaqueta boolean not null default false,
  quantidade numeric not null check (quantidade > 0),
  observacao text
);
create index if not exists gp_contagem_itens_contagem_idx on public.gp_contagem_itens(contagem_id);

create table if not exists public.gp_contagem_fotos (
  item_id uuid primary key references public.gp_contagem_itens(id) on delete cascade,
  foto_jpeg text not null,
  criado_em timestamptz not null default now()
);

-- Acesso somente pelas funções abaixo.
alter table public.gp_cargas enable row level security;
alter table public.gp_produtos enable row level security;
alter table public.gp_saldo enable row level security;
alter table public.gp_contagens enable row level security;
alter table public.gp_contagem_itens enable row level security;
alter table public.gp_contagem_fotos enable row level security;
revoke all on public.gp_cargas, public.gp_produtos, public.gp_saldo, public.gp_contagens,
  public.gp_contagem_itens, public.gp_contagem_fotos from public, anon, authenticated;

-- Quem administra o módulo e quem pode contar. Fase de testes: somente o Administrador.
create or replace function public.gp_pode_gerir() returns boolean
language sql stable security definer set search_path = public, pg_temp
as $$
  select exists (select 1 from public.usuarios u where u.id = auth.uid() and u.ativo and u.papel::text = 'admin');
$$;

create or replace function public.gp_pode_contar() returns boolean
language sql stable security definer set search_path = public, pg_temp
as $$
  select exists (select 1 from public.usuarios u where u.id = auth.uid() and u.ativo and u.papel::text = 'admin');
$$;

-- Assadeira e esteira são contadas só por quantidade (não têm patrimônio).
create or replace function public.gp_controla_patrimonio(p_nome text) returns boolean
language sql immutable set search_path = public, pg_temp
as $$
  select upper(btrim(translate(coalesce(p_nome, ''),
    'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ', 'aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC'))) !~ '^(ASSADEIRA|ESTEIRA)';
$$;

-- Importação do saldo possível. p_gravar = false só confere o arquivo.
-- Linha: codigo_cliente, cnpj, produto_codigo, produto_nome, patrimonio (se houver), quantidade (vazio = 1).
-- O saldo dos clientes presentes no arquivo é substituído; os demais clientes não mudam.
create or replace function public.gp_importar_saldo(p_arquivo text, p_linhas jsonb, p_gravar boolean)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_carga uuid;
  v_res jsonb;
  v_norm jsonb;
  v_n integer;
begin
  if not public.gp_pode_gerir() then raise exception 'Importação restrita ao Administrador.'; end if;
  if p_linhas is null or jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then
    raise exception 'Arquivo sem linhas.';
  end if;
  if jsonb_array_length(p_linhas) > 20000 then raise exception 'Importe no máximo 20.000 linhas por arquivo.'; end if;

  with bruto as (
    select o.n::integer as linha,
      nullif(btrim(o.j->>'codigo_cliente'), '') as cod,
      nullif(regexp_replace(coalesce(o.j->>'cnpj', ''), '\D', '', 'g'), '') as cnpj,
      nullif(upper(btrim(o.j->>'produto_codigo')), '') as pc,
      nullif(upper(btrim(o.j->>'produto_nome')), '') as pn,
      nullif(upper(btrim(o.j->>'patrimonio')), '') as pat,
      nullif(replace(btrim(coalesce(o.j->>'quantidade', '')), ',', '.'), '') as q
    from jsonb_array_elements(p_linhas) with ordinality o(j, n)
  ), cli as (
    select c.id, c.codigo_totvs,
      regexp_replace(coalesce(c.cnpj_cpf, ''), '\D', '', 'g') as doc,
      count(*) over (partition by c.codigo_totvs) as n_cod
    from public.clientes c where c.codigo_totvs is not null
  ), loc as (
    select b.*,
      case when b.q is null then 1::numeric when b.q ~ '^\d+(\.\d+)?$' then b.q::numeric end as qtd,
      coalesce(
        (select c.id from cli c where c.codigo_totvs = lpad(b.cod, 6, '0') and c.n_cod = 1),
        (select c.id from cli c where c.codigo_totvs = lpad(b.cod, 6, '0') and c.doc = b.cnpj limit 1),
        (select min(c.id::text)::uuid from cli c where b.cod is null and c.doc = b.cnpj having count(*) = 1)
      ) as cliente_id
    from bruto b
  )
  select jsonb_agg(jsonb_build_object('linha', l.linha, 'cod', l.cod, 'cnpj', l.cnpj, 'pc', l.pc, 'pn', l.pn, 'pat', l.pat,
    'qtd', l.qtd, 'cliente_id', l.cliente_id, 'erro', case
      when l.cod is null and l.cnpj is null then 'Sem código nem CNPJ do cliente'
      when l.pc is null or l.pn is null then 'Sem código ou nome do produto'
      when l.qtd is null or l.qtd <= 0 then 'Quantidade inválida'
      when l.pat is not null and l.qtd <> 1 then 'Linha com patrimônio deve ter quantidade 1'
      when l.cliente_id is null then 'Cliente não localizado'
    end))
  into v_norm from loc l;

  select jsonb_build_object(
    'linhas', count(*),
    'validas', count(*) filter (where erro is null),
    'clientes', count(distinct cliente_id) filter (where erro is null),
    'unidades', coalesce(sum(qtd) filter (where erro is null), 0),
    'com_patrimonio', count(*) filter (where erro is null and pat is not null),
    'patrimonios_repetidos', (select count(*) from (select pat from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text) where erro is null and pat is not null group by pat having count(*) > 1) r),
    'produtos', (select count(distinct pc) from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text) where erro is null),
    'clientes_ja_com_saldo', (select count(distinct s.cliente_id) from public.gp_saldo s where s.cliente_id in (select cliente_id from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text) where erro is null)),
    'erros', coalesce((select jsonb_agg(jsonb_build_object('linha', linha + 1, 'codigo_cliente', cod, 'cnpj', cnpj, 'produto', pc, 'motivo', erro) order by linha)
      from (select * from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text) where erro is not null order by linha limit 500) e), '[]'::jsonb),
    'total_erros', count(*) filter (where erro is not null)
  ) into v_res from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text);

  if not coalesce(p_gravar, false) then return v_res || jsonb_build_object('gravado', false); end if;
  if (v_res->>'validas')::integer = 0 then raise exception 'Nenhuma linha válida para importar.'; end if;

  insert into public.gp_cargas (arquivo, linhas, clientes, nao_localizadas, criado_por)
  values (left(p_arquivo, 200), (v_res->>'validas')::integer, (v_res->>'clientes')::integer, (v_res->>'total_erros')::integer, auth.uid())
  returning id into v_carga;

  insert into public.gp_produtos (codigo, nome, controla_patrimonio)
  select distinct on (pc) pc, pn, public.gp_controla_patrimonio(pn) from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text) where erro is null order by pc, linha desc
  on conflict (codigo) do update set nome = excluded.nome, atualizado_em = now();

  delete from public.gp_saldo s where s.cliente_id in (select cliente_id from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text) where erro is null);
  get diagnostics v_n = row_count;

  insert into public.gp_saldo (carga_id, cliente_id, produto_codigo, produto_nome, patrimonio, quantidade)
  select v_carga, cliente_id, pc, pn, pat, qtd from jsonb_to_recordset(v_norm) as t(linha integer, cod text, cnpj text, pc text, pn text, pat text, qtd numeric, cliente_id uuid, erro text) where erro is null order by linha;

  return v_res || jsonb_build_object('gravado', true, 'carga_id', v_carga, 'linhas_substituidas', v_n);
end;
$$;

-- Itens da última contagem enviada de cada cliente.
create or replace function public.gp_ultima_contagem(p_cliente uuid) returns uuid
language sql stable security definer set search_path = public, pg_temp
as $$
  select c.id from public.gp_contagens c
  where c.cliente_id = p_cliente and c.status = 'enviada'
  order by c.enviado_em desc limit 1;
$$;

-- Painel: um registro por cliente com saldo importado ou contagem enviada.
create or replace function public.gp_painel() returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare v jsonb;
begin
  if not public.gp_pode_gerir() then raise exception 'Consulta restrita ao Administrador.'; end if;
  with ult as (
    select distinct on (c.cliente_id) c.id, c.cliente_id, c.enviado_em, c.contado_por, c.sem_equipamentos
    from public.gp_contagens c where c.status = 'enviada' order by c.cliente_id, c.enviado_em desc
  ), sal as (
    select s.cliente_id, coalesce(s.produto_codigo, '') as k, sum(s.quantidade) as q from public.gp_saldo s group by 1, 2
  ), con as (
    select u.cliente_id, coalesce(i.produto_codigo, 'OUTRO:' || upper(btrim(i.descricao))) as k, sum(i.quantidade) as q
    from ult u join public.gp_contagem_itens i on i.contagem_id = u.id group by 1, 2
  ), cmp as (
    select coalesce(s.cliente_id, c.cliente_id) as cliente_id,
      coalesce(sum(s.q), 0) as saldo, coalesce(sum(c.q), 0) as contado,
      count(*) filter (where coalesce(s.q, 0) <> coalesce(c.q, 0)) as produtos_divergentes
    from sal s full join con c on c.cliente_id = s.cliente_id and c.k = s.k group by 1
  ), pat as (
    select x.cliente_id,
      count(*) filter (where x.esperado and not x.achado) as pat_faltando,
      count(*) filter (where x.achado and not x.esperado) as pat_sobrando
    from (
      select coalesce(a.cliente_id, b.cliente_id) as cliente_id, a.patrimonio is not null as esperado, b.patrimonio is not null as achado
      from (select distinct cliente_id, patrimonio from public.gp_saldo where patrimonio is not null) a
      full join (select distinct u.cliente_id, upper(btrim(i.patrimonio)) as patrimonio
        from ult u join public.gp_contagem_itens i on i.contagem_id = u.id where nullif(btrim(i.patrimonio), '') is not null) b
        on b.cliente_id = a.cliente_id and b.patrimonio = a.patrimonio
    ) x group by 1
  ), base as (
    select cl.id, cl.codigo_totvs, cl.razao_social, cl.nome_fantasia, cl.cidade, cl.estado,
      coalesce(m.saldo, 0) as saldo, coalesce(m.contado, 0) as contado,
      u.id as contagem_id, u.enviado_em, us.nome as contado_por,
      case when u.id is null then 'nao_contado'
        when coalesce(m.produtos_divergentes, 0) = 0 and coalesce(p.pat_faltando, 0) = 0 and coalesce(p.pat_sobrando, 0) = 0 then 'confere'
        else 'divergente' end as situacao,
      coalesce(m.produtos_divergentes, 0) as produtos_divergentes,
      coalesce(p.pat_faltando, 0) as pat_faltando, coalesce(p.pat_sobrando, 0) as pat_sobrando
    from (select cliente_id from public.gp_saldo union select cliente_id from ult) ids
    join public.clientes cl on cl.id = ids.cliente_id
    left join cmp m on m.cliente_id = cl.id
    left join pat p on p.cliente_id = cl.id
    left join ult u on u.cliente_id = cl.id
    left join public.usuarios us on us.id = u.contado_por
  )
  select jsonb_build_object(
    'clientes', coalesce(jsonb_agg(to_jsonb(b) order by b.razao_social), '[]'::jsonb),
    'ultima_carga', (select to_jsonb(g) from (select c.arquivo, c.criado_em, c.linhas, c.clientes, u.nome as por
      from public.gp_cargas c left join public.usuarios u on u.id = c.criado_por order by c.criado_em desc limit 1) g)
  ) into v from base b;
  return v;
end;
$$;

-- Detalhe de um cliente: saldo, última contagem, comparação e histórico.
create or replace function public.gp_cliente(p_cliente uuid) returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare v_ult uuid := public.gp_ultima_contagem(p_cliente);
begin
  if not public.gp_pode_gerir() then raise exception 'Consulta restrita ao Administrador.'; end if;
  return jsonb_build_object(
    'cliente', (select jsonb_build_object('id', c.id, 'codigo_totvs', c.codigo_totvs, 'razao_social', c.razao_social,
      'nome_fantasia', c.nome_fantasia, 'cnpj_cpf', c.cnpj_cpf, 'cidade', c.cidade, 'estado', c.estado) from public.clientes c where c.id = p_cliente),
    'saldo', coalesce((select jsonb_agg(jsonb_build_object('produto_codigo', s.produto_codigo, 'produto_nome', s.produto_nome,
      'patrimonio', s.patrimonio, 'quantidade', s.quantidade) order by s.produto_nome, s.patrimonio) from public.gp_saldo s where s.cliente_id = p_cliente), '[]'::jsonb),
    'contagem', (select jsonb_build_object('id', c.id, 'enviado_em', c.enviado_em, 'por', u.nome, 'observacao', c.observacao,
      'sem_equipamentos', c.sem_equipamentos, 'visita_id', c.visita_id, 'latitude', c.latitude, 'longitude', c.longitude,
      'itens', coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'produto_codigo', i.produto_codigo, 'descricao', i.descricao,
        'patrimonio', i.patrimonio, 'sem_plaqueta', i.sem_plaqueta, 'quantidade', i.quantidade, 'observacao', i.observacao,
        'tem_foto', exists (select 1 from public.gp_contagem_fotos f where f.item_id = i.id)) order by i.ordem)
        from public.gp_contagem_itens i where i.contagem_id = c.id), '[]'::jsonb))
      from public.gp_contagens c left join public.usuarios u on u.id = c.contado_por where c.id = v_ult),
    'comparativo', coalesce((
      select jsonb_agg(jsonb_build_object('produto', x.nome, 'saldo', x.saldo, 'contado', x.contado, 'diferenca', x.contado - x.saldo) order by x.nome)
      from (
        select coalesce(s.nome, c.nome) as nome, coalesce(s.q, 0) as saldo, coalesce(c.q, 0) as contado
        from (select produto_codigo as k, max(produto_nome) as nome, sum(quantidade) as q from public.gp_saldo where cliente_id = p_cliente group by 1) s
        full join (select coalesce(i.produto_codigo, 'OUTRO:' || upper(btrim(i.descricao))) as k, max(i.descricao) as nome, sum(i.quantidade) as q
          from public.gp_contagem_itens i where i.contagem_id = v_ult group by 1) c on c.k = s.k
      ) x), '[]'::jsonb),
    'patrimonios', coalesce((
      select jsonb_agg(jsonb_build_object('patrimonio', coalesce(a.patrimonio, b.patrimonio), 'produto', coalesce(a.produto_nome, b.descricao),
        'situacao', case when a.patrimonio is not null and b.patrimonio is not null then 'confere'
          when a.patrimonio is not null then 'faltando' else 'sobrando' end) order by coalesce(a.patrimonio, b.patrimonio))
      from (select distinct on (patrimonio) patrimonio, produto_nome from public.gp_saldo where cliente_id = p_cliente and patrimonio is not null order by patrimonio) a
      full join (select distinct on (upper(btrim(i.patrimonio))) upper(btrim(i.patrimonio)) as patrimonio, i.descricao
        from public.gp_contagem_itens i where i.contagem_id = v_ult and nullif(btrim(i.patrimonio), '') is not null order by 1) b
        on b.patrimonio = a.patrimonio), '[]'::jsonb),
    'historico', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'enviado_em', c.enviado_em, 'por', u.nome,
        'unidades', (select coalesce(sum(i.quantidade), 0) from public.gp_contagem_itens i where i.contagem_id = c.id)) order by c.enviado_em desc)
      from public.gp_contagens c left join public.usuarios u on u.id = c.contado_por
      where c.cliente_id = p_cliente and c.status = 'enviada'), '[]'::jsonb)
  );
end;
$$;

create or replace function public.gp_foto_item(p_item uuid) returns text
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
begin
  if not public.gp_pode_gerir() then raise exception 'Consulta restrita ao Administrador.'; end if;
  return (select f.foto_jpeg from public.gp_contagem_fotos f where f.item_id = p_item);
end;
$$;

-- Lista de equipamentos para a contagem (o saldo esperado NÃO é mostrado a quem conta).
create or replace function public.gp_produtos_contagem() returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
begin
  if not public.gp_pode_contar() then raise exception 'Contagem de equipamentos ainda não liberada para o seu perfil.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('codigo', p.codigo, 'nome', p.nome, 'controla_patrimonio', p.controla_patrimonio) order by p.nome)
    from public.gp_produtos p), '[]'::jsonb);
end;
$$;

-- Busca de clientes para a contagem avulsa.
create or replace function public.gp_buscar_clientes(p_busca text) returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare v text := btrim(coalesce(p_busca, ''));
begin
  if not public.gp_pode_contar() then raise exception 'Contagem de equipamentos ainda não liberada para o seu perfil.'; end if;
  if length(v) < 3 then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(to_jsonb(x)) from (
    select c.id, c.codigo_totvs, c.razao_social, c.nome_fantasia, c.cidade, c.estado,
      (select max(g.enviado_em) from public.gp_contagens g where g.cliente_id = c.id and g.status = 'enviada') as ultima_contagem
    from public.clientes c
    where c.codigo_totvs = lpad(v, 6, '0') or c.razao_social ilike '%' || v || '%' or c.nome_fantasia ilike '%' || v || '%'
      or (length(regexp_replace(v, '\D', '', 'g')) >= 8 and regexp_replace(coalesce(c.cnpj_cpf, ''), '\D', '', 'g') like regexp_replace(v, '\D', '', 'g') || '%')
    order by c.razao_social limit 30) x), '[]'::jsonb);
end;
$$;

-- Contagem em três passos, para funcionar bem no celular: abre o rascunho com os itens,
-- envia uma foto por vez e conclui. Só a contagem concluída vale como inventário.
create or replace function public.gp_abrir_contagem(
  p_cliente uuid, p_visita uuid, p_itens jsonb, p_observacao text,
  p_latitude double precision, p_longitude double precision, p_sem_equipamentos boolean
) returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_id uuid;
  v_sem boolean := coalesce(p_sem_equipamentos, false);
  v_n integer := case when p_itens is null or jsonb_typeof(p_itens) <> 'array' then 0 else jsonb_array_length(p_itens) end;
begin
  if not public.gp_pode_contar() then raise exception 'Contagem de equipamentos ainda não liberada para o seu perfil.'; end if;
  if not exists (select 1 from public.clientes c where c.id = p_cliente) then raise exception 'Cliente não encontrado.'; end if;
  if p_visita is not null and not exists (select 1 from public.visitas_tecnicas v where v.id = p_visita and v.cliente_id = p_cliente) then
    raise exception 'A visita informada não é deste cliente.';
  end if;
  if v_sem and v_n > 0 then raise exception 'Marque "cliente sem equipamentos" somente quando não houver nenhum item.'; end if;
  if not v_sem and v_n = 0 then raise exception 'Lance pelo menos um equipamento ou marque que o cliente não tem equipamentos.'; end if;
  if v_n > 200 then raise exception 'Máximo de 200 linhas por contagem.'; end if;

  if exists (
    select 1 from jsonb_array_elements(coalesce(p_itens, '[]'::jsonb)) j
    left join public.gp_produtos p on p.codigo = nullif(btrim(j->>'produto_codigo'), '')
    where nullif(btrim(j->>'descricao'), '') is null
      or (nullif(btrim(j->>'produto_codigo'), '') is not null and p.codigo is null)
      or not coalesce((j->>'quantidade') ~ '^\d+(\.\d+)?$' and (j->>'quantidade')::numeric > 0, false)
  ) then raise exception 'Confira os itens: equipamento e quantidade são obrigatórios.'; end if;
  if exists (
    select 1 from jsonb_array_elements(coalesce(p_itens, '[]'::jsonb)) j
    where nullif(btrim(j->>'patrimonio'), '') is not null and (j->>'quantidade')::numeric <> 1
  ) then raise exception 'Linha com patrimônio deve ter quantidade 1.'; end if;
  if exists (
    select 1 from jsonb_array_elements(coalesce(p_itens, '[]'::jsonb)) j
    left join public.gp_produtos p on p.codigo = nullif(btrim(j->>'produto_codigo'), '')
    where coalesce(p.controla_patrimonio, public.gp_controla_patrimonio(j->>'descricao'))
      and nullif(btrim(j->>'patrimonio'), '') is null and not coalesce((j->>'sem_plaqueta')::boolean, false)
  ) then raise exception 'Informe o patrimônio de cada equipamento ou marque "sem plaqueta / ilegível".'; end if;
  if exists (
    select 1 from jsonb_array_elements(coalesce(p_itens, '[]'::jsonb)) j
    where nullif(btrim(j->>'patrimonio'), '') is not null group by upper(btrim(j->>'patrimonio')) having count(*) > 1
  ) then raise exception 'O mesmo patrimônio foi lançado mais de uma vez.'; end if;

  insert into public.gp_contagens (cliente_id, visita_id, sem_equipamentos, observacao, latitude, longitude, contado_por)
  values (p_cliente, p_visita, v_sem, nullif(btrim(p_observacao), ''), p_latitude, p_longitude, auth.uid())
  returning id into v_id;

  insert into public.gp_contagem_itens (contagem_id, ordem, produto_codigo, descricao, patrimonio, sem_plaqueta, quantidade, observacao)
  select v_id, o.n::integer, nullif(btrim(o.j->>'produto_codigo'), ''), upper(btrim(o.j->>'descricao')),
    nullif(upper(btrim(o.j->>'patrimonio')), ''),
    nullif(btrim(o.j->>'patrimonio'), '') is null and coalesce((o.j->>'sem_plaqueta')::boolean, false),
    (o.j->>'quantidade')::numeric, nullif(btrim(o.j->>'observacao'), '')
  from jsonb_array_elements(coalesce(p_itens, '[]'::jsonb)) with ordinality o(j, n);

  return jsonb_build_object('contagem_id', v_id,
    'itens', coalesce((select jsonb_agg(i.id order by i.ordem) from public.gp_contagem_itens i where i.contagem_id = v_id), '[]'::jsonb));
end;
$$;

create or replace function public.gp_anexar_foto_contagem(p_item uuid, p_foto text) returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  if not public.gp_pode_contar() then raise exception 'Contagem de equipamentos ainda não liberada para o seu perfil.'; end if;
  if not exists (select 1 from public.gp_contagem_itens i join public.gp_contagens c on c.id = i.contagem_id
    where i.id = p_item and c.status = 'rascunho' and c.contado_por = auth.uid()) then
    raise exception 'Item de contagem não encontrado ou contagem já enviada.';
  end if;
  if p_foto is null or p_foto not like 'data:image/jpeg;base64,%' or length(p_foto) > 400000 then
    raise exception 'Foto inválida ou grande demais.';
  end if;
  insert into public.gp_contagem_fotos (item_id, foto_jpeg) values (p_item, p_foto)
  on conflict (item_id) do update set foto_jpeg = excluded.foto_jpeg, criado_em = now();
end;
$$;

create or replace function public.gp_concluir_contagem(p_contagem uuid) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare v_c public.gp_contagens%rowtype;
begin
  if not public.gp_pode_contar() then raise exception 'Contagem de equipamentos ainda não liberada para o seu perfil.'; end if;
  select * into v_c from public.gp_contagens where id = p_contagem and contado_por = auth.uid() for update;
  if not found then raise exception 'Contagem não encontrada.'; end if;
  if v_c.status = 'enviada' then return jsonb_build_object('contagem_id', v_c.id, 'enviado_em', v_c.enviado_em); end if;
  if exists (select 1 from public.gp_contagem_itens i where i.contagem_id = v_c.id
    and not exists (select 1 from public.gp_contagem_fotos f where f.item_id = i.id)) then
    raise exception 'Falta a foto de um ou mais equipamentos.';
  end if;
  update public.gp_contagens set status = 'enviada', enviado_em = now() where id = v_c.id returning enviado_em into v_c.enviado_em;
  return jsonb_build_object('contagem_id', v_c.id, 'enviado_em', v_c.enviado_em);
end;
$$;

revoke all on function public.gp_pode_gerir(), public.gp_pode_contar(), public.gp_controla_patrimonio(text),
  public.gp_importar_saldo(text, jsonb, boolean), public.gp_ultima_contagem(uuid), public.gp_painel(), public.gp_cliente(uuid),
  public.gp_foto_item(uuid), public.gp_produtos_contagem(), public.gp_buscar_clientes(text),
  public.gp_abrir_contagem(uuid, uuid, jsonb, text, double precision, double precision, boolean),
  public.gp_anexar_foto_contagem(uuid, text), public.gp_concluir_contagem(uuid) from public, anon;
revoke all on function public.gp_ultima_contagem(uuid) from authenticated;
grant execute on function public.gp_pode_gerir(), public.gp_pode_contar(),
  public.gp_importar_saldo(text, jsonb, boolean), public.gp_painel(), public.gp_cliente(uuid),
  public.gp_foto_item(uuid), public.gp_produtos_contagem(), public.gp_buscar_clientes(text),
  public.gp_abrir_contagem(uuid, uuid, jsonb, text, double precision, double precision, boolean),
  public.gp_anexar_foto_contagem(uuid, text), public.gp_concluir_contagem(uuid) to authenticated;

notify pgrst, 'reload schema';
commit;
