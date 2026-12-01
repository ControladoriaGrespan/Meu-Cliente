-- Meu Cliente — Grespan
-- Edição completa do cadastro de UM cliente pela tela de Clientes (lápis), restrita ao
-- Administrador e à Gestão de Adm. de Vendas.
--
-- p_dados traz SOMENTE os campos que mudaram; o que não vier não é tocado.
-- Troca de vendedor continua registrada no histórico de carteiras (origem MANUAL).
-- Campos de sistema (id, ficha vinculada, origem, data de cadastro) não são editáveis.
--
-- Idempotente. Não altera dados ao ser instalada.

begin;

create or replace function public.mc_editar_cliente(p_cliente_id uuid, p_dados jsonb, p_motivo text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $fn$
declare
  v_permitidos constant text[] := array[
    'codigo_totvs','loja_totvs','razao_social','nome_fantasia','cnpj_cpf','telefone','email',
    'condicao_pagamento','acordo_comercial','tipo_cliente_tes','grupo_tributario_tes',
    'endereco_cep','endereco_logradouro','endereco_numero','endereco_complemento','endereco_bairro',
    'cidade','estado','endereco_latitude','endereco_longitude','ativo','tabela_preco_id','vendedor_id'];
  v_textos constant text[] := array[
    'codigo_totvs','loja_totvs','razao_social','nome_fantasia','cnpj_cpf','telefone','email',
    'condicao_pagamento','acordo_comercial','tipo_cliente_tes','grupo_tributario_tes',
    'endereco_cep','endereco_logradouro','endereco_numero','endereco_complemento','endereco_bairro',
    'cidade','estado'];
  v_ant public.clientes%rowtype;
  v_novo public.clientes%rowtype;
  v_chave text;
  v_txt text;
  v_doc text;
  v_alterados text[] := '{}';
  v_doc_repetido integer := 0;
  v_itens bigint := null;
begin
  if auth.uid() is null or not exists (
    select 1 from public.usuarios
     where id = auth.uid() and papel in ('admin', 'gestao_adm_vendas') and ativo is distinct from false
  ) then
    raise exception 'Apenas o Administrador e a Gestão de Adm. de Vendas podem editar o cadastro completo do cliente';
  end if;
  if p_cliente_id is null or p_dados is null or jsonb_typeof(p_dados) <> 'object' then
    raise exception 'Informe o cliente e os dados a alterar';
  end if;
  for v_chave in select jsonb_object_keys(p_dados) loop
    if not (v_chave = any (v_permitidos)) then
      raise exception 'Campo não editável: %', v_chave;
    end if;
  end loop;

  select * into v_ant from public.clientes where id = p_cliente_id for update;
  if not found then raise exception 'Cliente não localizado'; end if;
  v_novo := v_ant;

  -- Textos: aparados; vazio vira nulo.
  foreach v_chave in array v_textos loop
    if p_dados ? v_chave then
      v_txt := nullif(btrim(coalesce(p_dados ->> v_chave, '')), '');
      case v_chave
        when 'codigo_totvs' then v_novo.codigo_totvs := v_txt;
        when 'loja_totvs' then v_novo.loja_totvs := v_txt;
        when 'razao_social' then v_novo.razao_social := v_txt;
        when 'nome_fantasia' then v_novo.nome_fantasia := v_txt;
        when 'cnpj_cpf' then v_novo.cnpj_cpf := v_txt;
        when 'telefone' then v_novo.telefone := v_txt;
        when 'email' then v_novo.email := lower(v_txt);
        when 'condicao_pagamento' then v_novo.condicao_pagamento := v_txt;
        when 'acordo_comercial' then v_novo.acordo_comercial := v_txt;
        when 'tipo_cliente_tes' then v_novo.tipo_cliente_tes := v_txt;
        when 'grupo_tributario_tes' then v_novo.grupo_tributario_tes := v_txt;
        when 'endereco_cep' then v_novo.endereco_cep := v_txt;
        when 'endereco_logradouro' then v_novo.endereco_logradouro := v_txt;
        when 'endereco_numero' then v_novo.endereco_numero := v_txt;
        when 'endereco_complemento' then v_novo.endereco_complemento := v_txt;
        when 'endereco_bairro' then v_novo.endereco_bairro := v_txt;
        when 'cidade' then v_novo.cidade := v_txt;
        when 'estado' then v_novo.estado := upper(v_txt);
      end case;
    end if;
  end loop;
  if p_dados ? 'endereco_latitude' then v_novo.endereco_latitude := nullif(btrim(coalesce(p_dados ->> 'endereco_latitude', '')), '')::double precision; end if;
  if p_dados ? 'endereco_longitude' then v_novo.endereco_longitude := nullif(btrim(coalesce(p_dados ->> 'endereco_longitude', '')), '')::double precision; end if;
  if p_dados ? 'ativo' then
    if jsonb_typeof(p_dados -> 'ativo') <> 'boolean' then raise exception 'Situação do cliente inválida'; end if;
    v_novo.ativo := (p_dados ->> 'ativo')::boolean;
  end if;
  if p_dados ? 'tabela_preco_id' then v_novo.tabela_preco_id := nullif(btrim(coalesce(p_dados ->> 'tabela_preco_id', '')), '')::uuid; end if;
  if p_dados ? 'vendedor_id' then v_novo.vendedor_id := nullif(btrim(coalesce(p_dados ->> 'vendedor_id', '')), '')::uuid; end if;

  -- Validações: só sobre o que foi alterado.
  if v_novo.razao_social is null or length(v_novo.razao_social) < 3 then
    raise exception 'Informe a razão social';
  end if;
  if v_novo.codigo_totvs is distinct from v_ant.codigo_totvs or v_novo.loja_totvs is distinct from v_ant.loja_totvs then
    if v_novo.codigo_totvs is not null and v_novo.codigo_totvs !~ '^[0-9A-Za-z]{1,9}$' then
      raise exception 'Código TOTVS: use somente letras e números, sem espaços (até 9 caracteres)';
    end if;
    if v_novo.loja_totvs is not null and v_novo.loja_totvs !~ '^[0-9]{2}$' then
      raise exception 'Loja TOTVS: informe 2 dígitos (ex.: 01)';
    end if;
    if v_novo.codigo_totvs is not null and exists (
      select 1 from public.clientes c
       where c.id <> p_cliente_id and c.codigo_totvs = v_novo.codigo_totvs
         and (c.loja_totvs is null or v_novo.loja_totvs is null or c.loja_totvs = v_novo.loja_totvs)
    ) then
      raise exception 'O código TOTVS %/% já está vinculado a outro cliente', v_novo.codigo_totvs, coalesce(v_novo.loja_totvs, 'sem loja');
    end if;
  end if;
  if v_novo.cnpj_cpf is distinct from v_ant.cnpj_cpf and v_novo.cnpj_cpf is not null then
    v_doc := regexp_replace(v_novo.cnpj_cpf, '\D', '', 'g');
    if length(v_doc) not in (11, 14) then
      raise exception 'CNPJ/CPF: informe 14 dígitos (CNPJ) ou 11 dígitos (CPF)';
    end if;
    -- Não bloqueia: a base já tem cadastros com o mesmo documento. Apenas avisa.
    select count(*) into v_doc_repetido from public.clientes c
     where c.id <> p_cliente_id and regexp_replace(coalesce(c.cnpj_cpf, ''), '\D', '', 'g') = v_doc;
  end if;
  if v_novo.email is distinct from v_ant.email and v_novo.email is not null and v_novo.email !~ '^\S+@\S+\.\S+$' then
    raise exception 'E-mail inválido';
  end if;
  if v_novo.estado is distinct from v_ant.estado and v_novo.estado is not null and v_novo.estado !~ '^[A-Z]{2}$' then
    raise exception 'UF: informe a sigla com 2 letras';
  end if;
  if v_novo.tipo_cliente_tes is distinct from v_ant.tipo_cliente_tes and v_novo.tipo_cliente_tes is not null
     and v_novo.tipo_cliente_tes not in ('Cons.Final', 'Solidario', 'Produtor Rural') then
    raise exception 'Tipo fiscal do cliente inválido';
  end if;
  if v_novo.grupo_tributario_tes is distinct from v_ant.grupo_tributario_tes and v_novo.grupo_tributario_tes is not null
     and v_novo.grupo_tributario_tes not in ('C01', 'C02', 'C03', 'SEM GRUPO') then
    raise exception 'Grupo tributário inválido';
  end if;
  if v_novo.endereco_latitude is distinct from v_ant.endereco_latitude or v_novo.endereco_longitude is distinct from v_ant.endereco_longitude then
    if (v_novo.endereco_latitude is null) <> (v_novo.endereco_longitude is null) then
      raise exception 'Informe latitude e longitude juntas (ou deixe as duas em branco)';
    end if;
    if v_novo.endereco_latitude is not null and (abs(v_novo.endereco_latitude) > 90 or abs(v_novo.endereco_longitude) > 180
       or (v_novo.endereco_latitude = 0 and v_novo.endereco_longitude = 0)) then
      raise exception 'Latitude/longitude fora da faixa válida';
    end if;
  end if;
  if v_novo.tabela_preco_id is distinct from v_ant.tabela_preco_id and v_novo.tabela_preco_id is not null then
    if not exists (select 1 from public.tabelas_preco t where t.id = v_novo.tabela_preco_id and t.ativo is not false) then
      raise exception 'Tabela de preço não localizada ou inativa';
    end if;
    select count(*) into v_itens from public.tabela_preco_itens i where i.tabela_id = v_novo.tabela_preco_id;
  end if;
  if v_novo.vendedor_id is distinct from v_ant.vendedor_id then
    if v_novo.vendedor_id is null then
      raise exception 'Não é possível deixar o cliente sem vendedor. Selecione o novo vendedor';
    end if;
    if not exists (select 1 from public.usuarios u
                    where u.id = v_novo.vendedor_id and u.papel in ('vendedor', 'supervisor', 'coordenador') and u.ativo is distinct from false) then
      raise exception 'Novo vendedor inexistente, inativo ou sem papel comercial';
    end if;
  end if;

  select coalesce(array_agg(k order by k), '{}') into v_alterados
    from jsonb_object_keys(to_jsonb(v_novo)) k
   where to_jsonb(v_novo) -> k is distinct from to_jsonb(v_ant) -> k;
  if cardinality(v_alterados) = 0 then
    return jsonb_build_object('cliente_id', p_cliente_id, 'alterados', '[]'::jsonb);
  end if;

  update public.clientes set
    codigo_totvs = v_novo.codigo_totvs, loja_totvs = v_novo.loja_totvs, razao_social = v_novo.razao_social,
    nome_fantasia = v_novo.nome_fantasia, cnpj_cpf = v_novo.cnpj_cpf, telefone = v_novo.telefone, email = v_novo.email,
    condicao_pagamento = v_novo.condicao_pagamento, acordo_comercial = v_novo.acordo_comercial,
    tipo_cliente_tes = v_novo.tipo_cliente_tes, grupo_tributario_tes = v_novo.grupo_tributario_tes,
    endereco_cep = v_novo.endereco_cep, endereco_logradouro = v_novo.endereco_logradouro, endereco_numero = v_novo.endereco_numero,
    endereco_complemento = v_novo.endereco_complemento, endereco_bairro = v_novo.endereco_bairro,
    cidade = v_novo.cidade, estado = v_novo.estado,
    endereco_latitude = v_novo.endereco_latitude, endereco_longitude = v_novo.endereco_longitude,
    ativo = v_novo.ativo, tabela_preco_id = v_novo.tabela_preco_id, vendedor_id = v_novo.vendedor_id
  where id = p_cliente_id;

  if v_novo.vendedor_id is distinct from v_ant.vendedor_id then
    insert into public.carteira_movimentacoes(
      lote_id, cliente_id, vendedor_anterior_id, vendedor_novo_id, codigo_totvs, loja_totvs, origem, motivo, realizado_por
    ) values (
      gen_random_uuid(), p_cliente_id, v_ant.vendedor_id, v_novo.vendedor_id, v_novo.codigo_totvs, v_novo.loja_totvs, 'MANUAL',
      left(coalesce(nullif(btrim(coalesce(p_motivo, '')), ''), 'Alteração pela tela de Clientes'), 500), auth.uid()
    );
  end if;

  return jsonb_build_object('cliente_id', p_cliente_id, 'alterados', to_jsonb(v_alterados),
    'documento_repetido', v_doc_repetido, 'itens_na_tabela', v_itens);
end $fn$;

revoke all on function public.mc_editar_cliente(uuid, jsonb, text) from public, anon;
grant execute on function public.mc_editar_cliente(uuid, jsonb, text) to authenticated, service_role;

notify pgrst, 'reload schema';

commit;
