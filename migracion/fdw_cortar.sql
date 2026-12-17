-- ===========================================================================
-- CORTE en la base compartida: las tablas del motor pasan a ser remotas.
-- Las de acá se guardan en respaldo_motor / respaldo_public (para volver).
-- ===========================================================================
begin;
create schema if not exists respaldo_motor;
create schema if not exists respaldo_public;

create temp table _movidas (esquema text, nombre text, tipo char);
insert into _movidas
select n.nspname, c.relname, c.relkind
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
 where n.nspname in ('motor', 'public') and c.relkind in ('r', 'v', 'p');

-- Permisos de cada tabla, para repetirlos en la remota.
create temp table _permisos as
select table_schema, table_name, grantee, privilege_type
  from information_schema.role_table_grants
 where table_schema in ('motor', 'public')
   and grantee in ('anon', 'authenticated', 'service_role');

do $$ declare r record; begin
  for r in select * from _movidas loop
    execute format('alter %s %I.%I set schema %I',
                   case r.tipo when 'v' then 'view' else 'table' end,
                   r.esquema, r.nombre, 'respaldo_' || r.esquema);
  end loop;
end $$;

do $$ declare l_m text; l_p text; begin
  select string_agg(quote_ident(nombre), ', ') into l_m from _movidas where esquema = 'motor';
  select string_agg(quote_ident(nombre), ', ') into l_p from _movidas where esquema = 'public';
  execute format('import foreign schema motor limit to (%s) from server motor into motor', l_m);
  execute format('import foreign schema public limit to (%s) from server motor into public', l_p);
end $$;

do $$ declare r record; begin
  for r in select * from _permisos loop
    execute format('grant %s on %I.%I to %I', r.privilege_type, r.table_schema, r.table_name, r.grantee);
  end loop;
end $$;

select (select count(*) from _movidas) movidas,
       (select count(*) from pg_foreign_table ft join pg_class c on c.oid = ft.ftrelid
         where c.relnamespace in ('motor'::regnamespace, 'public'::regnamespace)) remotas;
commit;
