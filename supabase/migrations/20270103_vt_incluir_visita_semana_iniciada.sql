-- Visita Técnica: incluir visita em semana já iniciada.
--
-- Antes: com a agenda da semana aprovada e algum check-in feito, o Líder não
-- conseguia incluir visita nova ("Agenda já possui atendimento iniciado e não
-- pode voltar para aprovação").
-- Agora: nesse caso a agenda continua aprovada e SÓ a visita nova vai para a
-- aprovação do Supervisor Técnico, pela mesma fila das substituições.
--
-- Marcação: a visita incluída aponta para ela mesma em substitui_visita_id
-- (não há atendimento cancelado no lugar). Assim valem as regras que já
-- existem: fila de aprovação, bloqueio de check-in e ocultação para Vendas
-- até aprovar (vt_decidir_substituicao, vt_proteger_checkin_substituicao,
-- mc_vendas_visita_visivel).
--
-- Idempotente: apenas create or replace. Não altera dados.

create or replace function public.vt_incluir_visita_agenda(
  p_participantes uuid[], p_cliente uuid, p_data date,
  p_hora_inicio time without time zone, p_hora_fim time without time zone,
  p_tipo_atendimento text, p_objetivo text, p_observacoes text
) returns jsonb
language plpgsql security definer set search_path to 'public', 'pg_temp'
as $$
DECLARE v_part uuid; v_ag public.agendas_tecnicas_semanais%ROWTYPE;
 v_semana date; v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
 v_mudados uuid[]:='{}';v_atendimento uuid:=gen_random_uuid();v_duracao integer;
 v_normais uuid[]:='{}';v_novas uuid[]:='{}';v_nova uuid;
BEGIN
 IF public.vt_papel() IS DISTINCT FROM 'lider_tec_panificacao'
 THEN RAISE EXCEPTION 'Somente Líder Técnico pode incluir visita na agenda';END IF;
 IF p_data IS NULL OR p_data<v_hoje THEN RAISE EXCEPTION 'Não é permitido agendar em data anterior a hoje';END IF;
 v_duracao:=(extract(epoch FROM (p_hora_fim-p_hora_inicio))/60)::integer;
 IF v_duracao IS NULL OR v_duracao NOT BETWEEN 15 AND 600 THEN RAISE EXCEPTION 'Duração inválida';END IF;
 IF p_tipo_atendimento IS NULL OR p_tipo_atendimento NOT IN ('producao','treinamento')
 THEN RAISE EXCEPTION 'Tipo de atendimento inválido';END IF;
 IF coalesce(array_length(p_participantes,1),0) NOT BETWEEN 1 AND 20
 THEN RAISE EXCEPTION 'Selecione entre 1 e 20 participantes';END IF;
 v_semana:=p_data-(extract(isodow FROM p_data)::integer-1);
 PERFORM public.vt_bloquear_programacao_semanal(p_participantes,v_semana);
 FOR v_part IN SELECT DISTINCT x FROM unnest(p_participantes) AS x ORDER BY x LOOP
  SELECT * INTO v_ag FROM public.agendas_tecnicas_semanais
   WHERE tecnico_id=v_part AND semana_inicio=v_semana AND origem_papel='lider_tec_panificacao' FOR UPDATE;
  IF FOUND THEN
    IF v_ag.lider_id IS DISTINCT FROM auth.uid()
    THEN RAISE EXCEPTION 'Agenda de participante não pertence ao Líder'; END IF;
    IF v_ag.status IN ('pendente','aprovada','devolvida') THEN
      IF EXISTS(SELECT 1 FROM public.visitas_tecnicas x WHERE x.agenda_semana_id=v_ag.id
       AND (x.checkin_em IS NOT NULL OR x.checkout_em IS NOT NULL OR x.status='em_andamento'))
      THEN
        IF v_ag.status IS DISTINCT FROM 'aprovada'
        THEN RAISE EXCEPTION 'Agenda já possui atendimento iniciado e não pode voltar para aprovação';END IF;
        -- Semana iniciada: a agenda continua aprovada e só a visita nova vai para aprovação.
        IF NOT EXISTS (SELECT 1 FROM public.usuarios t JOIN public.usuarios l ON l.id=auth.uid()
          WHERE l.ativo AND l.supervisor_id=v_ag.supervisor_id AND t.id=v_part AND t.ativo
            AND ((t.id=l.id AND t.papel::text='lider_tec_panificacao') OR (t.papel::text='tec_panificacao'
              AND (t.supervisor_id=l.id OR EXISTS (SELECT 1 FROM public.vt_lider_tecnicos d
                WHERE d.lider_id=l.id AND d.tecnico_id=t.id AND d.ativo)))))
        THEN RAISE EXCEPTION 'Participante fora da equipe autorizada.'; END IF;
        IF NOT EXISTS (SELECT 1 FROM public.clientes c JOIN public.usuarios vendedor ON vendedor.id=c.vendedor_id
          JOIN public.vt_supervisor_comercial_tecnico m ON m.supervisor_tecnico_id=v_ag.supervisor_id
            AND m.supervisor_comercial_id=CASE WHEN vendedor.papel::text='supervisor' THEN vendedor.id ELSE vendedor.supervisor_id END
          WHERE c.id=p_cliente)
        THEN RAISE EXCEPTION 'Cliente fora das carteiras comerciais vinculadas.'; END IF;
        IF EXISTS (SELECT 1 FROM public.visitas_tecnicas x WHERE x.tecnico_id=v_part AND x.data_visita=p_data
          AND x.status IS DISTINCT FROM 'cancelada'
          AND (p_hora_inicio,p_hora_fim) OVERLAPS (x.hora_inicio,x.hora_inicio+make_interval(mins=>coalesce(x.duracao_min,120))))
        THEN RAISE EXCEPTION 'Conflito de horário de participante %',v_part; END IF;
        v_nova:=gen_random_uuid();
        INSERT INTO public.visitas_tecnicas(id,cliente_id,tecnico_id,supervisor_id,data_visita,hora_inicio,duracao_min,
          objetivo,observacoes,status,agenda_semana_id,atendimento_id,tipo_agendamento,tipo_atendimento,criador_papel,substitui_visita_id)
        VALUES(v_nova,p_cliente,v_part,v_ag.supervisor_id,p_data,p_hora_inicio,v_duracao,
          coalesce(p_objetivo,''),coalesce(p_observacoes,''),'agendada',v_ag.id,v_atendimento,'normal',p_tipo_atendimento,
          'lider_tec_panificacao',v_nova);
        v_novas:=array_append(v_novas,v_nova);
        CONTINUE;
      END IF;
      UPDATE public.agendas_tecnicas_semanais SET status='rascunho',atualizado_em=now() WHERE id=v_ag.id;
      v_mudados:=array_append(v_mudados,v_ag.id);
    END IF;
  END IF;
  v_normais:=array_append(v_normais,v_part);
 END LOOP;
 IF cardinality(v_normais)>0 THEN
   v_atendimento:=public.vt_agendar_equipe(v_normais,p_cliente,p_data,p_hora_inicio,
     v_duracao,p_objetivo,p_observacoes,false,'');
   UPDATE public.visitas_tecnicas SET tipo_atendimento=p_tipo_atendimento WHERE atendimento_id=v_atendimento;
   -- Mesma visita em equipe: todos ficam no mesmo atendimento.
   UPDATE public.visitas_tecnicas SET atendimento_id=v_atendimento WHERE id=ANY(v_novas);
 END IF;
 UPDATE public.agendas_tecnicas_semanais
   SET status='pendente',enviado_em=now(),aprovado_em=NULL,aprovado_por=NULL,
       observacao_aprovacao=NULL,atualizado_em=now()
   WHERE id=ANY(v_mudados);
 RETURN jsonb_build_object('atendimento',v_atendimento,'reanalisadas',cardinality(v_mudados),
   'aguardando_aprovacao',cardinality(v_novas));
END;
$$;

create or replace function public.vt_proteger_checkin_substituicao()
returns trigger language plpgsql set search_path to ''
as $$
BEGIN
  IF NEW.substitui_visita_id IS NOT NULL AND NEW.substituicao_aprovada_em IS NULL AND
    (NEW.checkin_em IS DISTINCT FROM OLD.checkin_em OR NEW.status='em_andamento') THEN
    IF NEW.substitui_visita_id=NEW.id THEN
      RAISE EXCEPTION 'A visita incluída aguarda aprovação do Supervisor Técnico.';
    END IF;
    RAISE EXCEPTION 'A substituição aguarda aprovação do Supervisor Técnico.';
  END IF;
  RETURN NEW;
END
$$;
