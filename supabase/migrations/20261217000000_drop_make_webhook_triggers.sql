-- ---------------------------------------------------------------------------------
-- Drop the legacy Make.com webhook triggers
--
-- Four database webhooks POST to one Make.com scenario. Each sends the WHOLE row:
--
--   auth.users         insert           "User Notifications" (production only)
--                                       email, encrypted_password, auth tokens
--   team_members       insert, update   "Team Members Updates"
--                                       social_insurance_number, birth_date, salary
--   rrsp_plans         insert           "RRSP Configuration Changes"
--   one_time_payments  insert           "One Time Payments Notification"
--
-- None of that should leave the database. The backend now sends its own Slack
-- messages for these events, carrying only what each message shows
-- (shoreline-nextjs/docs/slack-notifications).
--
-- Triggers are found by what they call, not by name: names differ between
-- environments (staging uses underscores). Webhooks to anywhere else are left
-- alone. Where there are none, nothing happens.
--
-- BEFORE MERGING TO MAIN (which applies this to production): confirm with the
-- owner of the Make.com account that nothing else relies on the scenario.
-- ---------------------------------------------------------------------------------

BEGIN;

-- Dropping a trigger locks its table. Give up rather than queue sign-ins behind it.
SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
  r record;
  remaining int;
BEGIN
  FOR r IN
    SELECT n.nspname, c.relname, t.tgname
    FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE NOT t.tgisinternal
      AND pg_get_triggerdef(t.oid) ILIKE '%supabase_functions.http_request(%make.com/%'
  LOOP
    EXECUTE format('DROP TRIGGER %I ON %I.%I', r.tgname, r.nspname, r.relname);
    RAISE NOTICE 'Dropped Make.com webhook trigger % on %.%', r.tgname, r.nspname, r.relname;
  END LOOP;

  SELECT count(*) INTO remaining
  FROM pg_trigger t
  WHERE NOT t.tgisinternal
    AND pg_get_triggerdef(t.oid) ILIKE '%supabase_functions.http_request(%make.com/%';

  IF remaining > 0 THEN
    RAISE EXCEPTION '% Make.com webhook trigger(s) still present', remaining;
  END IF;
END $$;

COMMIT;

-- ---------------------------------------------------------------------------------
-- ROLLBACK (run manually if needed — Supabase migrations are forward-only).
-- Recreating these sends full rows, including password hashes and SINs, to
-- Make.com again. The webhook URL is in 20251227005554_remote_schema.sql.
--
--   CREATE TRIGGER "One Time Payments Notification"
--     AFTER INSERT ON public.one_time_payments FOR EACH ROW
--     WHEN (NEW.recurring_payment_id IS NULL)
--     EXECUTE FUNCTION supabase_functions.http_request(
--       '<webhook url>', 'POST', '{"Content-type":"application/json"}', '{}', '5000');
--
--   The other three are the same without the WHEN clause:
--     "RRSP Configuration Changes"  AFTER INSERT           ON public.rrsp_plans
--     "Team Members Updates"        AFTER INSERT OR UPDATE ON public.team_members
--     "User Notifications"          AFTER INSERT           ON auth.users
-- ---------------------------------------------------------------------------------
