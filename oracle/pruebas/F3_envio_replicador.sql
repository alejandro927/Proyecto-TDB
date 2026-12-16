-- F3: envío de T1 a T8 y revisión. Como REPLICADOR, jobs apagados.
SET ECHO ON
SET SERVEROUTPUT ON
SET LONG 4000
SPOOL /tmp/pruebas_politicas.log APPEND
SELECT (SELECT MAX(id_log) FROM rutasur.log_replicacion) AS ultimo_log, (SELECT NVL(MAX(id_conflicto), 0) FROM rutasur.conflictos_replicacion) AS ultimo_conflicto
  FROM dual;
EXEC pkg_replicacion.procesar_envio('MANUAL')

-- 1. Eventos. Esperado:
--   T1 sucursal 9901        APLICADO   "gana origen (Oracle es la fuente de verdad)"
--   T2 vehiculo 9903        CONFLICTO  "gana destino ... kilometraje: queda el mayor (60000)"
--   T3 cliente 9905         APLICADO   "fusión: se aplica [nombre_completo], se conserva el destino en [correo]"
--   T4 contrato 9907        CONFLICTO  "gana destino (confirmado primero) ... pendiente"
--   T5 factura 9913         CONFLICTO  "SOLO_INSERCION ..."
--   T6 contrato 9911        CONFLICTO  "ESTADO_CERRADO ..."
--   T7 contrato 9915        CONFLICTO  "DOBLE_RESERVA ... contrato 9916"
--   T8 sucursal 9901 (seq 1) ERROR 0 intentos "Espera: falló el evento ..."
--   T8 servicio 99999 (seq 2) ERROR 1 intento ORA-20103
SELECT orden_evento, secuencia, tabla_afectada, id_registro, estado_replicacion,
       intentos_replicacion, mensaje_error
  FROM rutasur.bitacora_replicacion
 WHERE fecha_hora_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '1' HOUR
   AND (id_registro LIKE '99%')
 ORDER BY orden_evento;

-- 2. MySQL después. Esperado:
--   centro 9901 : "Prueba politicas Oracle", capacidad 30 (la de Oracle, NO 25 de T8 ni 31 de F1)
--   unidad 9903 : estado Rentado (MySQL), odometro 60000 (el mayor)
--   cliente 9905: nombre de Oracle, teléfono y correo de MySQL
--   contrato 9907: prioridad 3 (MySQL); 9911: sin cambio; 9915: no existe
--   factura 9913: comentarios "Prueba F2"
SELECT "centro_id", "nombre_centro", "capacidad_maxima", "version_registro" FROM "centros_operacion"@flotamax WHERE "centro_id" = 9901;
SELECT "unidad_id", "estado", "odometro_km", "version_registro" FROM "unidades"@flotamax WHERE "unidad_id" = 9903;
SELECT "cliente_id", "nombre_cliente", "telefono_contacto", "email", "version_registro" FROM "clientes_flota"@flotamax WHERE "cliente_id" = 9905;
SELECT "contrato_id", "estatus", "nivel_prioridad", "version_registro" FROM "contratos"@flotamax WHERE "contrato_id" IN (9907, 9911, 9915, 9916);
SELECT "factura_id", "comentarios" FROM "facturas"@flotamax WHERE "factura_id" = 9913;
COMMIT;

-- 3. Tabla de conflictos (REPLICADOR ya puede leerla). Esperado:
--   sucursal/centros  CONCURRENTE    GANA_ORIGEN      RESUELTO
--   unidades          CONCURRENTE    GANA_DESTINO     RESUELTO
--   clientes_flota    CONCURRENTE    GANA_ORIGEN      RESUELTO
--   contratos 9907    CONCURRENTE    PENDIENTE_MANUAL PENDIENTE
--   facturas 9913     SOLO_INSERCION RECHAZADO        PENDIENTE
--   contratos 9911    ESTADO_CERRADO RECHAZADO        PENDIENTE
--   contratos 9915    DOBLE_RESERVA  PENDIENTE_MANUAL PENDIENTE (destino = contrato 9916)
COLUMN tabla FORMAT A18
COLUMN tipo FORMAT A15
COLUMN resultado FORMAT A16
COLUMN regla_aplicada FORMAT A60
SELECT id_conflicto, direccion, tabla, id_registro, tipo, resultado, estado, regla_aplicada
  FROM rutasur.conflictos_replicacion
 WHERE id_registro LIKE '99%'
 ORDER BY id_conflicto;
SELECT id_conflicto, version_destino
  FROM rutasur.conflictos_replicacion
 WHERE id_registro LIKE '99%'
 ORDER BY id_conflicto;

-- 4. Log: CONFLICTO por cada uno, REINTENTO del evento falso, LOTE
--    "2 aplicados, 5 conflictos, 1 transacciones con error"
SELECT id_log, nivel, tipo, tabla, mensaje FROM rutasur.log_replicacion
 WHERE id_log > (SELECT MAX(id_log) - 12 FROM rutasur.log_replicacion)
 ORDER BY id_log;
SPOOL OFF
