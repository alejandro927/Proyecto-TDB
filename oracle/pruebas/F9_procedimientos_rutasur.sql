-- F9: procedimientos de negocio (archivo 20). Como RUTASUR.
-- Los errores esperados no cambian nada ni dejan eventos.
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/procedimientos.log APPEND
-- 0. Preparación: sucursal de destino y contrato nuevo (abril, no se cruza
--    con 9907 ni 9915).
INSERT INTO sucursal (id_sucursal, nombre_sucursal, ciudad, pais, tipo_sucursal, capacidad_vehiculos)
VALUES (9921, 'Prueba traslados', 'San Pedro Sula', 'HN', 'PATIO', 5);
INSERT INTO contrato_renta (id_contrato, id_cliente, id_vehiculo, sucursal_retiro, sucursal_devolucion,
                            fecha_inicio, fecha_fin, estado_contrato, prioridad)
VALUES (9931, 9905, 9903, 9901, 9901,
        TO_DATE('2027-04-01 08:00:00', 'YYYY-MM-DD HH24:MI:SS'),
        TO_DATE('2027-04-04 08:00:00', 'YYYY-MM-DD HH24:MI:SS'), 'RESERVADO', 2);
UPDATE cliente_renta SET licencia_vigente = 'S' WHERE id_cliente = 9905;
UPDATE vehiculo SET estado_operacion = 'MANTENIMIENTO' WHERE id_vehiculo = 9903;
COMMIT;

-- 1. activar_contrato
-- esperado: ORA-20200 (transacción abierta; el ROLLBACK la cierra)
UPDATE vehiculo SET kilometraje = kilometraje WHERE id_vehiculo = 9903;
EXEC activar_contrato(9931)
ROLLBACK;
-- esperado: ORA-20204 R4 (9911 está FINALIZADO)
EXEC activar_contrato(9911)
-- esperado: ORA-20201 R1 (vehículo en MANTENIMIENTO)
EXEC activar_contrato(9931)
UPDATE vehiculo SET estado_operacion = 'DISPONIBLE' WHERE id_vehiculo = 9903;
COMMIT;
-- esperado: "Contrato 9931 ACTIVO, vehículo 9903 RENTADO"
EXEC activar_contrato(9931)
-- esperado: ORA-20201 R1 (el vehículo ya está RENTADO)
EXEC activar_contrato(9907)

-- 2. finalizar_contrato
-- esperado: ORA-20208 R8 (el kilometraje no puede bajar)
EXEC finalizar_contrato(9931, 100, 75)
-- esperado: "Contrato 9931 FINALIZADO ... sucursal 9901 con <km + 500> km"
DECLARE
  v_km NUMBER;
BEGIN
  SELECT kilometraje + 500 INTO v_km FROM vehiculo WHERE id_vehiculo = 9903;
  finalizar_contrato(9931, v_km, 75);
END;
/

-- 3. trasladar_vehiculo
-- esperado: ORA-20209 R9 (destino igual al origen)
EXEC trasladar_vehiculo(9903, 9901, 9901, 25, 'REBALANCEO')
-- esperado: ORA-20209 R9 (no está en la sucursal 9921)
EXEC trasladar_vehiculo(9903, 9921, 9901, 25, 'REBALANCEO')
-- esperado: "Traslado <id>: vehículo 9903 de la sucursal 9901 a la 9921, 25 km"
EXEC trasladar_vehiculo(9903, 9901, 9921, 25, 'REBALANCEO')

-- 4. facturar_contrato
-- esperado: ORA-20211 R11 (9907 está RESERVADO)
EXEC facturar_contrato(9907)
-- esperado: ORA-20211 R11 (9911 ya tiene la factura 9913)
EXEC facturar_contrato(9911)
-- renta base 3 días x 1240 = 3720 (ISV), seguro 3 x 250 = 750 (ISV),
-- GPS 2 x 150 = 300 (sin ISV). Esperado: 3 líneas, subtotal 4770.00,
-- ISV 670.50, total 5440.50 HNL (si no cambiaron tarifas ni costos)
DECLARE
  v_seguro NUMBER;
  v_gps    NUMBER;
BEGIN
  SELECT MIN(id_servicio) INTO v_seguro FROM servicio_renta WHERE tipo_servicio = 'SEGURO' AND eliminado = 'N';
  SELECT MIN(id_servicio) INTO v_gps FROM servicio_renta WHERE descripcion LIKE 'GPS%' AND eliminado = 'N';
  facturar_contrato(9931,
    '[{"id_servicio":' || v_seguro || '},{"id_servicio":' || v_gps || ',"dias":2,"aplica_isv":"N"}]',
    'Prueba procedimientos de negocio');
END;
/
-- esperado: ORA-20211 R11 (ya facturado)
EXEC facturar_contrato(9931)

-- 5. Bitácora: un id_transaccion por llamada que funcionó, secuencia 1..n
COLUMN id_transaccion FORMAT A36
COLUMN columnas_modificadas FORMAT A45
SELECT id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas
  FROM bitacora_replicacion
 WHERE fecha_hora_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '30' MINUTE
 ORDER BY orden_evento;
SPOOL OFF
