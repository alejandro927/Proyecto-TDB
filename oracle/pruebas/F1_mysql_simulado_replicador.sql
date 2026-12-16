-- F1: cambios "del lado MySQL" para las pruebas de conflicto. Como REPLICADOR.
-- Se escriben por el link: repl_mysql no deja evento (anti-eco), así que
-- simulan un cambio de MySQL que todavía no llegó a Oracle. Cada uno sube
-- la versión y pone la fecha a mano. Correr DESPUÉS de F0b y ANTES de F2.
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
DECLARE
  v_utc DATE := CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE);
  -- sube la versión, cambia p_set y pone la fecha p_fecha
  PROCEDURE sim(p_tabla IN VARCHAR2, p_pk IN VARCHAR2, p_id IN NUMBER, p_set IN VARCHAR2, p_fecha IN DATE) IS
    v NUMBER;
  BEGIN
    EXECUTE IMMEDIATE 'SELECT "version_registro" FROM "' || p_tabla || '"@flotamax WHERE "' || p_pk || '" = :1'
       INTO v USING p_id;
    EXECUTE IMMEDIATE 'UPDATE "' || p_tabla || '"@flotamax SET ' || p_set
      || ', "version_registro" = :1, "fecha_ultima_mod_utc" = :2 WHERE "' || p_pk || '" = :3'
      USING v + 1, p_fecha, p_id;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE(RPAD(p_tabla, 18) || p_id || ': versión ' || v || ' -> ' || (v + 1)
                         || ', fecha ' || TO_CHAR(p_fecha, 'YYYY-MM-DD HH24:MI:SS'));
  END sim;
BEGIN
  -- T1 sucursal: MySQL más reciente (+1 h), pero gana Oracle
  sim('centros_operacion', 'centro_id', 9901, '"capacidad_maxima" = 31', v_utc + 1/24);
  -- T2 vehículo: MySQL más reciente con menos kilómetros
  sim('unidades', 'unidad_id', 9903, '"estado" = ''Rentado'', "odometro_km" = 52000', v_utc + 1/24);
  -- T3 cliente: MySQL cambia teléfono y correo (+1 h)
  sim('clientes_flota', 'cliente_id', 9905,
      '"telefono_contacto" = ''9999-0002'', "email" = ''f2-mysql@prueba.hn''', v_utc + 1/24);
  -- T4 contrato: MySQL cambia la prioridad AHORA (antes que Oracle en F2)
  sim('contratos', 'contrato_id', 9907, '"nivel_prioridad" = 3', v_utc);
  -- T7 doble reserva: contrato 9916 en MySQL, mismo vehículo, confirmado hace 1 h
  EXECUTE IMMEDIATE 'INSERT INTO "contratos"@flotamax ("contrato_id", "cliente_id", "unidad_id",'
    || ' "centro_salida", "centro_retorno", "fecha_salida", "fecha_retorno", "estatus", "nivel_prioridad",'
    || ' "version_registro", "fecha_ultima_mod_utc", "eliminado")'
    || ' VALUES (9916, 9905, 9903, 9901, 9901, :1, :2, ''Reservado'', 3, 1, :3, 0)'
    USING TO_DATE('2027-03-03 14:00:00', 'YYYY-MM-DD HH24:MI:SS'),
          TO_DATE('2027-03-08 14:00:00', 'YYYY-MM-DD HH24:MI:SS'), v_utc - 1/24;
  COMMIT;
  DBMS_OUTPUT.PUT_LINE('contratos         9916: insertado (3 al 8 de marzo, UTC)');
END;
/
SPOOL OFF
