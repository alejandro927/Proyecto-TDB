-- =====================================================================
-- 11_pkg_replicacion.sql  -  RutaSur (Oracle)
-- Motor de replicación. Lo llaman los jobs (archivos 12 y 18).
--   procesar_envio     : bitácora de Oracle  -> tablas de MySQL
--   procesar_recepcion : bitácora de MySQL   -> tablas de Oracle
--   reconciliar        : compara las dos bases (tablas del archivo 16)
--   procesar_acciones  : acciones del dashboard (tabla del archivo 15)
--   probar_conversion  : prueba una transformación suelta
-- Ejecutar como REPLICADOR (dueño del database link flotamax),
-- después de 14, 15 y 16.
--
-- Reglas que cumple:
--   - Solo columnas_modificadas (más versión y fecha técnica).
--   - Transformaciones con el package de transformación (rutasur.pkg_transformacion)
--     y la tasa/offset leídos de parametros_replicacion.
--   - Idempotencia con eventos_aplicados (no aplica dos veces un evento).
--   - Transacción como unidad: los eventos de una transacción se confirman
--     juntos en el destino (un solo COMMIT) o ninguno. Si uno falla, la
--     transacción completa espera su reintento, y va junta a la DLQ.
--   - Orden por registro: una transacción espera si un evento anterior de
--     uno de sus registros (otra transacción) sigue sin aplicarse, sin sumar
--     intentos. La DLQ no bloquea.
--   - Conflictos con política por tabla (función politica):
--       sucursal, modelo, servicio  : gana Oracle; el cambio de MySQL se rechaza
--       vehículo, ubicación         : gana la fecha más reciente, empate Oracle;
--                                     el kilometraje queda en el mayor
--       cliente                     : fusión por columna
--       contrato                    : gana el confirmado primero; el otro queda
--                                     PENDIENTE_MANUAL (también en doble reserva);
--                                     un contrato cerrado no se modifica (ESTADO_CERRADO)
--       factura, detalle, traslado  : solo inserción (SOLO_INSERCION)
--     Además DUPLICIDAD, ELIMINACION (tombstone), DOMINIO y REGLA_NEGOCIO
--     (el destino rechaza el cambio por una regla de negocio). Todos quedan en
--     log y en rutasur.conflictos_replicacion (archivo 14).
--   - Fallos: reintento con espera 5, 15, 45, 135 s; al quinto intento -> DLQ.
--   - Caída de MySQL o del link: no suma intento ni va a la DLQ. Se libera
--     la reserva, se corta la corrida y queda un log CONEXION.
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

  -- Compara las dos bases; resultado en rutasur.reconciliacion_*.
  -- p_origen: JOB (cada 10 min), OPERADOR (dashboard) o MANUAL.
  PROCEDURE reconciliar(p_origen IN VARCHAR2 DEFAULT 'MANUAL');

  -- Procesa rutasur.acciones_operador: REPROCESAR_DLQ, RESOLVER_CONFLICTO, RECONCILIAR
  PROCEDURE procesar_acciones(p_job IN VARCHAR2 DEFAULT 'MANUAL', p_lote IN PLS_INTEGER DEFAULT 10);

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

  -- reglas que quedan en la tabla de conflictos
  c_regla_oracle   CONSTANT VARCHAR2(200) := 'Sucursales, modelos y servicios: Oracle es la fuente de verdad; el cambio de MySQL se rechaza';
  c_regla_lww      CONSTANT VARCHAR2(200) := 'Última escritura por fecha_ultima_mod_utc (al segundo); empate: gana Oracle; el kilometraje conserva el mayor';
  c_regla_fusion   CONSTANT VARCHAR2(200) := 'Fusión por columna; si las dos bases cambian la misma columna, gana la última escritura (empate: Oracle)';
  c_regla_contrato CONSTANT VARCHAR2(200) := 'Contratos: gana el confirmado primero; el otro queda pendiente para la interfaz';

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
  -- conflicto de un evento: tipo NULL = sin conflicto
  TYPE t_conf IS RECORD (tipo VARCHAR2(20), resultado VARCHAR2(20), estado VARCHAR2(10), regla VARCHAR2(400));
  -- conflicto que se registra cuando la transacción ya se confirmó
  TYPE t_pend IS RECORD (ev t_evento, tabla VARCHAR2(30), msg VARCHAR2(4000), conf t_conf, dst CLOB);
  TYPE t_pends  IS TABLE OF t_pend INDEX BY PLS_INTEGER;
  TYPE t_textos IS TABLE OF VARCHAR2(4000) INDEX BY PLS_INTEGER;

  g_dir           VARCHAR2(12);
  g_job           VARCHAR2(40);
  g_max_intentos  NUMBER := 5;
  g_dst_json      CLOB;              -- fila del destino antes de resolver (tabla de conflictos)
  g_conf          t_conf;            -- conflicto del último evento
  g_sin_conf      t_conf;            -- vacío, para limpiar g_conf
  g_silencio      BOOLEAN := FALSE;  -- comparar sin escribir advertencias de transformación
  g_forzar        BOOLEAN := FALSE;  -- resolución manual: fila completa, sin reglas de conflicto
  g_directo       BOOLEAN := FALSE;  -- con g_forzar: el JSON ya trae nombres y valores de Oracle
  g_tx_ins        VARCHAR2(32767) := ',';   -- 'tabla|id' insertados en la transacción en curso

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
      (p_nivel, p_tipo, g_dir, g_job, p_tabla, SUBSTR(p_evento, 1, 36), SUBSTR(p_registro, 1, 30), p_columna,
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

  -- TIMESTAMP -> DATE cortando las fracciones (sin redondear). El gateway
  -- puede traer la fecha de MySQL sin fracciones: se compara al segundo.
  FUNCTION al_segundo(p IN TIMESTAMP) RETURN DATE IS
  BEGIN
    RETURN TO_DATE(TO_CHAR(p, 'YYYY-MM-DD HH24:MI:SS'), 'YYYY-MM-DD HH24:MI:SS');
  END al_segundo;

  -- Error de conexión con MySQL o con el gateway: no es un fallo del evento.
  -- ORA-28500 también trae errores de datos de MySQL (constraint, tipo...):
  -- solo cuenta como conexión si el mensaje es de conexión (SQLSTATE 08 o
  -- errores 2002-2006, 2013, 2055 del cliente MySQL).
  FUNCTION es_conexion(p_code IN NUMBER, p_pila IN VARCHAR2) RETURN BOOLEAN IS
  BEGIN
    IF p_code IN (-2068, -3113, -3114, -12170, -12514, -12541, -12543, -28511, -28545) THEN
      RETURN TRUE;
    END IF;
    RETURN p_code IN (-28500, -2063)
       AND REGEXP_LIKE(p_pila, '\{08|NativeErr = 20(0[2-6]|13|55)|Lost connection|gone away|Can''t connect', 'i');
  END es_conexion;

  FUNCTION es_verdad(p IN VARCHAR2) RETURN BOOLEAN IS
  BEGIN
    RETURN UPPER(TRIM(p)) IN ('S', '1', 'TRUE', 'Y');
  END es_verdad;

  -- Política de conflictos de cada tabla (por su nombre en Oracle)
  FUNCTION politica(p_tabla IN VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE
             WHEN p_tabla IN ('sucursal', 'modelo_vehiculo', 'servicio_renta')       THEN 'ORACLE_GANA'
             WHEN p_tabla IN ('vehiculo', 'ubicacion_vehiculo')                     THEN 'LWW'
             WHEN p_tabla = 'cliente_renta'                                         THEN 'FUSION'
             WHEN p_tabla = 'contrato_renta'                                        THEN 'PRIMERO_GANA'
             WHEN p_tabla IN ('factura', 'detalle_factura', 'traslado_vehiculo')    THEN 'SOLO_INSERCION'
             ELSE 'LWW'
           END;
  END politica;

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

  -- ¿El valor convertido es igual al texto del otro lado? (p_tol: margen para montos)
  FUNCTION igual(p IN t_valor, p_txt IN VARCHAR2, p_tol IN NUMBER DEFAULT 0) RETURN BOOLEAN IS
  BEGIN
    CASE p.tipo
      WHEN 'N' THEN
        IF p.n IS NULL OR p_txt IS NULL THEN
          RETURN p.n IS NULL AND p_txt IS NULL;
        END IF;
        RETURN ABS(p.n - a_numero(p_txt)) <= p_tol;
      WHEN 'D' THEN
        IF p.d IS NULL OR p_txt IS NULL THEN
          RETURN p.d IS NULL AND p_txt IS NULL;
        END IF;
        RETURN p.d = a_fecha(p_txt);
      WHEN 'T' THEN
        IF p.ts IS NULL OR p_txt IS NULL THEN
          RETURN p.ts IS NULL AND p_txt IS NULL;
        END IF;
        RETURN al_segundo(p.ts) = al_segundo(a_ts(p_txt));
      ELSE
        IF TRIM(p.v) IS NULL OR TRIM(p_txt) IS NULL THEN
          RETURN TRIM(p.v) IS NULL AND TRIM(p_txt) IS NULL;
        END IF;
        RETURN TRIM(p.v) = TRIM(p_txt);
    END CASE;
  EXCEPTION
    WHEN OTHERS THEN
      RETURN FALSE;
  END igual;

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

  -- WHERE por llave a partir de id_registro ('81' o '7-41' en detalle_factura)
  FUNCTION where_id(p_m IN t_mapa, p_id IN VARCHAR2, p_remoto IN BOOLEAN) RETURN VARCHAR2 IS
    v_w VARCHAR2(500);
    v_k PLS_INTEGER := 0;
  BEGIN
    FOR i IN 1 .. p_m.COUNT LOOP
      IF p_m(i).es_pk = 'S' THEN
        v_k := v_k + 1;
        v_w := v_w || CASE WHEN v_k > 1 THEN ' AND ' END
               || obj(CASE WHEN p_remoto THEN p_m(i).columna_mysql ELSE p_m(i).columna_oracle END, p_remoto)
               || ' = ' || a_texto(a_numero(REGEXP_SUBSTR(p_id, '[^-]+', 1, v_k)));
      END IF;
    END LOOP;
    RETURN v_w;
  END where_id;

  -- Lectura con DBMS_SQL: cada columna se define con su tipo, porque el
  -- gateway no convierte DATE ni NUMBER a VARCHAR2 (ORA-28528). Un texto
  -- largo de MySQL llega como LONG.
  PROCEDURE definir(c IN INTEGER, d IN DBMS_SQL.DESC_TAB, n IN INTEGER) IS
    vv VARCHAR2(4000);
    vn NUMBER;
    vd DATE;
    vt TIMESTAMP(6);
  BEGIN
    FOR i IN 1 .. n LOOP
      IF d(i).col_type = 2 THEN                       -- NUMBER
        DBMS_SQL.DEFINE_COLUMN(c, i, vn);
      ELSIF d(i).col_type = 12 THEN                   -- DATE
        DBMS_SQL.DEFINE_COLUMN(c, i, vd);
      ELSIF d(i).col_type IN (180, 181, 231) THEN     -- TIMESTAMP
        DBMS_SQL.DEFINE_COLUMN(c, i, vt);
      ELSIF d(i).col_type = 8 THEN                    -- LONG
        DBMS_SQL.DEFINE_COLUMN_LONG(c, i);
      ELSE
        DBMS_SQL.DEFINE_COLUMN(c, i, vv, 4000);
      END IF;
    END LOOP;
  END definir;

  -- Valor de la columna i como texto, con el formato de los JSON de los triggers
  FUNCTION texto_col(c IN INTEGER, i IN INTEGER, p_tipo IN INTEGER) RETURN VARCHAR2 IS
    vv  VARCHAR2(4000);
    vn  NUMBER;
    vd  DATE;
    vt  TIMESTAMP(6);
    v_l INTEGER;
  BEGIN
    IF p_tipo = 2 THEN
      DBMS_SQL.COLUMN_VALUE(c, i, vn);
      RETURN a_texto(vn);
    ELSIF p_tipo = 12 THEN
      DBMS_SQL.COLUMN_VALUE(c, i, vd);
      RETURN TO_CHAR(vd, 'YYYY-MM-DD"T"HH24:MI:SS');
    ELSIF p_tipo IN (180, 181, 231) THEN
      DBMS_SQL.COLUMN_VALUE(c, i, vt);
      RETURN TO_CHAR(vt, 'YYYY-MM-DD"T"HH24:MI:SS.FF6');
    ELSIF p_tipo = 8 THEN
      DBMS_SQL.COLUMN_VALUE_LONG(c, i, 4000, 0, vv, v_l);
      RETURN TRIM(vv);
    END IF;
    DBMS_SQL.COLUMN_VALUE(c, i, vv);
    RETURN TRIM(vv);
  END texto_col;

  -- Una fila como JSON, con los nombres del lado que se lee. NULL si no existe.
  -- No hace COMMIT (si se lee de MySQL, lo cierra quien llama).
  FUNCTION leer_fila(p_m IN t_mapa, p_where IN VARCHAR2, p_remoto IN BOOLEAN) RETURN CLOB IS
    c    INTEGER;
    n    INTEGER;
    d    DBMS_SQL.DESC_TAB;
    v_s  VARCHAR2(4000);
    v_t  VARCHAR2(4000);
    v_c  VARCHAR2(30);
    o    JSON_OBJECT_T := JSON_OBJECT_T();
    v_ok BOOLEAN := FALSE;
  BEGIN
    FOR i IN 1 .. p_m.COUNT LOOP
      v_s := v_s || CASE WHEN i > 1 THEN ', ' END
             || obj(CASE WHEN p_remoto THEN p_m(i).columna_mysql ELSE p_m(i).columna_oracle END, p_remoto);
    END LOOP;
    c := DBMS_SQL.OPEN_CURSOR;
    DBMS_SQL.PARSE(c, 'SELECT ' || v_s || ' FROM '
        || tabla_sql(CASE WHEN p_remoto THEN p_m(1).tabla_mysql ELSE p_m(1).tabla_oracle END, p_remoto)
        || ' WHERE ' || p_where, DBMS_SQL.NATIVE);
    DBMS_SQL.DESCRIBE_COLUMNS(c, n, d);
    definir(c, d, n);
    IF DBMS_SQL.EXECUTE_AND_FETCH(c) > 0 THEN
      v_ok := TRUE;
      FOR i IN 1 .. n LOOP
        v_c := CASE WHEN p_remoto THEN p_m(i).columna_mysql ELSE p_m(i).columna_oracle END;
        v_t := texto_col(c, i, d(i).col_type);
        IF d(i).col_type = 2 THEN
          o.put(v_c, a_numero(v_t));
        ELSE
          o.put(v_c, v_t);
        END IF;
      END LOOP;
    END IF;
    DBMS_SQL.CLOSE_CURSOR(c);
    -- sin COMMIT: en el envío corre dentro de la transacción que se aplica en MySQL
    RETURN CASE WHEN v_ok THEN o.to_clob END;
  EXCEPTION
    WHEN OTHERS THEN
      BEGIN
        IF DBMS_SQL.IS_OPEN(c) THEN DBMS_SQL.CLOSE_CURSOR(c); END IF;
      EXCEPTION
        WHEN OTHERS THEN NULL;
      END;
      RAISE;
  END leer_fila;

  -- ------------------------------------------------------------------
  -- Transformación de una columna (dirección en g_dir).
  -- Recibe el valor del JSON de origen y devuelve el valor de destino.
  -- Si se pierde información (truncado, redondeo, rango) lo deja en log,
  -- salvo que se esté comparando (g_silencio).
  -- Con g_directo no transforma: el valor ya viene como en Oracle.
  -- ------------------------------------------------------------------
  FUNCTION convertir(p_m IN rutasur.mapeo_replicacion%ROWTYPE, p_txt IN VARCHAR2,
                     p_tabla IN VARCHAR2, p_evento IN VARCHAR2, p_registro IN VARCHAR2)
           RETURN t_valor IS
    r        t_valor;
    a_mysql  BOOLEAN := (g_dir = c_envio);
    v_num    NUMBER;
    v_vuelta VARCHAR2(4000);
    v_largo  NUMBER;
    v_col    VARCHAR2(30) := CASE WHEN g_dir = c_envio OR g_directo THEN p_m.columna_oracle ELSE p_m.columna_mysql END;
    v_dirpkg VARCHAR2(20) := CASE WHEN g_dir = c_envio THEN rutasur.pkg_transformacion.c_oracle_to_mysql
                                  ELSE rutasur.pkg_transformacion.c_mysql_to_oracle END;

    PROCEDURE aviso(p_conv IN VARCHAR2, p_msg IN VARCHAR2) IS
    BEGIN
      IF NOT g_silencio THEN
        escribir_log('ADVERTENCIA', 'TRANSFORMACION', p_tabla, p_evento, p_registro, v_col, p_txt, p_conv, p_msg);
      END IF;
    END aviso;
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

    -- valor que ya viene como en Oracle (resolución manual)
    IF g_directo THEN
      CASE r.tipo
        WHEN 'N' THEN r.n  := a_numero(p_txt);
        WHEN 'D' THEN r.d  := a_fecha(p_txt);
        WHEN 'T' THEN r.ts := a_ts(p_txt);
        ELSE          r.v  := p_txt;
      END CASE;
      RETURN r;
    END IF;

    CASE p_m.transformacion
      WHEN 'DIRECTO_N' THEN
        r.n := a_numero(p_txt);

      WHEN 'TEXTO' THEN
        v_largo := CASE WHEN a_mysql THEN p_m.largo_mysql ELSE p_m.largo_oracle END;
        r.v := SUBSTR(p_txt, 1, v_largo);
        -- En Oracle el largo de las columnas se mide en bytes y una letra con
        -- tilde ocupa 2: se recorta hasta que quepa
        IF NOT a_mysql THEN
          WHILE LENGTHB(r.v) > v_largo LOOP
            r.v := SUBSTR(r.v, 1, LENGTH(r.v) - 1);
          END LOOP;
        END IF;
        IF LENGTH(r.v) < LENGTH(p_txt) THEN
          aviso(r.v, 'Texto truncado de ' || LENGTH(p_txt) || ' a ' || LENGTH(r.v) || ' caracteres');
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
          aviso(a_texto(r.n), 'Redondeo de moneda: al regresar queda ' || v_vuelta);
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
          aviso(a_texto(r.n), 'Prioridad con pérdida: al regresar queda ' || v_vuelta);
        END IF;

      WHEN 'COMBUSTIBLE' THEN
        IF a_mysql THEN
          v_num := a_numero(p_txt);
          r.v := rutasur.pkg_transformacion.combustible_oracle_to_mysql(v_num);
          v_vuelta := a_texto(rutasur.pkg_transformacion.combustible_mysql_to_oracle(r.v));
          IF a_numero(v_vuelta) <> v_num THEN
            aviso(r.v, 'Combustible aproximado: al regresar queda ' || v_vuelta || '%');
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

  -- Regla de equivalencia: un par Oracle/MySQL es consistente si al convertir
  -- cualquiera de los dos se obtiene el otro (pérdidas de prioridad,
  -- combustible, moneda y truncado incluidas). Montos: margen de 0.01.
  FUNCTION equivalente(p_m IN rutasur.mapeo_replicacion%ROWTYPE, p_ora IN VARCHAR2, p_my IN VARCHAR2)
           RETURN BOOLEAN IS
    v_m   rutasur.mapeo_replicacion%ROWTYPE := p_m;
    v_dir VARCHAR2(12) := g_dir;
    v_tol NUMBER := 0;
    v_ok  BOOLEAN := FALSE;
  BEGIN
    IF p_ora IS NULL AND p_my IS NULL THEN
      RETURN TRUE;
    END IF;
    IF v_m.transformacion = 'TOTAL' THEN
      v_m.transformacion := 'MONEDA';
    END IF;
    IF v_m.transformacion = 'MONEDA' THEN
      v_tol := 0.01;
    END IF;
    g_silencio := TRUE;
    BEGIN
      g_dir := c_envio;
      v_ok := igual(convertir(v_m, p_ora, v_m.tabla_mysql, NULL, NULL), p_my, v_tol);
    EXCEPTION
      WHEN OTHERS THEN v_ok := FALSE;
    END;
    IF NOT NVL(v_ok, FALSE) THEN
      BEGIN
        g_dir := c_recepcion;
        v_ok := igual(convertir(v_m, p_my, v_m.tabla_oracle, NULL, NULL), p_ora, v_tol);
      EXCEPTION
        WHEN OTHERS THEN v_ok := FALSE;
      END;
    END IF;
    g_silencio := FALSE;
    g_dir := v_dir;
    RETURN NVL(v_ok, FALSE);
  END equivalente;

  -- ------------------------------------------------------------------
  -- Conflictos: se guardan al confirmar la transacción (registrar_pendientes).
  -- Si el evento se vuelve a evaluar (corrida interrumpida), no se repite
  -- la fila de conflictos_replicacion.
  -- ------------------------------------------------------------------
  PROCEDURE guardar_conflicto(p_lista IN OUT NOCOPY t_pends, p_ev IN t_evento,
                              p_tabla IN VARCHAR2, p_msg IN VARCHAR2) IS
    k PLS_INTEGER := p_lista.COUNT + 1;
  BEGIN
    p_lista(k).ev    := p_ev;
    p_lista(k).tabla := p_tabla;
    p_lista(k).msg   := p_msg;
    p_lista(k).conf  := g_conf;
    p_lista(k).dst   := g_dst_json;
  END guardar_conflicto;

  -- Sin COMMIT: va en la misma transacción local que marca los eventos
  PROCEDURE registrar_pendientes(p_lista IN t_pends) IS
    v_n NUMBER;
  BEGIN
    FOR k IN 1 .. p_lista.COUNT LOOP
      escribir_log('ADVERTENCIA', 'CONFLICTO', p_lista(k).tabla, p_lista(k).ev.id_evento,
          p_lista(k).ev.id_registro, p_mensaje => p_lista(k).ev.operacion || ' ' || p_lista(k).msg);
      SELECT COUNT(*) INTO v_n FROM rutasur.conflictos_replicacion
       WHERE id_evento = p_lista(k).ev.id_evento;
      IF v_n = 0 THEN
        INSERT INTO rutasur.conflictos_replicacion
          (direccion, tabla, id_registro, id_evento, tipo, version_origen, version_destino,
           regla_aplicada, resultado, estado)
        VALUES
          (g_dir, p_lista(k).tabla, p_lista(k).ev.id_registro, p_lista(k).ev.id_evento,
           p_lista(k).conf.tipo, NVL(p_lista(k).ev.despues, p_lista(k).ev.antes), p_lista(k).dst,
           p_lista(k).conf.regla, p_lista(k).conf.resultado, p_lista(k).conf.estado);
      END IF;
    END LOOP;
  END registrar_pendientes;

  -- ------------------------------------------------------------------
  -- Aplica un evento en el destino.
  --   p_remoto = TRUE : destino MySQL (envío);  FALSE : destino Oracle
  -- No hace COMMIT: eso lo decide quien llama.
  -- p_estado = APLICADO o CONFLICTO; si hubo conflicto (aunque se haya
  -- aplicado) queda en g_conf. Un error se lanza como excepción (el que
  -- llama lo reintenta).
  -- ------------------------------------------------------------------
  PROCEDURE aplicar_evento(p_evento IN t_evento, p_remoto IN BOOLEAN,
                           p_estado OUT VARCHAR2, p_msg OUT VARCHAR2, p_tabla_dst OUT VARCHAR2) IS
    TYPE t_vals  IS TABLE OF t_valor INDEX BY PLS_INTEGER;
    TYPE t_flags IS TABLE OF BOOLEAN INDEX BY PLS_INTEGER;
    p_ev       t_evento := p_evento;   -- copia: en la resolución manual cambia la operación
    m          t_mapa;
    v_fila     JSON_OBJECT_T;
    v_cols     VARCHAR2(4000) := ',';
    v_omite    VARCHAR2(4000) := ',';  -- fusión: columnas en las que se queda el destino
    v_aplica   VARCHAR2(4000);         -- fusión: columnas que se aplican
    v_where    VARCHAR2(500);
    v_existe   BOOLEAN := TRUE;
    v_ver      NUMBER;
    v_elim     VARCHAR2(10);
    v_fdst     DATE;              -- fecha_ultima_mod_utc del destino, al segundo
    v_forig    TIMESTAMP(6);      -- la del evento (origen)
    v_tora     VARCHAR2(30);      -- tabla en Oracle: define la política
    v_pol      VARCHAR2(20);
    v_gana     CHAR(1);           -- concurrente: O gana el origen, D el destino
    v_completa BOOLEAN := FALSE;  -- gana el origen: va la fila completa
    v_fusion   BOOLEAN := FALSE;  -- cliente: se decide columna por columna
    v_resuelto VARCHAR2(1000);    -- mensaje de un conflicto que sí se aplica
    v_dup      VARCHAR2(1000);
    v_regla    VARCHAR2(900);
    v_km       NUMBER;
    e_dominio  EXCEPTION;         -- convertir no pudo transformar un valor
    PRAGMA EXCEPTION_INIT(e_dominio, -20110);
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
      RETURN CASE WHEN p_remoto OR g_directo THEN m(i).columna_oracle ELSE m(i).columna_mysql END;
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

    -- posición de una columna en el mapa, por su nombre en Oracle
    FUNCTION idx(p_col IN VARCHAR2) RETURN PLS_INTEGER IS
    BEGIN
      FOR i IN 1 .. m.COUNT LOOP
        IF m(i).columna_oracle = p_col THEN
          RETURN i;
        END IF;
      END LOOP;
      RETURN NULL;
    END idx;

    -- fila del destino como JSON (nombres del destino); NULL si no existe o
    -- no se pudo leer (no impide registrar el conflicto)
    FUNCTION fila_destino(p_where IN VARCHAR2 DEFAULT NULL) RETURN CLOB IS
    BEGIN
      RETURN leer_fila(m, NVL(p_where, v_where), p_remoto);
    EXCEPTION
      WHEN OTHERS THEN
        RETURN NULL;
    END fila_destino;

    -- valor actual en el destino de una columna (por su nombre en Oracle)
    FUNCTION valor_dst(p_col IN VARCHAR2) RETURN VARCHAR2 IS
      i PLS_INTEGER := idx(p_col);
    BEGIN
      IF g_dst_json IS NULL THEN
        g_dst_json := fila_destino;
      END IF;
      IF g_dst_json IS NULL OR i IS NULL THEN
        RETURN NULL;
      END IF;
      RETURN json_valor(JSON_OBJECT_T.parse(g_dst_json),
                        CASE WHEN p_remoto THEN m(i).columna_mysql ELSE m(i).columna_oracle END);
    END valor_dst;

    -- valor del evento (columna de Oracle) convertido al destino
    FUNCTION valor_ev(p_col IN VARCHAR2) RETURN t_valor IS
      i PLS_INTEGER := idx(p_col);
      v t_valor;
    BEGIN
      g_silencio := TRUE;
      v := convertir(m(i), json_valor(v_fila, src(i)), p_tabla_dst, p_ev.id_evento, p_ev.id_registro);
      g_silencio := FALSE;
      RETURN v;
    EXCEPTION
      WHEN OTHERS THEN
        g_silencio := FALSE;
        RAISE;
    END valor_ev;

    -- estado de contrato del destino con los valores de Oracle
    FUNCTION estado_ora(p_val IN VARCHAR2) RETURN VARCHAR2 IS
    BEGIN
      IF p_val IS NULL OR NOT p_remoto THEN
        RETURN UPPER(TRIM(p_val));
      END IF;
      RETURN rutasur.pkg_transformacion.mapear_enum(m(idx('estado_contrato')).dominio, TRIM(p_val),
                                                    rutasur.pkg_transformacion.c_mysql_to_oracle);
    EXCEPTION
      WHEN OTHERS THEN
        RETURN UPPER(TRIM(p_val));
    END estado_ora;

    PROCEDURE marcar_conf(p_tipo IN VARCHAR2, p_res IN VARCHAR2, p_est IN VARCHAR2, p_regla IN VARCHAR2) IS
    BEGIN
      g_conf.tipo      := p_tipo;
      g_conf.resultado := p_res;
      g_conf.estado    := p_est;
      g_conf.regla     := p_regla;
    END marcar_conf;

    -- conflicto que no se aplica
    PROCEDURE conflicto(p_tipo IN VARCHAR2, p_res IN VARCHAR2, p_est IN VARCHAR2,
                        p_regla IN VARCHAR2, p_texto IN VARCHAR2) IS
    BEGIN
      p_estado := 'CONFLICTO';
      p_msg    := p_texto;
      marcar_conf(p_tipo, p_res, p_est, p_regla);
      IF g_dst_json IS NULL THEN
        g_dst_json := fila_destino;
      END IF;
    END conflicto;

    -- concurrente que sí se aplica (gana el origen o fusión)
    PROCEDURE resuelto(p_res IN VARCHAR2, p_regla IN VARCHAR2, p_texto IN VARCHAR2) IS
    BEGIN
      v_resuelto := p_texto;
      marcar_conf('CONCURRENTE', p_res, 'RESUELTO', p_regla);
    END resuelto;

    PROCEDURE ya_aplicado(p_texto IN VARCHAR2) IS
    BEGIN
      p_estado := 'APLICADO';
      p_msg    := p_texto;
    END ya_aplicado;

    -- texto de las dos fechas para el log
    FUNCTION fechas RETURN VARCHAR2 IS
    BEGIN
      RETURN '(origen ' || TO_CHAR(al_segundo(v_forig), 'YYYY-MM-DD HH24:MI:SS')
          || ', destino ' || TO_CHAR(v_fdst, 'YYYY-MM-DD HH24:MI:SS') || ' UTC)';
    END fechas;

    -- vehículo que pierde por fecha: el kilometraje igual sube si el origen trae más
    PROCEDURE subir_km(p_nota OUT VARCHAR2) IS
      i    PLS_INTEGER := idx('kilometraje');
      v_ko NUMBER;
      v_kd NUMBER;
    BEGIN
      v_ko := a_numero(json_valor(v_fila, src(i)));
      v_kd := a_numero(valor_dst('kilometraje'));
      IF v_ko > v_kd THEN
        EXECUTE IMMEDIATE 'UPDATE ' || tabla_sql(p_tabla_dst, p_remoto) || ' SET ' || dst(i)
                       || ' = :1 WHERE ' || v_where USING v_ko;
        p_nota := '; kilometraje: queda el mayor (' || a_texto(v_ko) || ')';
      END IF;
    END subir_km;

    -- Doble reserva: el destino ya tiene otro contrato activo del mismo
    -- vehículo con fechas traslapadas. Gana el confirmado primero (fecha
    -- menor; empate: Oracle). TRUE si este evento pierde (no se aplica).
    FUNCTION doble_reserva RETURN BOOLEAN IS
      v_veh   t_valor;
      v_ini   t_valor;
      v_fin   t_valor;
      v_est   t_valor;
      cur     SYS_REFCURSOR;
      v_sql2  VARCHAR2(2000);
      v_otro  NUMBER;
      v_fotro DATE;
      v_eotro VARCHAR2(4000);
      v_hay   BOOLEAN := FALSE;
    BEGIN
      v_veh := valor_ev('id_vehiculo');
      v_ini := valor_ev('fecha_inicio');
      v_fin := valor_ev('fecha_fin');
      v_est := valor_ev('estado_contrato');
      IF NVL(estado_ora(v_est.v), '-') NOT IN ('RESERVADO', 'ACTIVO')
         OR v_veh.n IS NULL OR v_ini.d IS NULL OR v_fin.d IS NULL THEN
        RETURN FALSE;
      END IF;
      v_sql2 := 'SELECT ' || dst(idx('id_contrato')) || ', '
             || CASE WHEN p_remoto THEN dst(idx('fecha_ultima_mod_utc'))
                     ELSE 'TO_DATE(TO_CHAR(fecha_ultima_mod_utc, ''YYYY-MM-DD HH24:MI:SS''), ''YYYY-MM-DD HH24:MI:SS'')' END
             || ', ' || dst(idx('estado_contrato'))
             || ' FROM ' || tabla_sql(p_tabla_dst, p_remoto)
             || ' WHERE ' || dst(idx('id_vehiculo')) || ' = :1 AND ' || dst(idx('id_contrato')) || ' <> :2'
             || ' AND ' || dst(idx('eliminado')) || ' = :3'
             || ' AND ' || dst(idx('fecha_inicio')) || ' < :4 AND ' || dst(idx('fecha_fin')) || ' > :5';
      IF p_remoto THEN
        OPEN cur FOR v_sql2 USING v_veh.n, v_pk, 0, v_fin.d, v_ini.d;
      ELSE
        OPEN cur FOR v_sql2 USING v_veh.n, v_pk, 'N', v_fin.d, v_ini.d;
      END IF;
      LOOP
        FETCH cur INTO v_otro, v_fotro, v_eotro;
        EXIT WHEN cur%NOTFOUND;
        IF estado_ora(v_eotro) IN ('RESERVADO', 'ACTIVO') THEN
          v_hay := TRUE;
          EXIT;
        END IF;
      END LOOP;
      CLOSE cur;
      IF NOT v_hay THEN
        RETURN FALSE;
      END IF;
      IF v_forig IS NOT NULL AND v_fotro IS NOT NULL
         AND (al_segundo(v_forig) < v_fotro OR (al_segundo(v_forig) = v_fotro AND p_remoto)) THEN
        -- este se confirmó primero: se aplica; el otro pierde cuando su
        -- evento llegue al otro motor
        escribir_log('ADVERTENCIA', 'CONFLICTO', p_tabla_dst, p_ev.id_evento, p_ev.id_registro,
            p_mensaje => 'DOBLE_RESERVA: este contrato se confirmó primero y se aplica; el contrato '
                         || a_texto(v_otro) || ' queda pendiente en el otro motor');
        RETURN FALSE;
      END IF;
      g_dst_json := fila_destino(dst(idx('id_contrato')) || ' = ' || a_texto(v_otro));
      conflicto('DOBLE_RESERVA', 'PENDIENTE_MANUAL', 'PENDIENTE', c_regla_contrato,
                'DOBLE_RESERVA: el vehículo ya tiene el contrato ' || a_texto(v_otro)
                || ' con fechas traslapadas, confirmado antes');
      RETURN TRUE;
    EXCEPTION
      WHEN OTHERS THEN
        IF cur%ISOPEN THEN CLOSE cur; END IF;
        RAISE;
    END doble_reserva;
  BEGIN
    g_dst_json := NULL;
    g_conf     := g_sin_conf;
    g_silencio := FALSE;
    m := cargar_mapa(p_ev.tabla, NOT p_remoto AND NOT g_directo);
    p_tabla_dst := CASE WHEN p_remoto THEN m(1).tabla_mysql ELSE m(1).tabla_oracle END;
    v_tora := m(1).tabla_oracle;
    v_pol  := politica(v_tora);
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
                     -- la fecha se lee como DATE: el gateway la entrega así y no la
                     -- convierte a TIMESTAMP (ORA-28528); en Oracle se corta al segundo
                     || ', ' || CASE WHEN p_remoto THEN obj('fecha_ultima_mod_utc', p_remoto)
                                     ELSE 'TO_DATE(TO_CHAR(fecha_ultima_mod_utc, ''YYYY-MM-DD HH24:MI:SS''),'
                                          || ' ''YYYY-MM-DD HH24:MI:SS'')' END
                     || ' FROM ' || tabla_sql(p_tabla_dst, p_remoto) || ' WHERE ' || v_where
         INTO v_ver, v_elim, v_fdst;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_existe := FALSE;
    END;
    v_forig := a_ts(json_valor(v_fila, 'fecha_ultima_mod_utc'));

    -- 3. Reglas de conflicto, en este orden
    IF g_forzar THEN
      -- resolución desde el dashboard: la fila elegida va completa
      p_ev.operacion := CASE WHEN v_existe THEN 'UPDATE' ELSE 'INSERT' END;
      v_completa := v_existe;
    -- solo inserción (un UPDATE de la misma transacción que insertó el registro sí pasa)
    ELSIF v_pol = 'SOLO_INSERCION' AND p_ev.operacion IN ('UPDATE', 'DELETE')
          AND INSTR(g_tx_ins, ',' || v_tora || '|' || p_ev.id_registro || ',') = 0 THEN
      conflicto('SOLO_INSERCION', 'RECHAZADO', 'PENDIENTE',
                'Solo inserción: ' || v_tora || ' no acepta UPDATE ni DELETE replicados',
                'SOLO_INSERCION: ' || p_ev.operacion || ' rechazado, la tabla solo admite inserciones');
      RETURN;
    ELSIF p_ev.operacion = 'INSERT' AND v_existe THEN
      IF v_ver = p_ev.version_nueva THEN
        ya_aplicado('El registro ya existía con la misma versión');
      ELSIF p_ev.id_transaccion LIKE 'ci-%' THEN
        ya_aplicado('Carga inicial: el registro ya existía en destino');
      ELSE
        conflicto('DUPLICIDAD', 'PENDIENTE_MANUAL', 'PENDIENTE',
                  'El registro ya existe en destino con otra versión: se resuelve desde la interfaz',
                  'DUPLICIDAD: el registro ya existe en destino (versión ' || v_ver || ')');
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
        conflicto('ELIMINACION', 'RECHAZADO', 'RESUELTO',
                  'Tombstone: un UPDATE no recrea un registro eliminado',
                  'ELIMINACION: UPDATE sobre un registro eliminado (tombstone); no se recrea');
      END IF;
      RETURN;
    -- misma versión: ya aplicado solo si también coincide la fecha; con otra
    -- fecha es un cambio distinto en cada base (concurrente)
    ELSIF p_ev.operacion = 'UPDATE' AND v_ver = p_ev.version_nueva
          AND (v_forig IS NULL OR v_fdst IS NULL OR al_segundo(v_forig) = v_fdst) THEN
      ya_aplicado('El destino ya tiene esta versión');
      RETURN;
    -- contrato cerrado en el destino: no acepta cambios
    ELSIF v_tora = 'contrato_renta' AND p_ev.operacion IN ('UPDATE', 'DELETE')
          AND NVL(estado_ora(valor_dst('estado_contrato')), '-') IN ('FINALIZADO', 'CANCELADO') THEN
      conflicto('ESTADO_CERRADO', 'RECHAZADO', 'PENDIENTE',
                'Un contrato FINALIZADO o CANCELADO no se modifica',
                'ESTADO_CERRADO: el contrato está ' || estado_ora(valor_dst('estado_contrato'))
                || ' en destino; el cambio no se aplica');
      RETURN;
    ELSIF p_ev.operacion = 'UPDATE' AND p_ev.version_anterior IS NOT NULL
          AND v_ver <> p_ev.version_anterior THEN
      -- CONCURRENTE: lo resuelve la política de la tabla
      IF g_dst_json IS NULL THEN
        g_dst_json := fila_destino;   -- versión del destino antes de resolver
      END IF;
      IF v_forig IS NULL OR v_fdst IS NULL THEN
        conflicto('CONCURRENTE', 'PENDIENTE_MANUAL', 'PENDIENTE',
                  'Sin fecha para comparar: se resuelve desde la interfaz',
                  'CONCURRENTE: versión en destino ' || v_ver || ', se esperaba '
                  || p_ev.version_anterior || '; sin fecha para comparar');
        RETURN;
      END IF;
      -- gana la más reciente; empate: Oracle (en el envío el origen es Oracle)
      v_gana := CASE WHEN al_segundo(v_forig) > v_fdst THEN 'O'
                     WHEN al_segundo(v_forig) < v_fdst THEN 'D'
                     WHEN p_remoto THEN 'O'
                     ELSE 'D' END;
      CASE v_pol
        WHEN 'ORACLE_GANA' THEN
          IF p_remoto THEN
            resuelto('GANA_ORIGEN', c_regla_oracle,
                     'CONCURRENTE resuelto: gana origen (Oracle es la fuente de verdad) ' || fechas);
          ELSE
            conflicto('CONCURRENTE', 'RECHAZADO', 'RESUELTO', c_regla_oracle,
                      'CONCURRENTE resuelto: gana destino (Oracle es la fuente de verdad); '
                      || 'el cambio de MySQL se rechaza ' || fechas);
            RETURN;
          END IF;
        WHEN 'PRIMERO_GANA' THEN
          -- gana el cambio confirmado primero (fecha menor); empate: Oracle
          v_gana := CASE WHEN al_segundo(v_forig) < v_fdst THEN 'O'
                         WHEN al_segundo(v_forig) > v_fdst THEN 'D'
                         WHEN p_remoto THEN 'O'
                         ELSE 'D' END;
          IF v_gana = 'O' THEN
            resuelto('GANA_ORIGEN', c_regla_contrato,
                     'CONCURRENTE resuelto: gana origen (confirmado primero) ' || fechas);
          ELSE
            conflicto('CONCURRENTE', 'PENDIENTE_MANUAL', 'PENDIENTE', c_regla_contrato,
                      'CONCURRENTE: gana destino (confirmado primero); este cambio queda pendiente '
                      || 'para la interfaz ' || fechas);
            RETURN;
          END IF;
        WHEN 'FUSION' THEN
          v_fusion := TRUE;   -- se decide columna por columna en 4b
        ELSE
          -- LWW (vehículo, ubicación)
          IF v_gana = 'O' THEN
            resuelto('GANA_ORIGEN', c_regla_lww,
                     'CONCURRENTE resuelto: gana origen'
                     || CASE WHEN al_segundo(v_forig) = v_fdst THEN ', empate (gana Oracle)' END
                     || ' ' || fechas);
          ELSE
            IF v_tora = 'vehiculo' THEN
              subir_km(v_resuelto);
            END IF;
            conflicto('CONCURRENTE', 'GANA_DESTINO', 'RESUELTO', c_regla_lww,
                      'CONCURRENTE resuelto: gana destino'
                      || CASE WHEN al_segundo(v_forig) = v_fdst THEN ', empate (gana Oracle)' END
                      || ' ' || fechas || v_resuelto);
            RETURN;
          END IF;
      END CASE;
      v_completa := NOT v_fusion;   -- gana el origen: sigue abajo sin chequeo de versión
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

    -- 4b. Qué columnas van: INSERT todas; UPDATE solo las modificadas;
    -- concurrente ganado por el origen: todas las que trae el JSON, para que
    -- las dos bases queden con la fila del ganador
    IF p_ev.operacion = 'UPDATE' AND p_ev.columnas IS NOT NULL THEN
      DECLARE
        a JSON_ARRAY_T := JSON_ARRAY_T.parse(p_ev.columnas);
      BEGIN
        FOR k IN 0 .. a.get_size - 1 LOOP
          v_cols := v_cols || LOWER(a.get_string(k)) || ',';
        END LOOP;
      END;
    END IF;

    -- fusión (cliente): una columna modificada se aplica si el destino no la
    -- cambió (sigue igual al "antes" del evento); si las dos bases la
    -- cambiaron, gana la escritura más reciente
    IF v_fusion THEN
      DECLARE
        v_antes JSON_OBJECT_T := JSON_OBJECT_T.parse(NVL(p_ev.antes, '{}'));
        v_igual BOOLEAN;
      BEGIN
        FOR i IN 1 .. m.COUNT LOOP
          IF m(i).es_pk = 'N' AND INSTR(v_cols, ',' || src(i) || ',') > 0 THEN
            BEGIN
              g_silencio := TRUE;
              v_igual := igual(convertir(m(i), json_valor(v_antes, src(i)), p_tabla_dst,
                                         p_ev.id_evento, p_ev.id_registro),
                               valor_dst(m(i).columna_oracle));
              g_silencio := FALSE;
            EXCEPTION
              WHEN OTHERS THEN
                g_silencio := FALSE;
                v_igual := FALSE;
            END;
            IF NVL(v_igual, FALSE) OR v_gana = 'O' THEN
              v_aplica := v_aplica || CASE WHEN v_aplica IS NOT NULL THEN ', ' END || src(i);
            ELSE
              v_omite := v_omite || src(i) || ',';
            END IF;
          END IF;
        END LOOP;
      END;
      resuelto(CASE WHEN v_aplica IS NULL THEN 'GANA_DESTINO' ELSE 'GANA_ORIGEN' END, c_regla_fusion,
               'CONCURRENTE resuelto por fusión: se aplica [' || v_aplica || '], se conserva el destino en ['
               || REPLACE(TRIM(BOTH ',' FROM v_omite), ',', ', ') || '] ' || fechas);
    END IF;

    FOR i IN 1 .. m.COUNT LOOP
      v_usar(i) := p_ev.operacion = 'INSERT'
                   OR (m(i).es_pk = 'N'
                       AND ((INSTR(v_cols, ',' || src(i) || ',') > 0
                             AND INSTR(v_omite, ',' || src(i) || ',') = 0)
                            OR src(i) = 'version_registro'
                            OR (src(i) = 'fecha_ultima_mod_utc' AND (NOT v_fusion OR v_gana = 'O'))
                            OR (v_completa AND v_fila.has(src(i)))));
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

    -- 4c. Transformar. Un valor que no se puede transformar (-20110) es un
    -- conflicto de DOMINIO: no se reintenta y la replicación sigue.
    BEGIN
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
        IF v_directo.n <> v_val(i).n AND NOT g_silencio THEN
          escribir_log('ADVERTENCIA', 'TRANSFORMACION', p_tabla_dst, p_ev.id_evento, p_ev.id_registro, src(i),
              json_valor(v_fila, src(i)), a_texto(v_val(i).n),
              'Total recalculado en destino (conversión directa daba ' || a_texto(v_directo.n) || ')');
        END IF;
      END IF;
    END LOOP;
    EXCEPTION
      WHEN e_dominio THEN
        conflicto('DOMINIO', 'PENDIENTE_MANUAL', 'PENDIENTE',
                  'Valor que no se puede transformar: se corrige desde la interfaz',
                  'DOMINIO: ' || SUBSTR(SQLERRM, 12));   -- sin el "ORA-20110: "
        RETURN;
    END;

    -- vehículo: aunque gane el origen, el kilometraje nunca baja
    IF v_completa AND v_tora = 'vehiculo' THEN
      FOR i IN 1 .. m.COUNT LOOP
        IF m(i).columna_oracle = 'kilometraje' AND v_usar(i) THEN
          v_km := a_numero(valor_dst('kilometraje'));
          IF v_km > v_val(i).n THEN
            v_val(i).n := v_km;
            v_resuelto := v_resuelto || '; kilometraje: se conserva el mayor (' || a_texto(v_km) || ')';
          END IF;
        END IF;
      END LOOP;
    END IF;
    -- fusión: la versión queda en la mayor de las dos (las dos bases terminan igual)
    IF v_fusion THEN
      FOR i IN 1 .. m.COUNT LOOP
        IF m(i).columna_oracle = 'version_registro' AND v_val.EXISTS(i) THEN
          v_val(i).n := GREATEST(NVL(v_val(i).n, 0), NVL(v_ver, 0));
        END IF;
      END LOOP;
    END IF;

    -- 4d. Contrato que reserva un vehículo: revisar doble reserva en el destino
    IF v_tora = 'contrato_renta' AND NOT g_forzar
       AND (p_ev.operacion = 'INSERT'
            OR INSTR(v_cols, ',' || src(idx('id_vehiculo')) || ',') > 0
            OR INSTR(v_cols, ',' || src(idx('fecha_inicio')) || ',') > 0
            OR INSTR(v_cols, ',' || src(idx('fecha_fin')) || ',') > 0
            OR INSTR(v_cols, ',' || src(idx('estado_contrato')) || ',') > 0) THEN
      IF doble_reserva THEN
        RETURN;
      END IF;
    END IF;

    -- 4e. Armar y ejecutar el INSERT / UPDATE con binds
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
        -- INSERT con documento, placa o VIN que ya existe con otro id: DUPLICIDAD
        IF p_ev.operacion = 'INSERT' AND NOT g_forzar
           AND (SQLCODE = -1
                OR (SQLCODE IN (-28500, -2063)
                    AND REGEXP_LIKE(DBMS_UTILITY.FORMAT_ERROR_STACK, 'Duplicate entry|NativeErr = 1062', 'i'))) THEN
          v_dup := SUBSTR(SQLERRM, 1, 900);
        END IF;
        -- El destino rechazó el cambio por una regla de negocio (SIGNAL en
        -- MySQL, errores -20200 a -20299 en Oracle): es un conflicto, no un
        -- error que se reintenta
        IF (SQLCODE IN (-28500, -2063)
            AND INSTR(DBMS_UTILITY.FORMAT_ERROR_STACK, 'NativeErr = 1644') > 0)
           OR SQLCODE BETWEEN -20299 AND -20200 THEN
          v_regla := SUBSTR(DBMS_UTILITY.FORMAT_ERROR_STACK, 1, 900);
        END IF;
        IF DBMS_SQL.IS_OPEN(c) THEN DBMS_SQL.CLOSE_CURSOR(c); END IF;
        IF v_dup IS NULL AND v_regla IS NULL THEN
          RAISE;
        END IF;
    END;
    IF v_regla IS NOT NULL THEN
      conflicto('REGLA_NEGOCIO', 'RECHAZADO', 'PENDIENTE',
                'El cambio replicado viola una regla de negocio del destino: se registra y no se aplica',
                'REGLA_NEGOCIO: ' || v_regla);
      RETURN;
    END IF;
    IF v_dup IS NOT NULL THEN
      conflicto('DUPLICIDAD', 'PENDIENTE_MANUAL', 'PENDIENTE',
                'Mismo cliente (documento) o vehículo (placa o VIN) con otro id: se resuelve desde la interfaz',
                'DUPLICIDAD: ' || v_dup);
      RETURN;
    END IF;

    IF v_filas = 0 THEN
      RAISE_APPLICATION_ERROR(-20104, 'La sentencia no modificó ninguna fila');
    END IF;
    IF p_ev.operacion = 'INSERT' THEN
      g_tx_ins := g_tx_ins || v_tora || '|' || p_ev.id_registro || ',';
    END IF;
    p_estado := 'APLICADO';
    p_msg    := v_resuelto;   -- NULL salvo en un concurrente resuelto a favor del origen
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

  -- Sin COMMIT: lo confirma quien llama, junto con los conflictos
  PROCEDURE marcar_local(p_id IN VARCHAR2, p_estado IN VARCHAR2, p_msg IN VARCHAR2) IS
  BEGIN
    UPDATE rutasur.bitacora_replicacion
       SET estado_replicacion = p_estado,
           fecha_aplicacion   = SYS_EXTRACT_UTC(SYSTIMESTAMP),
           proximo_intento    = NULL,
           mensaje_error      = SUBSTR(p_msg, 1, 1000)
     WHERE id_evento = p_id;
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
    v_res    t_textos;    -- estado de cada evento de la transacción
    v_msgs   t_textos;
    v_pend   t_pends;     -- conflictos que se registran al confirmar
    v_ev     t_evento;
    v_ini    TIMESTAMP := SYSTIMESTAMP;
    v_estado VARCHAR2(12);
    v_msg    VARCHAR2(4000);
    v_tdst   VARCHAR2(30);
    v_n      NUMBER;
    v_k      PLS_INTEGER;
    v_prox   TIMESTAMP;
    v_espera BOOLEAN;
    v_fallo  BOOLEAN;
    v_caida  BOOLEAN := FALSE;   -- MySQL o el link no responden: se corta la corrida
    v_code   NUMBER;
    v_pila   VARCHAR2(4000);
    v_ok     PLS_INTEGER := 0;
    v_conf   PLS_INTEGER := 0;
    v_err    PLS_INTEGER := 0;

    -- devuelve los eventos reservados de la transacción, sin sumar intento:
    -- con p_prox quedan en ERROR esperando hasta esa hora; sin p_prox vuelven
    -- a PENDIENTE (o a ERROR listos si ya tenían intentos)
    PROCEDURE liberar(p_tx IN VARCHAR2, p_prox IN TIMESTAMP, p_msg IN VARCHAR2) IS
    BEGIN
      UPDATE rutasur.bitacora_replicacion
         SET estado_replicacion = CASE WHEN p_prox IS NOT NULL OR NVL(intentos_replicacion, 0) > 0
                                       THEN 'ERROR' ELSE 'PENDIENTE' END,
             proximo_intento    = CASE WHEN p_prox IS NOT NULL THEN p_prox
                                       WHEN NVL(intentos_replicacion, 0) > 0
                                       THEN SYS_EXTRACT_UTC(SYSTIMESTAMP) END,
             procesado_por      = NULL,
             mensaje_error      = NVL(p_msg, mensaje_error)
       WHERE id_transaccion     = p_tx
         AND estado_replicacion = 'EN_PROCESO'
         AND procesado_por      = p_job;
      COMMIT;
    END liberar;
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

      -- 1. La transacción va completa: si un evento suyo no está listo
      -- (espera reintento, lo tiene otro job o está en la DLQ), no se aplica nada
      SELECT COUNT(*) INTO v_n
        FROM rutasur.bitacora_replicacion
       WHERE id_transaccion = v_txs(t)
         AND (estado_replicacion IN ('PENDIENTE', 'ERROR', 'DLQ')
              OR (estado_replicacion = 'EN_PROCESO' AND NVL(procesado_por, '-') <> p_job));
      IF v_n > 0 THEN
        liberar(v_txs(t), NULL, NULL);
        CONTINUE;
      END IF;

      SELECT * BULK COLLECT INTO v_bits
        FROM rutasur.bitacora_replicacion
       WHERE id_transaccion = v_txs(t)
         AND estado_replicacion = 'EN_PROCESO'
         AND procesado_por = p_job
       ORDER BY secuencia;

      -- 2. Orden por registro: si un evento anterior de alguno de sus
      -- registros (otra transacción) sigue sin aplicarse, toda la transacción
      -- espera sin sumar intento. Uno en DLQ no bloquea.
      v_espera := FALSE;
      FOR k IN 1 .. v_bits.COUNT LOOP
        SELECT COUNT(*) INTO v_n
          FROM rutasur.bitacora_replicacion
         WHERE nodo_origen        = 'ORACLE'
           AND tabla_afectada     = v_bits(k).tabla_afectada
           AND id_registro        = v_bits(k).id_registro
           AND id_transaccion    <> v_txs(t)
           AND orden_evento       < v_bits(k).orden_evento
           AND estado_replicacion IN ('PENDIENTE', 'ERROR', 'EN_PROCESO');
        IF v_n > 0 THEN
          v_espera := TRUE;
          EXIT;
        END IF;
      END LOOP;
      IF v_espera THEN
        liberar(v_txs(t), ahora + NUMTODSINTERVAL(espera_seg(1), 'SECOND'),
                'Espera a un evento anterior del mismo registro');
        CONTINUE;
      END IF;

      -- 3. Aplicar todos en MySQL y confirmar una sola vez
      v_res.DELETE;
      v_msgs.DELETE;
      v_pend.DELETE;
      g_tx_ins := ',';
      v_k      := 1;
      v_fallo  := FALSE;
      BEGIN
        FOR k IN 1 .. v_bits.COUNT LOOP
          v_k  := k;
          v_ev := de_local(v_bits(k));
          EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM "eventos_aplicados"@' || c_link || ' WHERE "id_evento" = :1'
             INTO v_n USING v_ev.id_evento;
          IF v_n > 0 THEN
            v_res(k)  := 'APLICADO';
            v_msgs(k) := 'Ya estaba aplicado en MySQL (idempotencia)';
          ELSE
            aplicar_evento(v_ev, TRUE, v_estado, v_msg, v_tdst);
            v_res(k)  := v_estado;
            v_msgs(k) := v_msg;
            IF v_estado = 'APLICADO' THEN
              EXECUTE IMMEDIATE 'INSERT INTO "eventos_aplicados"@' || c_link
                || ' ("id_evento","id_transaccion","tabla_afectada","id_registro","nodo_origen","hash_registro","aplicado_por")'
                || ' VALUES (:1, :2, :3, :4, ''ORACLE'', :5, :6)'
                USING v_ev.id_evento, v_ev.id_transaccion, v_tdst, v_ev.id_registro, v_ev.hash, p_job;
            END IF;
            IF g_conf.tipo IS NOT NULL THEN
              guardar_conflicto(v_pend, v_ev, v_tdst, v_msg);
            END IF;
          END IF;
        END LOOP;
        COMMIT;   -- MySQL: toda la transacción o nada
      EXCEPTION
        WHEN OTHERS THEN
          v_msg  := SQLERRM;
          v_code := SQLCODE;
          v_pila := DBMS_UTILITY.FORMAT_ERROR_STACK;
          ROLLBACK;   -- deshace en MySQL lo que ya se había aplicado de la transacción
          v_fallo := TRUE;
          IF es_conexion(v_code, v_pila) THEN
            -- no es un fallo del evento: se libera la reserva sin sumar intento
            liberar(v_txs(t), NULL, NULL);
            v_caida := TRUE;
          ELSE
            -- falló el evento v_k: suma intento; los demás esperan con él
            v_ev := de_local(v_bits(v_k));
            fallo_local(v_ev, v_msg, v_prox);
            IF NVL(v_ev.intentos, 0) + 1 >= g_max_intentos THEN
              -- a la DLQ con toda la transacción (nunca se aplica a medias)
              UPDATE rutasur.bitacora_replicacion
                 SET estado_replicacion = 'DLQ',
                     proximo_intento    = NULL,
                     procesado_por      = NULL,
                     mensaje_error      = 'Transacción en la DLQ por el evento ' || v_ev.id_evento
               WHERE id_transaccion     = v_txs(t)
                 AND estado_replicacion = 'EN_PROCESO'
                 AND procesado_por      = p_job;
              COMMIT;
            ELSE
              liberar(v_txs(t), v_prox,
                      'Espera: falló el evento ' || v_ev.id_evento || ' de la misma transacción');
            END IF;
            v_err := v_err + 1;
          END IF;
      END;
      EXIT WHEN v_caida;
      CONTINUE WHEN v_fallo;

      -- 4. Marcar en Oracle y registrar los conflictos (una transacción local)
      FOR k IN 1 .. v_bits.COUNT LOOP
        marcar_local(v_bits(k).id_evento, v_res(k), v_msgs(k));
        IF v_res(k) = 'APLICADO' THEN v_ok := v_ok + 1; ELSE v_conf := v_conf + 1; END IF;
      END LOOP;
      registrar_pendientes(v_pend);
      COMMIT;
    END LOOP;

    IF v_caida THEN
      escribir_log('ERROR', 'CONEXION', p_mensaje => 'Envío detenido, MySQL no responde (sin sumar intentos): ' || v_msg);
    END IF;
    IF v_ok + v_conf + v_err > 0 THEN
      escribir_log('INFO', 'LOTE', p_mensaje => 'Envío: ' || v_ok || ' aplicados, ' || v_conf
                                    || ' conflictos, ' || v_err || ' transacciones con error',
          p_registros => v_ok + v_conf + v_err,
          p_ms => ROUND(EXTRACT(SECOND FROM (SYSTIMESTAMP - v_ini)) * 1000
                        + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_ini)) * 60000));
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_msg  := SQLERRM;
      v_code := SQLCODE;
      v_pila := DBMS_UTILITY.FORMAT_ERROR_STACK;
      ROLLBACK;
      escribir_log('ERROR', CASE WHEN es_conexion(v_code, v_pila) THEN 'CONEXION' ELSE 'ERROR' END,
          p_mensaje => 'Envío detenido: ' || v_msg);
  END procesar_envio;

  -- ==================================================================
  -- RECEPCIÓN: MySQL -> Oracle
  -- En MySQL no hay SKIP LOCKED por el gateway: cada evento se reserva
  -- con un UPDATE condicionado al estado que se leyó. Si otro job lo
  -- tomó primero, el UPDATE afecta 0 filas y se salta la transacción.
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
    TYPE t_marcas  IS TABLE OF BOOLEAN INDEX BY PLS_INTEGER;
    TYPE t_indices IS TABLE OF PLS_INTEGER INDEX BY PLS_INTEGER;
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
    v_visto  t_marcas;      -- eventos que ya se miraron con su transacción
    v_ya     t_marcas;      -- ya aplicados en Oracle (idempotencia)
    v_txe    t_indices;     -- eventos de la transacción en curso, por secuencia
    v_res    t_textos;
    v_msgs   t_textos;
    v_pend   t_pends;
    v_bloq   VARCHAR2(32767) := ',';    -- transacciones y registros que no se tocan en esta corrida
    v_ini    TIMESTAMP := SYSTIMESTAMP;
    v_estado VARCHAR2(12);
    v_msg    VARCHAR2(4000);
    v_tdst   VARCHAR2(30);
    v_n      NUMBER;
    v_lease  DATE;
    v_prox   DATE;
    v_cand   DATE;
    v_ok     PLS_INTEGER := 0;
    v_conf   PLS_INTEGER := 0;
    v_err    PLS_INTEGER := 0;
    v_k      PLS_INTEGER;
    v_tmp    PLS_INTEGER;
    v_reserv PLS_INTEGER;
    v_fase   VARCHAR2(10);
    v_listo  BOOLEAN;
    v_caida  BOOLEAN := FALSE;   -- MySQL o el link no responden: se corta la corrida
    v_code   NUMBER;
    v_pila   VARCHAR2(4000);

    -- v_bloq guarda transacciones y registros ('R:tabla|id') que esperan:
    -- una transacción que falla o espera bloquea lo que sigue de sus registros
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

    PROCEDURE bloquear_tx IS
    BEGIN
      FOR k IN 1 .. v_txe.COUNT LOOP
        bloquear(v_evs(v_txe(k)));
      END LOOP;
    END bloquear_tx;

    -- devuelve un evento reservado a su estado, sin sumar intento. Si MySQL
    -- no responde, la reserva vence sola en c_lease_min minutos.
    PROCEDURE devolver(k IN PLS_INTEGER) IS
    BEGIN
      marcar_remoto(v_evs(v_txe(k)).id_evento, v_evs(v_txe(k)).estado, v_evs(v_txe(k)).intentos,
                    CASE WHEN v_evs(v_txe(k)).estado = 'PENDIENTE' THEN NULL ELSE ahora_d END, NULL);
    EXCEPTION
      WHEN OTHERS THEN
        ROLLBACK;
    END devolver;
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
      CONTINUE WHEN v_visto.EXISTS(i);

      -- eventos de la misma transacción, ordenados por secuencia
      v_txe.DELETE;
      FOR j IN i .. v_evs.COUNT LOOP
        IF v_evs(j).id_transaccion = v_evs(i).id_transaccion THEN
          v_txe(v_txe.COUNT + 1) := j;
          v_visto(j) := TRUE;
        END IF;
      END LOOP;
      FOR a IN 2 .. v_txe.COUNT LOOP
        v_tmp := v_txe(a);
        v_k   := a - 1;
        WHILE v_k >= 1 AND v_evs(v_txe(v_k)).secuencia > v_evs(v_tmp).secuencia LOOP
          v_txe(v_k + 1) := v_txe(v_k);
          v_k := v_k - 1;
        END LOOP;
        v_txe(v_k + 1) := v_tmp;
      END LOOP;

      -- lista solo si ningún evento suyo está bloqueado, esperando o tomado por otro job
      v_cand  := ahora_d;
      v_listo := TRUE;
      FOR k IN 1 .. v_txe.COUNT LOOP
        r := v_evs(v_txe(k));
        IF bloqueado(r) OR (r.estado <> 'PENDIENTE' AND NVL(r.proximo, v_cand - 1) > v_cand) THEN
          v_listo := FALSE;
        END IF;
      END LOOP;
      IF NOT v_listo THEN
        bloquear_tx;
        CONTINUE;
      END IF;

      v_fase   := 'RESERVA';
      v_k      := 0;
      v_reserv := 0;
      BEGIN
        -- completa: todos sus eventos sin terminar en MySQL vienen en este lote
        -- (si uno está en la DLQ o quedó fuera del lote, se espera)
        EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM "bitacora_replicacion"@' || c_link
          || ' WHERE "id_transaccion" = :1'
          || ' AND "estado_replicacion" IN (''PENDIENTE'', ''EN_PROCESO'', ''ERROR'', ''DLQ'')'
          INTO v_n USING v_evs(i).id_transaccion;
        COMMIT;
        -- reservar todos
        IF v_n = v_txe.COUNT THEN
          v_lease := ahora_d + c_lease_min / 1440;
          FOR k IN 1 .. v_txe.COUNT LOOP
            r := v_evs(v_txe(k));
            EXECUTE IMMEDIATE 'UPDATE "bitacora_replicacion"@' || c_link
              || ' SET "estado_replicacion" = ''EN_PROCESO'', "procesado_por" = :1, "proximo_intento" = :2'
              || ' WHERE "id_evento" = :3 AND "estado_replicacion" = :4'
              USING p_job, v_lease, r.id_evento, r.estado;
            v_n := SQL%ROWCOUNT;
            COMMIT;
            EXIT WHEN v_n = 0;
            v_reserv := k;
          END LOOP;
        END IF;

        IF v_reserv = v_txe.COUNT THEN
          -- idempotencia y JSON antes de tocar Oracle: leer de MySQL hace COMMIT
          v_fase := 'LECTURA';
          FOR k IN 1 .. v_txe.COUNT LOOP
            v_k := k;
            SELECT COUNT(*) INTO v_n FROM rutasur.eventos_aplicados
             WHERE id_evento = v_evs(v_txe(k)).id_evento;
            v_ya(k) := v_n > 0;
            IF NOT v_ya(k) THEN
              leer_json_remoto(v_evs(v_txe(k)));
            END IF;
          END LOOP;

          -- aplicar todos en Oracle y confirmar una sola vez
          v_fase := 'APLICAR';
          v_res.DELETE;
          v_msgs.DELETE;
          v_pend.DELETE;
          g_tx_ins := ',';
          FOR k IN 1 .. v_txe.COUNT LOOP
            v_k := k;
            r   := v_evs(v_txe(k));
            IF v_ya(k) THEN
              v_res(k)  := 'APLICADO';
              v_msgs(k) := 'Ya estaba aplicado en Oracle (idempotencia)';
            ELSE
              aplicar_evento(r, FALSE, v_estado, v_msg, v_tdst);
              v_res(k)  := v_estado;
              v_msgs(k) := v_msg;
              IF v_estado = 'APLICADO' THEN
                INSERT INTO rutasur.eventos_aplicados
                  (id_evento, id_transaccion, tabla_afectada, id_registro, nodo_origen, hash_registro, aplicado_por)
                VALUES
                  (r.id_evento, r.id_transaccion, v_tdst, r.id_registro, 'MYSQL', r.hash, p_job);
              END IF;
              IF g_conf.tipo IS NOT NULL THEN
                guardar_conflicto(v_pend, r, v_tdst, v_msg);
              END IF;
            END IF;
          END LOOP;
          registrar_pendientes(v_pend);
          COMMIT;   -- Oracle: toda la transacción o nada

          -- y luego marcar en MySQL
          v_fase := 'MARCAR';
          FOR k IN 1 .. v_txe.COUNT LOOP
            marcar_remoto(v_evs(v_txe(k)).id_evento, v_res(k), v_evs(v_txe(k)).intentos, NULL, v_msgs(k));
            IF v_res(k) = 'APLICADO' THEN v_ok := v_ok + 1; ELSE v_conf := v_conf + 1; END IF;
          END LOOP;
        ELSE
          -- incompleta, o la tomó otro job: devolver lo reservado
          FOR k IN 1 .. v_reserv LOOP
            devolver(k);
          END LOOP;
          bloquear_tx;
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          v_msg  := SQLERRM;
          v_code := SQLCODE;
          v_pila := DBMS_UTILITY.FORMAT_ERROR_STACK;
          ROLLBACK;   -- deshace en Oracle lo que ya se había aplicado de la transacción
          bloquear_tx;
          IF v_fase = 'MARCAR' THEN
            -- Oracle ya confirmó: lo que falte marcar se resuelve en otra
            -- corrida con la idempotencia, cuando venza la reserva
            IF es_conexion(v_code, v_pila) THEN
              v_caida := TRUE;
            ELSE
              escribir_log('ERROR', 'ERROR', p_mensaje => 'No se pudo marcar en MySQL la transacción '
                                                          || v_evs(i).id_transaccion || ': ' || v_msg);
            END IF;
          ELSIF es_conexion(v_code, v_pila) THEN
            -- no es un fallo del evento: se devuelve lo reservado sin sumar intento
            FOR k IN 1 .. v_reserv LOOP
              devolver(k);
            END LOOP;
            v_caida := TRUE;
          ELSIF v_k = 0 THEN
            FOR k IN 1 .. v_reserv LOOP
              devolver(k);
            END LOOP;
            escribir_log('ERROR', 'ERROR', p_mensaje => 'Recepción: no se pudo reservar la transacción '
                                                        || v_evs(i).id_transaccion || ': ' || v_msg);
          ELSE
            -- falló el evento v_k: suma intento; los demás de la transacción
            -- esperan con él, o van con él a la DLQ
            r   := v_evs(v_txe(v_k));
            v_n := NVL(r.intentos, 0) + 1;
            BEGIN
              IF v_n >= g_max_intentos THEN
                escribir_log('ERROR', 'DLQ', r.tabla, r.id_evento, r.id_registro,
                    p_mensaje => 'A la DLQ tras ' || v_n || ' intentos: ' || v_msg);
                marcar_remoto(r.id_evento, 'DLQ', v_n, NULL, v_msg);
                FOR k IN 1 .. v_txe.COUNT LOOP
                  IF k <> v_k THEN
                    marcar_remoto(v_evs(v_txe(k)).id_evento, 'DLQ', v_evs(v_txe(k)).intentos, NULL,
                                  'Transacción en la DLQ por el evento ' || r.id_evento);
                  END IF;
                END LOOP;
              ELSE
                v_prox := ahora_d + espera_seg(v_n) / 86400;
                escribir_log('ADVERTENCIA', 'REINTENTO', r.tabla, r.id_evento, r.id_registro,
                    p_mensaje => 'Intento ' || v_n || ' falló, se reintenta en ' || espera_seg(v_n) || ' s: ' || v_msg);
                marcar_remoto(r.id_evento, 'ERROR', v_n, v_prox, v_msg);
                FOR k IN 1 .. v_txe.COUNT LOOP
                  IF k <> v_k THEN
                    marcar_remoto(v_evs(v_txe(k)).id_evento, 'ERROR', v_evs(v_txe(k)).intentos, v_prox,
                                  'Espera: falló el evento ' || r.id_evento || ' de la misma transacción');
                  END IF;
                END LOOP;
              END IF;
            EXCEPTION
              WHEN OTHERS THEN
                ROLLBACK;
                v_caida := TRUE;   -- MySQL dejó de responder: las reservas vencen solas
            END;
            v_err := v_err + 1;
          END IF;
      END;
      EXIT WHEN v_caida;
    END LOOP;

    IF v_caida THEN
      escribir_log('ERROR', 'CONEXION', p_mensaje => 'Recepción detenida, MySQL no responde (sin sumar intentos): ' || v_msg);
    END IF;
    IF v_ok + v_conf + v_err > 0 THEN
      escribir_log('INFO', 'LOTE', p_mensaje => 'Recepción: ' || v_ok || ' aplicados, ' || v_conf
                                    || ' conflictos, ' || v_err || ' transacciones con error',
          p_registros => v_ok + v_conf + v_err,
          p_ms => ROUND(EXTRACT(SECOND FROM (SYSTIMESTAMP - v_ini)) * 1000
                        + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_ini)) * 60000));
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_msg  := SQLERRM;
      v_code := SQLCODE;
      v_pila := DBMS_UTILITY.FORMAT_ERROR_STACK;
      ROLLBACK;
      IF cur%ISOPEN THEN CLOSE cur; END IF;
      escribir_log('ERROR', CASE WHEN es_conexion(v_code, v_pila) THEN 'CONEXION' ELSE 'ERROR' END,
          p_mensaje => 'Recepción detenida: ' || v_msg);
  END procesar_recepcion;

  -- ==================================================================
  -- RECONCILIACIÓN
  -- 1) ids que están en una base y no en la otra; 2) columna por columna
  -- con la regla de equivalencia. No cuentan: registros con eventos sin
  -- terminar en alguna bitácora (van en camino), eliminado en las dos,
  -- eliminado en una y ausente en la otra. Versión y fecha técnica no se
  -- comparan. Una diferencia con conflicto PENDIENTE queda justificada.
  -- ==================================================================
  FUNCTION reconciliar_f(p_origen IN VARCHAR2) RETURN NUMBER IS
    TYPE t_fila   IS TABLE OF VARCHAR2(4000) INDEX BY PLS_INTEGER;
    TYPE t_filas  IS TABLE OF t_fila INDEX BY VARCHAR2(40);
    TYPE t_marcas IS TABLE OF VARCHAR2(30) INDEX BY VARCHAR2(40);
    TYPE t_lista  IS TABLE OF VARCHAR2(30);
    -- orden de dependencias (padres primero)
    v_tablas t_lista := t_lista('sucursal', 'modelo_vehiculo', 'servicio_renta', 'cliente_renta',
                                'vehiculo', 'ubicacion_vehiculo', 'contrato_renta', 'factura',
                                'detalle_factura', 'traslado_vehiculo');
    m        t_mapa;
    v_ora    t_filas;
    v_my     t_filas;
    v_camino t_marcas;   -- con eventos sin terminar en alguna bitácora
    v_just   t_marcas;   -- con conflicto PENDIENTE (tipo)
    v_dlq    t_marcas;   -- con un evento en la DLQ (solo para el motivo)
    v_id     NUMBER;
    v_key    VARCHAR2(40);
    v_tabla  VARCHAR2(30);
    i_elim   PLS_INTEGER;
    cur      SYS_REFCURSOR;
    v_txt    VARCHAR2(4000);
    v_est    VARCHAR2(4000);
    v_dir    VARCHAR2(12) := g_dir;
    v_msg    VARCHAR2(4000);
    v_code   NUMBER;
    v_pila   VARCHAR2(4000);
    -- por tabla y totales
    v_comp NUMBER; v_dif NUMBER; v_jus NUMBER; v_cam NUMBER;
    v_n_ora NUMBER; v_n_my NUMBER;
    t_comp NUMBER := 0; t_dif NUMBER := 0; t_jus NUMBER := 0; t_cam NUMBER := 0;

    -- todas las filas de la tabla (m) de un lado, por id
    PROCEDURE leer(p_remoto IN BOOLEAN, p_filas IN OUT NOCOPY t_filas) IS
      TYPE t_marcas IS TABLE OF BOOLEAN INDEX BY PLS_INTEGER;
      c      INTEGER;
      n      INTEGER;
      d      DBMS_SQL.DESC_TAB;
      v_s    VARCHAR2(4000);
      v_from VARCHAR2(200);
      v_r    INTEGER;
      f      t_fila;
      v_k    VARCHAR2(40);
      v_long t_marcas;   -- columnas que el gateway entrega como LONG
      v_pk   PLS_INTEGER;
      v_id   VARCHAR2(40);
      v_txt  VARCHAR2(32767);

      FUNCTION columnas RETURN VARCHAR2 IS
        s VARCHAR2(4000);
      BEGIN
        FOR i IN 1 .. m.COUNT LOOP
          s := s || CASE WHEN i > 1 THEN ', ' END
               || CASE WHEN v_long.EXISTS(i) THEN 'NULL'
                       ELSE obj(CASE WHEN p_remoto THEN m(i).columna_mysql ELSE m(i).columna_oracle END, p_remoto)
                  END;
        END LOOP;
        RETURN s;
      END columnas;
    BEGIN
      p_filas.DELETE;
      v_from := tabla_sql(CASE WHEN p_remoto THEN m(1).tabla_mysql ELSE m(1).tabla_oracle END, p_remoto);
      v_s := columnas;
      c := DBMS_SQL.OPEN_CURSOR;
      DBMS_SQL.PARSE(c, 'SELECT ' || v_s || ' FROM ' || v_from, DBMS_SQL.NATIVE);
      DBMS_SQL.DESCRIBE_COLUMNS(c, n, d);
      -- Un LONG del gateway junto con otras columnas se trunca (ORA-28562):
      -- esas columnas se leen después, una fila a la vez (como leer_json_remoto)
      IF p_remoto THEN
        FOR i IN 1 .. n LOOP
          IF d(i).col_type = 8 THEN
            v_long(i) := TRUE;
          END IF;
        END LOOP;
        IF v_long.COUNT > 0 THEN
          v_s := columnas;
          DBMS_SQL.PARSE(c, 'SELECT ' || v_s || ' FROM ' || v_from, DBMS_SQL.NATIVE);
          DBMS_SQL.DESCRIBE_COLUMNS(c, n, d);
        END IF;
      END IF;
      -- Las fechas se comparan al segundo y se leen como DATE en los dos
      -- lados: el gateway no entrega bien un DATETIME leído como TIMESTAMP
      FOR i IN 1 .. n LOOP
        IF d(i).col_type IN (180, 181, 231) THEN
          d(i).col_type := 12;
        END IF;
      END LOOP;
      definir(c, d, n);
      v_r := DBMS_SQL.EXECUTE(c);
      WHILE DBMS_SQL.FETCH_ROWS(c) > 0 LOOP
        f.DELETE;
        v_k := NULL;
        FOR i IN 1 .. n LOOP
          f(i) := texto_col(c, i, d(i).col_type);
          IF m(i).es_pk = 'S' THEN
            v_k := v_k || CASE WHEN v_k IS NOT NULL THEN '-' END || f(i);
          END IF;
        END LOOP;
        p_filas(v_k) := f;
      END LOOP;
      DBMS_SQL.CLOSE_CURSOR(c);

      -- segunda lectura: las columnas LONG, por id (las tablas tienen PK de una columna)
      IF v_long.COUNT > 0 THEN
        FOR i IN 1 .. m.COUNT LOOP
          IF m(i).es_pk = 'S' THEN
            v_pk := i;
          END IF;
        END LOOP;
        v_id := p_filas.FIRST;
        WHILE v_id IS NOT NULL LOOP
          FOR i IN 1 .. m.COUNT LOOP
            IF v_long.EXISTS(i) THEN
              -- variable de 32767 como en leer_json_remoto: con un búfer
              -- menor el gateway también trunca
              EXECUTE IMMEDIATE 'SELECT "' || m(i).columna_mysql || '" FROM ' || v_from
                  || ' WHERE "' || m(v_pk).columna_mysql || '" = :1'
                 INTO v_txt USING TO_NUMBER(v_id);
              p_filas(v_id)(i) := SUBSTR(TRIM(v_txt), 1, 4000);
            END IF;
          END LOOP;
          v_id := p_filas.NEXT(v_id);
        END LOOP;
      END IF;

      IF p_remoto THEN
        COMMIT;   -- cierra la lectura remota
      END IF;
    EXCEPTION
      WHEN OTHERS THEN
        IF DBMS_SQL.IS_OPEN(c) THEN DBMS_SQL.CLOSE_CURSOR(c); END IF;
        RAISE;
    END leer;

    PROCEDURE diferencia(p_tipo IN VARCHAR2, p_col IN VARCHAR2, p_vo IN VARCHAR2, p_vm IN VARCHAR2) IS
      v_j      CHAR(1) := CASE WHEN v_just.EXISTS(v_key) THEN 'S' ELSE 'N' END;
      v_motivo VARCHAR2(200);
    BEGIN
      -- Los métodos de colección (EXISTS) no se pueden usar dentro del INSERT
      IF v_j = 'S' THEN
        v_motivo := 'Conflicto pendiente (' || v_just(v_key) || ')';
      ELSIF v_dlq.EXISTS(v_key) THEN
        v_motivo := 'Evento en la DLQ';
      END IF;
      INSERT INTO rutasur.reconciliacion_detalle
        (id_reconciliacion, tabla, id_registro, tipo, columna, valor_oracle, valor_mysql, justificada, motivo)
      VALUES
        (v_id, v_tabla, v_key, p_tipo, p_col, SUBSTR(p_vo, 1, 400), SUBSTR(p_vm, 1, 400), v_j, v_motivo);
      IF v_j = 'S' THEN
        v_jus := v_jus + 1;
      ELSE
        v_dif := v_dif + 1;
      END IF;
    END diferencia;
  BEGIN
    g_dir := NULL;
    IF p_origen = 'JOB' THEN
      g_job := 'JOB_RECONCILIACION';
    END IF;
    cargar_parametros;
    INSERT INTO rutasur.reconciliacion_replicacion (origen, estado)
    VALUES (p_origen, 'EN_CURSO')
    RETURNING id_reconciliacion INTO v_id;
    COMMIT;

    FOR t IN 1 .. v_tablas.COUNT LOOP
      v_tabla := v_tablas(t);
      m := cargar_mapa(v_tabla, FALSE);
      FOR i IN 1 .. m.COUNT LOOP
        IF m(i).columna_oracle = 'eliminado' THEN
          i_elim := i;
        END IF;
      END LOOP;
      v_camino.DELETE;
      v_just.DELETE;
      v_dlq.DELETE;
      v_comp := 0; v_dif := 0; v_jus := 0; v_cam := 0;

      -- MySQL primero (cada lectura remota cierra con COMMIT)
      leer(TRUE, v_my);
      OPEN cur FOR 'SELECT "id_registro", "estado_replicacion" FROM "bitacora_replicacion"@' || c_link
        || ' WHERE "tabla_afectada" = :1'
        || ' AND "estado_replicacion" IN (''PENDIENTE'', ''EN_PROCESO'', ''ERROR'', ''DLQ'')'
        USING m(1).tabla_mysql;
      LOOP
        FETCH cur INTO v_txt, v_est;
        EXIT WHEN cur%NOTFOUND;
        IF TRIM(v_est) = 'DLQ' THEN
          v_dlq(TRIM(v_txt)) := 'MYSQL';
        ELSE
          v_camino(TRIM(v_txt)) := 'MYSQL';
        END IF;
      END LOOP;
      CLOSE cur;
      COMMIT;

      -- Oracle
      leer(FALSE, v_ora);
      FOR b IN (SELECT id_registro, estado_replicacion FROM rutasur.bitacora_replicacion
                 WHERE tabla_afectada = v_tabla
                   AND estado_replicacion IN ('PENDIENTE', 'EN_PROCESO', 'ERROR', 'DLQ')) LOOP
        IF b.estado_replicacion = 'DLQ' THEN
          v_dlq(b.id_registro) := 'ORACLE';
        ELSE
          v_camino(b.id_registro) := 'ORACLE';
        END IF;
      END LOOP;
      FOR k IN (SELECT id_registro, tipo FROM rutasur.conflictos_replicacion
                 WHERE tabla IN (v_tabla, m(1).tabla_mysql) AND estado = 'PENDIENTE') LOOP
        v_just(k.id_registro) := k.tipo;
      END LOOP;

      -- 1) ids de Oracle: faltan en MySQL, o se comparan columna por columna
      v_key := v_ora.FIRST;
      WHILE v_key IS NOT NULL LOOP
        IF v_camino.EXISTS(v_key) THEN
          v_cam := v_cam + 1;
        ELSIF NOT v_my.EXISTS(v_key) THEN
          IF NOT es_verdad(v_ora(v_key)(i_elim)) THEN
            diferencia('SOLO_ORACLE', NULL, NULL, NULL);
          END IF;
        ELSE
          v_comp := v_comp + 1;
          IF NOT (es_verdad(v_ora(v_key)(i_elim)) AND es_verdad(v_my(v_key)(i_elim))) THEN
            FOR i IN 1 .. m.COUNT LOOP
              IF m(i).es_pk = 'N'
                 AND m(i).columna_oracle NOT IN ('version_registro', 'fecha_ultima_mod_utc')
                 AND NOT equivalente(m(i), v_ora(v_key)(i), v_my(v_key)(i)) THEN
                diferencia('COLUMNA', m(i).columna_oracle, v_ora(v_key)(i), v_my(v_key)(i));
              END IF;
            END LOOP;
          END IF;
        END IF;
        v_key := v_ora.NEXT(v_key);
      END LOOP;

      -- 2) ids que solo están en MySQL
      v_key := v_my.FIRST;
      WHILE v_key IS NOT NULL LOOP
        IF NOT v_ora.EXISTS(v_key) THEN
          IF v_camino.EXISTS(v_key) THEN
            v_cam := v_cam + 1;
          ELSIF NOT es_verdad(v_my(v_key)(i_elim)) THEN
            diferencia('SOLO_MYSQL', NULL, NULL, NULL);
          END IF;
        END IF;
        v_key := v_my.NEXT(v_key);
      END LOOP;

      -- COUNT de una colección no se puede usar dentro del INSERT
      v_n_ora := v_ora.COUNT;
      v_n_my  := v_my.COUNT;
      INSERT INTO rutasur.reconciliacion_tabla
        (id_reconciliacion, tabla, filas_oracle, filas_mysql, comparados, diferencias, justificadas, en_camino)
      VALUES
        (v_id, v_tabla, v_n_ora, v_n_my, v_comp, v_dif, v_jus, v_cam);
      COMMIT;
      t_comp := t_comp + v_comp;
      t_dif  := t_dif + v_dif;
      t_jus  := t_jus + v_jus;
      t_cam  := t_cam + v_cam;
    END LOOP;

    UPDATE rutasur.reconciliacion_replicacion
       SET fecha_fin_utc = SYS_EXTRACT_UTC(SYSTIMESTAMP),
           estado        = CASE WHEN t_dif = 0 THEN 'OK' ELSE 'CON_DIFERENCIAS' END,
           comparados    = t_comp,
           diferencias   = t_dif,
           justificadas  = t_jus,
           en_camino     = t_cam
     WHERE id_reconciliacion = v_id;
    COMMIT;
    escribir_log(CASE WHEN t_dif = 0 THEN 'INFO' ELSE 'ADVERTENCIA' END, 'RECONCILIACION',
        p_mensaje => 'Reconciliación ' || v_id || ': ' || t_comp || ' comparados, ' || t_dif
                     || ' diferencias, ' || t_jus || ' justificadas, ' || t_cam || ' en camino',
        p_registros => t_dif);
    g_dir := v_dir;
    RETURN v_id;
  EXCEPTION
    WHEN OTHERS THEN
      v_msg  := SQLERRM;
      v_code := SQLCODE;
      v_pila := DBMS_UTILITY.FORMAT_ERROR_STACK;
      ROLLBACK;
      IF cur%ISOPEN THEN CLOSE cur; END IF;
      g_silencio := FALSE;
      IF v_id IS NOT NULL THEN
        UPDATE rutasur.reconciliacion_replicacion
           SET fecha_fin_utc = SYS_EXTRACT_UTC(SYSTIMESTAMP), estado = 'ERROR',
               mensaje = SUBSTR(v_tabla || ': ' || v_msg, 1, 1000)
         WHERE id_reconciliacion = v_id;
        COMMIT;
      END IF;
      escribir_log('ERROR', CASE WHEN es_conexion(v_code, v_pila) THEN 'CONEXION' ELSE 'RECONCILIACION' END,
          p_tabla => v_tabla, p_mensaje => 'Reconciliación detenida: ' || v_msg);
      g_dir := v_dir;
      RAISE;
  END reconciliar_f;

  PROCEDURE reconciliar(p_origen IN VARCHAR2 DEFAULT 'MANUAL') IS
    v_id NUMBER;
  BEGIN
    v_id := reconciliar_f(p_origen);
  END reconciliar;

  -- ==================================================================
  -- ACCIONES DEL DASHBOARD (rutasur.acciones_operador)
  -- ==================================================================
  -- Devuelve a PENDIENTE la transacción completa del evento en DLQ
  -- (la transacción se aplica como unidad: reprocesar uno solo no sirve)
  FUNCTION reprocesar_dlq(p_id IN VARCHAR2) RETURN VARCHAR2 IS
    cur  SYS_REFCURSOR;
    v_tx VARCHAR2(4000);
    v_n  NUMBER;
  BEGIN
    SELECT MAX(id_transaccion) INTO v_tx FROM rutasur.bitacora_replicacion WHERE id_evento = p_id;
    IF v_tx IS NOT NULL THEN
      g_dir := c_envio;
      UPDATE rutasur.bitacora_replicacion
         SET estado_replicacion = 'PENDIENTE', intentos_replicacion = 0, proximo_intento = NULL,
             procesado_por = NULL, mensaje_error = NULL
       WHERE id_transaccion = v_tx AND estado_replicacion = 'DLQ';
      v_n := SQL%ROWCOUNT;
      COMMIT;
    ELSE
      g_dir := c_recepcion;
      OPEN cur FOR 'SELECT "id_transaccion" FROM "bitacora_replicacion"@' || c_link
        || ' WHERE "id_evento" = :1' USING p_id;
      FETCH cur INTO v_tx;
      CLOSE cur;
      COMMIT;
      IF v_tx IS NULL THEN
        RAISE_APPLICATION_ERROR(-20201, 'El evento ' || p_id || ' no existe en ninguna bitácora');
      END IF;
      v_tx := TRIM(v_tx);
      EXECUTE IMMEDIATE 'UPDATE "bitacora_replicacion"@' || c_link
        || ' SET "estado_replicacion" = ''PENDIENTE'', "intentos_replicacion" = 0,'
        || ' "proximo_intento" = NULL, "mensaje_error" = NULL'
        || ' WHERE "id_transaccion" = :1 AND "estado_replicacion" = ''DLQ'''
        USING v_tx;
      v_n := SQL%ROWCOUNT;
      COMMIT;
    END IF;
    IF v_n = 0 THEN
      RAISE_APPLICATION_ERROR(-20201, 'La transacción del evento ' || p_id || ' no tiene eventos en la DLQ');
    END IF;
    escribir_log('INFO', 'DLQ', p_evento => p_id,
        p_mensaje => 'Reprocesados ' || v_n || ' eventos de la transacción ' || v_tx || ' desde el dashboard');
    RETURN 'Reprocesados ' || v_n || ' eventos de la transacción ' || v_tx;
  EXCEPTION
    WHEN OTHERS THEN
      IF cur%ISOPEN THEN CLOSE cur; END IF;
      RAISE;
  END reprocesar_dlq;

  -- Escribe la versión elegida en las dos bases, con versión nueva (la mayor
  -- de las dos + 1) y fecha actual, y cierra el conflicto. Primero Oracle y
  -- después MySQL (commits separados); si MySQL falla, el conflicto sigue
  -- PENDIENTE y la acción se puede repetir.
  FUNCTION resolver_conflicto(a IN rutasur.acciones_operador%ROWTYPE) RETURN VARCHAR2 IS
    c       rutasur.conflictos_replicacion%ROWTYPE;
    m       t_mapa;
    o       JSON_OBJECT_T;
    v_tora  VARCHAR2(30);
    v_mysql BOOLEAN;           -- la versión elegida trae nombres de MySQL
    v_json  CLOB;
    v_ver   NUMBER;
    ev      t_evento;
    v_est   VARCHAR2(12);
    v_msg   VARCHAR2(4000);
    v_tdst  VARCHAR2(30);

    FUNCTION version_en(p_remoto IN BOOLEAN) RETURN NUMBER IS
      v NUMBER;
    BEGIN
      EXECUTE IMMEDIATE 'SELECT ' || obj('version_registro', p_remoto) || ' FROM '
        || tabla_sql(CASE WHEN p_remoto THEN m(1).tabla_mysql ELSE m(1).tabla_oracle END, p_remoto)
        || ' WHERE ' || where_id(m, c.id_registro, p_remoto) INTO v;
      IF p_remoto THEN COMMIT; END IF;
      RETURN NVL(v, 0);
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        IF p_remoto THEN COMMIT; END IF;
        RETURN 0;
    END version_en;

    PROCEDURE aplicar(p_remoto IN BOOLEAN) IS
    BEGIN
      g_forzar := TRUE;
      aplicar_evento(ev, p_remoto, v_est, v_msg, v_tdst);
      g_forzar  := FALSE;
      g_directo := FALSE;
      IF v_est <> 'APLICADO' THEN
        RAISE_APPLICATION_ERROR(-20204, 'No se pudo escribir en '
            || CASE WHEN p_remoto THEN 'MySQL' ELSE 'Oracle' END || ': ' || v_msg);
      END IF;
      COMMIT;
    EXCEPTION
      WHEN OTHERS THEN
        g_forzar  := FALSE;
        g_directo := FALSE;
        RAISE;
    END aplicar;
  BEGIN
    SELECT * INTO c FROM rutasur.conflictos_replicacion WHERE id_conflicto = a.id_conflicto;
    IF c.estado <> 'PENDIENTE' THEN
      RAISE_APPLICATION_ERROR(-20202, 'El conflicto ' || c.id_conflicto || ' no está PENDIENTE');
    END IF;
    SELECT MIN(tabla_oracle) INTO v_tora FROM rutasur.mapeo_replicacion
     WHERE c.tabla IN (tabla_oracle, tabla_mysql);
    m := cargar_mapa(v_tora, FALSE);

    -- versión elegida (version_origen trae los nombres del origen;
    -- version_destino, los del destino; EDITADA, los de Oracle)
    IF a.resolucion = 'EDITADA' THEN
      v_json  := a.datos_json;
      v_mysql := FALSE;
    ELSIF a.resolucion = 'ORIGEN' OR c.tipo = 'DOBLE_RESERVA' THEN
      v_json  := c.version_origen;
      v_mysql := (c.direccion = c_recepcion);
    ELSE
      v_json  := c.version_destino;
      v_mysql := (c.direccion = c_envio);
    END IF;
    IF v_json IS NULL THEN
      RAISE_APPLICATION_ERROR(-20203, 'El conflicto ' || c.id_conflicto || ' no tiene guardada la versión ' || a.resolucion);
    END IF;
    o := JSON_OBJECT_T.parse(v_json);
    -- doble reserva a favor del contrato que ya estaba: el que llegó se cancela
    IF c.tipo = 'DOBLE_RESERVA' AND a.resolucion = 'DESTINO' THEN
      FOR i IN 1 .. m.COUNT LOOP
        IF m(i).columna_oracle = 'estado_contrato' THEN
          IF v_mysql THEN
            o.put(m(i).columna_mysql, rutasur.pkg_transformacion.mapear_enum(m(i).dominio, 'CANCELADO',
                                          rutasur.pkg_transformacion.c_oracle_to_mysql));
          ELSE
            o.put(m(i).columna_oracle, 'CANCELADO');
          END IF;
        END IF;
      END LOOP;
    END IF;
    v_ver := GREATEST(version_en(FALSE), version_en(TRUE)) + 1;
    o.put('version_registro', v_ver);
    o.put('fecha_ultima_mod_utc', TO_CHAR(ahora, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'));

    ev.id_evento      := 'accion-' || a.id_accion;
    ev.id_transaccion := ev.id_evento;
    ev.secuencia      := 1;
    ev.id_registro    := c.id_registro;
    ev.operacion      := 'UPDATE';
    ev.version_nueva  := v_ver;

    -- 1) Oracle
    ev.tabla   := CASE WHEN v_mysql THEN m(1).tabla_mysql ELSE v_tora END;
    ev.despues := o.to_string;
    g_dir      := c_recepcion;
    g_directo  := NOT v_mysql;
    aplicar(FALSE);
    -- 2) MySQL: la fila que quedó en Oracle
    ev.tabla   := v_tora;
    ev.despues := leer_fila(m, where_id(m, c.id_registro, FALSE), FALSE);
    g_dir      := c_envio;
    aplicar(TRUE);
    -- 3) cerrar el conflicto
    UPDATE rutasur.conflictos_replicacion
       SET estado               = 'RESUELTO',
           resolucion           = a.resolucion,
           resuelto_por         = NVL(a.usuario_web, a.usuario_bd),
           fecha_resolucion_utc = SYS_EXTRACT_UTC(SYSTIMESTAMP),
           id_accion            = a.id_accion
     WHERE id_conflicto = c.id_conflicto;
    COMMIT;
    RETURN 'Conflicto ' || c.id_conflicto || ' resuelto con ' || a.resolucion
        || ': ' || v_tora || ' ' || c.id_registro || ' en versión ' || v_ver || ' en las dos bases';
  END resolver_conflicto;

  PROCEDURE procesar_acciones(p_job IN VARCHAR2 DEFAULT 'MANUAL', p_lote IN PLS_INTEGER DEFAULT 10) IS
    TYPE t_ids IS TABLE OF NUMBER;
    v_ids  t_ids;
    a      rutasur.acciones_operador%ROWTYPE;
    v_res  VARCHAR2(1000);
    v_id   NUMBER;
    v_tomo BOOLEAN;
  BEGIN
    g_job := p_job;
    g_dir := NULL;
    cargar_parametros;
    -- pendientes, y las que quedaron EN_PROCESO por una corrida interrumpida
    SELECT id_accion BULK COLLECT INTO v_ids
      FROM (SELECT id_accion FROM rutasur.acciones_operador
             WHERE estado = 'PENDIENTE'
                OR (estado = 'EN_PROCESO'
                    AND fecha_proceso_utc < SYS_EXTRACT_UTC(SYSTIMESTAMP) - NUMTODSINTERVAL(c_lease_min, 'MINUTE'))
             ORDER BY id_accion)
     WHERE ROWNUM <= p_lote;

    FOR k IN 1 .. v_ids.COUNT LOOP
      v_tomo := TRUE;
      BEGIN
        SELECT * INTO a FROM rutasur.acciones_operador
         WHERE id_accion = v_ids(k)
           AND (estado = 'PENDIENTE'
                OR (estado = 'EN_PROCESO'
                    AND fecha_proceso_utc < SYS_EXTRACT_UTC(SYSTIMESTAMP) - NUMTODSINTERVAL(c_lease_min, 'MINUTE')))
           FOR UPDATE SKIP LOCKED;
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          v_tomo := FALSE;   -- la tiene otra sesión o ya se procesó
      END;
      IF v_tomo THEN
        UPDATE rutasur.acciones_operador
           SET estado = 'EN_PROCESO', procesado_por = p_job,
               fecha_proceso_utc = SYS_EXTRACT_UTC(SYSTIMESTAMP)
         WHERE id_accion = a.id_accion;
        COMMIT;   -- antes de tocar MySQL no puede quedar nada local sin confirmar
        BEGIN
          CASE a.tipo_accion
            WHEN 'REPROCESAR_DLQ' THEN
              v_res := reprocesar_dlq(a.id_evento);
            WHEN 'RECONCILIAR' THEN
              v_id := reconciliar_f('OPERADOR');
              SELECT 'Reconciliación ' || id_reconciliacion || ': ' || estado || ', '
                     || diferencias || ' diferencias, ' || justificadas || ' justificadas'
                INTO v_res
                FROM rutasur.reconciliacion_replicacion WHERE id_reconciliacion = v_id;
            WHEN 'RESOLVER_CONFLICTO' THEN
              v_res := resolver_conflicto(a);
            ELSE
              RAISE_APPLICATION_ERROR(-20205, 'Acción desconocida: ' || a.tipo_accion);
          END CASE;
          UPDATE rutasur.acciones_operador
             SET estado = 'HECHA', resultado = SUBSTR(v_res, 1, 1000),
                 fecha_proceso_utc = SYS_EXTRACT_UTC(SYSTIMESTAMP)
           WHERE id_accion = a.id_accion;
          COMMIT;
          escribir_log('INFO', 'ACCION', p_evento => a.id_evento,
              p_mensaje => 'Acción ' || a.id_accion || ' (' || a.tipo_accion || ', '
                           || NVL(a.usuario_web, a.usuario_bd) || '): ' || v_res);
        EXCEPTION
          WHEN OTHERS THEN
            v_res := SUBSTR(SQLERRM, 1, 1000);
            ROLLBACK;
            g_forzar   := FALSE;
            g_directo  := FALSE;
            g_silencio := FALSE;
            UPDATE rutasur.acciones_operador
               SET estado = 'ERROR', resultado = v_res,
                   fecha_proceso_utc = SYS_EXTRACT_UTC(SYSTIMESTAMP)
             WHERE id_accion = a.id_accion;
            COMMIT;
            escribir_log('ERROR', 'ACCION', p_evento => a.id_evento,
                p_mensaje => 'Acción ' || a.id_accion || ' (' || a.tipo_accion || ') falló: ' || v_res);
        END;
        g_dir := NULL;
      END IF;
    END LOOP;
  END procesar_acciones;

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
