-- Relatório de Equipamentos (Administração de Vendas): movimentação de equipamentos
-- (aumento, troca, retirada e envio a cliente novo) com motivos, itens, entrega e histórico.
-- Somente leitura. Idempotente; não altera dados.
begin;

create or replace function public.mc_relatorio_equipamentos(
  p_inicio date default null, p_fim date default null,
  p_vendedor uuid default null, p_supervisor uuid default null, p_coordenador uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_perfil text; v_ativo boolean; v_linhas jsonb; v_opcoes jsonb;
begin
  if auth.uid() is null then raise exception 'Usuário não autenticado'; end if;
  select u.papel::text,u.ativo into v_perfil,v_ativo from public.usuarios u where u.id=auth.uid();
  if v_perfil is null or v_perfil not in ('adm_vendas','gestao_adm_vendas','admin') or v_ativo is distinct from true then
    raise exception 'Acesso restrito à Administração de Vendas';
  end if;
  if p_inicio is not null and p_fim is not null and p_fim<p_inicio then
    raise exception 'A data final não pode ser anterior à data inicial.';
  end if;

  with origem as (
    -- Solicitações de equipamento: aumento, troca e retirada.
    select 'solicitacao'::text as origem,s.id as sol_id,null::uuid as entrega_id,s.codigo,s.created_at,s.tipo,s.status_fluxo as status,
      s.justificativa as motivo,s.descricao,s.equipamento_condicao as condicao,s.solicitante_id as autor_id,
      s.cancelada_em,s.cancelada_por,s.cancelamento_motivo,
      c.codigo_totvs,c.razao_social,c.nome_fantasia,c.cidade,c.estado,c.vendedor_id
    from public.solicitacoes s
    join public.clientes c on c.id=s.cliente_id
    where s.categoria='equipamento'
    union all
    -- Envio de equipamentos a cliente novo: nasce da ficha aprovada, sem solicitação.
    select 'ficha',null,e.id,f.codigo,e.created_at,'cliente_novo','aprovada',
      'Cliente novo (ficha aprovada)',null,e.equipamento_condicao,e.criado_por,
      null,null,null,
      c.codigo_totvs,coalesce(c.razao_social,f.razao_social),coalesce(c.nome_fantasia,f.nome_fantasia),
      coalesce(c.cidade,f.cidade),coalesce(c.estado,f.estado),coalesce(c.vendedor_id,f.vendedor_id)
    from public.entregas_equipamentos e
    join public.fichas_clientes f on f.id=e.ficha_id
    left join lateral (select x.* from public.clientes x where x.ficha_id=f.id order by x.id limit 1) c on true
    where e.solicitacao_id is null and e.demanda_origem_id is null
  ), base as (
    select o.*,v.nome as vendedor,sup.nome as supervisor,co.nome as coordenador
    from origem o
    left join public.usuarios v on v.id=o.vendedor_id
    left join public.usuarios sup on sup.id=case when v.papel::text='supervisor' then v.id else v.supervisor_id end
    left join public.usuarios co on co.id=case when v.papel::text='coordenador' then v.id
      else coalesce(v.coordenador_id,sup.coordenador_id) end
    where (p_inicio is null or (o.created_at at time zone 'America/Sao_Paulo')::date>=p_inicio)
      and (p_fim is null or (o.created_at at time zone 'America/Sao_Paulo')::date<=p_fim)
      and (p_vendedor is null or v.id=p_vendedor)
      and (p_supervisor is null or sup.id=p_supervisor)
      and (p_coordenador is null or co.id=p_coordenador)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'origem',b.origem,'codigo',b.codigo,'tipo',b.tipo,'status',b.status,'motivo',b.motivo,'descricao',b.descricao,'condicao',b.condicao,
    'criada_em',to_char(b.created_at at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
    'cliente_codigo',b.codigo_totvs,'cliente',b.razao_social,'nome_fantasia',b.nome_fantasia,'cidade',b.cidade,'estado',b.estado,
    'vendedor',b.vendedor,'supervisor',b.supervisor,'coordenador',b.coordenador,
    'itens',case when b.origem='solicitacao' then (
        select coalesce(jsonb_agg(jsonb_build_object('movimento',i.movimento,'equipamento',i.equipamento,
          'quantidade',i.quantidade,'patrimonio',i.patrimonio) order by i.movimento,i.created_at,i.id),'[]'::jsonb)
        from public.solicitacao_equipamentos i where i.solicitacao_id=b.sol_id)
      else coalesce((
        select jsonb_agg(jsonb_build_object('movimento','entregar','equipamento',k.descricao,
          'quantidade',k.quantidade,'patrimonio',k.patrimonio,'condicao',k.condicao) order by k.ordem,k.id)
        from public.comodato_equipamentos k
        join public.entregas_equipamentos e on e.id=k.entrega_id
        where e.id=b.entrega_id or e.demanda_origem_id=b.entrega_id),
        (select jsonb_build_array(jsonb_build_object('movimento','entregar','equipamento',e.equipamento_resumo,
          'quantidade',null,'patrimonio',null)) from public.entregas_equipamentos e where e.id=b.entrega_id))
      end,
    'entregas',(
      select coalesce(jsonb_agg(jsonb_build_object('status',e.status,'data_prevista',e.data_prevista,
        'programada_em',to_char(e.programada_em at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
        'concluida_em',to_char(e.concluida_em at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
        'observacao',e.observacao_conclusao,
        'rota',(select string_agg(r.codigo,', ' order by r.data_rota) from public.rota_equipamento_itens ri
                join public.rotas_equipamentos r on r.id=ri.rota_id where ri.entrega_id=e.id)
        ) order by e.parte_numero nulls first,e.created_at),'[]'::jsonb)
      from public.entregas_equipamentos e
      where e.id=b.entrega_id or e.demanda_origem_id=b.entrega_id
        or (b.sol_id is not null and (e.solicitacao_id=b.sol_id
          or e.demanda_origem_id in (select x.id from public.entregas_equipamentos x where x.solicitacao_id=b.sol_id)))),
    'movimentos',(
      select coalesce(jsonb_agg(jsonb_build_object('quando',to_char(m.quando at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
        'movimento',m.movimento,'etapa',m.etapa,'quem',u.nome,'papel',u.papel::text,'observacao',m.observacao) order by m.quando,m.ord),'[]'::jsonb)
      from (
        select b.created_at as quando,0 as ord,
          case when b.origem='ficha' then 'Demanda de envio criada (ficha aprovada)' else 'Solicitação aberta' end as movimento,
          null::text as etapa,b.autor_id as quem,b.descricao as observacao
        union all
        select a.decidido_em,a.ordem,case a.status when 'aprovado' then 'Aprovada' else 'Reprovada' end,a.etapa,a.aprovador_id,a.observacao
        from public.solicitacao_aprovacoes a
        where a.solicitacao_id=b.sol_id and a.status in ('aprovado','reprovado') and a.decidido_em is not null
          -- a etapa "vendedor" é gravada automaticamente quando o próprio vendedor abre a solicitação
          and not (a.etapa='vendedor' and a.aprovador_id is not distinct from b.autor_id)
        union all
        select b.cancelada_em,92,'Cancelada',null,b.cancelada_por,b.cancelamento_motivo where b.cancelada_em is not null
        union all
        select e.programada_em,93,'Entrega programada',null,null::uuid,null
        from public.entregas_equipamentos e
        where e.programada_em is not null and (e.id=b.entrega_id or e.demanda_origem_id=b.entrega_id
          or (b.sol_id is not null and (e.solicitacao_id=b.sol_id
            or e.demanda_origem_id in (select x.id from public.entregas_equipamentos x where x.solicitacao_id=b.sol_id))))
        union all
        select e.concluida_em,94,'Entrega concluída',null,e.concluida_por,e.observacao_conclusao
        from public.entregas_equipamentos e
        where e.concluida_em is not null and (e.id=b.entrega_id or e.demanda_origem_id=b.entrega_id
          or (b.sol_id is not null and (e.solicitacao_id=b.sol_id
            or e.demanda_origem_id in (select x.id from public.entregas_equipamentos x where x.solicitacao_id=b.sol_id))))
      ) m
      left join public.usuarios u on u.id=m.quem
    )
  ) order by b.created_at),'[]'::jsonb)
  into v_linhas from base b;

  select jsonb_build_object(
    'vendedores',(select coalesce(jsonb_agg(jsonb_build_object('id',u.id,'nome',u.nome,'supervisor_id',u.supervisor_id,
        'coordenador_id',coalesce(u.coordenador_id,s.coordenador_id)) order by u.nome),'[]'::jsonb)
      from public.usuarios u left join public.usuarios s on s.id=u.supervisor_id where u.papel::text='vendedor'),
    'supervisores',(select coalesce(jsonb_agg(jsonb_build_object('id',u.id,'nome',u.nome,'coordenador_id',u.coordenador_id) order by u.nome),'[]'::jsonb)
      from public.usuarios u where u.papel::text='supervisor'),
    'coordenadores',(select coalesce(jsonb_agg(jsonb_build_object('id',u.id,'nome',u.nome) order by u.nome),'[]'::jsonb)
      from public.usuarios u where u.papel::text='coordenador')
  ) into v_opcoes;

  return jsonb_build_object('movimentacoes',v_linhas,'opcoes',v_opcoes);
end;
$fn$;

revoke execute on function public.mc_relatorio_equipamentos(date,date,uuid,uuid,uuid) from public, anon;
grant execute on function public.mc_relatorio_equipamentos(date,date,uuid,uuid,uuid) to authenticated;

notify pgrst,'reload schema';
commit;
