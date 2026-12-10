-- ---------------------------------------------------------------------------------
-- Top-up variants: an add-on can come in more than one version, each billed at
-- its own Stripe price. First use: Benefits is sold as 'Premium' and 'Platinum',
-- replacing the single flat "Benefits" add-on.
--
-- topup_variants is the catalogue: one row per (add-on, variant, Stripe price).
-- topups.variant_id says which one an enrollment bills. A new add-on with
-- variants is new ROWS here, never a new column.
--
-- Price changes: insert a new row with the same name and the new price, and set
-- is_active = false on the old one. Existing enrollments keep pointing at the
-- old row (still the same variant name); new enrollments use the active row.
-- At most one active row per (add-on, name).
--
-- The composite FK (variant_id, type) -> (id, topup_type) makes the database
-- reject a variant from a different add-on (e.g. a Benefits variant on a Group
-- Investment Plan top-up). It is only checked when variant_id is set (MATCH
-- SIMPLE), so add-ons without variants and legacy flat-price Benefits
-- enrollments keep variant_id NULL.
--
-- The backend is the only writer of topups.variant_id: the subscription webhook
-- resolves it from the subscription's Stripe price on create and every update.
--
-- Rows are per environment (staging and production have separate Stripe
-- accounts), so they are NOT seeded here. Insert them by hand per environment:
--   insert into public.topup_variants (topup_type, name, stripe_price_id, sort_order)
--   values ('Benefits', 'Premium',  'price_…', 1),
--          ('Benefits', 'Platinum', 'price_…', 2);
--
-- Backend-only like every table since 20261006000000: RLS on, no policies, no
-- anon/authenticated grants, explicit service_role grants.
-- ---------------------------------------------------------------------------------

BEGIN;

create table public.topup_variants (
  id uuid primary key default gen_random_uuid(),
  topup_type public.topup_type_enum not null,
  name text not null check (btrim(name) <> ''),
  stripe_price_id text not null unique,
  -- Offered to new enrollments. Inactive rows still identify the variant of
  -- subscriptions already billing on that price.
  is_active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- Target of the composite FK from topups.
  constraint topup_variants_id_type_key unique (id, topup_type)
);

create unique index topup_variants_one_active_per_name
  on public.topup_variants (topup_type, name)
  where is_active;

comment on table public.topup_variants is
  'Catalogue of add-on variants (e.g. Benefits Premium/Platinum), one row per Stripe price. Rows are per environment and inserted by hand.';

alter table public.topups
  add column variant_id uuid;

alter table public.topups
  add constraint topups_variant_fkey
    foreign key (variant_id, type)
    references public.topup_variants (id, topup_type)
    on delete restrict;

create index topups_variant_id_idx on public.topups (variant_id);

comment on column public.topups.variant_id is
  'Which variant of the add-on this top-up bills, resolved from its Stripe price. NULL when the add-on has no variants or the price is not in topup_variants (legacy flat-price Benefits).';

alter table public.topup_variants enable row level security;
revoke all on public.topup_variants from anon, authenticated;
grant select, insert, update, delete on public.topup_variants to service_role;

COMMIT;
