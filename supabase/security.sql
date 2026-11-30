-- Dousefire Proposal Builder: role rules enforced by the database, not just the app.
-- Run once in Supabase > SQL Editor. Safe to run again.
-- What it does:
--   * Team emails are matched exactly (no look-alike emails), and stored lower case.
--   * Only managers and admins can approve a draft or send it back for changes.
--   * An approved proposal can only be changed by sending it back for review first (unless you're a manager or admin).
--   * A draft can't be saved empty or with a made-up review status.
--   * "Created by", "Updated by", "Approved by" and "Changes requested by" are set by the database from who is signed in, so they can't be faked.
--   * "Updated" times come from the database clock, not each computer's clock.
--   * Managers and admins can delete drafts (estimators can't).
--   * The tables holding the QuickBooks login can only be read by the server functions.
--   * Only admins can change the team list, the Logic map, and the ClickUp / QuickBooks settings.
-- If any step shows an error, stop and send the message to Claude.

-- 0) Safety check: the rules below expect drafts.data to be jsonb
do $$
begin
  if (select data_type from information_schema.columns where table_schema = 'public' and table_name = 'drafts' and column_name = 'data') <> 'jsonb' then
    raise exception 'drafts.data is not jsonb. Nothing was changed. Send this message to Claude.';
  end if;
end $$;

-- 1) Team emails: stored lower case, matched exactly
create or replace function public.team_lower_email() returns trigger language plpgsql as $$
begin
  new.email := lower(trim(new.email));
  if new.review_by is not null then new.review_by := nullif(lower(trim(new.review_by)), ''); end if;
  return new;
end $$;
drop trigger if exists team_lower_email on public.team;
create trigger team_lower_email before insert or update on public.team for each row execute function public.team_lower_email();
update public.team set email = lower(trim(email)) where email <> lower(trim(email));
update public.team set review_by = lower(trim(review_by)) where review_by is not null and review_by <> lower(trim(review_by));

-- The signed-in person's role: admin, manager or estimator (null if not on the team)
create or replace function public.team_role() returns text
language sql stable security definer set search_path = public as $$
  select coalesce(nullif(t.role, ''), case when t.is_admin then 'admin' else 'estimator' end)
  from public.team t
  where t.email = lower(coalesce(auth.jwt() ->> 'email', ''))
  limit 1
$$;
revoke all on function public.team_role() from public, anon;
grant execute on function public.team_role() to authenticated;

-- The checks the app and the server functions already call, now using the exact match above
create or replace function public.is_team() returns boolean
language sql stable security definer set search_path = public as $$ select public.team_role() is not null $$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$ select public.team_role() = 'admin' $$;
create or replace function public.can_delete() returns boolean
language sql stable security definer set search_path = public as $$ select public.team_role() in ('admin', 'manager') $$;

-- 2) Drafts: who did what is recorded by the database; only managers and admins approve or send back
create or replace function public.drafts_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  r text;
  new_status text := coalesce(new.data ->> 'status', 'draft');
  old_status text := case when tg_op = 'UPDATE' then coalesce(old.data ->> 'status', 'draft') else 'draft' end;
begin
  -- Direct database work (SQL Editor, Table Editor) and server functions are not limited
  if auth.jwt() is null or coalesce(auth.jwt() ->> 'role', '') = 'service_role' then return new; end if;
  r := public.team_role();
  if r is null then raise exception 'not_on_team'; end if;

  -- The draft must be a normal draft: real contents and a known review status
  if new.data is null or jsonb_typeof(new.data) <> 'object'
     or coalesce(jsonb_typeof(new.data -> 'state'), '') <> 'string' or length(new.data ->> 'state') < 200 then
    raise exception 'A draft can''t be saved without its contents.';
  end if;
  if new.data ? 'status' and (jsonb_typeof(new.data -> 'status') <> 'string' or new.data ->> 'status' not in ('draft', 'review', 'changes', 'approved')) then
    raise exception 'That review status is not valid.';
  end if;

  -- An approved proposal stays as approved: estimators send it back for review to change it
  if tg_op = 'UPDATE' and old_status = 'approved' and new_status = 'approved' and r not in ('admin', 'manager')
     and (new.data - array['updatedAt', 'updatedBy', 'ver', 'createdBy', 'approvedBy', 'noteBy']) is distinct from (old.data - array['updatedAt', 'updatedBy', 'ver', 'createdBy', 'approvedBy', 'noteBy']) then
    raise exception 'This proposal is approved. To change it, it has to go back for review first.';
  end if;

  if tg_op = 'INSERT' then
    new.data := jsonb_set(new.data, '{createdBy}', to_jsonb(me));
  else
    new.data := jsonb_set(new.data, '{createdBy}', coalesce(old.data -> 'createdBy', to_jsonb(me)));
  end if;
  new.data := jsonb_set(new.data, '{updatedBy}', to_jsonb(me));

  if new_status in ('approved', 'changes') and new_status is distinct from old_status and r not in ('admin', 'manager') then
    raise exception 'Only managers and admins can approve a draft or send it back for changes.';
  end if;
  if new_status = 'approved' then
    new.data := jsonb_set(new.data, '{approvedBy}',
      case when old_status = 'approved' then coalesce(old.data -> 'approvedBy', to_jsonb(me)) else to_jsonb(me) end);
  else
    new.data := jsonb_set(new.data, '{approvedBy}', to_jsonb(''::text));
  end if;

  -- Who sent it back for changes: set when it is sent back, kept while it goes back for review, cleared after
  if new_status = 'changes' and old_status <> 'changes' then
    new.data := jsonb_set(new.data, '{noteBy}', to_jsonb(me));
  elsif tg_op = 'UPDATE' and new_status in ('changes', 'review') then
    new.data := jsonb_set(new.data, '{noteBy}', coalesce(old.data -> 'noteBy', to_jsonb(''::text)));
  else
    new.data := jsonb_set(new.data, '{noteBy}', to_jsonb(''::text));
  end if;

  -- Times from the database clock, so a computer with the wrong time can't misorder the drafts list
  new.updated_at := now();
  new.data := jsonb_set(new.data, '{updatedAt}', to_jsonb(to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')));
  return new;
end $$;
drop trigger if exists drafts_guard on public.drafts;
create trigger drafts_guard before insert or update on public.drafts for each row execute function public.drafts_guard();

-- 3) Extra limits on top of the rules you already have (these can only take access away, never add it)
-- Deleting needs a rule that allows it (the original setup may not have one) plus the limit to managers and admins
grant delete on public.drafts to authenticated;
drop policy if exists "team managers can delete drafts" on public.drafts;
create policy "team managers can delete drafts" on public.drafts for delete to authenticated using (public.team_role() in ('admin', 'manager'));
drop policy if exists "managers delete drafts" on public.drafts;
create policy "managers delete drafts" on public.drafts as restrictive for delete to public using (public.team_role() in ('admin', 'manager'));

drop policy if exists "admins add settings" on public.settings;
drop policy if exists "admins change settings" on public.settings;
drop policy if exists "admins delete settings" on public.settings;
create policy "admins add settings" on public.settings as restrictive for insert to public with check (public.team_role() = 'admin');
create policy "admins change settings" on public.settings as restrictive for update to public using (public.team_role() = 'admin') with check (public.team_role() = 'admin');
create policy "admins delete settings" on public.settings as restrictive for delete to public using (public.team_role() = 'admin');
-- Saving the Logic map (and the ClickUp / QuickBooks settings) adds the row the first time and updates it after, in one step.
-- That needs a rule that allows adding rows; without it every save fails, even for admins. Admins only.
grant insert, update on public.settings to authenticated;
drop policy if exists "admins can add settings" on public.settings;
create policy "admins can add settings" on public.settings for insert to authenticated with check (public.team_role() = 'admin');

drop policy if exists "admins add team" on public.team;
drop policy if exists "admins change team" on public.team;
drop policy if exists "admins delete team" on public.team;
create policy "admins add team" on public.team as restrictive for insert to public with check (public.team_role() = 'admin');
create policy "admins change team" on public.team as restrictive for update to public using (public.team_role() = 'admin') with check (public.team_role() = 'admin');
create policy "admins delete team" on public.team as restrictive for delete to public using (public.team_role() = 'admin');

-- 4) QuickBooks login tables: only the server functions (service role) may read or change them.
--    Turning on row security with no rules blocks everyone else. The app itself never reads these tables.
do $$
begin
  if to_regclass('public.qbo_connection') is not null then execute 'alter table public.qbo_connection enable row level security'; end if;
  if to_regclass('public.qbo_oauth_state') is not null then execute 'alter table public.qbo_oauth_state enable row level security'; end if;
end $$;

-- 5) Check: every table should show rls_on = true. If any says false, tell Claude before going further.
select c.relname as table_name, c.relrowsecurity as rls_on
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public' and c.relname in ('drafts', 'settings', 'team', 'feedback', 'qbo_connection', 'qbo_oauth_state')
order by 1;

-- 6) For reference: the delete rules on drafts (there should be one "permissive" and one "restrictive")
select policyname, permissive, cmd from pg_policies where schemaname = 'public' and tablename = 'drafts' and cmd in ('DELETE', 'ALL') order by 1;

-- Adding someone on the Team tab adds a row: that needs a rule that allows adding rows (the limits above only narrow it to admins)
grant insert on public.team to authenticated;
drop policy if exists "admins can add team members" on public.team;
create policy "admins can add team members" on public.team for insert to authenticated with check (public.team_role() = 'admin');
