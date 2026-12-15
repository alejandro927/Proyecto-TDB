-- 13b_dashboard_dlq_replicador.sql  -  ejecutar como REPLICADOR
SET DEFINE OFF

-- ---------------------------------------------------------------------
-- Parte 2. Como REPLICADOR (dueño del link)
-- Primero se confirma en MySQL y después se escribe el log en Oracle:
-- el gateway no deja modificar las dos bases en la misma transacción.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE prc_reprocesar_dlq_mysql(p_id_evento IN VARCHAR2) AS
  v_n NUMBER;
BEGIN
  EXECUTE IMMEDIATE 'UPDATE "bitacora_replicacion"@flotamax'
    || ' SET "estado_replicacion" = ''PENDIENTE'', "intentos_replicacion" = 0,'
    || ' "proximo_intento" = NULL, "mensaje_error" = NULL'
    || ' WHERE "id_evento" = :1 AND "estado_replicacion" = ''DLQ'''
    USING p_id_evento;
  v_n := SQL%ROWCOUNT;
  IF v_n = 0 THEN
    ROLLBACK;
    RAISE_APPLICATION_ERROR(-20201, 'El evento no existe o no está en la DLQ');
  END IF;
  COMMIT;
  INSERT INTO rutasur.log_replicacion (nivel, tipo, direccion, job, id_evento, mensaje)
  VALUES ('INFO', 'DLQ', 'MYSQL_A_ORA', 'DASHBOARD', p_id_evento,
          'Reprocesado desde la DLQ por ' || SYS_CONTEXT('USERENV', 'SESSION_USER'));
  COMMIT;
END prc_reprocesar_dlq_mysql;
/
SHOW ERRORS PROCEDURE prc_reprocesar_dlq_mysql

GRANT EXECUTE ON prc_reprocesar_dlq_mysql TO dashboard;

-- ---------------------------------------------------------------------
-- Uso desde el dashboard (usuario DASHBOARD):
--   BEGIN rutasur.prc_reprocesar_dlq(:id_evento); END;           -- DLQ de Oracle
--   BEGIN replicador.prc_reprocesar_dlq_mysql(:id_evento); END;  -- DLQ de MySQL
-- Si el evento no está en DLQ devuelve ORA-20201 (mostrarlo como mensaje).
-- ---------------------------------------------------------------------
