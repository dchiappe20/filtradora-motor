-- filtros_editor.sql — Editor de filtros de la web (09-12-2026).
--
-- Lo nuevo de la pantalla Filtros de MP Reader web:
--   · categorías con orden propio (arrastrar), conjunto (carpeta) y color;
--   · reglas con su diseño en bloques (prefijos / palabras / sufijos, o grupos
--     de una combinación), incluidas las piezas apagadas, para volver a editarlas;
--   · core.mp_filtros_cambios: aplica un lote de cambios (crear, editar, mover,
--     copiar, ordenar, borrar). La web arma cada lote y su inverso, así que el
--     mismo camino sirve para deshacer y rehacer (Ctrl Z / Ctrl Y).
--
-- La sintaxis del texto no cambia (motor.regla_partes): las frases van entre
-- paréntesis, «(tubo de ensayo)», y los derivados se guardan ya expandidos,
-- «(pucio, prepucio, pucios, …)». El escritorio viejo y el motor siguen igual.

alter table public.filtros_categorias add column if not exists orden integer not null default 0;
alter table public.filtros_categorias add column if not exists grupo text;
alter table public.filtros_categorias add column if not exists color smallint;
alter table public.filtros_reglas     add column if not exists diseno jsonb;

-- Orden y color iniciales: por nombre, como se veían hasta hoy. Sólo en las
-- empresas que todavía no ordenan nada (se puede correr de nuevo sin daño).
with x as (
  select id, row_number() over (partition by empresa_id order by nombre) - 1 as k
    from public.filtros_categorias c
   where not exists (select 1 from public.filtros_categorias o
                      where o.empresa_id = c.empresa_id and (o.orden <> 0 or o.color is not null))
)
update public.filtros_categorias c
   set orden = x.k, color = (x.k % 12)::smallint
  from x
 where x.id = c.id;


-- ── Las reglas de la empresa, para la web ────────────────────────────────────
create or replace function core.mp_filtros(p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_uid     uuid := auth.uid();
  v_res     jsonb;
begin
  with apagadas as (
    select item from core.marcas
     where usuario_id = v_uid and tipo = 'ajuste' and modulo = 'filtros_ocultos'
  ), ca as (
    select regla_id, count(distinct codigo) as n from motor.coinc_compra_agil
     where empresa_id = v_empresa group by regla_id
  ), li as (
    select regla_id, count(distinct codigo) as n from motor.coinc_licitaciones
     where empresa_id = v_empresa group by regla_id
  )
  select jsonb_build_object(
    'puede_editar', core.es_super_admin() or core.tengo_permiso('filt', 'filtros.editar'),
    'total', (select count(*) from public.filtros_reglas where empresa_id = v_empresa),
    'categorias', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', c.id,
               'nombre', c.nombre,
               'orden', c.orden,
               'grupo', c.grupo,
               'color', c.color,
               'reglas', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'id', r.id,
                          'texto', r.texto,
                          'diseno', r.diseno,
                          'orden', r.orden,
                          'apagada', r.texto in (select item from apagadas),
                          'ca', coalesce(ca.n, 0),
                          'li', coalesce(li.n, 0),
                          'pendiente', coalesce(rc.pendiente, true),
                          'sin_calce_30', coalesce(rk.ultima, rk.desde) < now() - interval '30 days'
                        ) order by r.orden, r.texto)
                   from public.filtros_reglas r
                   left join ca on ca.regla_id = r.id
                   left join li on li.regla_id = r.id
                   left join motor.reglas_compiladas rc on rc.regla_id = r.id
                   left join motor.reglas_calce rk on rk.regla_id = r.id
                  where r.categoria_id = c.id), '[]'::jsonb)
             ) order by c.orden, c.nombre)
        from public.filtros_categorias c
       where c.empresa_id = v_empresa), '[]'::jsonb))
    into v_res;
  return v_res;
end $$;
revoke all on function core.mp_filtros(uuid) from public, anon;
grant execute on function core.mp_filtros(uuid) to authenticated;


-- ── Un lote de cambios ───────────────────────────────────────────────────────
-- p = {
--   categorias: [{id, nombre, orden, grupo, color}],          crear o cambiar
--   reglas:     [{id, categoria_id, texto, diseno, orden}],   crear o cambiar
--   borrar_reglas: [id], borrar_categorias: [id]
-- }
-- Los id los pone la web (así deshacer un borrado devuelve el mismo id y las
-- coincidencias se recalculan solas). Devuelve cuántas reglas quedan.
create or replace function core.mp_filtros_cambios(p jsonb, p_empresa uuid default null)
returns integer
language plpgsql
security definer
set search_path = core, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  x         jsonb;
  v_id      uuid;
  v_dueno   uuid;
  v_nombre  text;
  v_total   integer;
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'filtros.editar')) then
    raise exception 'Su rol no permite editar los filtros de la empresa.' using errcode = '42501';
  end if;

  -- Categorías nuevas o cambiadas.
  for x in select * from jsonb_array_elements(coalesce(p -> 'categorias', '[]')) loop
    v_id := (x ->> 'id')::uuid;
    v_nombre := upper(btrim(coalesce(x ->> 'nombre', '')));
    if v_nombre = '' then
      raise exception 'La categoría necesita un nombre.' using errcode = 'invalid_parameter_value';
    end if;
    select empresa_id into v_dueno from public.filtros_categorias where id = v_id;
    if found and v_dueno <> v_empresa then
      raise exception 'Esa categoría no es de su empresa.' using errcode = '42501';
    end if;
    insert into public.filtros_categorias as c (id, nombre, empresa_id, orden, grupo, color)
    values (v_id, v_nombre, v_empresa, coalesce((x ->> 'orden')::int, 0),
            nullif(upper(btrim(coalesce(x ->> 'grupo', ''))), ''), (x ->> 'color')::smallint)
    on conflict (id) do update
       set nombre = excluded.nombre, orden = excluded.orden, grupo = excluded.grupo,
           color = coalesce(excluded.color, c.color);
  end loop;

  -- Reglas nuevas, cambiadas o movidas.
  for x in select * from jsonb_array_elements(coalesce(p -> 'reglas', '[]')) loop
    v_id := (x ->> 'id')::uuid;
    if btrim(coalesce(x ->> 'texto', '')) = '' then
      raise exception 'Un filtro quedó vacío.' using errcode = 'invalid_parameter_value';
    end if;
    if not exists (select 1 from public.filtros_categorias
                    where id = (x ->> 'categoria_id')::uuid and empresa_id = v_empresa) then
      raise exception 'La categoría de destino no existe.' using errcode = 'invalid_parameter_value';
    end if;
    select empresa_id into v_dueno from public.filtros_reglas where id = v_id;
    if found and v_dueno <> v_empresa then
      raise exception 'Ese filtro no es de su empresa.' using errcode = '42501';
    end if;
    insert into public.filtros_reglas as r (id, categoria_id, texto, diseno, orden, empresa_id)
    values (v_id, (x ->> 'categoria_id')::uuid, lower(btrim(x ->> 'texto')),
            case when jsonb_typeof(x -> 'diseno') = 'object' then x -> 'diseno' end,
            least(coalesce((x ->> 'orden')::int, 0), 32000)::smallint, v_empresa)
    on conflict (id) do update
       set categoria_id = excluded.categoria_id, texto = excluded.texto,
           diseno = excluded.diseno, orden = excluded.orden;
  end loop;

  delete from public.filtros_reglas
   where empresa_id = v_empresa
     and id in (select (j #>> '{}')::uuid from jsonb_array_elements(coalesce(p -> 'borrar_reglas', '[]')) j);
  delete from public.filtros_categorias
   where empresa_id = v_empresa
     and id in (select (j #>> '{}')::uuid from jsonb_array_elements(coalesce(p -> 'borrar_categorias', '[]')) j);

  if not exists (select 1 from public.filtros_categorias where empresa_id = v_empresa) then
    raise exception 'Tiene que quedar al menos una categoría.' using errcode = 'invalid_parameter_value';
  end if;
  select nombre into v_nombre from public.filtros_categorias
   where empresa_id = v_empresa group by nombre having count(*) > 1 limit 1;
  if found then
    raise exception 'Ya hay una categoría llamada «%».', v_nombre using errcode = 'invalid_parameter_value';
  end if;

  select count(*) into v_total from public.filtros_reglas where empresa_id = v_empresa;
  return v_total;
end $$;
revoke all on function core.mp_filtros_cambios(jsonb, uuid) from public, anon;
grant execute on function core.mp_filtros_cambios(jsonb, uuid) to authenticated;
