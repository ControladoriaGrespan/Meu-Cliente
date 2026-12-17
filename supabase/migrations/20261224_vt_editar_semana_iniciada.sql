-- Visita Técnica: "Editar visita" também na semana aprovada que já tem atendimento iniciado.
-- Só a visita alterada vai para aprovação: a original fica cancelada (histórico) e a nova entra como
-- substituição no mesmo dia, com as regras que já existem em vt_substituir_visita_cancelada.
-- Semana ainda não iniciada: continua como antes (a agenda inteira volta para aprovação).
-- Só altera um ponto do texto de uma função existente; não altera tabelas nem dados.
begin;

do $alt$
declare
  v_def text; v_nova text;
  v_de text := 'THEN RAISE EXCEPTION ''Há atendimento iniciado nesta agenda. Preserve o histórico; planeje nova semana ou contate a supervisão''; END IF;';
  v_para text := $txt$THEN
  -- semana_iniciada: preserva o restante da agenda aprovada e envia só esta visita para aprovação.
  IF a.status='aprovada' AND v_papel='lider_tec_panificacao' THEN
   IF p_data IS DISTINCT FROM v.data_visita
   THEN RAISE EXCEPTION 'Esta semana já tem atendimento iniciado: a visita só pode ser alterada no mesmo dia. Para mudar de dia, fale com o Supervisor Técnico.'; END IF;
   UPDATE public.visitas_tecnicas SET status='cancelada',cancelado_em=now(),cancelado_por=auth.uid() WHERE id=v.id;
   PERFORM public.vt_substituir_visita_cancelada(v.id,p_cliente,p_hora_inicio,p_hora_fim,p_tipo_atendimento,p_objetivo,p_observacoes);
   RETURN jsonb_build_object('agenda_id',a.id,'status','aprovada','reanalisada',true,'substituida',true);
  END IF;
  RAISE EXCEPTION 'Há atendimento iniciado nesta agenda. Preserve o histórico; planeje nova semana ou contate a supervisão';
 END IF;$txt$;
begin
  select pg_get_functiondef(p.oid) into v_def from pg_proc p
  where p.pronamespace = 'public'::regnamespace and p.proname = 'vt_editar_visita_planejada';
  if v_def is null then raise exception 'Função vt_editar_visita_planejada não encontrada.'; end if;
  if position('semana_iniciada' in v_def) = 0 then
    v_para := replace(v_para, E'\r', '');
    v_nova := replace(v_def, v_de, v_para);
    if length(v_nova) - length(v_def) <> length(v_para) - length(v_de) then
      raise exception 'Ponto de alteração não localizado em vt_editar_visita_planejada.';
    end if;
    execute v_nova;
  end if;
end $alt$;

notify pgrst, 'reload schema';
commit;
