-- =====================================================================
-- STAR DRÓB — usuwanie zdjęć z kursów po miesiącach (tylko administrator: uprawnienie „Użytkownicy”)
-- Uruchom w Supabase → SQL Editor. Można uruchamiać wielokrotnie.
-- =====================================================================

-- zestawienie: ile zdjęć i ile miejsca w każdym miesiącu (czas polski)
create or replace function public.photo_months()
returns table (month text, photos bigint, bytes bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.has_perm('uzytkownicy') then raise exception 'Brak uprawnień.'; end if;
  return query
    select to_char(date_trunc('month', p.created_at at time zone 'Europe/Warsaw'), 'YYYY-MM'),
           count(*), coalesce(sum(pg_column_size(p.data)), 0)::bigint
      from trip_photos p group by 1 order by 1;
end $$;

-- usunięcie zdjęć z wybranego miesiąca ('2026-10') PORCJAMI (domyślnie po 60), żeby zmieścić się w limicie czasu zapytania;
-- aplikacja wywołuje ją w pętli, aż zwróci 0. Zwraca liczbę usuniętych w tej porcji.
drop function if exists public.photo_delete_month(text);
create or replace function public.photo_delete_month(p_month text, p_limit int default 60)
returns int
language plpgsql security definer set search_path = public as $$
declare n int; m date;
begin
  if not public.has_perm('uzytkownicy') then raise exception 'Brak uprawnień.'; end if;
  if p_month !~ '^\d{4}-\d{2}$' then raise exception 'Niepoprawny miesiąc.'; end if;
  m := (p_month || '-01')::date;
  if m >= date_trunc('month', now() at time zone 'Europe/Warsaw')::date then raise exception 'Nie można usuwać zdjęć z bieżącego miesiąca.'; end if;
  delete from trip_photos where id in (
    select id from trip_photos
     where (created_at at time zone 'Europe/Warsaw') >= m and (created_at at time zone 'Europe/Warsaw') < (m + interval '1 month')
     limit greatest(1, least(coalesce(p_limit, 60), 300)));
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function public.photo_months(), public.photo_delete_month(text, int) from public, anon;
grant execute on function public.photo_months(), public.photo_delete_month(text, int) to authenticated;

-- UWAGA: po usunięciu baza od razu wykorzysta zwolnione miejsce na nowe zdjęcia,
-- ale licznik rozmiaru w Supabase spadnie dopiero po „odchudzeniu” tabeli. Żeby to zrobić, uruchom osobno w SQL Editor:
--   vacuum full public.trip_photos;
-- (trwa kilkanaście sekund; w tym czasie kierowcy nie mogą dodawać zdjęć)
