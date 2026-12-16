-- F10: reglas de negocio (archivo 21). Como RUTASUR.
-- Parte A: un cambio local que viola cada regla. Todos terminan con
-- ROLLBACK: no cambian nada ni dejan eventos en la bitácora.
-- Parte C: los procedimientos del 20 siguen funcionando con los triggers
-- (esta parte SÍ cambia datos y deja eventos; usa el contrato 9907).
-- Parte B (al final, comentada): como REPLICADOR, el trigger también
-- valida lo que aplica el motor; evento recibido con Jorge.
-- Estado esperado después de F9: vehículo 9903 DISPONIBLE en la sucursal
-- 9921; contratos 9907 y 9915 RESERVADO, 9911 y 9931 FINALIZADO.
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/reglas.log APPEND

-- 0. Estado inicial
SELECT id_vehiculo, estado_operacion, kilometraje FROM vehiculo WHERE id_vehiculo = 9903;
SELECT id_vehiculo, id_sucursal, fecha_actualizacion FROM ubicacion_vehiculo WHERE id_vehiculo = 9903;
SELECT id_contrato, estado_contrato, fecha_inicio, fecha_fin FROM contrato_renta
 WHERE id_contrato IN (9907, 9911, 9915, 9931) ORDER BY id_contrato;
SELECT id_sucursal, capacidad_vehiculos FROM sucursal WHERE id_sucursal IN (9901, 9921);
-- último evento de la bitácora: al final de la parte A tiene que ser el mismo
SELECT MAX(orden_evento) AS ultimo_evento FROM bitacora_replicacion;

-- =====================================================================
-- A. Un caso por regla (cambios locales)
-- =====================================================================
-- R1: reservar un vehículo en MANTENIMIENTO. Esperado: ORA-20201
UPDATE vehiculo SET estado_operacion = 'MANTENIMIENTO' WHERE id_vehiculo = 9903;
INSERT INTO contrato_renta (id_contrato, id_cliente, id_vehiculo, sucursal_retiro, sucursal_devolucion,
                            fecha_inicio, fecha_fin, estado_contrato, prioridad)
VALUES (9941, 9905, 9903, 9921, 9921,
        TO_DATE('2027-05-01 08:00:00', 'YYYY-MM-DD HH24:MI:SS'),
        TO_DATE('2027-05-03 08:00:00', 'YYYY-MM-DD HH24:MI:SS'), 'RESERVADO', 2);
ROLLBACK;

-- R2: reserva que se cruza con el 9907 (10 al 12 de enero). Esperado: ORA-20202
INSERT INTO contrato_renta (id_contrato, id_cliente, id_vehiculo, sucursal_retiro, sucursal_devolucion,
                            fecha_inicio, fecha_fin, estado_contrato, prioridad)
VALUES (9941, 9905, 9903, 9921, 9921,
        TO_DATE('2027-01-11 08:00:00', 'YYYY-MM-DD HH24:MI:SS'),
        TO_DATE('2027-01-13 08:00:00', 'YYYY-MM-DD HH24:MI:SS'), 'RESERVADO', 2);
ROLLBACK;

-- R3 (contrato): activar con el cliente sin licencia. Esperado: ORA-20203
UPDATE cliente_renta SET licencia_vigente = 'N' WHERE id_cliente = 9905;
UPDATE contrato_renta SET estado_contrato = 'ACTIVO' WHERE id_contrato = 9907;
ROLLBACK;

-- R3 (cliente): quitar la licencia con un contrato ACTIVO.
-- Esperado: el primer UPDATE pasa; el segundo da ORA-20203
UPDATE contrato_renta SET estado_contrato = 'ACTIVO' WHERE id_contrato = 9907;
UPDATE cliente_renta SET licencia_vigente = 'N' WHERE id_cliente = 9905;
ROLLBACK;

-- R4: RESERVADO -> FINALIZADO. Esperado: ORA-20204
UPDATE contrato_renta SET estado_contrato = 'FINALIZADO' WHERE id_contrato = 9907;
ROLLBACK;

-- R5: cambiar la prioridad de un contrato FINALIZADO. Esperado: ORA-20205
UPDATE contrato_renta SET prioridad = CASE WHEN prioridad = 3 THEN 2 ELSE 3 END WHERE id_contrato = 9911;
ROLLBACK;
-- R5 no cuenta las columnas técnicas (lo usa el dashboard al resolver).
-- Esperado: 1 fila actualizada
UPDATE contrato_renta SET fecha_ultima_mod_utc = SYS_EXTRACT_UTC(SYSTIMESTAMP) WHERE id_contrato = 9911;
ROLLBACK;

-- R7: de BAJA a DISPONIBLE. Esperado: el primer UPDATE pasa; el segundo da ORA-20207
UPDATE vehiculo SET estado_operacion = 'BAJA' WHERE id_vehiculo = 9903;
UPDATE vehiculo SET estado_operacion = 'DISPONIBLE' WHERE id_vehiculo = 9903;
ROLLBACK;

-- R8: bajar el kilometraje. Esperado: ORA-20208
UPDATE vehiculo SET kilometraje = kilometraje - 1 WHERE id_vehiculo = 9903;
ROLLBACK;

-- R9: traslado desde una sucursal donde el vehículo no está (está en la
-- 9921). Esperado: ORA-20209 "no está en la sucursal 9901"
INSERT INTO traslado_vehiculo (id_vehiculo, sucursal_origen, sucursal_destino, km_recorridos, motivo, fecha_traslado)
VALUES (9903, 9901, 9921, 10, 'REBALANCEO', SYSDATE);
ROLLBACK;
-- R9: km en cero. Esperado: ORA-20209 (antes que el CHECK)
INSERT INTO traslado_vehiculo (id_vehiculo, sucursal_origen, sucursal_destino, km_recorridos, motivo, fecha_traslado)
VALUES (9903, 9921, 9901, 0, 'REBALANCEO', SYSDATE);
ROLLBACK;
-- R9: en MANTENIMIENTO con motivo REBALANCEO. Esperado: ORA-20209
UPDATE vehiculo SET estado_operacion = 'MANTENIMIENTO' WHERE id_vehiculo = 9903;
INSERT INTO traslado_vehiculo (id_vehiculo, sucursal_origen, sucursal_destino, km_recorridos, motivo, fecha_traslado)
VALUES (9903, 9921, 9901, 10, 'REBALANCEO', SYSDATE);
ROLLBACK;
-- R9: traslado histórico (anterior a la última ubicación) desde la 9901:
-- solo se validan los datos de la fila. Esperado: 1 fila creada (se deshace)
INSERT INTO traslado_vehiculo (id_vehiculo, sucursal_origen, sucursal_destino, km_recorridos, motivo, fecha_traslado)
VALUES (9903, 9901, 9921, 10, 'REBALANCEO', TO_DATE('2026-01-15 10:00:00', 'YYYY-MM-DD HH24:MI:SS'));
ROLLBACK;

-- R10 (ubicación): la 9921 queda con capacidad 1 (ya tiene al 9903) y otro
-- vehículo entra. Esperado: ORA-20210 (0 filas si no hay otro vehículo con ubicación)
UPDATE sucursal SET capacidad_vehiculos = 1 WHERE id_sucursal = 9921;
UPDATE ubicacion_vehiculo SET id_sucursal = 9921
 WHERE id_vehiculo = (SELECT MIN(id_vehiculo) FROM ubicacion_vehiculo
                       WHERE id_vehiculo <> 9903 AND eliminado = 'N');
ROLLBACK;
-- R10 (sucursal): bajar la capacidad de una sucursal con 2 o más vehículos
-- a 1. Esperado: ORA-20210 (0 filas si ninguna tiene 2)
UPDATE sucursal SET capacidad_vehiculos = 1
 WHERE id_sucursal = (SELECT id_sucursal FROM ubicacion_vehiculo WHERE eliminado = 'N'
                       GROUP BY id_sucursal HAVING COUNT(*) >= 2
                       ORDER BY id_sucursal FETCH FIRST 1 ROWS ONLY);
ROLLBACK;

-- R11: facturar un contrato RESERVADO. Esperado: ORA-20211
INSERT INTO factura (id_contrato, fecha_emision, subtotal, isv, total, observaciones)
VALUES (9907, SYSDATE, 100, 15, 115, 'Prueba F10');
ROLLBACK;
-- R11: total distinto de subtotal + ISV. Esperado: ORA-20211 (antes que el CHECK)
INSERT INTO factura (id_contrato, fecha_emision, subtotal, isv, total, observaciones)
VALUES (9907, SYSDATE, 100, 15, 120, 'Prueba F10');
ROLLBACK;
-- R11 "una sola vez": 9911 ya tiene la factura 9913.
-- Esperado: ORA-00001 (uk_factura_contrato)
INSERT INTO factura (id_contrato, fecha_emision, subtotal, isv, total, observaciones)
VALUES (9911, SYSDATE, 100, 15, 115, 'Prueba F10');
ROLLBACK;

-- R12: negativos y fuera de rango. Esperado: ORA-20212 en los cuatro
UPDATE servicio_renta SET costo_diario = -1
 WHERE id_servicio = (SELECT MIN(id_servicio) FROM servicio_renta);
UPDATE modelo_vehiculo SET tarifa_diaria = -1 WHERE id_modelo = 9901;
UPDATE ubicacion_vehiculo SET nivel_combustible = 150 WHERE id_vehiculo = 9903;
UPDATE sucursal SET capacidad_vehiculos = 0 WHERE id_sucursal = 9921;
ROLLBACK;

-- Esperado: el mismo último evento que al inicio (ningún caso dejó eventos)
SELECT MAX(orden_evento) AS ultimo_evento FROM bitacora_replicacion;

-- =====================================================================
-- C. Los procedimientos del 20 pasan por los triggers sin errores
-- (cambia datos: el contrato 9907 queda FINALIZADO y facturado)
-- =====================================================================
-- esperado: "Contrato 9907 ACTIVO, vehículo 9903 RENTADO"
EXEC activar_contrato(9907)
-- esperado: "Contrato 9907 FINALIZADO ... sucursal 9901 con <km + 100> km"
DECLARE
  v_km NUMBER;
BEGIN
  SELECT kilometraje + 100 INTO v_km FROM vehiculo WHERE id_vehiculo = 9903;
  finalizar_contrato(9907, v_km, 50);
END;
/
-- esperado: "Traslado <id>: vehículo 9903 de la sucursal 9901 a la 9921, 10 km"
EXEC trasladar_vehiculo(9903, 9901, 9921, 10, 'REBALANCEO')
-- renta base 2 días x 1240 = 2480. Esperado: 1 línea, subtotal 2480.00,
-- ISV 372.00, total 2852.00 HNL
EXEC facturar_contrato(9907, NULL, 'Prueba F10')

-- un id_transaccion por llamada, secuencia 1..n
COLUMN id_transaccion FORMAT A36
COLUMN columnas_modificadas FORMAT A45
SELECT id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas
  FROM bitacora_replicacion
 WHERE fecha_hora_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '10' MINUTE
 ORDER BY orden_evento;
SPOOL OFF

-- =====================================================================
-- B. Como REPLICADOR (copiar y pegar en una sesión de REPLICADOR)
-- =====================================================================
-- B1. El trigger no ignora a REPLICADOR (DML directo, sin el motor).
-- Esperado: ORA-20208
-- UPDATE rutasur.vehiculo SET kilometraje = kilometraje - 1 WHERE id_vehiculo = 9903;
-- ROLLBACK;
--
-- B2. Evento recibido que viola R8 -> conflicto REGLA_NEGOCIO.
-- repl_mysql solo tiene SELECT y UPDATE sobre la bitácora de MySQL
-- (mysql/05_bitacora.sql), así que el evento falso lo inserta Jorge. Este
-- bloque arma su INSERT con la versión y el kilometraje actuales de Oracle:
-- un UPDATE de unidades 9903 sin conflicto de versión, con 1000 km menos.
-- SET SERVEROUTPUT ON
-- DECLARE
--   v_ver NUMBER;
--   v_km  NUMBER;
-- BEGIN
--   SELECT version_registro, kilometraje INTO v_ver, v_km FROM rutasur.vehiculo WHERE id_vehiculo = 9903;
--   DBMS_OUTPUT.PUT_LINE('INSERT INTO bitacora_replicacion (id_transaccion, secuencia, tabla_afectada, '
--     || 'id_registro, tipo_operacion, columnas_modificadas, datos_anteriores_json, datos_nuevos_json, '
--     || 'nodo_origen, usuario_bd, version_anterior, version_nueva)');
--   DBMS_OUTPUT.PUT_LINE('VALUES (UUID(), 1, ''unidades'', ''9903'', ''UPDATE'', ''["odometro_km"]'', '
--     || '''{"unidad_id":9903,"odometro_km":' || v_km || '}'', '
--     || 'CONCAT(''{"unidad_id":9903,"odometro_km":' || (v_km - 1000) || ',"version_registro":' || (v_ver + 1)
--     || ',"fecha_ultima_mod_utc":"'', DATE_FORMAT(UTC_TIMESTAMP(6), ''%Y-%m-%dT%H:%i:%s.%f''), ''"}''), '
--     || '''MYSQL'', ''prueba_f10'', ' || v_ver || ', ' || (v_ver + 1) || ');');
-- END;
-- /
-- Jorge corre ese INSERT en MySQL (con su usuario, no con repl_mysql).
-- Después, como REPLICADOR (si JOB_RECEPCION está encendido, ya lo procesó):
-- EXEC pkg_replicacion.procesar_recepcion('MANUAL')
-- -- esperado: REGLA_NEGOCIO, RECHAZADO, PENDIENTE, MYSQL_A_ORA, vehiculo 9903
-- SELECT id_conflicto, direccion, tabla, id_registro, tipo, resultado, estado
--   FROM rutasur.conflictos_replicacion
--  WHERE tipo = 'REGLA_NEGOCIO' ORDER BY id_conflicto DESC FETCH FIRST 1 ROWS ONLY;
-- -- esperado: CONFLICTO, 0 intentos, "REGLA_NEGOCIO: ORA-20208: R8: ..."
-- SELECT "estado_replicacion", "intentos_replicacion", "mensaje_error"
--   FROM "bitacora_replicacion"@flotamax WHERE "usuario_bd" = 'prueba_f10';
-- COMMIT;
-- -- esperado: kilometraje y versión sin cambio
-- SELECT kilometraje, version_registro FROM rutasur.vehiculo WHERE id_vehiculo = 9903;
-- El conflicto queda PENDIENTE: se puede cerrar desde el dashboard con
-- RESOLVER_CONFLICTO y DESTINO (se queda el kilometraje de Oracle).
