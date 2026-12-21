-- Bonificação: baixa manual pela Administração de Vendas com o número do pedido do Protheus.
-- Para quando o pedido não é digitado no Meu Cliente. Pode ser parcial: a bonificação só passa a
-- Concluída quando o saldo de todos os itens zera. Nada é apagado; pode ser executada mais de uma vez.
begin;

create table if not exists public.solicitacao_bonificacao_baixas (
  id uuid primary key default gen_random_uuid(),
  lote uuid not null,
  solicitacao_id uuid not null references public.solicitacoes(id),
  produto_id uuid not null references public.produtos(id),
  quantidade numeric not null check (quantidade > 0),
  pedido_protheus text not null check (pedido_protheus ~ '^[0-9]{6}$'),
  baixado_por uuid not null references public.usuarios(id),
  baixado_em timestamptz not null default now(),
  pedido_protheus_anterior text,
  corrigido_por uuid references public.usuarios(id),
  corrigido_em timestamptz
);
create index if not exists solicitacao_bonificacao_baixas_sol_idx
  on public.solicitacao_bonificacao_baixas(solicitacao_id, produto_id);

alter table public.solicitacao_bonificacao_baixas enable row level security;
revoke all on public.solicitacao_bonificacao_baixas from public, anon, authenticated;
grant select on public.solicitacao_bonificacao_baixas to authenticated;

-- Leitura: quem enxerga a solicitação enxerga as baixas. Gravação só pelas funções abaixo.
do $pol$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public'
      and tablename = 'solicitacao_bonificacao_baixas' and policyname = 'mc_bon_baixas_select') then
    create policy mc_bon_baixas_select on public.solicitacao_bonificacao_baixas for select to authenticated
    using (
      exists (select 1 from public.solicitacoes s where s.id = solicitacao_bonificacao_baixas.solicitacao_id)
      or exists (select 1 from public.usuarios u where u.id = auth.uid() and u.ativo = true
        and u.papel::text in ('adm_vendas','gestao_adm_vendas','admin'))
    );
  end if;
end
$pol$;

-- Saldo = aprovado - (itens de bonificação em pedidos do Meu Cliente + baixas manuais).
create or replace function public.mc_saldo_itens_bonificacao(p_solicitacao_id uuid)
returns table (produto_id uuid, aprovada numeric, saldo numeric, ordem integer)
language sql
set search_path = public, pg_temp
as $$
  with aprovados as (
    select i.produto_id, i.quantidade, i.ordem
    from public.solicitacao_bonificacao_itens i where i.solicitacao_id = p_solicitacao_id
    union all
    select s.produto_id, s.quantidade, 1
    from public.solicitacoes s
    where s.id = p_solicitacao_id and s.produto_id is not null and s.quantidade > 0
      and not exists (select 1 from public.solicitacao_bonificacao_itens i where i.solicitacao_id = s.id)
  ), utilizados as (
    select x.produto_id, sum(x.quantidade) as quantidade
    from (
      select i.produto_id, i.quantidade
      from public.pedido_itens i where i.solicitacao_bonificacao_id = p_solicitacao_id
      union all
      select m.produto_id, m.quantidade
      from public.solicitacao_bonificacao_baixas m where m.solicitacao_id = p_solicitacao_id
    ) x
    group by x.produto_id
  )
  select a.produto_id, a.quantidade, a.quantidade - coalesce(u.quantidade, 0), a.ordem
  from aprovados a left join utilizados u using (produto_id);
$$;

-- Bonificação com baixa parcial (por pedido do Meu Cliente ou manual) não muda de situação enquanto houver saldo.
create or replace function public.mc_proteger_saldo_bonificacao()
returns trigger language plpgsql security definer
set search_path = public, pg_temp
as $$
begin
  if (new.status_fluxo is distinct from 'aprovada' or new.pedido_id is not null)
    and (exists (select 1 from public.pedido_itens where solicitacao_bonificacao_id = old.id)
      or exists (select 1 from public.solicitacao_bonificacao_baixas where solicitacao_id = old.id))
    and exists (select 1 from public.mc_saldo_itens_bonificacao(old.id) where saldo > 0) then
    raise exception 'A solicitação ainda possui saldo de bonificação.';
  end if;
  return new;
end;
$$;

-- Dados para o popup: itens com saldo e baixas já registradas.
create or replace function public.mc_bonificacao_baixas_dados(p_solicitacao_id uuid)
returns jsonb language plpgsql stable security definer
set search_path = public, pg_temp
as $$
begin
  if not exists (select 1 from public.usuarios u where u.id = auth.uid() and u.ativo
    and u.papel::text in ('adm_vendas','gestao_adm_vendas','admin')) then
    raise exception 'Consulta restrita à Administração de Vendas.';
  end if;
  return jsonb_build_object(
    'itens', coalesce((
      select jsonb_agg(jsonb_build_object('produto_id', a.produto_id, 'codigo', p.codigo, 'descricao', p.descricao,
        'unidade', p.unidade, 'aprovada', a.aprovada, 'saldo', a.saldo) order by a.ordem, p.codigo)
      from public.mc_saldo_itens_bonificacao(p_solicitacao_id) a join public.produtos p on p.id = a.produto_id
    ), '[]'::jsonb),
    'em_pedidos', exists (select 1 from public.pedido_itens i where i.solicitacao_bonificacao_id = p_solicitacao_id),
    'baixas', coalesce((
      select jsonb_agg(to_jsonb(l) order by l.baixado_em)
      from (
        select m.lote, min(m.pedido_protheus) as pedido_protheus, min(m.baixado_em) as baixado_em,
          (select u.nome from public.usuarios u where u.id = (array_agg(m.baixado_por))[1]) as baixado_por,
          min(m.pedido_protheus_anterior) as pedido_protheus_anterior, max(m.corrigido_em) as corrigido_em,
          jsonb_agg(jsonb_build_object('codigo', p.codigo, 'descricao', p.descricao, 'unidade', p.unidade,
            'quantidade', m.quantidade) order by p.codigo) as itens
        from public.solicitacao_bonificacao_baixas m join public.produtos p on p.id = m.produto_id
        where m.solicitacao_id = p_solicitacao_id
        group by m.lote
      ) l
    ), '[]'::jsonb)
  );
end;
$$;

-- Baixa manual: exige o número do pedido do Protheus. Conclui a bonificação quando o saldo zera.
create or replace function public.mc_baixar_bonificacao_protheus(
  p_solicitacao_id uuid, p_pedido_protheus text, p_itens jsonb
) returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_s public.solicitacoes%rowtype;
  v_ped text := btrim(coalesce(p_pedido_protheus, ''));
  v_lote uuid := gen_random_uuid();
  v_concluida boolean;
begin
  if not exists (select 1 from public.usuarios u where u.id = auth.uid() and u.ativo
    and u.papel::text in ('adm_vendas','gestao_adm_vendas','admin')) then
    raise exception 'Somente a Administração de Vendas pode concluir bonificações.';
  end if;
  if v_ped !~ '^[0-9]{1,6}$' or v_ped::integer = 0 then
    raise exception 'Informe o número do pedido do Protheus: somente números, até 6 dígitos.';
  end if;
  v_ped := lpad(v_ped, 6, '0');

  select * into v_s from public.solicitacoes where id = p_solicitacao_id for update;
  if not found then raise exception 'Solicitação não encontrada.'; end if;
  if v_s.categoria is distinct from 'bonificacao' then
    raise exception 'Esta conclusão vale apenas para bonificações.';
  end if;
  if v_s.status_fluxo = 'concluida' then raise exception 'Esta bonificação já está concluída.'; end if;
  if v_s.status_fluxo is distinct from 'aprovada' or v_s.pedido_id is not null then
    raise exception 'A bonificação precisa estar aprovada e pendente de realização.';
  end if;
  if not exists (select 1 from public.solicitacao_aprovacoes a
      where a.solicitacao_id = v_s.id and a.etapa = 'diretoria' and a.status = 'aprovado')
    or not exists (select 1 from public.solicitacao_aprovacoes a
      where a.solicitacao_id = v_s.id and a.etapa = 'financeiro' and a.status in ('aprovado','reprovado'))
    or exists (select 1 from public.solicitacao_aprovacoes a where a.solicitacao_id = v_s.id
      and not (a.status in ('aprovado','nao_aplica') or (a.etapa = 'financeiro' and a.status = 'reprovado'))) then
    raise exception 'A bonificação exige parecer Financeiro e aprovação final da Diretoria.';
  end if;

  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'Informe a quantidade atendida de pelo menos um item.';
  end if;
  if exists (
    select 1 from jsonb_to_recordset(p_itens) as j(produto_id uuid, quantidade numeric)
    left join public.mc_saldo_itens_bonificacao(v_s.id) a on a.produto_id = j.produto_id
    where j.produto_id is null or not coalesce(j.quantidade > 0 and j.quantidade = round(j.quantidade, 3)
      and j.quantidade <= a.saldo, false)
  ) or exists (
    select 1 from jsonb_to_recordset(p_itens) as j(produto_id uuid) group by j.produto_id having count(*) > 1
  ) then
    raise exception 'Confira as quantidades: devem ser maiores que zero e não passar do saldo de cada item.';
  end if;

  insert into public.solicitacao_bonificacao_baixas (lote, solicitacao_id, produto_id, quantidade, pedido_protheus, baixado_por)
  select v_lote, v_s.id, j.produto_id, j.quantidade, v_ped, auth.uid()
  from jsonb_to_recordset(p_itens) as j(produto_id uuid, quantidade numeric);

  v_concluida := not exists (select 1 from public.mc_saldo_itens_bonificacao(v_s.id) where saldo > 0);
  if v_concluida then
    update public.solicitacoes set status_fluxo = 'concluida' where id = v_s.id and status_fluxo = 'aprovada';
  end if;
  return jsonb_build_object('situacao', case when v_concluida then 'concluida' else 'parcial' end,
    'pedido_protheus', v_ped, 'lote', v_lote);
end;
$$;

-- Correção do número digitado errado: somente o Administrador. Guarda o número anterior.
create or replace function public.mc_corrigir_pedido_baixa_bonificacao(p_lote uuid, p_pedido_protheus text)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_ped text := btrim(coalesce(p_pedido_protheus, ''));
  v_atual text;
begin
  if not exists (select 1 from public.usuarios u where u.id = auth.uid() and u.ativo and u.papel::text = 'admin') then
    raise exception 'Somente o Administrador pode corrigir o número do pedido.';
  end if;
  if v_ped !~ '^[0-9]{1,6}$' or v_ped::integer = 0 then
    raise exception 'Informe o número do pedido do Protheus: somente números, até 6 dígitos.';
  end if;
  v_ped := lpad(v_ped, 6, '0');
  select min(m.pedido_protheus) into v_atual from public.solicitacao_bonificacao_baixas m where m.lote = p_lote;
  if v_atual is null then raise exception 'Baixa não encontrada.'; end if;
  if v_atual = v_ped then raise exception 'O número informado é igual ao atual.'; end if;
  update public.solicitacao_bonificacao_baixas
  set pedido_protheus_anterior = pedido_protheus, pedido_protheus = v_ped,
      corrigido_por = auth.uid(), corrigido_em = now()
  where lote = p_lote;
  return jsonb_build_object('pedido_protheus', v_ped, 'anterior', v_atual);
end;
$$;

-- Relatório de bonificações: mostra o pedido do Protheus e cada baixa manual no histórico.
do $rel$
declare
  v_def text;
  v_a text := $t$    'pedido',(select p.codigo from public.pedidos p where p.id=b.pedido_id),$t$;
  v_b text := $t$        select b.cancelada_em,92,'Cancelada',null,b.cancelada_por,b.cancelamento_motivo where b.cancelada_em is not null$t$;
  v_n integer;
begin
  select pg_get_functiondef(p.oid), length(p.prosrc) into v_def, v_n
  from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = 'mc_relatorio_bonificacoes';
  if v_def is null then raise exception 'mc_relatorio_bonificacoes não encontrada.'; end if;
  if position('solicitacao_bonificacao_baixas' in v_def) > 0 then return; end if;
  if position(v_a in v_def) = 0 or position(v_b in v_def) = 0 then
    raise exception 'mc_relatorio_bonificacoes mudou: revisar a migração antes de aplicar.';
  end if;
  v_def := replace(v_def, v_a, v_a || $t$ 'pedido_protheus',(select string_agg(distinct m.pedido_protheus,', ') from public.solicitacao_bonificacao_baixas m where m.solicitacao_id=b.id),$t$);
  v_def := replace(v_def, v_b, $t$        select m.baixado_em,89,'Baixa pelo pedido Protheus '||m.pedido_protheus,null,m.baixado_por,m.itens from (select min(y.baixado_em) as baixado_em,min(y.pedido_protheus) as pedido_protheus,(array_agg(y.baixado_por))[1] as baixado_por,string_agg(rtrim(to_char(y.quantidade,'FM999999990.999'),'.')||' '||coalesce(pr2.unidade,'')||' '||pr2.codigo,' · ' order by pr2.codigo) as itens from public.solicitacao_bonificacao_baixas y join public.produtos pr2 on pr2.id=y.produto_id where y.solicitacao_id=b.id group by y.lote) m union all$t$ || v_b);
  execute v_def;
end
$rel$;

revoke all on function public.mc_bonificacao_baixas_dados(uuid),
  public.mc_baixar_bonificacao_protheus(uuid, text, jsonb),
  public.mc_corrigir_pedido_baixa_bonificacao(uuid, text) from public, anon;
grant execute on function public.mc_bonificacao_baixas_dados(uuid),
  public.mc_baixar_bonificacao_protheus(uuid, text, jsonb),
  public.mc_corrigir_pedido_baixa_bonificacao(uuid, text) to authenticated;

notify pgrst, 'reload schema';
commit;
