-- Meu Cliente — Grespan
-- 1) Check-in imediato: quando há atendimento em andamento, a mensagem passa a dizer QUAL
--    (cliente e data/hora do check-in). Atendimento aberto de semana anterior não aparece
--    na agenda da semana atual e o técnico não sabia o que finalizar. A regra não muda.
-- 2) Troca da tabela de preço de UM cliente pela tela de Clientes, restrita ao Administrador
--    e à Gestão de Adm. de Vendas.
--
-- Idempotente. Não altera dados ao ser instalada.

begin;

do $msg$
declare
  v_def text;
  v_velho text := $t$RAISE EXCEPTION 'Já existe visita em andamento. Finalize o checkout antes de iniciar outra';$t$;
  v_novo text := $t$RAISE EXCEPTION 'Já existe visita em andamento: % (check-in em %). Finalize o checkout dela antes de iniciar outra. Se ela não aparecer na agenda desta semana, volte para a semana do check-in', -- mc: informa a visita aberta
      (SELECT coalesce(nullif(btrim(c.nome_fantasia),''), c.razao_social, 'cliente não identificado')
         FROM public.visitas_tecnicas v LEFT JOIN public.clientes c ON c.id=v.cliente_id
        WHERE v.tecnico_id=auth.uid() AND v.status='em_andamento' ORDER BY v.checkin_em LIMIT 1),
      (SELECT to_char(v.checkin_em AT TIME ZONE 'America/Sao_Paulo','DD/MM/YYYY HH24:MI')
         FROM public.visitas_tecnicas v
        WHERE v.tecnico_id=auth.uid() AND v.status='em_andamento' ORDER BY v.checkin_em LIMIT 1);$t$;
begin
  select pg_get_functiondef(p.oid) into strict v_def
    from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = 'vt_checkin_imediato';
  if position('mc: informa a visita aberta' in v_def) = 0 then
    if (length(v_def) - length(replace(v_def, v_velho, ''))) / length(v_velho) <> 1 then
      raise exception 'vt_checkin_imediato: trecho da mensagem não encontrado. Revisar antes de migrar.';
    end if;
    execute replace(v_def, v_velho, v_novo);
  end if;
end
$msg$;

create or replace function public.mc_alterar_tabela_preco_cliente(p_cliente_id uuid, p_tabela_id uuid)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $fn$
declare
  v_anterior uuid;
  v_tabela public.tabelas_preco%rowtype;
begin
  if auth.uid() is null or not exists (
    select 1 from public.usuarios
     where id = auth.uid() and papel in ('admin', 'gestao_adm_vendas') and ativo is distinct from false
  ) then
    raise exception 'Apenas o Administrador e a Gestão de Adm. de Vendas podem alterar a tabela de preço do cliente';
  end if;
  if p_cliente_id is null or p_tabela_id is null then
    raise exception 'Informe o cliente e a tabela de preço';
  end if;
  select * into v_tabela from public.tabelas_preco where id = p_tabela_id;
  if not found then raise exception 'Tabela de preço não localizada'; end if;
  if v_tabela.ativo is false then raise exception 'A tabela de preço selecionada está inativa'; end if;
  select tabela_preco_id into v_anterior from public.clientes where id = p_cliente_id for update;
  if not found then raise exception 'Cliente não localizado'; end if;
  if v_anterior is not distinct from p_tabela_id then
    raise exception 'O cliente já está nesta tabela de preço';
  end if;
  update public.clientes set tabela_preco_id = p_tabela_id where id = p_cliente_id;
  return jsonb_build_object('cliente_id', p_cliente_id, 'tabela_anterior_id', v_anterior, 'tabela_nova_id', p_tabela_id,
    'tabela_codigo', v_tabela.codigo,
    'itens_na_tabela', (select count(*) from public.tabela_preco_itens i where i.tabela_id = p_tabela_id));
end $fn$;

revoke all on function public.mc_alterar_tabela_preco_cliente(uuid, uuid) from public, anon;
grant execute on function public.mc_alterar_tabela_preco_cliente(uuid, uuid) to authenticated, service_role;

notify pgrst, 'reload schema';

commit;
