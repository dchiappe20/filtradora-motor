-- salud_barridos.sql — Aviso cuando los datos dejan de llegar (plan MP Reader, fase 1)
--
-- El 03 y 04-12-2026 el buscador del portal respondió 504 casi todo el día y
-- nadie lo supo hasta que reclamó un cliente. Esto lo detecta mirando el
-- RESULTADO (¿siguen entrando datos?) y no cada proceso por separado: así avisa
-- venga de donde venga la falla (portal caído, Action cortado, función rota).
--
-- Chequeos (cada 10 minutos, `motor.salud_revisar()`):
--   · compra_agil_nuevas   L-V 09:00–20:00: la cotización publicada más nueva de
--                          la copia tiene más de 60 minutos.
--   · licitaciones_nuevas  L-V 09:00–19:00: la licitación más nueva tiene más
--                          de 90 minutos.
--   · api_compra_agil      siempre: la API oficial no corre hace más de 20
--                          minutos o sus 3 últimas pasadas fallaron.
--   · base_de_busqueda     siempre: la sincronización de cada minuto no corre
--                          hace más de 10 minutos.
-- Fuera de horario un chequeo no cambia de estado (de noche y el fin de semana
-- casi no se publica). Un feriado puede dar un aviso falso: se nota en el texto.
--
-- Avisos por correo a soporte@rendapps.cl (`motor.salud_config.para`), desde
-- contacto@rendapps.cl, por la cola de correos programados de Themein:
--   · al pasar a falla, con la causa probable y qué revisar;
--   · cada 6 horas mientras siga fallando;
--   · al recuperarse.
-- `motor.salud_config.correos` en false deja todo funcionando pero sin enviar
-- (activado el 04-12-2026).

create table if not exists motor.salud_config (
  id      int primary key default 1 check (id = 1),
  correos boolean not null default false,
  para    text[] not null default '{soporte@rendapps.cl}'
);
insert into motor.salud_config (id) values (1) on conflict do nothing;

create table if not exists motor.salud_chequeos (
  clave         text primary key,
  nombre        text not null,
  estado        text not null default 'ok' check (estado in ('ok', 'falla')),
  desde         timestamptz not null default now(),
  revisado      timestamptz,
  detalle       text,
  ultimo_aviso  timestamptz
);

create table if not exists motor.salud_bitacora (
  id      bigint generated always as identity primary key,
  en      timestamptz not null default now(),
  clave   text not null,
  estado  text not null,
  detalle text,
  correo  boolean not null default false
);

alter table motor.salud_config    enable row level security;
alter table motor.salud_chequeos  enable row level security;
alter table motor.salud_bitacora  enable row level security;
revoke all on motor.salud_config, motor.salud_chequeos, motor.salud_bitacora from anon, authenticated;


-- ── Feriados: no son días hábiles (08-12-2026) ──────────────────────────────
-- En feriado casi no se publica (el 08-12-2026 hubo 45 licitaciones contra
-- ~1.500 un día normal) y el chequeo avisaba falla y recuperación a cada rato.
-- Agregar los feriados de cada año nuevo.
create table if not exists motor.feriados (fecha date primary key, nombre text not null);
alter table motor.feriados enable row level security;
revoke all on motor.feriados from anon, authenticated;
insert into motor.feriados (fecha, nombre) values
  ('2026-12-08', 'Inmaculada Concepción'), ('2026-12-25', 'Navidad'),
  ('2027-01-01', 'Año Nuevo'), ('2027-03-26', 'Viernes Santo'), ('2027-03-27', 'Sábado Santo'),
  ('2027-05-01', 'Día del Trabajo'), ('2027-05-21', 'Glorias Navales'), ('2027-06-21', 'Pueblos Indígenas'),
  ('2027-06-28', 'San Pedro y San Pablo'), ('2027-07-16', 'Virgen del Carmen'), ('2027-08-15', 'Asunción de la Virgen'),
  ('2027-09-17', 'Feriado adicional Fiestas Patrias'), ('2027-09-18', 'Independencia Nacional'),
  ('2027-09-19', 'Glorias del Ejército'), ('2027-10-11', 'Encuentro de Dos Mundos'),
  ('2027-10-31', 'Iglesias Evangélicas y Protestantes'), ('2027-11-01', 'Todos los Santos'),
  ('2027-12-08', 'Inmaculada Concepción'), ('2027-12-25', 'Navidad')
on conflict do nothing;


-- ── Qué dice cada chequeo ahora ──────────────────────────────────────────────
-- aplica = false: fuera de su horario (no cambia el estado).
create or replace function motor.salud_medir()
returns table (clave text, nombre text, aplica boolean, falla boolean, detalle text)
language plpgsql
stable
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
declare
  cl        timestamp := now() at time zone 'America/Santiago';
  habil     boolean := extract(isodow from cl) <= 5
                       and not exists (select 1 from motor.feriados f where f.fecha = cl::date);
  hora      numeric := extract(hour from cl) + extract(minute from cl) / 60.0;
  v_ca      timestamp;
  v_lic     timestamp;
  v_api     timestamptz;
  v_api_mal int;
  v_bq      timestamptz;
begin
  select max(motor.ca_api_ts(fecha_publicacion)) into v_ca
    from public.compra_agil where empresa_id is null;
  clave := 'compra_agil_nuevas';
  nombre := 'Compra Ágil: cotizaciones nuevas';
  aplica := habil and hora >= 9 and hora < 20;
  falla := v_ca is null or cl - v_ca > interval '60 minutes';
  detalle := format('La cotización más nueva de la copia se publicó a las %s (hace %s min).',
                    to_char(v_ca, 'HH24:MI "del" DD-MM'), round(extract(epoch from cl - v_ca) / 60));
  return next;

  select max(motor.ca_api_ts(fecha_publicacion)) into v_lic
    from public.licitaciones where empresa_id is null;
  clave := 'licitaciones_nuevas';
  nombre := 'Licitaciones: publicaciones nuevas';
  aplica := habil and hora >= 9 and hora < 19;
  falla := v_lic is null or cl - v_lic > interval '90 minutes';
  detalle := format('La licitación más nueva de la copia se publicó a las %s (hace %s min).',
                    to_char(v_lic, 'HH24:MI "del" DD-MM'), round(extract(epoch from cl - v_lic) / 60));
  return next;

  if to_regclass('motor.ca_api_corridas') is not null then
    select max(c.inicio) into v_api from motor.ca_api_corridas c;
    select count(*) into v_api_mal
      from (select c.detalle as d from motor.ca_api_corridas c order by c.id desc limit 3) x
     where d ? 'fallo' or coalesce((d->>'paginas')::int, 0) = 0;
    clave := 'api_compra_agil';
    nombre := 'API oficial de Compra Ágil';
    aplica := true;
    falla := v_api is null or now() - v_api > interval '20 minutes' or v_api_mal = 3;
    detalle := case
      when v_api is null then 'La API oficial nunca ha corrido.'
      when now() - v_api > interval '20 minutes'
        then format('La API oficial no corre desde las %s.', to_char(v_api at time zone 'America/Santiago', 'HH24:MI'))
      when v_api_mal = 3 then 'Las 3 últimas consultas a la API oficial fallaron (¿ticket anulado o API caída?).'
      else 'La API oficial responde.' end;
    return next;
  end if;

  select max(e.ultima) into v_bq from motor.bq_estado e;
  clave := 'base_de_busqueda';
  nombre := 'Filtrado en la base';
  aplica := true;
  falla := v_bq is null or now() - v_bq > interval '10 minutes';
  detalle := format('La sincronización de cada minuto corrió por última vez a las %s.',
                    to_char(v_bq at time zone 'America/Santiago', 'HH24:MI'));
  return next;
end $$;


-- Causa probable y qué revisar, para el correo.
create or replace function motor.salud_consejo(p_clave text)
returns text
language sql
immutable
set search_path = pg_catalog
as $$
  select case p_clave
    when 'compra_agil_nuevas' then
      'Causa probable: el buscador del portal de Mercado Público no responde (pasó el 03 y 04-12) '
      || 'o el barrido de cada 5 minutos dejó de correr. El paso a 2do llamado sigue llegando por la '
      || 'API oficial, pero las cotizaciones NUEVAS no. Revisa los registros de la función '
      || 'compra-agil-reciente en Supabase y los Actions del motor.'
    when 'licitaciones_nuevas' then
      'Causa probable: la API de licitaciones no responde o el ticket llegó a su tope diario. '
      || 'Revisa la función licitaciones-reciente en Supabase y motor.consumo_ticket_diario.'
    when 'api_compra_agil' then
      'Causa probable: el ticket fue anulado o cambió, la API oficial está caída o la función '
      || 'compra-agil-api no se está llamando. Revisa motor.ca_api_corridas y los secretos de las funciones.'
    when 'base_de_busqueda' then
      'Causa probable: el trabajo bq-sincronizar de pg_cron está fallando o tardando. '
      || 'Revisa cron.job_run_details y motor.coinc_bitacora.'
    else '' end;
$$;


-- Encola un correo a los super_admin por la cola de Themein (sql/132).
create or replace function motor.salud_correo(p_asunto text, p_cuerpo text)
returns boolean
language plpgsql
security definer
set search_path = motor, core, public, pg_catalog, pg_temp
as $$
declare
  v_quien uuid;
  v_para  text[];
begin
  select case when correos then para end into v_para from motor.salud_config where id = 1;
  if coalesce(cardinality(v_para), 0) = 0 then
    return false;
  end if;
  select id into v_quien from core.usuarios
   where rol = 'super_admin' order by (email ilike '%@rendapps.cl') desc, email limit 1;
  if v_quien is null then
    return false;
  end if;
  insert into core.correos_programados (buzon, creado_por, enviar_en, datos)
  values ('contacto@rendapps.cl', v_quien, now(),
          jsonb_build_object('para', to_jsonb(v_para), 'asunto', p_asunto, 'cuerpo_texto', p_cuerpo));
  return true;
end $$;


-- ── Cada 10 minutos ──────────────────────────────────────────────────────────
create or replace function motor.salud_revisar()
returns jsonb
language plpgsql
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
declare
  m       record;
  ant     motor.salud_chequeos;
  v_hora  text := to_char(now() at time zone 'America/Santiago', 'HH24:MI');
  v_cuerpo text;
  v_envio boolean;
  v_res   jsonb := '[]';
begin
  for m in select * from motor.salud_medir() loop
    select * into ant from motor.salud_chequeos where clave = m.clave;
    if not found then
      insert into motor.salud_chequeos (clave, nombre) values (m.clave, m.nombre)
      returning * into ant;
    end if;

    update motor.salud_chequeos
       set nombre = m.nombre, revisado = now(), detalle = case when m.aplica then m.detalle else detalle end
     where clave = m.clave;

    if not m.aplica then
      continue;
    end if;

    if m.falla and ant.estado = 'ok' then
      v_cuerpo := format(E'%s\n\n%s\n\n%s\n\nRevisado a las %s (hora de Chile). Si hoy es feriado, puede ser normal.\n\n— Aviso automático del motor de MP Reader',
                         m.nombre || ': dejaron de llegar datos.', m.detalle, motor.salud_consejo(m.clave), v_hora);
      v_envio := motor.salud_correo('MP Reader · Falla: ' || m.nombre, v_cuerpo);
      update motor.salud_chequeos set estado = 'falla', desde = now(),
             ultimo_aviso = case when v_envio then now() else ultimo_aviso end
       where clave = m.clave;
      insert into motor.salud_bitacora (clave, estado, detalle, correo) values (m.clave, 'falla', m.detalle, v_envio);
      v_res := v_res || jsonb_build_object(m.clave, 'pasa a falla');

    elsif m.falla and ant.estado = 'falla'
          and (ant.ultimo_aviso is null or now() - ant.ultimo_aviso > interval '6 hours') then
      v_cuerpo := format(E'%s sigue fallando desde las %s.\n\n%s\n\n%s\n\n— Aviso automático del motor de MP Reader',
                         m.nombre, to_char(ant.desde at time zone 'America/Santiago', 'HH24:MI "del" DD-MM'),
                         m.detalle, motor.salud_consejo(m.clave));
      v_envio := motor.salud_correo('MP Reader · Sigue fallando: ' || m.nombre, v_cuerpo);
      if v_envio then
        update motor.salud_chequeos set ultimo_aviso = now() where clave = m.clave;
      end if;
      v_res := v_res || jsonb_build_object(m.clave, 'sigue en falla');

    elsif not m.falla and ant.estado = 'falla' then
      v_cuerpo := format(E'%s se recuperó a las %s (estuvo fallando desde las %s).\n\n%s\n\n— Aviso automático del motor de MP Reader',
                         m.nombre, v_hora, to_char(ant.desde at time zone 'America/Santiago', 'HH24:MI "del" DD-MM'), m.detalle);
      v_envio := motor.salud_correo('MP Reader · Recuperado: ' || m.nombre, v_cuerpo);
      update motor.salud_chequeos set estado = 'ok', desde = now(), ultimo_aviso = null where clave = m.clave;
      insert into motor.salud_bitacora (clave, estado, detalle, correo) values (m.clave, 'ok', m.detalle, v_envio);
      v_res := v_res || jsonb_build_object(m.clave, 'se recupera');
    end if;
  end loop;

  delete from motor.salud_bitacora where en < now() - interval '90 days';
  return v_res;
end $$;

revoke all on function motor.salud_medir() from public, anon, authenticated;
revoke all on function motor.salud_correo(text, text) from public, anon, authenticated;
revoke all on function motor.salud_revisar() from public, anon, authenticated;

-- Themein: estado de los chequeos (equipo RendApps).
create or replace function core.salud_motor()
returns jsonb
language sql
stable
security definer
set search_path = motor, core, pg_catalog, pg_temp
as $$
  select case when not core.es_equipo_rendapps() then null else
    (select coalesce(jsonb_agg(jsonb_build_object(
              'clave', clave, 'nombre', nombre, 'estado', estado, 'desde', desde,
              'revisado', revisado, 'detalle', detalle) order by clave), '[]'::jsonb)
       from motor.salud_chequeos)
  end;
$$;
revoke all on function core.salud_motor() from public, anon;
grant execute on function core.salud_motor() to authenticated;

-- select cron.schedule('salud-barridos', '*/10 * * * *', $$ select motor.salud_revisar() $$);
