-- ---------------------------------------------------------------------------------
-- Reconciling a payout: an admin checks a payout against the bank deposit and the
-- invoices it settled, then marks it reconciled (status 'reconciled', already
-- allowed by the payouts CHECK but never written until now).
--
-- reconciled_at / reconciled_by_* record who did it and when. A mistake can be
-- undone, which puts the payout back to 'pending' and clears all three.
--
-- The payout backfill (lib/backfill/payouts.ts) only fills NULL columns on rows it
-- already has, so re-running it never resets a reconciled payout.
--
-- Payouts are account-level (company_id was dropped in 20260721000002), so these
-- writes have no company to filter by.
-- ---------------------------------------------------------------------------------

BEGIN;

alter table public.payouts
  add column reconciled_at timestamptz,
  add column reconciled_by_admin uuid,
  add column reconciled_by_email text;

-- Reconciled exactly when it has a reconciliation time: neither can be set alone.
alter table public.payouts
  add constraint payouts_reconciled_consistent
  check ((status = 'reconciled') = (reconciled_at is not null));

comment on column public.payouts.reconciled_at is
  'When an admin marked this payout reconciled. Set exactly when status = ''reconciled''.';
comment on column public.payouts.reconciled_by_admin is
  'auth.users id of the admin who reconciled it.';
comment on column public.payouts.reconciled_by_email is
  'Email of that admin, kept so the record still reads after the account is gone.';
comment on table public.payouts is
  'Payment-provider payout settlements (Stripe today). One payout groups many '
  'invoices, linked via salary_invoices.payout_id / subscription_invoices.payout_id. '
  'Stores the payout amount, its own fee, and CAD->USD rate on the payout date. '
  'Admins mark a payout reconciled once it matches the bank deposit.';

COMMIT;
