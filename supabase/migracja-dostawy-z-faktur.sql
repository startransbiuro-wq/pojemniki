-- =====================================================================
-- STAR DRÓB — DOSTAWY Z FAKTUR. Wymaga wcześniej migracja-magazyn.sql (i migracja-finanse.sql).
-- Faktury od zdefiniowanych dostawców (z „Faktur wspólnych”) trafiają do „Dostaw do przyjęcia”.
-- Pracownik z uprawnieniem „Dostawy” przypisuje pozycje do naszego asortymentu i zatwierdza → PZ w Magazynie towarów.
-- Program zapamiętuje, że dana nazwa u danego dostawcy to nasz produkt (i przelicznik ilości).
-- Uruchom w Supabase → SQL Editor. Można uruchamiać wielokrotnie.
-- =====================================================================

create or replace function public._del_ok() returns boolean
language sql stable security definer set search_path = public as $$
  select public.has_perm('dostawy') or public.has_perm('uzytkownicy') or coalesce(public.fin_me(), false)
$$;
revoke all on function public._del_ok() from public, anon;
grant execute on function public._del_ok() to authenticated;

-- dostawcy towaru (rozpoznawani po NIP, a gdy go brak — po nazwie)
create table if not exists public.del_suppliers (
  id              uuid primary key default gen_random_uuid(),
  supplier_key    text not null unique,      -- NIP (same cyfry) albo znormalizowana nazwa
  nip             text,
  name            text not null,
  first_shared_id text,                      -- faktura, przy której zdefiniowano dostawcę (też trafia do dostaw)
  active          boolean not null default true,
  created_by_name text,
  created_at      timestamptz not null default now()
);

-- nauczone przypisania: nazwa pozycji u dostawcy → nasz produkt (+ przelicznik: nasza ilość = ilość z faktury × factor)
create table if not exists public.del_item_map (
  id           uuid primary key default gen_random_uuid(),
  supplier_key text not null,
  ext_key      text not null,
  ext_name     text,
  product_id   uuid references public.products(id) on delete cascade,
  skip         boolean not null default false,   -- „to nie towar” (np. transport, kaucja)
  factor       numeric not null default 1 check (factor > 0),
  updated_by_name text,
  updated_at   timestamptz not null default now(),
  unique (supplier_key, ext_key)
);

-- dostawy czekające na sprawdzenie
create table if not exists public.del_inbox (
  id              uuid primary key default gen_random_uuid(),
  shared_id       text not null unique,      -- id faktury na wspólnej liście
  supplier_key    text not null,
  seller          text,
  seller_nip      text,
  invoice_number  text,
  inv_date        date,
  sale_date       date,
  due_date        date,
  amount_net      numeric,
  amount_gross    numeric,
  currency        text,
  items           jsonb not null default '[]'::jsonb,
  status          text not null default 'oczekuje' check (status in ('oczekuje','zatwierdzona','odrzucona')),
  mt_doc_id       uuid references public.mt_docs(id) on delete set null,
  decided_by_name text,
  decided_at      timestamptz,
  note            text,
  created_at      timestamptz not null default now()
);
create index if not exists del_inbox_status_idx on public.del_inbox (status, inv_date);

do $$ declare t text; begin
  foreach t in array array['del_suppliers','del_item_map','del_inbox'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('drop policy if exists del_rw on public.%I', t);
    execute format('create policy del_rw on public.%I for all to authenticated using (public._del_ok()) with check (public._del_ok())', t);
  end loop;
end $$;

-- magazyny dla osób bez dostępu do Magazynu towarów (tylko nazwy) + domyślny magazyn z ustawień faktur
create or replace function public.del_warehouses() returns table (id uuid, name text, is_default boolean)
language plpgsql stable security definer set search_path = public as $$
declare dflt uuid;
begin
  if not public._del_ok() then raise exception 'Brak uprawnień.'; end if;
  begin select nullif(data ->> 'warehouse_id', '')::uuid into dflt from mt_settings where mt_settings.id = 'firma'; exception when others then dflt := null; end;
  return query select w.id, w.name, coalesce(w.id = dflt, false) from mt_warehouses w where w.active order by w.position, w.name;
end $$;

-- zatwierdzenie: PZ (od razu zatwierdzone) + zapamiętanie przypisań
-- p_lines: [{ ext_name, ext_qty, product_id | null, skip, qty, price_net, vat_rate, factor }]  (factor: nasza ilość = ilość z faktury × factor)
create or replace function public.del_approve(p_id uuid, p_wh uuid, p_lines jsonb) returns public.del_inbox
language plpgsql security definer set search_path = public as $$
declare r public.del_inbox; who text; d uuid; n int; y int; l jsonb; ln int := 0; k text; q numeric; pr numeric; eq numeric;
begin
  if not (public.has_perm('dostawy') or public.has_perm('uzytkownicy')) then raise exception 'Brak uprawnień — zatwierdzać mogą osoby z uprawnieniem „Dostawy”.'; end if;
  select * into r from del_inbox where id = p_id for update;
  if r.id is null then raise exception 'Nie znaleziono dostawy.'; end if;
  if r.status <> 'oczekuje' then raise exception 'Ta dostawa jest już rozpatrzona.'; end if;
  if not exists (select 1 from mt_warehouses where id = p_wh and active) then raise exception 'Wybierz magazyn.'; end if;
  if not exists (select 1 from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) x where not coalesce((x ->> 'skip')::boolean, false)
                   and nullif(x ->> 'product_id', '') is not null and coalesce((x ->> 'qty')::numeric, 0) > 0) then
    raise exception 'Przypisz przynajmniej jedną pozycję do naszego asortymentu (z ilością).';
  end if;
  if exists (select 1 from jsonb_array_elements(p_lines) x where not coalesce((x ->> 'skip')::boolean, false) and nullif(x ->> 'product_id', '') is null) then
    raise exception 'Każdą pozycję przypisz do asortymentu albo oznacz „nie towar”.';
  end if;
  select display_name into who from app_users where auth_user_id = auth.uid();
  y := extract(year from coalesce(r.sale_date, r.inv_date, current_date))::int;
  perform pg_advisory_xact_lock(hashtext('mt_no:PZ:' || y));
  select coalesce(max(seq), 0) + 1 into n from mt_docs where kind = 'PZ' and year = y;
  insert into mt_docs (kind, doc_date, warehouse_id, supplier_name, supplier_doc, supplier_doc_date, due_date, note, status, created_by_name)
    values ('PZ', coalesce(r.sale_date, r.inv_date, current_date), p_wh, r.seller, r.invoice_number, r.inv_date, r.due_date, 'Z faktury — dostawa zatwierdzona przez ' || coalesce(who, '?'), 'roboczy', who)
    returning id into d;
  for l in select * from jsonb_array_elements(p_lines) loop
    k := lower(regexp_replace(trim(coalesce(l ->> 'ext_name', '')), '\s+', ' ', 'g'));
    if coalesce((l ->> 'skip')::boolean, false) then
      if k <> '' then
        insert into del_item_map (supplier_key, ext_key, ext_name, product_id, skip, factor, updated_by_name, updated_at)
          values (r.supplier_key, k, l ->> 'ext_name', null, true, 1, who, now())
          on conflict (supplier_key, ext_key) do update set product_id = null, skip = true, updated_by_name = excluded.updated_by_name, updated_at = now();
      end if;
      continue;
    end if;
    q := (l ->> 'qty')::numeric; pr := coalesce((l ->> 'price_net')::numeric, 0); eq := nullif(l ->> 'ext_qty', '')::numeric;
    if q is null or q <= 0 then continue; end if;
    ln := ln + 1;
    insert into mt_items (doc_id, line, product_id, warehouse_id, dir, qty, price_net, vat_rate, cost)
      values (d, ln, (l ->> 'product_id')::uuid, p_wh, 1, round(q, 3), round(pr, 4), nullif(l ->> 'vat_rate', ''), round(pr, 4));
    if k <> '' then
      insert into del_item_map (supplier_key, ext_key, ext_name, product_id, skip, factor, updated_by_name, updated_at)
        values (r.supplier_key, k, l ->> 'ext_name', (l ->> 'product_id')::uuid, false, case when coalesce(nullif(l ->> 'factor', '')::numeric, 0) > 0 then round((l ->> 'factor')::numeric, 6) else 1 end, who, now())
        on conflict (supplier_key, ext_key) do update set product_id = excluded.product_id, skip = false, factor = excluded.factor, updated_by_name = excluded.updated_by_name, updated_at = now();
    end if;
  end loop;
  update mt_docs set status = 'zatwierdzony', seq = n, year = y, number = 'PZ/' || n || '/' || y, approved_at = now(), approved_by_name = who where id = d;
  update del_inbox set status = 'zatwierdzona', mt_doc_id = d, decided_by_name = who, decided_at = now() where id = r.id returning * into r;
  return r;
end $$;

-- odrzucenie (np. faktura za usługę, duplikat) i przywrócenie do sprawdzenia
create or replace function public.del_reject(p_id uuid, p_note text) returns public.del_inbox
language plpgsql security definer set search_path = public as $$
declare r public.del_inbox; who text;
begin
  if not (public.has_perm('dostawy') or public.has_perm('uzytkownicy')) then raise exception 'Brak uprawnień.'; end if;
  select display_name into who from app_users where auth_user_id = auth.uid();
  update del_inbox set status = 'odrzucona', note = nullif(trim(coalesce(p_note, '')), ''), decided_by_name = who, decided_at = now()
    where id = p_id and status = 'oczekuje' returning * into r;
  if r.id is null then raise exception 'Ta dostawa jest już rozpatrzona.'; end if;
  return r;
end $$;
create or replace function public.del_restore(p_id uuid) returns public.del_inbox
language plpgsql security definer set search_path = public as $$
declare r public.del_inbox;
begin
  if not (public.has_perm('dostawy') or public.has_perm('uzytkownicy')) then raise exception 'Brak uprawnień.'; end if;
  update del_inbox set status = 'oczekuje', note = null, decided_by_name = null, decided_at = null where id = p_id and status = 'odrzucona' returning * into r;
  if r.id is null then raise exception 'Można przywrócić tylko odrzuconą dostawę.'; end if;
  return r;
end $$;

revoke all on function public.del_warehouses(), public.del_approve(uuid, uuid, jsonb), public.del_reject(uuid, text), public.del_restore(uuid) from public, anon;
grant execute on function public.del_warehouses(), public.del_approve(uuid, uuid, jsonb), public.del_reject(uuid, text), public.del_restore(uuid) to authenticated;
