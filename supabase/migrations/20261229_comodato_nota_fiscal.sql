-- Comodato: número da NF emitida para cada equipamento (obrigatório na tela para gerar o contrato de Envio).
-- Só acrescenta a coluna; nada é apagado e os registros existentes ficam com o campo vazio.
alter table public.comodato_equipamentos add column if not exists nota_fiscal text;
notify pgrst, 'reload schema';
