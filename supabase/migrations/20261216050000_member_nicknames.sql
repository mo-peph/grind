alter table public.profiles
  add column if not exists nickname text;

update public.profiles
set nickname = case
  when char_length(btrim(nickname)) between 2 and 24 then btrim(nickname)
  else 'Member-' || left(replace(id::text, '-', ''), 6)
end
where nickname is null
   or char_length(btrim(nickname)) not between 2 and 24;

alter table public.profiles
  alter column nickname set not null;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'public.profiles'::regclass
      and conname = 'profiles_nickname_length_check'
  ) then
    alter table public.profiles
      add constraint profiles_nickname_length_check
      check (char_length(btrim(nickname)) between 2 and 24);
  end if;
end
$$;

create or replace function public.create_pending_profile()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  submitted_nickname text;
begin
  submitted_nickname := left(nullif(btrim(new.raw_user_meta_data ->> 'nickname'), ''), 24);
  if char_length(coalesce(submitted_nickname, '')) < 2 then
    submitted_nickname := 'Member-' || left(replace(new.id::text, '-', ''), 6);
  end if;

  insert into public.profiles as existing_profile (id, email, status, role, nickname)
  values (new.id, coalesce(new.email, ''), 'pending', 'user', submitted_nickname)
  on conflict (id) do update
    set email = excluded.email,
        nickname = case
          when char_length(btrim(new.raw_user_meta_data ->> 'nickname')) >= 2
            then left(btrim(new.raw_user_meta_data ->> 'nickname'), 24)
          else existing_profile.nickname
        end;

  return new;
end;
$$;

revoke all on function public.create_pending_profile() from public, anon, authenticated;
