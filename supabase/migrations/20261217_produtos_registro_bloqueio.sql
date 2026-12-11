-- Cadastro de Itens: registro de quando, por quem e por que um item foi bloqueado.
-- O bloqueio em si é produtos.ativo = false (já usado pelas telas para listar só os itens ativos).
-- Idempotente; não altera dados.
alter table public.produtos
  add column if not exists bloqueado_em timestamptz,
  add column if not exists bloqueado_por uuid,
  add column if not exists bloqueio_motivo text;
notify pgrst, 'reload schema';
