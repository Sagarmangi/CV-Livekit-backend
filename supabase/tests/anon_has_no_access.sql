-- Asserts what 0028_revoke_anon_table_access.sql promises. Run by CI after every
-- migration has been applied to a fresh Postgres:
--
--     psql -v ON_ERROR_STOP=1 -f supabase/tests/anon_has_no_access.sql
--
-- Not a migration (it lives outside supabase/migrations, so the migrator never
-- sees it), and it changes nothing that outlasts it: every setup it needs is
-- made inside a transaction that is rolled back.
--
-- Any failed assertion raises, and ON_ERROR_STOP turns that into a non-zero
-- exit.

\set ON_ERROR_STOP on

-- 1. anon/authenticated hold no privilege on any public table or sequence.
do $$
declare
  leaks text;
begin
  select string_agg(format('%s:%s', r.rolname, c.relname), ', ' order by c.relname, r.rolname)
    into leaks
  from pg_class c
  cross join (values ('anon'), ('authenticated')) as r(rolname)
  where c.relnamespace = 'public'::regnamespace
    and (
      (c.relkind in ('r', 'p', 'v', 'm', 'f')
        and has_table_privilege(r.rolname, c.oid,
              'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'))
      or (c.relkind = 'S'
        and has_sequence_privilege(r.rolname, c.oid, 'USAGE, SELECT, UPDATE'))
    );
  if leaks is not null then
    raise exception 'FAIL: anon/authenticated still have privileges on: %', leaks;
  end if;
  raise notice 'pass: no table or sequence privileges for anon/authenticated';
end
$$;

-- 2. No default privilege hands future tables, sequences or functions to them,
--    and the migrator role's global function default no longer includes PUBLIC.
do $$
declare
  n int;
begin
  select count(*) into n
  from pg_default_acl d
  cross join lateral aclexplode(d.defaclacl) a
  where d.defaclobjtype in ('r', 'S', 'f')
    and (d.defaclnamespace = 0 or d.defaclnamespace = 'public'::regnamespace)
    and (
      a.grantee in (select oid from pg_roles where rolname in ('anon', 'authenticated'))
      or (d.defaclobjtype = 'f' and a.grantee = 0)
    );
  if n > 0 then
    raise exception 'FAIL: % default-privilege entries still grant to anon/authenticated/PUBLIC', n;
  end if;

  -- With no global entry at all, Postgres's built-in default (EXECUTE to
  -- PUBLIC) would apply -- so the entry has to exist, not just lack PUBLIC.
  if not exists (
    select 1 from pg_default_acl
    where defaclrole = current_user::regrole and defaclnamespace = 0 and defaclobjtype = 'f'
  ) then
    raise exception 'FAIL: no global function default for %, so PUBLIC keeps EXECUTE', current_user;
  end if;
  raise notice 'pass: no default privileges for anon/authenticated/PUBLIC';
end
$$;

-- 3. service_role -- the worker's and the dashboard's key -- still has full
--    read/write on every public table.
do $$
declare
  missing text;
begin
  select string_agg(c.relname, ', ' order by c.relname) into missing
  from pg_class c
  where c.relnamespace = 'public'::regnamespace
    and c.relkind in ('r', 'p')
    and not (
      has_table_privilege('service_role', c.oid, 'SELECT')
      and has_table_privilege('service_role', c.oid, 'INSERT')
      and has_table_privilege('service_role', c.oid, 'UPDATE')
      and has_table_privilege('service_role', c.oid, 'DELETE')
    );
  if missing is not null then
    raise exception 'FAIL: service_role lacks SELECT/INSERT/UPDATE/DELETE on: %', missing;
  end if;
  raise notice 'pass: service_role keeps full access';
end
$$;

-- 4. As the anon role, reading a table fails with 42501 -- the same error
--    PostgREST turns into the 401 the keep-alive accepts.
set role anon;
do $$
declare
  t text;
begin
  foreach t in array array['agents', 'call_logs', 'agent_tools', 'tools',
                           'knowledge_base', 'departments', 'external_numbers',
                           'platform_secrets', 'allowed_users', 'keepalive']
  loop
    begin
      execute format('select 1 from public.%I limit 0', t);
      raise exception 'FAIL: anon could select from %', t;
    exception
      when insufficient_privilege then
        raise notice 'pass: anon select from % -> 42501', t;
    end;
  end loop;
end
$$;
reset role;

-- 5. A table created after 0028 is not visible to anon or authenticated.
begin;
create table public.zz_test_future_table (x int);
do $$
begin
  if has_table_privilege('anon', 'public.zz_test_future_table', 'SELECT')
     or has_table_privilege('authenticated', 'public.zz_test_future_table', 'SELECT') then
    raise exception 'FAIL: a new table is readable by anon/authenticated';
  end if;
  raise notice 'pass: a new table is not exposed';
end
$$;
rollback;

-- 6. An existing SECURITY DEFINER function that reads a table: 0028 takes
--    EXECUTE away from anon, keeps it for service_role, and the call then fails
--    with 42501. Granted to PUBLIC first, since a function created after 0028
--    starts closed (test 7) and this has to look like one made before it.
begin;
create function public.zz_test_definer_reads_agents()
returns bigint
language sql
security definer
as $$ select count(*) from public.agents $$;
grant execute on function public.zz_test_definer_reads_agents() to public;

do $$
begin
  if not has_function_privilege('anon', 'public.zz_test_definer_reads_agents()', 'EXECUTE') then
    raise exception 'FAIL: test setup -- anon should be able to execute before 0028 re-runs';
  end if;
end
$$;

\ir ../migrations/0028_revoke_anon_table_access.sql

do $$
begin
  if has_function_privilege('anon', 'public.zz_test_definer_reads_agents()', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.zz_test_definer_reads_agents()', 'EXECUTE') then
    raise exception 'FAIL: anon/authenticated can still execute a security definer function';
  end if;
  if not has_function_privilege('service_role', 'public.zz_test_definer_reads_agents()', 'EXECUTE') then
    raise exception 'FAIL: service_role lost EXECUTE on a security definer function';
  end if;
  raise notice 'pass: security definer function locked down';
end
$$;

set role anon;
do $$
begin
  perform public.zz_test_definer_reads_agents();
  raise exception 'FAIL: anon could call a security definer function';
exception
  when insufficient_privilege then
    raise notice 'pass: anon call of security definer function -> 42501';
end
$$;
reset role;
rollback;

-- 7. A function created after 0028 -- in public, and in another schema, since
--    the function default is global -- is closed to anon and authenticated and
--    open to service_role.
begin;
create function public.zz_test_future_fn() returns int language sql as 'select 1';
create schema zz_test_other_schema;
create function zz_test_other_schema.zz_test_future_fn() returns int language sql as 'select 1';
do $$
declare
  fn text;
begin
  foreach fn in array array['public.zz_test_future_fn()', 'zz_test_other_schema.zz_test_future_fn()']
  loop
    if has_function_privilege('anon', fn, 'EXECUTE')
       or has_function_privilege('authenticated', fn, 'EXECUTE') then
      raise exception 'FAIL: new function % is executable by anon/authenticated', fn;
    end if;
    if not has_function_privilege('service_role', fn, 'EXECUTE') then
      raise exception 'FAIL: new function % is not executable by service_role', fn;
    end if;
  end loop;
  raise notice 'pass: new functions closed to anon/authenticated, open to service_role';
end
$$;
rollback;

-- 8. The guard fires. A grant made by a different grantor survives a REVOKE
--    issued by the table owner, which is exactly the case the guard exists for:
--    0028 must abort rather than report success.
\set ON_ERROR_STOP off
begin;
create role zz_test_grantor nologin;
grant select on public.agents to zz_test_grantor with grant option;
set role zz_test_grantor;
grant select on public.agents to anon;
reset role;
savepoint before_0028;
\ir ../migrations/0028_revoke_anon_table_access.sql
rollback to savepoint before_0028;
rollback;
\set ON_ERROR_STOP on

select :'LAST_ERROR_MESSAGE' like '0028: still accessible after revoking:%anon on table agents%'
  as guard_fired \gset
\if :guard_fired
  \echo 'pass: guard aborts 0028 when a grant survives'
\else
  \echo 'FAIL: guard did not fire; last error was:' :'LAST_ERROR_MESSAGE'
  select 1 / 0 as guard_did_not_fire;
\endif

\echo 'all anon-access assertions passed'
