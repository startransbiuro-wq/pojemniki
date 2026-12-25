-- =====================================================================
-- STAR DRÓB — FAKTURY I PŁATNOŚCI (beta), etap 2. Wymaga wcześniej uruchomionego migracja-magazyn.sql.
-- Faktury sprzedaży (ręcznie albo z zamówień skompletowanych przez magazyn), WZ zdejmujące towar ze stanu,
-- wpłaty, rozrachunki, import wyciągu. Dostęp tylko administrator (uprawnienie „Użytkownicy”).
-- Uruchom w Supabase → SQL Editor. Można uruchamiać wielokrotnie.
-- =====================================================================

-- WZ (wydanie zewnętrzne) jako nowy rodzaj dokumentu magazynowego
alter table public.mt_docs drop constraint if exists mt_docs_kind_check;
alter table public.mt_docs add constraint mt_docs_kind_check check (kind in ('PZ','PW','RW','MM','ROZ','WZ'));

-- stawka VAT sprzedaży przy cenie ewidencyjnej (drób: zwykle 5%)
alter table public.mt_prices add column if not exists vat_rate text not null default '5';

-- ustawienia (dane firmy na fakturze, domyślny magazyn, termin płatności…)
create table if not exists public.mt_settings (
  id         text primary key,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

-- warunki płatności odbiorców
create table if not exists public.mt_clients (
  id             uuid primary key default gen_random_uuid(),
  contractor_id  uuid not null unique references public.contractors(id) on delete cascade,
  payment_days   int check (payment_days between 0 and 365),
  payment_method text check (payment_method in ('przelew','gotówka','karta')),
  note           text,
  updated_at     timestamptz not null default now()
);

create table if not exists public.mt_invoices (
  id              uuid primary key default gen_random_uuid(),
  kind            text not null default 'FV' check (kind in ('FV')),
  seq             int,
  year            int,
  number          text,
  issue_date      date not null default current_date,
  sale_date       date not null default current_date,
  due_date        date,
  payment_method  text not null default 'przelew' check (payment_method in ('przelew','gotówka','karta')),
  contractor_id   uuid references public.contractors(id) on delete set null,
  buyer           jsonb not null default '{}'::jsonb,     -- dane nabywcy z chwili wystawienia
  seller          jsonb not null default '{}'::jsonb,     -- dane sprzedawcy z chwili wystawienia
  order_id        uuid references public.orders(id) on delete set null,
  warehouse_id    uuid references public.mt_warehouses(id),
  wz_doc_id       uuid references public.mt_docs(id) on delete set null,
  net             numeric not null default 0,
  vat             numeric not null default 0,
  gross           numeric not null default 0,
  note            text,
  status          text not null default 'roboczy' check (status in ('roboczy','wystawiona','anulowana')),
  ksef_status     text,
  ksef_number     text,
  created_by_name text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  issued_at       timestamptz,
  issued_by_name  text,
  cancelled_at    timestamptz,
  cancelled_by_name text
);
create unique index if not exists mt_invoices_number_uq on public.mt_invoices (kind, year, seq) where seq is not null;
-- jedno zamówienie = jedna (nieanulowana) faktura — dwa kliknięcia nie wystawią dwóch faktur
create unique index if not exists mt_invoices_order_uq on public.mt_invoices (order_id) where order_id is not null and status <> 'anulowana';
create index if not exists mt_invoices_contr_idx on public.mt_invoices (contractor_id, issue_date);

create table if not exists public.mt_invoice_items (
  id          uuid primary key default gen_random_uuid(),
  invoice_id  uuid not null references public.mt_invoices(id) on delete cascade,
  line        int not null default 0,
  product_id  uuid references public.products(id) on delete set null,
  name        text not null,
  unit        text not null default 'kg',
  qty         numeric not null check (qty > 0),
  price_net   numeric not null check (price_net >= 0),
  vat_rate    text not null default '5' check (vat_rate in ('23','8','5','0','zw','np')),
  created_at  timestamptz not null default now()
);
create index if not exists mt_invoice_items_inv_idx on public.mt_invoice_items (invoice_id);

create table if not exists public.mt_payments (
  id              uuid primary key default gen_random_uuid(),
  invoice_id      uuid references public.mt_invoices(id) on delete set null,
  contractor_id   uuid references public.contractors(id) on delete set null,
  pay_date        date not null default current_date,
  amount          numeric not null check (amount <> 0),
  method          text not null default 'przelew',
  source          text not null default 'reczna' check (source in ('reczna','wyciag')),
  bank_ref        text,      -- identyfikator operacji z wyciągu (chroni przed podwójnym importem)
  title           text,
  note            text,
  created_by_name text,
  created_at      timestamptz not null default now()
);
create unique index if not exists mt_payments_bank_uq on public.mt_payments (bank_ref, coalesce(invoice_id, '00000000-0000-0000-0000-000000000000'::uuid)) where bank_ref is not null;
create index if not exists mt_payments_inv_idx on public.mt_payments (invoice_id);

do $$ declare t text; begin
  foreach t in array array['mt_settings','mt_clients','mt_invoices','mt_invoice_items','mt_payments'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('drop policy if exists mt_admin on public.%I', t);
    execute format('create policy mt_admin on public.%I for all to authenticated using (public.has_perm(''uzytkownicy'')) with check (public.has_perm(''uzytkownicy''))', t);
  end loop;
end $$;

-- wystawionej faktury nie można zmieniać (poza statusem KSeF) ani usuwać
create or replace function public._mt_lock_inv_items() returns trigger
language plpgsql security definer set search_path = public as $$
declare st text;
begin
  select status into st from mt_invoices where id = coalesce(new.invoice_id, old.invoice_id);
  if st is not null and st <> 'roboczy' then raise exception 'Faktura jest wystawiona — nie można zmieniać pozycji.'; end if;
  return coalesce(new, old);
end $$;
drop trigger if exists mt_inv_items_lock on public.mt_invoice_items;
create trigger mt_inv_items_lock before insert or update or delete on public.mt_invoice_items for each row execute function public._mt_lock_inv_items();

create or replace function public._mt_lock_inv() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.status <> 'roboczy' then raise exception 'Wystawionej faktury nie można usunąć.'; end if;
    return old;
  end if;
  if old.status <> 'roboczy' and current_setting('mt.sys', true) is distinct from '1'
     and (to_jsonb(new) - 'ksef_status' - 'ksef_number' - 'updated_at') <> (to_jsonb(old) - 'ksef_status' - 'ksef_number' - 'updated_at') then
    raise exception 'Faktura jest wystawiona — nie można jej zmieniać.';
  end if;
  return new;
end $$;
drop trigger if exists mt_inv_lock on public.mt_invoices;
create trigger mt_inv_lock before update or delete on public.mt_invoices for each row execute function public._mt_lock_inv();

-- średni koszt towaru na magazynie (z zatwierdzonych dokumentów); gdy brak stanu — ostatni znany koszt
create or replace function public._mt_avg_cost(p_prod uuid, p_wh uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select case when sum(i.dir * i.qty) > 0.0005 and sum(i.dir * i.qty * coalesce(i.cost, 0)) > 0
                 then sum(i.dir * i.qty * coalesce(i.cost, 0)) / sum(i.dir * i.qty) end
       from mt_items i join mt_docs d on d.id = i.doc_id
      where d.status = 'zatwierdzony' and i.product_id = p_prod and i.warehouse_id = p_wh),
    (select i.cost from mt_items i join mt_docs d on d.id = i.doc_id
      where d.status = 'zatwierdzony' and i.product_id = p_prod and i.dir = 1 and i.cost is not null
      order by d.doc_date desc, d.approved_at desc nulls last limit 1),
    0)
$$;

-- wystawienie faktury: numer FV/n/rok, sumy, WZ zdejmujące towar ze stanu (gdy faktura ma magazyn)
create or replace function public.mt_invoice_issue(p_inv uuid) returns public.mt_invoices
language plpgsql security definer set search_path = public as $$
declare f public.mt_invoices; who text; n int; y int; wz uuid; it record; p record; q numeric; du text; tn numeric; tv numeric; wn int;
begin
  if not public.has_perm('uzytkownicy') then raise exception 'Brak uprawnień.'; end if;
  select * into f from mt_invoices where id = p_inv for update;
  if f.id is null then raise exception 'Nie znaleziono faktury.'; end if;
  if f.status <> 'roboczy' then raise exception 'Faktura jest już wystawiona albo anulowana.'; end if;
  if not exists (select 1 from mt_invoice_items where invoice_id = f.id) then raise exception 'Faktura nie ma pozycji.'; end if;
  if coalesce(f.buyer ->> 'name', '') = '' then raise exception 'Brak danych nabywcy.'; end if;
  select display_name into who from app_users where auth_user_id = auth.uid();
  y := extract(year from f.issue_date)::int;
  perform pg_advisory_xact_lock(hashtext('mt_fv:' || y));
  select coalesce(max(seq), 0) + 1 into n from mt_invoices where kind = f.kind and year = y;
  -- sumy: netto z pozycji, VAT liczony od sumy netto w każdej stawce
  select coalesce(sum(nt), 0), coalesce(sum(round(nt * rt, 2)), 0) into tn, tv from (
    select sum(round(qty * price_net, 2)) nt, case when vat_rate ~ '^[0-9]+$' then vat_rate::numeric / 100 else 0 end rt
      from mt_invoice_items where invoice_id = f.id group by vat_rate) s;
  if f.warehouse_id is not null and exists (select 1 from mt_invoice_items where invoice_id = f.id and product_id is not null) then
    perform pg_advisory_xact_lock(hashtext('mt_no:WZ:' || extract(year from f.sale_date)::int));
    select coalesce(max(seq), 0) + 1 into wn from mt_docs where kind = 'WZ' and year = extract(year from f.sale_date)::int;
    insert into mt_docs (kind, doc_date, warehouse_id, contractor_id, supplier_name, supplier_doc, note, status, created_by_name)
      values ('WZ', f.sale_date, f.warehouse_id, f.contractor_id, f.buyer ->> 'name', 'FV/' || n || '/' || y, 'Do faktury FV/' || n || '/' || y, 'roboczy', who)
      returning id into wz;
    for it in select * from mt_invoice_items where invoice_id = f.id and product_id is not null order by line loop
      select * into p from products where id = it.product_id;
      du := case when p.unit = 'kg' then 'kg' else 'szt' end;
      q := case when it.unit = du then it.qty
                when coalesce(p.kg_per_piece, 0) > 0 and du = 'kg' then it.qty * p.kg_per_piece
                when coalesce(p.kg_per_piece, 0) > 0 then it.qty / p.kg_per_piece end;
      if q is null then raise exception 'Nie da się przeliczyć % z % na % — uzupełnij średnią wagę sztuki w asortymencie.', p.name, it.unit, du; end if;
      insert into mt_items (doc_id, line, product_id, warehouse_id, dir, qty, cost)
        values (wz, it.line, it.product_id, f.warehouse_id, -1, round(q, 3), round(public._mt_avg_cost(it.product_id, f.warehouse_id), 4));
    end loop;
    update mt_docs set status = 'zatwierdzony', seq = wn, year = extract(year from f.sale_date)::int,
           number = 'WZ/' || wn || '/' || extract(year from f.sale_date)::int, approved_at = now(), approved_by_name = who
     where id = wz;
  end if;
  update mt_invoices set status = 'wystawiona', seq = n, year = y, number = 'FV/' || n || '/' || y, wz_doc_id = wz,
         net = tn, vat = tv, gross = tn + tv, issued_at = now(), issued_by_name = who, updated_at = now()
   where id = f.id returning * into f;
  return f;
end $$;

-- anulowanie wystawionej faktury (np. błąd przed wysłaniem do klienta / KSeF) — przywraca towar na stan
create or replace function public.mt_invoice_cancel(p_inv uuid) returns public.mt_invoices
language plpgsql security definer set search_path = public as $$
declare f public.mt_invoices; who text;
begin
  if not public.has_perm('uzytkownicy') then raise exception 'Brak uprawnień.'; end if;
  select * into f from mt_invoices where id = p_inv for update;
  if f.id is null or f.status <> 'wystawiona' then raise exception 'Można anulować tylko wystawioną fakturę.'; end if;
  if f.ksef_number is not null then raise exception 'Faktura jest już w KSeF — zamiast anulowania wystaw korektę.'; end if;
  if exists (select 1 from mt_payments where invoice_id = f.id) then raise exception 'Do faktury są przypisane wpłaty — najpierw je usuń albo przepnij.'; end if;
  select display_name into who from app_users where auth_user_id = auth.uid();
  perform set_config('mt.sys', '1', true);
  if f.wz_doc_id is not null then
    update mt_docs set status = 'anulowany', cancelled_at = now(), cancelled_by_name = who, updated_at = now() where id = f.wz_doc_id and status = 'zatwierdzony';
  end if;
  update mt_invoices set status = 'anulowana', cancelled_at = now(), cancelled_by_name = who, updated_at = now() where id = f.id returning * into f;
  return f;
end $$;

revoke all on function public._mt_avg_cost(uuid, uuid), public.mt_invoice_issue(uuid), public.mt_invoice_cancel(uuid) from public, anon;
grant execute on function public.mt_invoice_issue(uuid), public.mt_invoice_cancel(uuid) to authenticated;
