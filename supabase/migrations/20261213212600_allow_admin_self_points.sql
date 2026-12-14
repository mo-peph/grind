create or replace function public.admin_add_member_points(
  p_user_id uuid,
  p_points integer,
  p_note text,
  p_admin_id uuid
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_balance integer;
begin
  if p_points is null or p_points <= 0 then
    raise exception 'Points must be a positive integer';
  end if;

  if char_length(coalesce(p_note, '')) > 240 then
    raise exception 'Point note is too long';
  end if;

  update public.profiles
  set points_balance = points_balance + p_points
  where id = p_user_id
    and (role = 'user' or (role = 'admin' and id = p_admin_id))
  returning points_balance into new_balance;

  if not found then
    raise exception 'Member account not found';
  end if;

  insert into public.point_transactions (profile_id, amount, note, added_by)
  values (p_user_id, p_points, coalesce(p_note, ''), p_admin_id);

  return new_balance;
end;
$$;

revoke all on function public.admin_add_member_points(uuid, integer, text, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_add_member_points(uuid, integer, text, uuid)
  to service_role;
