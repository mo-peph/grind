create or replace function public.admin_manage_world_boss(
  p_admin_id uuid,
  p_action text,
  p_amount bigint default 0
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_time_at timestamptz;
  v_week_start date;
  boss_row public.world_boss_events%rowtype;
  profile_role text;
  profile_status text;
  adjusted_hp bigint;
begin
  select role, status
  into profile_role, profile_status
  from public.profiles
  where id = p_admin_id;

  if not found or profile_role <> 'admin' or profile_status <> 'approved' then
    raise exception 'Approved administrator required';
  end if;

  if p_action is null or p_action not in ('state', 'adjust', 'reopen') then
    raise exception 'Invalid World Boss admin action';
  end if;

  if p_action = 'adjust' and (p_amount = 0 or p_amount < -100000 or p_amount > 100000) then
    raise exception 'World Boss HP adjustment must be between 1 and 100000';
  end if;

  perform public.world_boss_state(p_admin_id);
  current_time_at := clock_timestamp();
  v_week_start := date_trunc('week', current_time_at at time zone 'UTC')::date;

  select *
  into boss_row
  from public.world_boss_events
  where week_start = v_week_start
  for update;

  if not found then
    raise exception 'Current World Boss could not be loaded';
  end if;

  if p_action = 'adjust' then
    if boss_row.defeated_at is not null then
      raise exception 'Cannot adjust a defeated World Boss; reopen the raid first';
    end if;

    adjusted_hp := greatest(0, least(boss_row.max_hp, boss_row.current_hp + p_amount));
    update public.world_boss_events
    set current_hp = adjusted_hp,
        defeated_at = case when adjusted_hp = 0 then current_time_at else null end,
        rewards_distributed_at = case
          when adjusted_hp = 0 then null
          else rewards_distributed_at
        end
    where week_start = v_week_start
    returning * into boss_row;
  elsif p_action = 'reopen' then
    if boss_row.defeated_at is null then
      raise exception 'Only a defeated World Boss can be reopened';
    end if;

    delete from public.world_boss_participants
    where week_start = v_week_start;

    update public.world_boss_events
    set current_hp = max_hp,
        defeated_at = null,
        rewards_distributed_at = null
    where week_start = v_week_start
    returning * into boss_row;
  end if;

  return jsonb_build_object(
    'weekStartsAt', boss_row.week_start,
    'resetsAt', boss_row.ends_at,
    'maxHp', boss_row.max_hp,
    'currentHp', boss_row.current_hp,
    'defeated', boss_row.defeated_at is not null,
    'reopened', p_action = 'reopen'
  );
end;
$$;

revoke all on function public.admin_manage_world_boss(uuid, text, bigint)
  from public, anon, authenticated;
grant execute on function public.admin_manage_world_boss(uuid, text, bigint)
  to service_role;
