-- =====================================================================
-- STAR DRÓB — Paliwo: licznik zbiornika przed i po tankowaniu / dostawie.
-- Uruchom w Supabase → SQL Editor. Można uruchamiać wielokrotnie. Nic nie zmienia w istniejących wpisach.
-- =====================================================================
alter table public.fuel_entries add column if not exists meter_before numeric check (meter_before >= 0);
alter table public.fuel_entries add column if not exists meter_after  numeric check (meter_after >= 0);
