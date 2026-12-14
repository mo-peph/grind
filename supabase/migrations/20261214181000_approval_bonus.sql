alter table public.profiles
  add column if not exists approval_bonus_awarded_at timestamptz;

update public.profiles
set approval_bonus_awarded_at = coalesce(approval_bonus_awarded_at, created_at)
where status in ('approved', 'banned');

create or replace function public.admin_award_approval_bonus(
  p_user_id uuid,
  p_admin_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  member_row record;
  admin_profile record;
  new_balance integer;
begin
  select role, status
  into admin_profile
  from public.profiles
  where id = p_admin_id;

  if not found or admin_profile.role <> 'admin' or admin_profile.status <> 'approved' then
    raise exception 'Approved administrator required';
  end if;

  select role, status, points_balance, approval_bonus_awarded_at
  into member_row
  from public.profiles
  where id = p_user_id
  for update;

  if not found or member_row.role <> 'user' or member_row.status <> 'approved' then
    raise exception 'Approved member account required';
  end if;

  if member_row.approval_bonus_awarded_at is not null then
    return jsonb_build_object(
      'awarded', false,
      'amount', 0,
      'balance', member_row.points_balance
    );
  end if;

  if member_row.points_balance > 2147483347 then
    raise exception 'MochiPoint balance limit reached; the approval bonus could not be awarded';
  end if;

  update public.profiles
  set points_balance = points_balance + 300,
      approval_bonus_awarded_at = clock_timestamp()
  where id = p_user_id
  returning points_balance into new_balance;

  insert into public.point_transactions (profile_id, amount, note, added_by)
  values (p_user_id, 300, 'Account approval bonus', p_admin_id);

  return jsonb_build_object(
    'awarded', true,
    'amount', 300,
    'balance', new_balance
  );
end;
$$;

revoke all on function public.admin_award_approval_bonus(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_award_approval_bonus(uuid, uuid)
  to service_role;
