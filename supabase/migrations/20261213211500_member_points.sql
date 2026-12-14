alter table public.profiles
  add column if not exists points_balance integer not null default 0;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.profiles'::regclass
      and conname = 'profiles_points_balance_nonnegative_check'
  ) then
    alter table public.profiles
      add constraint profiles_points_balance_nonnegative_check
      check (points_balance >= 0);
  end if;
end
$$;

create table if not exists public.point_transactions (
  id bigint generated always as identity primary key,
  profile_id uuid not null references public.profiles (id) on delete cascade,
  amount integer not null check (amount > 0),
  note text not null default '',
  added_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

alter table public.point_transactions enable row level security;
revoke all on public.point_transactions from anon, authenticated;
grant select on public.point_transactions to authenticated;
grant all on public.point_transactions to service_role;
grant usage, select on sequence public.point_transactions_id_seq to service_role;

drop policy if exists "Users can read their own point transactions"
  on public.point_transactions;

create policy "Users can read their own point transactions"
  on public.point_transactions
  for select
  to authenticated
  using ((select auth.uid()) = profile_id);

create or replace function public.admin_add_member_points(
  p_user_id uuid,
  p_points integer,
  p_note text,
  p_admin_id uuid
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_balance integer;
begin
  if p_points is null or p_points <= 0 then
    raise exception 'Points must be a positive integer';
  end if;

  if char_length(coalesce(p_note, '')) > 240 then
    raise exception 'Point note is too long';
  end if;

  update public.profiles
  set points_balance = points_balance + p_points
  where id = p_user_id and role = 'user'
  returning points_balance into new_balance;

  if not found then
    raise exception 'Member account not found';
  end if;

  insert into public.point_transactions (profile_id, amount, note, added_by)
  values (p_user_id, p_points, coalesce(p_note, ''), p_admin_id);

  return new_balance;
end;
$$;

revoke all on function public.admin_add_member_points(uuid, integer, text, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_add_member_points(uuid, integer, text, uuid)
  to service_role;
