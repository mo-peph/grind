insert into storage.buckets (
  id,
  name,
  public,
  file_size_limit,
  allowed_mime_types
)
values (
  'payment-proofs',
  'payment-proofs',
  false,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp', 'application/pdf']
)
on conflict (id) do update
set public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Pending users can read their payment proof" on storage.objects;
create policy "Pending users can read their payment proof"
  on storage.objects
  for select
  to authenticated
  using (
    bucket_id = 'payment-proofs'
    and name = ((select auth.uid())::text || '/proof')
    and exists (
      select 1
      from public.profiles
      where id = (select auth.uid())
        and status = 'pending'
    )
  );

drop policy if exists "Pending users can upload their payment proof" on storage.objects;
create policy "Pending users can upload their payment proof"
  on storage.objects
  for insert
  to authenticated
  with check (
    bucket_id = 'payment-proofs'
    and name = ((select auth.uid())::text || '/proof')
    and exists (
      select 1
      from public.profiles
      where id = (select auth.uid())
        and status = 'pending'
    )
  );

drop policy if exists "Pending users can replace their payment proof" on storage.objects;
create policy "Pending users can replace their payment proof"
  on storage.objects
  for update
  to authenticated
  using (
    bucket_id = 'payment-proofs'
    and name = ((select auth.uid())::text || '/proof')
    and exists (
      select 1
      from public.profiles
      where id = (select auth.uid())
        and status = 'pending'
    )
  )
  with check (
    bucket_id = 'payment-proofs'
    and name = ((select auth.uid())::text || '/proof')
    and exists (
      select 1
      from public.profiles
      where id = (select auth.uid())
        and status = 'pending'
    )
  );
