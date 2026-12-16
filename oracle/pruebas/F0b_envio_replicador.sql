-- F0b: envío de los registros de prueba. Como REPLICADOR, con los jobs apagados.
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
SELECT job_name, enabled FROM user_scheduler_jobs WHERE job_name LIKE 'JOB_%' ORDER BY job_name;
SELECT MAX(id_log) AS ultimo_log FROM rutasur.log_replicacion;
EXEC pkg_replicacion.procesar_envio('MANUAL')
-- esperado: los 7 APLICADO
SELECT orden_evento, secuencia, tabla_afectada, id_registro, estado_replicacion, mensaje_error
  FROM rutasur.bitacora_replicacion
 WHERE id_registro IN ('9901', '9903', '9905', '9907', '9911', '9913')
   AND fecha_hora_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '1' HOUR
 ORDER BY orden_evento;
-- esperado en MySQL: centro 9901 (30), unidad 9903 (PFZ-9903, 50000), cliente 9905,
-- contratos 9907 (Reservado) y 9911 (Cerrado), factura 9913 (10 + 1.5 = 11.5 USD)
SELECT "centro_id", "nombre_centro", "capacidad_maxima", "version_registro" FROM "centros_operacion"@flotamax WHERE "centro_id" = 9901;
SELECT "unidad_id", "placa", "odometro_km", "estado", "version_registro" FROM "unidades"@flotamax WHERE "unidad_id" = 9903;
SELECT "cliente_id", "nombre_cliente", "telefono_contacto", "email", "version_registro" FROM "clientes_flota"@flotamax WHERE "cliente_id" = 9905;
SELECT "contrato_id", "estatus", "nivel_prioridad", "version_registro" FROM "contratos"@flotamax WHERE "contrato_id" IN (9907, 9911);
SELECT "factura_id", "subtotal_usd", "impuesto_usd", "monto_total_usd" FROM "facturas"@flotamax WHERE "factura_id" = 9913;
COMMIT;
-- log: un LOTE "7 aplicados, 0 conflictos, 0 transacciones con error"
SELECT id_log, nivel, tipo, mensaje FROM rutasur.log_replicacion
 WHERE id_log > (SELECT MAX(id_log) - 5 FROM rutasur.log_replicacion)
 ORDER BY id_log;
SPOOL OFF
