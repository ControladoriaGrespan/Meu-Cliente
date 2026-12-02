-- Relatório de Bonificações (Administração de Vendas → Relatórios).
-- Somente leitura: devolve as solicitações de bonificação do período, com itens,
-- valor pela tabela de preço atual do cliente e todos os movimentos registrados.
-- Idempotente; não altera dados.
begin;

create or replace function public.mc_relatorio_bonificacoes(
  p_inicio date default null, p_fim date default null,
  p_vendedor uuid default null, p_supervisor uuid default null, p_coordenador uuid default null
) returns jsonb
language plpgsql stable security definer
set search_path to 'public','pg_temp'
as $fn$
declare
  v_perfil text; v_ativo boolean; v_sols jsonb; v_opcoes jsonb;
begin
  if auth.uid() is null then raise exception 'Usuário não autenticado'; end if;
  select u.papel::text,u.ativo into v_perfil,v_ativo from public.usuarios u where u.id=auth.uid();
  if v_perfil is null or v_perfil not in ('adm_vendas','gestao_adm_vendas','admin') or v_ativo is distinct from true then
    raise exception 'Acesso restrito à Administração de Vendas';
  end if;
  if p_inicio is not null and p_fim is not null and p_fim<p_inicio then
    raise exception 'A data final não pode ser anterior à data inicial.';
  end if;

  with base as (
    select s.id,s.codigo,s.created_at,s.status_fluxo,s.modalidade_bonificacao,s.descricao,s.solicitante_id,
      s.produto_id,s.quantidade,s.pedido_id,s.vinculada_em,s.vinculada_por,s.cancelada_em,s.cancelada_por,s.cancelamento_motivo,
      c.codigo_totvs,c.razao_social,c.nome_fantasia,c.tabela_preco_id,
      v.nome as vendedor,sup.nome as supervisor,co.nome as coordenador
    from public.solicitacoes s
    join public.clientes c on c.id=s.cliente_id
    left join public.usuarios v on v.id=c.vendedor_id
    left join public.usuarios sup on sup.id=case when v.papel::text='supervisor' then v.id else v.supervisor_id end
    left join public.usuarios co on co.id=case when v.papel::text='coordenador' then v.id
      else coalesce(v.coordenador_id,sup.coordenador_id) end
    where s.categoria='bonificacao'
      and (p_inicio is null or (s.created_at at time zone 'America/Sao_Paulo')::date>=p_inicio)
      and (p_fim is null or (s.created_at at time zone 'America/Sao_Paulo')::date<=p_fim)
      and (p_vendedor is null or v.id=p_vendedor)
      and (p_supervisor is null or sup.id=p_supervisor)
      and (p_coordenador is null or co.id=p_coordenador)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'codigo',b.codigo,'status',b.status_fluxo,'modalidade',b.modalidade_bonificacao,'descricao',b.descricao,
    'criada_em',to_char(b.created_at at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
    'cliente_codigo',b.codigo_totvs,'cliente',b.razao_social,'nome_fantasia',b.nome_fantasia,
    'vendedor',b.vendedor,'supervisor',b.supervisor,'coordenador',b.coordenador,
    'tabela',(select tp.codigo from public.tabelas_preco tp where tp.id=b.tabela_preco_id),
    'pedido',(select p.codigo from public.pedidos p where p.id=b.pedido_id),
    'itens',(
      select coalesce(jsonb_agg(jsonb_build_object('produto_codigo',pr.codigo,'produto',pr.descricao,'unidade',pr.unidade,
        'quantidade',i.quantidade,'preco',t.preco_unitario) order by i.ordem),'[]'::jsonb)
      from (
        select x.produto_id,x.quantidade,x.ordem from public.solicitacao_bonificacao_itens x where x.solicitacao_id=b.id
        union all
        select b.produto_id,b.quantidade,1 where b.produto_id is not null
          and not exists (select 1 from public.solicitacao_bonificacao_itens x where x.solicitacao_id=b.id)
      ) i
      join public.produtos pr on pr.id=i.produto_id
      left join public.tabela_preco_itens t on t.tabela_id=b.tabela_preco_id and t.produto_id=i.produto_id
    ),
    'movimentos',(
      select coalesce(jsonb_agg(jsonb_build_object('quando',to_char(m.quando at time zone 'America/Sao_Paulo','YYYY-MM-DD HH24:MI:SS'),
        'movimento',m.movimento,'etapa',m.etapa,'quem',u.nome,'papel',u.papel::text,'observacao',m.observacao) order by m.quando,m.ord),'[]'::jsonb)
      from (
        select b.created_at as quando,0 as ord,'Solicitação aberta' as movimento,null::text as etapa,b.solicitante_id as quem,b.descricao as observacao
        union all
        select a.decidido_em,a.ordem,case a.status when 'aprovado' then 'Aprovada' else 'Reprovada' end,a.etapa,a.aprovador_id,a.observacao
        from public.solicitacao_aprovacoes a
        where a.solicitacao_id=b.id and a.status in ('aprovado','reprovado') and a.decidido_em is not null
          -- a etapa "vendedor" é gravada automaticamente quando o próprio vendedor abre a solicitação
          and not (a.etapa='vendedor' and a.aprovador_id is not distinct from b.solicitante_id)
        union all
        select b.vinculada_em,90,'Vinculada ao pedido',null,b.vinculada_por,null where b.vinculada_em is not null
        union all
        select k.concluido_em,91,'Concluída pela Adm. de Vendas',null,k.concluido_por,null
        from public.solicitacao_conclusoes_adm k where k.solicitacao_id=b.id
        union all
        select b.cancelada_em,92,'Cancelada',null,b.cancelada_por,b.cancelamento_motivo where b.cancelada_em is not null
      ) m
      left join public.usuarios u on u.id=m.quem
    )
  ) order by b.created_at),'[]'::jsonb)
  into v_sols from base b;

  select jsonb_build_object(
    'vendedores',(select coalesce(jsonb_agg(jsonb_build_object('id',u.id,'nome',u.nome,'supervisor_id',u.supervisor_id,
        'coordenador_id',coalesce(u.coordenador_id,s.coordenador_id)) order by u.nome),'[]'::jsonb)
      from public.usuarios u left join public.usuarios s on s.id=u.supervisor_id where u.papel::text='vendedor'),
    'supervisores',(select coalesce(jsonb_agg(jsonb_build_object('id',u.id,'nome',u.nome,'coordenador_id',u.coordenador_id) order by u.nome),'[]'::jsonb)
      from public.usuarios u where u.papel::text='supervisor'),
    'coordenadores',(select coalesce(jsonb_agg(jsonb_build_object('id',u.id,'nome',u.nome) order by u.nome),'[]'::jsonb)
      from public.usuarios u where u.papel::text='coordenador')
  ) into v_opcoes;

  return jsonb_build_object('solicitacoes',v_sols,'opcoes',v_opcoes);
end $fn$;

revoke all on function public.mc_relatorio_bonificacoes(date,date,uuid,uuid,uuid) from public,anon;
grant execute on function public.mc_relatorio_bonificacoes(date,date,uuid,uuid,uuid) to authenticated;

notify pgrst,'reload schema';
commit;
