-- Meu Cliente — Grespan
-- Troca do vendedor responsável de UM cliente, pela tela de Clientes.
-- Quem pode: Administrador e Gestão de Adm. de Vendas (usuários ativos).
-- Destino: usuário ativo com papel vendedor, supervisor ou coordenador.
-- Cada troca fica registrada em carteira_movimentacoes (mesmo histórico da Gestão de Carteiras).
--
-- Idempotente. Não altera dados ao ser instalada.

begin;

create or replace function public.mc_alterar_vendedor_cliente(
  p_cliente_id uuid, p_vendedor_novo_id uuid, p_motivo text default null
) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $fn$
declare
  v_cliente public.clientes%rowtype;
  v_novo public.usuarios%rowtype;
  v_motivo text := nullif(btrim(coalesce(p_motivo, '')), '');
begin
  if auth.uid() is null or not exists (
    select 1 from public.usuarios
     where id = auth.uid() and papel in ('admin', 'gestao_adm_vendas') and ativo is distinct from false
  ) then
    raise exception 'Apenas o Administrador e a Gestão de Adm. de Vendas podem alterar o vendedor do cliente';
  end if;
  if p_cliente_id is null or p_vendedor_novo_id is null then
    raise exception 'Informe o cliente e o novo vendedor';
  end if;
  select * into v_cliente from public.clientes where id = p_cliente_id for update;
  if not found then raise exception 'Cliente não localizado'; end if;
  if v_cliente.vendedor_id is not distinct from p_vendedor_novo_id then
    raise exception 'O cliente já está com este vendedor';
  end if;
  select * into v_novo from public.usuarios
   where id = p_vendedor_novo_id and papel in ('vendedor', 'supervisor', 'coordenador') and ativo is distinct from false;
  if not found then
    raise exception 'Novo vendedor inexistente, inativo ou sem papel comercial';
  end if;

  update public.clientes set vendedor_id = p_vendedor_novo_id where id = p_cliente_id;
  insert into public.carteira_movimentacoes(
    lote_id, cliente_id, vendedor_anterior_id, vendedor_novo_id, codigo_totvs, loja_totvs, origem, motivo, realizado_por
  ) values (
    gen_random_uuid(), v_cliente.id, v_cliente.vendedor_id, p_vendedor_novo_id,
    v_cliente.codigo_totvs, v_cliente.loja_totvs, 'MANUAL',
    left(coalesce(v_motivo, 'Alteração pela tela de Clientes'), 500), auth.uid()
  );
  return jsonb_build_object('cliente_id', v_cliente.id, 'vendedor_anterior_id', v_cliente.vendedor_id,
                            'vendedor_novo_id', p_vendedor_novo_id, 'vendedor_novo_nome', v_novo.nome);
end $fn$;

revoke all on function public.mc_alterar_vendedor_cliente(uuid, uuid, text) from public, anon;
grant execute on function public.mc_alterar_vendedor_cliente(uuid, uuid, text) to authenticated, service_role;

notify pgrst, 'reload schema';

commit;
