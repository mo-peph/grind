create or replace function public.review_withdrawal_request(
  p_request_id uuid,
  p_admin_id uuid,
  p_action text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  admin_profile record;
  request_row record;
  member_row record;
  slip_count integer;
  new_balance integer;
  required_slips integer;
begin
  if p_action not in ('approve', 'reject', 'paid') then
    raise exception 'Unknown withdrawal action';
  end if;

  select role, status
  into admin_profile
  from public.profiles
  where id = p_admin_id;
  if not found or admin_profile.role <> 'admin' or admin_profile.status <> 'approved' then
    raise exception 'Approved administrator required';
  end if;

  select *
  into request_row
  from public.withdrawal_requests
  where id = p_request_id
  for update;
  if not found then
    raise exception 'Withdrawal request not found';
  end if;

  if p_action = 'reject' then
    if request_row.status <> 'pending' then
      raise exception 'Only pending withdrawal requests can be rejected';
    end if;
    update public.withdrawal_requests
    set status = 'rejected',
        reviewed_at = clock_timestamp(),
        reviewed_by = p_admin_id
    where id = p_request_id;
    return jsonb_build_object('status', 'rejected', 'deducted', false);
  end if;

  if p_action = 'paid' then
    if request_row.status <> 'approved' then
      raise exception 'Approve the withdrawal before marking it paid';
    end if;
    update public.withdrawal_requests
    set status = 'paid',
        paid_at = clock_timestamp()
    where id = p_request_id;
    return jsonb_build_object('status', 'paid', 'deducted', false);
  end if;

  if request_row.status <> 'pending' then
    raise exception 'Only pending withdrawal requests can be approved';
  end if;

  required_slips := request_row.amount_pesos / 500;
  select points_balance, status, role
  into member_row
  from public.profiles
  where id = request_row.profile_id
  for update;
  if not found
    or member_row.status <> 'approved'
    or member_row.role not in ('user', 'admin') then
    raise exception 'Approved member account required';
  end if;
  if member_row.points_balance < request_row.amount_pesos then
    raise exception 'Member does not have enough MochiPoints to approve this withdrawal';
  end if;

  select quantity
  into slip_count
  from public.inventory_items
  where profile_id = request_row.profile_id
    and item_type = 'withdrawal_slip'
  for update;
  if not found or slip_count < required_slips then
    raise exception 'Member does not have enough withdrawal slips to approve this request';
  end if;

  update public.profiles
  set points_balance = points_balance - request_row.amount_pesos
  where id = request_row.profile_id
  returning points_balance into new_balance;

  update public.inventory_items
  set quantity = quantity - required_slips,
      updated_at = clock_timestamp()
  where profile_id = request_row.profile_id
    and item_type = 'withdrawal_slip';

  insert into public.point_transactions (profile_id, amount, note, added_by)
  values (
    request_row.profile_id,
    -request_row.amount_pesos,
    'GCash withdrawal approved',
    p_admin_id
  );

  update public.withdrawal_requests
  set status = 'approved',
      reviewed_at = clock_timestamp(),
      reviewed_by = p_admin_id
  where id = p_request_id;

  return jsonb_build_object(
    'status', 'approved',
    'deducted', true,
    'points', request_row.amount_pesos,
    'slips', required_slips,
    'balance', new_balance
  );
end;
$$;

revoke all on function public.review_withdrawal_request(uuid, uuid, text)
  from public, anon, authenticated;
grant execute on function public.review_withdrawal_request(uuid, uuid, text)
  to service_role;
