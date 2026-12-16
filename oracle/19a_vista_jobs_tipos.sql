-- =====================================================================
-- 19a_vista_jobs_tipos.sql  -  RutaSur (Oracle)
-- Estado de los jobs para los indicadores del dashboard, parte 1 de 3.
-- Oracle solo deja ver un job a su dueño, así que cada dueño expone sus
-- jobs con una función propia y DASHBOARD solo recibe SELECT sobre la
-- vista final (19c). Los tipos se crean en RUTASUR para no darle a
-- REPLICADOR el privilegio CREATE TYPE.
-- Ejecutar como RUTASUR. Después: 19b (REPLICADOR) y 19c (RUTASUR).
-- Deshacer (después de deshacer 19c y 19b):
--   DROP TYPE t_estado_jobs; DROP TYPE t_estado_job;
-- =====================================================================

CREATE OR REPLACE TYPE t_estado_job AS OBJECT (
  dueno           VARCHAR2(30),
  job_name        VARCHAR2(128),
  enabled         VARCHAR2(5),
  state           VARCHAR2(15),
  last_start_date TIMESTAMP WITH TIME ZONE,
  next_run_date   TIMESTAMP WITH TIME ZONE,
  run_count       NUMBER,
  failure_count   NUMBER);
/
CREATE OR REPLACE TYPE t_estado_jobs AS TABLE OF t_estado_job;
/
GRANT EXECUTE ON t_estado_job  TO replicador;
GRANT EXECUTE ON t_estado_jobs TO replicador;
