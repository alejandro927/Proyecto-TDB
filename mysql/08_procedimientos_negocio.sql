-- =====================================================================
-- 08_procedimientos_negocio.sql  -  FlotaMax (MySQL)
-- Los 4 procedimientos obligatorios del enunciado. Cada uno es UNA
-- transaccion de negocio: todo o nada.
--   activar_contrato    contrato (En curso) + unidad (Rentado)
--   finalizar_contrato  contrato (Cerrado) + unidad (Disponible, odometro)
--                       + posicion (centro de retorno)
--   trasladar_vehiculo  movimiento + posicion + odometro de la unidad
--   facturar_contrato   factura + sus lineas (factura_extras)
--
-- id_transaccion: al empezar, cada procedimiento pone @id_transaccion = UUID().
-- Los triggers de 06_triggers_bitacora.sql lo leen y numeran los eventos con
-- secuencia 1, 2, 3... Al terminar (o al fallar) se vuelve a poner en NULL.
--
-- Errores: SIGNAL SQLSTATE '45000' con el numero de la regla del enunciado
-- al inicio del mensaje (ej. 'R1: ...'), igual que en Oracle (-200xx).
--
-- OJO: START TRANSACTION hace COMMIT de lo que la sesion tuviera abierto.
-- Llamar estos procedimientos fuera de otra transaccion.
--
-- Ejecutar despues de 06_triggers_bitacora.sql con el mismo usuario.
-- =====================================================================
SET NAMES utf8mb4;
USE flotamax;

DROP PROCEDURE IF EXISTS activar_contrato;
DROP PROCEDURE IF EXISTS finalizar_contrato;
DROP PROCEDURE IF EXISTS trasladar_vehiculo;
DROP PROCEDURE IF EXISTS facturar_contrato;
DROP PROCEDURE IF EXISTS sp_validar_capacidad;

DELIMITER $$

-- ---------------------------------------------------------------------
-- AUXILIAR: regla 10, el centro tiene espacio para una unidad mas.
-- Bloquea la fila del centro (FOR UPDATE) para que dos transacciones no
-- llenen el ultimo espacio al mismo tiempo.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_validar_capacidad(IN p_centro_id INT, IN p_unidad_id INT)
BEGIN
    DECLARE v_capacidad INT;
    DECLARE v_ocupados  INT;

    SELECT capacidad_maxima INTO v_capacidad
    FROM   centros_operacion
    WHERE  centro_id = p_centro_id AND eliminado = FALSE
    FOR UPDATE;

    IF v_capacidad IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R10: el centro de operacion no existe o esta eliminado';
    END IF;

    -- la unidad que se mueve no cuenta (puede que ya este en ese centro)
    SELECT COUNT(*) INTO v_ocupados
    FROM   posicion_flota
    WHERE  centro_id = p_centro_id
    AND    eliminado = FALSE
    AND    unidad_id <> p_unidad_id;

    IF v_ocupados + 1 > v_capacidad THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R10: el centro de operacion no tiene capacidad para otra unidad';
    END IF;
END$$


-- ---------------------------------------------------------------------
-- 1. ACTIVAR CONTRATO: Reservado -> En curso, unidad -> Rentado
-- ---------------------------------------------------------------------
CREATE PROCEDURE activar_contrato(IN p_contrato_id INT)
BEGIN
    DECLARE v_estatus   VARCHAR(20);
    DECLARE v_cliente   INT;
    DECLARE v_unidad    INT;
    DECLARE v_salida    DATETIME;
    DECLARE v_retorno   DATETIME;
    DECLARE v_estado_u  VARCHAR(20);
    DECLARE v_licencia  BOOLEAN;
    DECLARE v_traslapes INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET @id_transaccion = NULL;
        RESIGNAL;
    END;

    START TRANSACTION;
    SET @id_transaccion = UUID();

    -- orden de bloqueo en los 4 procedimientos: contrato -> unidad -> posicion -> centro
    SELECT estatus, cliente_id, unidad_id, fecha_salida, fecha_retorno
    INTO   v_estatus, v_cliente, v_unidad, v_salida, v_retorno
    FROM   contratos
    WHERE  contrato_id = p_contrato_id AND eliminado = FALSE
    FOR UPDATE;

    IF v_estatus IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El contrato no existe';
    END IF;
    -- reglas 4 y 5: solo Reservado -> En curso
    IF v_estatus <> 'Reservado' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R4: solo se puede activar un contrato Reservado';
    END IF;

    SELECT estado INTO v_estado_u
    FROM   unidades
    WHERE  unidad_id = v_unidad AND eliminado = FALSE
    FOR UPDATE;

    -- regla 1 (y la unidad no puede estar rentada en otro contrato)
    IF v_estado_u IN ('Retenido', 'Mantenimiento', 'Baja') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R1: la unidad esta Retenida, en Mantenimiento o de Baja';
    END IF;
    IF v_estado_u <> 'Disponible' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R1: la unidad no esta Disponible';
    END IF;

    -- regla 3
    SELECT licencia_valida INTO v_licencia
    FROM   clientes_flota
    WHERE  cliente_id = v_cliente;
    IF NOT IFNULL(v_licencia, FALSE) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R3: el cliente no tiene licencia vigente';
    END IF;

    -- regla 2: ningun otro contrato Reservado/En curso de la misma unidad se traslapa
    SELECT COUNT(*) INTO v_traslapes
    FROM   contratos
    WHERE  unidad_id    = v_unidad
    AND    contrato_id <> p_contrato_id
    AND    eliminado    = FALSE
    AND    estatus IN ('Reservado', 'En curso')
    AND    fecha_salida  < v_retorno
    AND    fecha_retorno > v_salida;
    IF v_traslapes > 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R2: la unidad tiene otro contrato con fechas traslapadas';
    END IF;

    -- regla 6: los dos cambios en la misma transaccion
    UPDATE contratos SET estatus = 'En curso' WHERE contrato_id = p_contrato_id;
    UPDATE unidades  SET estado  = 'Rentado'  WHERE unidad_id   = v_unidad;

    COMMIT;
    SET @id_transaccion = NULL;
END$$


-- ---------------------------------------------------------------------
-- 2. FINALIZAR CONTRATO: En curso -> Cerrado, unidad -> Disponible con el
-- odometro nuevo, posicion -> centro de retorno con el combustible.
-- ---------------------------------------------------------------------
CREATE PROCEDURE finalizar_contrato(
    IN p_contrato_id  INT,
    IN p_odometro_km  INT,
    IN p_combustible  VARCHAR(10)      -- 'Vacío','1/4','1/2','3/4','Lleno'
)
BEGIN
    DECLARE v_estatus   VARCHAR(20);
    DECLARE v_unidad    INT;
    DECLARE v_retorno   INT;
    DECLARE v_odometro  INT;
    DECLARE v_posicion  INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET @id_transaccion = NULL;
        RESIGNAL;
    END;

    START TRANSACTION;
    SET @id_transaccion = UUID();

    SELECT estatus, unidad_id, centro_retorno
    INTO   v_estatus, v_unidad, v_retorno
    FROM   contratos
    WHERE  contrato_id = p_contrato_id AND eliminado = FALSE
    FOR UPDATE;

    IF v_estatus IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El contrato no existe';
    END IF;
    -- regla 4: solo En curso -> Cerrado
    IF v_estatus <> 'En curso' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R4: solo se puede finalizar un contrato En curso';
    END IF;

    SELECT odometro_km INTO v_odometro
    FROM   unidades
    WHERE  unidad_id = v_unidad
    FOR UPDATE;

    -- reglas 8 y 12
    IF p_odometro_km IS NULL OR p_odometro_km < v_odometro THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R8: el odometro no puede disminuir';
    END IF;
    IF p_combustible IS NULL OR p_combustible NOT IN ('Vacío', '1/4', '1/2', '3/4', 'Lleno') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R12: nivel de combustible invalido';
    END IF;

    SELECT posicion_id INTO v_posicion
    FROM   posicion_flota
    WHERE  unidad_id = v_unidad
    FOR UPDATE;

    -- regla 10
    CALL sp_validar_capacidad(v_retorno, v_unidad);

    -- regla 6: contrato, unidad y posicion en la misma transaccion
    UPDATE contratos SET estatus = 'Cerrado' WHERE contrato_id = p_contrato_id;

    UPDATE unidades
    SET    estado = 'Disponible', odometro_km = p_odometro_km
    WHERE  unidad_id = v_unidad;

    IF v_posicion IS NULL THEN
        INSERT INTO posicion_flota (unidad_id, centro_id, combustible, fecha_modificacion)
        VALUES (v_unidad, v_retorno, p_combustible, UTC_TIMESTAMP());
    ELSE
        UPDATE posicion_flota
        SET    centro_id = v_retorno, combustible = p_combustible,
               fecha_modificacion = UTC_TIMESTAMP(), eliminado = FALSE
        WHERE  posicion_id = v_posicion;
    END IF;

    COMMIT;
    SET @id_transaccion = NULL;
END$$


-- ---------------------------------------------------------------------
-- 3. TRASLADAR VEHICULO (regla 9): movimiento + posicion + odometro
-- ---------------------------------------------------------------------
CREATE PROCEDURE trasladar_vehiculo(
    IN p_unidad_id      INT,
    IN p_centro_origen  INT,
    IN p_centro_destino INT,
    IN p_km_recorridos  INT,
    IN p_motivo         VARCHAR(20)    -- 'Rebalanceo','Mantenimiento','Devolución'
)
BEGIN
    DECLARE v_estado    VARCHAR(20);
    DECLARE v_actual    INT;
    DECLARE v_posicion  INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET @id_transaccion = NULL;
        RESIGNAL;
    END;

    START TRANSACTION;
    SET @id_transaccion = UUID();

    -- reglas 9 y 12: km > 0, motivo valido, destino distinto
    IF p_km_recorridos IS NULL OR p_km_recorridos <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R9: los km recorridos deben ser mayores que cero';
    END IF;
    IF p_motivo IS NULL OR p_motivo NOT IN ('Rebalanceo', 'Mantenimiento', 'Devolución') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R9: motivo de traslado invalido';
    END IF;
    IF p_centro_destino IS NULL OR p_centro_destino = p_centro_origen THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R9: el destino debe ser distinto del origen';
    END IF;

    SELECT estado INTO v_estado
    FROM   unidades
    WHERE  unidad_id = p_unidad_id AND eliminado = FALSE
    FOR UPDATE;

    IF v_estado IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'La unidad no existe';
    END IF;
    -- regla 9: Disponible, o en Mantenimiento si el motivo es Mantenimiento
    IF NOT (v_estado = 'Disponible'
            OR (v_estado = 'Mantenimiento' AND p_motivo = 'Mantenimiento')) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R9: la unidad no esta Disponible (o en Mantenimiento con motivo Mantenimiento)';
    END IF;

    SELECT posicion_id, centro_id INTO v_posicion, v_actual
    FROM   posicion_flota
    WHERE  unidad_id = p_unidad_id AND eliminado = FALSE
    FOR UPDATE;

    -- regla 9: tiene que estar en el centro de origen
    IF v_actual IS NULL OR v_actual <> p_centro_origen THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R9: la unidad no esta en el centro de origen';
    END IF;

    -- reglas 9 y 10: capacidad del destino
    CALL sp_validar_capacidad(p_centro_destino, p_unidad_id);

    -- los tres cambios en una sola transaccion
    INSERT INTO movimientos_flota
        (unidad_id, centro_origen, centro_destino, km_recorridos, motivo, fecha_movimiento)
    VALUES
        (p_unidad_id, p_centro_origen, p_centro_destino, p_km_recorridos, p_motivo, UTC_TIMESTAMP());

    UPDATE posicion_flota
    SET    centro_id = p_centro_destino, fecha_modificacion = UTC_TIMESTAMP()
    WHERE  posicion_id = v_posicion;

    -- regla 8: el odometro solo sube
    UPDATE unidades
    SET    odometro_km = odometro_km + p_km_recorridos
    WHERE  unidad_id = p_unidad_id;

    COMMIT;
    SET @id_transaccion = NULL;
END$$


-- ---------------------------------------------------------------------
-- 4. FACTURAR CONTRATO (regla 11)
-- p_extras: lista JSON de los servicios adicionales, por ejemplo
--   '[{"extra_id": 4, "dias": 3}, {"extra_id": 6, "incluye_impuesto": false}]'
--   "dias" es opcional (por defecto los dias del contrato) y
--   "incluye_impuesto" tambien (por defecto TRUE). Puede ir NULL o '[]'.
-- La linea de renta base (extra de categoria 'Renta') se agrega sola:
--   tarifa_dia_usd del tipo de vehiculo x dias del contrato.
-- Dias del contrato = dias completos entre salida y retorno, redondeado
-- hacia arriba, minimo 1.
-- ---------------------------------------------------------------------
CREATE PROCEDURE facturar_contrato(
    IN p_contrato_id  INT,
    IN p_extras       JSON,
    IN p_comentarios  TEXT
)
BEGIN
    DECLARE v_estatus     VARCHAR(20);
    DECLARE v_unidad      INT;
    DECLARE v_dias        INT;
    DECLARE v_tarifa      DECIMAL(10,2);
    DECLARE v_extra_renta INT;
    DECLARE v_isv_pct     DECIMAL(12,4);
    DECLARE v_subtotal    DECIMAL(12,2);
    DECLARE v_impuesto    DECIMAL(12,2);
    DECLARE v_factura     INT;
    DECLARE v_invalidos   INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        DROP TEMPORARY TABLE IF EXISTS tmp_lineas_factura;
        SET @id_transaccion = NULL;
        RESIGNAL;
    END;

    START TRANSACTION;
    SET @id_transaccion = UUID();

    SELECT estatus, unidad_id,
           GREATEST(1, CEIL(TIMESTAMPDIFF(MINUTE, fecha_salida, fecha_retorno) / 1440))
    INTO   v_estatus, v_unidad, v_dias
    FROM   contratos
    WHERE  contrato_id = p_contrato_id AND eliminado = FALSE
    FOR UPDATE;

    IF v_estatus IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'El contrato no existe';
    END IF;
    -- regla 11: solo Cerrado (FINALIZADO) y una sola vez
    IF v_estatus <> 'Cerrado' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R11: solo se factura un contrato Cerrado';
    END IF;
    IF EXISTS (SELECT 1 FROM facturas WHERE contrato_id = p_contrato_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R11: el contrato ya fue facturado';
    END IF;

    SELECT t.tarifa_dia_usd INTO v_tarifa
    FROM   unidades u
    JOIN   tipos_vehiculo t ON t.tipo_id = u.tipo_id
    WHERE  u.unidad_id = v_unidad;

    SELECT MIN(extra_id) INTO v_extra_renta
    FROM   extras
    WHERE  categoria = 'Renta' AND eliminado = FALSE;
    IF v_extra_renta IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R11: no existe el servicio de Renta base en extras';
    END IF;

    SET v_isv_pct = IFNULL((SELECT valor_numerico FROM parametros_replicacion
                            WHERE nombre_parametro = 'PORCENTAJE_ISV'), 15);

    -- armar las lineas en una tabla temporal
    DROP TEMPORARY TABLE IF EXISTS tmp_lineas_factura;
    CREATE TEMPORARY TABLE tmp_lineas_factura (
        extra_id          INT           NOT NULL PRIMARY KEY,
        dias              INT           NOT NULL,
        subtotal_usd      DECIMAL(12,2) NOT NULL,
        incluye_impuesto  BOOLEAN       NOT NULL
    );

    -- renta base
    INSERT INTO tmp_lineas_factura VALUES
        (v_extra_renta, v_dias, ROUND(v_tarifa * v_dias, 2), TRUE);

    -- servicios adicionales (un extra repetido en la lista da error de PK)
    IF p_extras IS NOT NULL AND JSON_LENGTH(p_extras) > 0 THEN
        INSERT INTO tmp_lineas_factura (extra_id, dias, subtotal_usd, incluye_impuesto)
        SELECT j.extra_id,
               IFNULL(j.dias, v_dias),
               ROUND(e.costo_dia_usd * IFNULL(j.dias, v_dias), 2),
               IFNULL(j.incluye_impuesto, TRUE)
        FROM   JSON_TABLE(p_extras, '$[*]' COLUMNS (
                   extra_id          INT     PATH '$.extra_id',
                   dias              INT     PATH '$.dias',
                   incluye_impuesto  BOOLEAN PATH '$.incluye_impuesto')) j
        JOIN   extras e ON e.extra_id = j.extra_id AND e.eliminado = FALSE;

        -- todo lo de la lista tiene que existir
        IF ROW_COUNT() <> JSON_LENGTH(p_extras) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R11: hay extras que no existen o estan eliminados';
        END IF;
    END IF;

    -- regla 12: dias > 0
    SELECT COUNT(*) INTO v_invalidos FROM tmp_lineas_factura WHERE dias <= 0;
    IF v_invalidos > 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'R12: los dias de cada linea deben ser mayores que cero';
    END IF;

    -- regla 11: subtotal = suma de lineas, ISV = 15 % de las que llevan impuesto
    SELECT SUM(subtotal_usd),
           ROUND(SUM(CASE WHEN incluye_impuesto THEN subtotal_usd ELSE 0 END) * v_isv_pct / 100, 2)
    INTO   v_subtotal, v_impuesto
    FROM   tmp_lineas_factura;

    INSERT INTO facturas (contrato_id, fecha, subtotal_usd, impuesto_usd, monto_total_usd, comentarios)
    VALUES (p_contrato_id, UTC_TIMESTAMP(), v_subtotal, v_impuesto, v_subtotal + v_impuesto, p_comentarios);
    SET v_factura = LAST_INSERT_ID();

    INSERT INTO factura_extras (factura_id, extra_id, dias, subtotal_usd, incluye_impuesto)
    SELECT v_factura, extra_id, dias, subtotal_usd, incluye_impuesto
    FROM   tmp_lineas_factura
    ORDER  BY extra_id;

    DROP TEMPORARY TABLE IF EXISTS tmp_lineas_factura;
    COMMIT;
    SET @id_transaccion = NULL;

    SELECT v_factura AS factura_id, v_subtotal AS subtotal_usd,
           v_impuesto AS impuesto_usd, v_subtotal + v_impuesto AS monto_total_usd;
END$$

DELIMITER ;


-- ---------------------------------------------------------------------
-- PERMISOS: la aplicacion de FlotaMax llama los procedimientos.
-- repl_mysql NO los necesita: el job aplica evento por evento.
-- ---------------------------------------------------------------------
GRANT EXECUTE ON PROCEDURE flotamax.activar_contrato   TO 'flotamax_app'@'%';
GRANT EXECUTE ON PROCEDURE flotamax.finalizar_contrato TO 'flotamax_app'@'%';
GRANT EXECUTE ON PROCEDURE flotamax.trasladar_vehiculo TO 'flotamax_app'@'%';
GRANT EXECUTE ON PROCEDURE flotamax.facturar_contrato  TO 'flotamax_app'@'%';

-- REVISION: tienen que salir los 4 (+ el auxiliar)
SELECT routine_name, routine_type, security_type
FROM   information_schema.routines
WHERE  routine_schema = 'flotamax'
AND    routine_name IN ('activar_contrato','finalizar_contrato','trasladar_vehiculo',
                        'facturar_contrato','sp_validar_capacidad');
