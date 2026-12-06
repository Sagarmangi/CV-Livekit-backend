-- ROLLBACK for 0028_revoke_anon_table_access.sql. PREPARED, NOT APPLIED.
--
-- This re-opens the exposure 0028 closed: anyone with SUPABASE_ANON_KEY can
-- read these tables again. Use it only if 0028 turns out to break something
-- that can't be fixed forward quickly, and plan to re-apply 0028 afterwards.
--
-- It restores the state 0002_grants.sql documented (SELECT for anon and
-- authenticated), plus agent_tools, which got the same grant from 0002's default
-- privileges. It does not try to restore any wider grant Supabase may have
-- added; nothing in the code ever depended on one.
--
-- Lives outside supabase/migrations on purpose, so neither the migrator nor CI
-- ever runs it. Two ways to apply it:
--
--   by hand:   psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -1 -f supabase/rollback/0028_restore_anon_select.sql
--   by deploy: copy it to supabase/migrations/0029_restore_anon_select.sql and
--              ship it like any migration (then it's tracked in schema_migrations).
--
-- Only grants, so running it twice is harmless.

grant usage on schema public to anon, authenticated;

grant select on
  agents, departments, knowledge_base, tools, call_logs, agent_tools
to anon, authenticated;

alter default privileges in schema public
  grant select on tables to anon, authenticated;

-- 0028 also took Postgres's built-in default EXECUTE-to-PUBLIC off new
-- functions this role creates (in every schema). Restore it, so a function
-- added after this rollback behaves as one did before 0028.
alter default privileges grant execute on functions to public;
