-- Prueba sin tocar nada: importa a schemas aparte y mide.
drop schema if exists prueba_motor cascade;
create schema prueba_motor;
import foreign schema public limit to (compra_agil, compra_agil_seguimiento, filtros_reglas)
  from server motor into prueba_motor;
\timing on
select count(*) from prueba_motor.compra_agil;
select count(*) from prueba_motor.compra_agil_seguimiento;
select count(*) from prueba_motor.filtros_reglas;
\timing off
drop schema prueba_motor cascade;
