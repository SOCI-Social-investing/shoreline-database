-- ---------------------------------------------------------------------------------
-- Keep Connected Apps (AI assistants) out of the database.
--
-- A Client can connect an assistant such as Claude to Shoreline. Supabase's OAuth
-- server gives it a token for that person with role `authenticated`, the same as
-- a normal sign-in, plus a `client_id` claim. Its scopes don't limit the Data API,
-- so without this the assistant could use every grant and policy the person has.
-- It is meant to reach shoreline-nextjs's /api/mcp and nothing else
-- (shoreline-nextjs/docs/adr/0004).
--
-- 1. Data API: PostgREST runs refuse_connected_apps() before every request and
--    answers 403 to any token with a `client_id`. This covers tables, views and
--    functions, including ones added later.
-- 2. Storage and Realtime don't go through PostgREST, so row level security gets
--    a RESTRICTIVE policy too: storage.objects, and every public table that has
--    policies today.
--
-- Normal sign-ins, signed-out requests and the service role have no `client_id`,
-- so nothing changes for them.
--
-- Apply this BEFORE turning on the OAuth server (Authentication > OAuth Server).
-- ---------------------------------------------------------------------------------

BEGIN;

-- True when the request's token belongs to a Connected App.
CREATE OR REPLACE FUNCTION public.is_connected_app() RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'client_id', '') <> ''
$$;

CREATE OR REPLACE FUNCTION public.refuse_connected_apps() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF public.is_connected_app() THEN
    RAISE EXCEPTION 'Connected apps can only use Shoreline through its MCP server'
      USING ERRCODE = '42501';
  END IF;
END;
$$;

-- PostgREST calls these as whichever role the request has, so all three need them.
GRANT EXECUTE ON FUNCTION public.is_connected_app() TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.refuse_connected_apps() TO anon, authenticated, service_role;

-- Never replace a pre-request function someone else has set up.
DO $$
DECLARE
  existing text;
BEGIN
  SELECT split_part(setting, '=', 2) INTO existing
  FROM pg_db_role_setting s
  JOIN pg_roles r ON r.oid = s.setrole
  CROSS JOIN LATERAL unnest(s.setconfig) AS setting
  WHERE r.rolname = 'authenticator' AND setting LIKE 'pgrst.db_pre_request=%'
  LIMIT 1;

  IF coalesce(existing, '') NOT IN ('', 'public.refuse_connected_apps') THEN
    RAISE EXCEPTION 'authenticator already has a pre-request function (%); call refuse_connected_apps() from it instead', existing;
  END IF;
END $$;

ALTER ROLE authenticator SET pgrst.db_pre_request = 'public.refuse_connected_apps';

DO $$
DECLARE
  t record;
BEGIN
  FOR t IN
    SELECT DISTINCT schemaname, tablename
    FROM pg_policies
    WHERE schemaname = 'public' OR (schemaname = 'storage' AND tablename = 'objects')
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS "No connected apps" ON %I.%I', t.schemaname, t.tablename);
    EXECUTE format(
      'CREATE POLICY "No connected apps" ON %I.%I AS RESTRICTIVE FOR ALL TO authenticated '
      'USING (NOT (SELECT public.is_connected_app())) WITH CHECK (NOT (SELECT public.is_connected_app()))',
      t.schemaname, t.tablename
    );
  END LOOP;
END $$;

NOTIFY pgrst, 'reload config';
NOTIFY pgrst, 'reload schema';

COMMIT;

-- ---------------------------------------------------------------------------------
-- ROLLBACK (run manually if needed). Turn off the OAuth server first, or connected
-- apps get direct access.
--
--   BEGIN;
--   ALTER ROLE authenticator RESET pgrst.db_pre_request;
--   -- then, for each table listed by:
--   --   SELECT schemaname, tablename FROM pg_policies WHERE policyname = 'No connected apps';
--   -- DROP POLICY "No connected apps" ON <schema>.<table>;
--   NOTIFY pgrst, 'reload config';
--   COMMIT;
-- ---------------------------------------------------------------------------------
