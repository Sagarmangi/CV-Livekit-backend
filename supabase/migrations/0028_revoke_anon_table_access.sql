-- Close the anon-key data exposure that 0002_grants.sql opened.
--
-- NOTE FOR LATER MIGRATIONS: after this file, functions created by the role
-- that runs migrations (postgres), in ANY schema, are closed to public, anon and
-- authenticated. If a client role must call one, GRANT EXECUTE on it
-- explicitly. service_role gets EXECUTE on them by default.
--
-- 0002 granted `select` on agents, departments, knowledge_base, tools and
-- call_logs to anon and authenticated with RLS off, and set default privileges
-- that did the same for every table created afterwards (agent_tools,
-- schema_migrations, ...). Supabase Cloud adds its own default privileges on
-- top, typically ALL rather than only SELECT. Net effect: anyone holding
-- SUPABASE_ANON_KEY -- which Supabase treats as a public key -- could read
-- prompts, webhook URLs, widget keys, caller numbers and transcripts through
-- /rest/v1 and /graphql/v1.
--
-- Nothing needs those grants. Every table access in the worker and the
-- dashboard (including the public widget routes) uses the service-role key;
-- the anon key is only ever used for Supabase Auth (/auth/v1), which table
-- grants don't affect. `authenticated` is revoked too: no code reads a table
-- as the signed-in user.
--
-- Left as they are, deliberately:
--   * USAGE on schema public, so PostgREST still reaches Postgres and answers
--     401 + 42501 ("permission denied for table"), which is what the VPS
--     keep-alive treats as "alive".
--   * service_role's grants, and RLS (platform_secrets keeps its RLS-on,
--     no-policy posture).
--   * EXECUTE on the two existing functions, generate_widget_key() and
--     set_updated_at(): SECURITY INVOKER, they read no tables, and
--     generate_widget_key() is agents.widget_key's column default, which is
--     evaluated as the inserting role.
--
-- Only revokes (plus service_role grants it already effectively had), so running
-- it again changes nothing. It ends with a guard that aborts -- rolling back the
-- whole file -- if anon or authenticated can still reach anything, e.g. through
-- a grant made by a different grantor that a REVOKE from this role silently
-- leaves in place. deploy-backend.sh then stops before the worker restart, with
-- the database exactly as it was.

-- 1. Existing tables and sequences.
revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;

-- 2. Default privileges of the role running this (the migrator's).
--    Tables and sequences: 0002's per-schema defaults.
alter default privileges in schema public revoke all on tables    from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
--    Functions: PUBLIC's EXECUTE comes from Postgres's built-in *global*
--    default, which a per-schema ALTER DEFAULT PRIVILEGES can only add to, never
--    take from -- so this one is global (no IN SCHEMA): it covers functions this
--    role creates in any schema. See the note at the top.
alter default privileges revoke execute on functions from public, anon, authenticated;
alter default privileges grant  execute on functions to service_role;

-- 3. Every other default-privilege entry that hands tables, sequences or
--    functions to anon/authenticated (or functions to PUBLIC) -- Supabase
--    provisions some `for role postgres` in schema public, and possibly global
--    ones. Revoked wherever this role may act for the owner; reported otherwise
--    (a role we can't act for, e.g. supabase_admin, only affects objects that
--    role itself creates, and migrations never run as it).
do $$
declare
  r record;
  scope text;
begin
  for r in
    select distinct
      d.defaclrole::regrole::text as owner,
      d.defaclrole                as owner_oid,
      d.defaclnamespace           as nsp,
      d.defaclobjtype             as objtype
    from pg_default_acl d
    cross join lateral aclexplode(d.defaclacl) a
    where d.defaclobjtype in ('r', 'S', 'f')
      and (d.defaclnamespace = 0 or d.defaclnamespace = 'public'::regnamespace)
      and (
        a.grantee in (select oid from pg_roles where rolname in ('anon', 'authenticated'))
        or (d.defaclobjtype = 'f' and a.grantee = 0)  -- 0 = PUBLIC
      )
  loop
    scope := case when r.nsp = 0 then '' else 'in schema public' end;

    if not pg_has_role(current_user, r.owner_oid, 'MEMBER') then
      raise warning '0028: cannot change default privileges owned by role % (not a member); they apply only to objects that role creates',
        r.owner;
      continue;
    end if;

    if r.objtype = 'f' then
      -- PUBLIC can only be revoked from a global entry (see step 2).
      execute format(
        'alter default privileges for role %s %s revoke execute on functions from %s',
        r.owner, scope,
        case when r.nsp = 0 then 'public, anon, authenticated' else 'anon, authenticated' end);
      execute format(
        'alter default privileges for role %s %s grant execute on functions to service_role',
        r.owner, scope);
    else
      execute format(
        'alter default privileges for role %s %s revoke all on %s from anon, authenticated',
        r.owner, scope, case r.objtype when 'r' then 'tables' else 'sequences' end);
    end if;

    raise notice '0028: revoked default % privileges for role % (%)',
      case r.objtype when 'r' then 'table' when 'S' then 'sequence' else 'function' end,
      r.owner, case when r.nsp = 0 then 'all schemas' else 'schema public' end;
  end loop;
end
$$;

-- 4. Existing SECURITY DEFINER functions run with their owner's privileges, so
--    one that reads a table would hand anon that table's data no matter what the
--    table grants say. The repo defines none; this covers any made by hand.
--    EXECUTE reaches anon through PUBLIC, so PUBLIC is revoked too, and
--    service_role keeps it explicitly. Extension-owned functions are left to
--    their extension. (SECURITY INVOKER functions -- the two this repo defines --
--    can't read anything anon couldn't, so they are left alone.)
do $$
declare
  f record;
begin
  for f in
    select p.oid::regprocedure::text as sig
    from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and p.prosecdef
      and not exists (
        select 1 from pg_depend dep
        where dep.classid = 'pg_proc'::regclass and dep.objid = p.oid and dep.deptype = 'e'
      )
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
    raise notice '0028: revoked EXECUTE on security definer function % from public/anon/authenticated', f.sig;
  end loop;
end
$$;

-- 5. Guard. Two parts, and either one failing aborts the file.
do $$
declare
  leaks text;
  probe_leaks text;
begin
  -- 5a. Nothing that exists in public is reachable by anon or authenticated.
  select string_agg(item, ', ' order by item) into leaks
  from (
    select format('%s on table %s', r.rolname, c.relname) as item
    from pg_class c
    cross join (values ('anon'), ('authenticated')) as r(rolname)
    where c.relnamespace = 'public'::regnamespace
      and c.relkind in ('r', 'p', 'v', 'm', 'f')
      and has_table_privilege(r.rolname, c.oid,
            'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
    union all
    select format('%s on sequence %s', r.rolname, c.relname)
    from pg_class c
    cross join (values ('anon'), ('authenticated')) as r(rolname)
    where c.relnamespace = 'public'::regnamespace
      and c.relkind = 'S'
      and has_sequence_privilege(r.rolname, c.oid, 'USAGE, SELECT, UPDATE')
    union all
    select format('%s on security definer function %s', r.rolname, p.oid::regprocedure)
    from pg_proc p
    cross join (values ('anon'), ('authenticated')) as r(rolname)
    where p.pronamespace = 'public'::regnamespace
      and p.prosecdef
      and not exists (
        select 1 from pg_depend dep
        where dep.classid = 'pg_proc'::regclass and dep.objid = p.oid and dep.deptype = 'e'
      )
      and has_function_privilege(r.rolname, p.oid, 'EXECUTE')
  ) as l;

  -- 5b. What a future migration would create is closed too. Checked by doing
  --     it: a probe table, sequence and function are created and inspected
  --     inside a block that always ends in an exception, so all three are
  --     rolled back and never outlive this statement.
  begin
    create table public.zz_0028_probe (id bigint generated always as identity);
    create function public.zz_0028_probe_fn() returns int language sql as 'select 1';

    select string_agg(item, ', ' order by item) into probe_leaks
    from (
      select format('%s on a new table', r.rolname) as item
      from (values ('anon'), ('authenticated')) as r(rolname)
      where has_table_privilege(r.rolname, 'public.zz_0028_probe',
              'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
      union all
      select format('%s on a new sequence', r.rolname)
      from (values ('anon'), ('authenticated')) as r(rolname)
      where has_sequence_privilege(r.rolname,
              pg_get_serial_sequence('public.zz_0028_probe', 'id'), 'USAGE, SELECT, UPDATE')
      union all
      select format('%s can execute a new function', r.rolname)
      from (values ('anon'), ('authenticated')) as r(rolname)
      where has_function_privilege(r.rolname, 'public.zz_0028_probe_fn()', 'EXECUTE')
      union all
      select 'service_role cannot execute a new function'
      where not has_function_privilege('service_role', 'public.zz_0028_probe_fn()', 'EXECUTE')
    ) as p;

    raise exception using errcode = 'ZX028', message = 'probe rollback';
  exception
    when sqlstate 'ZX028' then null;  -- expected: discards the probe objects
  end;

  if leaks is not null or probe_leaks is not null then
    raise exception '0028: still accessible after revoking: %',
      concat_ws(', ', leaks, probe_leaks);
  end if;
end
$$;
