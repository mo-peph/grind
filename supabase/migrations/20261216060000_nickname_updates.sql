grant update (nickname) on public.profiles to authenticated;

drop policy if exists "Users can update their own nickname" on public.profiles;
create policy "Users can update their own nickname"
  on public.profiles
  for update
  to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);
