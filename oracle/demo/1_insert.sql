-- Inserta en MySQL, por el database link, el centro de prueba 9998.
SET ECHO ON
DECLARE
  v_utc DATE := CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE);
BEGIN
  INSERT INTO "centros_operacion"@flotamax
    ("centro_id", "nombre_centro", "municipio", "pais_operacion", "categoria",
     "capacidad_maxima", "version_registro", "fecha_ultima_mod_utc", "eliminado")
  VALUES (9998, 'PRUEBA DB LINK', 'Tegucigalpa', 'Honduras', 'Patio', 10, 1, v_utc, 0);
  COMMIT;
END;
/
SET ECHO OFF
