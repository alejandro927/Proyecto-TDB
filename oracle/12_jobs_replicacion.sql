-- =====================================================================
-- 12_jobs_replicacion.sql  -  RutaSur (Oracle)
-- 4 jobs de DBMS_SCHEDULER, cada 30 segundos:
--   JOB_ENVIO_1, JOB_ENVIO_2         Oracle -> MySQL
--   JOB_RECEPCION_1, JOB_RECEPCION_2 MySQL  -> Oracle
-- Dos por dirección (lo pide el enunciado); no se pisan gracias a
-- SKIP LOCKED (envío) y a la reserva condicionada (recepción).
-- El segundo de cada par arranca 15 s después para repartir la carga.
-- Ejecutar como REPLICADOR. Se crean APAGADOS: se encienden al final,
-- después de probar todo a mano (ver GUIA_REPLICACION.md).
-- =====================================================================
SET DEFINE OFF

-- borrar si ya existen (para poder correr el script otra vez)
BEGIN
  FOR j IN (SELECT job_name FROM user_scheduler_jobs
             WHERE job_name IN ('JOB_ENVIO_1','JOB_ENVIO_2','JOB_RECEPCION_1','JOB_RECEPCION_2')) LOOP
    DBMS_SCHEDULER.DROP_JOB(j.job_name, force => TRUE);
  END LOOP;
END;
/

DECLARE
  PROCEDURE crear(p_nombre IN VARCHAR2, p_proc IN VARCHAR2, p_retraso IN NUMBER, p_texto IN VARCHAR2) IS
  BEGIN
    DBMS_SCHEDULER.CREATE_JOB(
      job_name        => p_nombre,
      job_type        => 'PLSQL_BLOCK',
      job_action      => 'BEGIN pkg_replicacion.' || p_proc || '(''' || p_nombre || ''', 50); END;',
      start_date      => SYSTIMESTAMP + NUMTODSINTERVAL(p_retraso, 'SECOND'),
      repeat_interval => 'FREQ=SECONDLY; INTERVAL=30',
      enabled         => FALSE,
      comments        => p_texto);
    -- el scheduler nunca corre dos veces el mismo job a la vez; esto solo
    -- genera un aviso (evento JOB_OVER_MAX_DUR) si una corrida pasa de 10 min
    DBMS_SCHEDULER.SET_ATTRIBUTE(p_nombre, 'max_run_duration', NUMTODSINTERVAL(10, 'MINUTE'));
  END crear;
BEGIN
  crear('JOB_ENVIO_1',     'procesar_envio',      0,  'Envío Oracle -> MySQL (1 de 2)');
  crear('JOB_ENVIO_2',     'procesar_envio',      15, 'Envío Oracle -> MySQL (2 de 2)');
  crear('JOB_RECEPCION_1', 'procesar_recepcion',  5,  'Recepción MySQL -> Oracle (1 de 2)');
  crear('JOB_RECEPCION_2', 'procesar_recepcion',  20, 'Recepción MySQL -> Oracle (2 de 2)');
END;
/

-- Verificación: 4 filas, ENABLED = FALSE
COLUMN job_name FORMAT A16
COLUMN repeat_interval FORMAT A28
SELECT job_name, enabled, state, repeat_interval
  FROM user_scheduler_jobs
 WHERE job_name LIKE 'JOB_ENVIO%' OR job_name LIKE 'JOB_RECEPCION%'
 ORDER BY job_name;

-- ---------------------------------------------------------------------
-- Encender (solo cuando las pruebas a mano salgan bien):
--   EXEC DBMS_SCHEDULER.ENABLE('JOB_ENVIO_1, JOB_ENVIO_2, JOB_RECEPCION_1, JOB_RECEPCION_2');
-- Apagar:
--   EXEC DBMS_SCHEDULER.DISABLE('JOB_ENVIO_1, JOB_ENVIO_2, JOB_RECEPCION_1, JOB_RECEPCION_2', force => TRUE);
-- Últimas corridas:
--   SELECT job_name, status, actual_start_date, run_duration, errors
--     FROM user_scheduler_job_run_details
--    WHERE job_name LIKE 'JOB_%' ORDER BY log_date DESC FETCH FIRST 10 ROWS ONLY;
-- ---------------------------------------------------------------------
