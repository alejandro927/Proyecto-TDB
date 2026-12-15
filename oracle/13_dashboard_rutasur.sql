-- =====================================================================
-- 13_dashboard_dlq.sql  -  RutaSur (Oracle)
-- Botón "Reprocesar" de la DLQ para el dashboard.
-- DASHBOARD no recibe UPDATE: solo puede ejecutar estos procedimientos,
-- que únicamente devuelven a PENDIENTE un evento que esté en DLQ.
--   Parte 1 (como RUTASUR):    eventos de Oracle (envío)
--   Parte 2 (como REPLICADOR): eventos de MySQL (recepción), por el link
-- =====================================================================
SET DEFINE OFF

-- ---------------------------------------------------------------------
-- Parte 1. Como RUTASUR
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE prc_reprocesar_dlq(p_id_evento IN VARCHAR2) AS
BEGIN
  UPDATE bitacora_replicacion
     SET estado_replicacion   = 'PENDIENTE',
         intentos_replicacion = 0,
         proximo_intento      = NULL,
         mensaje_error        = NULL
   WHERE id_evento = p_id_evento
     AND estado_replicacion = 'DLQ';
  IF SQL%ROWCOUNT = 0 THEN
    RAISE_APPLICATION_ERROR(-20201, 'El evento no existe o no está en la DLQ');
  END IF;
  INSERT INTO log_replicacion (nivel, tipo, direccion, job, id_evento, mensaje)
  VALUES ('INFO', 'DLQ', 'ORA_A_MYSQL', 'DASHBOARD', p_id_evento,
          'Reprocesado desde la DLQ por ' || SYS_CONTEXT('USERENV', 'SESSION_USER'));
  COMMIT;
END prc_reprocesar_dlq;
/
SHOW ERRORS PROCEDURE prc_reprocesar_dlq

GRANT EXECUTE ON prc_reprocesar_dlq TO dashboard;

