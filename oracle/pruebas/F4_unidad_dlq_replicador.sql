-- F4: T8 hasta la DLQ. La transacción va junta: el evento falso llega a 5
-- intentos y el real (que nunca falló) se va con él. Como REPLICADOR.
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
-- atajo: el falso en 4 intentos (el próximo fallo es el quinto) y los dos listos
UPDATE rutasur.bitacora_replicacion
   SET intentos_replicacion = CASE WHEN id_registro = '99999' THEN 4 ELSE intentos_replicacion END,
       proximo_intento      = SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '1' SECOND
 WHERE id_transaccion = (SELECT id_transaccion FROM rutasur.bitacora_replicacion
                          WHERE tabla_afectada = 'servicio_renta' AND id_registro = '99999'
                            AND estado_replicacion = 'ERROR')
   AND estado_replicacion = 'ERROR';
COMMIT;
EXEC pkg_replicacion.procesar_envio('MANUAL')
-- esperado: falso DLQ 5 "ORA-20103 ..."; real DLQ 0 "Transacción en la DLQ por el evento <falso>"
SELECT orden_evento, secuencia, tabla_afectada, id_registro, estado_replicacion,
       intentos_replicacion, mensaje_error
  FROM rutasur.bitacora_replicacion
 WHERE id_transaccion = (SELECT id_transaccion FROM rutasur.bitacora_replicacion
                          WHERE tabla_afectada = 'servicio_renta' AND id_registro = '99999')
 ORDER BY secuencia;
-- esperado: capacidad 30 (sigue sin aplicarse nada de T8)
SELECT "centro_id", "capacidad_maxima", "version_registro" FROM "centros_operacion"@flotamax WHERE "centro_id" = 9901;
COMMIT;
SPOOL OFF
