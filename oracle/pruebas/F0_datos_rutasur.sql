-- F0: registros de prueba de las políticas por tabla (ids 99xx). Como RUTASUR.
-- Todo en UNA transacción: 7 eventos con el mismo id_transaccion, que el
-- envío debe aplicar juntos (padres primero, por secuencia).
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
INSERT INTO sucursal (id_sucursal, nombre_sucursal, ciudad, pais, tipo_sucursal, capacidad_vehiculos)
VALUES (9901, 'Prueba politicas', 'Tegucigalpa', 'HN', 'CIUDAD', 30);
INSERT INTO modelo_vehiculo (id_modelo, marca, modelo, categoria, capacidad_pasajeros, tarifa_diaria)
VALUES (9901, 'Toyota', 'Prueba F2', 'SEDAN', 5, 1240);
INSERT INTO vehiculo (id_vehiculo, placa, vin, id_modelo, anio, kilometraje, transmision_automatica, estado_operacion)
VALUES (9903, 'PFZ9903', 'F2PRUEBA000009903', 9901, 2024, 50000, 'S', 'DISPONIBLE');
INSERT INTO cliente_renta (id_cliente, nombre_completo, tipo_documento, num_documento, telefono, correo,
                           pais_origen, licencia_vigente, fecha_registro)
VALUES (9905, 'Cliente Prueba F2', 'DNI', '0801199909905', '9999-0001', 'f2@prueba.hn',
        'HN', 'S', TO_DATE('2026-12-15 08:00:00', 'YYYY-MM-DD HH24:MI:SS'));
-- T4: contrato reservado (enero)
INSERT INTO contrato_renta (id_contrato, id_cliente, id_vehiculo, sucursal_retiro, sucursal_devolucion,
                            fecha_inicio, fecha_fin, estado_contrato, prioridad)
VALUES (9907, 9905, 9903, 9901, 9901,
        TO_DATE('2027-01-10 08:00:00', 'YYYY-MM-DD HH24:MI:SS'),
        TO_DATE('2027-01-12 08:00:00', 'YYYY-MM-DD HH24:MI:SS'), 'RESERVADO', 2);
-- T5 y T6: contrato cerrado (febrero) con su factura
INSERT INTO contrato_renta (id_contrato, id_cliente, id_vehiculo, sucursal_retiro, sucursal_devolucion,
                            fecha_inicio, fecha_fin, estado_contrato, prioridad)
VALUES (9911, 9905, 9903, 9901, 9901,
        TO_DATE('2027-02-01 08:00:00', 'YYYY-MM-DD HH24:MI:SS'),
        TO_DATE('2027-02-03 08:00:00', 'YYYY-MM-DD HH24:MI:SS'), 'FINALIZADO', 2);
INSERT INTO factura (id_factura, id_contrato, fecha_emision, subtotal, isv, total, observaciones)
VALUES (9913, 9911, TO_DATE('2027-02-03 09:00:00', 'YYYY-MM-DD HH24:MI:SS'), 248, 37.2, 285.2, 'Prueba F2');
COMMIT;
-- esperado: 7 eventos PENDIENTE con el mismo id_transaccion, secuencia 1 a 7
SELECT orden_evento, id_transaccion, secuencia, tabla_afectada, id_registro, estado_replicacion
  FROM bitacora_replicacion
 WHERE id_registro IN ('9901', '9903', '9905', '9907', '9911', '9913')
   AND estado_replicacion = 'PENDIENTE'
 ORDER BY orden_evento;
SPOOL OFF
