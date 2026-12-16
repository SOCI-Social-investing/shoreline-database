-- ---------------------------------------------------------------------------------
-- Reissuing a signature request: an admin replaces a Company's unsigned EOR
-- service agreement with a new one made from the current template.
--
-- The old row is kept, marked replaced and status = 'canceled', and points at the
-- new row. A Company's current agreement is the one with replaced_at IS NULL.
--
-- Canceling in Dropbox Sign is asynchronous and can fail, so cancel_status tracks
-- it and the signature-request-cancellations cron retries until it is confirmed.
--
-- reissue_claimed_at is a short lock taken before the new document is sent, so two
-- admins clicking at once can't send the client two agreements.
-- ---------------------------------------------------------------------------------

BEGIN;

alter table public.signature_requests
  add column replaced_at timestamptz,
  add column replaced_by_id uuid
    references public.signature_requests (id) on delete set null,
  add column replaced_by_admin uuid,
  add column reissue_claimed_at timestamptz,
  add column cancel_status text
    check (cancel_status in ('pending', 'canceled', 'failed')),
  add column cancel_attempts integer not null default 0,
  add column cancel_last_error text;

create index signature_requests_replaced_by_id_idx
  on public.signature_requests (replaced_by_id)
  where replaced_by_id is not null;

create index signature_requests_cancel_pending_idx
  on public.signature_requests (replaced_at)
  where cancel_status = 'pending';

comment on column public.signature_requests.replaced_at is
  'When an admin reissued this request. NULL = current. Replaced rows are never shown to the client.';
comment on column public.signature_requests.replaced_by_admin is
  'auth.users id of the admin who reissued this request.';
comment on column public.signature_requests.cancel_status is
  'Cancellation of a replaced request in Dropbox Sign: pending (retried by cron), canceled (confirmed), failed (needs a person). NULL = never replaced.';

-- Insert the new request and retire the old one in one transaction, so the
-- Company never has zero or two current agreements.
create function public.replace_signature_request(
  p_old_id uuid,
  p_company_id uuid,
  p_admin_id uuid,
  p_signature_request_id text,
  p_template_id text,
  p_title text,
  p_type text,
  p_status text
) returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_old public.signature_requests%rowtype;
  v_new_id uuid;
begin
  select * into v_old
    from public.signature_requests
   where id = p_old_id and company_id = p_company_id
     for update;

  if not found then
    raise exception 'signature request % not found for company %', p_old_id, p_company_id;
  end if;
  if v_old.replaced_at is not null then
    raise exception 'signature request % was already replaced', p_old_id;
  end if;
  if v_old.status = 'signed' then
    raise exception 'signature request % is already signed', p_old_id;
  end if;

  insert into public.signature_requests
    (file_id, signature_request_id, template_id, title, type, status, company_id, employee_id)
  values
    (p_signature_request_id, p_signature_request_id, p_template_id, p_title, p_type,
     p_status, p_company_id, v_old.employee_id)
  returning id into v_new_id;

  update public.signature_requests
     set status = 'canceled',
         replaced_at = now(),
         replaced_by_id = v_new_id,
         replaced_by_admin = p_admin_id,
         cancel_status = 'pending',
         reissue_claimed_at = null
   where id = p_old_id;

  return v_new_id;
end;
$$;

revoke all on function public.replace_signature_request(uuid, uuid, uuid, text, text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.replace_signature_request(uuid, uuid, uuid, text, text, text, text, text)
  to service_role;

COMMIT;

-- Refresh PostgREST so the new columns and function are visible immediately.
NOTIFY pgrst, 'reload schema';
