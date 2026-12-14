alter table public.profiles
  add column if not exists referral_code text,
  add column if not exists referral_coins integer not null default 0;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'public.profiles'::regclass
      and conname = 'profiles_referral_coins_nonnegative_check'
  ) then
    alter table public.profiles
      add constraint profiles_referral_coins_nonnegative_check
      check (referral_coins >= 0);
  end if;
end
$$;

update public.profiles
set referral_code = upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))
where referral_code is null or btrim(referral_code) = '';

create unique index if not exists profiles_referral_code_unique_idx
  on public.profiles (referral_code)
  where referral_code is not null;

create table if not exists public.referrals (
  id uuid primary key default gen_random_uuid(),
  inviter_id uuid not null references public.profiles (id) on delete cascade,
  referred_id uuid not null unique references public.profiles (id) on delete cascade,
  code text not null,
  status text not null default 'pending'
    check (status in ('pending', 'rewarded')),
  rewarded_at timestamptz,
  created_at timestamptz not null default now()
);

alter table public.referrals enable row level security;
revoke all on public.referrals from anon, authenticated;
grant select on public.referrals to authenticated;
grant all on public.referrals to service_role;

drop policy if exists "Users can view their referral activity" on public.referrals;
create policy "Users can view their referral activity"
  on public.referrals
  for select
  to authenticated
  using ((select auth.uid()) = inviter_id or (select auth.uid()) = referred_id);

create table if not exists public.inventory_items (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references public.profiles (id) on delete cascade,
  item_type text not null,
  quantity integer not null default 0 check (quantity >= 0),
  name text not null,
  description text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (profile_id, item_type)
);

alter table public.inventory_items enable row level security;
revoke all on public.inventory_items from anon, authenticated;
grant select on public.inventory_items to authenticated;
grant all on public.inventory_items to service_role;

drop policy if exists "Users can view their inventory" on public.inventory_items;
create policy "Users can view their inventory"
  on public.inventory_items
  for select
  to authenticated
  using ((select auth.uid()) = profile_id);

create or replace function public.create_pending_profile()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  found_inviter_id uuid;
  submitted_code text;
begin
  insert into public.profiles (id, email, status, role, referral_code)
  values (
    new.id,
    coalesce(new.email, ''),
    'pending',
    'user',
    upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))
  )
  on conflict (id) do update
    set email = excluded.email;

  submitted_code := upper(btrim(coalesce(new.raw_user_meta_data->>'referral_code', '')));
  if submitted_code <> '' then
    select id into found_inviter_id
    from public.profiles
    where referral_code = submitted_code
    limit 1;

    if found_inviter_id is not null and found_inviter_id <> new.id then
      insert into public.referrals (inviter_id, referred_id, code)
      values (found_inviter_id, new.id, submitted_code)
      on conflict (referred_id) do nothing;
    end if;
  end if;

  return new;
end;
$$;

revoke all on function public.create_pending_profile() from public, anon, authenticated;

drop trigger if exists on_auth_user_created_profile on auth.users;
create trigger on_auth_user_created_profile
  after insert on auth.users
  for each row execute function public.create_pending_profile();

create or replace function public.process_referral_reward(
  p_referred_id uuid,
  p_admin_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  referral_row record;
  referred_status text;
  inviter_status text;
  inviter_new_points integer;
  inviter_new_coins integer;
  gift_quantity integer;
begin
  select status
  into referred_status
  from public.profiles
  where id = p_referred_id
  for update;

  if not found or referred_status <> 'approved' then
    return jsonb_build_object('rewarded', false);
  end if;

  select *
  into referral_row
  from public.referrals
  where referred_id = p_referred_id
  and status = 'pending'
  for update;

  if not found then
    return jsonb_build_object('rewarded', false);
  end if;

  select status
  into inviter_status
  from public.profiles
  where id = referral_row.inviter_id
  for update;

  if not found or inviter_status <> 'approved' then
    return jsonb_build_object('rewarded', false);
  end if;

  update public.profiles
  set points_balance = least(points_balance + 300, 2147483647),
      referral_coins = referral_coins + 1
  where id = referral_row.inviter_id
  returning points_balance, referral_coins
  into inviter_new_points, inviter_new_coins;

  insert into public.point_transactions (profile_id, amount, note, added_by)
  values (referral_row.inviter_id, 300, 'Referral reward', p_admin_id);

  insert into public.inventory_items
    (profile_id, item_type, quantity, name, description)
  values (
    p_referred_id,
    'referred_common_gift_box',
    1,
    'Referred Gift Box',
    'Random common pet when open'
  )
  on conflict (profile_id, item_type) do update
    set quantity = public.inventory_items.quantity + 1,
        name = excluded.name,
        description = excluded.description,
        updated_at = clock_timestamp();

  select quantity
  into gift_quantity
  from public.inventory_items
  where profile_id = p_referred_id
    and item_type = 'referred_common_gift_box';

  update public.referrals
  set status = 'rewarded', rewarded_at = clock_timestamp()
  where id = referral_row.id;

  return jsonb_build_object(
    'rewarded', true,
    'inviterPoints', inviter_new_points,
    'referralCoins', inviter_new_coins,
    'giftBoxQuantity', gift_quantity
  );
end;
$$;

revoke all on function public.process_referral_reward(uuid, uuid) from public, anon, authenticated;
grant execute on function public.process_referral_reward(uuid, uuid) to service_role;

create or replace function public.open_referred_gift_box(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  gift_quantity integer;
  common_pet record;
  owned_pet_id uuid;
begin
  select status
  into common_pet
  from public.profiles
  where id = p_user_id;

  if common_pet.status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select quantity
  into gift_quantity
  from public.inventory_items
  where profile_id = p_user_id
    and item_type = 'referred_common_gift_box'
  for update;

  if not found or gift_quantity < 1 then
    raise exception 'No referred gift box in inventory';
  end if;

  select id, name, image_key
  into common_pet
  from public.pet_catalog
  where rarity = 'common' and is_active
  order by random()
  limit 1
  for update;

  if not found then
    raise exception 'No common pets are available';
  end if;

  update public.inventory_items
  set quantity = quantity - 1,
      updated_at = clock_timestamp()
  where profile_id = p_user_id
    and item_type = 'referred_common_gift_box';

  insert into public.owned_pets
    (profile_id, pet_id, rarity, points_per_hour)
  values
    (p_user_id, common_pet.id, 'common', 0.00003)
  returning id into owned_pet_id;

  return jsonb_build_object(
    'ownedPetId', owned_pet_id,
    'petName', common_pet.name,
    'imageKey', common_pet.image_key,
    'rarity', 'common'
  );
end;
$$;

revoke all on function public.open_referred_gift_box(uuid) from public, anon, authenticated;
grant execute on function public.open_referred_gift_box(uuid) to service_role;
