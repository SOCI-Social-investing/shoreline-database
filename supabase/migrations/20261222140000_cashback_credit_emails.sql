-- ---------------------------------------------------------------------------------
-- Cashback credit emails: when a credit is on a Company's Stripe balance, the
-- Company is emailed the exact amount (USD on the balance, the CAD it came from,
-- and the rate).
--
-- The admin chooses per credit (cashback_credits.email_company). When a credit
-- with it set becomes `applied` (from Stripe, or recorded off-app), a trigger
-- queues the email in cashback_credit_notifications in the same transaction, so
-- an applied credit is never committed without its email queued. The app sends
-- it at once; the cashback-credit-notifications cron retries what that didn't.
--
-- forex_rate is now whatever rate the admin chose for the credit (prefilled with
-- the Company's rate), not necessarily the Company's rate.
-- ---------------------------------------------------------------------------------

BEGIN;

alter table public.cashback_credits
  add column email_company boolean not null default false;

comment on column public.cashback_credits.email_company is
  'Email the Company the amount once the credit is applied. Chosen by the admin per credit.';
comment on column public.cashback_credits.forex_rate is
  'USD per CAD the admin used for the credit (prefilled with the Company''s rate). amount_usd = amount_cad * forex_rate.';

create table public.cashback_credit_notifications (
  id uuid primary key default gen_random_uuid(),
  cashback_credit_id uuid not null unique references public.cashback_credits(id) on delete cascade,
  company_id uuid not null references public.companies(id) on delete cascade,
  -- Snapshots when the credit was applied, so a later change can't alter an unsent email.
  recipient_email text,
  company_name text not null,
  cashback_year integer not null,
  amount_cad numeric(12, 2) not null,
  forex_rate numeric not null,
  amount_usd numeric(12, 2) not null,
  stripe_account text not null check (stripe_account in ('cc', 'ach')),
  status text not null default 'pending' check (status in ('pending', 'processing', 'sent', 'failed')),
  attempts integer not null default 0,
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  sent_at timestamptz
);

comment on table public.cashback_credit_notifications is
  'Queue of emails telling a Company the cashback credited to its Stripe balance. Written by the cashback_credits_queue_email trigger, sent inline and drained by the cashback-credit-notifications cron.';
comment on column public.cashback_credit_notifications.recipient_email is
  'The company''s billing_email, else contact_email, when the credit was applied.';

create index cashback_credit_notifications_status_created_idx
  on public.cashback_credit_notifications (status, created_at);
create index cashback_credit_notifications_company_idx
  on public.cashback_credit_notifications (company_id);

alter table public.cashback_credit_notifications enable row level security;
revoke all on public.cashback_credit_notifications from anon, authenticated;
grant select, insert, update on public.cashback_credit_notifications to service_role;

create or replace function public.cashback_credits_queue_email()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_company public.companies%rowtype;
begin
  if new.status <> 'applied' or not new.email_company then
    return new;
  end if;
  if tg_op = 'UPDATE' and old.status = 'applied' then
    return new;
  end if;

  select * into v_company from public.companies where id = new.company_id;

  insert into public.cashback_credit_notifications (
    cashback_credit_id, company_id, recipient_email, company_name,
    cashback_year, amount_cad, forex_rate, amount_usd, stripe_account
  )
  values (
    new.id,
    new.company_id,
    coalesce(nullif(btrim(v_company.billing_email), ''), nullif(btrim(v_company.contact_email), '')),
    coalesce(nullif(btrim(v_company.legal_name), ''), 'your company'),
    new.cashback_year,
    new.amount_cad,
    new.forex_rate,
    new.amount_usd,
    new.stripe_account
  )
  on conflict (cashback_credit_id) do nothing;

  return new;
end;
$$;

create trigger cashback_credits_queue_email
  after insert or update of status on public.cashback_credits
  for each row execute function public.cashback_credits_queue_email();

revoke all on function public.cashback_credits_queue_email() from public, anon, authenticated;

COMMIT;
