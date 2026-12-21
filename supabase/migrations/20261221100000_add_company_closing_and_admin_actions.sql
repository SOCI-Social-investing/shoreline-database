-- ---------------------------------------------------------------------------------
-- Closing a Company, and a record of what admins do to a Company's account.
--
-- An admin closes a Company when it leaves Shoreline. Nothing is deleted: payroll
-- and tax records must be kept. Closing gives everyone still employed a last day
-- (closed_last_day), schedules every live Stripe subscription to end that day,
-- and locks the Client's login (a Supabase ban). Invoices already issued are
-- still collected. Reopening clears closed_at and the rest; it does not bring
-- people back.
--
-- admin_actions records each admin action on a Company's account that leaves no
-- other trace: a sign-in link made for its Client, closing and reopening it. The
-- server writes it with the service role; nobody else can read it.
-- ---------------------------------------------------------------------------------

BEGIN;

alter table public.companies
  add column closed_at timestamptz,
  add column closed_last_day date,
  add column closed_reason text,
  add column closed_by_admin uuid,
  add column closed_by_email text;

-- Closed exactly when it has a last day: neither can be set alone.
alter table public.companies
  add constraint companies_closed_consistent
  check ((closed_at is null) = (closed_last_day is null));

comment on column public.companies.closed_at is
  'When an admin closed this Company. Null while it is a client.';
comment on column public.companies.closed_last_day is
  'The last day of everyone it still employed when it was closed, and the day its Stripe subscriptions end.';
comment on column public.companies.closed_reason is
  'Why it was closed, as the admin wrote it.';
comment on column public.companies.closed_by_admin is
  'auth.users id of the admin who closed it.';
comment on column public.companies.closed_by_email is
  'Email of that admin, kept so the record still reads after the account is gone.';

create table public.admin_actions (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  admin_user_id uuid not null,
  admin_email text not null,
  action text not null check (action in ('sign_in_link', 'close_company', 'reopen_company')),
  company_id uuid references public.companies(id) on delete set null,
  details jsonb not null default '{}'::jsonb
);

comment on table public.admin_actions is
  'What admins did to a Company''s account: sign-in links made for its Client, closing and reopening it.';

create index admin_actions_company_id_idx on public.admin_actions (company_id, created_at desc);

alter table public.admin_actions enable row level security;
revoke all on public.admin_actions from anon, authenticated;
grant select, insert on public.admin_actions to service_role;

COMMIT;
