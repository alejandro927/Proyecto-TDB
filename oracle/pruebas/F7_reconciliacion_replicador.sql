-- F7: reconciliación. Como REPLICADOR.
-- Se crea una diferencia a propósito: un cambio por el link no deja evento
-- (anti-eco), así que MySQL queda distinto de Oracle sin nada "en camino".
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
UPDATE "tipos_vehiculo"@flotamax SET "pasajeros" = 7 WHERE "tipo_id" = 9901;
COMMIT;

EXEC pkg_replicacion.reconciliar('MANUAL')

COLUMN tabla FORMAT A20
SELECT id_reconciliacion, origen, estado, comparados, diferencias, justificadas, en_camino, mensaje
  FROM rutasur.reconciliacion_replicacion ORDER BY id_reconciliacion DESC FETCH FIRST 2 ROWS ONLY;
SELECT tabla, filas_oracle, filas_mysql, comparados, diferencias, justificadas, en_camino
  FROM rutasur.reconciliacion_tabla
 WHERE id_reconciliacion = (SELECT MAX(id_reconciliacion) FROM rutasur.reconciliacion_replicacion)
 ORDER BY tabla;
-- registros de prueba. Esperado:
--   modelo_vehiculo 9901 COLUMNA capacidad_pasajeros 5 / 7           N (la diferencia creada arriba)
--   vehiculo 9903        COLUMNA estado_operacion MANTENIMIENTO / Rentado  N (*)
--   cliente_renta 9905   COLUMNA telefono y correo                   N (*)
--   contrato_renta 9911  COLUMNA prioridad                           S (ESTADO_CERRADO pendiente)
--   contrato_renta 9915  SOLO_ORACLE                                 S (DOBLE_RESERVA pendiente)
--   contrato_renta 9916  SOLO_MYSQL                                  N (*)
--   factura 9913         COLUMNA observaciones                       S (SOLO_INSERCION pendiente)
-- (*) restos de la simulación de F1: con un cambio real de MySQL, su evento
--     llega a Oracle y la diferencia desaparece (ver la guía, lado MySQL).
COLUMN columna FORMAT A20
COLUMN valor_oracle FORMAT A25
COLUMN valor_mysql FORMAT A25
COLUMN motivo FORMAT A40
SELECT tabla, id_registro, tipo, columna, valor_oracle, valor_mysql, justificada, motivo
  FROM rutasur.reconciliacion_detalle
 WHERE id_reconciliacion = (SELECT MAX(id_reconciliacion) FROM rutasur.reconciliacion_replicacion)
   AND id_registro LIKE '99%'
 ORDER BY tabla, id_registro, columna;

-- deshacer la diferencia creada
UPDATE "tipos_vehiculo"@flotamax SET "pasajeros" = 5 WHERE "tipo_id" = 9901;
COMMIT;
SPOOL OFF
