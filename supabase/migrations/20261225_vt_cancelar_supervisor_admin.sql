-- Visita Técnica: cancelar visita sem check-in também pelo Supervisor Técnico responsável e pelo Administrador,
-- inclusive atrasada. O Líder continua cancelando as visitas da própria agenda, como antes.
-- Continua valendo: visita com check-in, em andamento ou concluída não pode ser cancelada; o registro fica no histórico.
-- Só substitui o texto de uma função existente; não altera tabelas nem dados.
begin;

CREATE OR REPLACE FUNCTION public.vt_cancelar_atendimento(p_visita uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
  v public.visitas_tecnicas%ROWTYPE;
  v_papel text := public.vt_papel();
BEGIN
  IF v_papel IS NULL OR v_papel NOT IN ('lider_tec_panificacao','supervisor_tec_panificacao','admin') THEN
    RAISE EXCEPTION 'Somente o Líder Técnico, o Supervisor Técnico ou o Administrador pode cancelar o atendimento.';
  END IF;
  SELECT * INTO v FROM public.visitas_tecnicas WHERE id=p_visita;
  IF NOT FOUND OR NOT EXISTS (
    SELECT 1 FROM public.agendas_tecnicas_semanais a
    WHERE a.id=v.agenda_semana_id AND (v_papel='admin'
      OR (v_papel='supervisor_tec_panificacao' AND a.supervisor_id=auth.uid())
      OR (v_papel='lider_tec_panificacao' AND a.lider_id=auth.uid() AND a.origem_papel='lider_tec_panificacao'))
  ) THEN RAISE EXCEPTION 'Atendimento não pertence a uma agenda sob sua responsabilidade.'; END IF;

  PERFORM 1 FROM public.visitas_tecnicas x
  WHERE x.id=v.id OR (v.atendimento_id IS NOT NULL AND x.atendimento_id=v.atendimento_id)
  ORDER BY x.id FOR UPDATE;

  IF EXISTS (
    SELECT 1 FROM public.visitas_tecnicas x
    LEFT JOIN public.agendas_tecnicas_semanais a ON a.id=x.agenda_semana_id
    WHERE (x.id=v.id OR (v.atendimento_id IS NOT NULL AND x.atendimento_id=v.atendimento_id))
      AND (x.status NOT IN ('agendada','cancelada') OR x.checkin_em IS NOT NULL OR x.checkout_em IS NOT NULL
        OR (v_papel='supervisor_tec_panificacao' AND a.supervisor_id IS DISTINCT FROM auth.uid())
        OR (v_papel='lider_tec_panificacao' AND (a.lider_id IS DISTINCT FROM auth.uid()
          OR a.origem_papel IS DISTINCT FROM 'lider_tec_panificacao')))
  ) THEN RAISE EXCEPTION 'O atendimento já começou ou possui participantes fora da sua agenda.'; END IF;
  UPDATE public.visitas_tecnicas x SET status='cancelada',cancelado_em=now(),cancelado_por=auth.uid()
  WHERE (x.id=v.id OR (v.atendimento_id IS NOT NULL AND x.atendimento_id=v.atendimento_id)) AND x.status='agendada';
END $fn$;

revoke all on function public.vt_cancelar_atendimento(uuid) from public,anon;
grant execute on function public.vt_cancelar_atendimento(uuid) to authenticated;

notify pgrst,'reload schema';
commit;
