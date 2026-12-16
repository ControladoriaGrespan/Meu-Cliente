-- Fichas: o parecer contrário do Financeiro deixa de encerrar a ficha e segue para a
-- decisão final da Diretoria (mesma regra que já vale para bonificações).
-- Também corrige a fila: cada aprovação passa a liberar UMA etapa por vez.
-- "Solicitar ajuste" do Financeiro, as recusas de Supervisor/Coordenador e a reprovação
-- da Diretoria continuam como estão. Fichas já reprovadas não são alteradas. Idempotente.
begin;

alter table public.ficha_aprovacoes
  add column if not exists parecer_contrario_em timestamptz;
comment on column public.ficha_aprovacoes.parecer_contrario_em is
  'Financeiro deu parecer contrário (motivo em observacao) e a ficha seguiu para a Diretoria. Vale só quando igual a decidido_em e status = aprovado (etapa concluída).';

create or replace function public.mc_parecer_contrario_financeiro_ficha(p_aprovacao uuid, p_motivo text)
returns integer
language plpgsql
security definer
set search_path = ''
as $fn$
declare
  v_etapa text;
  v_ficha uuid;
  v_ordem integer;
begin
  if auth.uid() is null then
    raise exception 'Usuário não autenticado';
  end if;
  if nullif(btrim(coalesce(p_motivo, '')), '') is null then
    raise exception 'Informe o motivo do parecer contrário.';
  end if;
  select a.etapa, a.ficha_id, a.ordem into v_etapa, v_ficha, v_ordem
  from public.ficha_aprovacoes a where a.id = p_aprovacao for update;
  if not found then
    raise exception 'Etapa de aprovação não localizada';
  end if;
  if v_etapa <> 'financeiro' then
    raise exception 'O parecer contrário está disponível somente na etapa Financeiro.';
  end if;

  -- Quem pode decidir, a ordem da fila e o avanço continuam com a função e os gatilhos existentes.
  perform public.decidir_ficha_workflow(p_aprovacao, 'aprovado', p_motivo);

  update public.ficha_aprovacoes set parecer_contrario_em = decidido_em
  where id = p_aprovacao and status = 'aprovado';

  if not exists (select 1 from public.ficha_aprovacoes a
                 where a.ficha_id = v_ficha and a.etapa = 'diretoria' and a.status = 'pendente') then
    raise exception 'Não foi possível encaminhar a ficha para a Diretoria.';
  end if;
  return v_ordem;
end;
$fn$;
revoke all on function public.mc_parecer_contrario_financeiro_ficha(uuid, text) from public, anon;
grant execute on function public.mc_parecer_contrario_financeiro_ficha(uuid, text) to authenticated;

-- Pontos alterados em funções existentes, a partir do próprio texto gravado no banco.
do $alt$
declare
  r record; v_def text; v_nova text;
begin
  for r in select * from (values
    -- Uma aprovação libera só a próxima etapa: se já há uma na vez, não libera outra.
    ('avancar_fila_aprovacao', 'if old.status = ''pendente'' and new.status in (''aprovado'',''reprovado'') then',
     'if old.status = ''pendente'' and new.status in (''aprovado'',''reprovado'') and not exists (select 1 from public.ficha_aprovacoes uma_vez where uma_vez.ficha_id = new.ficha_id and uma_vez.status = ''pendente'') then', 'uma_vez'),
    ('v45_avancar_ficha', 'AND NEW.status=''aprovado'' THEN',
     'AND NEW.status=''aprovado'' AND NOT EXISTS (SELECT 1 FROM public.ficha_aprovacoes uma_vez WHERE uma_vez.ficha_id=NEW.ficha_id AND uma_vez.status=''pendente'') THEN', 'uma_vez'),
    ('decidir_ficha_workflow', 'IF v_proxima_id IS NOT NULL THEN',
     'IF v_proxima_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.ficha_aprovacoes uma_vez WHERE uma_vez.ficha_id=v_ap.ficha_id AND uma_vez.status=''pendente'') THEN', 'uma_vez'),
    -- Telas que mostram a decisão do Financeiro.
    ('mc_listar_fichas_adm_vendas', '''observacao'',a.observacao', '''observacao'',a.observacao,''parecer_contrario_em'',a.parecer_contrario_em', 'parecer_contrario_em'),
    ('mc_viabilidade_listar_fichas', 'WHEN bool_or(fa.etapa=''financeiro'' AND fa.status=''aprovado'') THEN',
     'WHEN bool_or(fa.etapa=''financeiro'' AND fa.status=''aprovado'' AND fa.parecer_contrario_em=fa.decidido_em) THEN ''parecer_contrario'' WHEN bool_or(fa.etapa=''financeiro'' AND fa.status=''aprovado'') THEN', 'parecer_contrario_em')
  ) t(funcao, de, para, marca)
  loop
    select pg_get_functiondef(p.oid) into v_def from pg_proc p
    where p.pronamespace = 'public'::regnamespace and p.proname = r.funcao;
    if v_def is null then raise exception 'Função % não encontrada.', r.funcao; end if;
    if position(r.marca in v_def) = 0 then
      v_nova := replace(v_def, r.de, r.para);
      if length(v_nova) - length(v_def) <> length(r.para) - length(r.de) then
        raise exception 'Ponto de alteração não localizado em %.', r.funcao;
      end if;
      execute v_nova;
    end if;
  end loop;
end $alt$;

-- Fichas que ficaram com etapa liberada antes da hora: a etapa volta a aguardar a vez.
update public.ficha_aprovacoes a set status = 'aguardando'
where a.status = 'pendente' and a.decidido_em is null and a.aprovador_id is null
  and exists (select 1 from public.fichas_clientes f where f.id = a.ficha_id and f.cancelada_em is null)
  and exists (select 1 from public.ficha_aprovacoes b
              where b.ficha_id = a.ficha_id and b.ordem < a.ordem and b.status = 'pendente');

notify pgrst, 'reload schema';
commit;
