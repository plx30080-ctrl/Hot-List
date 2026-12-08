-- ============================================================================
-- Only allow accounts with an Employbridge email address.
--
-- Enforced in the database, so it can't be bypassed by calling the Supabase
-- API directly. Checked when an account is created and when an account's
-- email is changed. Existing accounts are not affected.
--
-- To allow another domain, add it to the array below and re-run this file.
-- ============================================================================

create or replace function public.hotlist_enforce_signup_domain()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  allowed text[] := array['employbridge.com'];
begin
  if tg_op = 'UPDATE' and new.email is not distinct from old.email then
    return new;
  end if;
  if lower(split_part(coalesce(new.email, ''), '@', 2)) <> all (allowed) then
    raise exception 'Sign-up is limited to Employbridge email addresses.'
      using errcode = 'P0001';
  end if;
  return new;
end $$;

create or replace trigger hotlist_enforce_signup_domain
  before insert or update of email on auth.users
  for each row execute function public.hotlist_enforce_signup_domain();
