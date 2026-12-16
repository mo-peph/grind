alter table public.owned_pets
  add column if not exists level integer not null default 1,
  add column if not exists xp integer not null default 0;

alter table public.owned_pets
  drop constraint if exists owned_pets_level_check;
alter table public.owned_pets
  add constraint owned_pets_level_check check (level between 1 and 50);

alter table public.owned_pets
  drop constraint if exists owned_pets_xp_check;
alter table public.owned_pets
  add constraint owned_pets_xp_check check (xp >= 0);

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
  boosted_elapsed_hours numeric;
  effective_rate numeric;
  accumulated numeric;
  earned_by_pet numeric;
  total_earned numeric := 0;
  fractional_balance numeric(20, 16);
  credited integer := 0;
  new_balance integer;
  xp_to_add integer;
  new_xp integer;
  new_level integer;
  xp_needed integer;
  level_count integer := 0;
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
    select id, fractional_points, points_per_hour, last_points_accrual_at,
           earnings_boost_until, level, xp
    from public.owned_pets
    where profile_id = p_user_id and is_active
    order by id
    for update
  loop
    elapsed_hours := greatest(
      extract(epoch from (current_time_at - pet_row.last_points_accrual_at)) / 3600,
      0
    );
    boosted_elapsed_hours := greatest(
      extract(
        epoch from (
          least(
            current_time_at,
            coalesce(pet_row.earnings_boost_until, pet_row.last_points_accrual_at)
          ) - pet_row.last_points_accrual_at
        )
      ) / 3600,
      0
    );

    effective_rate := pet_row.points_per_hour *
      (1 + greatest(pet_row.level - 1, 0) * 0.05);
    accumulated := pet_row.fractional_points +
      elapsed_hours * effective_rate +
      boosted_elapsed_hours * effective_rate;
    earned_by_pet := floor(accumulated);
    total_earned := total_earned + earned_by_pet;

    xp_to_add := floor(elapsed_hours * 10)::integer;
    new_xp := pet_row.xp + xp_to_add;
    new_level := pet_row.level;

    while new_level < 50 loop
      xp_needed := 100 + (new_level - 1) * 25;
      if new_xp < xp_needed then
        exit;
      end if;
      new_xp := new_xp - xp_needed;
      new_level := new_level + 1;
      level_count := level_count + 1;
    end loop;

    if new_level >= 50 then
      new_xp := 0;
    end if;

    update public.owned_pets
    set fractional_points = accumulated - earned_by_pet,
        last_points_accrual_at = current_time_at,
        earnings_boost_until = case
          when earnings_boost_until <= current_time_at then null
          else earnings_boost_until
        end,
        level = new_level,
        xp = new_xp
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

  select coalesce(sum(fractional_points), 0)
  into fractional_balance
  from public.owned_pets
  where profile_id = p_user_id;

  return jsonb_build_object(
    'earned', credited,
    'balance', new_balance,
    'fractional', fractional_balance,
    'levelUps', level_count
  );
end;
$$;

revoke all on function public.accrue_active_pet_points(uuid) from public, anon, authenticated;
grant execute on function public.accrue_active_pet_points(uuid) to service_role;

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
  merged_xp integer;
  merged_level integer;
  xp_needed integer;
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
         op.fractional_points, op.level, op.xp, pc.image_key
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
         op.fractional_points, op.level, op.xp, pc.image_key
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
    else null
  end;
  if next_rarity is null then
    raise exception 'Legendary pets cannot be merged further';
  end if;

  next_points_per_hour := case next_rarity
    when 'uncommon' then 0.006
    when 'rare' then 0.009
    when 'epic' then 0.015
    when 'legendary' then 0.03
  end;

  merged_level := greatest(first_pet.level, second_pet.level);
  merged_xp := first_pet.xp + second_pet.xp;

  while merged_level < 50 loop
    xp_needed := 100 + (merged_level - 1) * 25;
    if merged_xp < xp_needed then
      exit;
    end if;
    merged_xp := merged_xp - xp_needed;
    merged_level := merged_level + 1;
  end loop;
  if merged_level >= 50 then
    merged_xp := 0;
  end if;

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
      last_points_accrual_at = clock_timestamp(),
      level = merged_level,
      xp = merged_xp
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
    'pointsPerHour', next_points_per_hour,
    'level', merged_level
  );
end;
$$;

revoke all on function public.merge_owned_pets(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.merge_owned_pets(uuid, uuid, uuid) to service_role;
