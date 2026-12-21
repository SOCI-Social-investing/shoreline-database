-- ---------------------------------------------------------------------------------
-- Cashback credits: a Company's cashback put on its Stripe customer balance instead
-- of being paid out.
--
-- An admin credits one year's outstanding cashback (accrued, less what was paid
-- out or credited already). It goes on the Stripe customer the Company's salary
-- invoices are charged to: the ACH account's customer when use_ach, else the card
-- account's. Stripe takes it off that customer's next invoices on its own, so on
-- the card account it also reduces plan and top-up invoices.
--
-- A credit is written `pending` before Stripe is called and moves to `applied`
-- (with Stripe's balance transaction id) or `failed`. A `pending` row means
-- Stripe's answer was never recorded: it still counts against the outstanding
-- amount, so nothing is credited twice, and retrying it reuses the same Stripe
-- idempotency key. One credit per Company can be in flight at a time.
--
-- salary_invoices.credit_applied is the part of an invoice Stripe paid from the
-- customer balance (cashback credit or any other). `amount` stays the invoice's
-- full total, so amount_cad and forex_gain_loss keep meaning the same thing; what
-- was charged is amount - credit_applied.
-- ---------------------------------------------------------------------------------

BEGIN;

create table public.cashback_credits (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  company_id uuid not null references public.companies(id) on delete restrict,
  cashback_year integer not null check (cashback_year between 2000 and 2100),
  amount_cad numeric(12, 2) not null check (amount_cad > 0),
  forex_rate numeric not null check (forex_rate > 0),
  amount_usd numeric(12, 2) not null check (amount_usd > 0),
  stripe_account text not null check (stripe_account in ('cc', 'ach')),
  stripe_customer_id text not null,
  status text not null default 'pending' check (status in ('pending', 'applied', 'failed')),
  stripe_balance_transaction_id text unique,
  error text,
  applied_at timestamptz,
  created_by uuid not null,
  created_by_email text not null,
  constraint cashback_credits_applied_has_stripe_id
    check ((status = 'applied') = (stripe_balance_transaction_id is not null and applied_at is not null))
);

comment on table public.cashback_credits is
  'Cashback an admin put on a Company''s Stripe customer balance instead of paying it out. One row per credit.';
comment on column public.cashback_credits.cashback_year is
  'The accrual year whose outstanding cashback this credit pays, as cashback_payouts.payout_year does.';
comment on column public.cashback_credits.forex_rate is
  'USD per CAD (the Company''s rate, as its invoices use) when the credit was made. amount_usd = amount_cad * forex_rate.';
comment on column public.cashback_credits.stripe_account is
  'Which Stripe account the balance is on: ach (use_ach) or cc. The credit stays there if the Company changes how it pays.';
comment on column public.cashback_credits.status is
  'pending: written, Stripe''s answer not recorded yet (counts as credited). applied: on the Stripe balance. failed: Stripe refused it (counts as nothing).';

create index cashback_credits_company_idx on public.cashback_credits (company_id, cashback_year);

-- One credit in flight per Company: two clicks can't both pass the outstanding check.
create unique index cashback_credits_one_pending_idx
  on public.cashback_credits (company_id) where status = 'pending';

alter table public.cashback_credits enable row level security;
revoke all on public.cashback_credits from anon, authenticated;
grant select, insert, update on public.cashback_credits to service_role;

alter table public.salary_invoices
  add column credit_applied numeric(12, 2) not null default 0 check (credit_applied >= 0);

comment on column public.salary_invoices.credit_applied is
  'USD Stripe took from the customer balance (e.g. a cashback credit) to pay this invoice. Charged = amount - credit_applied.';

-- The deprecated `invoices` view is SELECT * over salary_invoices, frozen at
-- creation, so it is rebuilt to expose the new column (as 20260730000000 did).
drop view if exists public.invoices;

create view public.invoices
  with (security_invoker = true)
  as select * from public.salary_invoices;

comment on view public.invoices is
  'DEPRECATED compatibility shim for the renamed salary_invoices table. '
  'shoreline-nextjs / shoreline-vite still query this name. '
  'Drop this view once those call sites are migrated to salary_invoices.';

grant select, insert, update, delete on public.invoices
  to anon, authenticated, service_role;

notify pgrst, 'reload schema';

COMMIT;
