-- Adm. de Vendas sem Supervisor ATIVO vinculado enxerga a carteira completa.
-- Antes, um vínculo antigo com Supervisor inativo contava como vínculo e escondia todos os clientes.
-- Só altera um ponto do texto de uma função existente; não altera tabelas, vínculos nem dados.
begin;

do $alt$
declare
  v_def text; v_nova text;
  v_de text := 'FROM public.adm_vendas_supervisores c0';
  v_para text := 'FROM public.adm_vendas_supervisores c0 JOIN public.usuarios s0 ON s0.id = c0.supervisor_id AND s0.ativo = true';
begin
  select pg_get_functiondef(p.oid) into v_def from pg_proc p
  where p.pronamespace = 'public'::regnamespace and p.proname = 'pode_ver_cliente_modular';
  if v_def is null then raise exception 'Função pode_ver_cliente_modular não encontrada.'; end if;
  if position(v_para in v_def) = 0 then
    v_nova := replace(v_def, v_de, v_para);
    if length(v_nova) - length(v_def) <> length(v_para) - length(v_de) then
      raise exception 'Ponto de alteração não localizado em pode_ver_cliente_modular.';
    end if;
    execute v_nova;
  end if;
end $alt$;

notify pgrst, 'reload schema';
commit;
