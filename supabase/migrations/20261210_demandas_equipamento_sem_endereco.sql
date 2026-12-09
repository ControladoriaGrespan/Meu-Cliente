-- Demandas da Manutenção que não nasciam depois da aprovação da solicitação:
--  1) Aumento: a demanda era descartada em silêncio quando o cliente não tinha rua cadastrada.
--     Agora nasce mesmo assim, com o endereço marcado como "Não informado".
--  2) Retirada: a demanda só nascia na aprovação da Diretoria; retiradas que terminam antes
--     (Supervisor/Coordenador) ficavam aprovadas sem demanda. Agora nasce quando a solicitação
--     fica aprovada, qualquer que seja a última etapa.
--  3) Cria as demandas das solicitações já aprovadas que ficaram para trás.
-- Idempotente: não duplica demanda e não altera demandas existentes.
begin;

create or replace function public.mc_criar_demanda_aumento_equipamento(p_solicitacao_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
DECLARE
  v_s public.solicitacoes%ROWTYPE;
  v_cli jsonb;
  v_resumo text;
BEGIN
  SELECT * INTO v_s FROM public.solicitacoes
  WHERE id = p_solicitacao_id;
  IF NOT FOUND OR v_s.categoria IS DISTINCT FROM 'equipamento'
    OR v_s.tipo IS DISTINCT FROM 'aumento'
    OR v_s.status_fluxo IS DISTINCT FROM 'aprovada' THEN
    RETURN;
  END IF;

  -- Uma demanda operacional por solicitação. Preserva a demanda caso já exista.
  IF EXISTS (SELECT 1 FROM public.entregas_equipamentos e
             WHERE e.solicitacao_id = v_s.id) THEN RETURN; END IF;

  SELECT to_jsonb(c) INTO v_cli FROM public.clientes c WHERE c.id = v_s.cliente_id;
  SELECT string_agg(
    coalesce(nullif(trim(e.equipamento),''),'Equipamento') || ' x' ||
      coalesce(e.quantidade,1)::text,
    '; ' ORDER BY e.equipamento
  ) INTO v_resumo
  FROM public.solicitacao_equipamentos e
  WHERE e.solicitacao_id=v_s.id AND e.movimento IN ('equipamento','entregar');

  -- Cliente sem endereço cadastrado não impede mais a demanda: ela nasce com
  -- "Não informado" para a Manutenção enxergar e completar.
  INSERT INTO public.entregas_equipamentos (
    solicitacao_id,cliente_id,origem_tipo,tipo_demanda,status,
    equipamento_resumo,equipamento_entrega,criado_por,
    endereco_rua,endereco_numero,endereco_bairro,
    endereco_cidade,endereco_estado,endereco_cep
  ) VALUES (
    v_s.id,v_s.cliente_id,'solicitacao_aumento','envio','ag_rota',
    COALESCE(v_resumo,v_s.equipamento,'Aumento de equipamentos'),
    COALESCE(v_resumo,v_s.equipamento,'Aumento de equipamentos'),
    v_s.solicitante_id,
    COALESCE(NULLIF(btrim(v_cli->>'endereco_logradouro'),''),NULLIF(btrim(v_cli->>'rua'),''),NULLIF(btrim(v_cli->>'logradouro'),''),NULLIF(btrim(v_cli->>'endereco_rua'),''),'Não informado'),
    COALESCE(NULLIF(btrim(v_cli->>'endereco_numero'),''),NULLIF(btrim(v_cli->>'numero'),''),'S/N'),
    COALESCE(NULLIF(btrim(v_cli->>'endereco_bairro'),''),NULLIF(btrim(v_cli->>'bairro'),''),'Não informado'),
    COALESCE(NULLIF(btrim(v_cli->>'cidade'),''),NULLIF(btrim(v_cli->>'endereco_cidade'),''),'Não informado'),
    COALESCE(NULLIF(btrim(v_cli->>'estado'),''),NULLIF(btrim(v_cli->>'uf'),''),NULLIF(btrim(v_cli->>'endereco_estado'),''),'--'),
    COALESCE(NULLIF(btrim(v_cli->>'endereco_cep'),''),NULLIF(btrim(v_cli->>'cep'),''),'Não informado')
  );
END;
$fn$;

create or replace function public.mc_criar_demanda_retirada_equipamento(p_solicitacao_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  s public.solicitacoes%rowtype;
  c public.clientes%rowtype;
  f public.fichas_clientes%rowtype;
  v_retirar text;
  v_por uuid;
begin
  select * into s from public.solicitacoes where id=p_solicitacao_id;
  if not found or coalesce(s.categoria,'equipamento')<>'equipamento'
    or s.tipo is distinct from 'retirada' or s.status_fluxo is distinct from 'aprovada' then
    return;
  end if;
  -- Uma demanda por solicitação; a que já existe é preservada.
  if exists (select 1 from public.entregas_equipamentos e where e.solicitacao_id=s.id) then return; end if;

  select * into c from public.clientes where id=s.cliente_id;
  -- Só a ficha do próprio cliente serve de endereço alternativo.
  if c.ficha_id is not null then
    select * into f from public.fichas_clientes where id=c.ficha_id;
  end if;

  v_retirar:=public.v99_resumo_itens_solicitacao(s.id,'equipamento');
  if v_retirar is null and nullif(btrim(s.equipamento),'') is not null then
    v_retirar:=s.equipamento
      ||case when coalesce(s.quantidade,1)<>1 then ' (Qtd. '||trim(to_char(s.quantidade,'FM999999990.###'))||')' else '' end
      ||case when nullif(btrim(s.patrimonio),'') is not null then ' | Patrimônio '||btrim(s.patrimonio) else '' end;
  end if;

  select a.aprovador_id into v_por from public.solicitacao_aprovacoes a
  where a.solicitacao_id=s.id and a.status='aprovado' and a.aprovador_id is not null
  order by a.ordem desc limit 1;

  insert into public.entregas_equipamentos(
    solicitacao_id,cliente_id,origem_tipo,tipo_demanda,status,data_prevista,
    endereco_rua,endereco_numero,endereco_bairro,endereco_cidade,endereco_estado,endereco_cep,
    equipamento_resumo,equipamento_coleta,patrimonio_coleta,criado_por
  ) values (
    s.id,s.cliente_id,'retirada','retirada','pendente',null,
    coalesce(nullif(btrim(c.endereco_logradouro),''),nullif(btrim(f.entrega_rua),''),nullif(btrim(f.rua),''),'Não informado'),
    coalesce(nullif(btrim(c.endereco_numero),''),nullif(btrim(f.entrega_numero),''),nullif(btrim(f.numero),''),'S/N'),
    coalesce(nullif(btrim(c.endereco_bairro),''),nullif(btrim(f.entrega_bairro),''),nullif(btrim(f.bairro),''),'Não informado'),
    coalesce(nullif(btrim(c.cidade),''),nullif(btrim(f.entrega_cidade),''),nullif(btrim(f.cidade),''),'Não informado'),
    coalesce(nullif(btrim(c.estado),''),nullif(btrim(f.entrega_estado),''),nullif(btrim(f.estado),''),'--'),
    coalesce(nullif(btrim(c.endereco_cep),''),nullif(btrim(f.entrega_cep),''),nullif(btrim(f.cep),''),'Não informado'),
    'RETIRAR: '||coalesce(v_retirar,'—')||' • MOTIVO: '||coalesce(nullif(btrim(s.justificativa),''),'Não informado'),
    v_retirar,null,coalesce(v_por,s.solicitante_id)
  )
  on conflict (solicitacao_id) where solicitacao_id is not null and demanda_origem_id is null do nothing;
end;
$fn$;

create or replace function public.mc_trigger_demanda_retirada_equipamento()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
begin
  if coalesce(new.categoria,'equipamento')='equipamento' and new.tipo='retirada' and new.status_fluxo='aprovada' then
    perform public.mc_criar_demanda_retirada_equipamento(new.id);
  end if;
  return new;
end;
$fn$;

drop trigger if exists trg_mc_demanda_retirada_equipamento on public.solicitacoes;
create trigger trg_mc_demanda_retirada_equipamento
  after insert or update of status_fluxo on public.solicitacoes
  for each row execute function public.mc_trigger_demanda_retirada_equipamento();

revoke execute on function public.mc_criar_demanda_retirada_equipamento(uuid) from public, anon, authenticated;
revoke execute on function public.mc_trigger_demanda_retirada_equipamento() from public, anon, authenticated;

-- Solicitações já aprovadas que ficaram sem demanda.
do $pend$
declare r record;
begin
  for r in
    select s.id,s.tipo from public.solicitacoes s
    where coalesce(s.categoria,'equipamento')='equipamento' and s.tipo in ('aumento','retirada')
      and s.status_fluxo='aprovada' and s.cancelada_em is null
      and not exists (select 1 from public.entregas_equipamentos e where e.solicitacao_id=s.id)
    order by s.created_at
  loop
    if r.tipo='aumento' then perform public.mc_criar_demanda_aumento_equipamento(r.id);
    else perform public.mc_criar_demanda_retirada_equipamento(r.id); end if;
  end loop;
end $pend$;

notify pgrst,'reload schema';
commit;
