-- Fluxo de "Aviso" da Análise de Crédito: o analista registra crédito, condição e risco
-- com PARECER DESFAVORÁVEL e a ficha segue para o Financeiro e a Diretoria, que veem o motivo.
-- A Diretoria passa a registrar qual prazo de pagamento vale (Comercial ou Análise de Crédito).
-- Idempotente; não altera dados existentes (colunas novas nascem vazias).
begin;

alter table public.fichas_clientes
  add column if not exists parecer_credito text,
  add column if not exists prazo_pagamento_final text,
  add column if not exists prazo_pagamento_origem text;

do $chk$
begin
  if not exists (select 1 from pg_constraint where conname='fichas_clientes_parecer_credito_check') then
    alter table public.fichas_clientes add constraint fichas_clientes_parecer_credito_check
      check (parecer_credito is null or parecer_credito='desfavoravel');
  end if;
  if not exists (select 1 from pg_constraint where conname='fichas_clientes_prazo_pagamento_origem_check') then
    alter table public.fichas_clientes add constraint fichas_clientes_prazo_pagamento_origem_check
      check (prazo_pagamento_origem is null or prazo_pagamento_origem in ('comercial','analise_credito'));
  end if;
end $chk$;

comment on column public.fichas_clientes.parecer_credito is 'desfavoravel = a Análise de Crédito encaminhou a ficha com aviso (motivo em observacoes_credito). Nulo = análise normal.';
comment on column public.fichas_clientes.prazo_pagamento_final is 'Prazo de pagamento escolhido pela Diretoria ao aprovar a ficha.';
comment on column public.fichas_clientes.prazo_pagamento_origem is 'De onde veio o prazo escolhido pela Diretoria: comercial ou analise_credito.';

-- A análise normal passa a limpar um parecer desfavorável antigo (ficha reanalisada após ajuste).
-- A função existente é alterada só nesse ponto, a partir do próprio texto gravado no banco.
do $alt$
declare v_def text; v_nova text;
begin
  select pg_get_functiondef(p.oid) into v_def from pg_proc p
  where p.pronamespace='public'::regnamespace and p.proname='mc_registrar_analise_credito_ficha';
  if v_def is null then raise exception 'Função mc_registrar_analise_credito_ficha não encontrada.'; end if;
  if position('parecer_credito' in v_def)=0 then
    v_nova:=replace(v_def,'analise_credito_em=now()','analise_credito_em=now(), parecer_credito=NULL');
    if v_nova=v_def or (length(v_nova)-length(v_def))<>length(', parecer_credito=NULL') then
      raise exception 'Não foi possível localizar o ponto de alteração da análise de crédito.';
    end if;
    execute v_nova;
  end if;
end $alt$;

create or replace function public.mc_registrar_aviso_credito_ficha(
  p_aprovacao uuid, p_credito numeric, p_condicao text, p_risco text, p_motivo text)
returns integer
language plpgsql
security definer
set search_path = ''
as $fn$
declare
  v_ordem integer; v_ficha uuid;
begin
  if nullif(btrim(coalesce(p_motivo,'')),'') is null then
    raise exception 'Informe o motivo do parecer desfavorável.';
  end if;
  -- Mesmas validações, permissões e avanço de fila da análise normal (segue para o Financeiro).
  v_ordem:=public.mc_registrar_analise_credito_ficha(p_aprovacao,p_credito,p_condicao,p_risco,btrim(p_motivo),false);
  select a.ficha_id into v_ficha from public.ficha_aprovacoes a where a.id=p_aprovacao;
  update public.fichas_clientes set parecer_credito='desfavoravel', analise_credito_por=auth.uid()
  where id=v_ficha;
  if not found then raise exception 'Ficha não encontrada.'; end if;
  return v_ordem;
end;
$fn$;

revoke execute on function public.mc_registrar_aviso_credito_ficha(uuid,numeric,text,text,text) from public, anon;
grant execute on function public.mc_registrar_aviso_credito_ficha(uuid,numeric,text,text,text) to authenticated;

notify pgrst,'reload schema';
commit;
