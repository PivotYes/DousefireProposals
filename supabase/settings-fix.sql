-- Dousefire Proposal Builder: let admins save the Logic map, ClickUp field matching and QuickBooks settings.
-- Safe to run more than once. Only admins can save; managers, estimators and anyone else still cannot.
grant insert, update on public.settings to authenticated;
drop policy if exists "admins can add settings" on public.settings;
create policy "admins can add settings" on public.settings for insert to authenticated with check (public.team_role() = 'admin');
