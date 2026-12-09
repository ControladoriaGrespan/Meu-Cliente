-- 1) Adm. de Vendas e Gestão de Adm. de Vendas passam a ver e concluir as entregas de
--    equipamentos programadas em rota de pão (setor 'logistica'). Rotas da Manutenção não mudam.
-- 2) Situação da entrega para exibir na solicitação: "Programado para" e "Entregue em".
-- Idempotente; não altera dados.
begin;

create or replace function public.mc_pode_executar_rota_frota(p_setor text, p_caminhao uuid)
returns boolean
language sql
stable security definer
set search_path = ''
as $fn$
  SELECT EXISTS (
    SELECT 1 FROM public.usuarios u WHERE u.id = auth.uid() AND u.ativo IS DISTINCT FROM false
      AND (
        (p_setor = 'manutencao' AND (u.papel = 'admin' OR (u.papel::text = 'motorista_manutencao'
          AND u.caminhao_equipamentos_id = p_caminhao)))
        OR (p_setor = 'logistica' AND u.papel::text <> 'motorista_manutencao'
          AND (u.papel::text IN ('admin', 'logistica', 'adm_vendas', 'gestao_adm_vendas') OR EXISTS (
            SELECT 1 FROM public.usuario_modulos m WHERE m.usuario_id = u.id AND m.modulo = 'logistica' AND m.ativo
          )))
      )
  )
$fn$;

create or replace function public.mc_situacao_entrega_solicitacoes(p_solicitacoes uuid[])
returns table(solicitacao_id uuid, tipo text, partes integer, concluidas integer,
              programada_para date, entregue_em timestamptz, rota_pao boolean)
language sql
stable security definer
set search_path = ''
as $fn$
  SELECT d.solicitacao_id,
    min(coalesce(d.tipo_demanda,'envio')),
    count(*)::int,
    (count(*) FILTER (WHERE d.status = 'concluida'))::int,
    min(coalesce(r.data_rota, d.data_prevista)) FILTER (WHERE d.status IN ('roteirizada','programada')),
    CASE WHEN bool_and(d.status = 'concluida') THEN max(d.concluida_em) END,
    coalesce(bool_or(r.setor_responsavel = 'logistica'), false)
  FROM public.entregas_equipamentos d
  LEFT JOIN LATERAL (
    SELECT ro.data_rota, ro.setor_responsavel
    FROM public.rota_equipamento_itens i JOIN public.rotas_equipamentos ro ON ro.id = i.rota_id
    WHERE i.entrega_id = d.id ORDER BY ro.data_rota DESC LIMIT 1
  ) r ON true
  WHERE auth.uid() IS NOT NULL
    AND d.solicitacao_id = ANY(p_solicitacoes)
    AND d.status IS DISTINCT FROM 'cancelada'
  GROUP BY d.solicitacao_id
$fn$;

revoke execute on function public.mc_situacao_entrega_solicitacoes(uuid[]) from public, anon;
grant execute on function public.mc_situacao_entrega_solicitacoes(uuid[]) to authenticated;

notify pgrst,'reload schema';
commit;
