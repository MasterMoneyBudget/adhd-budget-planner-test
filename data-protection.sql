-- =====================================================================
-- Planner data protection — run once in Supabase: SQL Editor → New query
-- Run it on your test project first, then on production.
--
-- 1. HISTORY: every time a planner is saved, the version it replaces is
--    copied into planner_data_history (the last 50 per person are kept),
--    so any lost data can be put back.
-- 2. GUARD: a save is refused if it would replace a newer version of the
--    planner. The current planner numbers every save (_rev) and always
--    sends a higher number; old copies of the planner that were never
--    reloaded after an update don't, so they can no longer overwrite
--    anyone's data.
--
-- Safe to run more than once. Doesn't change any existing data.
-- =====================================================================

create table if not exists public.planner_data_history (
  id          bigserial primary key,
  user_id     uuid        not null,
  data        jsonb,
  saved_at    timestamptz not null default now()
);
create index if not exists planner_data_history_user_idx
  on public.planner_data_history (user_id, saved_at desc);

-- People can see (but not change) their own history; nobody else's.
alter table public.planner_data_history enable row level security;
drop policy if exists "read own history" on public.planner_data_history;
create policy "read own history" on public.planner_data_history
  for select using (auth.uid() = user_id);

create or replace function public.protect_planner_data()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  old_rev bigint := coalesce((old.data->>'_rev')::bigint, 0);
  new_rev bigint := coalesce((new.data->>'_rev')::bigint, 0);
begin
  -- Nothing about the planner itself changed (e.g. "Test connection"): allow.
  if new.data is not distinct from old.data then
    return new;
  end if;

  -- GUARD: once a planner has a version number, only a higher one may replace it.
  if old_rev > 0 and new_rev <= old_rev then
    raise exception 'Save refused: it would replace a newer version of this planner (saved version %, this save %). Reload the planner.', old_rev, new_rev
      using errcode = 'P0001';
  end if;

  -- HISTORY: keep the version being replaced.
  insert into public.planner_data_history (user_id, data) values (old.user_id, old.data);
  delete from public.planner_data_history h
   where h.user_id = old.user_id
     and h.id not in (select id from public.planner_data_history
                       where user_id = old.user_id
                       order by saved_at desc, id desc
                       limit 50);
  return new;
end;
$$;

drop trigger if exists protect_planner_data on public.planner_data;
create trigger protect_planner_data
  before update on public.planner_data
  for each row execute function public.protect_planner_data();


-- =====================================================================
-- TO RESTORE SOMEONE'S PLANNER (run these one at a time when needed)
--
-- a) Find their user id:   select id, email from auth.users where email = 'their@email.com';
-- b) See their saved versions, newest first, with how much each held:
--      select id, saved_at, length(data::text) as size,
--             jsonb_array_length(coalesce(data->'goals','[]')) as goals
--        from public.planner_data_history
--       where user_id = 'THEIR-USER-ID'
--       order by saved_at desc;
-- c) Put one back (it gets a new version number, so every device accepts it):
--      update public.planner_data p
--         set data = jsonb_set(h.data, '{_rev}',
--                    to_jsonb(coalesce((p.data->>'_rev')::bigint, 0) + 1))
--        from public.planner_data_history h
--       where h.id = HISTORY-ID and p.user_id = h.user_id;
-- Then ask them to reload the planner.
-- =====================================================================
