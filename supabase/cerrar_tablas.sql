-- cerrar_tablas.sql — Fase 7 (3d): nadie lee las tablas completas (08-12-2026)
--
-- Con MP Reader web publicada, la app de escritorio se retira: era la única que
-- leía public.compra_agil y public.licitaciones como usuario. La web pide sólo
-- lo de su empresa, ya filtrado, por las funciones core.mp_* (security definer).
-- Quedan para el equipo de RendApps (super admin) y para el motor (service_role,
-- que no pasa por RLS). Para volver atrás: la condición anterior era
--   (empresa_id is null) or (empresa_id = core.empresa_del_usuario()) or core.es_super_admin()
alter policy compra_agil_lectura on public.compra_agil using (core.es_super_admin());
alter policy licitaciones_lectura on public.licitaciones using (core.es_super_admin());

-- Encender los avisos por correo (enlazan a mp.rendapps.cl).
update motor.avisos_config set activo = true where id = 1;
