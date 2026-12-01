-- Meu Cliente — Grespan
-- 1) Exportação TOTVS por lotes: a rota pode ser exportada a qualquer momento. Cada lote leva
--    só os pedidos ainda não exportados. A justificativa passa a ser exigida somente quando o
--    lote contém pedido que JÁ foi exportado antes (reexportação) — é a trava contra subir o
--    mesmo pedido duas vezes no Protheus. Antes, qualquer segunda exportação da rota/data
--    exigia justificativa, mesmo com pedidos novos.
-- 2) Logística: a função que entrega o consumo previsto das fichas da fila passa a entregar
--    também a cidade e a UF (de entrega; na falta, a do cadastro).
--
-- Idempotente. Não altera dados.

begin;

create or replace function public.registrar_exportacao_totvs(
  p_rota_id uuid, p_data_pedido date, p_arquivos jsonb, p_pedidos jsonb,
  p_itens_quantidade integer, p_assinatura_conteudo text, p_motivo_reexportacao text default null
) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $fn$
declare v_user uuid; v_tentativa integer; v_id uuid; v_repetidos integer;
begin
  v_user := auth.uid();
  if v_user is null or not exists (select 1 from public.usuarios u where u.id = v_user and u.ativo = true) then
    raise exception 'Usuario sem acesso para registrar exportacao';
  end if;
  if p_rota_id is null or p_data_pedido is null or p_arquivos is null or p_pedidos is null
     or jsonb_typeof(p_arquivos) is distinct from 'array' or jsonb_typeof(p_pedidos) is distinct from 'array'
     or jsonb_array_length(p_arquivos) = 0 or jsonb_array_length(p_pedidos) = 0
     or p_itens_quantidade is null or p_itens_quantidade <= 0
     or length(trim(coalesce(p_assinatura_conteudo, ''))) < 8 then
    raise exception 'Dados de exportacao incompletos';
  end if;
  -- Impede duas exportacoes concorrentes da mesma rota e data de receberem o mesmo numero.
  perform pg_advisory_xact_lock(hashtextextended(p_rota_id::text || ':' || p_data_pedido::text, 0));
  select coalesce(max(tentativa), 0) + 1 into v_tentativa from public.totvs_exportacoes
   where rota_id = p_rota_id and data_pedido = p_data_pedido;
  -- Pedidos deste lote que ja constam em exportacao anterior da mesma rota/data.
  select count(*) into v_repetidos
    from jsonb_array_elements_text(p_pedidos) novo(codigo)
   where exists (
     select 1 from public.totvs_exportacoes e
      cross join lateral jsonb_array_elements_text(e.pedidos) antigo(codigo)
      where e.rota_id = p_rota_id and e.data_pedido = p_data_pedido and antigo.codigo = novo.codigo
   );
  if v_repetidos > 0 and length(trim(coalesce(p_motivo_reexportacao, ''))) < 10 then
    raise exception 'Reexportacao exige justificativa com pelo menos 10 caracteres (% pedido(s) ja exportado(s))', v_repetidos;
  end if;
  insert into public.totvs_exportacoes(rota_id, data_pedido, usuario_id, tentativa, tipo, motivo_reexportacao,
    arquivos, pedidos, itens_quantidade, assinatura_conteudo)
  values (p_rota_id, p_data_pedido, v_user, v_tentativa,
    case when v_repetidos > 0 then 'reexportacao' else 'inicial' end,
    case when v_repetidos > 0 then trim(p_motivo_reexportacao) else null end,
    p_arquivos, p_pedidos, p_itens_quantidade, p_assinatura_conteudo)
  returning id into v_id;
  return v_id;
end;
$fn$;

drop function if exists public.mc_logistica_consumo_fichas();
create function public.mc_logistica_consumo_fichas()
returns table (ficha_id uuid, consumo_previsto numeric, cidade text, estado text)
language plpgsql stable security definer set search_path = public, pg_temp as $fn$
begin
  if not public.usuario_acessa_logistica() then
    raise exception 'Acesso restrito à Logística' using errcode = '42501';
  end if;
  return query
    select f.id, f.consumo_previsto::numeric,
           coalesce(nullif(btrim(f.entrega_cidade), ''), f.cidade)::text,
           coalesce(nullif(btrim(f.entrega_estado), ''), f.estado)::text
      from public.fichas_clientes f
     where exists (select 1 from public.logistica_fichas l where l.ficha_id = f.id);
end $fn$;
revoke all on function public.mc_logistica_consumo_fichas() from public, anon;
grant execute on function public.mc_logistica_consumo_fichas() to authenticated, service_role;

notify pgrst, 'reload schema';

commit;
