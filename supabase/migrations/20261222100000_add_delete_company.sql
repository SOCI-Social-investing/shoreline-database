-- ---------------------------------------------------------------------------------
-- Deleting a closed Company, with all its data and its Client's login.
--
-- An admin can delete a Company once it is closed, so its email can register again.
-- Everything goes: the Company, its Team Members, invoices, payroll and contribution
-- records, contracts, documents, cashback, and the Client's auth user. The server
-- deletes its files and Stripe customers first (lib/admin/delete-company.ts), then
-- calls delete_company(), which removes the rows in one transaction: all of it or
-- none of it.
--
-- Most of it goes by ON DELETE CASCADE from companies (and auth.users). Three
-- foreign keys would refuse, so they are cleared first:
--   one_time_payments.recurring_payment_id  (no action)
--   team_member_leaves.team_member_id       (no action)
--   cashback_credits.company_id             (restrict)
--
-- admin_actions keeps the record of the deletion: its company_id becomes null, and
-- its details say what was deleted.
-- ---------------------------------------------------------------------------------

BEGIN;

alter table public.admin_actions drop constraint admin_actions_action_check;
alter table public.admin_actions add constraint admin_actions_action_check
  check (action in ('sign_in_link', 'close_company', 'reopen_company', 'delete_company'));

create or replace function public.delete_company(p_company_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_company public.companies%rowtype;
begin
  select * into v_company from public.companies where id = p_company_id for update;
  if not found then
    raise exception 'company % not found', p_company_id using errcode = 'P0002';
  end if;
  if v_company.closed_at is null then
    raise exception 'company % is not closed', p_company_id using errcode = 'P0001';
  end if;
  if v_company.user_id is not null then
    if exists (select 1 from public.admins where user_id = v_company.user_id) then
      raise exception 'the login of company % belongs to an admin', p_company_id using errcode = 'P0001';
    end if;
    if exists (select 1 from public.companies where user_id = v_company.user_id and id <> p_company_id) then
      raise exception 'the login of company % also has another company', p_company_id using errcode = 'P0001';
    end if;
  end if;

  delete from public.one_time_payments
    where team_member_id in (select id from public.team_members where company_id = p_company_id);
  delete from public.team_member_leaves
    where team_member_id in (select id from public.team_members where company_id = p_company_id);
  delete from public.cashback_credits where company_id = p_company_id;

  delete from public.companies where id = p_company_id;
  if v_company.user_id is not null then
    delete from auth.users where id = v_company.user_id;
  end if;

  return jsonb_build_object('company_id', p_company_id, 'user_id', v_company.user_id);
end;
$$;

comment on function public.delete_company(uuid) is
  'Deletes a closed Company, everything under it and its Client''s login, in one transaction. Called by the admin portal after its files and Stripe customers are gone.';

revoke all on function public.delete_company(uuid) from public, anon, authenticated;
grant execute on function public.delete_company(uuid) to service_role;

COMMIT;
