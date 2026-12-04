-- Cancelamento de ficha pelo Administrador (ex.: ficha cadastrada em duplicidade).
-- Nada é apagado: a ficha fica marcada como cancelada, sai das filas de aprovação e
-- não pode mais voltar ao fluxo. Idempotente; não altera fichas existentes.
begin;

alter table public.fichas_clientes add column if not exists cancelada_em timestamptz;
alter table public.fichas_clientes add column if not exists cancelada_por uuid references public.usuarios(id);
alter table public.fichas_clientes add column if not exists cancelamento_motivo text;

create or replace function public.mc_cancelar_ficha(p_ficha uuid, p_motivo text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_uid uuid := auth.uid();
  v_motivo text := nullif(btrim(coalesce(p_motivo, '')), '');
  v_ficha public.fichas_clientes%rowtype;
  v_pend public.ficha_aprovacoes%rowtype;
  v_vinculos text[] := '{}';
begin
  if v_uid is null then
    raise exception 'Usuário não autenticado';
  end if;
  if not exists (select 1 from public.usuarios u
                 where u.id = v_uid and u.papel::text = 'admin' and u.ativo is distinct from false) then
    raise exception 'Somente o Administrador pode cancelar fichas.';
  end if;
  if v_motivo is null then
    raise exception 'Informe o motivo do cancelamento.';
  end if;
  if length(v_motivo) > 1000 then
    raise exception 'O motivo do cancelamento deve ter até 1.000 caracteres.';
  end if;

  select * into v_ficha from public.fichas_clientes where id = p_ficha for update;
  if not found then
    raise exception 'Ficha não localizada.';
  end if;
  if v_ficha.cancelada_em is not null then
    raise exception 'Esta ficha já foi cancelada.';
  end if;

  -- Serializa a fila da ficha.
  perform 1 from public.ficha_aprovacoes where ficha_id = p_ficha order by ordem for update;

  -- Ficha que já gerou entrega de equipamento, contrato ou acordo de bonificação não é
  -- cancelada por aqui: esses registros precisam ser tratados antes, com cada área.
  if exists (select 1 from public.entregas_equipamentos e where e.ficha_id = p_ficha) then
    v_vinculos := v_vinculos || 'entrega de equipamentos'::text;
  end if;
  if exists (select 1 from public.contratos_comodato c where c.ficha_id = p_ficha) then
    v_vinculos := v_vinculos || 'contrato de comodato'::text;
  end if;
  if exists (select 1 from public.bonificacao_acordos b where b.ficha_id = p_ficha)
     or exists (select 1 from public.bonificacao_compromissos b where b.ficha_id = p_ficha) then
    v_vinculos := v_vinculos || 'acordo de bonificação'::text;
  end if;
  if array_length(v_vinculos, 1) > 0 then
    raise exception 'Esta ficha não pode ser cancelada porque já gerou: %.', array_to_string(v_vinculos, ', ');
  end if;

  -- Se a ficha está na vez de alguém, a etapa é encerrada como recusada e nenhuma
  -- etapa seguinte fica liberada: ela sai de todas as filas de aprovação.
  select * into v_pend from public.ficha_aprovacoes
  where ficha_id = p_ficha and status = 'pendente'
  order by ordem, id limit 1;
  if found then
    update public.ficha_aprovacoes set
      status = 'reprovado',
      observacao = 'Ficha cancelada pelo Administrador: ' || v_motivo,
      aprovador_id = v_uid,
      decidido_em = now(),
      ajuste_solicitado_em = null
    where id = v_pend.id;

    update public.ficha_aprovacoes set status = 'aguardando'
    where ficha_id = p_ficha and id <> v_pend.id and status = 'pendente';
  end if;

  update public.fichas_clientes set
    cancelada_em = now(),
    cancelada_por = v_uid,
    cancelamento_motivo = v_motivo
  where id = p_ficha;

  return jsonb_build_object('ficha_id', p_ficha, 'codigo', v_ficha.codigo,
    'etapa_encerrada', v_pend.etapa);
end;
$fn$;

revoke execute on function public.mc_cancelar_ficha(uuid, text) from public, anon;
grant execute on function public.mc_cancelar_ficha(uuid, text) to authenticated;

-- Ficha cancelada não volta ao fluxo: nenhuma etapa dela pode mudar de status
-- (reenvio, ajuste ou decisão), venha de onde vier.
create or replace function public.mc_bloquear_fluxo_ficha_cancelada()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
begin
  if new.status is distinct from old.status
     and exists (select 1 from public.fichas_clientes f
                 where f.id = old.ficha_id and f.cancelada_em is not null) then
    raise exception 'Esta ficha foi cancelada pelo Administrador e não pode voltar ao fluxo de aprovação.';
  end if;
  return new;
end;
$fn$;

revoke execute on function public.mc_bloquear_fluxo_ficha_cancelada() from public, anon, authenticated;

drop trigger if exists aaa_mc_bloquear_ficha_cancelada on public.ficha_aprovacoes;
create trigger aaa_mc_bloquear_ficha_cancelada
  before update of status on public.ficha_aprovacoes
  for each row execute function public.mc_bloquear_fluxo_ficha_cancelada();

notify pgrst,'reload schema';
commit;
