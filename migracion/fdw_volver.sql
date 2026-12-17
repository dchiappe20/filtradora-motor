-- VOLVER ATRÁS en la base compartida: borra las remotas y devuelve las tablas.
begin;
do $$ declare r record; begin
  for r in select n.nspname, c.relname from pg_foreign_table ft join pg_class c on c.oid = ft.ftrelid
             join pg_namespace n on n.oid = c.relnamespace where n.nspname in ('motor', 'public') loop
    execute format('drop foreign table %I.%I cascade', r.nspname, r.relname);
  end loop;
  for r in select n.nspname, c.relname, c.relkind from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname in ('respaldo_motor', 'respaldo_public') and c.relkind in ('r', 'v', 'p') loop
    execute format('alter %s %I.%I set schema %I', case r.relkind when 'v' then 'view' else 'table' end,
                   r.nspname, r.relname, replace(r.nspname, 'respaldo_', ''));
  end loop;
end $$;
commit;
