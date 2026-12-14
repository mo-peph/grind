alter table public.profiles
  add column if not exists fractional_points_balance numeric(20, 16) not null default 0;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'public.profiles'::regclass
      and conname = 'profiles_fractional_points_balance_check'
  ) then
    alter table public.profiles
      add constraint profiles_fractional_points_balance_check
      check (fractional_points_balance >= 0 and fractional_points_balance < 1);
  end if;
end
$$;

alter table public.point_transactions
  alter column amount type numeric(30, 16) using amount::numeric;

create or replace function public.accrue_active_pet_points(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_balance integer;
  profile_fractional_balance numeric(20, 16);
  pet_row record;
  current_time_at timestamptz;
  elapsed_hours numeric;
  accumulated numeric;
  earned_by_pet numeric;
  total_earned numeric := 0;
  fractional_balance numeric(30, 16);
  credited integer := 0;
  new_balance integer;
begin
  select status, points_balance, fractional_points_balance
  into profile_status, current_balance, profile_fractional_balance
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

  select profile_fractional_balance + coalesce(sum(fractional_points), 0)
  into fractional_balance
  from public.owned_pets
  where profile_id = p_user_id;

  return jsonb_build_object(
    'earned', credited,
    'balance', new_balance,
    'fractional', fractional_balance
  );
end;
$$;

revoke all on function public.accrue_active_pet_points(uuid)
  from public, anon, authenticated;
grant execute on function public.accrue_active_pet_points(uuid) to service_role;

create or replace function public.sell_owned_pet(
  p_user_id uuid,
  p_owned_pet_id uuid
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
  saved_pet_fraction numeric(20, 16);
  pet_id uuid;
  pet_name text;
  pet_price integer;
  pet_stock integer;
  sale_amount numeric(30, 16);
  sale_whole integer;
  fractional_total numeric(30, 16);
  fractional_credit integer;
  new_fractional_balance numeric(20, 16);
  balance_credit integer;
  new_balance integer;
  fractional_balance numeric(30, 16);
begin
  perform public.accrue_active_pet_points(p_user_id);

  select status, points_balance, fractional_points_balance
  into profile_status, current_balance, profile_fractional_balance
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select op.fractional_points, op.pet_id, pc.name, pc.price_points, pc.stock
  into saved_pet_fraction, pet_id, pet_name, pet_price, pet_stock
  from public.owned_pets as op
  join public.pet_catalog as pc on pc.id = op.pet_id
  where op.id = p_owned_pet_id and op.profile_id = p_user_id
  for update of op, pc;

  if not found then
    raise exception 'Pet does not belong to this account';
  end if;
  if pet_stock >= 2147483647 then
    raise exception 'Shop stock is full';
  end if;

  sale_amount := pet_price::numeric / 2;
  sale_whole := floor(sale_amount)::integer;
  fractional_total :=
    profile_fractional_balance + saved_pet_fraction + sale_amount - sale_whole;
  fractional_credit := floor(fractional_total)::integer;
  new_fractional_balance := fractional_total - fractional_credit;
  balance_credit := sale_whole + fractional_credit;

  if current_balance > 2147483647 - balance_credit then
    raise exception 'MochiPoint balance limit reached';
  end if;

  update public.profiles
  set points_balance = points_balance + balance_credit,
      fractional_points_balance = new_fractional_balance
  where id = p_user_id
  returning points_balance into new_balance;

  update public.pet_catalog
  set stock = stock + 1, updated_at = clock_timestamp()
  where id = pet_id;

  delete from public.owned_pets
  where id = p_owned_pet_id and profile_id = p_user_id;

  insert into public.point_transactions (profile_id, amount, note)
  values (p_user_id, sale_amount, 'Pet sale: ' || pet_name);

  if saved_pet_fraction > 0 then
    insert into public.point_transactions (profile_id, amount, note)
    values (p_user_id, saved_pet_fraction, 'Saved pet earnings: ' || pet_name);
  end if;

  select new_fractional_balance + coalesce(sum(fractional_points), 0)
  into fractional_balance
  from public.owned_pets
  where profile_id = p_user_id;

  return jsonb_build_object(
    'balance', new_balance,
    'fractional', fractional_balance,
    'saleAmount', sale_amount,
    'stock', pet_stock + 1
  );
end;
$$;

revoke all on function public.sell_owned_pet(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.sell_owned_pet(uuid, uuid) to service_role;
