-- 003_rollback_before.sql
-- Capture a session-local PostgreSQL 16 catalog snapshot before the temporary
-- full-rollback migration. Run in the same fresh psql session as the temporary
-- migration and 003_rollback_after.sql. STATUS: NOT RUN.

\set ON_ERROR_STOP on

DO $guard$
BEGIN
  IF current_database() <> 'aml_tm_003_disposable_rollback' THEN
    RAISE EXCEPTION '003 rollback snapshot requires aml_tm_003_disposable_rollback, not %', current_database();
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 rollback snapshot must start as postgres';
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 rollback snapshot targets PostgreSQL 16 exactly';
  END IF;
  IF to_regclass('public.evaluation_windows') IS NULL
     OR to_regprocedure('public.enforce_active_run()') IS NULL
     OR to_regclass('public.case_transactions') IS NOT NULL
     OR to_regclass('public.run_evaluation_windows') IS NOT NULL
     OR to_regprocedure('public.enforce_run_metadata_v3()') IS NOT NULL THEN
    RAISE EXCEPTION '003 rollback snapshot requires the fixture baseline without 003 objects';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND ((table_name = 'runs' AND column_name = 'is_legacy_no_snapshot')
        OR (table_name = 'transactions' AND column_name = 'location_id'))
  ) THEN
    RAISE EXCEPTION '003 rollback snapshot requires absent 003 columns';
  END IF;
  IF (SELECT count(*) FROM public.runs) <> 1
     OR (SELECT count(*) FROM public.customers) <> 1
     OR (SELECT count(*) FROM public.accounts) <> 1
     OR (SELECT count(*) FROM public.transactions) <> 1
     OR (SELECT count(*) FROM public.cases) <> 1
     OR (SELECT count(*) FROM public.tx_labels) <> 1
     OR (SELECT count(*) FROM public.investigations) <> 1
     OR (SELECT count(*) FROM public.alerts) <> 1
     OR (SELECT count(*) FROM public.metrics) <> 0 THEN
    RAISE EXCEPTION '003 rollback snapshot requires the committed 9201 fixtures';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.runs
    WHERE run_id = 9201 AND config_snapshot IS NOT NULL AND is_active = true
  ) THEN
    RAISE EXCEPTION '003 rollback snapshot requires active direct-snapshot run 9201';
  END IF;
END
$guard$;

-- The view reads current catalog state. The table freezes the pre-migration
-- state. Both are session-local and disappear when psql disconnects.
CREATE TEMP VIEW r003_catalog_current AS
SELECT 'schema'::text AS category,
       n.nspname::text AS identity,
       concat_ws('|',
         'owner=' || pg_get_userbyid(n.nspowner),
         'comment=' || COALESCE(obj_description(n.oid, 'pg_namespace'), '')
       )::text AS definition,
       n.nspacl::text AS acl
FROM pg_namespace n
WHERE n.nspname = 'public'
UNION ALL
SELECT 'database'::text,
       d.datname::text,
       concat_ws('|',
         'owner=' || pg_get_userbyid(d.datdba),
         'connlimit=' || d.datconnlimit,
         'tablespace=' || d.dattablespace::text,
         'comment=' || COALESCE(obj_description(d.oid, 'pg_database'), '')
       )::text,
       d.datacl::text
FROM pg_database d
WHERE d.datname = current_database()
UNION ALL
SELECT 'class'::text,
       (n.nspname || '.' || c.relname || '[' || c.relkind || ']')::text,
       concat_ws('|',
         'owner=' || pg_get_userbyid(c.relowner),
         'persistence=' || c.relpersistence,
         'am=' || c.relam::text,
         'tablespace=' || c.reltablespace::text,
         'options=' || COALESCE(array_to_string(c.reloptions, ','), ''),
         'rls=' || c.relrowsecurity || ':' || c.relforcerowsecurity,
         'replident=' || c.relreplident,
         'partition=' || c.relispartition,
         'partbound=' || COALESCE(pg_get_expr(c.relpartbound, c.oid), ''),
         'comment=' || COALESCE(obj_description(c.oid, 'pg_class'), ''),
         'view=' || CASE WHEN c.relkind IN ('v', 'm')
                         THEN pg_get_viewdef(c.oid) ELSE '' END,
         'index=' || CASE WHEN c.relkind IN ('i', 'I')
                          THEN pg_get_indexdef(c.oid) ELSE '' END,
         'sequence=' || CASE WHEN c.relkind = 'S' THEN (
           SELECT concat_ws('|',
             'type=' || s.seqtypid::text,
             'start=' || s.seqstart,
             'increment=' || s.seqincrement,
             'max=' || s.seqmax,
             'min=' || s.seqmin,
             'cache=' || s.seqcache,
             'cycle=' || s.seqcycle
           )
           FROM pg_sequence s
           WHERE s.seqrelid = c.oid
         ) ELSE '' END
       )::text,
       c.relacl::text
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
UNION ALL
SELECT 'column'::text,
       (n.nspname || '.' || c.relname || '[' || c.relkind || '].' || a.attname)::text,
       concat_ws('|',
         'type=' || format_type(a.atttypid, a.atttypmod),
         'notnull=' || a.attnotnull,
         'default=' || COALESCE(pg_get_expr(d.adbin, d.adrelid), ''),
         'identity=' || a.attidentity,
         'generated=' || a.attgenerated,
         'collation=' || a.attcollation::text,
         'storage=' || a.attstorage,
         'compression=' || a.attcompression,
         'options=' || COALESCE(array_to_string(a.attoptions, ','), ''),
         'fdwoptions=' || COALESCE(array_to_string(a.attfdwoptions, ','), ''),
         'hasmissing=' || a.atthasmissing,
         'comment=' || COALESCE(col_description(c.oid, a.attnum), '')
       )::text,
       a.attacl::text
FROM pg_attribute a
JOIN pg_class c ON c.oid = a.attrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
WHERE n.nspname = 'public'
  AND a.attnum > 0
  AND NOT a.attisdropped
UNION ALL
SELECT 'constraint'::text,
       (n.nspname || '.' || c.relname || '[' || c.relkind || '].' || con.conname)::text,
       concat_ws('|',
         'type=' || con.contype,
         'definition=' || pg_get_constraintdef(con.oid),
         'validated=' || con.convalidated,
         'noinherit=' || con.connoinherit,
         'deferrable=' || con.condeferrable,
         'deferred=' || con.condeferred,
         'local=' || con.conislocal,
         'inhcount=' || con.coninhcount,
         'comment=' || COALESCE(obj_description(con.oid, 'pg_constraint'), '')
       )::text,
       NULL::text
FROM pg_constraint con
JOIN pg_class c ON c.oid = con.conrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
UNION ALL
SELECT 'routine'::text,
       (n.nspname || '.' || p.proname || '[' || p.prokind || '](' ||
         pg_get_function_identity_arguments(p.oid) || ')')::text,
       concat_ws('|',
         'owner=' || pg_get_userbyid(p.proowner),
         'config=' || COALESCE(array_to_string(p.proconfig, ','), ''),
         'comment=' || COALESCE(obj_description(p.oid, 'pg_proc'), ''),
         'definition=' || pg_get_functiondef(p.oid)
       )::text,
       p.proacl::text
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
UNION ALL
SELECT 'trigger'::text,
       (n.nspname || '.' || c.relname || '[' || c.relkind || '].' || t.tgname ||
         '[internal=' || t.tgisinternal || ']')::text,
       concat_ws('|',
         'definition=' || pg_get_triggerdef(t.oid),
         'enabled=' || t.tgenabled,
         'comment=' || COALESCE(obj_description(t.oid, 'pg_trigger'), '')
       )::text,
       NULL::text
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
UNION ALL
SELECT 'rule'::text,
       (n.nspname || '.' || c.relname || '[' || c.relkind || '].' || r.rulename)::text,
       concat_ws('|',
         'definition=' || COALESCE(pg_get_ruledef(r.oid), ''),
         'type=' || r.ev_type,
         'instead=' || r.is_instead,
         'enabled=' || r.ev_enabled
       )::text,
       NULL::text
FROM pg_rewrite r
JOIN pg_class c ON c.oid = r.ev_class
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
UNION ALL
SELECT 'policy'::text,
       (n.nspname || '.' || c.relname || '[' || c.relkind || '].' || p.polname)::text,
       concat_ws('|',
         'command=' || p.polcmd,
         'permissive=' || p.polpermissive,
         'roles=' || COALESCE((
           SELECT array_to_string(array_agg(r.rolname ORDER BY r.rolname), ',')
           FROM pg_roles r
           WHERE r.oid = ANY(p.polroles)
         ), ''),
         'using=' || COALESCE(pg_get_expr(p.polqual, p.polrelid), ''),
         'check=' || COALESCE(pg_get_expr(p.polwithcheck, p.polrelid), '')
       )::text,
       NULL::text
FROM pg_policy p
JOIN pg_class c ON c.oid = p.polrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
UNION ALL
SELECT 'default_acl'::text,
       (COALESCE(n.nspname, '<global>') || ':' ||
         pg_get_userbyid(d.defaclrole) || ':' || d.defaclobjtype)::text,
       concat_ws('|',
         'role=' || pg_get_userbyid(d.defaclrole),
         'namespace=' || COALESCE(n.nspname, '<global>'),
         'object_type=' || d.defaclobjtype
       )::text,
       d.defaclacl::text
FROM pg_default_acl d
LEFT JOIN pg_namespace n ON n.oid = d.defaclnamespace
WHERE d.defaclnamespace = 0 OR n.nspname = 'public';

CREATE TEMP TABLE r003_catalog_before AS
SELECT category, identity, definition, acl
FROM r003_catalog_current;

SELECT count(*) AS catalog_rows_captured
FROM r003_catalog_before;
