alter table public.pet_catalog
  drop constraint if exists pet_catalog_image_key_check;

alter table public.pet_catalog
  add constraint pet_catalog_image_key_check
  check (image_key in ('cat', 'puppy', 'bunny', 'fox', 'bear', 'dragon'));
