-- Dashboard do módulo de Manutenção: demandas de equipamentos que entraram na Manutenção
-- (cliente novo, aumento, retirada e troca), com clientes, equipamentos e tempo de atendimento.
-- Entrada = aprovação da solicitação (ou criação da demanda da ficha aprovada);
-- conclusão = todas as entregas da demanda concluídas. Somente leitura. Idempotente.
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
    select s.tipo,s.codigo,s.cliente_id::text as cliente_chave,c.codigo_totvs,c.razao_social,c.cidade,c.estado,
      coalesce(
        (select max(a.decidido_em) from public.solicitacao_aprovacoes a where a.solicitacao_id=s.id and a.status='aprovado'),
        (select min(e.created_at) from public.entregas_equipamentos e where e.solicitacao_id=s.id),
        s.created_at) as entrada,
      (select coalesce(sum(i.quantidade),0) from public.solicitacao_equipamentos i
        where i.solicitacao_id=s.id and i.movimento<>'coletar') as equipamentos,
      (select string_agg(trim(to_char(i.quantidade,'FM999990.##'),'.')||'× '||i.equipamento||
          case i.movimento when 'coletar' then ' (coletar)' when 'entregar' then ' (entregar)' else '' end,'; ' order by i.movimento,i.created_at,i.id)
        from public.solicitacao_equipamentos i where i.solicitacao_id=s.id) as itens,
      array(select e.id from public.entregas_equipamentos e
        where e.solicitacao_id=s.id
           or e.demanda_origem_id in (select x.id from public.entregas_equipamentos x where x.solicitacao_id=s.id)) as entregas
    from public.solicitacoes s
    join public.clientes c on c.id=s.cliente_id
    where s.categoria='equipamento' and s.status_fluxo in ('aprovada','concluida')
    union all
    -- Cliente novo: a demanda nasce quando a ficha é aprovada.
    select 'novos',f.codigo,'ficha:'||f.id::text,c.codigo_totvs,coalesce(c.razao_social,f.razao_social),
      coalesce(c.cidade,f.cidade),coalesce(c.estado,f.estado),
      e.created_at,
      (select coalesce(sum(k.quantidade),0) from public.comodato_equipamentos k
        join public.entregas_equipamentos x on x.id=k.entrega_id where x.id=e.id or x.demanda_origem_id=e.id),
      coalesce((select string_agg(trim(to_char(k.quantidade,'FM999990.##'),'.')||'× '||k.descricao,'; ' order by k.ordem,k.id)
        from public.comodato_equipamentos k
        join public.entregas_equipamentos x on x.id=k.entrega_id where x.id=e.id or x.demanda_origem_id=e.id),e.equipamento_resumo),
      array(select x.id from public.entregas_equipamentos x where x.id=e.id or x.demanda_origem_id=e.id)
    from public.entregas_equipamentos e
    join public.fichas_clientes f on f.id=e.ficha_id
    left join lateral (select x.* from public.clientes x where x.ficha_id=f.id order by x.id limit 1) c on true
    where e.solicitacao_id is null and e.demanda_origem_id is null
  ), calc as (
    select o.*,
      (select count(*) from public.entregas_equipamentos e where e.id=any(o.entregas)) as n_entregas,
      (select count(*) from public.entregas_equipamentos e where e.id=any(o.entregas) and e.concluida_em is null) as n_abertas,
      (select max(e.concluida_em) from public.entregas_equipamentos e where e.id=any(o.entregas)) as conclusao,
      (select e.status from public.entregas_equipamentos e where e.id=any(o.entregas) and e.concluida_em is null
        order by array_position(array['pendente','ag_rota','roteirizada','programada'],e.status) nulls last limit 1) as status_aberta
    from origem o
    where (p_inicio is null or (o.entrada at time zone 'America/Sao_Paulo')::date>=p_inicio)
      and (p_fim is null or (o.entrada at time zone 'America/Sao_Paulo')::date<=p_fim)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'tipo',k.tipo,'codigo',k.codigo,'cliente_chave',k.cliente_chave,'cliente_codigo',k.codigo_totvs,'cliente',k.razao_social,
    'cidade',k.cidade,'estado',k.estado,'equipamentos',k.equipamentos,'itens',k.itens,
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
