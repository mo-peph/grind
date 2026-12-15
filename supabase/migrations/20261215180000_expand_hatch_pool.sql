alter table public.pet_catalog
  add column if not exists hatch_only boolean not null default false;

create unique index if not exists pet_catalog_hatch_variant_unique
  on public.pet_catalog (name, image_key, rarity)
  where hatch_only;

with species (name, image_key) as (
  values
    ('Mochi Cat', 'cat'),
    ('Mochi Puppy', 'puppy'),
    ('Mochi Bunny', 'bunny'),
    ('Mochi Fox', 'fox'),
    ('Mochi Bear', 'bear'),
    ('Mochi Dragon', 'dragon')
),
rarity_rates (rarity, points_per_hour) as (
  values
    ('common', 0.003::numeric),
    ('uncommon', 0.006::numeric),
    ('rare', 0.009::numeric),
    ('epic', 0.015::numeric),
    ('legendary', 0.03::numeric),
    ('mythical', 0.045::numeric),
    ('godly', 0.06::numeric)
),
pet_options as (
  select name, image_key
  from species
  union
  select name, image_key
  from public.pet_catalog
  where not hatch_only
)
insert into public.pet_catalog
  (name, description, image_key, rarity, points_per_hour, price_points, stock, is_active, hatch_only)
select
  pet_options.name,
  'Hatch-only pet variant.',
  pet_options.image_key,
  rarity_rates.rarity,
  rarity_rates.points_per_hour,
  coalesce(
    (
      select min(existing.price_points)
      from public.pet_catalog as existing
      where existing.rarity = rarity_rates.rarity
        and not existing.hatch_only
    ),
    (
      select min(existing.price_points)
      from public.pet_catalog as existing
      where not existing.hatch_only
    ),
    1
  ),
  0,
  false,
  true
from pet_options
cross join rarity_rates
where not exists (
  select 1
  from public.pet_catalog as existing
  where existing.name = pet_options.name
    and existing.image_key = pet_options.image_key
    and existing.rarity = rarity_rates.rarity
)
on conflict (name, image_key, rarity) where hatch_only do nothing;

create or replace function public.add_hatch_variants_for_pet()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  rarity_option record;
  variant_price integer;
begin
  if new.hatch_only then
    return new;
  end if;

  for rarity_option in
    select *
    from (values
      ('common', 0.003::numeric),
      ('uncommon', 0.006::numeric),
      ('rare', 0.009::numeric),
      ('epic', 0.015::numeric),
      ('legendary', 0.03::numeric),
      ('mythical', 0.045::numeric),
      ('godly', 0.06::numeric)
    ) as rates(rarity, points_per_hour)
  loop
    if exists (
      select 1
      from public.pet_catalog as existing
      where existing.name = new.name
        and existing.image_key = new.image_key
        and existing.rarity = rarity_option.rarity
    ) then
      continue;
    end if;

    select coalesce(
      min(existing.price_points),
      new.price_points
    )
    into variant_price
    from public.pet_catalog as existing
    where existing.rarity = rarity_option.rarity
      and not existing.hatch_only;

    insert into public.pet_catalog
      (name, description, image_key, rarity, points_per_hour, price_points, stock, is_active, hatch_only)
    values
      (
        new.name,
        'Hatch-only pet variant.',
        new.image_key,
        rarity_option.rarity,
        rarity_option.points_per_hour,
        variant_price,
        0,
        false,
        true
      )
    on conflict (name, image_key, rarity) where hatch_only do nothing;
  end loop;

  return new;
end;
$$;

revoke all on function public.add_hatch_variants_for_pet()
  from public, anon, authenticated;
grant execute on function public.add_hatch_variants_for_pet() to service_role;

create trigger pet_catalog_hatch_variants_after_insert
after insert on public.pet_catalog
for each row
when (new.hatch_only = false)
execute function public.add_hatch_variants_for_pet();

create trigger pet_catalog_hatch_variants_after_update
after update of name, image_key on public.pet_catalog
for each row
when (new.hatch_only = false)
execute function public.add_hatch_variants_for_pet();
