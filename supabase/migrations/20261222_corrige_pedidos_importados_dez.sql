-- Corrige a importação de pedidos de 16/12/2026: dia e mês entraram trocados (01/12 virou 12/01)
-- e os pedidos ficaram sem rota, por isso não apareciam no calendário de Pedidos.
-- Guarda a data e a rota anteriores em mc_correcao_pedidos_importados. Não apaga nada.
-- Pode rodar de novo: pedido já guardado não é alterado outra vez.
begin;

create table if not exists public.mc_correcao_pedidos_importados (
  pedido_id uuid primary key,
  data_anterior date not null,
  rota_anterior uuid,
  corrigido_em timestamptz not null default now()
);
alter table public.mc_correcao_pedidos_importados enable row level security;
revoke all on public.mc_correcao_pedidos_importados from anon, authenticated;

with novos as (
  insert into public.mc_correcao_pedidos_importados (pedido_id, data_anterior, rota_anterior)
  select p.id, p.data_pedido, p.rota_id
  from public.pedidos p
  where p.origem = 'totvs'
    and p.created_at >= '2026-12-16 15:18:00+00' and p.created_at < '2026-12-16 15:38:00+00'
    and extract(day from p.data_pedido) <= 12
  on conflict (pedido_id) do nothing
  returning pedido_id, data_anterior
), datas as (
  select n.pedido_id, p.cliente_id,
    make_date(extract(year from n.data_anterior)::int, extract(day from n.data_anterior)::int, extract(month from n.data_anterior)::int) data_certa
  from novos n join public.pedidos p on p.id = n.pedido_id
), alvo as (
  select d.*, extract(isodow from d.data_certa)::int mesmo,
    case when extract(isodow from d.data_certa) >= 5 then 1 else extract(isodow from d.data_certa)::int + 1 end seguinte,
    exists (select 1 from public.pedidos s where s.origem = 'sistema' and s.cliente_id = d.cliente_id and s.data_pedido = d.data_certa) ja_lancado
  from datas d
), rotas_cli as (
  -- Rota do dia útil seguinte ao pedido; depois a do próprio dia; depois a única rota do cliente.
  select a.pedido_id, r.id rota_id,
    case when r.dia_semana = a.seguinte then 1 when r.dia_semana = a.mesmo then 2 else 3 end grau
  from alvo a join public.cliente_rotas cr on cr.cliente_id = a.cliente_id
  join public.rotas r on r.id = cr.rota_id and r.ativo
  where not a.ja_lancado
), melhor as (
  select pedido_id, (array_agg(rota_id))[1] rota_id
  from (select x.*, min(grau) over (partition by pedido_id) melhor_grau from rotas_cli x) y
  where grau = melhor_grau
  group by pedido_id having count(distinct rota_id) = 1
)
update public.pedidos p
set data_pedido = a.data_certa, rota_id = coalesce(p.rota_id, m.rota_id)
from alvo a left join melhor m on m.pedido_id = a.pedido_id
where p.id = a.pedido_id;

commit;
