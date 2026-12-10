-- =====================================================================
-- 06_triggers_bitacora.sql  -  FlotaMax (MySQL)
-- Triggers que llenan bitacora_replicacion en las 10 tablas.
-- Ejecutar despues de 05_bitacora.sql, con un usuario que pueda crear
-- funciones, procedimientos y triggers (sera el DEFINER).
--
-- Por tabla hay 4 triggers:
--   BEFORE UPDATE : sube version_registro y fecha_ultima_mod_utc cuando
--                   cambia una columna de negocio (no si viene de Oracle)
--   AFTER INSERT / AFTER UPDATE / AFTER DELETE : escriben en la bitacora
--
-- Prevencion de replicacion circular:
--   USER() devuelve el usuario que se conecto. Dentro de un trigger o de un
--   procedimiento SQL SECURITY DEFINER, CURRENT_USER() devolveria al DEFINER,
--   por eso no se usa. Si el cambio lo hizo repl_mysql (el job de Oracle por
--   el database link) no se registra y no se toca la version: se conserva la
--   version que trae Oracle.
--
-- columnas_modificadas: solo columnas de negocio y "eliminado". No van la
-- PK ni version_registro ni fecha_ultima_mod_utc, para que el job aplique
-- en el destino solo lo que de verdad cambio.
--
-- id_transaccion:
--   1) Si un procedimiento de negocio (activar_contrato, finalizar_contrato,
--      trasladar_vehiculo, facturar_contrato) dejo @id_transaccion, se usa
--      ese. El procedimiento debe ponerlo en NULL al terminar (y al fallar).
--   2) Si no, se agrupa por la transaccion activa de la sesion leyendo
--      performance_schema.events_transactions_current.
--   3) Si performance_schema no esta disponible, cada cambio es su propia
--      transaccion de un solo evento.
--
-- Las fechas del JSON van con el formato de Oracle (con la T en medio),
-- asi del otro lado se leen sin problema.
--
-- ARCHIVO GENERADO: si cambia el esquema (adenda de la semana 6) se
-- actualiza la lista de columnas y se vuelve a generar.
-- =====================================================================
SET NAMES utf8mb4;
USE flotamax;

DROP FUNCTION  IF EXISTS fn_es_replicacion;
DROP PROCEDURE IF EXISTS sp_bitacora_registrar;

DELIMITER $$

-- ---------------------------------------------------------------------
-- 1. FUNCION: el cambio viene del job de replicacion?
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_es_replicacion() RETURNS BOOLEAN
NOT DETERMINISTIC NO SQL
    RETURN SUBSTRING_INDEX(USER(), '@', 1) = 'repl_mysql'$$


-- ---------------------------------------------------------------------
-- 2. PROCEDIMIENTO AUXILIAR: todos los triggers AFTER lo llaman, asi la
-- logica de la bitacora esta en un solo lugar.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_bitacora_registrar(
    IN p_tabla          VARCHAR(30),
    IN p_id_registro    VARCHAR(30),
    IN p_operacion      VARCHAR(6),
    IN p_columnas       TEXT,
    IN p_antes          TEXT,
    IN p_despues        TEXT,
    IN p_version_ant    INT,
    IN p_version_nueva  INT
)
SQL SECURITY DEFINER
registrar: BEGIN
    DECLARE v_usuario  VARCHAR(100) DEFAULT USER();
    DECLARE v_trx      VARCHAR(60)  DEFAULT NULL;

    -- anti replicacion circular: lo que viene de Oracle no se registra
    IF fn_es_replicacion() THEN
        LEAVE registrar;
    END IF;

    -- un UPDATE que no cambio ninguna columna de negocio no se registra
    IF p_operacion = 'UPDATE' AND (p_columnas IS NULL OR p_columnas = '[]') THEN
        LEAVE registrar;
    END IF;

    -- agrupar por transaccion
    IF @id_transaccion IS NOT NULL THEN
        -- 1) lo dejo un procedimiento de negocio
        IF @id_transaccion <> IFNULL(@bitacora_id_transaccion, '') THEN
            SET @bitacora_id_transaccion = @id_transaccion;
            SET @bitacora_secuencia      = 0;
        END IF;
        SET @bitacora_trx_innodb = NULL;
    ELSE
        -- 2) transaccion activa de la sesion (si performance_schema la da)
        BEGIN
            DECLARE CONTINUE HANDLER FOR SQLEXCEPTION SET v_trx = NULL;
            SET v_trx = (SELECT CONCAT(THREAD_ID, '-', EVENT_ID)
                         FROM   performance_schema.events_transactions_current
                         WHERE  THREAD_ID = PS_CURRENT_THREAD_ID()
                         AND    STATE = 'ACTIVE'
                         LIMIT  1);
        END;
        -- 3) sin dato, o transaccion nueva: UUID nuevo
        IF v_trx IS NULL OR v_trx <> IFNULL(@bitacora_trx_innodb, '') THEN
            SET @bitacora_trx_innodb     = v_trx;
            SET @bitacora_id_transaccion = UUID();
            SET @bitacora_secuencia      = 0;
        END IF;
    END IF;
    SET @bitacora_secuencia = @bitacora_secuencia + 1;

    INSERT INTO bitacora_replicacion
        (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
         columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
         nodo_origen, usuario_bd, ip_origen,
         version_anterior, version_nueva, hash_registro)
    VALUES
        (@bitacora_id_transaccion, @bitacora_secuencia, p_tabla, p_id_registro, p_operacion,
         p_columnas, p_antes, p_despues,
         'MYSQL', v_usuario, SUBSTRING_INDEX(v_usuario, '@', -1),
         p_version_ant, p_version_nueva,
         SHA2(COALESCE(p_despues, p_antes), 256));
END registrar$$


-- ---------------------------------------------------------------------
-- 3. TRIGGERS POR TABLA
-- ---------------------------------------------------------------------

-- 3.1 clientes_flota
DROP TRIGGER IF EXISTS trg_ver_clientes_flota_bu$$
DROP TRIGGER IF EXISTS trg_bit_clientes_flota_ai$$
DROP TRIGGER IF EXISTS trg_bit_clientes_flota_au$$
DROP TRIGGER IF EXISTS trg_bit_clientes_flota_ad$$

CREATE TRIGGER trg_ver_clientes_flota_bu
BEFORE UPDATE ON clientes_flota
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.nombre_cliente <=> NEW.nombre_cliente)
           OR NOT (OLD.tipo_doc <=> NEW.tipo_doc)
           OR NOT (OLD.documento <=> NEW.documento)
           OR NOT (OLD.telefono_contacto <=> NEW.telefono_contacto)
           OR NOT (OLD.email <=> NEW.email)
           OR NOT (OLD.pais <=> NEW.pais)
           OR NOT (OLD.licencia_valida <=> NEW.licencia_valida)
           OR NOT (OLD.es_corporativo <=> NEW.es_corporativo)
           OR NOT (OLD.fecha_alta <=> NEW.fecha_alta)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_clientes_flota_ai
AFTER INSERT ON clientes_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'clientes_flota', NEW.cliente_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('cliente_id', NEW.cliente_id,
            'nombre_cliente', NEW.nombre_cliente,
            'tipo_doc', NEW.tipo_doc,
            'documento', NEW.documento,
            'telefono_contacto', NEW.telefono_contacto,
            'email', NEW.email,
            'pais', NEW.pais,
            'licencia_valida', NEW.licencia_valida,
            'es_corporativo', NEW.es_corporativo,
            'fecha_alta', DATE_FORMAT(NEW.fecha_alta, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_clientes_flota_au
AFTER UPDATE ON clientes_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'clientes_flota', NEW.cliente_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.nombre_cliente <=> NEW.nombre_cliente), '"nombre_cliente"', NULL),
            IF(NOT (OLD.tipo_doc <=> NEW.tipo_doc), '"tipo_doc"', NULL),
            IF(NOT (OLD.documento <=> NEW.documento), '"documento"', NULL),
            IF(NOT (OLD.telefono_contacto <=> NEW.telefono_contacto), '"telefono_contacto"', NULL),
            IF(NOT (OLD.email <=> NEW.email), '"email"', NULL),
            IF(NOT (OLD.pais <=> NEW.pais), '"pais"', NULL),
            IF(NOT (OLD.licencia_valida <=> NEW.licencia_valida), '"licencia_valida"', NULL),
            IF(NOT (OLD.es_corporativo <=> NEW.es_corporativo), '"es_corporativo"', NULL),
            IF(NOT (OLD.fecha_alta <=> NEW.fecha_alta), '"fecha_alta"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('cliente_id', OLD.cliente_id,
            'nombre_cliente', OLD.nombre_cliente,
            'tipo_doc', OLD.tipo_doc,
            'documento', OLD.documento,
            'telefono_contacto', OLD.telefono_contacto,
            'email', OLD.email,
            'pais', OLD.pais,
            'licencia_valida', OLD.licencia_valida,
            'es_corporativo', OLD.es_corporativo,
            'fecha_alta', DATE_FORMAT(OLD.fecha_alta, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('cliente_id', NEW.cliente_id,
            'nombre_cliente', NEW.nombre_cliente,
            'tipo_doc', NEW.tipo_doc,
            'documento', NEW.documento,
            'telefono_contacto', NEW.telefono_contacto,
            'email', NEW.email,
            'pais', NEW.pais,
            'licencia_valida', NEW.licencia_valida,
            'es_corporativo', NEW.es_corporativo,
            'fecha_alta', DATE_FORMAT(NEW.fecha_alta, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_clientes_flota_ad
AFTER DELETE ON clientes_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'clientes_flota', OLD.cliente_id, 'DELETE',
        NULL,
        JSON_OBJECT('cliente_id', OLD.cliente_id,
            'nombre_cliente', OLD.nombre_cliente,
            'tipo_doc', OLD.tipo_doc,
            'documento', OLD.documento,
            'telefono_contacto', OLD.telefono_contacto,
            'email', OLD.email,
            'pais', OLD.pais,
            'licencia_valida', OLD.licencia_valida,
            'es_corporativo', OLD.es_corporativo,
            'fecha_alta', DATE_FORMAT(OLD.fecha_alta, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.2 centros_operacion
DROP TRIGGER IF EXISTS trg_ver_centros_operacion_bu$$
DROP TRIGGER IF EXISTS trg_bit_centros_operacion_ai$$
DROP TRIGGER IF EXISTS trg_bit_centros_operacion_au$$
DROP TRIGGER IF EXISTS trg_bit_centros_operacion_ad$$

CREATE TRIGGER trg_ver_centros_operacion_bu
BEFORE UPDATE ON centros_operacion
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.nombre_centro <=> NEW.nombre_centro)
           OR NOT (OLD.municipio <=> NEW.municipio)
           OR NOT (OLD.pais_operacion <=> NEW.pais_operacion)
           OR NOT (OLD.categoria <=> NEW.categoria)
           OR NOT (OLD.capacidad_maxima <=> NEW.capacidad_maxima)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_centros_operacion_ai
AFTER INSERT ON centros_operacion
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'centros_operacion', NEW.centro_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('centro_id', NEW.centro_id,
            'nombre_centro', NEW.nombre_centro,
            'municipio', NEW.municipio,
            'pais_operacion', NEW.pais_operacion,
            'categoria', NEW.categoria,
            'capacidad_maxima', NEW.capacidad_maxima,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_centros_operacion_au
AFTER UPDATE ON centros_operacion
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'centros_operacion', NEW.centro_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.nombre_centro <=> NEW.nombre_centro), '"nombre_centro"', NULL),
            IF(NOT (OLD.municipio <=> NEW.municipio), '"municipio"', NULL),
            IF(NOT (OLD.pais_operacion <=> NEW.pais_operacion), '"pais_operacion"', NULL),
            IF(NOT (OLD.categoria <=> NEW.categoria), '"categoria"', NULL),
            IF(NOT (OLD.capacidad_maxima <=> NEW.capacidad_maxima), '"capacidad_maxima"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('centro_id', OLD.centro_id,
            'nombre_centro', OLD.nombre_centro,
            'municipio', OLD.municipio,
            'pais_operacion', OLD.pais_operacion,
            'categoria', OLD.categoria,
            'capacidad_maxima', OLD.capacidad_maxima,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('centro_id', NEW.centro_id,
            'nombre_centro', NEW.nombre_centro,
            'municipio', NEW.municipio,
            'pais_operacion', NEW.pais_operacion,
            'categoria', NEW.categoria,
            'capacidad_maxima', NEW.capacidad_maxima,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_centros_operacion_ad
AFTER DELETE ON centros_operacion
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'centros_operacion', OLD.centro_id, 'DELETE',
        NULL,
        JSON_OBJECT('centro_id', OLD.centro_id,
            'nombre_centro', OLD.nombre_centro,
            'municipio', OLD.municipio,
            'pais_operacion', OLD.pais_operacion,
            'categoria', OLD.categoria,
            'capacidad_maxima', OLD.capacidad_maxima,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.3 tipos_vehiculo
DROP TRIGGER IF EXISTS trg_ver_tipos_vehiculo_bu$$
DROP TRIGGER IF EXISTS trg_bit_tipos_vehiculo_ai$$
DROP TRIGGER IF EXISTS trg_bit_tipos_vehiculo_au$$
DROP TRIGGER IF EXISTS trg_bit_tipos_vehiculo_ad$$

CREATE TRIGGER trg_ver_tipos_vehiculo_bu
BEFORE UPDATE ON tipos_vehiculo
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.fabricante <=> NEW.fabricante)
           OR NOT (OLD.linea <=> NEW.linea)
           OR NOT (OLD.segmento <=> NEW.segmento)
           OR NOT (OLD.pasajeros <=> NEW.pasajeros)
           OR NOT (OLD.tarifa_dia_usd <=> NEW.tarifa_dia_usd)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_tipos_vehiculo_ai
AFTER INSERT ON tipos_vehiculo
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'tipos_vehiculo', NEW.tipo_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('tipo_id', NEW.tipo_id,
            'fabricante', NEW.fabricante,
            'linea', NEW.linea,
            'segmento', NEW.segmento,
            'pasajeros', NEW.pasajeros,
            'tarifa_dia_usd', NEW.tarifa_dia_usd,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_tipos_vehiculo_au
AFTER UPDATE ON tipos_vehiculo
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'tipos_vehiculo', NEW.tipo_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.fabricante <=> NEW.fabricante), '"fabricante"', NULL),
            IF(NOT (OLD.linea <=> NEW.linea), '"linea"', NULL),
            IF(NOT (OLD.segmento <=> NEW.segmento), '"segmento"', NULL),
            IF(NOT (OLD.pasajeros <=> NEW.pasajeros), '"pasajeros"', NULL),
            IF(NOT (OLD.tarifa_dia_usd <=> NEW.tarifa_dia_usd), '"tarifa_dia_usd"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('tipo_id', OLD.tipo_id,
            'fabricante', OLD.fabricante,
            'linea', OLD.linea,
            'segmento', OLD.segmento,
            'pasajeros', OLD.pasajeros,
            'tarifa_dia_usd', OLD.tarifa_dia_usd,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('tipo_id', NEW.tipo_id,
            'fabricante', NEW.fabricante,
            'linea', NEW.linea,
            'segmento', NEW.segmento,
            'pasajeros', NEW.pasajeros,
            'tarifa_dia_usd', NEW.tarifa_dia_usd,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_tipos_vehiculo_ad
AFTER DELETE ON tipos_vehiculo
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'tipos_vehiculo', OLD.tipo_id, 'DELETE',
        NULL,
        JSON_OBJECT('tipo_id', OLD.tipo_id,
            'fabricante', OLD.fabricante,
            'linea', OLD.linea,
            'segmento', OLD.segmento,
            'pasajeros', OLD.pasajeros,
            'tarifa_dia_usd', OLD.tarifa_dia_usd,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.4 unidades
DROP TRIGGER IF EXISTS trg_ver_unidades_bu$$
DROP TRIGGER IF EXISTS trg_bit_unidades_ai$$
DROP TRIGGER IF EXISTS trg_bit_unidades_au$$
DROP TRIGGER IF EXISTS trg_bit_unidades_ad$$

CREATE TRIGGER trg_ver_unidades_bu
BEFORE UPDATE ON unidades
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.placa <=> NEW.placa)
           OR NOT (OLD.vin <=> NEW.vin)
           OR NOT (OLD.tipo_id <=> NEW.tipo_id)
           OR NOT (OLD.anio_fabricacion <=> NEW.anio_fabricacion)
           OR NOT (OLD.odometro_km <=> NEW.odometro_km)
           OR NOT (OLD.es_automatico <=> NEW.es_automatico)
           OR NOT (OLD.estado <=> NEW.estado)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_unidades_ai
AFTER INSERT ON unidades
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'unidades', NEW.unidad_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('unidad_id', NEW.unidad_id,
            'placa', NEW.placa,
            'vin', NEW.vin,
            'tipo_id', NEW.tipo_id,
            'anio_fabricacion', NEW.anio_fabricacion,
            'odometro_km', NEW.odometro_km,
            'es_automatico', NEW.es_automatico,
            'estado', NEW.estado,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_unidades_au
AFTER UPDATE ON unidades
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'unidades', NEW.unidad_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.placa <=> NEW.placa), '"placa"', NULL),
            IF(NOT (OLD.vin <=> NEW.vin), '"vin"', NULL),
            IF(NOT (OLD.tipo_id <=> NEW.tipo_id), '"tipo_id"', NULL),
            IF(NOT (OLD.anio_fabricacion <=> NEW.anio_fabricacion), '"anio_fabricacion"', NULL),
            IF(NOT (OLD.odometro_km <=> NEW.odometro_km), '"odometro_km"', NULL),
            IF(NOT (OLD.es_automatico <=> NEW.es_automatico), '"es_automatico"', NULL),
            IF(NOT (OLD.estado <=> NEW.estado), '"estado"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('unidad_id', OLD.unidad_id,
            'placa', OLD.placa,
            'vin', OLD.vin,
            'tipo_id', OLD.tipo_id,
            'anio_fabricacion', OLD.anio_fabricacion,
            'odometro_km', OLD.odometro_km,
            'es_automatico', OLD.es_automatico,
            'estado', OLD.estado,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('unidad_id', NEW.unidad_id,
            'placa', NEW.placa,
            'vin', NEW.vin,
            'tipo_id', NEW.tipo_id,
            'anio_fabricacion', NEW.anio_fabricacion,
            'odometro_km', NEW.odometro_km,
            'es_automatico', NEW.es_automatico,
            'estado', NEW.estado,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_unidades_ad
AFTER DELETE ON unidades
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'unidades', OLD.unidad_id, 'DELETE',
        NULL,
        JSON_OBJECT('unidad_id', OLD.unidad_id,
            'placa', OLD.placa,
            'vin', OLD.vin,
            'tipo_id', OLD.tipo_id,
            'anio_fabricacion', OLD.anio_fabricacion,
            'odometro_km', OLD.odometro_km,
            'es_automatico', OLD.es_automatico,
            'estado', OLD.estado,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.5 posicion_flota
DROP TRIGGER IF EXISTS trg_ver_posicion_flota_bu$$
DROP TRIGGER IF EXISTS trg_bit_posicion_flota_ai$$
DROP TRIGGER IF EXISTS trg_bit_posicion_flota_au$$
DROP TRIGGER IF EXISTS trg_bit_posicion_flota_ad$$

CREATE TRIGGER trg_ver_posicion_flota_bu
BEFORE UPDATE ON posicion_flota
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.unidad_id <=> NEW.unidad_id)
           OR NOT (OLD.centro_id <=> NEW.centro_id)
           OR NOT (OLD.combustible <=> NEW.combustible)
           OR NOT (OLD.fecha_modificacion <=> NEW.fecha_modificacion)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_posicion_flota_ai
AFTER INSERT ON posicion_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'posicion_flota', NEW.posicion_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('posicion_id', NEW.posicion_id,
            'unidad_id', NEW.unidad_id,
            'centro_id', NEW.centro_id,
            'combustible', NEW.combustible,
            'fecha_modificacion', DATE_FORMAT(NEW.fecha_modificacion, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_posicion_flota_au
AFTER UPDATE ON posicion_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'posicion_flota', NEW.posicion_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.unidad_id <=> NEW.unidad_id), '"unidad_id"', NULL),
            IF(NOT (OLD.centro_id <=> NEW.centro_id), '"centro_id"', NULL),
            IF(NOT (OLD.combustible <=> NEW.combustible), '"combustible"', NULL),
            IF(NOT (OLD.fecha_modificacion <=> NEW.fecha_modificacion), '"fecha_modificacion"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('posicion_id', OLD.posicion_id,
            'unidad_id', OLD.unidad_id,
            'centro_id', OLD.centro_id,
            'combustible', OLD.combustible,
            'fecha_modificacion', DATE_FORMAT(OLD.fecha_modificacion, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('posicion_id', NEW.posicion_id,
            'unidad_id', NEW.unidad_id,
            'centro_id', NEW.centro_id,
            'combustible', NEW.combustible,
            'fecha_modificacion', DATE_FORMAT(NEW.fecha_modificacion, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_posicion_flota_ad
AFTER DELETE ON posicion_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'posicion_flota', OLD.posicion_id, 'DELETE',
        NULL,
        JSON_OBJECT('posicion_id', OLD.posicion_id,
            'unidad_id', OLD.unidad_id,
            'centro_id', OLD.centro_id,
            'combustible', OLD.combustible,
            'fecha_modificacion', DATE_FORMAT(OLD.fecha_modificacion, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.6 contratos
DROP TRIGGER IF EXISTS trg_ver_contratos_bu$$
DROP TRIGGER IF EXISTS trg_bit_contratos_ai$$
DROP TRIGGER IF EXISTS trg_bit_contratos_au$$
DROP TRIGGER IF EXISTS trg_bit_contratos_ad$$

CREATE TRIGGER trg_ver_contratos_bu
BEFORE UPDATE ON contratos
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.cliente_id <=> NEW.cliente_id)
           OR NOT (OLD.unidad_id <=> NEW.unidad_id)
           OR NOT (OLD.centro_salida <=> NEW.centro_salida)
           OR NOT (OLD.centro_retorno <=> NEW.centro_retorno)
           OR NOT (OLD.fecha_salida <=> NEW.fecha_salida)
           OR NOT (OLD.fecha_retorno <=> NEW.fecha_retorno)
           OR NOT (OLD.estatus <=> NEW.estatus)
           OR NOT (OLD.nivel_prioridad <=> NEW.nivel_prioridad)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_contratos_ai
AFTER INSERT ON contratos
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'contratos', NEW.contrato_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('contrato_id', NEW.contrato_id,
            'cliente_id', NEW.cliente_id,
            'unidad_id', NEW.unidad_id,
            'centro_salida', NEW.centro_salida,
            'centro_retorno', NEW.centro_retorno,
            'fecha_salida', DATE_FORMAT(NEW.fecha_salida, '%Y-%m-%dT%H:%i:%s'),
            'fecha_retorno', DATE_FORMAT(NEW.fecha_retorno, '%Y-%m-%dT%H:%i:%s'),
            'estatus', NEW.estatus,
            'nivel_prioridad', NEW.nivel_prioridad,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_contratos_au
AFTER UPDATE ON contratos
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'contratos', NEW.contrato_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.cliente_id <=> NEW.cliente_id), '"cliente_id"', NULL),
            IF(NOT (OLD.unidad_id <=> NEW.unidad_id), '"unidad_id"', NULL),
            IF(NOT (OLD.centro_salida <=> NEW.centro_salida), '"centro_salida"', NULL),
            IF(NOT (OLD.centro_retorno <=> NEW.centro_retorno), '"centro_retorno"', NULL),
            IF(NOT (OLD.fecha_salida <=> NEW.fecha_salida), '"fecha_salida"', NULL),
            IF(NOT (OLD.fecha_retorno <=> NEW.fecha_retorno), '"fecha_retorno"', NULL),
            IF(NOT (OLD.estatus <=> NEW.estatus), '"estatus"', NULL),
            IF(NOT (OLD.nivel_prioridad <=> NEW.nivel_prioridad), '"nivel_prioridad"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('contrato_id', OLD.contrato_id,
            'cliente_id', OLD.cliente_id,
            'unidad_id', OLD.unidad_id,
            'centro_salida', OLD.centro_salida,
            'centro_retorno', OLD.centro_retorno,
            'fecha_salida', DATE_FORMAT(OLD.fecha_salida, '%Y-%m-%dT%H:%i:%s'),
            'fecha_retorno', DATE_FORMAT(OLD.fecha_retorno, '%Y-%m-%dT%H:%i:%s'),
            'estatus', OLD.estatus,
            'nivel_prioridad', OLD.nivel_prioridad,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('contrato_id', NEW.contrato_id,
            'cliente_id', NEW.cliente_id,
            'unidad_id', NEW.unidad_id,
            'centro_salida', NEW.centro_salida,
            'centro_retorno', NEW.centro_retorno,
            'fecha_salida', DATE_FORMAT(NEW.fecha_salida, '%Y-%m-%dT%H:%i:%s'),
            'fecha_retorno', DATE_FORMAT(NEW.fecha_retorno, '%Y-%m-%dT%H:%i:%s'),
            'estatus', NEW.estatus,
            'nivel_prioridad', NEW.nivel_prioridad,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_contratos_ad
AFTER DELETE ON contratos
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'contratos', OLD.contrato_id, 'DELETE',
        NULL,
        JSON_OBJECT('contrato_id', OLD.contrato_id,
            'cliente_id', OLD.cliente_id,
            'unidad_id', OLD.unidad_id,
            'centro_salida', OLD.centro_salida,
            'centro_retorno', OLD.centro_retorno,
            'fecha_salida', DATE_FORMAT(OLD.fecha_salida, '%Y-%m-%dT%H:%i:%s'),
            'fecha_retorno', DATE_FORMAT(OLD.fecha_retorno, '%Y-%m-%dT%H:%i:%s'),
            'estatus', OLD.estatus,
            'nivel_prioridad', OLD.nivel_prioridad,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.7 facturas
DROP TRIGGER IF EXISTS trg_ver_facturas_bu$$
DROP TRIGGER IF EXISTS trg_bit_facturas_ai$$
DROP TRIGGER IF EXISTS trg_bit_facturas_au$$
DROP TRIGGER IF EXISTS trg_bit_facturas_ad$$

CREATE TRIGGER trg_ver_facturas_bu
BEFORE UPDATE ON facturas
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.contrato_id <=> NEW.contrato_id)
           OR NOT (OLD.fecha <=> NEW.fecha)
           OR NOT (OLD.subtotal_usd <=> NEW.subtotal_usd)
           OR NOT (OLD.impuesto_usd <=> NEW.impuesto_usd)
           OR NOT (OLD.monto_total_usd <=> NEW.monto_total_usd)
           OR NOT (OLD.comentarios <=> NEW.comentarios)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_facturas_ai
AFTER INSERT ON facturas
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'facturas', NEW.factura_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('factura_id', NEW.factura_id,
            'contrato_id', NEW.contrato_id,
            'fecha', DATE_FORMAT(NEW.fecha, '%Y-%m-%dT%H:%i:%s'),
            'subtotal_usd', NEW.subtotal_usd,
            'impuesto_usd', NEW.impuesto_usd,
            'monto_total_usd', NEW.monto_total_usd,
            'comentarios', LEFT(NEW.comentarios, 2000),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_facturas_au
AFTER UPDATE ON facturas
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'facturas', NEW.factura_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.contrato_id <=> NEW.contrato_id), '"contrato_id"', NULL),
            IF(NOT (OLD.fecha <=> NEW.fecha), '"fecha"', NULL),
            IF(NOT (OLD.subtotal_usd <=> NEW.subtotal_usd), '"subtotal_usd"', NULL),
            IF(NOT (OLD.impuesto_usd <=> NEW.impuesto_usd), '"impuesto_usd"', NULL),
            IF(NOT (OLD.monto_total_usd <=> NEW.monto_total_usd), '"monto_total_usd"', NULL),
            IF(NOT (OLD.comentarios <=> NEW.comentarios), '"comentarios"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('factura_id', OLD.factura_id,
            'contrato_id', OLD.contrato_id,
            'fecha', DATE_FORMAT(OLD.fecha, '%Y-%m-%dT%H:%i:%s'),
            'subtotal_usd', OLD.subtotal_usd,
            'impuesto_usd', OLD.impuesto_usd,
            'monto_total_usd', OLD.monto_total_usd,
            'comentarios', LEFT(OLD.comentarios, 2000),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('factura_id', NEW.factura_id,
            'contrato_id', NEW.contrato_id,
            'fecha', DATE_FORMAT(NEW.fecha, '%Y-%m-%dT%H:%i:%s'),
            'subtotal_usd', NEW.subtotal_usd,
            'impuesto_usd', NEW.impuesto_usd,
            'monto_total_usd', NEW.monto_total_usd,
            'comentarios', LEFT(NEW.comentarios, 2000),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_facturas_ad
AFTER DELETE ON facturas
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'facturas', OLD.factura_id, 'DELETE',
        NULL,
        JSON_OBJECT('factura_id', OLD.factura_id,
            'contrato_id', OLD.contrato_id,
            'fecha', DATE_FORMAT(OLD.fecha, '%Y-%m-%dT%H:%i:%s'),
            'subtotal_usd', OLD.subtotal_usd,
            'impuesto_usd', OLD.impuesto_usd,
            'monto_total_usd', OLD.monto_total_usd,
            'comentarios', LEFT(OLD.comentarios, 2000),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.8 extras
DROP TRIGGER IF EXISTS trg_ver_extras_bu$$
DROP TRIGGER IF EXISTS trg_bit_extras_ai$$
DROP TRIGGER IF EXISTS trg_bit_extras_au$$
DROP TRIGGER IF EXISTS trg_bit_extras_ad$$

CREATE TRIGGER trg_ver_extras_bu
BEFORE UPDATE ON extras
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.detalle <=> NEW.detalle)
           OR NOT (OLD.costo_dia_usd <=> NEW.costo_dia_usd)
           OR NOT (OLD.autorizacion_previa <=> NEW.autorizacion_previa)
           OR NOT (OLD.categoria <=> NEW.categoria)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_extras_ai
AFTER INSERT ON extras
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'extras', NEW.extra_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('extra_id', NEW.extra_id,
            'detalle', NEW.detalle,
            'costo_dia_usd', NEW.costo_dia_usd,
            'autorizacion_previa', NEW.autorizacion_previa,
            'categoria', NEW.categoria,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_extras_au
AFTER UPDATE ON extras
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'extras', NEW.extra_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.detalle <=> NEW.detalle), '"detalle"', NULL),
            IF(NOT (OLD.costo_dia_usd <=> NEW.costo_dia_usd), '"costo_dia_usd"', NULL),
            IF(NOT (OLD.autorizacion_previa <=> NEW.autorizacion_previa), '"autorizacion_previa"', NULL),
            IF(NOT (OLD.categoria <=> NEW.categoria), '"categoria"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('extra_id', OLD.extra_id,
            'detalle', OLD.detalle,
            'costo_dia_usd', OLD.costo_dia_usd,
            'autorizacion_previa', OLD.autorizacion_previa,
            'categoria', OLD.categoria,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('extra_id', NEW.extra_id,
            'detalle', NEW.detalle,
            'costo_dia_usd', NEW.costo_dia_usd,
            'autorizacion_previa', NEW.autorizacion_previa,
            'categoria', NEW.categoria,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_extras_ad
AFTER DELETE ON extras
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'extras', OLD.extra_id, 'DELETE',
        NULL,
        JSON_OBJECT('extra_id', OLD.extra_id,
            'detalle', OLD.detalle,
            'costo_dia_usd', OLD.costo_dia_usd,
            'autorizacion_previa', OLD.autorizacion_previa,
            'categoria', OLD.categoria,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.9 factura_extras
DROP TRIGGER IF EXISTS trg_ver_factura_extras_bu$$
DROP TRIGGER IF EXISTS trg_bit_factura_extras_ai$$
DROP TRIGGER IF EXISTS trg_bit_factura_extras_au$$
DROP TRIGGER IF EXISTS trg_bit_factura_extras_ad$$

CREATE TRIGGER trg_ver_factura_extras_bu
BEFORE UPDATE ON factura_extras
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.dias <=> NEW.dias)
           OR NOT (OLD.subtotal_usd <=> NEW.subtotal_usd)
           OR NOT (OLD.incluye_impuesto <=> NEW.incluye_impuesto)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_factura_extras_ai
AFTER INSERT ON factura_extras
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'factura_extras', CONCAT(NEW.factura_id, '-', NEW.extra_id), 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('factura_id', NEW.factura_id,
            'extra_id', NEW.extra_id,
            'dias', NEW.dias,
            'subtotal_usd', NEW.subtotal_usd,
            'incluye_impuesto', NEW.incluye_impuesto,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_factura_extras_au
AFTER UPDATE ON factura_extras
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'factura_extras', CONCAT(NEW.factura_id, '-', NEW.extra_id), 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.dias <=> NEW.dias), '"dias"', NULL),
            IF(NOT (OLD.subtotal_usd <=> NEW.subtotal_usd), '"subtotal_usd"', NULL),
            IF(NOT (OLD.incluye_impuesto <=> NEW.incluye_impuesto), '"incluye_impuesto"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('factura_id', OLD.factura_id,
            'extra_id', OLD.extra_id,
            'dias', OLD.dias,
            'subtotal_usd', OLD.subtotal_usd,
            'incluye_impuesto', OLD.incluye_impuesto,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('factura_id', NEW.factura_id,
            'extra_id', NEW.extra_id,
            'dias', NEW.dias,
            'subtotal_usd', NEW.subtotal_usd,
            'incluye_impuesto', NEW.incluye_impuesto,
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_factura_extras_ad
AFTER DELETE ON factura_extras
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'factura_extras', CONCAT(OLD.factura_id, '-', OLD.extra_id), 'DELETE',
        NULL,
        JSON_OBJECT('factura_id', OLD.factura_id,
            'extra_id', OLD.extra_id,
            'dias', OLD.dias,
            'subtotal_usd', OLD.subtotal_usd,
            'incluye_impuesto', OLD.incluye_impuesto,
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

-- 3.10 movimientos_flota
DROP TRIGGER IF EXISTS trg_ver_movimientos_flota_bu$$
DROP TRIGGER IF EXISTS trg_bit_movimientos_flota_ai$$
DROP TRIGGER IF EXISTS trg_bit_movimientos_flota_au$$
DROP TRIGGER IF EXISTS trg_bit_movimientos_flota_ad$$

CREATE TRIGGER trg_ver_movimientos_flota_bu
BEFORE UPDATE ON movimientos_flota
FOR EACH ROW
BEGIN
    IF NOT fn_es_replicacion()
       AND (NOT (OLD.unidad_id <=> NEW.unidad_id)
           OR NOT (OLD.centro_origen <=> NEW.centro_origen)
           OR NOT (OLD.centro_destino <=> NEW.centro_destino)
           OR NOT (OLD.km_recorridos <=> NEW.km_recorridos)
           OR NOT (OLD.motivo <=> NEW.motivo)
           OR NOT (OLD.fecha_movimiento <=> NEW.fecha_movimiento)
           OR NOT (OLD.eliminado <=> NEW.eliminado)) THEN
        SET NEW.version_registro     = OLD.version_registro + 1,
            NEW.fecha_ultima_mod_utc = UTC_TIMESTAMP(6);
    END IF;
END$$

CREATE TRIGGER trg_bit_movimientos_flota_ai
AFTER INSERT ON movimientos_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'movimientos_flota', NEW.movimiento_id, 'INSERT',
        NULL,
        NULL,
        JSON_OBJECT('movimiento_id', NEW.movimiento_id,
            'unidad_id', NEW.unidad_id,
            'centro_origen', NEW.centro_origen,
            'centro_destino', NEW.centro_destino,
            'km_recorridos', NEW.km_recorridos,
            'motivo', NEW.motivo,
            'fecha_movimiento', DATE_FORMAT(NEW.fecha_movimiento, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        NULL, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_movimientos_flota_au
AFTER UPDATE ON movimientos_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'movimientos_flota', NEW.movimiento_id, 'UPDATE',
        CONCAT('[', CONCAT_WS(',',
            IF(NOT (OLD.unidad_id <=> NEW.unidad_id), '"unidad_id"', NULL),
            IF(NOT (OLD.centro_origen <=> NEW.centro_origen), '"centro_origen"', NULL),
            IF(NOT (OLD.centro_destino <=> NEW.centro_destino), '"centro_destino"', NULL),
            IF(NOT (OLD.km_recorridos <=> NEW.km_recorridos), '"km_recorridos"', NULL),
            IF(NOT (OLD.motivo <=> NEW.motivo), '"motivo"', NULL),
            IF(NOT (OLD.fecha_movimiento <=> NEW.fecha_movimiento), '"fecha_movimiento"', NULL),
            IF(NOT (OLD.eliminado <=> NEW.eliminado), '"eliminado"', NULL)), ']'),
        JSON_OBJECT('movimiento_id', OLD.movimiento_id,
            'unidad_id', OLD.unidad_id,
            'centro_origen', OLD.centro_origen,
            'centro_destino', OLD.centro_destino,
            'km_recorridos', OLD.km_recorridos,
            'motivo', OLD.motivo,
            'fecha_movimiento', DATE_FORMAT(OLD.fecha_movimiento, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        JSON_OBJECT('movimiento_id', NEW.movimiento_id,
            'unidad_id', NEW.unidad_id,
            'centro_origen', NEW.centro_origen,
            'centro_destino', NEW.centro_destino,
            'km_recorridos', NEW.km_recorridos,
            'motivo', NEW.motivo,
            'fecha_movimiento', DATE_FORMAT(NEW.fecha_movimiento, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', NEW.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(NEW.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', NEW.eliminado),
        OLD.version_registro, NEW.version_registro);
END$$

CREATE TRIGGER trg_bit_movimientos_flota_ad
AFTER DELETE ON movimientos_flota
FOR EACH ROW
BEGIN
    CALL sp_bitacora_registrar(
        'movimientos_flota', OLD.movimiento_id, 'DELETE',
        NULL,
        JSON_OBJECT('movimiento_id', OLD.movimiento_id,
            'unidad_id', OLD.unidad_id,
            'centro_origen', OLD.centro_origen,
            'centro_destino', OLD.centro_destino,
            'km_recorridos', OLD.km_recorridos,
            'motivo', OLD.motivo,
            'fecha_movimiento', DATE_FORMAT(OLD.fecha_movimiento, '%Y-%m-%dT%H:%i:%s'),
            'version_registro', OLD.version_registro,
            'fecha_ultima_mod_utc', DATE_FORMAT(OLD.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
            'eliminado', OLD.eliminado),
        NULL,
        OLD.version_registro, NULL);
END$$

DELIMITER ;

-- ---------------------------------------------------------------------
-- 4. REVISION: tienen que salir 40 triggers (4 por tabla)
-- ---------------------------------------------------------------------
SELECT event_object_table AS tabla, COUNT(*) AS triggers
FROM   information_schema.triggers
WHERE  trigger_schema = 'flotamax'
GROUP  BY event_object_table
ORDER  BY event_object_table;
