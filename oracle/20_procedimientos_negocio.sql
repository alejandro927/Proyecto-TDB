-- =====================================================================
-- 20_procedimientos_negocio.sql  -  RutaSur (Oracle)
-- Los 4 procedimientos de "Transacciones de negocio" del enunciado, con
-- la misma lógica y validaciones que los de FlotaMax (MySQL, archivo 08):
--   activar_contrato    contrato (ACTIVO) + vehículo (RENTADO)
--   finalizar_contrato  contrato (FINALIZADO) + vehículo (DISPONIBLE y km)
--                       + ubicación (sucursal de devolución)
--   trasladar_vehiculo  traslado + ubicación + km del vehículo
--   facturar_contrato   factura + sus líneas de detalle
--
-- Cada uno es UNA transacción: valida, hace todos los cambios y un solo
-- COMMIT al final. Si algo falla: ROLLBACK y ORA-202xx (el número es la
-- regla del enunciado):
--   -20200 transacción abierta en la sesión (no toca nada)
--   -20201 R1 estado del vehículo       -20208 R8 kilometraje
--   -20202 R2 doble reserva             -20209 R9 traslado
--   -20203 R3 licencia                  -20210 R10 capacidad de la sucursal
--   -20204 R4 ciclo de vida             -20211 R11 facturación
--   -20207 R7 vehículo de baja          -20212 R12 valor inválido
--   -20220 el registro no existe        -20299 error inesperado (con el original)
--
-- id_transaccion: lo ponen los triggers del 09 con
-- DBMS_TRANSACTION.LOCAL_TRANSACTION_ID. Todos los cambios de una llamada
-- salen con el mismo id_transaccion y secuencia 1..n, en el orden en que
-- se hacen. Por eso la llamada tiene que empezar sin transacción abierta:
-- si no, sus eventos quedarían mezclados con cambios anteriores de la sesión.
--
-- Orden de bloqueo en los 4: contrato -> vehículo -> ubicación -> sucursal.
-- Fechas (ubicación, traslado, factura): SYSDATE, hora local (UTC-6).
-- Montos en HNL. ISV: PORCENTAJE_ISV de parametros_replicacion.
-- Ejecutar como RUTASUR, después del 09. Sin GRANT a DASHBOARD: la web no
-- ejecuta lógica de negocio.
-- =====================================================================
SET DEFINE OFF
SET SQLBLANKLINES ON

-- ---------------------------------------------------------------------
-- Auxiliar (R10): la sucursal tiene espacio para un vehículo más.
-- Bloquea la sucursal para que dos llamadas no ocupen el último espacio.
-- No hace COMMIT: es parte de la transacción de quien la llama.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE prc_validar_capacidad(p_id_sucursal IN NUMBER,
                                                  p_id_vehiculo IN NUMBER) AS
  v_capacidad sucursal.capacidad_vehiculos%TYPE;
  v_ocupados  NUMBER;
BEGIN
  BEGIN
    SELECT capacidad_vehiculos INTO v_capacidad
      FROM sucursal
     WHERE id_sucursal = p_id_sucursal AND eliminado = 'N'
       FOR UPDATE;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      RAISE_APPLICATION_ERROR(-20220, 'La sucursal ' || p_id_sucursal || ' no existe o está eliminada');
  END;
  -- el vehículo que se mueve no cuenta (puede que ya esté ahí)
  SELECT COUNT(*) INTO v_ocupados
    FROM ubicacion_vehiculo
   WHERE id_sucursal = p_id_sucursal
     AND eliminado   = 'N'
     AND id_vehiculo <> p_id_vehiculo;
  IF v_ocupados + 1 > v_capacidad THEN
    RAISE_APPLICATION_ERROR(-20210, 'R10: la sucursal ' || p_id_sucursal || ' está llena ('
                            || v_ocupados || ' de ' || v_capacidad || ' vehículos)');
  END IF;
END prc_validar_capacidad;
/
SHOW ERRORS PROCEDURE prc_validar_capacidad

-- ---------------------------------------------------------------------
-- 1. ACTIVAR CONTRATO: RESERVADO -> ACTIVO, vehículo -> RENTADO
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE activar_contrato(p_id_contrato IN NUMBER) AS
  v_estado    contrato_renta.estado_contrato%TYPE;
  v_cliente   contrato_renta.id_cliente%TYPE;
  v_vehiculo  contrato_renta.id_vehiculo%TYPE;
  v_inicio    contrato_renta.fecha_inicio%TYPE;
  v_fin       contrato_renta.fecha_fin%TYPE;
  v_estado_v  vehiculo.estado_operacion%TYPE;
  v_licencia  cliente_renta.licencia_vigente%TYPE;
  v_traslapes NUMBER;
  v_code      NUMBER;
  v_msg       VARCHAR2(2000);
BEGIN
  IF DBMS_TRANSACTION.LOCAL_TRANSACTION_ID IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20200, 'Hay una transacción abierta en la sesión: '
                            || 'COMMIT o ROLLBACK antes de llamar a activar_contrato');
  END IF;
  BEGIN
    BEGIN
      SELECT estado_contrato, id_cliente, id_vehiculo, fecha_inicio, fecha_fin
        INTO v_estado, v_cliente, v_vehiculo, v_inicio, v_fin
        FROM contrato_renta
       WHERE id_contrato = p_id_contrato AND eliminado = 'N'
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        RAISE_APPLICATION_ERROR(-20220, 'El contrato ' || p_id_contrato || ' no existe');
    END;
    -- R4 y R5: solo RESERVADO -> ACTIVO
    IF v_estado <> 'RESERVADO' THEN
      RAISE_APPLICATION_ERROR(-20204, 'R4: solo se activa un contrato RESERVADO (el '
                              || p_id_contrato || ' está ' || v_estado || ')');
    END IF;

    BEGIN
      SELECT estado_operacion INTO v_estado_v
        FROM vehiculo
       WHERE id_vehiculo = v_vehiculo AND eliminado = 'N'
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        RAISE_APPLICATION_ERROR(-20220, 'El vehículo ' || v_vehiculo || ' no existe');
    END;
    -- R1 (y no puede estar rentado en otro contrato)
    IF v_estado_v IN ('RETENIDO', 'MANTENIMIENTO', 'BAJA') THEN
      RAISE_APPLICATION_ERROR(-20201, 'R1: el vehículo ' || v_vehiculo || ' está ' || v_estado_v);
    ELSIF v_estado_v <> 'DISPONIBLE' THEN
      RAISE_APPLICATION_ERROR(-20201, 'R1: el vehículo ' || v_vehiculo || ' no está DISPONIBLE (está '
                              || v_estado_v || ')');
    END IF;

    -- R3
    BEGIN
      SELECT licencia_vigente INTO v_licencia
        FROM cliente_renta
       WHERE id_cliente = v_cliente;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_licencia := NULL;
    END;
    IF NVL(v_licencia, 'N') <> 'S' THEN
      RAISE_APPLICATION_ERROR(-20203, 'R3: el cliente ' || v_cliente || ' no tiene licencia vigente');
    END IF;

    -- R2: ningún otro contrato RESERVADO/ACTIVO del mismo vehículo se cruza
    -- (las fechas de los dos están en hora local)
    SELECT COUNT(*) INTO v_traslapes
      FROM contrato_renta
     WHERE id_vehiculo  = v_vehiculo
       AND id_contrato <> p_id_contrato
       AND eliminado    = 'N'
       AND estado_contrato IN ('RESERVADO', 'ACTIVO')
       AND fecha_inicio < v_fin
       AND fecha_fin    > v_inicio;
    IF v_traslapes > 0 THEN
      RAISE_APPLICATION_ERROR(-20202, 'R2: el vehículo ' || v_vehiculo
                              || ' tiene otro contrato con fechas que se cruzan');
    END IF;

    -- R6: los dos cambios en la misma transacción
    UPDATE contrato_renta SET estado_contrato  = 'ACTIVO'  WHERE id_contrato = p_id_contrato;
    UPDATE vehiculo       SET estado_operacion = 'RENTADO' WHERE id_vehiculo = v_vehiculo;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('Contrato ' || p_id_contrato || ' ACTIVO, vehículo ' || v_vehiculo || ' RENTADO');
  EXCEPTION
    WHEN OTHERS THEN
      v_code := SQLCODE;
      v_msg  := SUBSTR(SQLERRM, 1, 2000);
      ROLLBACK;
      IF v_code BETWEEN -20299 AND -20200 THEN
        RAISE;
      END IF;
      RAISE_APPLICATION_ERROR(-20299, 'activar_contrato: ' || v_msg);
  END;
END activar_contrato;
/
SHOW ERRORS PROCEDURE activar_contrato

-- ---------------------------------------------------------------------
-- 2. FINALIZAR CONTRATO: ACTIVO -> FINALIZADO, vehículo -> DISPONIBLE con
-- el kilometraje nuevo, ubicación -> sucursal de devolución con el
-- combustible (0 a 100 %). Si el vehículo no tenía ubicación, se crea.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE finalizar_contrato(p_id_contrato       IN NUMBER,
                                               p_kilometraje       IN NUMBER,
                                               p_nivel_combustible IN NUMBER) AS
  v_estado     contrato_renta.estado_contrato%TYPE;
  v_vehiculo   contrato_renta.id_vehiculo%TYPE;
  v_devolucion contrato_renta.sucursal_devolucion%TYPE;
  v_km         vehiculo.kilometraje%TYPE;
  v_estado_v   vehiculo.estado_operacion%TYPE;
  v_ubicacion  ubicacion_vehiculo.id_ubicacion%TYPE;
  v_code       NUMBER;
  v_msg        VARCHAR2(2000);
BEGIN
  IF DBMS_TRANSACTION.LOCAL_TRANSACTION_ID IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20200, 'Hay una transacción abierta en la sesión: '
                            || 'COMMIT o ROLLBACK antes de llamar a finalizar_contrato');
  END IF;
  BEGIN
    BEGIN
      SELECT estado_contrato, id_vehiculo, sucursal_devolucion
        INTO v_estado, v_vehiculo, v_devolucion
        FROM contrato_renta
       WHERE id_contrato = p_id_contrato AND eliminado = 'N'
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        RAISE_APPLICATION_ERROR(-20220, 'El contrato ' || p_id_contrato || ' no existe');
    END;
    -- R4: solo ACTIVO -> FINALIZADO
    IF v_estado <> 'ACTIVO' THEN
      RAISE_APPLICATION_ERROR(-20204, 'R4: solo se finaliza un contrato ACTIVO (el '
                              || p_id_contrato || ' está ' || v_estado || ')');
    END IF;

    BEGIN
      SELECT kilometraje, estado_operacion INTO v_km, v_estado_v
        FROM vehiculo
       WHERE id_vehiculo = v_vehiculo
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        RAISE_APPLICATION_ERROR(-20220, 'El vehículo ' || v_vehiculo || ' no existe');
    END;
    -- R7: de BAJA no vuelve a DISPONIBLE
    IF v_estado_v = 'BAJA' THEN
      RAISE_APPLICATION_ERROR(-20207, 'R7: el vehículo ' || v_vehiculo || ' está de BAJA');
    END IF;
    -- R8 y R12
    IF p_kilometraje IS NULL OR p_kilometraje < v_km THEN
      RAISE_APPLICATION_ERROR(-20208, 'R8: el kilometraje no puede bajar (actual ' || v_km
                              || ', nuevo ' || NVL(TO_CHAR(p_kilometraje), 'NULL') || ')');
    END IF;
    IF p_nivel_combustible IS NULL OR p_nivel_combustible NOT BETWEEN 0 AND 100 THEN
      RAISE_APPLICATION_ERROR(-20212, 'R12: nivel de combustible inválido (0 a 100 %)');
    END IF;

    -- ubicación actual (puede no tener)
    BEGIN
      SELECT id_ubicacion INTO v_ubicacion
        FROM ubicacion_vehiculo
       WHERE id_vehiculo = v_vehiculo
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_ubicacion := NULL;
    END;

    -- R10
    prc_validar_capacidad(v_devolucion, v_vehiculo);

    -- R6: contrato, vehículo y ubicación en la misma transacción
    UPDATE contrato_renta SET estado_contrato = 'FINALIZADO' WHERE id_contrato = p_id_contrato;
    UPDATE vehiculo
       SET estado_operacion = 'DISPONIBLE', kilometraje = p_kilometraje
     WHERE id_vehiculo = v_vehiculo;
    IF v_ubicacion IS NULL THEN
      INSERT INTO ubicacion_vehiculo (id_vehiculo, id_sucursal, nivel_combustible, fecha_actualizacion)
      VALUES (v_vehiculo, v_devolucion, p_nivel_combustible, SYSDATE);
    ELSE
      UPDATE ubicacion_vehiculo
         SET id_sucursal = v_devolucion, nivel_combustible = p_nivel_combustible,
             fecha_actualizacion = SYSDATE, eliminado = 'N'
       WHERE id_ubicacion = v_ubicacion;
    END IF;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('Contrato ' || p_id_contrato || ' FINALIZADO, vehículo ' || v_vehiculo
                         || ' DISPONIBLE en la sucursal ' || v_devolucion || ' con ' || p_kilometraje || ' km');
  EXCEPTION
    WHEN OTHERS THEN
      v_code := SQLCODE;
      v_msg  := SUBSTR(SQLERRM, 1, 2000);
      ROLLBACK;
      IF v_code BETWEEN -20299 AND -20200 THEN
        RAISE;
      END IF;
      RAISE_APPLICATION_ERROR(-20299, 'finalizar_contrato: ' || v_msg);
  END;
END finalizar_contrato;
/
SHOW ERRORS PROCEDURE finalizar_contrato

-- ---------------------------------------------------------------------
-- 3. TRASLADAR VEHÍCULO (R9): traslado + ubicación + kilometraje
-- p_motivo: REBALANCEO, MANTENIMIENTO o DEVOLUCION
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE trasladar_vehiculo(p_id_vehiculo      IN NUMBER,
                                               p_sucursal_origen  IN NUMBER,
                                               p_sucursal_destino IN NUMBER,
                                               p_km_recorridos    IN NUMBER,
                                               p_motivo           IN VARCHAR2) AS
  v_motivo    VARCHAR2(4000) := UPPER(TRIM(p_motivo));
  v_estado_v  vehiculo.estado_operacion%TYPE;
  v_ubicacion ubicacion_vehiculo.id_ubicacion%TYPE;
  v_actual    ubicacion_vehiculo.id_sucursal%TYPE;
  v_traslado  traslado_vehiculo.id_traslado%TYPE;
  v_code      NUMBER;
  v_msg       VARCHAR2(2000);
BEGIN
  IF DBMS_TRANSACTION.LOCAL_TRANSACTION_ID IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20200, 'Hay una transacción abierta en la sesión: '
                            || 'COMMIT o ROLLBACK antes de llamar a trasladar_vehiculo');
  END IF;
  BEGIN
    -- R9 y R12: km > 0, motivo válido, destino distinto
    IF p_km_recorridos IS NULL OR p_km_recorridos <= 0 THEN
      RAISE_APPLICATION_ERROR(-20209, 'R9: los km recorridos deben ser mayores que cero');
    END IF;
    IF v_motivo IS NULL OR v_motivo NOT IN ('REBALANCEO', 'MANTENIMIENTO', 'DEVOLUCION') THEN
      RAISE_APPLICATION_ERROR(-20209, 'R9: motivo inválido (REBALANCEO, MANTENIMIENTO o DEVOLUCION)');
    END IF;
    IF p_sucursal_destino IS NULL OR p_sucursal_destino = p_sucursal_origen THEN
      RAISE_APPLICATION_ERROR(-20209, 'R9: la sucursal de destino debe ser distinta de la de origen');
    END IF;

    BEGIN
      SELECT estado_operacion INTO v_estado_v
        FROM vehiculo
       WHERE id_vehiculo = p_id_vehiculo AND eliminado = 'N'
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        RAISE_APPLICATION_ERROR(-20220, 'El vehículo ' || p_id_vehiculo || ' no existe');
    END;
    -- R9: DISPONIBLE, o en MANTENIMIENTO si el motivo es MANTENIMIENTO
    IF NOT (v_estado_v = 'DISPONIBLE'
            OR (v_estado_v = 'MANTENIMIENTO' AND v_motivo = 'MANTENIMIENTO')) THEN
      RAISE_APPLICATION_ERROR(-20209, 'R9: el vehículo ' || p_id_vehiculo || ' está ' || v_estado_v
                              || ' (se traslada DISPONIBLE, o en MANTENIMIENTO con motivo MANTENIMIENTO)');
    END IF;

    -- R9: tiene que estar en la sucursal de origen
    BEGIN
      SELECT id_ubicacion, id_sucursal INTO v_ubicacion, v_actual
        FROM ubicacion_vehiculo
       WHERE id_vehiculo = p_id_vehiculo AND eliminado = 'N'
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_actual := NULL;
    END;
    IF v_actual IS NULL OR v_actual <> p_sucursal_origen THEN
      RAISE_APPLICATION_ERROR(-20209, 'R9: el vehículo ' || p_id_vehiculo || ' no está en la sucursal '
                              || p_sucursal_origen || ' (está en ' || NVL(TO_CHAR(v_actual), 'ninguna') || ')');
    END IF;

    -- R9 y R10: capacidad del destino
    prc_validar_capacidad(p_sucursal_destino, p_id_vehiculo);

    -- los tres cambios en una sola transacción
    INSERT INTO traslado_vehiculo
      (id_vehiculo, sucursal_origen, sucursal_destino, km_recorridos, motivo, fecha_traslado)
    VALUES
      (p_id_vehiculo, p_sucursal_origen, p_sucursal_destino, p_km_recorridos, v_motivo, SYSDATE)
    RETURNING id_traslado INTO v_traslado;
    UPDATE ubicacion_vehiculo
       SET id_sucursal = p_sucursal_destino, fecha_actualizacion = SYSDATE
     WHERE id_ubicacion = v_ubicacion;
    -- R8: el kilometraje solo sube
    UPDATE vehiculo
       SET kilometraje = kilometraje + p_km_recorridos
     WHERE id_vehiculo = p_id_vehiculo;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('Traslado ' || v_traslado || ': vehículo ' || p_id_vehiculo || ' de la sucursal '
                         || p_sucursal_origen || ' a la ' || p_sucursal_destino || ', ' || p_km_recorridos || ' km');
  EXCEPTION
    WHEN OTHERS THEN
      v_code := SQLCODE;
      v_msg  := SUBSTR(SQLERRM, 1, 2000);
      ROLLBACK;
      IF v_code BETWEEN -20299 AND -20200 THEN
        RAISE;
      END IF;
      RAISE_APPLICATION_ERROR(-20299, 'trasladar_vehiculo: ' || v_msg);
  END;
END trasladar_vehiculo;
/
SHOW ERRORS PROCEDURE trasladar_vehiculo

-- ---------------------------------------------------------------------
-- 4. FACTURAR CONTRATO (R11)
-- p_servicios: lista JSON de los servicios adicionales, por ejemplo
--   '[{"id_servicio": 3, "dias": 2}, {"id_servicio": 5, "aplica_isv": "N"}]'
--   "dias" es opcional (por defecto, los días del contrato) y "aplica_isv"
--   también (por defecto 'S'). Puede ir NULL o '[]'.
-- La línea de renta base (servicio de tipo RENTA) se agrega sola:
--   tarifa_diaria del modelo x días del contrato.
-- Días del contrato = días entre inicio y fin redondeado hacia arriba, mínimo 1.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE facturar_contrato(p_id_contrato   IN NUMBER,
                                              p_servicios     IN VARCHAR2 DEFAULT NULL,
                                              p_observaciones IN VARCHAR2 DEFAULT NULL) AS
  TYPE t_linea  IS RECORD (dias NUMBER, subtotal NUMBER, aplica_isv VARCHAR2(1));
  TYPE t_lineas IS TABLE OF t_linea INDEX BY PLS_INTEGER;   -- índice = id_servicio
  v_lineas   t_lineas;
  v_linea    t_linea;
  v_estado   contrato_renta.estado_contrato%TYPE;
  v_vehiculo contrato_renta.id_vehiculo%TYPE;
  v_dias     NUMBER;
  v_tarifa   modelo_vehiculo.tarifa_diaria%TYPE;
  v_renta    servicio_renta.id_servicio%TYPE;
  v_costo    servicio_renta.costo_diario%TYPE;
  v_isv_pct  NUMBER;
  v_previa   factura.id_factura%TYPE;
  v_es_json  NUMBER;
  v_id       PLS_INTEGER;
  v_subtotal NUMBER := 0;
  v_base_isv NUMBER := 0;
  v_isv      NUMBER;
  v_factura  factura.id_factura%TYPE;
  v_sum_det  NUMBER;
  v_sum_isv  NUMBER;
  v_code     NUMBER;
  v_msg      VARCHAR2(2000);
BEGIN
  IF DBMS_TRANSACTION.LOCAL_TRANSACTION_ID IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20200, 'Hay una transacción abierta en la sesión: '
                            || 'COMMIT o ROLLBACK antes de llamar a facturar_contrato');
  END IF;
  BEGIN
    BEGIN
      SELECT estado_contrato, id_vehiculo, GREATEST(1, CEIL(fecha_fin - fecha_inicio))
        INTO v_estado, v_vehiculo, v_dias
        FROM contrato_renta
       WHERE id_contrato = p_id_contrato AND eliminado = 'N'
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        RAISE_APPLICATION_ERROR(-20220, 'El contrato ' || p_id_contrato || ' no existe');
    END;
    -- R11: solo FINALIZADO y una sola vez
    IF v_estado <> 'FINALIZADO' THEN
      RAISE_APPLICATION_ERROR(-20211, 'R11: solo se factura un contrato FINALIZADO (el '
                              || p_id_contrato || ' está ' || v_estado || ')');
    END IF;
    SELECT MAX(id_factura) INTO v_previa FROM factura WHERE id_contrato = p_id_contrato;
    IF v_previa IS NOT NULL THEN
      RAISE_APPLICATION_ERROR(-20211, 'R11: el contrato ' || p_id_contrato
                              || ' ya fue facturado (factura ' || v_previa || ')');
    END IF;
    IF LENGTH(p_observaciones) > 150 THEN
      RAISE_APPLICATION_ERROR(-20212, 'R12: las observaciones tienen máximo 150 caracteres');
    END IF;

    SELECT m.tarifa_diaria INTO v_tarifa
      FROM vehiculo v
      JOIN modelo_vehiculo m ON m.id_modelo = v.id_modelo
     WHERE v.id_vehiculo = v_vehiculo;

    SELECT MIN(id_servicio) INTO v_renta
      FROM servicio_renta
     WHERE tipo_servicio = 'RENTA' AND eliminado = 'N';
    IF v_renta IS NULL THEN
      RAISE_APPLICATION_ERROR(-20211, 'R11: no existe el servicio de RENTA base');
    END IF;

    SELECT NVL(MAX(valor_numerico), 15) INTO v_isv_pct
      FROM parametros_replicacion
     WHERE nombre_parametro = 'PORCENTAJE_ISV';

    -- renta base
    v_linea.dias       := v_dias;
    v_linea.subtotal   := ROUND(v_tarifa * v_dias, 2);
    v_linea.aplica_isv := 'S';
    v_lineas(v_renta)  := v_linea;

    -- servicios adicionales
    IF p_servicios IS NOT NULL THEN
      SELECT COUNT(*) INTO v_es_json FROM dual WHERE p_servicios IS JSON;
      IF v_es_json = 0 THEN
        RAISE_APPLICATION_ERROR(-20212, 'R12: la lista de servicios no es un JSON válido');
      END IF;
      FOR r IN (SELECT j.id_servicio, j.dias, j.aplica_isv
                  FROM JSON_TABLE(p_servicios, '$[*]'
                         COLUMNS (id_servicio NUMBER        PATH '$.id_servicio',
                                  dias        NUMBER        PATH '$.dias',
                                  aplica_isv  VARCHAR2(10)  PATH '$.aplica_isv')) j) LOOP
        IF r.id_servicio IS NULL THEN
          RAISE_APPLICATION_ERROR(-20212, 'R12: cada servicio necesita un id_servicio numérico');
        END IF;
        IF v_lineas.EXISTS(r.id_servicio) THEN
          RAISE_APPLICATION_ERROR(-20211, 'R11: el servicio ' || r.id_servicio
                                  || ' está repetido (la renta base se agrega sola)');
        END IF;
        BEGIN
          SELECT costo_diario INTO v_costo
            FROM servicio_renta
           WHERE id_servicio = r.id_servicio AND eliminado = 'N';
        EXCEPTION
          WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(-20220, 'El servicio ' || r.id_servicio || ' no existe o está eliminado');
        END;
        -- R12: días enteros > 0; aplica_isv S/N
        v_linea.dias := NVL(r.dias, v_dias);
        IF v_linea.dias <= 0 OR v_linea.dias <> TRUNC(v_linea.dias) THEN
          RAISE_APPLICATION_ERROR(-20212, 'R12: los días del servicio ' || r.id_servicio
                                  || ' deben ser un entero mayor que cero');
        END IF;
        IF NVL(UPPER(r.aplica_isv), 'S') NOT IN ('S', 'N') THEN
          RAISE_APPLICATION_ERROR(-20212, 'R12: aplica_isv del servicio ' || r.id_servicio || ' debe ser S o N');
        END IF;
        v_linea.aplica_isv := NVL(UPPER(r.aplica_isv), 'S');
        v_linea.subtotal := ROUND(v_costo * v_linea.dias, 2);
        v_lineas(r.id_servicio) := v_linea;
      END LOOP;
    END IF;

    -- R11: subtotal = suma de líneas, ISV = % de las que aplican, total = subtotal + ISV
    v_id := v_lineas.FIRST;
    WHILE v_id IS NOT NULL LOOP
      v_subtotal := v_subtotal + v_lineas(v_id).subtotal;
      IF v_lineas(v_id).aplica_isv = 'S' THEN
        v_base_isv := v_base_isv + v_lineas(v_id).subtotal;
      END IF;
      v_id := v_lineas.NEXT(v_id);
    END LOOP;
    v_isv := ROUND(v_base_isv * v_isv_pct / 100, 2);

    INSERT INTO factura (id_contrato, fecha_emision, subtotal, isv, total, observaciones)
    VALUES (p_id_contrato, SYSDATE, v_subtotal, v_isv, v_subtotal + v_isv, p_observaciones)
    RETURNING id_factura INTO v_factura;

    v_id := v_lineas.FIRST;
    WHILE v_id IS NOT NULL LOOP
      INSERT INTO detalle_factura (id_factura, id_servicio, dias, subtotal, aplica_isv)
      VALUES (v_factura, v_id, v_lineas(v_id).dias, v_lineas(v_id).subtotal, v_lineas(v_id).aplica_isv);
      v_id := v_lineas.NEXT(v_id);
    END LOOP;

    -- R11: lo guardado cuadra con las líneas
    SELECT SUM(subtotal), SUM(CASE WHEN aplica_isv = 'S' THEN subtotal ELSE 0 END)
      INTO v_sum_det, v_sum_isv
      FROM detalle_factura
     WHERE id_factura = v_factura;
    IF v_sum_det <> v_subtotal OR ROUND(v_sum_isv * v_isv_pct / 100, 2) <> v_isv THEN
      RAISE_APPLICATION_ERROR(-20211, 'R11: los totales de la factura no cuadran con sus líneas');
    END IF;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('Factura ' || v_factura || ' del contrato ' || p_id_contrato || ': '
                         || v_lineas.COUNT || ' líneas, subtotal ' || TO_CHAR(v_subtotal, 'FM999999990.00')
                         || ', ISV ' || TO_CHAR(v_isv, 'FM999999990.00')
                         || ', total ' || TO_CHAR(v_subtotal + v_isv, 'FM999999990.00') || ' HNL');
  EXCEPTION
    WHEN OTHERS THEN
      v_code := SQLCODE;
      v_msg  := SUBSTR(SQLERRM, 1, 2000);
      ROLLBACK;
      IF v_code BETWEEN -20299 AND -20200 THEN
        RAISE;
      END IF;
      RAISE_APPLICATION_ERROR(-20299, 'facturar_contrato: ' || v_msg);
  END;
END facturar_contrato;
/
SHOW ERRORS PROCEDURE facturar_contrato

-- Verificación: 5 procedimientos VALID
SELECT object_name, status FROM user_objects
 WHERE object_type = 'PROCEDURE'
   AND object_name IN ('PRC_VALIDAR_CAPACIDAD', 'ACTIVAR_CONTRATO', 'FINALIZAR_CONTRATO',
                       'TRASLADAR_VEHICULO', 'FACTURAR_CONTRATO')
 ORDER BY object_name;

-- =====================================================================
-- PRUEBA (como RUTASUR, con SET SERVEROUTPUT ON). Usa los registros 99xx
-- de las pruebas de políticas: sucursal 9901, vehículo 9903, cliente 9905,
-- contratos 9907 (RESERVADO) y 9911 (FINALIZADO, con factura 9913).
-- Los errores esperados no cambian nada ni dejan eventos.
--
-- 0. Preparación: sucursal de destino y contrato nuevo (abril, no se cruza
--    con 9907 ni 9915).
-- INSERT INTO sucursal (id_sucursal, nombre_sucursal, ciudad, pais, tipo_sucursal, capacidad_vehiculos)
-- VALUES (9921, 'Prueba traslados', 'San Pedro Sula', 'HN', 'PATIO', 5);
-- INSERT INTO contrato_renta (id_contrato, id_cliente, id_vehiculo, sucursal_retiro, sucursal_devolucion,
--                             fecha_inicio, fecha_fin, estado_contrato, prioridad)
-- VALUES (9931, 9905, 9903, 9901, 9901,
--         TO_DATE('2027-04-01 08:00:00', 'YYYY-MM-DD HH24:MI:SS'),
--         TO_DATE('2027-04-04 08:00:00', 'YYYY-MM-DD HH24:MI:SS'), 'RESERVADO', 2);
-- UPDATE cliente_renta SET licencia_vigente = 'S' WHERE id_cliente = 9905;
-- UPDATE vehiculo SET estado_operacion = 'MANTENIMIENTO' WHERE id_vehiculo = 9903;
-- COMMIT;
--
-- 1. activar_contrato
-- -- esperado: ORA-20200 (transacción abierta; el ROLLBACK la cierra)
-- UPDATE vehiculo SET kilometraje = kilometraje WHERE id_vehiculo = 9903;
-- EXEC activar_contrato(9931)
-- ROLLBACK;
-- -- esperado: ORA-20204 R4 (9911 está FINALIZADO)
-- EXEC activar_contrato(9911)
-- -- esperado: ORA-20201 R1 (vehículo en MANTENIMIENTO)
-- EXEC activar_contrato(9931)
-- UPDATE vehiculo SET estado_operacion = 'DISPONIBLE' WHERE id_vehiculo = 9903;
-- COMMIT;
-- -- esperado: "Contrato 9931 ACTIVO, vehículo 9903 RENTADO"
-- EXEC activar_contrato(9931)
-- -- esperado: ORA-20201 R1 (el vehículo ya está RENTADO)
-- EXEC activar_contrato(9907)
--
-- 2. finalizar_contrato
-- -- esperado: ORA-20208 R8 (el kilometraje no puede bajar)
-- EXEC finalizar_contrato(9931, 100, 75)
-- -- esperado: "Contrato 9931 FINALIZADO ... sucursal 9901 con <km + 500> km"
-- DECLARE
--   v_km NUMBER;
-- BEGIN
--   SELECT kilometraje + 500 INTO v_km FROM vehiculo WHERE id_vehiculo = 9903;
--   finalizar_contrato(9931, v_km, 75);
-- END;
-- /
--
-- 3. trasladar_vehiculo
-- -- esperado: ORA-20209 R9 (destino igual al origen)
-- EXEC trasladar_vehiculo(9903, 9901, 9901, 25, 'REBALANCEO')
-- -- esperado: ORA-20209 R9 (no está en la sucursal 9921)
-- EXEC trasladar_vehiculo(9903, 9921, 9901, 25, 'REBALANCEO')
-- -- esperado: "Traslado <id>: vehículo 9903 de la sucursal 9901 a la 9921, 25 km"
-- EXEC trasladar_vehiculo(9903, 9901, 9921, 25, 'REBALANCEO')
--
-- 4. facturar_contrato
-- -- esperado: ORA-20211 R11 (9907 está RESERVADO)
-- EXEC facturar_contrato(9907)
-- -- esperado: ORA-20211 R11 (9911 ya tiene la factura 9913)
-- EXEC facturar_contrato(9911)
-- -- renta base 3 días x 1240 = 3720 (ISV), seguro 3 x 250 = 750 (ISV),
-- -- GPS 2 x 150 = 300 (sin ISV). Esperado: 3 líneas, subtotal 4770.00,
-- -- ISV 670.50, total 5440.50 HNL (si no cambiaron tarifas ni costos)
-- DECLARE
--   v_seguro NUMBER;
--   v_gps    NUMBER;
-- BEGIN
--   SELECT MIN(id_servicio) INTO v_seguro FROM servicio_renta WHERE tipo_servicio = 'SEGURO' AND eliminado = 'N';
--   SELECT MIN(id_servicio) INTO v_gps FROM servicio_renta WHERE descripcion LIKE 'GPS%' AND eliminado = 'N';
--   facturar_contrato(9931,
--     '[{"id_servicio":' || v_seguro || '},{"id_servicio":' || v_gps || ',"dias":2,"aplica_isv":"N"}]',
--     'Prueba procedimientos de negocio');
-- END;
-- /
-- -- esperado: ORA-20211 R11 (ya facturado)
-- EXEC facturar_contrato(9931)
--
-- 5. Bitácora: un id_transaccion por llamada que funcionó, secuencia 1..n
-- COLUMN id_transaccion FORMAT A36
-- COLUMN columnas_modificadas FORMAT A45
-- SELECT id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas
--   FROM bitacora_replicacion
--  WHERE fecha_hora_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '30' MINUTE
--  ORDER BY orden_evento;
--
-- =====================================================================
-- DESHACER (como RUTASUR)
-- DROP PROCEDURE facturar_contrato;
-- DROP PROCEDURE trasladar_vehiculo;
-- DROP PROCEDURE finalizar_contrato;
-- DROP PROCEDURE activar_contrato;
-- DROP PROCEDURE prc_validar_capacidad;
-- Los datos de la prueba (9921, 9931, su factura y el traslado) se quedan
-- como datos de prueba: factura, detalle y traslado son solo inserción
-- y un contrato FINALIZADO no se modifica, así que borrarlos dejaría
-- conflictos en MySQL.
-- =====================================================================
