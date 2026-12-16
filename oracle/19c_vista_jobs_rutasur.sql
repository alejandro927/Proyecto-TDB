-- =====================================================================
-- 19c_vista_jobs_rutasur.sql  -  RutaSur (Oracle)
-- Estado de los jobs, parte 3 de 3: función para los jobs de RUTASUR
-- (JOB_PURGA) y la vista v_estado_jobs, que une los de los dos dueños.
-- DASHBOARD solo recibe SELECT sobre la vista.
-- Ejecutar como RUTASUR. Requiere el 19a y el 19b.
-- Deshacer: DROP VIEW v_estado_jobs; DROP FUNCTION fn_estado_jobs;
-- =====================================================================

CREATE OR REPLACE FUNCTION fn_estado_jobs RETURN t_estado_jobs PIPELINED IS
BEGIN
  FOR r IN (SELECT job_name, enabled, state, last_start_date, next_run_date,
                   run_count, failure_count
              FROM user_scheduler_jobs) LOOP
    PIPE ROW (t_estado_job('RUTASUR', r.job_name, r.enabled, r.state,
              r.last_start_date, r.next_run_date, r.run_count, r.failure_count));
  END LOOP;
  RETURN;
END fn_estado_jobs;
/
SHOW ERRORS FUNCTION fn_estado_jobs

CREATE OR REPLACE VIEW v_estado_jobs AS
  SELECT * FROM TABLE(fn_estado_jobs)
  UNION ALL
  SELECT * FROM TABLE(replicador.fn_estado_jobs);

GRANT SELECT ON v_estado_jobs TO dashboard;

SELECT dueno, job_name, enabled, state FROM v_estado_jobs ORDER BY dueno, job_name;
