-- F2: cambios en Oracle para las pruebas T1 a T8. Como RUTASUR, después de F1.
-- Cada COMMIT es una transacción distinta.
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
-- T1 sucursal (gana Oracle)
UPDATE sucursal SET nombre_sucursal = 'Prueba politicas Oracle' WHERE id_sucursal = 9901;
COMMIT;
-- T2 vehículo (gana MySQL por fecha, pero el kilometraje queda en el mayor)
UPDATE vehiculo SET estado_operacion = 'MANTENIMIENTO', kilometraje = 60000 WHERE id_vehiculo = 9903;
COMMIT;
-- T3 cliente (fusión: nombre solo cambia en Oracle; correo cambia en las dos)
UPDATE cliente_renta SET nombre_completo = 'Cliente Prueba F2 Oracle', correo = 'f2-oracle@prueba.hn'
 WHERE id_cliente = 9905;
COMMIT;
-- T4 contrato (MySQL confirmó primero: este queda pendiente)
UPDATE contrato_renta SET prioridad = 1 WHERE id_contrato = 9907;
COMMIT;
-- T5 factura (solo inserción)
UPDATE factura SET observaciones = 'Cambio no permitido' WHERE id_factura = 9913;
COMMIT;
-- T6 contrato cerrado
UPDATE contrato_renta SET prioridad = 1 WHERE id_contrato = 9911;
COMMIT;
-- T7 doble reserva: 1 al 5 de marzo (hora local), mismo vehículo que el 9916 de MySQL
INSERT INTO contrato_renta (id_contrato, id_cliente, id_vehiculo, sucursal_retiro, sucursal_devolucion,
                            fecha_inicio, fecha_fin, estado_contrato, prioridad)
VALUES (9915, 9905, 9903, 9901, 9901,
        TO_DATE('2027-03-01 08:00:00', 'YYYY-MM-DD HH24:MI:SS'),
        TO_DATE('2027-03-05 08:00:00', 'YYYY-MM-DD HH24:MI:SS'), 'RESERVADO', 2);
COMMIT;
-- T8 transacción como unidad: un cambio real (secuencia 1) y, en la MISMA
-- transacción, un evento falso (secuencia 2) sobre un servicio que no existe
-- en MySQL. Ninguno de los dos debe aplicarse.
DECLARE
  v_tx    VARCHAR2(36);
  v_fecha VARCHAR2(30) := TO_CHAR(SYS_EXTRACT_UTC(SYSTIMESTAMP), 'YYYY-MM-DD"T"HH24:MI:SS.FF6');
BEGIN
  UPDATE sucursal SET capacidad_vehiculos = 25 WHERE id_sucursal = 9901;
  SELECT id_transaccion INTO v_tx FROM bitacora_replicacion
   WHERE tabla_afectada = 'sucursal' AND id_registro = '9901'
   ORDER BY orden_evento DESC FETCH FIRST 1 ROWS ONLY;
  INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas,
     datos_anteriores_json, datos_nuevos_json, version_anterior, version_nueva)
  VALUES
    (v_tx, 2, 'servicio_renta', '99999', 'UPDATE', '["descripcion"]',
     '{"id_servicio":99999}',
     '{"id_servicio":99999,"descripcion":"prueba unidad","version_registro":2,"fecha_ultima_mod_utc":"'
       || v_fecha || '"}',
     1, 2);
  COMMIT;
  DBMS_OUTPUT.PUT_LINE('T8: transacción ' || v_tx);
END;
/
-- esperado: 9 eventos PENDIENTE (T1 a T7, y los 2 de T8 con el mismo id_transaccion)
SELECT orden_evento, id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
       version_anterior, version_nueva
  FROM bitacora_replicacion
 WHERE estado_replicacion = 'PENDIENTE'
 ORDER BY orden_evento;
SPOOL OFF
