-- Manutenção completa/corrige o endereço de uma demanda de equipamentos (entrega, troca, retirada).
-- Vale para a demanda e para as partes do mesmo desmembramento que ainda não foram concluídas.
-- Não altera o cadastro do cliente. Idempotente.
begin;

create or replace function public.mc_atualizar_endereco_demanda(
  p_entrega uuid, p_rua text, p_numero text, p_bairro text, p_cidade text, p_estado text, p_cep text)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_perfil text; v_ativo boolean; v_e public.entregas_equipamentos%rowtype; v_raiz uuid; v_n integer;
  v_rua text:=nullif(btrim(coalesce(p_rua,'')),'');
  v_cidade text:=nullif(btrim(coalesce(p_cidade,'')),'');
  v_estado text:=upper(nullif(btrim(coalesce(p_estado,'')),''));
  v_cep text:=nullif(regexp_replace(coalesce(p_cep,''),'\D','','g'),'');
begin
  if auth.uid() is null then raise exception 'Usuário não autenticado'; end if;
  select u.papel::text,u.ativo into v_perfil,v_ativo from public.usuarios u where u.id=auth.uid();
  if v_perfil is null or v_perfil not in ('manutencao','admin') or v_ativo is distinct from true then
    raise exception 'Somente a Manutenção pode alterar o endereço da demanda.';
  end if;
  if v_rua is null or lower(v_rua) in ('não informado','nao informado') then raise exception 'Informe a rua.'; end if;
  if v_cidade is null or lower(v_cidade) in ('não informado','nao informado') then raise exception 'Informe a cidade.'; end if;
  if v_estado is null or v_estado !~ '^[A-Z]{2}$' then raise exception 'Informe a UF com duas letras.'; end if;
  if v_cep is not null and length(v_cep)<>8 then raise exception 'O CEP deve ter 8 dígitos.'; end if;

  select * into v_e from public.entregas_equipamentos where id=p_entrega for update;
  if not found then raise exception 'Demanda não encontrada.'; end if;
  if v_e.status in ('concluida','cancelada') then
    raise exception 'A demanda já foi concluída ou cancelada; o endereço não pode mais ser alterado.';
  end if;

  v_raiz:=coalesce(v_e.demanda_origem_id,v_e.id);
  update public.entregas_equipamentos e set
    endereco_rua=v_rua,
    endereco_numero=coalesce(nullif(btrim(coalesce(p_numero,'')),''),'S/N'),
    endereco_bairro=coalesce(nullif(btrim(coalesce(p_bairro,'')),''),'Não informado'),
    endereco_cidade=v_cidade,
    endereco_estado=v_estado,
    endereco_cep=coalesce(substr(v_cep,1,5)||'-'||substr(v_cep,6,3),'Não informado'),
    updated_at=now()
  where (e.id=v_raiz or e.demanda_origem_id=v_raiz) and e.status not in ('concluida','cancelada');
  get diagnostics v_n=row_count;
  return v_n;
end;
$fn$;

revoke execute on function public.mc_atualizar_endereco_demanda(uuid,text,text,text,text,text,text) from public, anon;
grant execute on function public.mc_atualizar_endereco_demanda(uuid,text,text,text,text,text,text) to authenticated;

notify pgrst,'reload schema';
commit;
