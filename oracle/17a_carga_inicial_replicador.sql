-- =====================================================================
-- 17a_carga_inicial_replicador.sql  -  RutaSur (Oracle)
-- Ids que ya existen en MySQL para una tabla de Oracle. La usa la carga
-- inicial de RUTASUR (17b), que no tiene acceso al link.
-- Ejecutar como REPLICADOR (dueño del link), antes del 17b.
-- =====================================================================
SET DEFINE OFF

-- Devuelve los ids con el formato de id_registro ('81', o '7-41' en detalle).
-- Autónoma: cierra la lectura remota con su propio COMMIT.
CREATE OR REPLACE FUNCTION fn_ids_mysql(p_tabla_oracle IN VARCHAR2) RETURN SYS.ODCIVARCHAR2LIST AS
  PRAGMA AUTONOMOUS_TRANSACTION;
  v_lista SYS.ODCIVARCHAR2LIST := SYS.ODCIVARCHAR2LIST();
  v_tabla VARCHAR2(30);
  v_cols  VARCHAR2(200);
  v_npk   PLS_INTEGER := 0;
  v_n     NUMBER;
  v_id    VARCHAR2(40);
  v_r     INTEGER;
  c       INTEGER;
BEGIN
  FOR r IN (SELECT tabla_mysql, columna_mysql FROM rutasur.mapeo_replicacion
             WHERE tabla_oracle = LOWER(p_tabla_oracle) AND es_pk = 'S'
             ORDER BY orden) LOOP
    v_npk   := v_npk + 1;
    v_tabla := r.tabla_mysql;
    v_cols  := v_cols || CASE WHEN v_npk > 1 THEN ', ' END || '"' || r.columna_mysql || '"';
  END LOOP;
  IF v_npk = 0 THEN
    RAISE_APPLICATION_ERROR(-20101, 'Tabla sin mapeo: ' || p_tabla_oracle);
  END IF;
  c := DBMS_SQL.OPEN_CURSOR;
  DBMS_SQL.PARSE(c, 'SELECT ' || v_cols || ' FROM "' || v_tabla || '"@flotamax', DBMS_SQL.NATIVE);
  FOR i IN 1 .. v_npk LOOP
    DBMS_SQL.DEFINE_COLUMN(c, i, v_n);
  END LOOP;
  v_r := DBMS_SQL.EXECUTE(c);
  WHILE DBMS_SQL.FETCH_ROWS(c) > 0 LOOP
    v_id := NULL;
    FOR i IN 1 .. v_npk LOOP
      DBMS_SQL.COLUMN_VALUE(c, i, v_n);
      v_id := v_id || CASE WHEN i > 1 THEN '-' END || TO_CHAR(v_n);
    END LOOP;
    v_lista.EXTEND;
    v_lista(v_lista.COUNT) := v_id;
  END LOOP;
  DBMS_SQL.CLOSE_CURSOR(c);
  COMMIT;
  RETURN v_lista;
EXCEPTION
  WHEN OTHERS THEN
    IF DBMS_SQL.IS_OPEN(c) THEN DBMS_SQL.CLOSE_CURSOR(c); END IF;
    ROLLBACK;
    RAISE;
END fn_ids_mysql;
/
SHOW ERRORS FUNCTION fn_ids_mysql

GRANT EXECUTE ON fn_ids_mysql TO rutasur;

-- Prueba (no escribe nada): cuántos centros hay en MySQL
SET SERVEROUTPUT ON
DECLARE
  v SYS.ODCIVARCHAR2LIST;
BEGIN
  v := fn_ids_mysql('sucursal');
  DBMS_OUTPUT.PUT_LINE('Centros en MySQL: ' || v.COUNT);
END;
/
