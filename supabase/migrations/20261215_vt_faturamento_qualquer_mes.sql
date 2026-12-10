-- Importação de faturamento: libera qualquer mês (antes: somente jan–out/2026).
-- Mantém a exigência de o campo "mes" ser sempre o dia 1 do mês.
-- Idempotente; não altera dados.
alter table public.vt_faturamento_mensal drop constraint if exists vt_faturamento_mensal_mes_check;
alter table public.vt_faturamento_mensal add constraint vt_faturamento_mensal_mes_check
  check (mes >= date '2020-01-01' and extract(day from mes) = 1);
