-- =====================================================================
-- 19b_vista_jobs_replicador.sql  -  RutaSur (Oracle)
-- Estado de los jobs, parte 2 de 3: función que devuelve los jobs de
-- REPLICADOR (envío, recepción, reconciliación y acciones). Corre con
-- los derechos de REPLICADOR, por eso ve sus jobs aunque la llame RUTASUR.
-- Ejecutar como REPLICADOR. Requiere el 19a.
-- Deshacer: DROP FUNCTION fn_estado_jobs;
-- =====================================================================

CREATE OR REPLACE FUNCTION fn_estado_jobs RETURN rutasur.t_estado_jobs PIPELINED IS
BEGIN
  FOR r IN (SELECT job_name, enabled, state, last_start_date, next_run_date,
                   run_count, failure_count
              FROM user_scheduler_jobs) LOOP
    PIPE ROW (rutasur.t_estado_job('REPLICADOR', r.job_name, r.enabled, r.state,
              r.last_start_date, r.next_run_date, r.run_count, r.failure_count));
  END LOOP;
  RETURN;
END fn_estado_jobs;
/
SHOW ERRORS FUNCTION fn_estado_jobs

-- WITH GRANT OPTION: RUTASUR la usa en una vista que le da a DASHBOARD
GRANT EXECUTE ON fn_estado_jobs TO rutasur WITH GRANT OPTION;
