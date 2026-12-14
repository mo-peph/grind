create or replace function public.delete_inventory_item(
  p_user_id uuid,
  p_item_type text
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  item_quantity integer;
begin
  if not exists (
    select 1
    from public.profiles
    where id = p_user_id and status = 'approved'
  ) then
    raise exception 'Approved account required';
  end if;

  select quantity
  into item_quantity
  from public.inventory_items
  where profile_id = p_user_id
    and item_type = p_item_type
  for update;

  if not found or item_quantity < 1 then
    raise exception 'Inventory item not found';
  end if;

  update public.inventory_items
  set quantity = quantity - 1,
      updated_at = clock_timestamp()
  where profile_id = p_user_id
    and item_type = p_item_type;

  return item_quantity - 1;
end;
$$;

revoke all on function public.delete_inventory_item(uuid, text) from public, anon, authenticated;
grant execute on function public.delete_inventory_item(uuid, text) to service_role;
