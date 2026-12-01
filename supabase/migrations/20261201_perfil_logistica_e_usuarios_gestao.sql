-- Meu Cliente — Grespan
-- 1) Perfil "Logística": novo papel de usuário, com acesso ao módulo Logística
--    (Fichas e Rotas / Entregas de Equipamentos).
-- 2) O Administrador pode liberar o módulo Logística para qualquer usuário, de qualquer função
--    (a matriz de módulos recusava 'logistica' por causa de uma restrição da tabela).
-- 3) Quem acessa a Logística pode vincular e desvincular clientes das rotas e ler o consumo
--    previsto das fichas que estão na fila da Logística (somente esse dado, sem abrir a ficha).
-- 4) Coluna previsao_kg_mensal em logistica_fichas: a tela já gravava esse campo e ele não existia.
-- 5) Gestão de Adm. de Vendas pode criar usuários (qualquer papel, exceto Administrador).
--
-- Idempotente. Não altera dados existentes.

begin;

-- 1) papel 'logistica'
alter table public.usuarios drop constraint if exists usuarios_papel_check;
alter table public.usuarios add constraint usuarios_papel_check check (papel = any (array[
  'vendedor','supervisor','coordenador','analise_credito','financeiro','manutencao','adm_vendas',
  'gestao_adm_vendas','tecnico','supervisor_tec_panificacao','lider_tec_panificacao','tec_panificacao',
  'coordenador_tec_panificacao','diretoria','admin','motorista_manutencao','logistica']));

-- 2) módulo 'logistica' na matriz de liberação
alter table public.usuario_modulos drop constraint if exists usuario_modulos_modulo_check;
alter table public.usuario_modulos add constraint usuario_modulos_modulo_check check (modulo = any (array[
  'vendas','administracao_vendas','financeiro','manutencao','administracao','visita_tecnica','logistica']));

create or replace function public.usuario_acessa_logistica()
returns boolean language sql stable security definer set search_path = public, pg_temp as $fn$
  select exists (
    select 1 from public.usuarios u
     where u.id = auth.uid()
       and u.ativo = true
       and (
         u.papel in ('admin', 'logistica')
         or exists (
           select 1 from public.usuario_modulos um
            where um.usuario_id = u.id and um.modulo = 'logistica' and um.ativo = true
         )
       )
  );
$fn$;

-- 3) vínculo cliente × rota por quem acessa a Logística
drop policy if exists cliente_rotas_logistica on public.cliente_rotas;
create policy cliente_rotas_logistica on public.cliente_rotas
  for all to authenticated
  using (public.usuario_acessa_logistica())
  with check (public.usuario_acessa_logistica());

create or replace function public.mc_logistica_consumo_fichas()
returns table (ficha_id uuid, consumo_previsto numeric)
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
begin
  if not public.usuario_acessa_logistica() then
    raise exception 'Acesso restrito à Logística' using errcode = '42501';
  end if;
  return query
    select f.id, f.consumo_previsto::numeric
      from public.fichas_clientes f
     where exists (select 1 from public.logistica_fichas l where l.ficha_id = f.id);
end $fn$;
revoke all on function public.mc_logistica_consumo_fichas() from public, anon;
grant execute on function public.mc_logistica_consumo_fichas() to authenticated, service_role;

-- 4) campo que a tela já gravava
alter table public.logistica_fichas add column if not exists previsao_kg_mensal numeric;

-- 5) Gestão de Adm. de Vendas cria usuários (nunca Administrador)
drop policy if exists usuarios_insert_gestao_adm_vendas on public.usuarios;
create policy usuarios_insert_gestao_adm_vendas on public.usuarios
  for insert to authenticated
  with check (public.meu_papel() = 'gestao_adm_vendas' and papel <> 'admin');

notify pgrst, 'reload schema';

commit;
