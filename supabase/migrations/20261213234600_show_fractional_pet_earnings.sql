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
  fractional_balance numeric(20, 16);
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

  select coalesce(sum(fractional_points), 0)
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
