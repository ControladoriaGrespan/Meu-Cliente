-- Logística — Fichas e Rotas acompanha a situação da ficha:
--   em aprovação -> aparece na fila, mas a rota só pode ser salva depois da aprovação;
--   aprovada     -> a rota salva vale para a Logística e para o cadastro do cliente (Adm de Vendas);
--   reprovada ou cancelada -> sai da fila e a rota planejada sai do cadastro do cliente.
-- Idempotente; o planejamento em logistica_fichas não é apagado.
begin;

-- Situação da ficha, pela mesma regra das telas: cancelada, reprovada, aprovada ou em aprovação.
create or replace function public.mc_logistica_situacao_ficha(p_ficha uuid)
returns text
language sql
stable security definer
set search_path to 'public', 'pg_temp'
as $$
  select case
    when (select f.cancelada_em from public.fichas_clientes f where f.id = p_ficha) is not null then 'cancelada'
    when exists (select 1 from public.ficha_aprovacoes a where a.ficha_id = p_ficha and a.status = 'reprovado') then 'reprovada'
    when exists (select 1 from public.ficha_aprovacoes a where a.ficha_id = p_ficha and a.status = 'aprovado')
     and not exists (select 1 from public.ficha_aprovacoes a where a.ficha_id = p_ficha and a.status not in ('aprovado', 'nao_aplica')) then 'aprovada'
    else 'em_aprovacao'
  end;
$$;

-- Rota só é salva para ficha aprovada.
create or replace function public.mc_logistica_exigir_ficha_aprovada()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_situacao text;
begin
  if new.status is distinct from 'vinculado' then return new; end if;
  if tg_op = 'UPDATE' and old.status = 'vinculado' and new.rotas_ids is not distinct from old.rotas_ids then return new; end if;
  v_situacao := public.mc_logistica_situacao_ficha(new.ficha_id);
  if v_situacao = 'aprovada' then return new; end if;
  raise exception '%', case v_situacao
    when 'cancelada' then 'Esta ficha foi cancelada: não é possível salvar rota.'
    when 'reprovada' then 'Esta ficha foi reprovada: não é possível salvar rota.'
    else 'A ficha ainda está em aprovação. A rota só pode ser salva depois da aprovação da Diretoria.' end;
end $$;

create or replace trigger aaa_mc_logistica_exigir_ficha_aprovada
  before insert or update of rotas_ids, status on public.logistica_fichas
  for each row execute function public.mc_logistica_exigir_ficha_aprovada();

-- Ao salvar as rotas de uma ficha aprovada, as rotas do cliente passam a ser as da Logística.
create or replace function public.mc_logistica_sincronizar_rotas()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_cliente uuid;
  v_rotas uuid[];
begin
  if new.status is distinct from 'vinculado' then return new; end if;
  if public.mc_logistica_situacao_ficha(new.ficha_id) <> 'aprovada' then return new; end if;
  v_cliente := public.mc_logistica_cliente_da_ficha(new.ficha_id, new.cliente_id);
  if v_cliente is null then return new; end if;
  select coalesce(array_agg(r.id), '{}') into v_rotas
    from public.rotas r
   where r.id::text in (select jsonb_array_elements_text(
           case when jsonb_typeof(new.rotas_ids) = 'array' then new.rotas_ids else '[]'::jsonb end));
  if cardinality(v_rotas) = 0 then return new; end if;
  insert into public.cliente_rotas (cliente_id, rota_id, ordem_entrega)
    select v_cliente, x, 1 from unnest(v_rotas) x
    on conflict (cliente_id, rota_id) do nothing;
  delete from public.cliente_rotas cr
   where cr.cliente_id = v_cliente and cr.rota_id <> all (v_rotas);
  return new;
end $$;

-- Cliente ligado à ficha depois do planejamento: recebe as rotas já planejadas, se a ficha está aprovada.
create or replace function public.mc_logistica_rotas_ao_vincular_cliente()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
begin
  if new.ficha_id is null then return new; end if;
  if tg_op = 'UPDATE' and new.ficha_id is not distinct from old.ficha_id then return new; end if;
  if exists (select 1 from public.clientes c where c.ficha_id = new.ficha_id and c.id <> new.id) then return new; end if;
  if public.mc_logistica_situacao_ficha(new.ficha_id) <> 'aprovada' then return new; end if;
  insert into public.cliente_rotas (cliente_id, rota_id, ordem_entrega)
    select new.id, r.id, 1
      from public.logistica_fichas l
      join public.rotas r on r.id::text in (select jsonb_array_elements_text(
             case when jsonb_typeof(l.rotas_ids) = 'array' then l.rotas_ids else '[]'::jsonb end))
     where l.ficha_id = new.ficha_id and l.status = 'vinculado'
    on conflict (cliente_id, rota_id) do nothing;
  return new;
end $$;

-- Quando a situação da ficha muda: aprovada leva a rota planejada ao cliente;
-- reprovada ou cancelada tira do cliente a rota que a Logística planejou.
create or replace function public.mc_logistica_aplicar_situacao_ficha(p_ficha uuid)
returns void
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_fila public.logistica_fichas%rowtype;
  v_cliente uuid;
  v_rotas uuid[];
  v_situacao text;
begin
  select * into v_fila from public.logistica_fichas l where l.ficha_id = p_ficha;
  if not found or v_fila.status is distinct from 'vinculado' then return; end if;
  v_cliente := public.mc_logistica_cliente_da_ficha(v_fila.ficha_id, v_fila.cliente_id);
  if v_cliente is null then return; end if;
  select coalesce(array_agg(r.id), '{}') into v_rotas
    from public.rotas r
   where r.id::text in (select jsonb_array_elements_text(
           case when jsonb_typeof(v_fila.rotas_ids) = 'array' then v_fila.rotas_ids else '[]'::jsonb end));
  if cardinality(v_rotas) = 0 then return; end if;
  v_situacao := public.mc_logistica_situacao_ficha(p_ficha);
  if v_situacao = 'aprovada' then
    insert into public.cliente_rotas (cliente_id, rota_id, ordem_entrega)
      select v_cliente, x, 1 from unnest(v_rotas) x
      on conflict (cliente_id, rota_id) do nothing;
  elsif v_situacao in ('reprovada', 'cancelada') then
    delete from public.cliente_rotas cr
     where cr.cliente_id = v_cliente and cr.rota_id = any (v_rotas);
  end if;
end $$;

create or replace function public.mc_logistica_situacao_ficha_mudou()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
begin
  -- Uma falha aqui nunca pode impedir a aprovação, a reprovação ou o cancelamento da ficha.
  begin
    if tg_table_name = 'fichas_clientes' then
      perform public.mc_logistica_aplicar_situacao_ficha(new.id);
    else
      perform public.mc_logistica_aplicar_situacao_ficha(new.ficha_id);
    end if;
  exception when others then
    raise warning 'mc_logistica_situacao_ficha_mudou: %', sqlerrm;
  end;
  return new;
end $$;

create or replace trigger zzzz_mc_logistica_situacao_ficha
  after update of status on public.ficha_aprovacoes
  for each row when (old.status is distinct from new.status)
  execute function public.mc_logistica_situacao_ficha_mudou();

create or replace trigger zzzz_mc_logistica_situacao_ficha
  after update of cancelada_em on public.fichas_clientes
  for each row when (old.cancelada_em is distinct from new.cancelada_em)
  execute function public.mc_logistica_situacao_ficha_mudou();

-- Para a tela da Logística: situação de cada ficha da fila.
create or replace function public.mc_logistica_situacoes_fichas()
returns table(ficha_id uuid, situacao text)
language plpgsql
stable security definer
set search_path to 'public', 'pg_temp'
as $$
#variable_conflict use_column
begin
  if not public.usuario_acessa_logistica() then
    raise exception 'Acesso restrito à Logística' using errcode = '42501';
  end if;
  return query
    select l.ficha_id, public.mc_logistica_situacao_ficha(l.ficha_id)
      from public.logistica_fichas l;
end $$;

revoke all on function public.mc_logistica_situacao_ficha(uuid) from public, anon, authenticated;
revoke all on function public.mc_logistica_exigir_ficha_aprovada() from public, anon, authenticated;
revoke all on function public.mc_logistica_aplicar_situacao_ficha(uuid) from public, anon, authenticated;
revoke all on function public.mc_logistica_situacao_ficha_mudou() from public, anon, authenticated;
revoke all on function public.mc_logistica_situacoes_fichas() from public, anon;
grant execute on function public.mc_logistica_situacoes_fichas() to authenticated;

-- Acerto do que já existe: fichas com rota planejada que não estão aprovadas
-- (reprovadas, canceladas ou ainda em aprovação) deixam de ter essa rota no cadastro do cliente.
delete from public.cliente_rotas cr
 using public.logistica_fichas l
 where l.status = 'vinculado'
   and public.mc_logistica_situacao_ficha(l.ficha_id) <> 'aprovada'
   and cr.cliente_id = public.mc_logistica_cliente_da_ficha(l.ficha_id, l.cliente_id)
   and cr.rota_id::text in (select jsonb_array_elements_text(
         case when jsonb_typeof(l.rotas_ids) = 'array' then l.rotas_ids else '[]'::jsonb end));

notify pgrst, 'reload schema';
commit;
