-- ============================================================
-- 008 — one booking per time slot, enforced by the database
--       + "pending slot change" fields
-- Safe to re-run. Does NOT touch existing bookings, so the
-- existing clash can still be cleaned up by hand afterwards.
-- ============================================================

-- ---------- 1. Slot-change fields ----------
alter table public.bookings
  add column if not exists proposed_start timestamptz,
  add column if not exists owner_change_message text;

comment on column public.bookings.proposed_start is
  'When status = needs_reschedule: the new time the owner proposes (optional).';
comment on column public.bookings.owner_change_message is
  'When status = needs_reschedule: why the owner needs the slot changed.';

-- ---------- 2. No overlapping live bookings ----------
-- A booking holds its time while it is pending, confirmed or waiting on a
-- slot change. It frees the time only when it is declined, cancelled or done.
-- The advisory lock makes two simultaneous requests queue up, so the second
-- one always sees the first.
create or replace function public.prevent_double_booking()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status not in ('pending', 'confirmed', 'needs_reschedule') then
    return new;
  end if;

  -- Nothing about the time or confirmation changed: leave it alone.
  if tg_op = 'UPDATE'
     and old.scheduled_start = new.scheduled_start
     and old.scheduled_end = new.scheduled_end
     and old.status in ('pending', 'confirmed', 'needs_reschedule')
     and (new.status <> 'confirmed' or old.status = 'confirmed') then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtext('gelbar_booking_slots'));

  if exists (
    select 1 from public.bookings b
    where b.id <> new.id
      and b.status in ('pending', 'confirmed', 'needs_reschedule')
      and b.scheduled_start < new.scheduled_end
      and b.scheduled_end > new.scheduled_start
  ) then
    raise exception 'SLOT_TAKEN: another booking already holds this time';
  end if;

  return new;
end;
$$;

drop trigger if exists bookings_no_overlap on public.bookings;
create trigger bookings_no_overlap
  before insert or update on public.bookings
  for each row
  execute function public.prevent_double_booking();

-- ---------- 3. Check ----------
select
  (select count(*) from pg_trigger where tgname = 'bookings_no_overlap') as overlap_trigger,
  (select count(*) from information_schema.columns
     where table_name = 'bookings'
       and column_name in ('proposed_start', 'owner_change_message')) as slot_change_columns;
-- expect: overlap_trigger = 1, slot_change_columns = 2
