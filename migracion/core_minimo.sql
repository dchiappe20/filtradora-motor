-- Lo mínimo de `core` que el motor necesita en su propio proyecto.
-- En la base compartida `core` es Themein (cuentas, empresas, licencias).
-- Aquí: copias de solo lectura de algunas tablas (se sincronizan desde la
-- compartida) y funciones que en el motor no tienen usuario detrás.
create schema if not exists core;
grant usage on schema core to service_role;

-- Sin sesión de usuario: quien llama (service_role) pasa la empresa explícita.
create or replace function core.empresa_del_usuario() returns uuid
  language sql stable set search_path to 'pg_catalog' as $$ select null::uuid $$;
create or replace function core.es_super_admin() returns boolean
  language sql stable set search_path to 'pg_catalog' as $$ select false $$;
create or replace function core.tengo_permiso(p_app text, p_permiso text) returns boolean
  language sql stable set search_path to 'pg_catalog' as $$ select false $$;
create or replace function core.mp_rut(p text) returns text
  language sql immutable parallel safe set search_path to 'pg_catalog'
  as $$ select upper(regexp_replace(coalesce(p, ''), '[^0-9kK]', '', 'g')) $$;
create or replace function core.rut_valido(p text) returns boolean
  language sql immutable set search_path to 'pg_catalog' as $$ select true $$;
create or replace function core.es_vendedor_rendapps() returns boolean
  language sql stable set search_path to 'pg_catalog' as $$ select false $$;
create or replace function core.puede_usar_buzon(p text) returns boolean
  language sql stable set search_path to 'pg_catalog' as $$ select false $$;
