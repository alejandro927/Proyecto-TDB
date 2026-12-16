-- =====================================================================
-- 09_reglas_negocio.sql  -  FlotaMax (MySQL)
-- Las 12 reglas de negocio del enunciado como triggers BEFORE.
-- Se validan SIEMPRE: cambios locales y cambios que llegan por replicacion
-- (repl_mysql). Si un cambio replicado viola una regla, el trigger lo
-- rechaza con un error y el job de Oracle lo registra en la tabla de
-- conflictos (no se descarta en silencio).
--
-- Formato del error (SQLSTATE 45000), lo usa el job para clasificar:
--   'R<n>: texto'              regla n del enunciado
--   'SOLO_INSERCION: texto'    facturas, detalle y traslados no se modifican
--   'SIN_ELIMINACION: texto'   los contratos no se eliminan, se cancelan
--
-- Donde vive cada regla:
--   R1  estado del vehiculo        contratos (insert/update)
--   R2  sin doble reserva          contratos (insert/update), bloquea la unidad
--   R3  licencia                   contratos (update a En curso), clientes_flota
--   R4  ciclo de vida              contratos (update de estatus)
--   R5  contratos cerrados         contratos (update)
--   R6  efectos del contrato       procedimientos (08), es una transaccion
--   R7  vehiculo de baja           unidades (update)
--   R8  odometro                   unidades (update)
--   R9  traslados                  movimientos_flota (insert) + procedimiento
--   R10 capacidad de sucursal      posicion_flota, centros_operacion
--   R11 facturacion                facturas (insert) + procedimiento
--   R12 valores no negativos       CHECK de 02_tablas.sql (se registran como
--                                  conflicto de dominio)
-- Al insertar un contrato no se exige que venga Reservado: la carga inicial
-- desde Oracle puede traer contratos ya cerrados. El ciclo de vida (R4) se
-- valida en los UPDATE.
--
-- Ejecutar despues de 06_triggers_bitacora.sql con el mismo usuario.
-- MySQL permite varios triggers por evento: estos corren junto con los de
-- la bitacora y, si fallan, deshacen la sentencia completa.
-- =====================================================================
SET NAMES utf8mb4;
USE flotamax;

DROP PROCEDURE IF EXISTS sp_rechazar;
DROP PROCEDURE IF EXISTS sp_regla_capacidad;
DROP PROCEDURE IF EXISTS sp_regla_contrato;

DELIMITER $$

-- ---------------------------------------------------------------------
-- AUXILIARES
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_rechazar(IN p_mensaje VARCHAR(255))
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = p_mensaje;
END$$

-- R10: cabe una unidad mas en el centro (bloquea el centro)
CREATE PROCEDURE sp_regla_capacidad(IN p_centro_id INT, IN p_unidad_id INT)
BEGIN
    DECLARE v_capacidad INT;
    DECLARE v_ocupados  INT;

    SELECT capacidad_maxima INTO v_capacidad
    FROM   centros_operacion
    WHERE  centro_id = p_centro_id
    FOR UPDATE;

    SELECT COUNT(*) INTO v_ocupados
    FROM   posicion_flota
    WHERE  centro_id  = p_centro_id
    AND    eliminado  = FALSE
    AND    unidad_id <> p_unidad_id;

    IF v_ocupados + 1 > v_capacidad THEN
        CALL sp_rechazar(CONCAT('R10: el centro ', p_centro_id, ' ya tiene ', v_ocupados,
                                ' unidades y su capacidad es ', v_capacidad));
    END IF;
END$$

-- R1, R2 y R3 para un contrato vigente (Reservado o En curso)
CREATE PROCEDURE sp_regla_contrato(
    IN p_contrato_id INT, IN p_cliente_id INT, IN p_unidad_id INT,
    IN p_salida DATETIME, IN p_retorno DATETIME, IN p_estatus VARCHAR(20),
    IN p_revisar_unidad BOOLEAN)
BEGIN
    DECLARE v_estado    VARCHAR(20);
    DECLARE v_licencia  BOOLEAN;
    DECLARE v_otro      INT;

    IF p_estatus IN ('Reservado', 'En curso') THEN
        -- bloquear la unidad: dos reservas simultaneas de la misma unidad
        -- se validan una despues de la otra
        SELECT estado INTO v_estado
        FROM   unidades
        WHERE  unidad_id = p_unidad_id
        FOR UPDATE;

        -- R1 (al reservar o al cambiar de unidad; al activar lo revisa
        -- tambien el procedimiento)
        IF p_revisar_unidad AND v_estado IN ('Retenido', 'Mantenimiento', 'Baja') THEN
            CALL sp_rechazar(CONCAT('R1: la unidad ', p_unidad_id, ' esta ', v_estado));
        END IF;

        -- R2
        SELECT MIN(contrato_id) INTO v_otro
        FROM   contratos
        WHERE  unidad_id    = p_unidad_id
        AND    contrato_id <> IFNULL(p_contrato_id, -1)
        AND    eliminado    = FALSE
        AND    estatus IN ('Reservado', 'En curso')
        AND    fecha_salida  < p_retorno
        AND    fecha_retorno > p_salida;
        IF v_otro IS NOT NULL THEN
            CALL sp_rechazar(CONCAT('R2: la unidad ', p_unidad_id,
                                    ' ya tiene el contrato ', v_otro, ' en esas fechas'));
        END IF;
    END IF;

    -- R3
    IF p_estatus = 'En curso' THEN
        SELECT licencia_valida INTO v_licencia
        FROM   clientes_flota WHERE cliente_id = p_cliente_id;
        IF NOT IFNULL(v_licencia, FALSE) THEN
            CALL sp_rechazar(CONCAT('R3: el cliente ', p_cliente_id, ' no tiene licencia vigente'));
        END IF;
    END IF;
END$$


-- ---------------------------------------------------------------------
-- CONTRATOS: R1, R2, R3, R4, R5 y no se eliminan
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_reg_contratos_bi$$
DROP TRIGGER IF EXISTS trg_reg_contratos_bu$$
DROP TRIGGER IF EXISTS trg_reg_contratos_bd$$

CREATE TRIGGER trg_reg_contratos_bi
BEFORE INSERT ON contratos
FOR EACH ROW
BEGIN
    IF NEW.eliminado THEN
        CALL sp_rechazar('SIN_ELIMINACION: un contrato no se crea eliminado');
    END IF;
    CALL sp_regla_contrato(NEW.contrato_id, NEW.cliente_id, NEW.unidad_id,
                           NEW.fecha_salida, NEW.fecha_retorno, NEW.estatus, TRUE);
END$$

CREATE TRIGGER trg_reg_contratos_bu
BEFORE UPDATE ON contratos
FOR EACH ROW
BEGIN
    DECLARE v_cambio_negocio BOOLEAN;

    SET v_cambio_negocio =
           NOT (OLD.cliente_id      <=> NEW.cliente_id)
        OR NOT (OLD.unidad_id       <=> NEW.unidad_id)
        OR NOT (OLD.centro_salida   <=> NEW.centro_salida)
        OR NOT (OLD.centro_retorno  <=> NEW.centro_retorno)
        OR NOT (OLD.fecha_salida    <=> NEW.fecha_salida)
        OR NOT (OLD.fecha_retorno   <=> NEW.fecha_retorno)
        OR NOT (OLD.estatus         <=> NEW.estatus)
        OR NOT (OLD.nivel_prioridad <=> NEW.nivel_prioridad)
        OR NOT (OLD.eliminado       <=> NEW.eliminado);

    -- los contratos no se eliminan, se cancelan
    IF NEW.eliminado AND NOT OLD.eliminado THEN
        CALL sp_rechazar(CONCAT('SIN_ELIMINACION: el contrato ', OLD.contrato_id, ' no se elimina, se cancela'));
    END IF;

    -- R5: un contrato Cerrado o Cancelado no se toca
    IF v_cambio_negocio AND OLD.estatus IN ('Cerrado', 'Cancelado') THEN
        CALL sp_rechazar(CONCAT('R5: el contrato ', OLD.contrato_id, ' esta ', OLD.estatus, ' y no se puede modificar'));
    END IF;

    -- R4: transiciones permitidas
    IF NOT (OLD.estatus <=> NEW.estatus)
       AND NOT ((OLD.estatus = 'Reservado' AND NEW.estatus IN ('En curso', 'Cancelado'))
             OR (OLD.estatus = 'En curso'  AND NEW.estatus = 'Cerrado')) THEN
        CALL sp_rechazar(CONCAT('R4: no se permite pasar de ', OLD.estatus, ' a ', NEW.estatus));
    END IF;

    -- R1, R2, R3 si cambio algo que los afecta
    IF NOT (OLD.estatus <=> NEW.estatus)
       OR NOT (OLD.unidad_id <=> NEW.unidad_id)
       OR NOT (OLD.cliente_id <=> NEW.cliente_id)
       OR NOT (OLD.fecha_salida <=> NEW.fecha_salida)
       OR NOT (OLD.fecha_retorno <=> NEW.fecha_retorno) THEN
        CALL sp_regla_contrato(NEW.contrato_id, NEW.cliente_id, NEW.unidad_id,
                               NEW.fecha_salida, NEW.fecha_retorno, NEW.estatus,
                               -- R1: al cambiar de unidad o al activar
                               NOT (OLD.unidad_id <=> NEW.unidad_id)
                               OR (NEW.estatus = 'En curso' AND OLD.estatus <> 'En curso'));
    END IF;
END$$

CREATE TRIGGER trg_reg_contratos_bd
BEFORE DELETE ON contratos
FOR EACH ROW
BEGIN
    CALL sp_rechazar(CONCAT('SIN_ELIMINACION: el contrato ', OLD.contrato_id, ' no se elimina, se cancela'));
END$$


-- ---------------------------------------------------------------------
-- UNIDADES: R7 y R8
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_reg_unidades_bu$$

CREATE TRIGGER trg_reg_unidades_bu
BEFORE UPDATE ON unidades
FOR EACH ROW
BEGIN
    IF OLD.estado = 'Baja' AND NOT (NEW.estado <=> 'Baja') THEN
        CALL sp_rechazar(CONCAT('R7: la unidad ', OLD.unidad_id, ' esta de Baja y no puede volver a ', NEW.estado));
    END IF;
    IF NEW.odometro_km < OLD.odometro_km THEN
        CALL sp_rechazar(CONCAT('R8: el odometro de la unidad ', OLD.unidad_id, ' no puede bajar de ',
                                OLD.odometro_km, ' a ', NEW.odometro_km));
    END IF;
END$$


-- ---------------------------------------------------------------------
-- CLIENTES: R3 (no se quita la licencia con un contrato En curso)
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_reg_clientes_flota_bu$$

CREATE TRIGGER trg_reg_clientes_flota_bu
BEFORE UPDATE ON clientes_flota
FOR EACH ROW
BEGIN
    IF OLD.licencia_valida AND NOT NEW.licencia_valida
       AND EXISTS (SELECT 1 FROM contratos
                   WHERE cliente_id = OLD.cliente_id AND estatus = 'En curso' AND eliminado = FALSE) THEN
        CALL sp_rechazar(CONCAT('R3: el cliente ', OLD.cliente_id, ' tiene un contrato En curso'));
    END IF;
END$$


-- ---------------------------------------------------------------------
-- POSICION Y CENTROS: R10
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_reg_posicion_flota_bi$$
DROP TRIGGER IF EXISTS trg_reg_posicion_flota_bu$$
DROP TRIGGER IF EXISTS trg_reg_centros_operacion_bu$$

CREATE TRIGGER trg_reg_posicion_flota_bi
BEFORE INSERT ON posicion_flota
FOR EACH ROW
BEGIN
    IF NOT NEW.eliminado THEN
        CALL sp_regla_capacidad(NEW.centro_id, NEW.unidad_id);
    END IF;
END$$

CREATE TRIGGER trg_reg_posicion_flota_bu
BEFORE UPDATE ON posicion_flota
FOR EACH ROW
BEGIN
    IF NOT NEW.eliminado
       AND (NOT (OLD.centro_id <=> NEW.centro_id) OR OLD.eliminado) THEN
        CALL sp_regla_capacidad(NEW.centro_id, NEW.unidad_id);
    END IF;
END$$

CREATE TRIGGER trg_reg_centros_operacion_bu
BEFORE UPDATE ON centros_operacion
FOR EACH ROW
BEGIN
    DECLARE v_ocupados INT;
    IF NEW.capacidad_maxima < OLD.capacidad_maxima THEN
        SELECT COUNT(*) INTO v_ocupados
        FROM   posicion_flota
        WHERE  centro_id = OLD.centro_id AND eliminado = FALSE;
        IF v_ocupados > NEW.capacidad_maxima THEN
            CALL sp_rechazar(CONCAT('R10: el centro ', OLD.centro_id, ' tiene ', v_ocupados,
                                    ' unidades, la capacidad no puede bajar a ', NEW.capacidad_maxima));
        END IF;
    END IF;
END$$


-- ---------------------------------------------------------------------
-- MOVIMIENTOS (traslados): R9 al insertar, solo insercion
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_reg_movimientos_flota_bi$$
DROP TRIGGER IF EXISTS trg_reg_movimientos_flota_bu$$
DROP TRIGGER IF EXISTS trg_reg_movimientos_flota_bd$$

CREATE TRIGGER trg_reg_movimientos_flota_bi
BEFORE INSERT ON movimientos_flota
FOR EACH ROW
BEGIN
    DECLARE v_estado VARCHAR(20);
    DECLARE v_actual INT;

    SELECT estado INTO v_estado FROM unidades WHERE unidad_id = NEW.unidad_id;
    SELECT centro_id INTO v_actual FROM posicion_flota
    WHERE  unidad_id = NEW.unidad_id AND eliminado = FALSE;

    IF NOT (v_actual <=> NEW.centro_origen) THEN
        CALL sp_rechazar(CONCAT('R9: la unidad ', NEW.unidad_id, ' no esta en el centro de origen ', NEW.centro_origen));
    END IF;
    IF NOT (v_estado = 'Disponible' OR (v_estado = 'Mantenimiento' AND NEW.motivo = 'Mantenimiento')) THEN
        CALL sp_rechazar(CONCAT('R9: la unidad ', NEW.unidad_id, ' esta ', IFNULL(v_estado, '?'),
                                ' y no se puede trasladar por ', NEW.motivo));
    END IF;
END$$

CREATE TRIGGER trg_reg_movimientos_flota_bu
BEFORE UPDATE ON movimientos_flota
FOR EACH ROW
BEGIN
    CALL sp_rechazar(CONCAT('SOLO_INSERCION: el traslado ', OLD.movimiento_id, ' no se modifica'));
END$$

CREATE TRIGGER trg_reg_movimientos_flota_bd
BEFORE DELETE ON movimientos_flota
FOR EACH ROW
BEGIN
    CALL sp_rechazar(CONCAT('SOLO_INSERCION: el traslado ', OLD.movimiento_id, ' no se elimina'));
END$$


-- ---------------------------------------------------------------------
-- FACTURAS Y DETALLE: R11, solo insercion
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_reg_facturas_bi$$
DROP TRIGGER IF EXISTS trg_reg_facturas_bu$$
DROP TRIGGER IF EXISTS trg_reg_facturas_bd$$
DROP TRIGGER IF EXISTS trg_reg_factura_extras_bu$$
DROP TRIGGER IF EXISTS trg_reg_factura_extras_bd$$

CREATE TRIGGER trg_reg_facturas_bi
BEFORE INSERT ON facturas
FOR EACH ROW
BEGIN
    DECLARE v_estatus VARCHAR(20);
    SELECT estatus INTO v_estatus FROM contratos WHERE contrato_id = NEW.contrato_id;
    IF NOT (v_estatus <=> 'Cerrado') THEN
        CALL sp_rechazar(CONCAT('R11: el contrato ', NEW.contrato_id, ' esta ', IFNULL(v_estatus, '?'),
                                ', solo se factura uno Cerrado'));
    END IF;
END$$

CREATE TRIGGER trg_reg_facturas_bu
BEFORE UPDATE ON facturas
FOR EACH ROW
BEGIN
    CALL sp_rechazar(CONCAT('SOLO_INSERCION: la factura ', OLD.factura_id, ' no se modifica'));
END$$

CREATE TRIGGER trg_reg_facturas_bd
BEFORE DELETE ON facturas
FOR EACH ROW
BEGIN
    CALL sp_rechazar(CONCAT('SOLO_INSERCION: la factura ', OLD.factura_id, ' no se elimina'));
END$$

CREATE TRIGGER trg_reg_factura_extras_bu
BEFORE UPDATE ON factura_extras
FOR EACH ROW
BEGIN
    CALL sp_rechazar(CONCAT('SOLO_INSERCION: el detalle ', OLD.factura_id, '-', OLD.extra_id, ' no se modifica'));
END$$

CREATE TRIGGER trg_reg_factura_extras_bd
BEFORE DELETE ON factura_extras
FOR EACH ROW
BEGIN
    CALL sp_rechazar(CONCAT('SOLO_INSERCION: el detalle ', OLD.factura_id, '-', OLD.extra_id, ' no se elimina'));
END$$

DELIMITER ;


-- REVISION: tienen que salir 16 triggers trg_reg_ en 8 tablas
SELECT event_object_table AS tabla, COUNT(*) AS triggers_reglas
FROM   information_schema.triggers
WHERE  trigger_schema = 'flotamax' AND trigger_name LIKE 'trg\_reg\_%'
GROUP  BY event_object_table
ORDER  BY event_object_table;
