-- =====================================================================
-- 06_job_prueba_link.sql  -  Job de DBMS_SCHEDULER que escribe en MySQL
-- Ejecutar como REPLICADOR en FREEPDB1 (con las dos VM encendidas)
-- =====================================================================
SET ECHO ON
SET LINESIZE 150
SET PAGESIZE 50
COLUMN job_name          FORMAT A18
COLUMN status            FORMAT A10
COLUMN actual_start_date FORMAT A36
COLUMN nombre            FORMAT A25
ALTER SESSION SET NLS_DATE_FORMAT = 'YYYY-MM-DD HH24:MI:SS';

PROMPT ===== 1. Procedimiento =====
CREATE OR REPLACE PROCEDURE prueba_job_link AS
  v_utc DATE := CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE);
BEGIN
  DELETE FROM "centros_operacion"@flotamax WHERE "centro_id" = 9996;
  INSERT INTO "centros_operacion"@flotamax
    ("centro_id", "nombre_centro", "municipio", "pais_operacion", "categoria",
     "capacidad_maxima", "version_registro", "fecha_ultima_mod_utc", "eliminado")
  VALUES
    (9996, 'PRUEBA JOB SCHEDULER', 'Tegucigalpa', 'Honduras', 'Patio', 5, 1, v_utc, 0);
  COMMIT;
END;
/
SHOW ERRORS

PROMPT ===== 2. Job =====
BEGIN
  DBMS_SCHEDULER.DROP_JOB('JOB_PRUEBA_LINK', force => TRUE);
EXCEPTION
  WHEN OTHERS THEN NULL;
END;
/
BEGIN
  DBMS_SCHEDULER.CREATE_JOB(
    job_name   => 'JOB_PRUEBA_LINK',
    job_type   => 'STORED_PROCEDURE',
    job_action => 'PRUEBA_JOB_LINK',
    enabled    => FALSE,
    auto_drop  => FALSE,
    comments   => 'Escribe en MySQL por el database link flotamax');
END;
/

PROMPT ===== 3. Ejecutar en segundo plano =====
EXEC DBMS_SCHEDULER.RUN_JOB('JOB_PRUEBA_LINK', use_current_session => FALSE);
EXEC DBMS_SESSION.SLEEP(8);

PROMPT ===== 4. Resultado del job =====
SELECT job_name, status, error#, actual_start_date
FROM   user_scheduler_job_run_details
WHERE  job_name = 'JOB_PRUEBA_LINK'
ORDER  BY log_date DESC
FETCH  FIRST 3 ROWS ONLY;

PROMPT ===== 5. Registro en MySQL =====
SELECT "centro_id" AS id, "nombre_centro" AS nombre, "capacidad_maxima" AS capacidad,
       "fecha_ultima_mod_utc" AS fecha_utc
FROM   "centros_operacion"@flotamax
WHERE  "centro_id" = 9996;

SET ECHO OFF
-- Limpieza:
-- DELETE FROM "centros_operacion"@flotamax WHERE "centro_id" = 9996;
-- COMMIT;
