-- =====================================================================
-- STAR DRÓB — MAGAZYN (beta), etap 1: magazyny, PZ (zakup), PW, RW, MM, rozbiór, stany
-- Uruchom w Supabase → SQL Editor. Można uruchamiać wielokrotnie.
-- Widoczne i dostępne tylko dla administratora (uprawnienie „Użytkownicy”).
-- =====================================================================

-- magazyny (np. Magazyn główny, Chłodnia, Rozbiornia)
create table if not exists public.mt_warehouses (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  code       text,
  position   int not null default 0,
  active     boolean not null default true,
  created_at timestamptz not null default now()
);

-- ceny ewidencyjne (sprzedaży netto za jednostkę) — podstawa wyceny elementów z rozbioru
create table if not exists public.mt_prices (
  id         uuid primary key default gen_random_uuid(),
  product_id uuid not null unique references public.products(id) on delete cascade,
  sale_price numeric check (sale_price >= 0),
  updated_at timestamptz not null default now()
);

-- receptury (normy) rozbioru: z czego (np. tuszka) → jakie elementy i ile % masy
create table if not exists public.mt_norms (
  id                uuid primary key default gen_random_uuid(),
  name              text not null,
  source_product_id uuid references public.products(id) on delete set null,
  items             jsonb not null default '[]'::jsonb,   -- [{product_id, pct}]
  active            boolean not null default true,
  created_at        timestamptz not null default now()
);

-- dokumenty magazynowe
create table if not exists public.mt_docs (
  id                uuid primary key default gen_random_uuid(),
  kind              text not null check (kind in ('PZ','PW','RW','MM','ROZ')),
  seq               int,
  year              int,
  number            text,
  doc_date          date not null default current_date,
  warehouse_id      uuid references public.mt_warehouses(id),
  warehouse_to_id   uuid references public.mt_warehouses(id),
  contractor_id     uuid references public.contractors(id) on delete set null,
  supplier_name     text,
  supplier_doc      text,            -- nr faktury zakupu
  supplier_doc_date date,
  due_date          date,            -- termin płatności faktury zakupu (pod rozrachunki)
  norm_id           uuid references public.mt_norms(id) on delete set null,
  note              text,
  status            text not null default 'roboczy' check (status in ('roboczy','zatwierdzony','anulowany')),
  created_by_name   text,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  approved_at       timestamptz,
  approved_by_name  text,
  cancelled_at      timestamptz,
  cancelled_by_name text
);
create unique index if not exists mt_docs_number_uq on public.mt_docs (kind, year, seq) where seq is not null;
create index if not exists mt_docs_date_idx on public.mt_docs (doc_date);

-- pozycje: każda pozycja to jeden ruch na jednym magazynie (+ przychód / − rozchód)
create table if not exists public.mt_items (
  id           uuid primary key default gen_random_uuid(),
  doc_id       uuid not null references public.mt_docs(id) on delete cascade,
  line         int not null default 0,
  product_id   uuid references public.products(id),
  warehouse_id uuid references public.mt_warehouses(id),
  dir          smallint not null check (dir in (-1, 1)),
  qty          numeric not null check (qty >= 0),
  price_net    numeric,          -- cena zakupu netto (PZ) / cena wpisana (PW)
  vat_rate     text,
  cost         numeric,          -- koszt jednostkowy ustalony przy zatwierdzeniu
  created_at   timestamptz not null default now()
);
create index if not exists mt_items_doc_idx on public.mt_items (doc_id);
create index if not exists mt_items_prod_idx on public.mt_items (product_id, warehouse_id);

-- dostęp: tylko administrator (uprawnienie „Użytkownicy”)
do $$ declare t text; begin
  foreach t in array array['mt_warehouses','mt_prices','mt_norms','mt_docs','mt_items'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('drop policy if exists mt_admin on public.%I', t);
    execute format('create policy mt_admin on public.%I for all to authenticated using (public.has_perm(''uzytkownicy'')) with check (public.has_perm(''uzytkownicy''))', t);
  end loop;
end $$;

-- zatwierdzonych dokumentów nie da się już zmienić ani usunąć (tylko anulować)
create or replace function public._mt_lock_items() returns trigger
language plpgsql security definer set search_path = public as $$
declare st text;
begin
  select status into st from mt_docs where id = coalesce(new.doc_id, old.doc_id);
  if st is not null and st <> 'roboczy' then raise exception 'Dokument jest zatwierdzony — nie można zmieniać pozycji. Anuluj go i wystaw nowy.'; end if;
  return coalesce(new, old);
end $$;
drop trigger if exists mt_items_lock on public.mt_items;
create trigger mt_items_lock before insert or update or delete on public.mt_items for each row execute function public._mt_lock_items();

create or replace function public._mt_lock_docs() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.status <> 'roboczy' then raise exception 'Zatwierdzonego dokumentu nie można usunąć — można go anulować.'; end if;
    return old;
  end if;
  if old.status <> 'roboczy' and current_setting('mt.sys', true) is distinct from '1' then
    raise exception 'Dokument jest zatwierdzony — nie można go zmieniać.';
  end if;
  return new;
end $$;
drop trigger if exists mt_docs_lock on public.mt_docs;
create trigger mt_docs_lock before update or delete on public.mt_docs for each row execute function public._mt_lock_docs();

-- zatwierdzenie dokumentu: numer (np. PZ/3/2026), koszty jednostkowe pozycji, blokada dalszej edycji
create or replace function public.mt_approve(p_doc uuid, p_costs jsonb default '{}'::jsonb) returns public.mt_docs
language plpgsql security definer set search_path = public as $$
declare d public.mt_docs; n int; who text;
begin
  if not public.has_perm('uzytkownicy') then raise exception 'Brak uprawnień.'; end if;
  select * into d from mt_docs where id = p_doc for update;
  if d.id is null then raise exception 'Nie znaleziono dokumentu.'; end if;
  if d.status <> 'roboczy' then raise exception 'Dokument jest już zatwierdzony albo anulowany.'; end if;
  if not exists (select 1 from mt_items where doc_id = d.id and qty > 0) then raise exception 'Dokument nie ma żadnej pozycji z ilością.'; end if;
  perform pg_advisory_xact_lock(hashtext('mt_no:' || d.kind || ':' || extract(year from d.doc_date)::int));
  select coalesce(max(seq), 0) + 1 into n from mt_docs where kind = d.kind and year = extract(year from d.doc_date)::int;
  select display_name into who from app_users where auth_user_id = auth.uid();
  update mt_items i set cost = (p_costs ->> i.id::text)::numeric
    where i.doc_id = d.id and p_costs ? i.id::text;
  update mt_docs set status = 'zatwierdzony', seq = n, year = extract(year from d.doc_date)::int,
         number = d.kind || '/' || n || '/' || extract(year from d.doc_date)::int,
         approved_at = now(), approved_by_name = who, updated_at = now()
    where id = d.id returning * into d;
  return d;
end $$;

create or replace function public.mt_cancel(p_doc uuid) returns public.mt_docs
language plpgsql security definer set search_path = public as $$
declare d public.mt_docs; who text;
begin
  if not public.has_perm('uzytkownicy') then raise exception 'Brak uprawnień.'; end if;
  select display_name into who from app_users where auth_user_id = auth.uid();
  perform set_config('mt.sys', '1', true);
  update mt_docs set status = 'anulowany', cancelled_at = now(), cancelled_by_name = who, updated_at = now()
    where id = p_doc and status = 'zatwierdzony' returning * into d;
  if d.id is null then raise exception 'Można anulować tylko zatwierdzony dokument.'; end if;
  return d;
end $$;
revoke all on function public.mt_approve(uuid, jsonb), public.mt_cancel(uuid) from public, anon;
grant execute on function public.mt_approve(uuid, jsonb), public.mt_cancel(uuid) to authenticated;

-- magazyn startowy (tylko gdy nie ma żadnego)
insert into public.mt_warehouses (name, code, position)
  select 'Magazyn główny', 'MG', 1 where not exists (select 1 from public.mt_warehouses);
