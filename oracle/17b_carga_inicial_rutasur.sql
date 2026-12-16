-- =====================================================================
-- 17b_carga_inicial_rutasur.sql  -  RutaSur (Oracle)
-- Carga inicial: genera un evento INSERT (mismo formato que los triggers)
-- por cada fila de Oracle que no existe en MySQL, tabla por tabla en orden
-- de dependencias. Después el envío normal las lleva a MySQL.
--   - No genera eventos de filas eliminadas (eliminado en una base y
--     ausente en la otra cuenta como equivalente).
--   - No repite un registro que ya tiene un evento sin terminar.
--   - Cada fila es su propia transacción, con id 'ci-...': si al llegar
--     ya existe en MySQL, el motor la da por aplicada (sin DUPLICIDAD).
-- Ejecutar como RUTASUR, después del 17a.
-- =====================================================================
SET DEFINE OFF
SET SQLBLANKLINES ON

CREATE OR REPLACE PROCEDURE prc_carga_inicial(p_tabla       IN VARCHAR2 DEFAULT NULL,
                                              p_solo_contar IN VARCHAR2 DEFAULT 'S') AS
  TYPE t_lista IS TABLE OF VARCHAR2(30);
  TYPE t_set   IS TABLE OF BOOLEAN INDEX BY VARCHAR2(40);
  -- orden de dependencias (padres primero)
  v_tablas t_lista := t_lista('sucursal', 'modelo_vehiculo', 'servicio_renta', 'cliente_renta',
                              'vehiculo', 'ubicacion_vehiculo', 'contrato_renta', 'factura',
                              'detalle_factura', 'traslado_vehiculo');
  v_mysql  t_set;
  v_ids    SYS.ODCIVARCHAR2LIST;
  v_json   VARCHAR2(4000);   -- expresión JSON_OBJECT
  v_idexp  VARCHAR2(400);    -- expresión del id_registro
  v_orden  VARCHAR2(400);
  cur      SYS_REFCURSOR;
  v_id     VARCHAR2(40);
  v_fila   VARCHAR2(4000);
  v_ver    NUMBER;
  v_n      NUMBER;
  v_tabla  NUMBER;
  v_total  NUMBER := 0;
BEGIN
  DBMS_OUTPUT.PUT_LINE(CASE WHEN p_solo_contar = 'S' THEN 'Solo cuenta (no escribe nada)'
                            ELSE 'Genera eventos' END);
  FOR t IN 1 .. v_tablas.COUNT LOOP
    CONTINUE WHEN p_tabla IS NOT NULL AND LOWER(p_tabla) <> v_tablas(t);

    -- ids que ya están en MySQL
    v_mysql.DELETE;
    v_ids := replicador.fn_ids_mysql(v_tablas(t));
    FOR i IN 1 .. v_ids.COUNT LOOP
      v_mysql(v_ids(i)) := TRUE;
    END LOOP;

    -- JSON igual al de los triggers: DATE sin fracción, TIMESTAMP con .FF6
    v_json  := NULL;
    v_idexp := NULL;
    v_orden := NULL;
    FOR c IN (SELECT mp.columna_oracle AS col, mp.es_pk, tc.data_type
                FROM mapeo_replicacion mp
                JOIN user_tab_columns tc
                  ON tc.table_name = UPPER(mp.tabla_oracle)
                 AND tc.column_name = UPPER(mp.columna_oracle)
               WHERE mp.tabla_oracle = v_tablas(t)
               ORDER BY mp.orden) LOOP
      v_json := v_json || CASE WHEN v_json IS NOT NULL THEN ', ' END
                || '''' || c.col || ''' VALUE '
                || CASE WHEN c.data_type = 'DATE'
                          THEN 'TO_CHAR(' || c.col || ', ''YYYY-MM-DD"T"HH24:MI:SS'')'
                        WHEN c.data_type LIKE 'TIMESTAMP%'
                          THEN 'TO_CHAR(' || c.col || ', ''YYYY-MM-DD"T"HH24:MI:SS.FF6'')'
                        ELSE c.col END;
      IF c.es_pk = 'S' THEN
        v_idexp := v_idexp || CASE WHEN v_idexp IS NOT NULL THEN ' || ''-'' || ' END || 'TO_CHAR(' || c.col || ')';
        v_orden := v_orden || CASE WHEN v_orden IS NOT NULL THEN ', ' END || c.col;
      END IF;
    END LOOP;

    v_tabla := 0;
    OPEN cur FOR 'SELECT ' || v_idexp || ', JSON_OBJECT(' || v_json || ' RETURNING VARCHAR2(4000)), version_registro'
              || ' FROM ' || v_tablas(t) || ' WHERE eliminado = ''N'' ORDER BY ' || v_orden;
    LOOP
      FETCH cur INTO v_id, v_fila, v_ver;
      EXIT WHEN cur%NOTFOUND;
      CONTINUE WHEN v_mysql.EXISTS(v_id);
      -- ya tiene un evento en camino
      SELECT COUNT(*) INTO v_n FROM bitacora_replicacion
       WHERE tabla_afectada = v_tablas(t) AND id_registro = v_id
         AND estado_replicacion IN ('PENDIENTE', 'EN_PROCESO', 'ERROR', 'DLQ');
      CONTINUE WHEN v_n > 0;
      v_tabla := v_tabla + 1;
      IF p_solo_contar <> 'S' THEN
        INSERT INTO bitacora_replicacion
          (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
           columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
           nodo_origen, usuario_bd, version_anterior, version_nueva, hash_registro)
        VALUES
          ('ci-' || LOWER(RAWTOHEX(SYS_GUID())), 1, v_tablas(t), v_id, 'INSERT',
           NULL, NULL, v_fila,
           'ORACLE', SYS_CONTEXT('USERENV', 'SESSION_USER'), NULL, v_ver,
           LOWER(RAWTOHEX(STANDARD_HASH(v_fila, 'SHA256'))));
      END IF;
    END LOOP;
    CLOSE cur;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE(RPAD(v_tablas(t), 20) || ' en MySQL: ' || LPAD(v_ids.COUNT, 5)
                         || '   eventos: ' || LPAD(v_tabla, 5));
    v_total := v_total + v_tabla;
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('Total de eventos: ' || v_total);
EXCEPTION
  WHEN OTHERS THEN
    IF cur%ISOPEN THEN CLOSE cur; END IF;
    ROLLBACK;
    RAISE;
END prc_carga_inicial;
/
SHOW ERRORS PROCEDURE prc_carga_inicial

-- ---------------------------------------------------------------------
-- Uso (SET SERVEROUTPUT ON):
--   EXEC prc_carga_inicial                       -- solo cuenta, todas las tablas
--   EXEC prc_carga_inicial('servicio_renta')     -- solo cuenta, una tabla
--   EXEC prc_carga_inicial(NULL, 'N')            -- genera los eventos
-- Después, con los jobs apagados: como REPLICADOR, procesar_envio hasta
-- que no queden PENDIENTE (o encender los jobs).
-- ---------------------------------------------------------------------
