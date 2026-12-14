alter table public.pet_catalog
  add column if not exists rarity text not null default 'common',
  add column if not exists points_per_hour numeric(12, 8) not null default 0.00003;

update public.pet_catalog
set points_per_hour = case rarity
  when 'common' then 0.00003
  when 'uncommon' then 0.00006
  when 'rare' then 0.00009
  when 'epic' then 0.00015
  when 'legendary' then 0.00030
  else 0.00003
end;

alter table public.pet_catalog
  drop constraint if exists pet_catalog_rarity_rate_check;
alter table public.pet_catalog
  add constraint pet_catalog_rarity_rate_check check (
    (rarity = 'common' and points_per_hour = 0.00003)
    or (rarity = 'uncommon' and points_per_hour = 0.00006)
    or (rarity = 'rare' and points_per_hour = 0.00009)
    or (rarity = 'epic' and points_per_hour = 0.00015)
    or (rarity = 'legendary' and points_per_hour = 0.00030)
  );

alter table public.owned_pets
  add column if not exists rarity text not null default 'common',
  add column if not exists points_per_hour numeric(12, 8) not null default 0.00003,
  add column if not exists fractional_points numeric(20, 16) not null default 0,
  add column if not exists last_points_accrual_at timestamptz not null default now();

alter table public.owned_pets
  drop constraint if exists owned_pets_rarity_rate_check;
alter table public.owned_pets
  add constraint owned_pets_rarity_rate_check check (
    (rarity = 'common' and points_per_hour = 0.00003)
    or (rarity = 'uncommon' and points_per_hour = 0.00006)
    or (rarity = 'rare' and points_per_hour = 0.00009)
    or (rarity = 'epic' and points_per_hour = 0.00015)
    or (rarity = 'legendary' and points_per_hour = 0.00030)
  );
alter table public.owned_pets
  drop constraint if exists owned_pets_fractional_points_check;
alter table public.owned_pets
  add constraint owned_pets_fractional_points_check
  check (fractional_points >= 0 and fractional_points < 1);

drop index if exists public.owned_pets_one_active_per_profile_idx;

create or replace function public.accrue_active_pet_points(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_balance integer;
  pet_row record;
  current_time_at timestamptz;
  elapsed_hours numeric;
  accumulated numeric;
  earned_by_pet numeric;
  total_earned numeric := 0;
  credited integer := 0;
  new_balance integer;
begin
  select status, points_balance
  into profile_status, current_balance
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  current_time_at := clock_timestamp();

  for pet_row in
    select id, fractional_points, points_per_hour, last_points_accrual_at
    from public.owned_pets
    where profile_id = p_user_id and is_active
    order by id
    for update
  loop
    elapsed_hours := greatest(
      extract(epoch from (current_time_at - pet_row.last_points_accrual_at)) / 3600,
      0
    );
    accumulated := pet_row.fractional_points + elapsed_hours * pet_row.points_per_hour;
    earned_by_pet := floor(accumulated);
    total_earned := total_earned + earned_by_pet;

    update public.owned_pets
    set fractional_points = accumulated - earned_by_pet,
        last_points_accrual_at = current_time_at
    where id = pet_row.id;
  end loop;

  credited := least(total_earned, 2147483647 - current_balance)::integer;
  if credited > 0 then
    update public.profiles
    set points_balance = points_balance + credited
    where id = p_user_id
    returning points_balance into new_balance;

    insert into public.point_transactions (profile_id, amount, note)
    values (p_user_id, credited, 'Passive Mochipet earnings');
  else
    new_balance := current_balance;
  end if;

  return jsonb_build_object('earned', credited, 'balance', new_balance);
end;
$$;

revoke all on function public.accrue_active_pet_points(uuid)
  from public, anon, authenticated;
grant execute on function public.accrue_active_pet_points(uuid) to service_role;

create or replace function public.purchase_pet(
  p_user_id uuid,
  p_pet_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_balance integer;
  pet_name text;
  pet_rarity text;
  pet_rate numeric(12, 8);
  pet_price integer;
  pet_stock integer;
  new_balance integer;
  owned_pet_id uuid;
begin
  select status, points_balance
  into profile_status, current_balance
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select name, rarity, points_per_hour, price_points, stock
  into pet_name, pet_rarity, pet_rate, pet_price, pet_stock
  from public.pet_catalog
  where id = p_pet_id and is_active
  for update;

  if not found then
    raise exception 'Pet is not available';
  end if;
  if pet_stock < 1 then
    raise exception 'This pet is out of stock';
  end if;
  if current_balance < pet_price then
    raise exception 'Not enough MochiPoints';
  end if;

  update public.profiles
  set points_balance = points_balance - pet_price
  where id = p_user_id
  returning points_balance into new_balance;

  update public.pet_catalog
  set stock = stock - 1, updated_at = now()
  where id = p_pet_id;

  insert into public.owned_pets (profile_id, pet_id, rarity, points_per_hour)
  values (p_user_id, p_pet_id, pet_rarity, pet_rate)
  returning id into owned_pet_id;

  insert into public.point_transactions (profile_id, amount, note)
  values (p_user_id, -pet_price, 'Pet purchase: ' || pet_name);

  return jsonb_build_object(
    'ownedPetId', owned_pet_id,
    'balance', new_balance,
    'stock', pet_stock - 1
  );
end;
$$;

revoke all on function public.purchase_pet(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.purchase_pet(uuid, uuid) to service_role;

create or replace function public.set_owned_pet_active(
  p_user_id uuid,
  p_owned_pet_id uuid,
  p_is_active boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  active_count integer;
  found_pet_id uuid;
begin
  select status
  into profile_status
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  perform public.accrue_active_pet_points(p_user_id);

  select id
  into found_pet_id
  from public.owned_pets
  where id = p_owned_pet_id and profile_id = p_user_id;

  if not found then
    raise exception 'Pet does not belong to this account';
  end if;

  if p_is_active then
    select count(*) into active_count
    from public.owned_pets
    where profile_id = p_user_id and is_active;

    if not exists (
      select 1 from public.owned_pets
      where id = p_owned_pet_id and profile_id = p_user_id and is_active
    ) and active_count >= 6 then
      raise exception 'You can have up to 6 active pets. Set one to idle first.';
    end if;

    update public.owned_pets
    set is_active = true, last_points_accrual_at = clock_timestamp()
    where id = p_owned_pet_id and profile_id = p_user_id;
  else
    update public.owned_pets
    set is_active = false, last_points_accrual_at = clock_timestamp()
    where id = p_owned_pet_id and profile_id = p_user_id;
  end if;

  select count(*) into active_count
  from public.owned_pets
  where profile_id = p_user_id and is_active;

  return jsonb_build_object('activeCount', active_count);
end;
$$;

revoke all on function public.set_owned_pet_active(uuid, uuid, boolean)
  from public, anon, authenticated;
grant execute on function public.set_owned_pet_active(uuid, uuid, boolean)
  to service_role;

create or replace function public.activate_owned_pet(
  p_user_id uuid,
  p_owned_pet_id uuid
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.set_owned_pet_active(p_user_id, p_owned_pet_id, true);
  return p_owned_pet_id;
end;
$$;

revoke all on function public.activate_owned_pet(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.activate_owned_pet(uuid, uuid) to service_role;
