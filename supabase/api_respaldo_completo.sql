-- api_respaldo_completo.sql — La API oficial como respaldo completo de Compra Ágil
-- y ajustes de consumo del ticket (plan MP Reader, fase 2, 04-12-2026)
--
-- Contexto: el 03 y 04-12 el buscador del portal falló casi todo el día. La
-- API oficial (prueba_api_compra_agil.sql) sí respondió, pero sólo llevaba a la
-- copia el paso a 2do llamado (respaldo_segundo_llamado.sql). Ahora:
--
-- 1. COTIZACIONES QUE FALTAN. Una cotización abierta que la API conoce y la copia
--    no tiene después de 20 minutos (lo que tarda el portal cuando funciona) se
--    escribe en la copia con sus productos, igual que la escribiría el portal.
--    Si después el portal la trae, la reescribe (borra por código e inserta),
--    así que no se duplica. Sólo con título y productos: el título viene del
--    listado y, para las que se listaron antes de guardarlo, de la ficha.
--
-- 2. FICHA HÍBRIDA. La ficha (productos) se pide a la API SÓLO para esas: las que
--    el portal ya trajo no la necesitan. Era el 64% del consumo del ticket
--    (~4.600 consultas al día); con el portal sano baja a unos pocos cientos.
--
-- 3. LICITACIONES CADA 2 MINUTOS en vez de cada 1 (~420 consultas menos al día).
--    Una licitación tiene días de plazo: un minuto más no se nota.
--
-- 4. LISTADO DE COMPRA ÁGIL DE NOCHE (21:00–07:00) CADA 15 MINUTOS en vez de 5.
--    Casi no se publica; de día sigue cada 5 (es lo que trae el 2do llamado).

-- ── El título de cada cotización ─────────────────────────────────────────────
alter table motor.ca_api add column if not exists nombre text;
alter table motor.ca_api add column if not exists a_copia timestamptz;   -- cuándo se escribió en la copia

create or replace function public.ca_api_guardar_lista(p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  v_nuevas int := 0;
  v_cambiadas int := 0;
  v_llamado2 int := 0;
begin
  with entrada as (
    select distinct on (i->>'codigo')
           i->>'codigo'                                          as codigo,
           nullif(btrim(i->>'nombre'), '')                       as nombre,
           i #>> '{estado,codigo}'                               as estado,
           nullif(i #>> '{convocatoria,estado_convocatoria}', '')::int as llamado,
           motor.ca_api_ts(i #>> '{fechas,fecha_publicacion}')            as publicada,
           motor.ca_api_ts(i #>> '{fechas,fecha_cierre}')                 as cierre,
           motor.ca_api_ts(i #>> '{fechas,fecha_cierre_primer_llamado}')  as cierre_1,
           motor.ca_api_ts(i #>> '{fechas,fecha_cierre_segundo_llamado}') as cierre_2,
           motor.ca_api_ts(i #>> '{fechas,fecha_ultimo_cambio}')          as ultimo_cambio,
           i #>> '{institucion,organismo_comprador}'             as organismo,
           i #>> '{institucion,rut}'                             as rut,
           nullif(i #>> '{institucion,region}', '')::int         as region,
           nullif(i #>> '{montos,monto_disponible_clp}', '')::numeric::bigint as monto,
           nullif(i #>> '{resumen,total_ofertas_recibidas}', '')::int as ofertas
      from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) i
     where coalesce(i->>'codigo', '') <> ''
     order by i->>'codigo', motor.ca_api_ts(i #>> '{fechas,fecha_ultimo_cambio}') desc nulls last
  ), escrito as (
    insert into motor.ca_api as a
           (codigo, nombre, estado, llamado, publicada, cierre, cierre_1, cierre_2, ultimo_cambio,
            organismo, rut, region, monto, ofertas, llamado2_desde)
    select codigo, nombre, estado, llamado, publicada, cierre, cierre_1, cierre_2, ultimo_cambio,
           organismo, rut, region, monto, ofertas,
           case when llamado = 2 then now() end
      from entrada
    on conflict (codigo) do update
       set nombre         = coalesce(excluded.nombre, a.nombre),
           estado         = excluded.estado,
           llamado        = excluded.llamado,
           publicada      = excluded.publicada,
           cierre         = excluded.cierre,
           cierre_1       = excluded.cierre_1,
           cierre_2       = excluded.cierre_2,
           ultimo_cambio  = excluded.ultimo_cambio,
           organismo      = excluded.organismo,
           rut            = excluded.rut,
           region         = excluded.region,
           monto          = excluded.monto,
           ofertas        = excluded.ofertas,
           visto_ultimo   = now(),
           veces_cambiada = a.veces_cambiada
                            + case when excluded.ultimo_cambio is distinct from a.ultimo_cambio
                                   then 1 else 0 end,
           llamado2_desde = coalesce(a.llamado2_desde,
                                     case when excluded.llamado = 2 then now() end)
    returning (xmax = 0) as nueva
  )
  select count(*) filter (where nueva), count(*) filter (where not nueva)
    into v_nuevas, v_cambiadas
    from escrito;

  v_llamado2 := motor.ca_api_pasar_segundo_llamado(
    array(select i->>'codigo' from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) i
           where i #>> '{convocatoria,estado_convocatoria}' = '2'));

  return jsonb_build_object('nuevas', v_nuevas, 'cambiadas', v_cambiadas, 'a_segundo_llamado', v_llamado2);
end $$;
revoke all on function public.ca_api_guardar_lista(jsonb) from public, anon, authenticated;
grant execute on function public.ca_api_guardar_lista(jsonb) to service_role;


-- ── Cuáles faltan: abiertas que el portal no trajo en 20 minutos ────────────
create or replace function motor.ca_api_faltantes()
returns setof motor.ca_api
language sql
stable
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
  select a.*
    from motor.ca_api a
   where a.estado = 'publicada'
     and a.publicada >= (now() at time zone 'America/Santiago') - interval '30 days'
     and coalesce(a.cierre_2, a.cierre_1, a.cierre) > (now() at time zone 'America/Santiago')
     and a.visto_primero < now() - interval '20 minutes'
     and not exists (select 1 from public.compra_agil c
                      where c.empresa_id is null and c.numero_adquisicion = a.codigo);
$$;
revoke all on function motor.ca_api_faltantes() from public, anon, authenticated;

create or replace function public.ca_api_sin_detalle(p_limite int default 80)
returns text[]
language sql
stable
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
  select coalesce(array_agg(codigo), '{}')
    from (select f.codigo
            from motor.ca_api_faltantes() f
           -- Sin título: se bajaron antes del 04-12; la ficha lo trae, se pide otra vez.
           where (f.detalle_en is null or f.nombre is null) and f.detalle_fallos < 3
             and (select coalesce(sum(consultas), 0) from motor.consumo_ticket
                   where dia = (now() at time zone 'UTC')::date) < 7000
           order by f.publicada desc
           limit greatest(coalesce(p_limite, 80), 0)) x;
$$;
revoke all on function public.ca_api_sin_detalle(int) from public, anon, authenticated;
grant execute on function public.ca_api_sin_detalle(int) to service_role;


-- ── Escribir en la copia las que faltan (con productos) ──────────────────────
-- Mismo formato que el portal: fechas «YYYY-MM-DD HH24:MI», «1er/2do llamado»,
-- fecha_cierre = cierre del 1er llamado, una fila por producto.
create or replace function motor.ca_api_a_copia()
returns int
language plpgsql
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
declare
  v_cods text[];
  v_n    int;
begin
  select array_agg(codigo) into v_cods
    from motor.ca_api_faltantes()
   where nombre is not null and productos is not null and jsonb_array_length(productos) > 0;
  if coalesce(cardinality(v_cods), 0) = 0 then
    return 0;
  end if;

  insert into public.compra_agil (
    numero_adquisicion, nombre_adquisicion, organismo, rut_organismo,
    fecha_publicacion, fecha_cierre, fecha_cierre_1er_llamado, fecha_cierre_2do_llamado,
    llamado, cantidad, descripcion_producto, nombre_producto, empresa_id, actualizado, actualizado_en)
  select a.codigo, a.nombre, a.organismo, a.rut,
         to_char(a.publicada, 'YYYY-MM-DD HH24:MI'),
         to_char(coalesce(a.cierre_1, a.cierre), 'YYYY-MM-DD HH24:MI'),
         to_char(a.cierre_1, 'YYYY-MM-DD HH24:MI'),
         to_char(a.cierre_2, 'YYYY-MM-DD HH24:MI'),
         case when a.llamado = 2 then '2do llamado' else '1er llamado' end,
         nullif(btrim(p.prod->>'cantidad'), ''),
         nullif(btrim(p.prod->>'descripcion'), ''),
         nullif(btrim(p.prod->>'nombre'), ''),
         null, now(), now()
    from motor.ca_api a
   cross join lateral jsonb_array_elements(a.productos) with ordinality p(prod, ord)
   where a.codigo = any(v_cods)
   order by a.codigo, p.ord;
  get diagnostics v_n = row_count;

  update motor.ca_api set a_copia = now() where codigo = any(v_cods);
  insert into motor.coinc_bitacora (tipo, detalle)
  values ('api_a_copia', jsonb_build_object('cotizaciones', cardinality(v_cods), 'filas', v_n));
  return v_n;
end $$;
revoke all on function motor.ca_api_a_copia() from public, anon, authenticated;

-- Al cerrar cada pasada de la función compra-agil-api: lo de siempre y, al final,
-- escribir en la copia las que ya tienen ficha.
create or replace function public.ca_api_cerrar_corrida(
  p_detalles jsonb,
  p_cursor   timestamp,
  p_corrida  jsonb
)
returns int
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  v_pendientes int;
  v_a_copia    int;
begin
  update motor.ca_api a
     set detalle_en = now(),
         nombre     = coalesce(nullif(btrim(d->>'nombre'), ''), a.nombre),
         productos  = (
           select coalesce(jsonb_agg(jsonb_build_object(
                    'nombre',      p->>'nombre',
                    'descripcion', p->>'descripcion',
                    'cantidad',    p->'cantidad',
                    'unidad',      p->>'unidad_medida')), '[]'::jsonb)
             from jsonb_array_elements(coalesce(d->'productos', '[]'::jsonb)) p)
    from jsonb_array_elements(coalesce(p_detalles, '[]'::jsonb)) d
   where a.codigo = d->>'codigo' and coalesce((d->>'fallo')::boolean, false) = false;

  update motor.ca_api a
     set detalle_fallos = a.detalle_fallos + 1
    from jsonb_array_elements(coalesce(p_detalles, '[]'::jsonb)) d
   where a.codigo = d->>'codigo' and coalesce((d->>'fallo')::boolean, false);

  if p_cursor is not null then
    update motor.ca_api_estado set cursor = greatest(coalesce(cursor, p_cursor), p_cursor) where id = 1;
  end if;

  v_a_copia := motor.ca_api_a_copia();

  select count(*) into v_pendientes
    from motor.ca_api_faltantes() f
   where f.detalle_en is null and f.detalle_fallos < 3;

  insert into motor.ca_api_corridas (detalle)
  values (coalesce(p_corrida, '{}'::jsonb)
          || jsonb_build_object('pendientes_al_cerrar', v_pendientes, 'filas_a_copia', v_a_copia));

  delete from motor.ca_api where visto_ultimo < now() - interval '30 days';
  delete from motor.ca_portal where visto_ultimo < now() - interval '30 days';
  delete from motor.ca_api_corridas where inicio < now() - interval '30 days';

  return v_pendientes;
end $$;
revoke all on function public.ca_api_cerrar_corrida(jsonb, timestamp, jsonb) from public, anon, authenticated;
grant execute on function public.ca_api_cerrar_corrida(jsonb, timestamp, jsonb) to service_role;


-- ── De noche, cada 15 minutos ────────────────────────────────────────────────
create or replace function motor.disparar_ca_api_prueba()
returns text
language plpgsql
security definer
set search_path = motor, extensions, vault, public
as $$
declare
  ahora_cl timestamp := now() at time zone 'America/Santiago';
  secreto  text;
  req      bigint;
begin
  -- El cron corre a los :03, :08, :13…; de 21:00 a 07:00 sólo a los :03, :18,
  -- :33 y :48 (los minutos cuyo resto en 15 es menor que 5).
  if (extract(hour from ahora_cl) >= 21 or extract(hour from ahora_cl) < 7)
     and extract(minute from ahora_cl)::int % 15 >= 5 then
    return 'de noche: cada 15 minutos';
  end if;

  select decrypted_secret into secreto
    from vault.decrypted_secrets where name = 'compra_agil_reciente_secreto';
  if secreto is null then
    raise exception 'Falta compra_agil_reciente_secreto en el Vault.';
  end if;

  select net.http_post(
    url     := 'https://tbvqpsearfgazjnqvrng.supabase.co/functions/v1/compra-agil-api',
    body    := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secreto', secreto),
    timeout_milliseconds := 10000
  ) into req;
  return 'disparado';
end $$;
revoke all on function motor.disparar_ca_api_prueba() from public, anon, authenticated;


-- ── Licitaciones cada 2 minutos ──────────────────────────────────────────────
create or replace function motor.disparar_licitaciones_reciente(p_forzar boolean default false)
returns text
language plpgsql
security definer
set search_path = motor, extensions, vault, public
as $$
declare
  ahora_cl timestamp := now() at time zone 'America/Santiago';
  secreto  text;
  req      bigint;
begin
  -- La bitácora de disparos crece con estas funciones (una fila por minuto):
  -- una vez por hora se sueltan las de más de una semana.
  if extract(minute from ahora_cl) = 0 then
    delete from motor.barrido_disparos
     where archivo in ('licitaciones-reciente', 'compra-agil-reciente')
       and pedido_en < now() - interval '7 days';
  end if;

  -- 07:00 a 21:00 de Chile, cuando se publica casi todo. La hora se mira aquí y
  -- no en el cron porque Chile cambia de huso dos veces al año.
  if not p_forzar and (extract(hour from ahora_cl) < 7 or extract(hour from ahora_cl) >= 21) then
    return 'fuera de horario';
  end if;

  -- Cada 2 minutos (04-12-2026, para ahorrar ticket): el cron sigue cada minuto
  -- y aquí se salta uno de cada dos.
  if not p_forzar and extract(minute from ahora_cl)::int % 2 = 1 then
    return 'cada 2 minutos';
  end if;

  -- Mientras el barrido nocturno o una descarga por rango escriben la misma
  -- tabla, no (y además usan el mismo ticket, que no aguanta más de 3 a la vez).
  if exists (select 1 from public.descarga_estado
              where modulo = 'licitaciones' and estado = 'corriendo'
                and actualizado > now() - interval '15 minutes') then
    return 'hay un barrido de GitHub escribiendo: se salta esta pasada';
  end if;

  select decrypted_secret into secreto
    from vault.decrypted_secrets where name = 'licitaciones_reciente_secreto';
  if secreto is null then
    raise exception 'Falta licitaciones_reciente_secreto en el Vault: vuelve a ejecutar sql_licitaciones_reciente.sql.';
  end if;

  select net.http_post(
    url     := 'https://tbvqpsearfgazjnqvrng.supabase.co/functions/v1/licitaciones-reciente',
    body    := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secreto', secreto),
    timeout_milliseconds := 10000
  ) into req;

  insert into motor.barrido_disparos (archivo, ranura, request_id)
    values ('licitaciones-reciente', null, req);
  return 'disparado';
end $$;
