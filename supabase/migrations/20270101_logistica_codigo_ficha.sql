-- Logística — Fichas e Rotas: código da ficha (FIC-...) para a coluna "Ficha".
-- A Logística não lê fichas_clientes; a tela mostrava o início do identificador interno.
-- Só consulta; idempotente.
begin;

create or replace function public.mc_logistica_codigos_fichas()
returns table(ficha_id uuid, codigo text)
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
    select f.id, f.codigo::text
      from public.fichas_clientes f
     where exists (select 1 from public.logistica_fichas l where l.ficha_id = f.id);
end $$;

revoke all on function public.mc_logistica_codigos_fichas() from public, anon;
grant execute on function public.mc_logistica_codigos_fichas() to authenticated;

notify pgrst, 'reload schema';
commit;
