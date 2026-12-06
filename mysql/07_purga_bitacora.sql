-- =====================================================================
-- 07_purga_bitacora.sql  -  FlotaMax (MySQL)
-- EVENT que limpia la bitacora (tarea local de MySQL, no transporta nada).
-- Ejecutar despues de 05_bitacora.sql con el mismo usuario que creo los
-- triggers (sera el DEFINER del EVENT y del procedimiento).
--
-- Que hace cada dia:
--   1. Los eventos APLICADO con mas de N dias (N = DIAS_RETENCION_BITACORA,
--      7 por el enunciado) se copian a bitacora_historico y se borran de
--      bitacora_replicacion. Asi la bitacora activa queda chica y los jobs
--      de Oracle no se ponen lentos, pero no se pierde la trazabilidad.
--   2. Los registros de eventos_aplicados con mas de M dias
--      (DIAS_RETENCION_EVENTOS_APLICADOS, 30) se borran. Se guardan mas
--      tiempo que la bitacora para que la idempotencia siga funcionando si
--      Oracle tarda en marcar un evento como APLICADO.
--   3. Anota la corrida en log_tareas_locales (lo puede leer la interfaz).
--
-- Se borra por lotes (por defecto 1000 filas con COMMIT entre lotes) para
-- no bloquear la bitacora mientras los jobs de Oracle la estan leyendo.
-- Solo se tocan eventos APLICADO: PENDIENTE, EN_PROCESO, ERROR, CONFLICTO,
-- DLQ y DESCARTADO no se purgan nunca de forma automatica.
--
-- Requisito: event_scheduler = ON. En Aiven se activa en la consola
-- (Advanced configuration -> mysql.event_scheduler).
-- =====================================================================
SET NAMES utf8mb4;
USE flotamax;

-- ---------------------------------------------------------------------
-- 1. PARAMETROS (no se pisan si ya existen)
-- ---------------------------------------------------------------------
INSERT INTO parametros_replicacion (nombre_parametro, valor_numerico, valor_texto, descripcion)
VALUES ('DIAS_RETENCION_BITACORA', 7, NULL,
        'Dias que un evento APLICADO se queda en la bitacora activa antes de pasar a bitacora_historico')
ON DUPLICATE KEY UPDATE nombre_parametro = nombre_parametro;

INSERT INTO parametros_replicacion (nombre_parametro, valor_numerico, valor_texto, descripcion)
VALUES ('DIAS_RETENCION_EVENTOS_APLICADOS', 30, NULL,
        'Dias que se guarda el id de un evento ya aplicado (idempotencia) antes de borrarlo')
ON DUPLICATE KEY UPDATE nombre_parametro = nombre_parametro;


-- ---------------------------------------------------------------------
-- 2. TABLAS DE APOYO
-- ---------------------------------------------------------------------
-- historico: misma estructura que la bitacora + cuando se archivo.
-- CREATE TABLE ... LIKE copia columnas, indices y CHECK.
CREATE TABLE IF NOT EXISTS bitacora_historico LIKE bitacora_replicacion;

-- la columna extra solo se agrega la primera vez
SET @existe := (SELECT COUNT(*) FROM information_schema.columns
                WHERE table_schema = 'flotamax'
                AND   table_name   = 'bitacora_historico'
                AND   column_name  = 'fecha_archivado');
SET @sql := IF(@existe = 0,
    'ALTER TABLE bitacora_historico ADD COLUMN fecha_archivado DATETIME(6) NOT NULL DEFAULT (UTC_TIMESTAMP(6))',
    'SELECT ''fecha_archivado ya existe'' AS nota');
PREPARE st FROM @sql; EXECUTE st; DEALLOCATE PREPARE st;

-- log de las tareas locales de MySQL (purga y, mas adelante, validaciones)
CREATE TABLE IF NOT EXISTS log_tareas_locales (
    id_log           BIGINT        NOT NULL AUTO_INCREMENT,
    tarea            VARCHAR(50)   NOT NULL,
    inicio_utc       DATETIME(6)   NOT NULL,
    fin_utc          DATETIME(6)   NULL,
    filas_archivadas INT           NOT NULL DEFAULT 0,
    filas_borradas   INT           NOT NULL DEFAULT 0,
    resultado        ENUM('OK','ERROR','OMITIDA') NOT NULL,
    mensaje          VARCHAR(1000) NULL,
    CONSTRAINT pk_log_tareas_locales PRIMARY KEY (id_log)
) ENGINE = InnoDB;


-- ---------------------------------------------------------------------
-- 3. PROCEDIMIENTO DE PURGA
-- ---------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_purgar_bitacora;

DELIMITER $$

CREATE PROCEDURE sp_purgar_bitacora(IN p_tamano_lote INT)
SQL SECURITY DEFINER
purga: BEGIN
    DECLARE v_inicio        DATETIME(6) DEFAULT UTC_TIMESTAMP(6);
    DECLARE v_dias_bit      INT;
    DECLARE v_dias_apl      INT;
    DECLARE v_limite_bit    DATETIME(6);
    DECLARE v_limite_apl    DATETIME(6);
    DECLARE v_lote          INT;
    DECLARE v_filas         INT DEFAULT 0;
    DECLARE v_archivadas    INT DEFAULT 0;
    DECLARE v_borradas_apl  INT DEFAULT 0;
    DECLARE v_vueltas       INT DEFAULT 0;
    DECLARE v_msg           VARCHAR(1000);

    -- si algo falla: deshacer el lote actual, anotar el error y soltar el candado
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
        ROLLBACK;
        INSERT INTO log_tareas_locales
            (tarea, inicio_utc, fin_utc, filas_archivadas, filas_borradas, resultado, mensaje)
        VALUES ('PURGA_BITACORA', v_inicio, UTC_TIMESTAMP(6), v_archivadas, v_borradas_apl, 'ERROR', v_msg);
        COMMIT;
        DO RELEASE_LOCK('flotamax.purga_bitacora');
    END;

    -- que no corran dos purgas al mismo tiempo (ej. el EVENT y una manual)
    IF GET_LOCK('flotamax.purga_bitacora', 0) <> 1 THEN
        INSERT INTO log_tareas_locales (tarea, inicio_utc, fin_utc, resultado, mensaje)
        VALUES ('PURGA_BITACORA', v_inicio, UTC_TIMESTAMP(6), 'OMITIDA', 'Ya hay otra purga corriendo');
        COMMIT;
        LEAVE purga;
    END IF;

    SET v_lote     = IF(p_tamano_lote IS NULL OR p_tamano_lote < 1, 1000, p_tamano_lote);
    SET v_dias_bit = IFNULL((SELECT valor_numerico FROM parametros_replicacion
                             WHERE nombre_parametro = 'DIAS_RETENCION_BITACORA'), 7);
    SET v_dias_apl = IFNULL((SELECT valor_numerico FROM parametros_replicacion
                             WHERE nombre_parametro = 'DIAS_RETENCION_EVENTOS_APLICADOS'), 30);
    SET v_limite_bit = v_inicio - INTERVAL v_dias_bit DAY;
    SET v_limite_apl = v_inicio - INTERVAL v_dias_apl DAY;

    -- lista de ids del lote actual
    DROP TEMPORARY TABLE IF EXISTS tmp_purga_ids;
    CREATE TEMPORARY TABLE tmp_purga_ids (id_evento CHAR(36) NOT NULL PRIMARY KEY);

    -- 1) archivar y borrar la bitacora por lotes
    --    (tope de 1000 vueltas para que nunca se quede en un ciclo infinito)
    lotes: LOOP
        TRUNCATE TABLE tmp_purga_ids;

        INSERT INTO tmp_purga_ids (id_evento)
        SELECT id_evento
        FROM   bitacora_replicacion
        WHERE  estado_replicacion = 'APLICADO'
        AND    COALESCE(fecha_aplicacion, fecha_hora_utc) < v_limite_bit
        ORDER  BY orden_evento
        LIMIT  v_lote;

        SET v_filas = ROW_COUNT();
        IF v_filas = 0 OR v_vueltas >= 1000 THEN
            LEAVE lotes;
        END IF;

        START TRANSACTION;
        INSERT INTO bitacora_historico
            (id_evento, orden_evento, id_transaccion, secuencia, tabla_afectada, id_registro,
             tipo_operacion, columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
             fecha_hora_utc, nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva,
             hash_registro, estado_replicacion, intentos_replicacion, proximo_intento,
             procesado_por, fecha_aplicacion, mensaje_error, fecha_archivado)
        SELECT b.id_evento, b.orden_evento, b.id_transaccion, b.secuencia, b.tabla_afectada, b.id_registro,
               b.tipo_operacion, b.columnas_modificadas, b.datos_anteriores_json, b.datos_nuevos_json,
               b.fecha_hora_utc, b.nodo_origen, b.usuario_bd, b.ip_origen, b.version_anterior, b.version_nueva,
               b.hash_registro, b.estado_replicacion, b.intentos_replicacion, b.proximo_intento,
               b.procesado_por, b.fecha_aplicacion, b.mensaje_error, UTC_TIMESTAMP(6)
        FROM   bitacora_replicacion b
        JOIN   tmp_purga_ids t ON t.id_evento = b.id_evento;

        -- se vuelve a pedir APLICADO por si un job lo cambio entre medio
        DELETE b
        FROM   bitacora_replicacion b
        JOIN   tmp_purga_ids t ON t.id_evento = b.id_evento
        WHERE  b.estado_replicacion = 'APLICADO';

        SET v_archivadas = v_archivadas + ROW_COUNT();
        COMMIT;

        SET v_vueltas = v_vueltas + 1;
    END LOOP lotes;

    -- 2) eventos_aplicados viejos (no hace falta archivarlos)
    SET v_vueltas = 0;
    aplicados: LOOP
        DELETE FROM eventos_aplicados
        WHERE  fecha_aplicacion < v_limite_apl
        LIMIT  v_lote;

        SET v_filas = ROW_COUNT();
        COMMIT;
        SET v_borradas_apl = v_borradas_apl + v_filas;
        SET v_vueltas = v_vueltas + 1;
        IF v_filas = 0 OR v_vueltas >= 1000 THEN
            LEAVE aplicados;
        END IF;
    END LOOP aplicados;

    DROP TEMPORARY TABLE IF EXISTS tmp_purga_ids;

    -- 3) anotar la corrida
    INSERT INTO log_tareas_locales
        (tarea, inicio_utc, fin_utc, filas_archivadas, filas_borradas, resultado, mensaje)
    VALUES ('PURGA_BITACORA', v_inicio, UTC_TIMESTAMP(6), v_archivadas, v_borradas_apl, 'OK',
            CONCAT('Bitacora: APLICADO antes de ', v_limite_bit,
                   '. eventos_aplicados: antes de ', v_limite_apl));
    COMMIT;

    DO RELEASE_LOCK('flotamax.purga_bitacora');
END purga$$

DELIMITER ;


-- ---------------------------------------------------------------------
-- 4. EVENT: todos los dias a las 08:00 UTC (02:00 hora de Honduras),
-- la hora con menos movimiento. Para probarlo sin esperar:
--     CALL sp_purgar_bitacora(1000);
-- ---------------------------------------------------------------------
DROP EVENT IF EXISTS ev_purga_bitacora;

CREATE EVENT ev_purga_bitacora
ON SCHEDULE EVERY 1 DAY
STARTS TIMESTAMP(UTC_DATE() + INTERVAL 1 DAY, '08:00:00')
ON COMPLETION PRESERVE
ENABLE
COMMENT 'Archiva los eventos APLICADO de mas de 7 dias y limpia eventos_aplicados'
DO CALL sp_purgar_bitacora(1000);


-- ---------------------------------------------------------------------
-- 5. PERMISOS
-- repl_mysql (el job de Oracle) solo consulta el historico y el log, para
-- que la interfaz pueda mostrarlos por el database link. No borra nada.
-- ---------------------------------------------------------------------
GRANT SELECT ON flotamax.bitacora_historico TO 'repl_mysql'@'%';
GRANT SELECT ON flotamax.log_tareas_locales TO 'repl_mysql'@'%';


-- ---------------------------------------------------------------------
-- 6. REVISION
-- ---------------------------------------------------------------------
-- tiene que decir ON (si dice OFF el EVENT existe pero no corre)
SHOW VARIABLES LIKE 'event_scheduler';

SELECT event_name, status, interval_value, interval_field, starts, last_executed
FROM   information_schema.events
WHERE  event_schema = 'flotamax';
