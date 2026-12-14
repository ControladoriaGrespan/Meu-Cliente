-- Visita Técnica: ausências da equipe (Férias, Banco, Atestado, Outros) com período De-Até,
-- para a agenda do colaborador não ficar em branco.
-- Quem registra: quem planeja a agenda (Líder Técnico, Supervisor Técnico e Administrador), cada um para a sua equipe.
-- A ausência é informativa: não cancela nem impede visitas. Idempotente; não altera dados existentes.
create table if not exists public.vt_ausencias (
  id uuid primary key default gen_random_uuid(),
  usuario_id uuid not null references public.usuarios(id),
  data_inicio date not null,
  data_fim date not null,
  motivo text not null,
  descricao text,
  criado_por uuid not null references public.usuarios(id),
  criado_em timestamptz not null default now(),
  cancelado_em timestamptz,
  cancelado_por uuid references public.usuarios(id),
  constraint vt_ausencias_periodo_check check (data_fim >= data_inicio),
  constraint vt_ausencias_motivo_check check (motivo in ('ferias','banco','atestado','outros')),
  constraint vt_ausencias_descricao_check check (motivo <> 'outros' or nullif(btrim(descricao), '') is not null)
);
create index if not exists vt_ausencias_usuario_periodo_idx on public.vt_ausencias (usuario_id, data_inicio, data_fim) where cancelado_em is null;

alter table public.vt_ausencias enable row level security;
revoke all on table public.vt_ausencias from public, anon, authenticated;
grant select on table public.vt_ausencias to authenticated;

-- Leitura: gestores, supervisores e líderes veem a equipe; o técnico vê apenas as próprias ausências.
-- Sem "drop": a política só é criada se ainda não existir.
do $pol$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'vt_ausencias' and policyname = 'vt_ausencias_select') then
    create policy vt_ausencias_select on public.vt_ausencias for select to authenticated using (
      public.vt_papel() in ('admin','coordenador_tec_panificacao','gestao_adm_vendas','supervisor_tec_panificacao','lider_tec_panificacao')
      or usuario_id = auth.uid()
    );
  end if;
end
$pol$;

-- Mesma hierarquia usada pela tela para escolher os participantes de uma visita.
create or replace function public.vt_pode_gerir_ausencia(p_usuario uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $fn$
  select exists (
    select 1
    from public.usuarios eu
    join public.usuarios alvo on alvo.id = p_usuario
    where eu.id = auth.uid() and eu.ativo = true
      and alvo.papel::text in ('supervisor_tec_panificacao','lider_tec_panificacao','tec_panificacao')
      and (
        eu.papel::text = 'admin'
        or (eu.papel::text = 'lider_tec_panificacao' and (
              alvo.id = eu.id
              or (alvo.papel::text = 'tec_panificacao' and (
                    alvo.supervisor_id = eu.id
                    or exists (select 1 from public.vt_lider_tecnicos d where d.ativo and d.lider_id = eu.id and d.tecnico_id = alvo.id)))))
        or (eu.papel::text = 'supervisor_tec_panificacao' and (
              alvo.id = eu.id
              or (alvo.papel::text = 'lider_tec_panificacao' and alvo.supervisor_id = eu.id)
              or (alvo.papel::text = 'tec_panificacao' and (
                    exists (select 1 from public.usuarios l where l.id = alvo.supervisor_id and l.supervisor_id = eu.id)
                    or exists (select 1 from public.vt_lider_tecnicos d join public.usuarios l on l.id = d.lider_id
                               where d.ativo and d.tecnico_id = alvo.id and l.supervisor_id = eu.id)))))
      )
  )
$fn$;

create or replace function public.vt_registrar_ausencia(p_usuario uuid, p_inicio date, p_fim date, p_motivo text, p_descricao text)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_id uuid;
  v_descricao text := nullif(btrim(coalesce(p_descricao, '')), '');
  v_visitas integer;
begin
  if p_usuario is null or not public.vt_pode_gerir_ausencia(p_usuario) then
    raise exception 'Ausência só pode ser registrada por quem planeja a agenda deste colaborador.';
  end if;
  if p_inicio is null or p_fim is null then raise exception 'Informe o período (De e Até).'; end if;
  if p_fim < p_inicio then raise exception 'A data final não pode ser anterior à inicial.'; end if;
  if p_fim - p_inicio > 366 then raise exception 'O período não pode passar de um ano.'; end if;
  if p_motivo is null or p_motivo not in ('ferias','banco','atestado','outros') then raise exception 'Selecione o motivo.'; end if;
  if p_motivo = 'outros' and v_descricao is null then raise exception 'Descreva o motivo.'; end if;

  perform pg_advisory_xact_lock(hashtextextended('vt_ausencia/' || p_usuario::text, 0));
  if exists (select 1 from public.vt_ausencias a where a.usuario_id = p_usuario and a.cancelado_em is null
             and a.data_inicio <= p_fim and a.data_fim >= p_inicio) then
    raise exception 'Já existe ausência registrada para este colaborador dentro desse período.';
  end if;

  insert into public.vt_ausencias (usuario_id, data_inicio, data_fim, motivo, descricao, criado_por)
  values (p_usuario, p_inicio, p_fim, p_motivo, case when p_motivo = 'outros' then left(v_descricao, 120) end, auth.uid())
  returning id into v_id;

  select count(*) into v_visitas from public.visitas_tecnicas v
  where v.tecnico_id = p_usuario and v.data_visita between p_inicio and p_fim and v.status = 'agendada';

  return jsonb_build_object('id', v_id, 'visitas_no_periodo', v_visitas);
end
$fn$;

create or replace function public.vt_cancelar_ausencia(p_ausencia uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_a public.vt_ausencias%rowtype;
begin
  select * into v_a from public.vt_ausencias where id = p_ausencia for update;
  if not found then raise exception 'Ausência não encontrada.'; end if;
  if not public.vt_pode_gerir_ausencia(v_a.usuario_id) then
    raise exception 'Ausência só pode ser retirada por quem planeja a agenda deste colaborador.';
  end if;
  if v_a.cancelado_em is not null then raise exception 'Esta ausência já foi retirada.'; end if;
  update public.vt_ausencias set cancelado_em = now(), cancelado_por = auth.uid() where id = p_ausencia;
  return jsonb_build_object('id', p_ausencia);
end
$fn$;

revoke all on function public.vt_pode_gerir_ausencia(uuid) from public, anon, authenticated;
revoke all on function public.vt_registrar_ausencia(uuid, date, date, text, text) from public, anon;
revoke all on function public.vt_cancelar_ausencia(uuid) from public, anon;
grant execute on function public.vt_registrar_ausencia(uuid, date, date, text, text) to authenticated;
grant execute on function public.vt_cancelar_ausencia(uuid) to authenticated;

notify pgrst, 'reload schema';
