-- =================================================================
-- MIGRAÇÃO 01 — Controle de saques (divisão 50/50) e reserva de 8 horas
-- Rodar UMA VEZ no SQL Editor do Supabase (projeto já em uso).
-- Pode rodar de novo sem problema: nada é duplicado.
-- =================================================================

-- Quem divide o dinheiro arrecadado (partes iguais)
alter table rifa_config add column if not exists socios text[] not null default array['Luciano','Tiago'];

-- Cada retirada de dinheiro (saque da conta ou dinheiro recebido em mãos)
create table if not exists rifa_saques (
  id          uuid primary key default gen_random_uuid(),
  data        date not null default current_date,
  pessoa      text not null,
  valor       numeric(10,2) not null check (valor > 0),
  observacao  text,
  criado_em   timestamptz not null default now(),
  criado_por  text
);

alter table rifa_saques enable row level security;
drop policy if exists admin_all on rifa_saques;
create policy admin_all on rifa_saques for all to authenticated
  using (rifa_is_admin()) with check (rifa_is_admin());

-- Reserva passa a durar 8 horas (480 minutos)
update rifa_config set minutos_reserva = 480 where id = 1;

select 'Migração aplicada' as resultado,
       (select minutos_reserva from rifa_config where id = 1) as minutos_reserva,
       (select socios from rifa_config where id = 1) as socios;
