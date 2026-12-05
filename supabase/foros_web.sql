-- foros_web.sql — Foros inversos en MP Reader web (plan MP Reader, fase 6c, 05-12-2026)
--
-- Las mismas tablas del escritorio y del barrido nocturno (revisar_foros_nocturno.py):
--   foro_ofertadas         licitaciones que la empresa ofertó (tope 300) y en qué quedó cada una
--   foro_inverso_actuales  preguntas del foro que mencionan a la empresa (30 días)
--   foro_nombres           con qué nombres se busca a la empresa (hasta 3)
--   foro_revisiones        revisiones manuales del día (tope 2 por empresa)
-- Permisos de MP Reader: «Traer Compra Ágil y revisar foros» (datos.descargar)
-- para sumar, revisar y elegir nombres; «Quitar licitaciones de foros»
-- (ofertadas.eliminar) para quitar. El plan dice si trae foros (limites.foros).
--
-- La revisión manual lee el portal desde la función `foros-web`, que guarda con
-- public.foros_aplicar_revision (sólo service_role).

-- ── Lectura ─────────────────────────────────────────────────────────────────
create or replace function core.mp_foros(p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_nombres text[];
begin
  select f.nombres into v_nombres from public.foro_nombres f where f.empresa_id = v_empresa;
  if coalesce(cardinality(v_nombres), 0) = 0 then
    select array[e.nombre] into v_nombres from core.empresas e where e.id = v_empresa;
  end if;
  return jsonb_build_object(
    'puede_revisar', core.es_super_admin() or core.tengo_permiso('filt', 'datos.descargar'),
    'puede_quitar', core.es_super_admin() or core.tengo_permiso('filt', 'ofertadas.eliminar'),
    'nombres', to_jsonb(coalesce(v_nombres, '{}')),
    'nombres_elegidos', exists (select 1 from public.foro_nombres f where f.empresa_id = v_empresa
                                 and coalesce(cardinality(f.nombres), 0) > 0),
    'tope_lista', 300,
    'tope_dia', 2,
    'revisiones_hoy', (select count(*) from public.foro_revisiones r
                        where r.empresa_id = v_empresa and r.fecha = (now() at time zone 'utc')::date),
    'ofertadas', coalesce((select jsonb_agg(jsonb_build_object(
        'codigo', o.codigo,
        'nombre', coalesce(nullif(o.nombre, ''), (select b.nombre from motor.bq_licitaciones b where b.codigo = o.codigo)),
        'estado', o.estado, 'foro_abierto', o.foro_abierto, 'estado_foro', o.estado_foro,
        'menciones', coalesce(o.menciones, 0), 'pendientes', coalesce(o.pendientes, 0),
        'fecha_alta', o.fecha_alta, 'ultima_revision', o.ultima_revision
      ) order by coalesce(o.pendientes, 0) desc, coalesce(o.menciones, 0) desc, o.fecha_alta desc)
      from public.foro_ofertadas o where o.empresa_id = v_empresa), '[]'::jsonb),
    'menciones', coalesce((select jsonb_agg(jsonb_build_object(
        'codigo', a.codigo, 'cliente', a.cliente, 'pregunta', a.pregunta, 'fecha_pregunta', a.fecha_pregunta,
        'pendiente', a.pendiente, 'url_ficha', a.url_ficha, 'fecha_deteccion', a.fecha_deteccion
      ) order by a.pendiente desc, a.fecha_deteccion desc)
      from public.foro_inverso_actuales a
     where a.empresa_id = v_empresa
       and coalesce(left(a.fecha_deteccion, 19), '9999') >= to_char(now() - interval '30 days', 'YYYY-MM-DD"T"HH24:MI:SS')), '[]'::jsonb));
end $$;
revoke all on function core.mp_foros(uuid) from public, anon;
grant execute on function core.mp_foros(uuid) to authenticated;


-- ── Sumar licitaciones a la lista ────────────────────────────────────────────
-- -> {agregadas, ya_estaban, invalidas: [...], sin_cupo: n}
create or replace function core.mp_foros_agregar(p_codigos text[])
returns jsonb
language plpgsql
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa  uuid := core.mp_empresa(null);
  v_limpios  text[];
  v_invalid  text[];
  v_nuevos   text[];
  v_cupo     int;
  v_agregar  text[];
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'datos.descargar')) then
    raise exception 'Su rol no permite revisar foros.' using errcode = '42501';
  end if;
  select array_agg(distinct upper(btrim(c))) filter (where upper(btrim(c)) ~ '^\d+-\d+-[A-Z]+\d+$'),
         array_agg(distinct btrim(c)) filter (where btrim(c) <> '' and upper(btrim(c)) !~ '^\d+-\d+-[A-Z]+\d+$')
    into v_limpios, v_invalid
    from unnest(coalesce(p_codigos, '{}')) c;
  select array_agg(c) into v_nuevos from unnest(coalesce(v_limpios, '{}')) c
   where not exists (select 1 from public.foro_ofertadas o where o.empresa_id = v_empresa and upper(o.codigo) = c);
  v_cupo := greatest(0, 300 - (select count(*) from public.foro_ofertadas where empresa_id = v_empresa));
  v_agregar := (coalesce(v_nuevos, '{}'))[1:v_cupo];
  insert into public.foro_ofertadas (empresa_id, codigo, fecha_alta, nombre)
  select v_empresa, c, now(), (select b.nombre from motor.bq_licitaciones b where upper(b.codigo) = c limit 1)
    from unnest(v_agregar) c
  on conflict (empresa_id, codigo) do nothing;
  return jsonb_build_object(
    'agregadas', coalesce(cardinality(v_agregar), 0),
    'ya_estaban', coalesce(cardinality(v_limpios), 0) - coalesce(cardinality(v_nuevos), 0),
    'invalidas', to_jsonb(coalesce(v_invalid, '{}')),
    'sin_cupo', coalesce(cardinality(v_nuevos), 0) - coalesce(cardinality(v_agregar), 0));
end $$;
revoke all on function core.mp_foros_agregar(text[]) from public, anon;
grant execute on function core.mp_foros_agregar(text[]) to authenticated;


-- ── Quitar de la lista (y sus menciones) ─────────────────────────────────────
create or replace function core.mp_foros_quitar(p_codigos text[])
returns integer
language plpgsql
security definer
set search_path = core, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
  v_n       int;
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'ofertadas.eliminar')) then
    raise exception 'Su rol no permite quitar licitaciones de foros.' using errcode = '42501';
  end if;
  delete from public.foro_inverso_actuales where empresa_id = v_empresa and codigo = any(coalesce(p_codigos, '{}'));
  delete from public.foro_ofertadas where empresa_id = v_empresa and codigo = any(coalesce(p_codigos, '{}'));
  get diagnostics v_n = row_count;
  return v_n;
end $$;
revoke all on function core.mp_foros_quitar(text[]) from public, anon;
grant execute on function core.mp_foros_quitar(text[]) to authenticated;


-- ── Con qué nombres se busca a la empresa (hasta 3) ─────────────────────────
create or replace function core.mp_foros_nombres(p_nombres text[])
returns jsonb
language plpgsql
security definer
set search_path = core, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
  v_limpios text[];
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'datos.descargar')) then
    raise exception 'Su rol no permite revisar foros.' using errcode = '42501';
  end if;
  select (array_agg(n order by o))[1:3] into v_limpios
    from (select distinct on (lower(n)) n, o
            from (select regexp_replace(btrim(x), '\s+', ' ', 'g') as n, o
                    from unnest(coalesce(p_nombres, '{}')) with ordinality t(x, o)) y
           where n <> '' order by lower(n), o) z;
  insert into public.foro_nombres (empresa_id, nombres, actualizado)
  values (v_empresa, coalesce(v_limpios, '{}'), now())
  on conflict (empresa_id) do update set nombres = excluded.nombres, actualizado = now();
  return to_jsonb(coalesce(v_limpios, '{}'));
end $$;
revoke all on function core.mp_foros_nombres(text[]) from public, anon;
grant execute on function core.mp_foros_nombres(text[]) to authenticated;


-- ── Revisión manual ──────────────────────────────────────────────────────────
-- 1) La web la pide: cuenta una revisión de hoy (tope 2 por empresa).
create or replace function core.mp_foros_iniciar_revision()
returns jsonb
language plpgsql
security definer
set search_path = core, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
  v_hoy     int;
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'datos.descargar')) then
    raise exception 'Su rol no permite revisar foros.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtext('foros:' || v_empresa::text));
  select count(*) into v_hoy from public.foro_revisiones
   where empresa_id = v_empresa and fecha = (now() at time zone 'utc')::date;
  if v_hoy >= 2 then
    raise exception 'Ya se hicieron % revisiones manuales hoy y el máximo es 2 por empresa. El barrido nocturno revisa igual toda la lista.', v_hoy
      using errcode = 'P0001';
  end if;
  insert into public.foro_revisiones (empresa_id, fecha) values (v_empresa, (now() at time zone 'utc')::date);
  return jsonb_build_object('restantes', 2 - v_hoy - 1);
end $$;
revoke all on function core.mp_foros_iniciar_revision() from public, anon;
grant execute on function core.mp_foros_iniciar_revision() to authenticated;

-- 2) La función foros-web pregunta, con el token de la persona, para qué
--    empresa revisa, con qué nombres y qué códigos de su lista puede revisar.
--    Exige que hoy se haya contado una revisión (paso 1).
create or replace function core.mp_foros_contexto(p_codigos text[])
returns jsonb
language plpgsql
stable
security definer
set search_path = core, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
  v_nombres text[];
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'datos.descargar')) then
    raise exception 'Su rol no permite revisar foros.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.foro_revisiones r
                  where r.empresa_id = v_empresa and r.fecha = (now() at time zone 'utc')::date) then
    raise exception 'Primero hay que iniciar la revisión.' using errcode = 'P0001';
  end if;
  select f.nombres into v_nombres from public.foro_nombres f where f.empresa_id = v_empresa;
  if coalesce(cardinality(v_nombres), 0) = 0 then
    select array[e.nombre] into v_nombres from core.empresas e where e.id = v_empresa;
  end if;
  return jsonb_build_object(
    'empresa_id', v_empresa,
    'nombres', to_jsonb(coalesce(v_nombres, '{}')),
    'codigos', coalesce((select jsonb_agg(o.codigo) from public.foro_ofertadas o
                          where o.empresa_id = v_empresa and o.codigo = any(coalesce(p_codigos, '{}'))), '[]'::jsonb));
end $$;
revoke all on function core.mp_foros_contexto(text[]) from public, anon;
grant execute on function core.mp_foros_contexto(text[]) to authenticated;

-- 3) La función guarda lo que vio (service_role), igual que el nocturno:
--    p_filas: [{codigo, nombre, estado, foro_abierto, estado_foro, menciones,
--               pendientes, revisada, egresar, hallazgos: [{idp, pregunta,
--               fecha_pregunta, pendiente}], cliente, url_ficha}]
create or replace function public.foros_aplicar_revision(p_empresa uuid, p_filas jsonb)
returns integer
language plpgsql
security definer
set search_path = public, pg_catalog, pg_temp
as $$
declare
  v_ahora text := to_char(now() at time zone 'America/Santiago', 'YYYY-MM-DD"T"HH24:MI:SS');
  f       jsonb;
  v_n     int := 0;
begin
  for f in select * from jsonb_array_elements(coalesce(p_filas, '[]')) loop
    if coalesce((f->>'egresar')::boolean, false) then
      delete from public.foro_inverso_actuales where empresa_id = p_empresa and codigo = f->>'codigo';
      delete from public.foro_ofertadas where empresa_id = p_empresa and codigo = f->>'codigo';
    else
      if coalesce((f->>'revisada')::boolean, false) then
        delete from public.foro_inverso_actuales where empresa_id = p_empresa and codigo = f->>'codigo';
        insert into public.foro_inverso_actuales
          (empresa_id, codigo, cliente, idp, pregunta, fecha_pregunta, pendiente, url_ficha, fecha_deteccion)
        select p_empresa, f->>'codigo', coalesce(f->>'cliente', ''), coalesce(h->>'idp', ''), coalesce(h->>'pregunta', ''),
               coalesce(h->>'fecha_pregunta', ''), coalesce((h->>'pendiente')::boolean, false), coalesce(f->>'url_ficha', ''), v_ahora
          from jsonb_array_elements(coalesce(f->'hallazgos', '[]')) h;
      end if;
      update public.foro_ofertadas
         set nombre = coalesce(nullif(f->>'nombre', ''), nombre),
             estado = coalesce(nullif(f->>'estado', ''), estado),
             foro_abierto = coalesce((f->>'foro_abierto')::boolean, foro_abierto),
             estado_foro = coalesce(f->>'estado_foro', estado_foro),
             menciones = coalesce((f->>'menciones')::int, menciones),
             pendientes = coalesce((f->>'pendientes')::int, pendientes),
             ultima_revision = now()
       where empresa_id = p_empresa and codigo = f->>'codigo';
    end if;
    v_n := v_n + 1;
  end loop;
  delete from public.foro_inverso_actuales
   where empresa_id = p_empresa and left(fecha_deteccion, 19) < to_char(now() - interval '30 days', 'YYYY-MM-DD"T"HH24:MI:SS');
  return v_n;
end $$;
revoke all on function public.foros_aplicar_revision(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.foros_aplicar_revision(uuid, jsonb) to service_role;
