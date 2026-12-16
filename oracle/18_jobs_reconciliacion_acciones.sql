-- =====================================================================
-- 18_jobs_reconciliacion_acciones.sql  -  RutaSur (Oracle)
-- Dos jobs más de DBMS_SCHEDULER:
--   JOB_RECONCILIACION  cada 10 min  pkg_replicacion.reconciliar('JOB')
--   JOB_ACCIONES        cada 30 s    pkg_replicacion.procesar_acciones
-- Ejecutar como REPLICADOR, después del 11. Se crean APAGADOS, como los
-- del 12: se encienden después de probar a mano.
-- =====================================================================
SET DEFINE OFF

BEGIN
  FOR j IN (SELECT job_name FROM user_scheduler_jobs
             WHERE job_name IN ('JOB_RECONCILIACION', 'JOB_ACCIONES')) LOOP
    DBMS_SCHEDULER.DROP_JOB(j.job_name, force => TRUE);
  END LOOP;
END;
/

BEGIN
  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => 'JOB_RECONCILIACION',
    job_type        => 'PLSQL_BLOCK',
    job_action      => 'BEGIN pkg_replicacion.reconciliar(''JOB''); END;',
    start_date      => SYSTIMESTAMP,
    repeat_interval => 'FREQ=MINUTELY; INTERVAL=10',
    enabled         => FALSE,
    comments        => 'Reconciliación Oracle <-> MySQL cada 10 minutos');
  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => 'JOB_ACCIONES',
    job_type        => 'PLSQL_BLOCK',
    job_action      => 'BEGIN pkg_replicacion.procesar_acciones(''JOB_ACCIONES'', 10); END;',
    start_date      => SYSTIMESTAMP + NUMTODSINTERVAL(10, 'SECOND'),
    repeat_interval => 'FREQ=SECONDLY; INTERVAL=30',
    enabled         => FALSE,
    comments        => 'Acciones del dashboard (DLQ, conflictos, reconciliación)');
END;
/

-- Verificación: 2 filas, ENABLED = FALSE
COLUMN job_name FORMAT A20
COLUMN repeat_interval FORMAT A28
SELECT job_name, enabled, state, repeat_interval
  FROM user_scheduler_jobs
 WHERE job_name IN ('JOB_RECONCILIACION', 'JOB_ACCIONES')
 ORDER BY job_name;

-- ---------------------------------------------------------------------
-- Encender:  EXEC DBMS_SCHEDULER.ENABLE('JOB_RECONCILIACION, JOB_ACCIONES');
-- Apagar:    EXEC DBMS_SCHEDULER.DISABLE('JOB_RECONCILIACION, JOB_ACCIONES', force => TRUE);
-- ---------------------------------------------------------------------
