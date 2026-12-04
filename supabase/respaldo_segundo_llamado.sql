-- respaldo_segundo_llamado.sql — El paso a 2do llamado llega por la API oficial
-- (aplicado el 04-12-2026)
--
-- Desde el 03-12 el buscador del portal de Mercado Público responde 504 casi
-- todo el día: `compra-agil-reciente` no trae nada y los repasos de llamados
-- (08, 11, 14 y 17 h) se cortan por tiempo. Resultado: los clientes no veían
-- cotizaciones pasar a 2do llamado durante horas.
--
-- La prueba de la API v2 (prueba_api_compra_agil.sql) ya sabe cada 5 minutos
-- qué cotizaciones están en 2do llamado. Esto copia SÓLO ese dato (llamado y 2do
-- cierre) a la copia compartida, en filas que ya existen, y marca `actualizado`
-- para que las apps lo reciban en su próxima sincronización. No crea filas.
--
-- Lo llama `public.ca_api_guardar_lista` en cada página que trae la API. La
-- primera vez se corrió a mano: 323 cotizaciones (997 filas) que estaban atrasadas.

create or replace function motor.ca_api_pasar_segundo_llamado(p_codigos text[] default null)
returns int
language plpgsql
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
declare
  v_n int;
begin
  update public.compra_agil c
     set llamado = '2do llamado',
         fecha_cierre_2do_llamado = coalesce(to_char(a.cierre_2, 'YYYY-MM-DD HH24:MI'), c.fecha_cierre_2do_llamado),
         actualizado = now(),
         actualizado_en = now()
    from motor.ca_api a
   where a.codigo = c.numero_adquisicion
     and (p_codigos is null or a.codigo = any(p_codigos))
     and a.llamado = 2
     and a.estado = 'publicada'
     and c.empresa_id is null
     and c.llamado ilike '1%';
  get diagnostics v_n = row_count;
  return v_n;
end $$;
revoke all on function motor.ca_api_pasar_segundo_llamado(text[]) from public, anon, authenticated;

-- En public.ca_api_guardar_lista (prueba_api_compra_agil.sql), al final:
--   v_llamado2 := motor.ca_api_pasar_segundo_llamado(
--     array(select i->>'codigo' from jsonb_array_elements(p_items) i
--            where i #>> '{convocatoria,estado_convocatoria}' = '2'));
-- y se devuelve como 'a_segundo_llamado'.
