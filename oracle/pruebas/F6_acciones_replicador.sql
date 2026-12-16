-- F6: el job procesa las acciones de F5 (aquí se llama a mano). Como REPLICADOR.
-- Antes se descarta el evento falso de T8 (la causa "corregida"), para que
-- al reprocesar la transacción solo quede el cambio real.
SET ECHO ON
SET SERVEROUTPUT ON
SET LONG 4000
SPOOL /tmp/pruebas_politicas.log APPEND
UPDATE rutasur.bitacora_replicacion
   SET estado_replicacion = 'DESCARTADO', mensaje_error = 'Evento falso de la prueba T8'
 WHERE tabla_afectada = 'servicio_renta' AND id_registro = '99999' AND estado_replicacion = 'DLQ';
COMMIT;

EXEC pkg_replicacion.procesar_acciones('MANUAL')
-- esperado: las 3 HECHA
--   REPROCESAR_DLQ     "Reprocesados 1 eventos de la transacción ..."
--   RESOLVER_CONFLICTO "Conflicto N resuelto con ORIGEN: contrato_renta 9907 en versión 3 en las dos bases"
--   RECONCILIAR        "Reconciliación N: CON_DIFERENCIAS, ..."
COLUMN resultado FORMAT A90
SELECT id_accion, usuario_web, usuario_bd, tipo_accion, estado, resultado
  FROM rutasur.acciones_operador ORDER BY id_accion;

-- T4 resuelto: prioridad 1 en Oracle y 5 en MySQL, versión 3 en las dos; conflicto RESUELTO
SELECT id_contrato, prioridad, version_registro FROM rutasur.contrato_renta WHERE id_contrato = 9907;
SELECT "contrato_id", "nivel_prioridad", "version_registro" FROM "contratos"@flotamax WHERE "contrato_id" = 9907;
COMMIT;
SELECT id_conflicto, tipo, estado, resolucion, resuelto_por, id_accion
  FROM rutasur.conflictos_replicacion WHERE id_registro = '9907';

-- T8 reprocesado: el envío aplica el cambio real (capacidad 25)
EXEC pkg_replicacion.procesar_envio('MANUAL')
SELECT secuencia, tabla_afectada, estado_replicacion, intentos_replicacion, mensaje_error
  FROM rutasur.bitacora_replicacion
 WHERE id_transaccion = (SELECT id_transaccion FROM rutasur.bitacora_replicacion
                          WHERE tabla_afectada = 'servicio_renta' AND id_registro = '99999')
 ORDER BY secuencia;
SELECT "centro_id", "capacidad_maxima", "version_registro" FROM "centros_operacion"@flotamax WHERE "centro_id" = 9901;
COMMIT;

-- segunda corrida: no hay nada pendiente
EXEC pkg_replicacion.procesar_acciones('MANUAL')
SELECT id_log, nivel, tipo, mensaje FROM rutasur.log_replicacion
 WHERE id_log > (SELECT MAX(id_log) - 8 FROM rutasur.log_replicacion)
 ORDER BY id_log;
SPOOL OFF
