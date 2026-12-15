-- =====================================================================
-- 11_pkg_replicacion.sql  -  RutaSur (Oracle)
-- Motor de replicación. Lo llaman los jobs (archivo 12).
--   procesar_envio     : bitácora de Oracle  -> tablas de MySQL
--   procesar_recepcion : bitácora de MySQL   -> tablas de Oracle
--   probar_conversion  : prueba una transformación suelta
-- Ejecutar como REPLICADOR (dueño del database link flotamax).
--
-- Reglas que cumple:
--   - Solo columnas_modificadas (más versión y fecha técnica).
--   - Transformaciones con el package de transformación (rutasur.pkg_transformacion)
--     y la tasa/offset leídos de parametros_replicacion.
--   - Idempotencia con eventos_aplicados (no aplica dos veces un evento).
--   - Orden por transacción y por registro: si un evento falla o espera,
--     esperan los siguientes de su transacción y los posteriores del mismo
--     registro (tabla + id_registro), sin sumar intentos. La DLQ no bloquea.
--   - Conflictos: DUPLICIDAD, CONCURRENTE (versión distinta), ELIMINACION
--     (UPDATE sobre tombstone). Quedan en CONFLICTO y se registran en log.
--   - Fallos: reintento con espera 5, 15, 45, 135 s; al quinto intento -> DLQ.
--   - Un DELETE se aplica como borrado lógico (eliminado), nunca físico.
--   - Commits separados para lo local y lo remoto: el gateway (DG4ODBC)
--     no permite modificar Oracle y MySQL en la misma transacción.
-- Todo lo remoto va con SQL dinámico para que el package compile aunque
-- MySQL esté apagado.
-- =====================================================================
SET DEFINE OFF
SET SQLBLANKLINES ON

CREATE OR REPLACE PACKAGE pkg_replicacion AS
  c_envio     CONSTANT VARCHAR2(12) := 'ORA_A_MYSQL';
  c_recepcion CONSTANT VARCHAR2(12) := 'MYSQL_A_ORA';

  PROCEDURE procesar_envio    (p_job IN VARCHAR2 DEFAULT 'MANUAL', p_lote IN PLS_INTEGER DEFAULT 50);
  PROCEDURE procesar_recepcion(p_job IN VARCHAR2 DEFAULT 'MANUAL', p_lote IN PLS_INTEGER DEFAULT 50);

  -- Ej.: SELECT pkg_replicacion.probar_conversion('vehiculo','placa','PCB1234','ORA_A_MYSQL') FROM dual;
  FUNCTION probar_conversion(p_tabla_oracle   IN VARCHAR2,
                             p_columna_oracle IN VARCHAR2,
                             p_valor          IN VARCHAR2,
                             p_direccion      IN VARCHAR2) RETURN VARCHAR2;
END pkg_replicacion;
/

CREATE OR REPLACE PACKAGE BODY pkg_replicacion AS

  c_link          CONSTANT VARCHAR2(30) := 'flotamax';
  c_lease_min     CONSTANT NUMBER       := 5;   -- minutos que un job "reserva" un evento
  -- Si el gateway no acepta binds TIMESTAMP, poner TRUE (se manda como DATE)
  c_ts_como_fecha CONSTANT BOOLEAN      := FALSE;

  -- valor ya convertido, con su tipo: N número, V texto, D fecha, T timestamp
  TYPE t_valor IS RECORD (tipo CHAR(1), n NUMBER, v VARCHAR2(4000), d DATE, ts TIMESTAMP(6));
  TYPE t_mapa  IS TABLE OF rutasur.mapeo_replicacion%ROWTYPE INDEX BY PLS_INTEGER;
  TYPE t_evento IS RECORD (
    id_evento        VARCHAR2(36),
    id_transaccion   VARCHAR2(36),
    secuencia        NUMBER,
    tabla            VARCHAR2(30),
    id_registro      VARCHAR2(30),
    operacion        VARCHAR2(10),
    columnas         VARCHAR2(4000),     -- en MySQL puede llegar como LONG
    antes            VARCHAR2(32767),    -- en MySQL llega como LONG
    despues          VARCHAR2(32767),
    version_anterior NUMBER,
    version_nueva    NUMBER,
    intentos         NUMBER,
    hash             VARCHAR2(64),
    estado           VARCHAR2(12),
    proximo          DATE);
  TYPE t_eventos IS TABLE OF t_evento INDEX BY PLS_INTEGER;

  g_dir           VARCHAR2(12);
  g_job           VARCHAR2(40);
  g_max_intentos  NUMBER := 5;

  -- ------------------------------------------------------------------
  -- Utilidades
  -- ------------------------------------------------------------------
  FUNCTION ahora RETURN TIMESTAMP IS
  BEGIN
    RETURN SYS_EXTRACT_UTC(SYSTIMESTAMP);
  END ahora;

  FUNCTION ahora_d RETURN DATE IS
  BEGIN
    RETURN CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE);
  END ahora_d;

  -- Log en rutasur.log_replicacion; transacción autónoma: se guarda
  -- aunque el evento haga ROLLBACK
  PROCEDURE escribir_log(p_nivel IN VARCHAR2, p_tipo IN VARCHAR2,
                p_tabla IN VARCHAR2 DEFAULT NULL, p_evento IN VARCHAR2 DEFAULT NULL,
                p_registro IN VARCHAR2 DEFAULT NULL, p_columna IN VARCHAR2 DEFAULT NULL,
                p_original IN VARCHAR2 DEFAULT NULL, p_convertido IN VARCHAR2 DEFAULT NULL,
                p_mensaje IN VARCHAR2 DEFAULT NULL, p_registros IN NUMBER DEFAULT NULL,
                p_ms IN NUMBER DEFAULT NULL) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    INSERT INTO rutasur.log_replicacion
      (nivel, tipo, direccion, job, tabla, id_evento, id_registro, columna,
       valor_original, valor_convertido, mensaje, registros, duracion_ms)
    VALUES
      (p_nivel, p_tipo, g_dir, g_job, p_tabla, p_evento, SUBSTR(p_registro, 1, 30), p_columna,
       SUBSTR(p_original, 1, 400), SUBSTR(p_convertido, 1, 400), SUBSTR(p_mensaje, 1, 1000),
       p_registros, p_ms);
    COMMIT;
  END escribir_log;

  -- Lee tasa, offset y máximo de intentos. Se los pasa al package de
  -- transformación (sus variables públicas) mientras no los cargue por sí mismo.
  PROCEDURE cargar_parametros IS
    v NUMBER;
  BEGIN
    SELECT valor_numerico INTO v FROM rutasur.parametros_replicacion
     WHERE nombre_parametro = 'TASA_HNL_POR_USD';
    rutasur.pkg_transformacion.v_tasa_cambio := v;

    SELECT ABS(valor_numerico) INTO v FROM rutasur.parametros_replicacion
     WHERE nombre_parametro = 'OFFSET_HORAS_UTC';
    rutasur.pkg_transformacion.v_offset_horas := v;

    SELECT valor_numerico INTO g_max_intentos FROM rutasur.parametros_replicacion
     WHERE nombre_parametro = 'MAX_INTENTOS_REPLICACION';
  END cargar_parametros;

  -- Texto <-> número con punto decimal, sin depender del NLS de la sesión
  FUNCTION a_numero(p IN VARCHAR2) RETURN NUMBER IS
  BEGIN
    IF p IS NULL THEN
      RETURN NULL;
    END IF;
    RETURN TO_NUMBER(TRIM(p), '99999999999999999990D9999999999',
                     'NLS_NUMERIC_CHARACTERS=''.,''');
  END a_numero;

  FUNCTION a_texto(p IN NUMBER) RETURN VARCHAR2 IS
  BEGIN
    RETURN TO_CHAR(p, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''');
  END a_texto;

  -- '2026-12-13T08:30:00' (o con espacio) -> DATE
  FUNCTION a_fecha(p IN VARCHAR2) RETURN DATE IS
  BEGIN
    IF p IS NULL THEN
      RETURN NULL;
    END IF;
    RETURN TO_DATE(SUBSTR(REPLACE(p, 'T', ' '), 1, 19), 'YYYY-MM-DD HH24:MI:SS');
  END a_fecha;

  -- '2026-12-13T14:30:00.123456' -> TIMESTAMP
  FUNCTION a_ts(p IN VARCHAR2) RETURN TIMESTAMP IS
    v VARCHAR2(40) := REPLACE(p, 'T', ' ');
  BEGIN
    IF p IS NULL THEN
      RETURN NULL;
    END IF;
    IF INSTR(v, '.') = 0 THEN
      v := v || '.0';
    END IF;
    RETURN TO_TIMESTAMP(v, 'YYYY-MM-DD HH24:MI:SS.FF');
  END a_ts;

  FUNCTION es_verdad(p IN VARCHAR2) RETURN BOOLEAN IS
  BEGIN
    RETURN UPPER(TRIM(p)) IN ('S', '1', 'TRUE', 'Y');
  END es_verdad;

  -- Valor de una clave del JSON como texto (NULL si no viene)
  FUNCTION json_valor(p_obj IN JSON_OBJECT_T, p_clave IN VARCHAR2) RETURN VARCHAR2 IS
    e JSON_ELEMENT_T;
  BEGIN
    IF p_obj IS NULL OR NOT p_obj.has(p_clave) THEN
      RETURN NULL;
    END IF;
    e := p_obj.get(p_clave);
    IF e IS NULL OR e.is_null THEN
      RETURN NULL;
    ELSIF e.is_string THEN
      RETURN p_obj.get_string(p_clave);
    ELSIF e.is_boolean THEN
      RETURN CASE WHEN p_obj.get_boolean(p_clave) THEN '1' ELSE '0' END;
    END IF;
    RETURN e.to_string;
  END json_valor;

  -- Nombre de columna/tabla según el lado: MySQL va entre comillas y en minúscula
  FUNCTION obj(p_nombre IN VARCHAR2, p_remoto IN BOOLEAN) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE WHEN p_remoto THEN '"' || p_nombre || '"' ELSE p_nombre END;
  END obj;

  FUNCTION tabla_sql(p_tabla IN VARCHAR2, p_remoto IN BOOLEAN) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE WHEN p_remoto THEN '"' || p_tabla || '"@' || c_link
                ELSE 'rutasur.' || p_tabla END;
  END tabla_sql;

  FUNCTION val_n(p IN NUMBER) RETURN t_valor IS
    r t_valor;
  BEGIN
    r.tipo := 'N';
    r.n := p;
    RETURN r;
  END val_n;

  FUNCTION val_v(p IN VARCHAR2) RETURN t_valor IS
    r t_valor;
  BEGIN
    r.tipo := 'V';
    r.v := p;
    RETURN r;
  END val_v;

  FUNCTION val_t(p IN TIMESTAMP) RETURN t_valor IS
    r t_valor;
  BEGIN
    r.tipo := 'T';
    r.ts := p;
    RETURN r;
  END val_t;

  FUNCTION como_texto(p IN t_valor) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE p.tipo
             WHEN 'N' THEN a_texto(p.n)
             WHEN 'D' THEN TO_CHAR(p.d, 'YYYY-MM-DD HH24:MI:SS')
             WHEN 'T' THEN TO_CHAR(p.ts, 'YYYY-MM-DD HH24:MI:SS.FF6')
             ELSE p.v
           END;
  END como_texto;

  -- Enlaza un valor con su tipo en un cursor de DBMS_SQL
  PROCEDURE enlazar(c IN INTEGER, p_nombre IN VARCHAR2, p IN t_valor, p_remoto IN BOOLEAN) IS
  BEGIN
    CASE p.tipo
      WHEN 'N' THEN DBMS_SQL.BIND_VARIABLE(c, p_nombre, p.n);
      WHEN 'D' THEN DBMS_SQL.BIND_VARIABLE(c, p_nombre, p.d);
      WHEN 'T' THEN
        IF p_remoto AND c_ts_como_fecha THEN
          DBMS_SQL.BIND_VARIABLE(c, p_nombre, CAST(p.ts AS DATE));
        ELSE
          DBMS_SQL.BIND_VARIABLE(c, p_nombre, p.ts);
        END IF;
      ELSE DBMS_SQL.BIND_VARIABLE(c, p_nombre, p.v, 4000);
    END CASE;
  END enlazar;

  FUNCTION cargar_mapa(p_tabla IN VARCHAR2, p_es_mysql IN BOOLEAN) RETURN t_mapa IS
    m t_mapa;
  BEGIN
    IF p_es_mysql THEN
      SELECT * BULK COLLECT INTO m FROM rutasur.mapeo_replicacion
       WHERE tabla_mysql = p_tabla ORDER BY orden;
    ELSE
      SELECT * BULK COLLECT INTO m FROM rutasur.mapeo_replicacion
       WHERE tabla_oracle = p_tabla ORDER BY orden;
    END IF;
    IF m.COUNT = 0 THEN
      RAISE_APPLICATION_ERROR(-20101, 'Tabla sin mapeo: ' || p_tabla);
    END IF;
    RETURN m;
  END cargar_mapa;

  -- ------------------------------------------------------------------
  -- Transformación de una columna (dirección en g_dir).
  -- Recibe el valor del JSON de origen y devuelve el valor de destino.
  -- Si se pierde información (truncado, redondeo, rango) lo deja en log.
  -- ------------------------------------------------------------------
  FUNCTION convertir(p_m IN rutasur.mapeo_replicacion%ROWTYPE, p_txt IN VARCHAR2,
                     p_tabla IN VARCHAR2, p_evento IN VARCHAR2, p_registro IN VARCHAR2)
           RETURN t_valor IS
    r        t_valor;
    a_mysql  BOOLEAN := (g_dir = c_envio);
    v_num    NUMBER;
    v_vuelta VARCHAR2(4000);
    v_largo  NUMBER;
    v_col    VARCHAR2(30) := CASE WHEN g_dir = c_envio THEN p_m.columna_oracle ELSE p_m.columna_mysql END;
    v_dirpkg VARCHAR2(20) := CASE WHEN g_dir = c_envio THEN rutasur.pkg_transformacion.c_oracle_to_mysql
                                  ELSE rutasur.pkg_transformacion.c_mysql_to_oracle END;
  BEGIN
    -- tipo del valor en destino
    r.tipo := CASE
                WHEN p_m.transformacion IN ('DIRECTO_N','MONEDA','PRIORIDAD','TOTAL') THEN 'N'
                WHEN p_m.transformacion = 'BOOL'        THEN CASE WHEN a_mysql THEN 'N' ELSE 'V' END
                WHEN p_m.transformacion = 'COMBUSTIBLE' THEN CASE WHEN a_mysql THEN 'V' ELSE 'N' END
                WHEN p_m.transformacion = 'FECHA_LOCAL' THEN 'D'
                WHEN p_m.transformacion = 'FECHA_UTC'   THEN 'T'
                ELSE 'V'
              END;
    IF p_txt IS NULL THEN
      RETURN r;
    END IF;

    CASE p_m.transformacion
      WHEN 'DIRECTO_N' THEN
        r.n := a_numero(p_txt);

      WHEN 'TEXTO' THEN
        v_largo := CASE WHEN a_mysql THEN p_m.largo_mysql ELSE p_m.largo_oracle END;
        r.v := SUBSTR(p_txt, 1, v_largo);
        IF LENGTH(p_txt) > v_largo THEN
          escribir_log('ADVERTENCIA', 'TRANSFORMACION', p_tabla, p_evento, p_registro, v_col, p_txt, r.v,
              'Texto truncado de ' || LENGTH(p_txt) || ' a ' || v_largo || ' caracteres');
        END IF;

      WHEN 'BOOL' THEN
        IF a_mysql THEN
          r.n := rutasur.pkg_transformacion.bool_oracle_to_mysql(CASE WHEN es_verdad(p_txt) THEN 'S' ELSE 'N' END);
        ELSE
          r.v := rutasur.pkg_transformacion.bool_mysql_to_oracle(CASE WHEN es_verdad(p_txt) THEN 1 ELSE 0 END);
        END IF;

      WHEN 'FECHA_LOCAL' THEN
        IF a_mysql THEN
          r.d := CAST(rutasur.pkg_transformacion.fecha_oracle_to_mysql(a_fecha(p_txt)) AS DATE);
        ELSE
          r.d := rutasur.pkg_transformacion.fecha_mysql_to_oracle(CAST(a_fecha(p_txt) AS TIMESTAMP));
        END IF;

      WHEN 'FECHA_UTC' THEN
        r.ts := a_ts(p_txt);

      WHEN 'MONEDA' THEN
        v_num := a_numero(p_txt);
        IF a_mysql THEN
          r.n := rutasur.pkg_transformacion.moneda_oracle_to_mysql(v_num);
          v_vuelta := a_texto(rutasur.pkg_transformacion.moneda_mysql_to_oracle(r.n));
        ELSE
          r.n := rutasur.pkg_transformacion.moneda_mysql_to_oracle(v_num);
          v_vuelta := a_texto(rutasur.pkg_transformacion.moneda_oracle_to_mysql(r.n));
        END IF;
        IF a_numero(v_vuelta) <> v_num THEN
          escribir_log('ADVERTENCIA', 'TRANSFORMACION', p_tabla, p_evento, p_registro, v_col, p_txt, a_texto(r.n),
              'Redondeo de moneda: al regresar queda ' || v_vuelta);
        END IF;

      WHEN 'PRIORIDAD' THEN
        v_num := a_numero(p_txt);
        IF a_mysql THEN
          r.n := rutasur.pkg_transformacion.prioridad_oracle_to_mysql(v_num);
          v_vuelta := a_texto(rutasur.pkg_transformacion.prioridad_mysql_to_oracle(r.n));
        ELSE
          r.n := rutasur.pkg_transformacion.prioridad_mysql_to_oracle(v_num);
          v_vuelta := a_texto(rutasur.pkg_transformacion.prioridad_oracle_to_mysql(r.n));
        END IF;
        IF a_numero(v_vuelta) <> v_num THEN
          escribir_log('ADVERTENCIA', 'TRANSFORMACION', p_tabla, p_evento, p_registro, v_col, p_txt, a_texto(r.n),
              'Prioridad con pérdida: al regresar queda ' || v_vuelta);
        END IF;

      WHEN 'COMBUSTIBLE' THEN
        IF a_mysql THEN
          v_num := a_numero(p_txt);
          r.v := rutasur.pkg_transformacion.combustible_oracle_to_mysql(v_num);
          v_vuelta := a_texto(rutasur.pkg_transformacion.combustible_mysql_to_oracle(r.v));
          IF a_numero(v_vuelta) <> v_num THEN
            escribir_log('ADVERTENCIA', 'TRANSFORMACION', p_tabla, p_evento, p_registro, v_col, p_txt, r.v,
                'Combustible aproximado: al regresar queda ' || v_vuelta || '%');
          END IF;
        ELSE
          r.n := rutasur.pkg_transformacion.combustible_mysql_to_oracle(p_txt);
        END IF;

      WHEN 'PLACA' THEN
        r.v := CASE WHEN a_mysql THEN rutasur.pkg_transformacion.placa_oracle_to_mysql(p_txt)
                    ELSE rutasur.pkg_transformacion.placa_mysql_to_oracle(p_txt) END;

      WHEN 'PAIS' THEN
        r.v := CASE WHEN a_mysql THEN rutasur.pkg_transformacion.pais_oracle_to_mysql(p_txt)
                    ELSE TRIM(rutasur.pkg_transformacion.pais_mysql_to_oracle(p_txt)) END;

      WHEN 'ENUM' THEN
        r.v := rutasur.pkg_transformacion.mapear_enum(p_m.dominio, p_txt, v_dirpkg);

      ELSE
        -- TOTAL se calcula afuera (necesita las otras columnas)
        NULL;
    END CASE;
    RETURN r;
  EXCEPTION
    WHEN OTHERS THEN
      RAISE_APPLICATION_ERROR(-20110, 'No se pudo transformar ' || p_tabla || '.' || v_col ||
                              ' valor [' || SUBSTR(p_txt, 1, 100) || ']: ' || SQLERRM);
  END convertir;

  -- Por ahora el conflicto queda en log y en el estado CONFLICTO del evento.
  -- Aquí se conecta la tabla/política de conflictos cuando la tengamos.
  PROCEDURE registrar_conflicto(p_ev IN t_evento, p_tabla_dst IN VARCHAR2, p_msg IN VARCHAR2) IS
  BEGIN
    escribir_log('ADVERTENCIA', 'CONFLICTO', p_tabla_dst, p_ev.id_evento, p_ev.id_registro,
        p_mensaje => p_ev.operacion || ' ' || p_msg);
  END registrar_conflicto;

  -- ------------------------------------------------------------------
  -- Aplica un evento en el destino.
  --   p_remoto = TRUE : destino MySQL (envío);  FALSE : destino Oracle
  -- No hace COMMIT: eso lo decide quien llama.
  -- p_estado = APLICADO o CONFLICTO. Un error se lanza como excepción
  -- (el que llama lo reintenta).
  -- ------------------------------------------------------------------
  PROCEDURE aplicar_evento(p_ev IN t_evento, p_remoto IN BOOLEAN,
                           p_estado OUT VARCHAR2, p_msg OUT VARCHAR2, p_tabla_dst OUT VARCHAR2) IS
    TYPE t_vals  IS TABLE OF t_valor INDEX BY PLS_INTEGER;
    TYPE t_flags IS TABLE OF BOOLEAN INDEX BY PLS_INTEGER;
    m          t_mapa;
    v_fila     JSON_OBJECT_T;
    v_cols     VARCHAR2(4000) := ',';
    v_where    VARCHAR2(500);
    v_existe   BOOLEAN := TRUE;
    v_ver      NUMBER;
    v_elim     VARCHAR2(10);
    v_sql      VARCHAR2(8000);
    v_lista    VARCHAR2(4000);
    v_binds    VARCHAR2(2000);
    v_val      t_vals;
    v_usar     t_flags;
    v_grupo    VARCHAR2(200);     -- columnas que suman el total (factura)
    v_cambio_g BOOLEAN := FALSE;
    v_nb       PLS_INTEGER := 0;
    v_pk       NUMBER;
    v_filas    INTEGER;
    v_directo  t_valor;
    v_mtmp     rutasur.mapeo_replicacion%ROWTYPE;
    c          INTEGER;

    FUNCTION src(i IN PLS_INTEGER) RETURN VARCHAR2 IS
    BEGIN
      RETURN CASE WHEN p_remoto THEN m(i).columna_oracle ELSE m(i).columna_mysql END;
    END src;

    FUNCTION dst(i IN PLS_INTEGER) RETURN VARCHAR2 IS
    BEGIN
      RETURN obj(CASE WHEN p_remoto THEN m(i).columna_mysql ELSE m(i).columna_oracle END, p_remoto);
    END dst;

    FUNCTION en_grupo(i IN PLS_INTEGER) RETURN BOOLEAN IS
    BEGIN
      RETURN v_grupo IS NOT NULL
         AND (m(i).transformacion = 'TOTAL'
              OR INSTR(',' || v_grupo || ',', ',' || m(i).columna_oracle || ',') > 0);
    END en_grupo;

    PROCEDURE conflicto(p_texto IN VARCHAR2) IS
    BEGIN
      p_estado := 'CONFLICTO';
      p_msg    := p_texto;
    END conflicto;

    PROCEDURE ya_aplicado(p_texto IN VARCHAR2) IS
    BEGIN
      p_estado := 'APLICADO';
      p_msg    := p_texto;
    END ya_aplicado;
  BEGIN
    m := cargar_mapa(p_ev.tabla, NOT p_remoto);
    p_tabla_dst := CASE WHEN p_remoto THEN m(1).tabla_mysql ELSE m(1).tabla_oracle END;
    v_fila := JSON_OBJECT_T.parse(CASE WHEN p_ev.operacion = 'DELETE' THEN p_ev.antes ELSE p_ev.despues END);

    -- 1. Llave primaria (siempre numérica) -> WHERE
    FOR i IN 1 .. m.COUNT LOOP
      IF m(i).transformacion = 'TOTAL' THEN
        v_grupo := m(i).dominio;
      END IF;
      IF m(i).es_pk = 'S' THEN
        v_pk := a_numero(json_valor(v_fila, src(i)));
        IF v_pk IS NULL THEN
          RAISE_APPLICATION_ERROR(-20102, 'El evento no trae la llave ' || src(i));
        END IF;
        v_where := v_where || CASE WHEN v_where IS NOT NULL THEN ' AND ' END
                   || dst(i) || ' = ' || a_texto(v_pk);
      END IF;
    END LOOP;

    -- 2. Cómo está el registro en el destino
    BEGIN
      EXECUTE IMMEDIATE 'SELECT ' || obj('version_registro', p_remoto) || ', ' || obj('eliminado', p_remoto)
                     || ' FROM ' || tabla_sql(p_tabla_dst, p_remoto) || ' WHERE ' || v_where
         INTO v_ver, v_elim;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_existe := FALSE;
    END;

    -- 3. Reglas de conflicto
    IF p_ev.operacion = 'INSERT' AND v_existe THEN
      IF v_ver = p_ev.version_nueva THEN
        ya_aplicado('El registro ya existía con la misma versión');
      ELSE
        conflicto('DUPLICIDAD: el registro ya existe en destino (versión ' || v_ver || ')');
      END IF;
      RETURN;
    ELSIF p_ev.operacion IN ('UPDATE', 'DELETE') AND NOT v_existe THEN
      IF p_ev.operacion = 'DELETE' THEN
        ya_aplicado('No existe en destino, no hay nada que eliminar');
        RETURN;
      END IF;
      -- puede ser que el INSERT todavía no haya llegado: se reintenta
      RAISE_APPLICATION_ERROR(-20103, 'El registro no existe todavía en destino');
    ELSIF p_ev.operacion IN ('UPDATE', 'DELETE') AND es_verdad(v_elim) THEN
      IF p_ev.operacion = 'DELETE' THEN
        ya_aplicado('Ya estaba eliminado en destino');
      ELSE
        conflicto('ELIMINACION: UPDATE sobre un registro eliminado (tombstone); no se recrea');
      END IF;
      RETURN;
    ELSIF p_ev.operacion = 'UPDATE' AND v_ver = p_ev.version_nueva THEN
      ya_aplicado('El destino ya tiene esta versión');
      RETURN;
    ELSIF p_ev.operacion = 'UPDATE' AND p_ev.version_anterior IS NOT NULL
          AND v_ver <> p_ev.version_anterior THEN
      conflicto('CONCURRENTE: versión en destino ' || v_ver || ', se esperaba ' || p_ev.version_anterior);
      RETURN;
    END IF;

    -- 4a. DELETE -> borrado lógico
    IF p_ev.operacion = 'DELETE' THEN
      v_sql := 'UPDATE ' || tabla_sql(p_tabla_dst, p_remoto) || ' SET '
            || obj('eliminado', p_remoto) || ' = :b1, '
            || obj('version_registro', p_remoto) || ' = :b2, '
            || obj('fecha_ultima_mod_utc', p_remoto) || ' = :b3 WHERE ' || v_where;
      c := DBMS_SQL.OPEN_CURSOR;
      BEGIN
        DBMS_SQL.PARSE(c, v_sql, DBMS_SQL.NATIVE);
        IF p_remoto THEN
          enlazar(c, ':b1', val_n(1), p_remoto);      -- MySQL: TRUE
        ELSE
          enlazar(c, ':b1', val_v('S'), p_remoto);    -- Oracle: 'S'
        END IF;
        enlazar(c, ':b2', val_n(NVL(p_ev.version_nueva, v_ver + 1)), p_remoto);
        enlazar(c, ':b3', val_t(ahora), p_remoto);
        v_filas := DBMS_SQL.EXECUTE(c);
        DBMS_SQL.CLOSE_CURSOR(c);
      EXCEPTION
        WHEN OTHERS THEN
          IF DBMS_SQL.IS_OPEN(c) THEN DBMS_SQL.CLOSE_CURSOR(c); END IF;
          RAISE;
      END;
      p_estado := 'APLICADO';
      p_msg    := 'Eliminado lógico';
      RETURN;
    END IF;

    -- 4b. Qué columnas van: INSERT todas; UPDATE solo las modificadas
    IF p_ev.operacion = 'UPDATE' AND p_ev.columnas IS NOT NULL THEN
      DECLARE
        a JSON_ARRAY_T := JSON_ARRAY_T.parse(p_ev.columnas);
      BEGIN
        FOR k IN 0 .. a.get_size - 1 LOOP
          v_cols := v_cols || LOWER(a.get_string(k)) || ',';
        END LOOP;
      END;
    END IF;

    FOR i IN 1 .. m.COUNT LOOP
      v_usar(i) := p_ev.operacion = 'INSERT'
                   OR (m(i).es_pk = 'N'
                       AND (INSTR(v_cols, ',' || src(i) || ',') > 0
                            OR src(i) IN ('version_registro', 'fecha_ultima_mod_utc')));
      IF v_usar(i) AND en_grupo(i) THEN
        v_cambio_g := TRUE;
      END IF;
    END LOOP;
    -- factura: si cambia subtotal, isv o total, van los tres (el CHECK exige que cuadren)
    IF v_cambio_g THEN
      FOR i IN 1 .. m.COUNT LOOP
        IF en_grupo(i) THEN
          v_usar(i) := TRUE;
        END IF;
      END LOOP;
    END IF;

    -- 4c. Transformar
    FOR i IN 1 .. m.COUNT LOOP
      IF v_usar(i) AND m(i).transformacion <> 'TOTAL' THEN
        v_val(i) := convertir(m(i), json_valor(v_fila, src(i)), p_tabla_dst, p_ev.id_evento, p_ev.id_registro);
      END IF;
    END LOOP;
    -- total = suma de sus partes ya convertidas (se recalcula en destino)
    FOR i IN 1 .. m.COUNT LOOP
      IF v_usar(i) AND m(i).transformacion = 'TOTAL' THEN
        v_val(i) := val_n(0);
        FOR j IN 1 .. m.COUNT LOOP
          IF INSTR(',' || m(i).dominio || ',', ',' || m(j).columna_oracle || ',') > 0
             AND v_val.EXISTS(j) THEN
            v_val(i).n := v_val(i).n + NVL(v_val(j).n, 0);
          END IF;
        END LOOP;
        v_mtmp := m(i);
        v_mtmp.transformacion := 'MONEDA';
        v_directo := convertir(v_mtmp, json_valor(v_fila, src(i)), p_tabla_dst, p_ev.id_evento, p_ev.id_registro);
        IF v_directo.n <> v_val(i).n THEN
          escribir_log('ADVERTENCIA', 'TRANSFORMACION', p_tabla_dst, p_ev.id_evento, p_ev.id_registro, src(i),
              json_valor(v_fila, src(i)), a_texto(v_val(i).n),
              'Total recalculado en destino (conversión directa daba ' || a_texto(v_directo.n) || ')');
        END IF;
      END IF;
    END LOOP;

    -- 4d. Armar y ejecutar el INSERT / UPDATE con binds
    FOR i IN 1 .. m.COUNT LOOP
      IF v_usar(i) THEN
        v_nb := v_nb + 1;
        IF p_ev.operacion = 'INSERT' THEN
          v_lista := v_lista || CASE WHEN v_nb > 1 THEN ', ' END || dst(i);
          v_binds := v_binds || CASE WHEN v_nb > 1 THEN ', ' END || ':b' || v_nb;
        ELSE
          v_lista := v_lista || CASE WHEN v_nb > 1 THEN ', ' END || dst(i) || ' = :b' || v_nb;
        END IF;
      END IF;
    END LOOP;

    IF p_ev.operacion = 'INSERT' THEN
      v_sql := 'INSERT INTO ' || tabla_sql(p_tabla_dst, p_remoto) || ' (' || v_lista || ') VALUES (' || v_binds || ')';
    ELSE
      v_sql := 'UPDATE ' || tabla_sql(p_tabla_dst, p_remoto) || ' SET ' || v_lista || ' WHERE ' || v_where;
    END IF;

    c := DBMS_SQL.OPEN_CURSOR;
    BEGIN
      DBMS_SQL.PARSE(c, v_sql, DBMS_SQL.NATIVE);
      v_nb := 0;
      FOR i IN 1 .. m.COUNT LOOP
        IF v_usar(i) THEN
          v_nb := v_nb + 1;
          enlazar(c, ':b' || v_nb, v_val(i), p_remoto);
        END IF;
      END LOOP;
      v_filas := DBMS_SQL.EXECUTE(c);
      DBMS_SQL.CLOSE_CURSOR(c);
    EXCEPTION
      WHEN OTHERS THEN
        IF DBMS_SQL.IS_OPEN(c) THEN DBMS_SQL.CLOSE_CURSOR(c); END IF;
        RAISE;
    END;

    IF v_filas = 0 THEN
      RAISE_APPLICATION_ERROR(-20104, 'La sentencia no modificó ninguna fila');
    END IF;
    p_estado := 'APLICADO';
    p_msg    := NULL;
  END aplicar_evento;

  -- Siguiente espera: 5, 15, 45, 135 s
  FUNCTION espera_seg(p_intento IN NUMBER) RETURN NUMBER IS
  BEGIN
    RETURN 5 * POWER(3, p_intento - 1);
  END espera_seg;

  -- ==================================================================
  -- ENVÍO: Oracle -> MySQL
  -- ==================================================================
  FUNCTION de_local(b IN rutasur.bitacora_replicacion%ROWTYPE) RETURN t_evento IS
    e t_evento;
  BEGIN
    e.id_evento        := b.id_evento;
    e.id_transaccion   := b.id_transaccion;
    e.secuencia        := b.secuencia;
    e.tabla            := b.tabla_afectada;
    e.id_registro      := b.id_registro;
    e.operacion        := b.tipo_operacion;
    e.columnas         := b.columnas_modificadas;
    e.antes            := b.datos_anteriores_json;
    e.despues          := b.datos_nuevos_json;
    e.version_anterior := b.version_anterior;
    e.version_nueva    := b.version_nueva;
    e.intentos         := b.intentos_replicacion;
    e.hash             := b.hash_registro;
    e.estado           := b.estado_replicacion;
    e.proximo          := CAST(b.proximo_intento AS DATE);
    RETURN e;
  END de_local;

  PROCEDURE marcar_local(p_id IN VARCHAR2, p_estado IN VARCHAR2, p_msg IN VARCHAR2) IS
  BEGIN
    UPDATE rutasur.bitacora_replicacion
       SET estado_replicacion = p_estado,
           fecha_aplicacion   = SYS_EXTRACT_UTC(SYSTIMESTAMP),
           proximo_intento    = NULL,
           mensaje_error      = SUBSTR(p_msg, 1, 1000)
     WHERE id_evento = p_id;
    COMMIT;
  END marcar_local;

  PROCEDURE fallo_local(p_ev IN t_evento, p_msg IN VARCHAR2, p_prox OUT TIMESTAMP) IS
    n        NUMBER := NVL(p_ev.intentos, 0) + 1;
    v_estado VARCHAR2(12);
  BEGIN
    IF n >= g_max_intentos THEN
      v_estado := 'DLQ';
      p_prox   := ahora;   -- los que esperaban detrás ya pueden seguir
      escribir_log('ERROR', 'DLQ', p_ev.tabla, p_ev.id_evento, p_ev.id_registro,
          p_mensaje => 'A la DLQ tras ' || n || ' intentos: ' || p_msg);
    ELSE
      v_estado := 'ERROR';
      p_prox   := ahora + NUMTODSINTERVAL(espera_seg(n), 'SECOND');
      escribir_log('ADVERTENCIA', 'REINTENTO', p_ev.tabla, p_ev.id_evento, p_ev.id_registro,
          p_mensaje => 'Intento ' || n || ' falló, se reintenta en ' || espera_seg(n) || ' s: ' || p_msg);
    END IF;
    UPDATE rutasur.bitacora_replicacion
       SET estado_replicacion   = v_estado,
           intentos_replicacion = n,
           proximo_intento      = CASE WHEN v_estado = 'DLQ' THEN NULL ELSE p_prox END,
           mensaje_error        = SUBSTR(p_msg, 1, 1000)
     WHERE id_evento = p_ev.id_evento;
    COMMIT;
  END fallo_local;

  PROCEDURE procesar_envio(p_job IN VARCHAR2 DEFAULT 'MANUAL', p_lote IN PLS_INTEGER DEFAULT 50) IS
    TYPE t_txs  IS TABLE OF VARCHAR2(36);
    TYPE t_ids  IS TABLE OF VARCHAR2(36);
    TYPE t_bits IS TABLE OF rutasur.bitacora_replicacion%ROWTYPE;
    v_txs    t_txs;
    v_ids    t_ids;
    v_bits   t_bits;
    v_ev     t_evento;
    v_ini    TIMESTAMP := SYSTIMESTAMP;
    v_estado VARCHAR2(12);
    v_msg    VARCHAR2(4000);
    v_tdst   VARCHAR2(30);
    v_n      NUMBER;
    v_prox   TIMESTAMP;
    v_falla  BOOLEAN;
    v_ok     PLS_INTEGER := 0;
    v_conf   PLS_INTEGER := 0;
    v_err    PLS_INTEGER := 0;
  BEGIN
    g_dir := c_envio;
    g_job := p_job;
    cargar_parametros;

    -- transacciones con eventos listos, la más antigua primero
    SELECT id_transaccion BULK COLLECT INTO v_txs
      FROM (SELECT id_transaccion, MIN(orden_evento) AS primero
              FROM rutasur.bitacora_replicacion
             WHERE nodo_origen = 'ORACLE'
               AND (estado_replicacion = 'PENDIENTE'
                    OR (estado_replicacion IN ('ERROR', 'EN_PROCESO') AND proximo_intento <= SYS_EXTRACT_UTC(SYSTIMESTAMP)))
             GROUP BY id_transaccion
             ORDER BY primero)
     WHERE ROWNUM <= p_lote;

    FOR t IN 1 .. v_txs.COUNT LOOP
      -- reservar los eventos de la transacción; si otro job los tiene, se salta
      SELECT id_evento BULK COLLECT INTO v_ids
        FROM rutasur.bitacora_replicacion
       WHERE id_transaccion = v_txs(t)
         AND (estado_replicacion = 'PENDIENTE'
              OR (estado_replicacion IN ('ERROR', 'EN_PROCESO') AND proximo_intento <= SYS_EXTRACT_UTC(SYSTIMESTAMP)))
         FOR UPDATE SKIP LOCKED;
      IF v_ids.COUNT = 0 THEN
        ROLLBACK;
        CONTINUE;
      END IF;
      FORALL k IN 1 .. v_ids.COUNT
        UPDATE rutasur.bitacora_replicacion
           SET estado_replicacion = 'EN_PROCESO',
               procesado_por      = p_job,
               proximo_intento    = SYS_EXTRACT_UTC(SYSTIMESTAMP) + NUMTODSINTERVAL(c_lease_min, 'MINUTE')
         WHERE id_evento = v_ids(k);
      COMMIT;

      SELECT * BULK COLLECT INTO v_bits
        FROM rutasur.bitacora_replicacion
       WHERE id_transaccion = v_txs(t)
         AND estado_replicacion = 'EN_PROCESO'
         AND procesado_por = p_job
       ORDER BY secuencia;

      v_falla := FALSE;
      FOR k IN 1 .. v_bits.COUNT LOOP
        v_ev := de_local(v_bits(k));
        IF v_falla THEN
          -- respetar el orden: espera a que pase el evento anterior
          UPDATE rutasur.bitacora_replicacion
             SET estado_replicacion = 'ERROR', proximo_intento = v_prox,
                 mensaje_error = 'Espera a un evento anterior de la misma transacción'
           WHERE id_evento = v_ev.id_evento;
          COMMIT;
          CONTINUE;
        END IF;
        -- orden por registro: si un evento anterior del mismo registro (de otra
        -- transacción) sigue sin aplicarse, este espera sin sumar intento.
        -- Uno en DLQ no bloquea.
        SELECT COUNT(*) INTO v_n
          FROM rutasur.bitacora_replicacion
         WHERE nodo_origen        = 'ORACLE'
           AND tabla_afectada     = v_ev.tabla
           AND id_registro        = v_ev.id_registro
           AND id_transaccion    <> v_ev.id_transaccion
           AND orden_evento       < v_bits(k).orden_evento
           AND estado_replicacion IN ('PENDIENTE', 'ERROR', 'EN_PROCESO');
        IF v_n > 0 THEN
          v_prox := ahora + NUMTODSINTERVAL(espera_seg(1), 'SECOND');
          UPDATE rutasur.bitacora_replicacion
             SET estado_replicacion = 'ERROR', proximo_intento = v_prox,
                 mensaje_error = 'Espera a un evento anterior del mismo registro'
           WHERE id_evento = v_ev.id_evento;
          COMMIT;
          v_falla := TRUE;   -- lo que sigue de esta transacción también espera
          CONTINUE;
        END IF;
        BEGIN
          EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM "eventos_aplicados"@' || c_link || ' WHERE "id_evento" = :1'
             INTO v_n USING v_ev.id_evento;
          IF v_n > 0 THEN
            v_estado := 'APLICADO';
            v_msg    := 'Ya estaba aplicado en MySQL (idempotencia)';
          ELSE
            aplicar_evento(v_ev, TRUE, v_estado, v_msg, v_tdst);
            IF v_estado = 'APLICADO' THEN
              EXECUTE IMMEDIATE 'INSERT INTO "eventos_aplicados"@' || c_link
                || ' ("id_evento","id_transaccion","tabla_afectada","id_registro","nodo_origen","hash_registro","aplicado_por")'
                || ' VALUES (:1, :2, :3, :4, ''ORACLE'', :5, :6)'
                USING v_ev.id_evento, v_ev.id_transaccion, v_tdst, v_ev.id_registro, v_ev.hash, p_job;
            ELSE
              registrar_conflicto(v_ev, v_tdst, v_msg);
            END IF;
          END IF;
          COMMIT;                          -- confirma en MySQL
          marcar_local(v_ev.id_evento, v_estado, v_msg);   -- y luego en Oracle
          IF v_estado = 'APLICADO' THEN v_ok := v_ok + 1; ELSE v_conf := v_conf + 1; END IF;
        EXCEPTION
          WHEN OTHERS THEN
            v_msg := SQLERRM;
            ROLLBACK;
            fallo_local(v_ev, v_msg, v_prox);
            v_err   := v_err + 1;
            v_falla := TRUE;
        END;
      END LOOP;
    END LOOP;

    IF v_ok + v_conf + v_err > 0 THEN
      escribir_log('INFO', 'LOTE', p_mensaje => 'Envío: ' || v_ok || ' aplicados, ' || v_conf
                                    || ' conflictos, ' || v_err || ' con error',
          p_registros => v_ok + v_conf + v_err,
          p_ms => ROUND(EXTRACT(SECOND FROM (SYSTIMESTAMP - v_ini)) * 1000
                        + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_ini)) * 60000));
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_msg := SQLERRM;
      ROLLBACK;
      escribir_log('ERROR', CASE WHEN SQLCODE IN (-28500, -28511, -28545, -2063, -2068, -12541, -12170, -3113, -3114)
                        THEN 'CONEXION' ELSE 'ERROR' END,
          p_mensaje => 'Envío detenido: ' || v_msg);
  END procesar_envio;

  -- ==================================================================
  -- RECEPCIÓN: MySQL -> Oracle
  -- En MySQL no hay SKIP LOCKED por el gateway: cada evento se reserva
  -- con un UPDATE condicionado al estado que se leyó. Si otro job lo
  -- tomó primero, el UPDATE afecta 0 filas y se salta.
  -- ==================================================================
  PROCEDURE marcar_remoto(p_id IN VARCHAR2, p_estado IN VARCHAR2, p_intentos IN NUMBER,
                          p_prox IN DATE, p_msg IN VARCHAR2) IS
    v_fecha DATE := CASE WHEN p_estado IN ('APLICADO', 'CONFLICTO') THEN ahora_d END;
    v_msg   VARCHAR2(1000) := SUBSTR(p_msg, 1, 1000);
  BEGIN
    EXECUTE IMMEDIATE 'UPDATE "bitacora_replicacion"@' || c_link
      || ' SET "estado_replicacion" = :1, "intentos_replicacion" = :2, "proximo_intento" = :3,'
      || ' "fecha_aplicacion" = :4, "mensaje_error" = :5 WHERE "id_evento" = :6'
      USING p_estado, p_intentos, p_prox, v_fecha, v_msg, p_id;
    COMMIT;
  END marcar_remoto;

  -- El gateway entrega columnas_modificadas y los JSON de MySQL como LONG, y con
  -- LONG no acepta ORDER BY (ORA-02070): el lote se lee sin ellas y se leen aquí.
  PROCEDURE leer_json_remoto(p_ev IN OUT NOCOPY t_evento) IS
    cur   SYS_REFCURSOR;
    v_col VARCHAR2(32767);
    v_ant VARCHAR2(32767);
    v_nue VARCHAR2(32767);
  BEGIN
    OPEN cur FOR 'SELECT "columnas_modificadas", "datos_anteriores_json", "datos_nuevos_json"'
      || ' FROM "bitacora_replicacion"@' || c_link || ' WHERE "id_evento" = :1'
      USING p_ev.id_evento;
    FETCH cur INTO v_col, v_ant, v_nue;
    IF cur%NOTFOUND THEN
      RAISE_APPLICATION_ERROR(-20105, 'Evento no encontrado en MySQL: ' || p_ev.id_evento);
    END IF;
    CLOSE cur;
    COMMIT;   -- cierra la lectura remota
    p_ev.columnas := TRIM(v_col);
    p_ev.antes    := v_ant;
    p_ev.despues  := v_nue;
  EXCEPTION
    WHEN OTHERS THEN
      IF cur%ISOPEN THEN CLOSE cur; END IF;
      RAISE;
  END leer_json_remoto;

  PROCEDURE procesar_recepcion(p_job IN VARCHAR2 DEFAULT 'MANUAL', p_lote IN PLS_INTEGER DEFAULT 50) IS
    cur      SYS_REFCURSOR;
    r        t_evento;
    -- el gateway cambia los largos y rellena los CHAR con espacios:
    -- se lee en variables anchas y se pasa al registro con TRIM
    v_id     VARCHAR2(4000);
    v_tx     VARCHAR2(4000);
    v_tab    VARCHAR2(4000);
    v_reg    VARCHAR2(4000);
    v_op     VARCHAR2(4000);
    v_hash   VARCHAR2(4000);
    v_est    VARCHAR2(4000);
    v_evs    t_eventos;
    v_bloq   VARCHAR2(32767) := ',';    -- transacciones que no se tocan en esta corrida
    v_ini    TIMESTAMP := SYSTIMESTAMP;
    v_estado VARCHAR2(12);
    v_msg    VARCHAR2(4000);
    v_tdst   VARCHAR2(30);
    v_n      NUMBER;
    v_lease  DATE;
    v_ok     PLS_INTEGER := 0;
    v_conf   PLS_INTEGER := 0;
    v_err    PLS_INTEGER := 0;
    v_cand   DATE;

    -- v_bloq guarda transacciones y registros ('R:tabla|id') que esperan:
    -- un evento que falla o espera bloquea lo que sigue de ambos
    FUNCTION clave_reg(p IN t_evento) RETURN VARCHAR2 IS
    BEGIN
      RETURN 'R:' || p.tabla || '|' || p.id_registro;
    END clave_reg;

    FUNCTION bloqueado(p IN t_evento) RETURN BOOLEAN IS
    BEGIN
      RETURN INSTR(v_bloq, ',' || p.id_transaccion || ',') > 0
          OR INSTR(v_bloq, ',' || clave_reg(p) || ',') > 0;
    END bloqueado;

    PROCEDURE bloquear(p IN t_evento) IS
    BEGIN
      IF INSTR(v_bloq, ',' || p.id_transaccion || ',') = 0 THEN
        v_bloq := v_bloq || p.id_transaccion || ',';
      END IF;
      IF INSTR(v_bloq, ',' || clave_reg(p) || ',') = 0 THEN
        v_bloq := v_bloq || clave_reg(p) || ',';
      END IF;
    END bloquear;
  BEGIN
    g_dir := c_recepcion;
    g_job := p_job;
    cargar_parametros;

    OPEN cur FOR
      'SELECT "id_evento", "id_transaccion", "secuencia", "tabla_afectada", "id_registro",'
      || ' "tipo_operacion",'
      || ' "version_anterior", "version_nueva", "intentos_replicacion", "hash_registro",'
      || ' "estado_replicacion", "proximo_intento"'
      || ' FROM "bitacora_replicacion"@' || c_link
      || ' WHERE "estado_replicacion" IN (''PENDIENTE'', ''ERROR'', ''EN_PROCESO'')'
      || ' ORDER BY "orden_evento"';
    LOOP
      FETCH cur INTO v_id, v_tx, r.secuencia, v_tab, v_reg,
                     v_op,
                     r.version_anterior, r.version_nueva, r.intentos, v_hash,
                     v_est, r.proximo;
      EXIT WHEN cur%NOTFOUND OR v_evs.COUNT >= p_lote * 3;
      r.id_evento      := TRIM(v_id);
      r.id_transaccion := TRIM(v_tx);
      r.tabla          := TRIM(v_tab);
      r.id_registro    := TRIM(v_reg);
      r.operacion      := TRIM(v_op);
      r.hash           := TRIM(v_hash);
      r.estado         := TRIM(v_est);
      r.columnas       := NULL;   -- columnas y JSON se leen al procesar (leer_json_remoto)
      r.antes          := NULL;
      r.despues        := NULL;
      v_evs(v_evs.COUNT + 1) := r;
    END LOOP;
    CLOSE cur;
    COMMIT;   -- cierra la lectura remota antes de empezar

    FOR i IN 1 .. v_evs.COUNT LOOP
      EXIT WHEN v_ok + v_conf + v_err >= p_lote;
      r := v_evs(i);
      -- su transacción o su registro ya esperan: este también, y lo que le sigue
      IF bloqueado(r) THEN
        bloquear(r);
        CONTINUE;
      END IF;
      -- en espera (ERROR) o tomado por otro job: bloquea su transacción y su registro
      v_cand := ahora_d;
      IF r.estado <> 'PENDIENTE' AND NVL(r.proximo, v_cand - 1) > v_cand THEN
        bloquear(r);
        CONTINUE;
      END IF;

      -- reservar
      v_lease := ahora_d + c_lease_min / 1440;
      EXECUTE IMMEDIATE 'UPDATE "bitacora_replicacion"@' || c_link
        || ' SET "estado_replicacion" = ''EN_PROCESO'', "procesado_por" = :1, "proximo_intento" = :2'
        || ' WHERE "id_evento" = :3 AND "estado_replicacion" = :4'
        USING p_job, v_lease, r.id_evento, r.estado;
      v_n := SQL%ROWCOUNT;
      COMMIT;
      IF v_n = 0 THEN
        bloquear(r);
        CONTINUE;
      END IF;

      BEGIN
        SELECT COUNT(*) INTO v_n FROM rutasur.eventos_aplicados WHERE id_evento = r.id_evento;
        IF v_n > 0 THEN
          v_estado := 'APLICADO';
          v_msg    := 'Ya estaba aplicado en Oracle (idempotencia)';
        ELSE
          leer_json_remoto(r);
          aplicar_evento(r, FALSE, v_estado, v_msg, v_tdst);
          IF v_estado = 'APLICADO' THEN
            INSERT INTO rutasur.eventos_aplicados
              (id_evento, id_transaccion, tabla_afectada, id_registro, nodo_origen, hash_registro, aplicado_por)
            VALUES
              (r.id_evento, r.id_transaccion, v_tdst, r.id_registro, 'MYSQL', r.hash, p_job);
          ELSE
            registrar_conflicto(r, v_tdst, v_msg);
          END IF;
        END IF;
        COMMIT;                                              -- confirma en Oracle
        marcar_remoto(r.id_evento, v_estado, r.intentos, NULL, v_msg);   -- y luego en MySQL
        IF v_estado = 'APLICADO' THEN v_ok := v_ok + 1; ELSE v_conf := v_conf + 1; END IF;
      EXCEPTION
        WHEN OTHERS THEN
          v_msg := SQLERRM;
          ROLLBACK;
          v_n := NVL(r.intentos, 0) + 1;
          IF v_n >= g_max_intentos THEN
            escribir_log('ERROR', 'DLQ', r.tabla, r.id_evento, r.id_registro,
                p_mensaje => 'A la DLQ tras ' || v_n || ' intentos: ' || v_msg);
            marcar_remoto(r.id_evento, 'DLQ', v_n, NULL, v_msg);
            -- la DLQ no bloquea el registro; su transacción sigue en la próxima corrida
            v_bloq := v_bloq || r.id_transaccion || ',';
          ELSE
            escribir_log('ADVERTENCIA', 'REINTENTO', r.tabla, r.id_evento, r.id_registro,
                p_mensaje => 'Intento ' || v_n || ' falló, se reintenta en ' || espera_seg(v_n) || ' s: ' || v_msg);
            marcar_remoto(r.id_evento, 'ERROR', v_n, ahora_d + espera_seg(v_n) / 86400, v_msg);
            bloquear(r);
          END IF;
          v_err  := v_err + 1;
      END;
    END LOOP;

    IF v_ok + v_conf + v_err > 0 THEN
      escribir_log('INFO', 'LOTE', p_mensaje => 'Recepción: ' || v_ok || ' aplicados, ' || v_conf
                                    || ' conflictos, ' || v_err || ' con error',
          p_registros => v_ok + v_conf + v_err,
          p_ms => ROUND(EXTRACT(SECOND FROM (SYSTIMESTAMP - v_ini)) * 1000
                        + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_ini)) * 60000));
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_msg := SQLERRM;
      ROLLBACK;
      IF cur%ISOPEN THEN CLOSE cur; END IF;
      escribir_log('ERROR', CASE WHEN SQLCODE IN (-28500, -28511, -28545, -2063, -2068, -12541, -12170, -3113, -3114)
                        THEN 'CONEXION' ELSE 'ERROR' END,
          p_mensaje => 'Recepción detenida: ' || v_msg);
  END procesar_recepcion;

  -- ------------------------------------------------------------------
  FUNCTION probar_conversion(p_tabla_oracle   IN VARCHAR2,
                             p_columna_oracle IN VARCHAR2,
                             p_valor          IN VARCHAR2,
                             p_direccion      IN VARCHAR2) RETURN VARCHAR2 IS
    m rutasur.mapeo_replicacion%ROWTYPE;
    v t_valor;
  BEGIN
    g_dir := p_direccion;
    g_job := 'PRUEBA';
    cargar_parametros;
    SELECT * INTO m FROM rutasur.mapeo_replicacion
     WHERE tabla_oracle = LOWER(p_tabla_oracle) AND columna_oracle = LOWER(p_columna_oracle);
    IF m.transformacion = 'TOTAL' THEN
      m.transformacion := 'MONEDA';
    END IF;
    v := convertir(m, p_valor, m.tabla_oracle, NULL, NULL);
    RETURN como_texto(v);
  END probar_conversion;

END pkg_replicacion;
/
SHOW ERRORS PACKAGE BODY pkg_replicacion

-- Verificación: los dos deben salir VALID
SELECT object_name, object_type, status FROM user_objects WHERE object_name = 'PKG_REPLICACION';
