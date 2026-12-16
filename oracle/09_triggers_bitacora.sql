-- =====================================================================
-- 09_triggers_bitacora.sql  -  RutaSur (Oracle)
-- Triggers que llenan bitacora_replicacion en las 10 tablas.
-- Ejecutar como RUTASUR (dueño de las tablas). Requiere 05_bitacora.sql.
--
-- Por tabla hay 2 triggers (misma lógica que los triggers de MySQL):
--   trg_ver_<tabla>_bu   BEFORE UPDATE: sube version_registro y
--                        fecha_ultima_mod_utc si cambió una columna de negocio.
--   trg_bit_<tabla>_aiud AFTER INSERT/UPDATE/DELETE: escribe en la bitácora.
--
-- Anti-eco: si SESSION_USER = REPLICADOR (los jobs), no se registra nada
-- y no se toca la versión: se conserva la que trae MySQL.
-- JSON: claves = nombres de columna de Oracle; fechas 'YYYY-MM-DDTHH24:MI:SS'
-- (mismo formato que MySQL); la transformación la hace el job, no el trigger.
-- Los 20 triggers siguen el mismo patrón; las columnas de cada uno salen de
-- 02_tablas.sql.
-- =====================================================================
SET DEFINE OFF
SET SQLBLANKLINES ON

CREATE OR REPLACE PACKAGE pkg_bitacora AS
  -- TRUE si el cambio lo hace el usuario de replicación (anti-eco)
  FUNCTION es_replicacion RETURN BOOLEAN;
  -- TRUE si dos valores son distintos, tratando NULL como valor
  -- (DECODE no se puede usar en PL/SQL, solo dentro de SQL)
  FUNCTION distinto(a IN VARCHAR2, b IN VARCHAR2) RETURN BOOLEAN;
  FUNCTION distinto(a IN NUMBER,   b IN NUMBER)   RETURN BOOLEAN;
  FUNCTION distinto(a IN DATE,     b IN DATE)     RETURN BOOLEAN;
  -- Inserta un evento; agrupa por transacción (id_transaccion + secuencia)
  PROCEDURE registrar(p_tabla       IN VARCHAR2,
                      p_id_registro IN VARCHAR2,
                      p_operacion   IN VARCHAR2,
                      p_columnas    IN VARCHAR2,
                      p_antes       IN VARCHAR2,
                      p_despues     IN VARCHAR2,
                      p_ver_ant     IN NUMBER,
                      p_ver_nueva   IN NUMBER);
END pkg_bitacora;
/

CREATE OR REPLACE PACKAGE BODY pkg_bitacora AS
  -- Estado por sesión: transacción local actual y su UUID
  g_trx_local VARCHAR2(100);
  g_id_trx    VARCHAR2(36);
  g_secuencia NUMBER := 0;

  FUNCTION nuevo_uuid RETURN VARCHAR2 IS
  BEGIN
    RETURN LOWER(REGEXP_REPLACE(RAWTOHEX(SYS_GUID()),
           '^(.{8})(.{4})(.{4})(.{4})(.{12})$', '\1-\2-\3-\4-\5'));
  END nuevo_uuid;

  FUNCTION es_replicacion RETURN BOOLEAN IS
  BEGIN
    RETURN SYS_CONTEXT('USERENV', 'SESSION_USER') = 'REPLICADOR';
  END es_replicacion;

  FUNCTION distinto(a IN VARCHAR2, b IN VARCHAR2) RETURN BOOLEAN IS
  BEGIN
    IF a IS NULL AND b IS NULL THEN
      RETURN FALSE;
    ELSIF a IS NULL OR b IS NULL THEN
      RETURN TRUE;
    END IF;
    RETURN a <> b;
  END distinto;

  FUNCTION distinto(a IN NUMBER, b IN NUMBER) RETURN BOOLEAN IS
  BEGIN
    IF a IS NULL AND b IS NULL THEN
      RETURN FALSE;
    ELSIF a IS NULL OR b IS NULL THEN
      RETURN TRUE;
    END IF;
    RETURN a <> b;
  END distinto;

  FUNCTION distinto(a IN DATE, b IN DATE) RETURN BOOLEAN IS
  BEGIN
    IF a IS NULL AND b IS NULL THEN
      RETURN FALSE;
    ELSIF a IS NULL OR b IS NULL THEN
      RETURN TRUE;
    END IF;
    RETURN a <> b;
  END distinto;

  PROCEDURE registrar(p_tabla       IN VARCHAR2,
                      p_id_registro IN VARCHAR2,
                      p_operacion   IN VARCHAR2,
                      p_columnas    IN VARCHAR2,
                      p_antes       IN VARCHAR2,
                      p_despues     IN VARCHAR2,
                      p_ver_ant     IN NUMBER,
                      p_ver_nueva   IN NUMBER) IS
    v_trx  VARCHAR2(100);
    v_hash VARCHAR2(64);
  BEGIN
    IF es_replicacion THEN
      RETURN;
    END IF;
    -- un UPDATE que no cambió columnas de negocio no se registra
    IF p_operacion = 'UPDATE' AND (p_columnas IS NULL OR p_columnas = '[]') THEN
      RETURN;
    END IF;
    -- misma transacción local = mismo id_transaccion, secuencia creciente
    v_trx := DBMS_TRANSACTION.LOCAL_TRANSACTION_ID;
    IF g_trx_local IS NULL OR v_trx IS NULL OR v_trx <> g_trx_local THEN
      g_trx_local := v_trx;
      g_id_trx    := nuevo_uuid;
      g_secuencia := 0;
    END IF;
    g_secuencia := g_secuencia + 1;

    SELECT LOWER(RAWTOHEX(STANDARD_HASH(COALESCE(p_despues, p_antes), 'SHA256')))
      INTO v_hash FROM dual;

    INSERT INTO bitacora_replicacion
      (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
       columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
       nodo_origen, usuario_bd, version_anterior, version_nueva, hash_registro)
    VALUES
      (g_id_trx, g_secuencia, p_tabla, p_id_registro, p_operacion,
       p_columnas, p_antes, p_despues,
       'ORACLE', SYS_CONTEXT('USERENV', 'SESSION_USER'), p_ver_ant, p_ver_nueva, v_hash);
  END registrar;
END pkg_bitacora;
/
SHOW ERRORS PACKAGE BODY pkg_bitacora


-- ---------------------------------------------------------------------
-- cliente_renta
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_cliente_renta_bu
BEFORE UPDATE ON cliente_renta
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.nombre_completo, :NEW.nombre_completo)
         OR pkg_bitacora.distinto(:OLD.tipo_documento, :NEW.tipo_documento)
         OR pkg_bitacora.distinto(:OLD.num_documento, :NEW.num_documento)
         OR pkg_bitacora.distinto(:OLD.telefono, :NEW.telefono)
         OR pkg_bitacora.distinto(:OLD.correo, :NEW.correo)
         OR pkg_bitacora.distinto(:OLD.pais_origen, :NEW.pais_origen)
         OR pkg_bitacora.distinto(:OLD.licencia_vigente, :NEW.licencia_vigente)
         OR pkg_bitacora.distinto(:OLD.fecha_registro, :NEW.fecha_registro)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_cliente_renta_aiud
AFTER INSERT OR UPDATE OR DELETE ON cliente_renta
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_cliente' VALUE :NEW.id_cliente,
             'nombre_completo' VALUE :NEW.nombre_completo,
             'tipo_documento' VALUE :NEW.tipo_documento,
             'num_documento' VALUE :NEW.num_documento,
             'telefono' VALUE :NEW.telefono,
             'correo' VALUE :NEW.correo,
             'pais_origen' VALUE :NEW.pais_origen,
             'licencia_vigente' VALUE :NEW.licencia_vigente,
             'fecha_registro' VALUE TO_CHAR(:NEW.fecha_registro, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_cliente' VALUE :OLD.id_cliente,
             'nombre_completo' VALUE :OLD.nombre_completo,
             'tipo_documento' VALUE :OLD.tipo_documento,
             'num_documento' VALUE :OLD.num_documento,
             'telefono' VALUE :OLD.telefono,
             'correo' VALUE :OLD.correo,
             'pais_origen' VALUE :OLD.pais_origen,
             'licencia_vigente' VALUE :OLD.licencia_vigente,
             'fecha_registro' VALUE TO_CHAR(:OLD.fecha_registro, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.nombre_completo, :NEW.nombre_completo) THEN '"nombre_completo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.tipo_documento, :NEW.tipo_documento) THEN '"tipo_documento",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.num_documento, :NEW.num_documento) THEN '"num_documento",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.telefono, :NEW.telefono) THEN '"telefono",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.correo, :NEW.correo) THEN '"correo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.pais_origen, :NEW.pais_origen) THEN '"pais_origen",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.licencia_vigente, :NEW.licencia_vigente) THEN '"licencia_vigente",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.fecha_registro, :NEW.fecha_registro) THEN '"fecha_registro",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'cliente_renta',
    TO_CHAR(NVL(:NEW.id_cliente, :OLD.id_cliente)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- sucursal
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_sucursal_bu
BEFORE UPDATE ON sucursal
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.nombre_sucursal, :NEW.nombre_sucursal)
         OR pkg_bitacora.distinto(:OLD.ciudad, :NEW.ciudad)
         OR pkg_bitacora.distinto(:OLD.pais, :NEW.pais)
         OR pkg_bitacora.distinto(:OLD.tipo_sucursal, :NEW.tipo_sucursal)
         OR pkg_bitacora.distinto(:OLD.capacidad_vehiculos, :NEW.capacidad_vehiculos)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_sucursal_aiud
AFTER INSERT OR UPDATE OR DELETE ON sucursal
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_sucursal' VALUE :NEW.id_sucursal,
             'nombre_sucursal' VALUE :NEW.nombre_sucursal,
             'ciudad' VALUE :NEW.ciudad,
             'pais' VALUE :NEW.pais,
             'tipo_sucursal' VALUE :NEW.tipo_sucursal,
             'capacidad_vehiculos' VALUE :NEW.capacidad_vehiculos,
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_sucursal' VALUE :OLD.id_sucursal,
             'nombre_sucursal' VALUE :OLD.nombre_sucursal,
             'ciudad' VALUE :OLD.ciudad,
             'pais' VALUE :OLD.pais,
             'tipo_sucursal' VALUE :OLD.tipo_sucursal,
             'capacidad_vehiculos' VALUE :OLD.capacidad_vehiculos,
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.nombre_sucursal, :NEW.nombre_sucursal) THEN '"nombre_sucursal",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.ciudad, :NEW.ciudad) THEN '"ciudad",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.pais, :NEW.pais) THEN '"pais",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.tipo_sucursal, :NEW.tipo_sucursal) THEN '"tipo_sucursal",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.capacidad_vehiculos, :NEW.capacidad_vehiculos) THEN '"capacidad_vehiculos",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'sucursal',
    TO_CHAR(NVL(:NEW.id_sucursal, :OLD.id_sucursal)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- modelo_vehiculo
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_modelo_vehiculo_bu
BEFORE UPDATE ON modelo_vehiculo
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.marca, :NEW.marca)
         OR pkg_bitacora.distinto(:OLD.modelo, :NEW.modelo)
         OR pkg_bitacora.distinto(:OLD.categoria, :NEW.categoria)
         OR pkg_bitacora.distinto(:OLD.capacidad_pasajeros, :NEW.capacidad_pasajeros)
         OR pkg_bitacora.distinto(:OLD.tarifa_diaria, :NEW.tarifa_diaria)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_modelo_vehiculo_aiud
AFTER INSERT OR UPDATE OR DELETE ON modelo_vehiculo
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_modelo' VALUE :NEW.id_modelo,
             'marca' VALUE :NEW.marca,
             'modelo' VALUE :NEW.modelo,
             'categoria' VALUE :NEW.categoria,
             'capacidad_pasajeros' VALUE :NEW.capacidad_pasajeros,
             'tarifa_diaria' VALUE :NEW.tarifa_diaria,
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_modelo' VALUE :OLD.id_modelo,
             'marca' VALUE :OLD.marca,
             'modelo' VALUE :OLD.modelo,
             'categoria' VALUE :OLD.categoria,
             'capacidad_pasajeros' VALUE :OLD.capacidad_pasajeros,
             'tarifa_diaria' VALUE :OLD.tarifa_diaria,
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.marca, :NEW.marca) THEN '"marca",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.modelo, :NEW.modelo) THEN '"modelo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.categoria, :NEW.categoria) THEN '"categoria",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.capacidad_pasajeros, :NEW.capacidad_pasajeros) THEN '"capacidad_pasajeros",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.tarifa_diaria, :NEW.tarifa_diaria) THEN '"tarifa_diaria",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'modelo_vehiculo',
    TO_CHAR(NVL(:NEW.id_modelo, :OLD.id_modelo)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- vehiculo
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_vehiculo_bu
BEFORE UPDATE ON vehiculo
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.placa, :NEW.placa)
         OR pkg_bitacora.distinto(:OLD.vin, :NEW.vin)
         OR pkg_bitacora.distinto(:OLD.id_modelo, :NEW.id_modelo)
         OR pkg_bitacora.distinto(:OLD.anio, :NEW.anio)
         OR pkg_bitacora.distinto(:OLD.kilometraje, :NEW.kilometraje)
         OR pkg_bitacora.distinto(:OLD.transmision_automatica, :NEW.transmision_automatica)
         OR pkg_bitacora.distinto(:OLD.estado_operacion, :NEW.estado_operacion)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_vehiculo_aiud
AFTER INSERT OR UPDATE OR DELETE ON vehiculo
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_vehiculo' VALUE :NEW.id_vehiculo,
             'placa' VALUE :NEW.placa,
             'vin' VALUE :NEW.vin,
             'id_modelo' VALUE :NEW.id_modelo,
             'anio' VALUE :NEW.anio,
             'kilometraje' VALUE :NEW.kilometraje,
             'transmision_automatica' VALUE :NEW.transmision_automatica,
             'estado_operacion' VALUE :NEW.estado_operacion,
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_vehiculo' VALUE :OLD.id_vehiculo,
             'placa' VALUE :OLD.placa,
             'vin' VALUE :OLD.vin,
             'id_modelo' VALUE :OLD.id_modelo,
             'anio' VALUE :OLD.anio,
             'kilometraje' VALUE :OLD.kilometraje,
             'transmision_automatica' VALUE :OLD.transmision_automatica,
             'estado_operacion' VALUE :OLD.estado_operacion,
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.placa, :NEW.placa) THEN '"placa",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.vin, :NEW.vin) THEN '"vin",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.id_modelo, :NEW.id_modelo) THEN '"id_modelo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.anio, :NEW.anio) THEN '"anio",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.kilometraje, :NEW.kilometraje) THEN '"kilometraje",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.transmision_automatica, :NEW.transmision_automatica) THEN '"transmision_automatica",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.estado_operacion, :NEW.estado_operacion) THEN '"estado_operacion",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'vehiculo',
    TO_CHAR(NVL(:NEW.id_vehiculo, :OLD.id_vehiculo)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- ubicacion_vehiculo
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_ubicacion_vehiculo_bu
BEFORE UPDATE ON ubicacion_vehiculo
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo)
         OR pkg_bitacora.distinto(:OLD.id_sucursal, :NEW.id_sucursal)
         OR pkg_bitacora.distinto(:OLD.nivel_combustible, :NEW.nivel_combustible)
         OR pkg_bitacora.distinto(:OLD.fecha_actualizacion, :NEW.fecha_actualizacion)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_ubicacion_vehiculo_aiud
AFTER INSERT OR UPDATE OR DELETE ON ubicacion_vehiculo
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_ubicacion' VALUE :NEW.id_ubicacion,
             'id_vehiculo' VALUE :NEW.id_vehiculo,
             'id_sucursal' VALUE :NEW.id_sucursal,
             'nivel_combustible' VALUE :NEW.nivel_combustible,
             'fecha_actualizacion' VALUE TO_CHAR(:NEW.fecha_actualizacion, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_ubicacion' VALUE :OLD.id_ubicacion,
             'id_vehiculo' VALUE :OLD.id_vehiculo,
             'id_sucursal' VALUE :OLD.id_sucursal,
             'nivel_combustible' VALUE :OLD.nivel_combustible,
             'fecha_actualizacion' VALUE TO_CHAR(:OLD.fecha_actualizacion, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo) THEN '"id_vehiculo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.id_sucursal, :NEW.id_sucursal) THEN '"id_sucursal",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.nivel_combustible, :NEW.nivel_combustible) THEN '"nivel_combustible",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.fecha_actualizacion, :NEW.fecha_actualizacion) THEN '"fecha_actualizacion",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'ubicacion_vehiculo',
    TO_CHAR(NVL(:NEW.id_ubicacion, :OLD.id_ubicacion)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- contrato_renta
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_contrato_renta_bu
BEFORE UPDATE ON contrato_renta
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.id_cliente, :NEW.id_cliente)
         OR pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo)
         OR pkg_bitacora.distinto(:OLD.sucursal_retiro, :NEW.sucursal_retiro)
         OR pkg_bitacora.distinto(:OLD.sucursal_devolucion, :NEW.sucursal_devolucion)
         OR pkg_bitacora.distinto(:OLD.fecha_inicio, :NEW.fecha_inicio)
         OR pkg_bitacora.distinto(:OLD.fecha_fin, :NEW.fecha_fin)
         OR pkg_bitacora.distinto(:OLD.estado_contrato, :NEW.estado_contrato)
         OR pkg_bitacora.distinto(:OLD.prioridad, :NEW.prioridad)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_contrato_renta_aiud
AFTER INSERT OR UPDATE OR DELETE ON contrato_renta
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_contrato' VALUE :NEW.id_contrato,
             'id_cliente' VALUE :NEW.id_cliente,
             'id_vehiculo' VALUE :NEW.id_vehiculo,
             'sucursal_retiro' VALUE :NEW.sucursal_retiro,
             'sucursal_devolucion' VALUE :NEW.sucursal_devolucion,
             'fecha_inicio' VALUE TO_CHAR(:NEW.fecha_inicio, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'fecha_fin' VALUE TO_CHAR(:NEW.fecha_fin, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'estado_contrato' VALUE :NEW.estado_contrato,
             'prioridad' VALUE :NEW.prioridad,
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_contrato' VALUE :OLD.id_contrato,
             'id_cliente' VALUE :OLD.id_cliente,
             'id_vehiculo' VALUE :OLD.id_vehiculo,
             'sucursal_retiro' VALUE :OLD.sucursal_retiro,
             'sucursal_devolucion' VALUE :OLD.sucursal_devolucion,
             'fecha_inicio' VALUE TO_CHAR(:OLD.fecha_inicio, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'fecha_fin' VALUE TO_CHAR(:OLD.fecha_fin, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'estado_contrato' VALUE :OLD.estado_contrato,
             'prioridad' VALUE :OLD.prioridad,
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.id_cliente, :NEW.id_cliente) THEN '"id_cliente",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo) THEN '"id_vehiculo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.sucursal_retiro, :NEW.sucursal_retiro) THEN '"sucursal_retiro",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.sucursal_devolucion, :NEW.sucursal_devolucion) THEN '"sucursal_devolucion",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.fecha_inicio, :NEW.fecha_inicio) THEN '"fecha_inicio",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.fecha_fin, :NEW.fecha_fin) THEN '"fecha_fin",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.estado_contrato, :NEW.estado_contrato) THEN '"estado_contrato",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.prioridad, :NEW.prioridad) THEN '"prioridad",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'contrato_renta',
    TO_CHAR(NVL(:NEW.id_contrato, :OLD.id_contrato)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- factura
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_factura_bu
BEFORE UPDATE ON factura
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.id_contrato, :NEW.id_contrato)
         OR pkg_bitacora.distinto(:OLD.fecha_emision, :NEW.fecha_emision)
         OR pkg_bitacora.distinto(:OLD.subtotal, :NEW.subtotal)
         OR pkg_bitacora.distinto(:OLD.isv, :NEW.isv)
         OR pkg_bitacora.distinto(:OLD.total, :NEW.total)
         OR pkg_bitacora.distinto(:OLD.observaciones, :NEW.observaciones)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_factura_aiud
AFTER INSERT OR UPDATE OR DELETE ON factura
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_factura' VALUE :NEW.id_factura,
             'id_contrato' VALUE :NEW.id_contrato,
             'fecha_emision' VALUE TO_CHAR(:NEW.fecha_emision, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'subtotal' VALUE :NEW.subtotal,
             'isv' VALUE :NEW.isv,
             'total' VALUE :NEW.total,
             'observaciones' VALUE :NEW.observaciones,
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_factura' VALUE :OLD.id_factura,
             'id_contrato' VALUE :OLD.id_contrato,
             'fecha_emision' VALUE TO_CHAR(:OLD.fecha_emision, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'subtotal' VALUE :OLD.subtotal,
             'isv' VALUE :OLD.isv,
             'total' VALUE :OLD.total,
             'observaciones' VALUE :OLD.observaciones,
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.id_contrato, :NEW.id_contrato) THEN '"id_contrato",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.fecha_emision, :NEW.fecha_emision) THEN '"fecha_emision",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.subtotal, :NEW.subtotal) THEN '"subtotal",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.isv, :NEW.isv) THEN '"isv",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.total, :NEW.total) THEN '"total",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.observaciones, :NEW.observaciones) THEN '"observaciones",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'factura',
    TO_CHAR(NVL(:NEW.id_factura, :OLD.id_factura)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- servicio_renta
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_servicio_renta_bu
BEFORE UPDATE ON servicio_renta
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.descripcion, :NEW.descripcion)
         OR pkg_bitacora.distinto(:OLD.costo_diario, :NEW.costo_diario)
         OR pkg_bitacora.distinto(:OLD.requiere_autorizacion, :NEW.requiere_autorizacion)
         OR pkg_bitacora.distinto(:OLD.tipo_servicio, :NEW.tipo_servicio)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_servicio_renta_aiud
AFTER INSERT OR UPDATE OR DELETE ON servicio_renta
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_servicio' VALUE :NEW.id_servicio,
             'descripcion' VALUE :NEW.descripcion,
             'costo_diario' VALUE :NEW.costo_diario,
             'requiere_autorizacion' VALUE :NEW.requiere_autorizacion,
             'tipo_servicio' VALUE :NEW.tipo_servicio,
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_servicio' VALUE :OLD.id_servicio,
             'descripcion' VALUE :OLD.descripcion,
             'costo_diario' VALUE :OLD.costo_diario,
             'requiere_autorizacion' VALUE :OLD.requiere_autorizacion,
             'tipo_servicio' VALUE :OLD.tipo_servicio,
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.descripcion, :NEW.descripcion) THEN '"descripcion",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.costo_diario, :NEW.costo_diario) THEN '"costo_diario",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.requiere_autorizacion, :NEW.requiere_autorizacion) THEN '"requiere_autorizacion",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.tipo_servicio, :NEW.tipo_servicio) THEN '"tipo_servicio",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'servicio_renta',
    TO_CHAR(NVL(:NEW.id_servicio, :OLD.id_servicio)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- detalle_factura
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_detalle_factura_bu
BEFORE UPDATE ON detalle_factura
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.dias, :NEW.dias)
         OR pkg_bitacora.distinto(:OLD.subtotal, :NEW.subtotal)
         OR pkg_bitacora.distinto(:OLD.aplica_isv, :NEW.aplica_isv)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_detalle_factura_aiud
AFTER INSERT OR UPDATE OR DELETE ON detalle_factura
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_factura' VALUE :NEW.id_factura,
             'id_servicio' VALUE :NEW.id_servicio,
             'dias' VALUE :NEW.dias,
             'subtotal' VALUE :NEW.subtotal,
             'aplica_isv' VALUE :NEW.aplica_isv,
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_factura' VALUE :OLD.id_factura,
             'id_servicio' VALUE :OLD.id_servicio,
             'dias' VALUE :OLD.dias,
             'subtotal' VALUE :OLD.subtotal,
             'aplica_isv' VALUE :OLD.aplica_isv,
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.dias, :NEW.dias) THEN '"dias",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.subtotal, :NEW.subtotal) THEN '"subtotal",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.aplica_isv, :NEW.aplica_isv) THEN '"aplica_isv",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'detalle_factura',
    TO_CHAR(NVL(:NEW.id_factura, :OLD.id_factura)) || '-' || TO_CHAR(NVL(:NEW.id_servicio, :OLD.id_servicio)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- traslado_vehiculo
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_ver_traslado_vehiculo_bu
BEFORE UPDATE ON traslado_vehiculo
FOR EACH ROW
BEGIN
  IF NOT pkg_bitacora.es_replicacion
     AND (pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo)
         OR pkg_bitacora.distinto(:OLD.sucursal_origen, :NEW.sucursal_origen)
         OR pkg_bitacora.distinto(:OLD.sucursal_destino, :NEW.sucursal_destino)
         OR pkg_bitacora.distinto(:OLD.km_recorridos, :NEW.km_recorridos)
         OR pkg_bitacora.distinto(:OLD.motivo, :NEW.motivo)
         OR pkg_bitacora.distinto(:OLD.fecha_traslado, :NEW.fecha_traslado)
         OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado)) THEN
    :NEW.version_registro     := :OLD.version_registro + 1;
    :NEW.fecha_ultima_mod_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_bit_traslado_vehiculo_aiud
AFTER INSERT OR UPDATE OR DELETE ON traslado_vehiculo
FOR EACH ROW
DECLARE
  v_antes   VARCHAR2(4000);
  v_despues VARCHAR2(4000);
  v_cols    VARCHAR2(1000);
BEGIN
  IF pkg_bitacora.es_replicacion THEN
    RETURN;
  END IF;
  IF INSERTING OR UPDATING THEN
    SELECT JSON_OBJECT(
             'id_traslado' VALUE :NEW.id_traslado,
             'id_vehiculo' VALUE :NEW.id_vehiculo,
             'sucursal_origen' VALUE :NEW.sucursal_origen,
             'sucursal_destino' VALUE :NEW.sucursal_destino,
             'km_recorridos' VALUE :NEW.km_recorridos,
             'motivo' VALUE :NEW.motivo,
             'fecha_traslado' VALUE TO_CHAR(:NEW.fecha_traslado, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'version_registro' VALUE :NEW.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:NEW.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :NEW.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_despues FROM dual;
  END IF;
  IF UPDATING OR DELETING THEN
    SELECT JSON_OBJECT(
             'id_traslado' VALUE :OLD.id_traslado,
             'id_vehiculo' VALUE :OLD.id_vehiculo,
             'sucursal_origen' VALUE :OLD.sucursal_origen,
             'sucursal_destino' VALUE :OLD.sucursal_destino,
             'km_recorridos' VALUE :OLD.km_recorridos,
             'motivo' VALUE :OLD.motivo,
             'fecha_traslado' VALUE TO_CHAR(:OLD.fecha_traslado, 'YYYY-MM-DD"T"HH24:MI:SS'),
             'version_registro' VALUE :OLD.version_registro,
             'fecha_ultima_mod_utc' VALUE TO_CHAR(:OLD.fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
             'eliminado' VALUE :OLD.eliminado
             RETURNING VARCHAR2(4000))
      INTO v_antes FROM dual;
  END IF;
  IF UPDATING THEN
    v_cols := '[' || RTRIM(CASE WHEN pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo) THEN '"id_vehiculo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.sucursal_origen, :NEW.sucursal_origen) THEN '"sucursal_origen",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.sucursal_destino, :NEW.sucursal_destino) THEN '"sucursal_destino",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.km_recorridos, :NEW.km_recorridos) THEN '"km_recorridos",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.motivo, :NEW.motivo) THEN '"motivo",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.fecha_traslado, :NEW.fecha_traslado) THEN '"fecha_traslado",' END
                || CASE WHEN pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado) THEN '"eliminado",' END, ',') || ']';
  END IF;
  pkg_bitacora.registrar(
    'traslado_vehiculo',
    TO_CHAR(NVL(:NEW.id_traslado, :OLD.id_traslado)),
    CASE WHEN INSERTING THEN 'INSERT' WHEN UPDATING THEN 'UPDATE' ELSE 'DELETE' END,
    v_cols, v_antes, v_despues,
    CASE WHEN INSERTING THEN NULL ELSE :OLD.version_registro END,
    CASE WHEN DELETING  THEN NULL ELSE :NEW.version_registro END);
END;
/

-- ---------------------------------------------------------------------
-- Verificación: 20 triggers ENABLED y sin errores
-- ---------------------------------------------------------------------
SELECT trigger_name, table_name, status FROM user_triggers
 WHERE trigger_name LIKE 'TRG_VER_%' OR trigger_name LIKE 'TRG_BIT_%'
 ORDER BY table_name, trigger_name;
SELECT name, type, line, text FROM user_errors
 WHERE name LIKE 'TRG_%' OR name = 'PKG_BITACORA';
