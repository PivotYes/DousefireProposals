-- Dousefire Proposal Builder: let admins save settings (Logic map, ClickUp, QuickBooks) and add people on the Team tab.
-- Safe to run more than once, and safe if settings-fix.sql was already run.
-- Only admins can do these; managers, estimators and anyone else still cannot.
grant insert, update on public.settings to authenticated;
drop policy if exists "admins can add settings" on public.settings;
create policy "admins can add settings" on public.settings for insert to authenticated with check (public.team_role() = 'admin');

grant insert on public.team to authenticated;
drop policy if exists "admins can add team members" on public.team;
create policy "admins can add team members" on public.team for insert to authenticated with check (public.team_role() = 'admin');
