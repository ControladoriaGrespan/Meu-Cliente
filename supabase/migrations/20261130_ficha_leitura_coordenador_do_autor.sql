-- Meu Cliente — Grespan
-- Ficha cadastrada por Supervisor: o Coordenador dele precisa ler a ficha para aprovar.
--
-- A regra de leitura de fichas cobria o autor, o supervisor do autor e o coordenador do
-- supervisor do autor. Com o Supervisor cadastrando ficha, o autor passou a responder
-- direto ao Coordenador, e esse caso não estava coberto: a etapa aparecia em Pendências
-- sem os dados da ficha ("acesso aos dados da ficha está bloqueado").
--
-- Acrescenta uma regra de leitura (não remove nem altera as existentes): o Coordenador
-- lê as fichas cujo autor está vinculado diretamente a ele.
--
-- Idempotente. Não altera dados.

begin;

drop policy if exists fichas_select_coordenador_do_autor on public.fichas_clientes;
create policy fichas_select_coordenador_do_autor on public.fichas_clientes
  for select to authenticated
  using (
    exists (
      select 1 from public.usuarios v
       where v.id = fichas_clientes.vendedor_id
         and v.coordenador_id = (select auth.uid())
    )
  );

commit;
