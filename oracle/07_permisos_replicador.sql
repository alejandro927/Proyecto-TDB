-- =====================================================================
-- 07_permisos_replicador.sql  -  RutaSur (Oracle)
-- Permisos para que los jobs (que corren como REPLICADOR) apliquen en
-- Oracle los cambios que llegan de MySQL.
-- Ejecutar como RUTASUR (dueño de las tablas; no hace falta SYSTEM).
--
-- Sin DELETE: el proyecto usa borrado lógico (tombstones). Un DELETE que
-- llega de MySQL se aplica en Oracle como eliminado = 'S'.
-- GRANT es DDL: hace commit solo y se puede correr dos veces sin error.
-- =====================================================================

GRANT SELECT, INSERT, UPDATE ON cliente_renta      TO replicador;
GRANT SELECT, INSERT, UPDATE ON sucursal           TO replicador;
GRANT SELECT, INSERT, UPDATE ON modelo_vehiculo    TO replicador;
GRANT SELECT, INSERT, UPDATE ON vehiculo           TO replicador;
GRANT SELECT, INSERT, UPDATE ON ubicacion_vehiculo TO replicador;
GRANT SELECT, INSERT, UPDATE ON contrato_renta     TO replicador;
GRANT SELECT, INSERT, UPDATE ON factura            TO replicador;
GRANT SELECT, INSERT, UPDATE ON servicio_renta     TO replicador;
GRANT SELECT, INSERT, UPDATE ON detalle_factura    TO replicador;
GRANT SELECT, INSERT, UPDATE ON traslado_vehiculo  TO replicador;

-- Parámetros (tasa, offset, máximo de intentos)
GRANT SELECT ON parametros_replicacion TO replicador;

-- Verificación: 30 filas de las tablas + 1 de parámetros + 4 de la bitácora
COLUMN table_name FORMAT A25
COLUMN privilege  FORMAT A10
SELECT table_name, privilege
  FROM user_tab_privs_made
 WHERE grantee = 'REPLICADOR'
 ORDER BY table_name, privilege;
