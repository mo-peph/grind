do $$
declare
  account_id uuid;
begin
  for account_id in
    select distinct profile.id
    from public.profiles as profile
    join public.owned_pets as pet on pet.profile_id = profile.id
    where profile.status = 'approved'
      and pet.is_active
    order by profile.id
  loop
    perform public.accrue_active_pet_points(account_id);
  end loop;
end
$$;

alter table public.pet_catalog
  drop constraint if exists pet_catalog_rarity_rate_check;
alter table public.owned_pets
  drop constraint if exists owned_pets_rarity_rate_check;

update public.pet_catalog
set points_per_hour = case rarity
  when 'common' then 0.003
  when 'uncommon' then 0.006
  when 'rare' then 0.009
  when 'epic' then 0.015
  when 'legendary' then 0.03
  when 'mythical' then 0.045
  when 'godly' then 0.06
end,
updated_at = clock_timestamp();

update public.owned_pets
set points_per_hour = case rarity
  when 'common' then 0.003
  when 'uncommon' then 0.006
  when 'rare' then 0.009
  when 'epic' then 0.015
  when 'legendary' then 0.03
  when 'mythical' then 0.045
  when 'godly' then 0.06
end,
last_points_accrual_at = clock_timestamp();

alter table public.pet_catalog
  add constraint pet_catalog_rarity_rate_check check (
    (rarity = 'common' and points_per_hour = 0.003)
    or (rarity = 'uncommon' and points_per_hour = 0.006)
    or (rarity = 'rare' and points_per_hour = 0.009)
    or (rarity = 'epic' and points_per_hour = 0.015)
    or (rarity = 'legendary' and points_per_hour = 0.03)
    or (rarity = 'mythical' and points_per_hour = 0.045)
    or (rarity = 'godly' and points_per_hour = 0.06)
  );
alter table public.owned_pets
  add constraint owned_pets_rarity_rate_check check (
    (rarity = 'common' and points_per_hour = 0.003)
    or (rarity = 'uncommon' and points_per_hour = 0.006)
    or (rarity = 'rare' and points_per_hour = 0.009)
    or (rarity = 'epic' and points_per_hour = 0.015)
    or (rarity = 'legendary' and points_per_hour = 0.03)
    or (rarity = 'mythical' and points_per_hour = 0.045)
    or (rarity = 'godly' and points_per_hour = 0.06)
  );

create or replace function public.merge_owned_pets(
  p_user_id uuid,
  p_first_pet_id uuid,
  p_second_pet_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_balance integer;
  profile_fractional_balance numeric(20, 16);
  first_pet record;
  second_pet record;
  next_rarity text;
  next_points_per_hour numeric(12, 8);
  pet_fractional_total numeric(20, 16);
  fractional_total numeric(30, 16);
  fractional_credit integer;
  new_fractional_balance numeric(20, 16);
  new_balance integer;
  fractional_balance numeric(30, 16);
begin
  if p_first_pet_id = p_second_pet_id then
    raise exception 'Choose two different pets';
  end if;

  select status, points_balance, fractional_points_balance
  into profile_status, current_balance, profile_fractional_balance
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select op.id, op.pet_id, op.is_active, op.rarity, op.points_per_hour,
         op.fractional_points, pc.image_key
  into first_pet
  from public.owned_pets as op
  join public.pet_catalog as pc on pc.id = op.pet_id
  where op.id = least(p_first_pet_id, p_second_pet_id)
    and op.profile_id = p_user_id
  for update of op, pc;

  if not found then
    raise exception 'Pet does not belong to this account';
  end if;

  select op.id, op.pet_id, op.is_active, op.rarity, op.points_per_hour,
         op.fractional_points, pc.image_key
  into second_pet
  from public.owned_pets as op
  join public.pet_catalog as pc on pc.id = op.pet_id
  where op.id = greatest(p_first_pet_id, p_second_pet_id)
    and op.profile_id = p_user_id
  for update of op, pc;

  if not found then
    raise exception 'Pet does not belong to this account';
  end if;
  if first_pet.is_active or second_pet.is_active then
    raise exception 'Both pets must be idle before they can merge';
  end if;
  if first_pet.image_key <> second_pet.image_key
    or first_pet.rarity <> second_pet.rarity then
    raise exception 'Pets must be the same species and rarity';
  end if;

  next_rarity := case first_pet.rarity
    when 'common' then 'uncommon'
    when 'uncommon' then 'rare'
    when 'rare' then 'epic'
    when 'epic' then 'legendary'
    when 'legendary' then 'mythical'
    when 'mythical' then 'godly'
    else null
  end;
  if next_rarity is null then
    raise exception 'Godly pets cannot be merged further';
  end if;

  next_points_per_hour := case next_rarity
    when 'uncommon' then 0.006
    when 'rare' then 0.009
    when 'epic' then 0.015
    when 'legendary' then 0.03
    when 'mythical' then 0.045
    when 'godly' then 0.06
  end;

  pet_fractional_total := first_pet.fractional_points + second_pet.fractional_points;
  fractional_total := profile_fractional_balance + pet_fractional_total;
  fractional_credit := floor(fractional_total)::integer;
  new_fractional_balance := fractional_total - fractional_credit;

  if current_balance > 2147483647 - fractional_credit then
    raise exception 'MochiPoint balance limit reached';
  end if;

  update public.profiles
  set points_balance = points_balance + fractional_credit,
      fractional_points_balance = new_fractional_balance
  where id = p_user_id
  returning points_balance into new_balance;

  update public.owned_pets
  set rarity = next_rarity,
      points_per_hour = next_points_per_hour,
      fractional_points = 0,
      last_points_accrual_at = clock_timestamp()
  where id = first_pet.id;

  delete from public.owned_pets
  where id = second_pet.id and profile_id = p_user_id;

  if pet_fractional_total > 0 then
    insert into public.point_transactions (profile_id, amount, note)
    values (p_user_id, pet_fractional_total, 'Fractional earnings from merged pets');
  end if;

  select new_fractional_balance + coalesce(sum(fractional_points), 0)
  into fractional_balance
  from public.owned_pets
  where profile_id = p_user_id;

  return jsonb_build_object(
    'balance', new_balance,
    'fractional', fractional_balance,
    'rarity', next_rarity,
    'pointsPerHour', next_points_per_hour
  );
end;
$$;

revoke all on function public.merge_owned_pets(uuid, uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.merge_owned_pets(uuid, uuid, uuid)
  to service_role;
