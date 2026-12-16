-- Las tablas de core en el motor son copias: sin llaves foráneas ni disparadores.
do $$ declare r record; begin
  for r in select format('alter table %s drop constraint %I', conrelid::regclass, conname) q
             from pg_constraint where contype = 'f' and connamespace = 'core'::regnamespace
  loop execute r.q; end loop;
  for r in select format('drop trigger %I on %s', tgname, tgrelid::regclass) q
             from pg_trigger t join pg_class c on c.oid = t.tgrelid
            where c.relnamespace = 'core'::regnamespace and not t.tgisinternal
  loop execute r.q; end loop;
end $$;
