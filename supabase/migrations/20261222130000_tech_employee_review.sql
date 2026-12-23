-- ---------------------------------------------------------------------------------
-- Tech Role Review: a Shoreline admin confirms each team member a client marks as
-- a tech employee (is_tech_employee), since that is what earns the company cashback.
--
-- - Whenever a team member becomes tech (added as tech, or edited from non-tech to
--   tech) their review is `pending`. A trigger sets this, so no write path can skip it.
-- - While pending, the invoice job doesn't accrue their cashback. It writes a
--   cashback_accrual_holds row per invoice instead. When an admin approves, those
--   held invoices are accrued for them (lib/cashback/held-accruals.ts) and each hold
--   row is removed once its accrual is written; a hold left behind is retried by the
--   daily invoice job.
-- - When an admin rejects, review_tech_employee() makes them non-tech, records the
--   optional reason and queues an email to the employer in tech_review_notifications,
--   all in one transaction. Their holds go with them: a non-tech hire earns nothing.
-- - Everyone who is tech today goes into review too, so their cashback is held from
--   the next invoice until an admin approves them.
--
-- is_tech_employee_approved (never set by anything before) now mirrors an approval.
-- ---------------------------------------------------------------------------------

BEGIN;

-- 1. The review, on the team member -----------------------------------------------

alter table public.team_members
  add column tech_review_status text check (tech_review_status in ('pending', 'approved', 'rejected')),
  add column tech_review_requested_at timestamptz,
  add column tech_reviewed_at timestamptz,
  add column tech_reviewed_by uuid,
  add column tech_reviewed_by_email text,
  add column tech_review_reason text check (tech_review_reason is null or length(tech_review_reason) between 1 and 1000);

comment on column public.team_members.tech_review_status is
  'Tech Role Review. pending: marked tech, waiting for an admin (cashback held). approved: an admin confirmed it. rejected: an admin made them non-tech. null: never marked tech.';
comment on column public.team_members.tech_review_requested_at is
  'When they last became tech and went into review.';
comment on column public.team_members.tech_review_reason is
  'The admin''s optional reason for a rejection, quoted in the email to the employer.';
comment on column public.team_members.is_tech_employee_approved is
  'true once an admin approved their Tech Role Review. Mirrors tech_review_status = ''approved''; read that instead.';

-- Everyone tech today goes into review (the decision for existing hires).
update public.team_members
set tech_review_status = 'pending',
    tech_review_requested_at = now(),
    is_tech_employee_approved = false
where is_tech_employee;

alter table public.team_members
  add constraint team_members_tech_review_matches check (
    case
      when is_tech_employee then tech_review_status in ('pending', 'approved')
      else tech_review_status is null or tech_review_status = 'rejected'
    end
  );

create index team_members_tech_review_pending_idx
  on public.team_members (tech_review_requested_at)
  where tech_review_status = 'pending';

-- 2. Held cashback ------------------------------------------------------------------

create table public.cashback_accrual_holds (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  company_id uuid not null references public.companies(id) on delete cascade,
  team_member_id uuid not null references public.team_members(id) on delete cascade,
  invoice_id uuid not null references public.salary_invoices(id) on delete cascade,
  constraint cashback_accrual_holds_invoice_member_key unique (invoice_id, team_member_id)
);

comment on table public.cashback_accrual_holds is
  'Invoices whose cashback was not accrued for a team member because their Tech Role Review was pending. Accrued and removed on approval; removed when they stop being tech.';

create index cashback_accrual_holds_member_idx on public.cashback_accrual_holds (team_member_id);

alter table public.cashback_accrual_holds enable row level security;
revoke all on public.cashback_accrual_holds from anon, authenticated;
grant select, insert, delete on public.cashback_accrual_holds to service_role;

-- 3. Keep the review in step with is_tech_employee ----------------------------------

create or replace function public.team_members_tech_review()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.is_tech_employee then
    -- Became tech: (re)enter review, whatever any earlier review said.
    if tg_op = 'INSERT' or not old.is_tech_employee then
      new.tech_review_status := 'pending';
      new.tech_review_requested_at := now();
      new.tech_reviewed_at := null;
      new.tech_reviewed_by := null;
      new.tech_reviewed_by_email := null;
      new.tech_review_reason := null;
      new.is_tech_employee_approved := false;
    end if;
  elsif tg_op = 'INSERT' then
    new.tech_review_status := null;
    new.tech_review_requested_at := null;
    new.is_tech_employee_approved := false;
  elsif old.is_tech_employee then
    -- Stopped being tech. A rejection (review_tech_employee) sets 'rejected' in the
    -- same update and keeps its record; any other edit clears the review.
    if not (new.tech_review_status = 'rejected' and old.tech_review_status = 'pending') then
      new.tech_review_status := null;
      new.tech_review_requested_at := null;
      new.tech_reviewed_at := null;
      new.tech_reviewed_by := null;
      new.tech_reviewed_by_email := null;
      new.tech_review_reason := null;
    end if;
    new.is_tech_employee_approved := false;
    -- A non-tech hire earns no cashback, so nothing held is owed.
    delete from public.cashback_accrual_holds where team_member_id = new.id;
  end if;
  return new;
end;
$$;

create trigger team_members_tech_review
  before insert or update of is_tech_employee on public.team_members
  for each row execute function public.team_members_tech_review();

-- 4. The employer email on a rejection ---------------------------------------------

create table public.tech_review_notifications (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id) on delete cascade,
  team_member_id uuid not null references public.team_members(id) on delete cascade,
  -- Snapshots at rejection, so a later change can't alter an unsent email.
  recipient_email text,
  employee_name text not null,
  company_name text not null,
  reason text,
  status text not null default 'pending' check (status in ('pending', 'processing', 'sent', 'failed')),
  attempts integer not null default 0,
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  sent_at timestamptz
);

comment on table public.tech_review_notifications is
  'Queue of emails telling an employer a team member''s tech role was not confirmed. Written by review_tech_employee(), sent inline and drained by the tech-review-notifications cron.';
comment on column public.tech_review_notifications.recipient_email is
  'The company''s billing_email, else contact_email, when it was rejected.';

create index tech_review_notifications_status_created_idx
  on public.tech_review_notifications (status, created_at);
create index tech_review_notifications_company_idx
  on public.tech_review_notifications (company_id);

alter table public.tech_review_notifications enable row level security;
revoke all on public.tech_review_notifications from anon, authenticated;
grant select, insert, update on public.tech_review_notifications to service_role;

-- 5. The admin's decision -----------------------------------------------------------

-- Approve or reject one pending review. A rejection makes them non-tech and
-- queues the employer email in the same transaction. Raises
-- 'tech_review_not_found' or 'tech_review_not_pending' for the app to read out.
create or replace function public.review_tech_employee(
  p_team_member_id uuid,
  p_company_id uuid,
  p_approve boolean,
  p_reason text,
  p_admin_id uuid,
  p_admin_email text
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_member public.team_members%rowtype;
  v_company public.companies%rowtype;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_notification_id uuid;
begin
  select * into v_member
  from public.team_members
  where id = p_team_member_id and company_id = p_company_id
  for update;
  if not found then
    raise exception 'tech_review_not_found' using errcode = 'P0002';
  end if;
  if v_member.tech_review_status is distinct from 'pending' then
    raise exception 'tech_review_not_pending' using errcode = 'P0001';
  end if;

  if p_approve then
    update public.team_members
    set tech_review_status = 'approved',
        tech_reviewed_at = now(),
        tech_reviewed_by = p_admin_id,
        tech_reviewed_by_email = p_admin_email,
        tech_review_reason = null,
        is_tech_employee_approved = true
    where id = p_team_member_id and company_id = p_company_id;
    return jsonb_build_object('status', 'approved', 'notification_id', null);
  end if;

  select * into v_company from public.companies where id = p_company_id;

  update public.team_members
  set is_tech_employee = false,
      tech_review_status = 'rejected',
      tech_reviewed_at = now(),
      tech_reviewed_by = p_admin_id,
      tech_reviewed_by_email = p_admin_email,
      tech_review_reason = v_reason
  where id = p_team_member_id and company_id = p_company_id;

  insert into public.tech_review_notifications (company_id, team_member_id, recipient_email, employee_name, company_name, reason)
  values (
    p_company_id,
    p_team_member_id,
    coalesce(nullif(btrim(v_company.billing_email), ''), nullif(btrim(v_company.contact_email), '')),
    coalesce(nullif(btrim(concat_ws(' ', v_member.first_name, v_member.last_name)), ''), v_member.email, 'Your team member'),
    coalesce(nullif(btrim(v_company.legal_name), ''), 'your company'),
    v_reason
  )
  returning id into v_notification_id;

  return jsonb_build_object('status', 'rejected', 'notification_id', v_notification_id);
end;
$$;

revoke all on function public.review_tech_employee(uuid, uuid, boolean, text, uuid, text) from public, anon, authenticated;
grant execute on function public.review_tech_employee(uuid, uuid, boolean, text, uuid, text) to service_role;

revoke all on function public.team_members_tech_review() from public, anon, authenticated;

notify pgrst, 'reload schema';

COMMIT;
