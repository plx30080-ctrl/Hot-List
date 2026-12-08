-- ============================================================================
-- Hot List: shared areas & industries, manager/recruiter roles, and
-- manager -> recruiter area assignments.
--
-- Apply BEFORE deploying the matching index.html (the app reads these tables).
-- Safe to re-run. Migrations run in one transaction: if any statement fails,
-- nothing is changed.
--
-- After applying, make yourself a manager (see the bottom of this file).
-- ============================================================================

-- ── 1. Team members & roles ─────────────────────────────────────────────────
create table if not exists public.team_members (
  id         uuid primary key references auth.users(id) on delete cascade,
  email      text,
  role       text not null default 'recruiter' check (role in ('recruiter', 'manager')),
  created_at timestamptz not null default now()
);

-- Backfill everyone who already has an account.
insert into public.team_members (id, email)
select id, email from auth.users
on conflict (id) do nothing;

-- Every new sign-up becomes a recruiter with no areas until a manager assigns some.
create or replace function public.hotlist_handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.team_members (id, email) values (new.id, new.email)
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists hotlist_on_auth_user_created on auth.users;
create trigger hotlist_on_auth_user_created
  after insert on auth.users
  for each row execute function public.hotlist_handle_new_user();

-- SECURITY DEFINER so policies can call it without recursing through RLS.
create or replace function public.is_manager()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.team_members
    where id = (select auth.uid()) and role = 'manager'
  );
$$;

-- ── 2. Shared areas & industries (previously per-browser localStorage) ──────
create table if not exists public.areas (
  id         text primary key,
  label      text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.industries (
  id         text primary key,
  label      text not null,
  created_at timestamptz not null default now()
);

insert into public.areas (id, label) values
  ('wichita', 'Wichita'), ('kansas-city', 'Kansas City'), ('omaha', 'Omaha'),
  ('iowa', 'Iowa'), ('peoria', 'Peoria'), ('st-louis', 'St. Louis')
on conflict (id) do nothing;

insert into public.industries (id, label) values ('general', 'General')
on conflict (id) do nothing;

-- Keep any custom areas/industries already used by existing candidates.
insert into public.areas (id, label)
select distinct location, initcap(replace(location, '-', ' '))
from public.candidates
where coalesce(location, '') <> ''
on conflict (id) do nothing;

insert into public.industries (id, label)
select distinct industry, initcap(replace(industry, '-', ' '))
from public.candidates
where coalesce(industry, '') <> ''
on conflict (id) do nothing;

-- ── 3. Recruiter <-> area assignments ───────────────────────────────────────
create table if not exists public.recruiter_areas (
  user_id     uuid not null references public.team_members(id) on delete cascade,
  area_id     text not null references public.areas(id) on delete cascade,
  assigned_by uuid default auth.uid(),
  assigned_at timestamptz not null default now(),
  primary key (user_id, area_id)
);

-- So nobody loses access on rollout: assign each existing user to every area
-- they have already added candidates to or have on their hot list.
insert into public.recruiter_areas (user_id, area_id)
select distinct t.id, c.location
from public.candidates c
join public.team_members t on t.id::text = c.created_by::text
join public.areas a on a.id = c.location
on conflict do nothing;

insert into public.recruiter_areas (user_id, area_id)
select distinct t.id, c.location
from public.hot_list_entries h
join public.candidates c on c.candidate_id = h.candidate_id
join public.team_members t on t.id::text = h.user_id::text
join public.areas a on a.id = c.location
on conflict do nothing;

create or replace function public.can_edit_area(area text)
returns boolean language sql stable security definer set search_path = '' as $$
  select public.is_manager() or exists (
    select 1 from public.recruiter_areas
    where user_id = (select auth.uid()) and area_id = area
  );
$$;

-- ── 4. Row-level security on the new tables ─────────────────────────────────
alter table public.team_members    enable row level security;
alter table public.areas           enable row level security;
alter table public.industries      enable row level security;
alter table public.recruiter_areas enable row level security;

-- team_members: everyone signed in can see the roster; only managers change roles.
-- No insert/delete policies: rows come from the sign-up trigger and leave with the auth user.
drop policy if exists "hotlist_team_read"   on public.team_members;
drop policy if exists "hotlist_team_update" on public.team_members;
create policy "hotlist_team_read"   on public.team_members for select to authenticated using (true);
create policy "hotlist_team_update" on public.team_members for update to authenticated
  using (public.is_manager()) with check (public.is_manager());

-- areas / industries: everyone reads, managers write.
drop policy if exists "hotlist_areas_read"  on public.areas;
drop policy if exists "hotlist_areas_write" on public.areas;
create policy "hotlist_areas_read"  on public.areas for select to authenticated using (true);
create policy "hotlist_areas_write" on public.areas for all to authenticated
  using (public.is_manager()) with check (public.is_manager());

drop policy if exists "hotlist_industries_read"  on public.industries;
drop policy if exists "hotlist_industries_write" on public.industries;
create policy "hotlist_industries_read"  on public.industries for select to authenticated using (true);
create policy "hotlist_industries_write" on public.industries for all to authenticated
  using (public.is_manager()) with check (public.is_manager());

-- recruiter_areas: you see your own assignments, managers see and change all.
drop policy if exists "hotlist_assign_read"   on public.recruiter_areas;
drop policy if exists "hotlist_assign_insert" on public.recruiter_areas;
drop policy if exists "hotlist_assign_delete" on public.recruiter_areas;
create policy "hotlist_assign_read"   on public.recruiter_areas for select to authenticated
  using (user_id = (select auth.uid()) or public.is_manager());
create policy "hotlist_assign_insert" on public.recruiter_areas for insert to authenticated
  with check (public.is_manager());
create policy "hotlist_assign_delete" on public.recruiter_areas for delete to authenticated
  using (public.is_manager());

-- ── 5. Area scoping on candidates ──────────────────────────────────────────
-- The existing policies (candidates_select/insert/update/delete and
-- hotlist_select/insert/delete) already limit access to signed-in users and
-- keep hot lists private, so they are left as-is.
-- RESTRICTIVE: on top of whatever else allows it, a recruiter may only create
-- or edit candidates in areas they are assigned to. Managers are unrestricted.
drop policy if exists "hotlist_candidates_area_insert" on public.candidates;
drop policy if exists "hotlist_candidates_area_update" on public.candidates;
create policy "hotlist_candidates_area_insert" on public.candidates
  as restrictive for insert to authenticated
  with check (public.can_edit_area(location));
create policy "hotlist_candidates_area_update" on public.candidates
  as restrictive for update to authenticated
  using (public.can_edit_area(location)) with check (public.can_edit_area(location));

-- ============================================================================
-- AFTER APPLYING — run these yourself in the Supabase SQL editor:
--
-- 1) Make yourself (and any other managers) a manager:
--      update public.team_members set role = 'manager' where email = 'you@example.com';
--
-- 2) To review policies:
--      select tablename, policyname, permissive, roles, cmd, qual, with_check
--      from pg_policies where schemaname = 'public' order by tablename, policyname;
-- ============================================================================
