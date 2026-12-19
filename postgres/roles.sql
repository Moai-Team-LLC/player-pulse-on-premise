-- Database roles for Player Pulse. Run against the app database as the superuser (container
-- Postgres) or as a managed provider's admin role that created the database (DigitalOcean doadmin,
-- AWS RDS master user, Google Cloud SQL postgres, Azure admin). Postgres 17 or newer:
--   pp_owner     owns schema public and everything in it; migrations and seed
--   pp_app       SELECT/INSERT/UPDATE/DELETE only; every app service
--   pp_whatsapp  owns schema whatsapp only; the whatsapp service's store
--   pp_monitor   CONNECT and the built-in pg_monitor only (pg_monitor when the admin may grant it); the
--                monitoring profile's postgres_exporter
-- Passwords come from DB_OWNER_PASSWORD, DB_APP_PASSWORD, DB_WHATSAPP_PASSWORD, DB_MONITOR_PASSWORD
-- (plain or SCRAM verifiers). One transaction with short timeouts: safe to run while the app is up,
-- and to re-run.

\set ON_ERROR_STOP on
SELECT rolsuper AS is_superuser FROM pg_roles WHERE rolname = current_user \gset
\getenv owner_password DB_OWNER_PASSWORD
\getenv app_password DB_APP_PASSWORD
\getenv whatsapp_password DB_WHATSAPP_PASSWORD
\getenv monitor_password DB_MONITOR_PASSWORD
\if :{?owner_password}
\else
\set owner_password ''
\endif
\if :{?app_password}
\else
\set app_password ''
\endif
\if :{?whatsapp_password}
\else
\set whatsapp_password ''
\endif
\if :{?monitor_password}
\else
\set monitor_password ''
\endif

SET search_path = pg_catalog, pg_temp;
\if :is_superuser
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET log_min_error_statement = 'panic';
\endif

DO $$
DECLARE
    admin_role record;
BEGIN
    IF current_setting('server_version_num')::int < 170000 THEN
        RAISE EXCEPTION 'Postgres 17 or newer is required, this server runs %', current_setting('server_version');
    END IF;
    IF (SELECT count(*) FROM pg_available_extensions WHERE name IN ('pg_trgm', 'btree_gist')) < 2 THEN
        RAISE EXCEPTION 'the extensions pg_trgm and btree_gist must be available on this server';
    END IF;

    SELECT rolsuper, rolcreaterole INTO admin_role FROM pg_roles WHERE rolname = current_user;
    IF admin_role.rolsuper THEN
        RETURN;
    END IF;
    IF NOT admin_role.rolcreaterole THEN
        RAISE EXCEPTION 'run this as a superuser or as a role with CREATEROLE, % has neither', current_user;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_database
        WHERE datname = current_database() AND pg_has_role(current_user, datdba, 'MEMBER')
    ) THEN
        RAISE EXCEPTION 'database % must be owned by %: create it as this role, or change its owner', current_database(), current_user;
    END IF;
END
$$;

BEGIN;
SET LOCAL lock_timeout = '1s';
SET LOCAL transaction_timeout = '8s';

SELECT set_config(
    'pp_roles.min_password_length',
    least(
        length(:'owner_password'), length(:'app_password'), length(:'whatsapp_password'), length(:'monitor_password')
    )::text,
    true
) AS min_password_length \gset

DO $$
DECLARE
    role_name  text;
    db_name    text;
    obj        record;
    admin_role record;
BEGIN
    SELECT rolsuper, rolcreatedb, rolreplication, rolbypassrls INTO admin_role
    FROM pg_roles WHERE rolname = current_user;

    IF current_setting('pp_roles.min_password_length')::int < 16 THEN
        RAISE EXCEPTION 'DB_OWNER_PASSWORD, DB_APP_PASSWORD, DB_WHATSAPP_PASSWORD and DB_MONITOR_PASSWORD must each be at least 16 characters';
    END IF;

    FOREACH role_name IN ARRAY ARRAY['pp_owner', 'pp_app', 'pp_whatsapp', 'pp_monitor'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('CREATE ROLE %I', role_name);
        ELSIF NOT admin_role.rolsuper AND NOT pg_has_role(current_user, role_name, 'MEMBER WITH ADMIN OPTION') THEN
            RAISE EXCEPTION 'role % exists but % has no ADMIN option on it: it was created by another admin', role_name, current_user;
        END IF;
        EXECUTE format(
            'ALTER ROLE %I LOGIN INHERIT NOCREATEROLE%s%s%s%s',
            role_name,
            CASE WHEN admin_role.rolsuper THEN ' NOSUPERUSER' ELSE '' END,
            CASE WHEN admin_role.rolcreatedb THEN ' NOCREATEDB' ELSE '' END,
            CASE WHEN admin_role.rolreplication THEN ' NOREPLICATION' ELSE '' END,
            CASE WHEN admin_role.rolbypassrls THEN ' NOBYPASSRLS' ELSE '' END
        );
    END LOOP;
    IF EXISTS (
        SELECT 1 FROM pg_roles
        WHERE rolname IN ('pp_owner', 'pp_app', 'pp_whatsapp', 'pp_monitor')
          AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls)
    ) THEN
        RAISE EXCEPTION 'pp_owner, pp_app, pp_whatsapp and pp_monitor must have none of SUPERUSER, CREATEROLE, CREATEDB, REPLICATION, BYPASSRLS';
    END IF;
    IF NOT admin_role.rolsuper THEN
        EXECUTE format('GRANT pp_owner, pp_whatsapp TO %I WITH INHERIT TRUE, SET TRUE', current_user);
    END IF;

    -- pp_monitor reads server statistics through the built-in pg_monitor role and nothing else. A managed
    -- provider's admin needs the ADMIN option on pg_monitor to grant it; DigitalOcean's doadmin doesn't have it,
    -- so there pp_monitor keeps only CONNECT and the exporter reads the statistics any role may see.
    IF NOT pg_has_role('pp_monitor', 'pg_monitor', 'MEMBER') THEN
        IF admin_role.rolsuper OR pg_has_role(current_user, 'pg_monitor', 'MEMBER WITH ADMIN OPTION') THEN
            GRANT pg_monitor TO pp_monitor;
        ELSE
            RAISE WARNING '% can''t grant pg_monitor to pp_monitor, so the database dashboard misses other sessions'' queries and some server-wide statistics. Everything else works. To get them: grant pg_monitor to pp_monitor as a role with its ADMIN option, if your provider has one (DigitalOcean doesn''t)', current_user;
        END IF;
    END IF;

    EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database());
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO pp_owner, pp_app, pp_whatsapp, pp_monitor', current_database());
    EXECUTE format('GRANT CREATE ON DATABASE %I TO pp_owner', current_database());
    FOR db_name IN
        SELECT datname FROM pg_database
        WHERE datname IN ('postgres', 'template1', 'defaultdb')
          AND datname <> current_database()
          AND pg_has_role(current_user, datdba, 'MEMBER')
    LOOP
        EXECUTE format('REVOKE CONNECT, TEMPORARY ON DATABASE %I FROM PUBLIC', db_name);
    END LOOP;
    EXECUTE format('ALTER ROLE pp_owner IN DATABASE %I SET search_path = public', current_database());
    EXECUTE format('ALTER ROLE pp_app IN DATABASE %I SET search_path = public', current_database());
    EXECUTE format('ALTER ROLE pp_whatsapp IN DATABASE %I SET search_path = whatsapp', current_database());

    ALTER SCHEMA public OWNER TO pp_owner;
    REVOKE ALL ON SCHEMA public FROM PUBLIC;
    GRANT USAGE ON SCHEMA public TO pp_app;

    FOR obj IN
        SELECT c.oid::regclass AS name, c.relkind
        FROM pg_class c
        WHERE c.relnamespace = 'public'::regnamespace
          AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'c')
          AND c.relowner <> 'pp_owner'::regrole
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                AND (d.deptype = 'e' OR (c.relkind = 'S' AND d.deptype IN ('a', 'i')))
          )
        ORDER BY c.relkind = 'S'
    LOOP
        EXECUTE format(
            'ALTER %s %s OWNER TO pp_owner',
            CASE obj.relkind
                WHEN 'v' THEN 'VIEW'
                WHEN 'm' THEN 'MATERIALIZED VIEW'
                WHEN 'S' THEN 'SEQUENCE'
                WHEN 'c' THEN 'TYPE'
                ELSE 'TABLE'
            END,
            obj.name
        );
    END LOOP;

    FOR obj IN
        SELECT t.oid::regtype AS name
        FROM pg_type t
        WHERE t.typnamespace = 'public'::regnamespace
          AND t.typtype IN ('e', 'd')
          AND t.typowner <> 'pp_owner'::regrole
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.classid = 'pg_type'::regclass AND d.objid = t.oid AND d.deptype = 'e'
          )
    LOOP
        EXECUTE format('ALTER TYPE %s OWNER TO pp_owner', obj.name);
    END LOOP;

    FOR obj IN
        SELECT p.oid::regprocedure AS name, p.prokind
        FROM pg_proc p
        WHERE p.pronamespace = 'public'::regnamespace
          AND p.prokind IN ('f', 'p')
          AND p.proowner <> 'pp_owner'::regrole
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e'
          )
    LOOP
        EXECUTE format('ALTER %s %s OWNER TO pp_owner', CASE obj.prokind WHEN 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END, obj.name);
    END LOOP;

    IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'whatsapp') THEN
        CREATE SCHEMA whatsapp AUTHORIZATION pp_whatsapp;
    END IF;
    ALTER SCHEMA whatsapp OWNER TO pp_whatsapp;
    REVOKE ALL ON SCHEMA whatsapp FROM PUBLIC;
END
$$;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO pp_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO pp_app;
ALTER DEFAULT PRIVILEGES FOR ROLE pp_owner IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO pp_app;
ALTER DEFAULT PRIVILEGES FOR ROLE pp_owner IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO pp_app;

ALTER ROLE pp_owner PASSWORD :'owner_password';
ALTER ROLE pp_app PASSWORD :'app_password';
ALTER ROLE pp_whatsapp PASSWORD :'whatsapp_password';
ALTER ROLE pp_monitor PASSWORD :'monitor_password';

COMMIT;

\if :is_superuser
SELECT pg_reload_conf() AS reloaded \gset
\endif
