revoke update (nickname) on public.profiles from authenticated;

drop policy if exists "Users can update their own nickname" on public.profiles;
