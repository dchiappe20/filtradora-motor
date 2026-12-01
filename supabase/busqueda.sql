-- busqueda.sql — Base de búsqueda para filtrar en la base (plan MP Reader web, punto 3, fase 3a)
--
-- Hoy cada PC descarga la copia entera (public.compra_agil y public.licitaciones,
-- una fila por producto con los datos de la cotización repetidos) y filtra con
-- `processor.filtrar_licitaciones`. Para filtrar aquí hace falta lo mismo en la
-- base, ya preparado:
--
--   · Una fila por cotización o licitación (motor.bq_compra_agil,
--     motor.bq_licitaciones) y una por producto (…_prod, …_item).
--   · En cada producto, `texto`: la fila completa tal como la arma el filtro de
--     Python (todas las columnas de la copia, en el mismo orden, separadas por un
--     espacio, en minúsculas y sin á é í ó ú). Una regla de varias palabras tiene
--     que calzar entera dentro de UNA fila, igual que hoy, por eso el texto de la
--     cotización va repetido en cada producto.
--   · Dos índices sobre `texto`: palabras enteras (texto completo, modo
--     «simple»: sin quitar palabras frecuentes ni reducir a la raíz) y
--     fragmentos de 3 letras (pg_trgm), que sirven también para los comodines
--     al comienzo («*sedimentacion») y para las expresiones regulares.
--
-- Se llena sola: `motor.bq_sincronizar()` corre cada minuto y rehace sólo las
-- cotizaciones y licitaciones que cambiaron en la copia (columna `actualizado`)
-- y borra las que ya no están. No usa triggers: la copia la escriben el motor en
-- Python y dos funciones de Supabase, y no se toca nada de eso.
--
-- Nada de esto lo ve todavía la app: es la base de las fases 3b (reglas) y 3c
-- (coincidencias). Las tablas no se pueden leer desde la app (RLS sin políticas).

create extension if not exists pg_trgm with schema extensions;


-- ── Texto normalizado, igual que processor.py ────────────────────────────────
-- `str.lower()` y luego sólo á é í ó ú → a e i o u (la ñ y la ü se quedan: así
-- lo hace hoy `filtrar_licitaciones`). Cualquier cambio aquí tiene que ir
-- también en Python y en la prueba de equivalencia (fase 3b).
create or replace function motor.bq_norm(p text)
returns text
language sql
immutable
parallel safe
set search_path = pg_catalog
as $$
  select translate(lower(coalesce(p, '')), 'áéíóú', 'aeiou');
$$;


-- ── Compra Ágil ──────────────────────────────────────────────────────────────
create table if not exists motor.bq_compra_agil (
  codigo        text primary key,
  nombre        text,
  organismo     text,
  rut           text,
  publicada     text,
  cierre        text,
  cierre_1      text,
  cierre_2      text,
  llamado       text,
  sincronizado  timestamptz not null default now()
);

create table if not exists motor.bq_compra_agil_prod (
  codigo       text     not null references motor.bq_compra_agil(codigo) on delete cascade,
  n            smallint not null,
  nombre       text,
  descripcion  text,
  cantidad     text,
  texto        text     not null,
  primary key (codigo, n)
);
create index if not exists bq_ca_prod_palabras_idx on motor.bq_compra_agil_prod
  using gin (to_tsvector('simple'::regconfig, texto));
create index if not exists bq_ca_prod_trgm_idx on motor.bq_compra_agil_prod
  using gin (texto extensions.gin_trgm_ops);


-- ── Licitaciones ─────────────────────────────────────────────────────────────
create table if not exists motor.bq_licitaciones (
  codigo        text primary key,
  nombre        text,
  organismo     text,
  rut           text,
  publicada     text,
  cierre        text,
  sincronizado  timestamptz not null default now()
);

create table if not exists motor.bq_licitaciones_item (
  codigo          text     not null references motor.bq_licitaciones(codigo) on delete cascade,
  n               smallint not null,
  descripcion     text,
  cantidad        text,
  texto_filtrado  text,
  texto           text     not null,
  primary key (codigo, n)
);
create index if not exists bq_lic_item_palabras_idx on motor.bq_licitaciones_item
  using gin (to_tsvector('simple'::regconfig, texto));
create index if not exists bq_lic_item_trgm_idx on motor.bq_licitaciones_item
  using gin (texto extensions.gin_trgm_ops);


-- ── Estado de la sincronización ──────────────────────────────────────────────
create table if not exists motor.bq_estado (
  tabla       text primary key,          -- 'compra_agil' | 'licitaciones'
  marca       timestamptz,               -- el `actualizado` más nuevo ya procesado
  ultima      timestamptz,
  detalle     jsonb
);

alter table motor.bq_compra_agil       enable row level security;
alter table motor.bq_compra_agil_prod  enable row level security;
alter table motor.bq_licitaciones      enable row level security;
alter table motor.bq_licitaciones_item enable row level security;
alter table motor.bq_estado            enable row level security;
revoke all on motor.bq_compra_agil, motor.bq_compra_agil_prod, motor.bq_licitaciones,
              motor.bq_licitaciones_item, motor.bq_estado
  from anon, authenticated;


-- ── Sincronizar desde la copia ───────────────────────────────────────────────
-- Rehace las cotizaciones y licitaciones con alguna fila de la copia tocada
-- después de la marca (con 2 minutos de solape: una escritura que terminó
-- tarde pudo dejar un `actualizado` anterior a la marca), y borra las que ya no
-- están en la copia. Con p_completa rehace todo.
--
-- El orden de las columnas en `texto` es el de `datos_nube.MAPEO_COMPRA_AGIL` y
-- `MAPEO_LICITACIONES` en la app: si cambia allá, cambia aquí.
create or replace function motor.bq_sincronizar(p_completa boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
declare
  t0          timestamptz := clock_timestamp();
  v_marca     timestamptz;
  v_nueva     timestamptz;
  v_ca_cods   text[];
  v_lic_cods  text[];
  v_ca_borr   int;
  v_lic_borr  int;
  v_ca_prod   int;
  v_lic_item  int;
  v_res       jsonb;
begin
  -- Una sola a la vez: si una pasada se alarga, la siguiente se salta.
  if not pg_try_advisory_xact_lock(hashtext('motor.bq_sincronizar')) then
    return jsonb_build_object('saltada', true);
  end if;

  ---------------------------------------------------------------- Compra Ágil
  select marca into v_marca from motor.bq_estado where tabla = 'compra_agil';
  select max(actualizado) into v_nueva from public.compra_agil where empresa_id is null;

  if p_completa or v_marca is null then
    select array_agg(distinct numero_adquisicion) into v_ca_cods
      from public.compra_agil where empresa_id is null and numero_adquisicion is not null;
  else
    select array_agg(distinct numero_adquisicion) into v_ca_cods
      from public.compra_agil
     where empresa_id is null and numero_adquisicion is not null
       and actualizado > v_marca - interval '2 minutes';
  end if;
  v_ca_cods := coalesce(v_ca_cods, '{}');

  -- Las que ya no están en la copia. Con EXCEPT (una pasada con hash, ~20 ms)
  -- y no con NOT EXISTS, que hacía una búsqueda por código (~500 ms).
  delete from motor.bq_compra_agil
   where codigo in (select codigo from motor.bq_compra_agil
                    except
                    select numero_adquisicion from public.compra_agil where empresa_id is null);
  get diagnostics v_ca_borr = row_count;

  -- Las que cambiaron: se rehacen enteras (cabecera y productos).
  delete from motor.bq_compra_agil where codigo = any(v_ca_cods);

  insert into motor.bq_compra_agil
         (codigo, nombre, organismo, rut, publicada, cierre, cierre_1, cierre_2, llamado)
  select distinct on (numero_adquisicion)
         numero_adquisicion, nombre_adquisicion, organismo, rut_organismo,
         fecha_publicacion, fecha_cierre, fecha_cierre_1er_llamado,
         fecha_cierre_2do_llamado, llamado
    from public.compra_agil
   where empresa_id is null and numero_adquisicion = any(v_ca_cods)
   order by numero_adquisicion, id;

  insert into motor.bq_compra_agil_prod (codigo, n, nombre, descripcion, cantidad, texto)
  select numero_adquisicion,
         row_number() over (partition by numero_adquisicion order by id),
         nombre_producto, descripcion_producto, cantidad,
         motor.bq_norm(array_to_string(array[
           coalesce(numero_adquisicion, ''), coalesce(nombre_adquisicion, ''),
           coalesce(organismo, ''), coalesce(rut_organismo, ''),
           coalesce(fecha_publicacion, ''), coalesce(fecha_cierre, ''),
           coalesce(fecha_cierre_1er_llamado, ''), coalesce(fecha_cierre_2do_llamado, ''),
           coalesce(llamado, ''), coalesce(cantidad, ''),
           coalesce(descripcion_producto, ''), coalesce(nombre_producto, '')], ' '))
    from public.compra_agil
   where empresa_id is null and numero_adquisicion = any(v_ca_cods);
  get diagnostics v_ca_prod = row_count;

  insert into motor.bq_estado as e (tabla, marca, ultima)
  values ('compra_agil', coalesce(v_nueva, v_marca), now())
  on conflict (tabla) do update
     set marca = greatest(coalesce(e.marca, excluded.marca), excluded.marca),
         ultima = now();

  --------------------------------------------------------------- Licitaciones
  select marca into v_marca from motor.bq_estado where tabla = 'licitaciones';
  select max(actualizado) into v_nueva from public.licitaciones where empresa_id is null;

  if p_completa or v_marca is null then
    select array_agg(distinct numero_adquisicion) into v_lic_cods
      from public.licitaciones where empresa_id is null and numero_adquisicion is not null;
  else
    select array_agg(distinct numero_adquisicion) into v_lic_cods
      from public.licitaciones
     where empresa_id is null and numero_adquisicion is not null
       and actualizado > v_marca - interval '2 minutes';
  end if;
  v_lic_cods := coalesce(v_lic_cods, '{}');

  delete from motor.bq_licitaciones
   where codigo in (select codigo from motor.bq_licitaciones
                    except
                    select numero_adquisicion from public.licitaciones where empresa_id is null);
  get diagnostics v_lic_borr = row_count;

  delete from motor.bq_licitaciones where codigo = any(v_lic_cods);

  insert into motor.bq_licitaciones (codigo, nombre, organismo, rut, publicada, cierre)
  select distinct on (numero_adquisicion)
         numero_adquisicion, nombre_adquisicion, organismo, rut_organismo,
         fecha_publicacion, fecha_cierre
    from public.licitaciones
   where empresa_id is null and numero_adquisicion = any(v_lic_cods)
   order by numero_adquisicion, id;

  insert into motor.bq_licitaciones_item (codigo, n, descripcion, cantidad, texto_filtrado, texto)
  select numero_adquisicion,
         row_number() over (partition by numero_adquisicion order by id),
         descripcion_producto, cantidad, texto_filtrado,
         motor.bq_norm(array_to_string(array[
           coalesce(numero_adquisicion, ''), coalesce(nombre_adquisicion, ''),
           coalesce(organismo, ''), coalesce(rut_organismo, ''),
           coalesce(fecha_publicacion, ''), coalesce(fecha_cierre, ''),
           coalesce(cantidad, ''), coalesce(descripcion_producto, ''),
           coalesce(texto_filtrado, '')], ' '))
    from public.licitaciones
   where empresa_id is null and numero_adquisicion = any(v_lic_cods);
  get diagnostics v_lic_item = row_count;

  insert into motor.bq_estado as e (tabla, marca, ultima)
  values ('licitaciones', coalesce(v_nueva, v_marca), now())
  on conflict (tabla) do update
     set marca = greatest(coalesce(e.marca, excluded.marca), excluded.marca),
         ultima = now();

  v_res := jsonb_build_object(
    'compra_agil',  jsonb_build_object('rehechas', cardinality(v_ca_cods),  'productos', v_ca_prod,  'borradas', v_ca_borr),
    'licitaciones', jsonb_build_object('rehechas', cardinality(v_lic_cods), 'items', v_lic_item, 'borradas', v_lic_borr),
    'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));

  update motor.bq_estado set detalle = v_res where tabla in ('compra_agil', 'licitaciones');
  return v_res;
end $$;

revoke all on function motor.bq_sincronizar(boolean) from public, anon, authenticated;

-- Cada minuto (Licitaciones entra cada minuto; Compra Ágil cada 5).
-- select cron.schedule('bq-sincronizar', '* * * * *', $$ select motor.bq_sincronizar() $$);
