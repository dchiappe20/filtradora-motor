-- ===========================================================================
-- Puentes entre el motor (este proyecto) y la base compartida (Themein).
-- La conexión a la base compartida vive en Vault: «base_compartida_url».
-- ===========================================================================

create or replace function core.conexion_compartida() returns text
  language sql stable security definer set search_path to 'pg_catalog' as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'base_compartida_url'
$$;
revoke all on function core.conexion_compartida() from public, anon, authenticated;

-- 1. Copia de solo lectura de core (empresas, licencias, usuarios, marcas…).
--    Se rehace entera cada 5 min: son tablas chicas.
create or replace function core.sincronizar_copia() returns jsonb
  language plpgsql security definer set search_path to 'core', 'extensions', 'pg_catalog' as $$
declare
  v_conn text := core.conexion_compartida();
  v_t    text;
  v_cols text;
  v_defs text;
  v_n    int;
  v_res  jsonb := '{}';
begin
  if v_conn is null then return jsonb_build_object('error', 'falta base_compartida_url'); end if;
  if not pg_try_advisory_xact_lock(hashtext('core.sincronizar_copia')) then
    return jsonb_build_object('saltada', true);
  end if;
  foreach v_t in array array['apps','empresas','empresa_apps','planes','usuarios','usuario_roles','marcas'] loop
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum),
           string_agg(quote_ident(a.attname) || ' ' || format_type(a.atttypid, a.atttypmod), ', ' order by a.attnum)
      into v_cols, v_defs
      from pg_attribute a
     where a.attrelid = format('core.%I', v_t)::regclass and a.attnum > 0 and not a.attisdropped
       and a.attgenerated = '';
    execute format('delete from core.%I', v_t);
    execute format('insert into core.%I (%s) select %s from extensions.dblink(%L, %L) as t(%s)',
                   v_t, v_cols, v_cols, v_conn, format('select %s from core.%I', v_cols, v_t), v_defs);
    get diagnostics v_n = row_count;
    v_res := v_res || jsonb_build_object(v_t, v_n);
  end loop;
  return v_res;
end $$;

-- 2. Correos que arma el motor (avisos, salud): se entregan a la cola de la
--    base compartida, que es la que los envía (cron «correos-programados»).
create or replace function core.entregar_correos() returns int
  language plpgsql security definer set search_path to 'core', 'extensions', 'pg_catalog' as $$
declare
  v_conn text := core.conexion_compartida();
  r      record;
  v_n    int := 0;
begin
  if v_conn is null then return -1; end if;
  if not exists (select 1 from core.correos_programados) then return 0; end if;
  perform extensions.dblink_connect('compartida', v_conn);
  for r in select * from core.correos_programados order by creado_en limit 200 loop
    perform extensions.dblink_exec('compartida', format(
      'insert into core.correos_programados select * from json_populate_record(null::core.correos_programados, %L::json) on conflict (id) do nothing',
      row_to_json(r)::text));
    delete from core.correos_programados where id = r.id;
    v_n := v_n + 1;
  end loop;
  perform extensions.dblink_disconnect('compartida');
  return v_n;
exception when others then
  begin perform extensions.dblink_disconnect('compartida'); exception when others then null; end;
  raise;
end $$;

revoke all on function core.sincronizar_copia(), core.entregar_correos() from public, anon, authenticated;

-- 3. Trabajos programados. Los del motor quedan APAGADOS hasta el corte.
do $$
declare
  j record;
  t constant text := 'set statement_timeout = ''120s''; set lock_timeout = ''15s''; ';
begin
  for j in select * from (values
    ('compra-agil-reciente',  '1-59/5 * * * *', 'select motor.disparar_compra_agil_reciente()'),
    ('licitaciones-reciente', '*/5 * * * *',    'select motor.disparar_licitaciones_reciente()'),
    ('barrido-nocturno',      '0 * * * *',      'select motor.disparar_si_toca(''descarga-nocturna.yml'', 1)'),
    ('licitaciones-nocturno', '0 * * * *',      'select motor.disparar_si_toca(''licitaciones-nocturno.yml'', 3)'),
    ('foros-nocturno',        '0 * * * *',      'select motor.disparar_si_toca(''foros-nocturno.yml'', 5)'),
    ('llamados-08',           '0 * * * *',      'select motor.disparar_si_toca(''compra-agil-llamados.yml'', 8, ''{"ranura":"08"}''::jsonb)'),
    ('llamados-11',           '0 * * * *',      'select motor.disparar_si_toca(''compra-agil-llamados.yml'', 11, ''{"ranura":"11"}''::jsonb)'),
    ('llamados-14',           '0 * * * *',      'select motor.disparar_si_toca(''compra-agil-llamados.yml'', 14, ''{"ranura":"14"}''::jsonb)'),
    ('llamados-17',           '0 * * * *',      'select motor.disparar_si_toca(''compra-agil-llamados.yml'', 17, ''{"ranura":"17"}''::jsonb)'),
    ('limpiar-registros',     '40 4 * * 0',     'select motor.limpiar_registros()'),
    ('ca-api-prueba',         '3-59/5 * * * *', 'select motor.disparar_ca_api_prueba()'),
    ('ca-portal-marcar',      '4-59/5 * * * *', 'select motor.ca_portal_marcar()'),
    ('bq-sincronizar',        '* * * * *',      'select motor.bq_sincronizar()'),
    ('salud-barridos',        '*/10 * * * *',   'select motor.salud_revisar()'),
    ('mp-avisos-foros',       '*/10 * * * *',   'select motor.avisos_foros()'),
    ('mp-avisos-clientes',    '7 * * * *',      'select motor.avisos_clientes()'),
    ('mp-reglas-calce',       '23 * * * *',     'select motor.reglas_calce_anotar()'),
    ('mp-vigiladas',          '2-59/5 * * * *', 'select motor.vigiladas_refrescar()'),
    ('resultados-07',         '0 * * * *',      'select motor.disparar_si_toca(''resultados.yml'', 7, ''{"ranura":"07"}''::jsonb)'),
    ('resultados-13',         '0 * * * *',      'select motor.disparar_si_toca(''resultados.yml'', 13, ''{"ranura":"13"}''::jsonb)'),
    ('resultados-19',         '0 * * * *',      'select motor.disparar_si_toca(''resultados.yml'', 19, ''{"ranura":"19"}''::jsonb)'),
    ('entregar-correos',      '* * * * *',      'select core.entregar_correos()'),
    ('limpiar-cron-diario',   '50 4 * * *',     'delete from cron.job_run_details where end_time < now() - interval ''2 days''')
  ) v(nombre, horario, orden) loop
    perform cron.alter_job(
      cron.schedule(j.nombre, j.horario, case when j.nombre like 'limpiar%' then j.orden else t || j.orden end),
      active := (j.nombre = 'limpiar-cron-diario'));
  end loop;
  -- La copia de core sí corre desde ya: sólo lee de la base compartida.
  perform cron.schedule('copia-core', '*/5 * * * *', t || 'select core.sincronizar_copia()');
end $$;

-- 4. El ticket de la API de Mercado Público para las funciones Edge, desde Vault
--    («mp_ticket», lo copia el Action desde el secreto MP_TICKET_AMILAB).
create or replace function public.mp_ticket() returns text
  language sql stable security definer set search_path to 'pg_catalog' as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'mp_ticket'
$$;
revoke all on function public.mp_ticket() from public, anon, authenticated;
grant execute on function public.mp_ticket() to service_role;

-- 5. Sin llaves foráneas hacia la copia de core: la copia se rehace entera cada
--    5 min y con ON DELETE CASCADE borraría filtros, foros y licitaciones.
do $$ declare r record; begin
  for r in select format('alter table %s drop constraint %I', conrelid::regclass, conname) q
             from pg_constraint where contype = 'f' and confrelid::regclass::text like 'core.%' loop
    execute r.q;
  end loop;
end $$;

-- 6. Lo que los workers de Python le piden a `core` por la API (17-12): la lista
--    de empresas con MP Reader y sus límites, y los compradores seguidos.
--    Sin esto el barrido nocturno falla con «Invalid schema: core».
create table if not exists core.planes (
  app_codigo text not null, codigo text not null, nombre text, descripcion text, precio_uf numeric,
  limites jsonb, orden integer, vigente boolean, flow_plan_id text, periodo text,
  precio_activacion_uf numeric, precio_anual_uf numeric, flow_plan_id_anual text, precio_evento_extra_uf numeric,
  primary key (app_codigo, codigo));

create or replace function core.empresas_de_app(p_codigo_app text)
returns jsonb language sql stable security definer set search_path = core, pg_catalog, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre, 'plan', ea.plan,
                                               'limites', coalesce(p.limites, '{}'::jsonb)) order by e.nombre), '[]'::jsonb)
  from core.empresas e
  join core.empresa_apps ea on ea.empresa_id = e.id
  join core.apps a          on a.id = ea.app_id
  left join core.planes p   on p.app_codigo = a.codigo and p.codigo = ea.plan
  where a.codigo = p_codigo_app and e.estado = 'activa' and ea.estado = 'activa';
$$;
revoke all on function core.empresas_de_app(text) from public, anon, authenticated;
grant execute on function core.empresas_de_app(text) to service_role;

create or replace function core.compradores_seguidos()
returns table (rut text, seguidores integer) language sql stable security definer set search_path = core, pg_catalog, pg_temp as $$
  select m.item as rut, count(*)::integer as seguidores
    from core.marcas m
   where m.tipo = 'cliente' and m.modulo = 'compradores' and btrim(coalesce(m.item, '')) <> ''
   group by m.item order by count(*) desc, m.item;
$$;
revoke all on function core.compradores_seguidos() from public, anon, authenticated;
grant execute on function core.compradores_seguidos() to service_role;

grant select on all tables in schema core to service_role;
grant insert, update, delete on core.correos_programados to service_role;

-- La API también expone `core` (solo service_role tiene permisos ahí).
alter role authenticator set pgrst.db_schemas = 'public, graphql_public, core';
notify pgrst, 'reload config';

-- 7. Los workers y funciones Edge entran como service_role, que heredaba los 8 s
--    del authenticator: ca_api_cerrar_corrida pasó de 8 s con el atraso de la
--    noche del 17-12 y la API dejó de cerrar corridas (y la salud culpó al ticket).
alter role service_role set statement_timeout = '120s';
notify pgrst, 'reload config';
