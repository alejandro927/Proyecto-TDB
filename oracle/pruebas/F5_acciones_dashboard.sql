-- F5: la interfaz pide acciones. Como DASHBOARD (solo puede insertar).
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
DECLARE
  v_evento    VARCHAR2(36);
  v_conflicto NUMBER;
BEGIN
  -- 1. reprocesar la DLQ de T8 (se pide con el evento real; va toda su transacción)
  SELECT b.id_evento INTO v_evento
    FROM rutasur.bitacora_replicacion b
   WHERE b.tabla_afectada = 'sucursal' AND b.id_registro = '9901' AND b.estado_replicacion = 'DLQ'
   ORDER BY b.orden_evento DESC FETCH FIRST 1 ROWS ONLY;
  INSERT INTO rutasur.acciones_operador (usuario_web, tipo_accion, id_evento, comentario)
  VALUES ('lloyd', 'REPROCESAR_DLQ', v_evento, 'Prueba F5: el falso ya se descartó');
  -- 2. resolver T4 (contrato 9907) con la versión de Oracle
  SELECT MAX(id_conflicto) INTO v_conflicto FROM rutasur.conflictos_replicacion
   WHERE id_registro = '9907' AND estado = 'PENDIENTE';
  INSERT INTO rutasur.acciones_operador (usuario_web, tipo_accion, id_conflicto, resolucion)
  VALUES ('lloyd', 'RESOLVER_CONFLICTO', v_conflicto, 'ORIGEN');
  -- 3. reconciliación a pedido
  INSERT INTO rutasur.acciones_operador (usuario_web, tipo_accion)
  VALUES ('lloyd', 'RECONCILIAR');
  COMMIT;
  DBMS_OUTPUT.PUT_LINE('Acciones pedidas: DLQ ' || v_evento || ', conflicto ' || v_conflicto);
END;
/
-- esperado: ORA-01031 (DASHBOARD no puede cambiar ni borrar acciones)
UPDATE rutasur.acciones_operador SET estado = 'HECHA';
DELETE FROM rutasur.acciones_operador;
ROLLBACK;
SPOOL OFF
