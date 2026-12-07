-- avisos_correo.sql — Avisos por correo de MP Reader (plan web, tanda 2, 07-12-2026)
--
-- Dos avisos, por persona, desde contacto@rendapps.cl por la cola de correos
-- programados de Themein (igual que salud_barridos.sql):
--   · Preguntas de foro inverso: apenas se detecta una nueva sin responder
--     (revisión de las 05:00 o «Revisar ahora»). Cada 10 minutos.
--   · Publicaciones de clientes: lo nuevo de los compradores con la campana
--     encendida. Un resumen por hora, de 08 a 20 h.
-- Les llega a quienes entran a MP Reader en la empresa (rol en la app filt).
-- Cada persona los apaga en Configuración (core.marcas 'ajuste' 'avisos_apagados',
-- ítems 'foros' / 'clientes'); la campana de un cliente es 'ajuste'
-- 'avisos_clientes' con el RUT.
-- «motor.avisos_config.activo» en false deja todo andando sin enviar: se
-- enciende al publicar mp.rendapps.cl, que es adonde apuntan los enlaces.

create table if not exists motor.avisos_config (
  id     int primary key default 1 check (id = 1),
  activo boolean not null default false,
  url    text not null default 'https://mp.rendapps.cl'
);
insert into motor.avisos_config (id) values (1) on conflict do nothing;

create table if not exists motor.avisos_enviados (
  usuario_id uuid not null,
  modulo     text not null,
  codigo     text not null,
  enviado_en timestamptz not null default now(),
  primary key (usuario_id, modulo, codigo)
);
alter table motor.avisos_config   enable row level security;
alter table motor.avisos_enviados enable row level security;
revoke all on motor.avisos_config, motor.avisos_enviados from anon, authenticated;

alter table public.foro_seguimiento add column if not exists avisado_en timestamptz;
update public.foro_seguimiento set avisado_en = now() where avisado_en is null;


-- ── Quiénes reciben (activos, con rol en MP Reader y sin apagar ese aviso) ──
create or replace function motor.avisos_personas(p_empresa uuid, p_aviso text)
returns table (usuario_id uuid, email text, nombre text)
language sql
stable
security definer
set search_path = motor, core, pg_catalog, pg_temp
as $$
  select u.id, u.email, coalesce(nullif(btrim(u.nombre), ''), split_part(coalesce(u.nombre_completo, ''), ' ', 1))
    from core.usuarios u
   where u.empresa_id = p_empresa
     and u.estado = 'activo'
     and coalesce(u.email, '') like '%@%'
     and exists (select 1 from core.usuario_roles ur where ur.usuario_id = u.id and ur.app_codigo = 'filt')
     and exists (select 1 from core.empresa_apps ea join core.apps a on a.id = ea.app_id
                  where ea.empresa_id = p_empresa and a.codigo = 'filt' and ea.estado = 'activa')
     and not exists (select 1 from core.marcas m where m.usuario_id = u.id and m.tipo = 'ajuste'
                        and m.modulo = 'avisos_apagados' and m.item = p_aviso)
$$;
revoke all on function motor.avisos_personas(uuid, text) from public, anon, authenticated;


-- ── Encolar un correo (cola de Themein, sql/132) ────────────────────────────
create or replace function motor.avisos_encolar(p_para text, p_asunto text, p_cuerpo text)
returns void
language plpgsql
security definer
set search_path = motor, core, pg_catalog, pg_temp
as $$
declare
  v_quien uuid;
begin
  select id into v_quien from core.usuarios
   where rol = 'super_admin' order by (email ilike '%@rendapps.cl') desc, email limit 1;
  if v_quien is null then
    return;
  end if;
  insert into core.correos_programados (buzon, creado_por, enviar_en, datos)
  values ('contacto@rendapps.cl', v_quien, now(),
          jsonb_build_object('para', jsonb_build_array(p_para), 'asunto', p_asunto, 'cuerpo_texto', p_cuerpo));
end $$;
revoke all on function motor.avisos_encolar(text, text, text) from public, anon, authenticated;

create or replace function motor.avisos_limpiar(t text)
returns text language sql immutable set search_path = pg_catalog, pg_temp as $$
  select btrim(regexp_replace(coalesce(t, ''), '\s+', ' ', 'g'))
$$;


-- ── Preguntas de foro inverso (cada 10 minutos) ──────────────────────────────
create or replace function motor.avisos_foros()
returns integer
language plpgsql
security definer
set search_path = motor, public, core, pg_catalog, pg_temp
as $$
declare
  v_cfg    motor.avisos_config;
  v_lista  jsonb;
  e        jsonb;
  p        record;
  q        jsonb;
  v_n      int;
  v_cuerpo text;
  v_envios int := 0;
begin
  select * into v_cfg from motor.avisos_config where id = 1;

  -- Se marcan como avisadas siempre: con los avisos apagados, al encenderlos
  -- no llega lo viejo de golpe.
  with nuevas as (
    update public.foro_seguimiento s set avisado_en = now()
     where s.avisado_en is null
    returning s.empresa_id, s.codigo, s.clave, s.respondida_en
  ), pendientes as (
    select n.empresa_id, a.codigo, a.cliente, a.pregunta,
           coalesce(nullif(o.nombre, ''), (select b.nombre from motor.bq_licitaciones b where b.codigo = a.codigo)) as nombre
      from nuevas n
      join public.foro_inverso_actuales a
        on a.empresa_id = n.empresa_id and a.codigo = n.codigo and public.foro_clave(a.idp, a.pregunta) = n.clave
      left join public.foro_ofertadas o on o.empresa_id = a.empresa_id and o.codigo = a.codigo
     where a.pendiente and n.respondida_en is null
  )
  select coalesce(jsonb_agg(jsonb_build_object('empresa', empresa_id, 'preguntas', preguntas)), '[]')
    into v_lista
    from (select empresa_id, jsonb_agg(jsonb_build_object('codigo', codigo, 'cliente', cliente,
                   'pregunta', pregunta, 'nombre', nombre)) as preguntas
            from pendientes group by empresa_id) x;

  if not coalesce(v_cfg.activo, false) then
    return 0;
  end if;

  for e in select * from jsonb_array_elements(v_lista) loop
    v_n := jsonb_array_length(e->'preguntas');
    v_cuerpo := '';
    for q in select * from jsonb_array_elements(e->'preguntas') loop
      v_cuerpo := v_cuerpo || (q->>'codigo') || ' · ' || motor.avisos_limpiar(q->>'cliente') || E'\n'
               || motor.avisos_limpiar(q->>'nombre') || E'\n'
               || '«' || left(motor.avisos_limpiar(q->>'pregunta'), 500)
               || case when length(motor.avisos_limpiar(q->>'pregunta')) > 500 then '…' else '' end || '»' || E'\n\n';
    end loop;
    for p in select * from motor.avisos_personas((e->>'empresa')::uuid, 'foros') loop
      perform motor.avisos_encolar(p.email,
        case when v_n = 1 then 'MP Reader: 1 pregunta de foro inverso por responder'
             else format('MP Reader: %s preguntas de foro inverso por responder', v_n) end,
        format(E'Hola %s,\n\n', coalesce(nullif(p.nombre, ''), ''))
        || case when v_n = 1 then E'El comprador hizo una pregunta en una licitación que ofertaron:\n\n'
                else E'El comprador hizo preguntas en licitaciones que ofertaron:\n\n' end
        || v_cuerpo
        || case when v_n = 1 then 'Respóndala' else 'Respóndanlas' end || ' en Mercado Público. En MP Reader: ' || v_cfg.url || E'/foros\n\n'
        || E'Para dejar de recibir estos avisos: Configuración › Avisos por correo.\nFuente: Dirección ChileCompra');
      v_envios := v_envios + 1;
    end loop;
  end loop;
  return v_envios;
end $$;
revoke all on function motor.avisos_foros() from public, anon, authenticated;


-- ── Publicaciones de clientes (cada hora, 08 a 20 h) ─────────────────────────
create or replace function motor.avisos_clientes()
returns integer
language plpgsql
security definer
set search_path = motor, core, pg_catalog, pg_temp
as $$
declare
  v_cfg    motor.avisos_config;
  v_ahora  timestamp := now() at time zone 'America/Santiago';
  u        record;
  i        record;
  v_cuerpo text;
  v_n      int;
  v_envios int := 0;
begin
  select * into v_cfg from motor.avisos_config where id = 1;
  delete from motor.avisos_enviados where enviado_en < now() - interval '30 days';
  if not coalesce(v_cfg.activo, false) or extract(hour from v_ahora) not between 8 and 20 then
    return 0;
  end if;

  create temp table if not exists _avisos_nuevos (usuario_id uuid, modulo text, codigo text, nombre text,
    organismo text, cierre text) on commit drop;
  truncate _avisos_nuevos;

  insert into _avisos_nuevos
  with campanas as (
    select m.usuario_id, core.mp_rut(m.item) as rut, (m.creada_en at time zone 'America/Santiago') as desde
      from core.marcas m
      join core.usuarios us on us.id = m.usuario_id and us.estado = 'activo'
     where m.tipo = 'ajuste' and m.modulo = 'avisos_clientes'
       and exists (select 1 from core.marcas f where f.usuario_id = m.usuario_id and f.tipo = 'cliente'
                      and f.modulo = 'compradores' and core.mp_rut(f.item) = core.mp_rut(m.item))
       and not exists (select 1 from core.marcas o where o.usuario_id = m.usuario_id and o.tipo = 'ajuste'
                          and o.modulo = 'avisos_apagados' and o.item = 'clientes')
  ), items as (
    select k.usuario_id, 'compra_agil' as modulo, c.codigo, c.nombre, c.organismo, coalesce(c.cierre_1, c.cierre) as cierre
      from campanas k join motor.bq_compra_agil c on core.mp_rut(c.rut) = k.rut
     where motor.ca_api_ts(c.publicada) >= greatest(k.desde, v_ahora - interval '2 days')
    union all
    select k.usuario_id, 'licitaciones', l.codigo, l.nombre, l.organismo, l.cierre
      from campanas k join motor.bq_licitaciones l on core.mp_rut(l.rut) = k.rut
     where motor.ca_api_ts(l.publicada) >= greatest(k.desde, v_ahora - interval '2 days')
  )
  select distinct on (it.usuario_id, it.modulo, it.codigo) it.usuario_id, it.modulo, it.codigo, it.nombre, it.organismo, it.cierre
    from items it
   where not exists (select 1 from motor.avisos_enviados e
                      where e.usuario_id = it.usuario_id and e.modulo = it.modulo and e.codigo = it.codigo);

  insert into motor.avisos_enviados (usuario_id, modulo, codigo)
  select usuario_id, modulo, codigo from _avisos_nuevos on conflict do nothing;

  for u in
    select n.usuario_id, us.email, coalesce(nullif(btrim(us.nombre), ''), split_part(coalesce(us.nombre_completo, ''), ' ', 1)) as nombre,
           count(*) as total
      from _avisos_nuevos n join core.usuarios us on us.id = n.usuario_id
     where coalesce(us.email, '') like '%@%'
     group by 1, 2, 3
  loop
    v_cuerpo := '';
    v_n := 0;
    for i in select * from _avisos_nuevos where usuario_id = u.usuario_id order by organismo, modulo, codigo loop
      v_n := v_n + 1;
      exit when v_n > 30;
      v_cuerpo := v_cuerpo || case when i.modulo = 'compra_agil' then 'Compra Ágil ' else 'Licitación ' end || i.codigo
               || ' · ' || motor.avisos_limpiar(i.organismo) || E'\n' || motor.avisos_limpiar(i.nombre)
               || coalesce(E'\nCierra ' || to_char(motor.ca_api_ts(i.cierre), 'DD-MM HH24:MI'), '') || E'\n\n';
    end loop;
    if u.total > 30 then
      v_cuerpo := v_cuerpo || format(E'… y %s más.\n\n', u.total - 30);
    end if;
    perform motor.avisos_encolar(u.email,
      case when u.total = 1 then 'MP Reader: 1 publicación nueva de sus clientes'
           else format('MP Reader: %s publicaciones nuevas de sus clientes', u.total) end,
      format(E'Hola %s,\n\n', coalesce(u.nombre, '')) || v_cuerpo
      || 'En MP Reader: ' || v_cfg.url || E'/clientes\n\n'
      || E'Para dejar de recibir estos avisos: la campana de cada cliente o Configuración › Avisos por correo.\nFuente: Dirección ChileCompra');
    v_envios := v_envios + 1;
  end loop;
  return v_envios;
end $$;
revoke all on function motor.avisos_clientes() from public, anon, authenticated;


-- ── Programación ─────────────────────────────────────────────────────────────
do $$
begin
  perform cron.unschedule(jobname) from cron.job where jobname in ('mp-avisos-foros', 'mp-avisos-clientes');
  perform cron.schedule('mp-avisos-foros', '*/10 * * * *', 'select motor.avisos_foros()');
  perform cron.schedule('mp-avisos-clientes', '7 * * * *', 'select motor.avisos_clientes()');
end $$;
