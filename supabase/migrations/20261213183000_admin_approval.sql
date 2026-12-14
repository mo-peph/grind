create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text,
  status text default 'pending',
  role text default 'user',
  created_at timestamptz not null default now()
);

alter table public.profiles
  add column if not exists email text,
  add column if not exists status text default 'pending',
  add column if not exists role text default 'user',
  add column if not exists created_at timestamptz not null default now();

do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name = 'profiles'
      and column_name = 'username'
  ) then
    alter table public.profiles alter column username drop not null;
  end if;

  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name = 'profiles'
      and column_name = 'nickname'
  ) then
    alter table public.profiles alter column nickname drop not null;
  end if;
end
$$;

update public.profiles as profile
set email = coalesce(users.email, profile.email, '')
from auth.users as users
where users.id = profile.id;

update public.profiles
set email = coalesce(email, ''),
    status = case when status in ('pending', 'approved', 'banned') then status else 'pending' end,
    role = case when role in ('user', 'admin') then role else 'user' end;

alter table public.profiles
  alter column email set default '',
  alter column email set not null,
  alter column status set default 'pending',
  alter column status set not null,
  alter column role set default 'user',
  alter column role set not null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.profiles'::regclass
      and conname = 'profiles_status_allowed_check'
  ) then
    alter table public.profiles
      add constraint profiles_status_allowed_check
      check (status in ('pending', 'approved', 'banned'));
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.profiles'::regclass
      and conname = 'profiles_role_allowed_check'
  ) then
    alter table public.profiles
      add constraint profiles_role_allowed_check
      check (role in ('user', 'admin'));
  end if;
end
$$;

drop trigger if exists on_auth_user_created_profile on auth.users;
drop function if exists public.create_profile_for_new_user();

do $$
declare
  existing_policy record;
begin
  for existing_policy in
    select policyname
    from pg_policies
    where schemaname = 'public' and tablename = 'profiles'
  loop
    execute format('drop policy %I on public.profiles', existing_policy.policyname);
  end loop;
end
$$;

alter table public.profiles enable row level security;
revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant all on public.profiles to service_role;

create policy "Users can read their own profile"
  on public.profiles
  for select
  to authenticated
  using ((select auth.uid()) = id);

create or replace function public.create_pending_profile()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, email, status, role)
  values (new.id, coalesce(new.email, ''), 'pending', 'user')
  on conflict (id) do update
    set email = excluded.email;

  return new;
end;
$$;

revoke all on function public.create_pending_profile() from public, anon, authenticated;

create trigger on_auth_user_created_profile
  after insert on auth.users
  for each row execute function public.create_pending_profile();

insert into public.profiles (id, email, status, role)
select users.id, coalesce(users.email, ''), 'pending', 'user'
from auth.users as users
on conflict (id) do update
  set email = excluded.email;
