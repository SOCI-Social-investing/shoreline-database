-- ---------------------------------------------------------------------------------
-- Cashback credits made off-app: Finance put the cashback on the Company's Stripe
-- balance themselves, in Stripe, and an admin records it here so it stops counting
-- as outstanding. Nothing is sent to Stripe for these.
--
-- An off-app credit is written `applied` straight away. It has no
-- stripe_balance_transaction_id of ours (Stripe's id for Finance's credit, if the
-- admin has it, goes in off_app_reference with any other note).
-- ---------------------------------------------------------------------------------

BEGIN;

alter table public.cashback_credits
  add column off_app boolean not null default false,
  add column off_app_reference text check (off_app_reference is null or length(off_app_reference) between 1 and 500);

comment on column public.cashback_credits.off_app is
  'true: Finance credited it in Stripe directly and an admin only recorded it here. The app made no Stripe call for it.';
comment on column public.cashback_credits.off_app_reference is
  'For an off-app credit, what the admin noted about it, such as the Stripe balance transaction id Finance made.';

alter table public.cashback_credits
  drop constraint cashback_credits_applied_has_stripe_id;

-- A credit the app sends to Stripe is applied exactly when it has Stripe's id. One
-- recorded off-app is applied from the start and never has an id of ours.
alter table public.cashback_credits
  add constraint cashback_credits_applied_has_stripe_id check (
    case
      when off_app then status = 'applied' and applied_at is not null and stripe_balance_transaction_id is null
      else (status = 'applied') = (stripe_balance_transaction_id is not null and applied_at is not null)
    end
  ),
  add constraint cashback_credits_reference_off_app_only check (off_app or off_app_reference is null);

notify pgrst, 'reload schema';

COMMIT;
