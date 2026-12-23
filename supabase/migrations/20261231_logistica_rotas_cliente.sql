-- Logística — Fichas e Rotas: a rota salva pela Logística passa a valer também no
-- cadastro do cliente (cliente_rotas), que é o que o Adm de Vendas usa.
-- Antes, a tela só gravava o planejamento em logistica_fichas, porque a ficha não
-- traz o cliente (o elo é clientes.ficha_id), e o Adm de Vendas cadastrava a rota de novo.
-- Idempotente; não altera o planejamento já salvo.
begin;

-- Cliente da ficha: o informado na fila ou o único cliente ligado à ficha.
create or replace function public.mc_logistica_cliente_da_ficha(p_ficha uuid, p_cliente uuid)
returns uuid
language sql
stable security definer
set search_path to 'public', 'pg_temp'
as $$
  select coalesce(p_cliente,
    (select min(c.id::text)::uuid from public.clientes c where c.ficha_id = p_ficha having count(*) = 1));
$$;

-- Ao salvar as rotas de uma ficha, as rotas do cliente passam a ser as da Logística.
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

create or replace trigger trg_mc_logistica_sincronizar_rotas
  after insert or update of rotas_ids, status on public.logistica_fichas
  for each row execute function public.mc_logistica_sincronizar_rotas();

-- Cliente ligado à ficha depois do planejamento: recebe as rotas já planejadas.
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
  insert into public.cliente_rotas (cliente_id, rota_id, ordem_entrega)
    select new.id, r.id, 1
      from public.logistica_fichas l
      join public.rotas r on r.id::text in (select jsonb_array_elements_text(
             case when jsonb_typeof(l.rotas_ids) = 'array' then l.rotas_ids else '[]'::jsonb end))
     where l.ficha_id = new.ficha_id and l.status = 'vinculado'
    on conflict (cliente_id, rota_id) do nothing;
  return new;
end $$;

create or replace trigger trg_mc_logistica_rotas_ao_vincular_cliente
  after insert or update of ficha_id on public.clientes
  for each row execute function public.mc_logistica_rotas_ao_vincular_cliente();

-- Para a tela da Logística: cliente de cada ficha da fila e as rotas que ele já tem.
create or replace function public.mc_logistica_rotas_clientes()
returns table(ficha_id uuid, cliente_id uuid, rotas uuid[])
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
    select l.ficha_id, x.cid,
           coalesce((select array_agg(cr.rota_id order by cr.rota_id) from public.cliente_rotas cr where cr.cliente_id = x.cid), '{}'::uuid[])
      from public.logistica_fichas l
      cross join lateral (select public.mc_logistica_cliente_da_ficha(l.ficha_id, l.cliente_id) as cid) x
     where x.cid is not null;
end $$;

revoke all on function public.mc_logistica_cliente_da_ficha(uuid, uuid) from public, anon, authenticated;
revoke all on function public.mc_logistica_sincronizar_rotas() from public, anon, authenticated;
revoke all on function public.mc_logistica_rotas_ao_vincular_cliente() from public, anon, authenticated;
revoke all on function public.mc_logistica_rotas_clientes() from public, anon;
grant execute on function public.mc_logistica_rotas_clientes() to authenticated;

-- Planejamentos já salvos: leva as rotas para o cadastro do cliente (só inclui, não remove nada).
insert into public.cliente_rotas (cliente_id, rota_id, ordem_entrega)
  select x.cid, r.id, 1
    from public.logistica_fichas l
    cross join lateral (select public.mc_logistica_cliente_da_ficha(l.ficha_id, l.cliente_id) as cid) x
    join public.rotas r on r.id::text in (select jsonb_array_elements_text(
           case when jsonb_typeof(l.rotas_ids) = 'array' then l.rotas_ids else '[]'::jsonb end))
   where l.status = 'vinculado' and x.cid is not null
  on conflict (cliente_id, rota_id) do nothing;

notify pgrst, 'reload schema';
commit;
