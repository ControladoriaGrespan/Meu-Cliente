-- Dashboard da Manutenção: detalhe por demanda e separação entre equipamentos e acessórios.
-- "equipamentos" deixa de somar esteiras e assadeiras avulsas, que passam para "acessorios".
-- Cada demanda traz a relação de itens, as aprovações e as entregas, para o popup de detalhe.
-- Somente leitura. Idempotente; não altera dados.
begin;

create or replace function public.mc_dashboard_manutencao(p_inicio date default null, p_fim date default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_perfil text; v_ativo boolean; v_demandas jsonb;
begin
  if auth.uid() is null then raise exception 'Usuário não autenticado'; end if;
  select u.papel::text,u.ativo into v_perfil,v_ativo from public.usuarios u where u.id=auth.uid();
  if v_perfil is null or v_perfil not in ('manutencao','diretoria','admin') or v_ativo is distinct from true then
    raise exception 'Acesso restrito à Manutenção';
  end if;
  if p_inicio is not null and p_fim is not null and p_fim<p_inicio then
    raise exception 'A data final não pode ser anterior à data inicial.';
  end if;

  with origem as (
    -- Solicitações de equipamento já aprovadas (aumento, retirada e troca).
    select s.tipo,s.codigo,s.id as sol_id,null::uuid as ficha_id,s.cliente_id::text as cliente_chave,
      c.codigo_totvs,c.razao_social,c.nome_fantasia,c.cidade,c.estado,
      coalesce(
        (select max(a.decidido_em) from public.solicitacao_aprovacoes a where a.solicitacao_id=s.id and a.status='aprovado'),
        (select min(e.created_at) from public.entregas_equipamentos e where e.solicitacao_id=s.id),
        s.created_at) as entrada,
      s.created_at as aberta_em,s.justificativa as motivo,s.descricao,s.equipamento_condicao as condicao,
      (select u.nome from public.usuarios u where u.id=s.solicitante_id) as solicitante,
      (select u.nome from public.usuarios u where u.id=c.vendedor_id) as vendedor,
      null::text as resumo,
      array(select e.id from public.entregas_equipamentos e
        where e.solicitacao_id=s.id
           or e.demanda_origem_id in (select x.id from public.entregas_equipamentos x where x.solicitacao_id=s.id)) as entregas
    from public.solicitacoes s
    join public.clientes c on c.id=s.cliente_id
    where s.categoria='equipamento' and s.status_fluxo in ('aprovada','concluida')
    union all
    -- Cliente novo: a demanda nasce quando a ficha é aprovada.
    select 'novos',f.codigo,null::uuid,f.id,'ficha:'||f.id::text,
      c.codigo_totvs,coalesce(c.razao_social,f.razao_social),coalesce(c.nome_fantasia,f.nome_fantasia),
      coalesce(c.cidade,f.cidade),coalesce(c.estado,f.estado),
      e.created_at,
      f.created_at,'Cliente novo (ficha aprovada)',null::text,e.equipamento_condicao,
      null::text,
      (select u.nome from public.usuarios u where u.id=coalesce(c.vendedor_id,f.vendedor_id)),
      e.equipamento_resumo,
      array(select x.id from public.entregas_equipamentos x where x.id=e.id or x.demanda_origem_id=e.id)
    from public.entregas_equipamentos e
    join public.fichas_clientes f on f.id=e.ficha_id
    left join lateral (select x.* from public.clientes x where x.ficha_id=f.id order by x.id limit 1) c on true
    where e.solicitacao_id is null and e.demanda_origem_id is null
  ), filtrada as (
    select o.* from origem o
    where (p_inicio is null or (o.entrada at time zone 'America/Sao_Paulo')::date>=p_inicio)
      and (p_fim is null or (o.entrada at time zone 'America/Sao_Paulo')::date<=p_fim)
  ), calc as (
    select o.*,
      -- Esteiras e assadeiras avulsas são acessórios: não contam como equipamento.
      case when o.sol_id is not null then (
        select coalesce(jsonb_agg(jsonb_build_object('movimento',i.movimento,'equipamento',i.equipamento,
          'quantidade',i.quantidade,'patrimonio',i.patrimonio,
          'acessorio',upper(btrim(i.equipamento)) ~ '^(ESTEIRA|ASSADEIRA)S?$') order by i.movimento,i.created_at,i.id),'[]'::jsonb)
        from public.solicitacao_equipamentos i where i.solicitacao_id=o.sol_id)
      else (
        select coalesce(jsonb_agg(jsonb_build_object('movimento','entregar','equipamento',k.descricao,
          'quantidade',k.quantidade,'patrimonio',k.patrimonio,'condicao',k.condicao,
          'acessorio',upper(btrim(k.descricao)) ~ '^(ESTEIRA|ASSADEIRA)S?$') order by k.ordem,k.id),'[]'::jsonb)
        from public.comodato_equipamentos k where k.entrega_id=any(o.entregas))
      end as itens_lista,
      (select count(*) from public.entregas_equipamentos e where e.id=any(o.entregas)) as n_entregas,
      (select count(*) from public.entregas_equipamentos e where e.id=any(o.entregas) and e.concluida_em is null) as n_abertas,
      (select max(e.concluida_em) from public.entregas_equipamentos e where e.id=any(o.entregas)) as conclusao,
      (select e.status from public.entregas_equipamentos e where e.id=any(o.entregas) and e.concluida_em is null
        order by array_position(array['pendente','ag_rota','roteirizada','programada'],e.status) nulls last limit 1) as status_aberta
    from filtrada o
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'tipo',k.tipo,'codigo',k.codigo,'ficha_id',k.ficha_id,'solicitacao_id',k.sol_id,
    'cliente_chave',k.cliente_chave,'cliente_codigo',k.codigo_totvs,'cliente',k.razao_social,'nome_fantasia',k.nome_fantasia,
    'cidade',k.cidade,'estado',k.estado,
    'equipamentos',(select coalesce(sum((x->>'quantidade')::numeric),0) from jsonb_array_elements(k.itens_lista) x
      where x->>'movimento'<>'coletar' and not (x->>'acessorio')::boolean),
    'acessorios',(select coalesce(sum((x->>'quantidade')::numeric),0) from jsonb_array_elements(k.itens_lista) x
      where x->>'movimento'<>'coletar' and (x->>'acessorio')::boolean),
    'itens',coalesce((select string_agg(trim(to_char((x->>'quantidade')::numeric,'FM999990.##'),'.')||'× '||(x->>'equipamento')||
        case when k.sol_id is null then '' else case x->>'movimento' when 'coletar' then ' (coletar)' when 'entregar' then ' (entregar)' else '' end end,
        '; ' order by n) from jsonb_array_elements(k.itens_lista) with ordinality t(x,n)),k.resumo),
    'itens_lista',k.itens_lista,
    'motivo',k.motivo,'descricao',k.descricao,'condicao',k.condicao,'solicitante',k.solicitante,'vendedor',k.vendedor,
    'aberta_em',to_char(k.aberta_em at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
    'aprovacoes',case when k.sol_id is not null then (
        select coalesce(jsonb_agg(jsonb_build_object('etapa',a.etapa,'status',a.status,'quem',u.nome,
          'decidido_em',to_char(a.decidido_em at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
          'observacao',a.observacao) order by a.ordem,a.etapa),'[]'::jsonb)
        from public.solicitacao_aprovacoes a left join public.usuarios u on u.id=a.aprovador_id
        where a.solicitacao_id=k.sol_id)
      else (
        -- Da ficha vão só etapa, situação, quem e quando: as observações da análise ficam na ficha.
        select coalesce(jsonb_agg(jsonb_build_object('etapa',a.etapa,'status',a.status,'quem',u.nome,
          'decidido_em',to_char(a.decidido_em at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS')) order by a.ordem,a.etapa),'[]'::jsonb)
        from public.ficha_aprovacoes a left join public.usuarios u on u.id=a.aprovador_id
        where a.ficha_id=k.ficha_id)
      end,
    'entregas',(
      select coalesce(jsonb_agg(jsonb_build_object('status',e.status,'data_prevista',e.data_prevista,
        'programada_em',to_char(e.programada_em at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
        'concluida_em',to_char(e.concluida_em at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
        'observacao',e.observacao_conclusao,
        'rota',(select string_agg(r.codigo,', ' order by r.data_rota) from public.rota_equipamento_itens ri
                join public.rotas_equipamentos r on r.id=ri.rota_id where ri.entrega_id=e.id)
        ) order by e.parte_numero nulls first,e.created_at),'[]'::jsonb)
      from public.entregas_equipamentos e where e.id=any(k.entregas)),
    'status',case when k.n_entregas=0 then 'sem_demanda' when k.n_abertas=0 then 'concluida' else coalesce(k.status_aberta,'pendente') end,
    'entrada_em',to_char(k.entrada at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
    'concluida_em',case when k.n_entregas>0 and k.n_abertas=0 then to_char(k.conclusao at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS') end,
    'dias',case when k.n_entregas>0 and k.n_abertas=0 then round(greatest(extract(epoch from (k.conclusao-k.entrada)),0)::numeric/86400,2) end
  ) order by k.entrada desc),'[]'::jsonb)
  into v_demandas from calc k;

  return jsonb_build_object('demandas',v_demandas);
end;
$fn$;

revoke execute on function public.mc_dashboard_manutencao(date,date) from public, anon;
grant execute on function public.mc_dashboard_manutencao(date,date) to authenticated;

notify pgrst,'reload schema';
commit;
