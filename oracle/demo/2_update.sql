-- Actualiza en MySQL el centro 9998: capacidad, nombre, versión y fecha UTC.
SET ECHO ON
DECLARE
  v_utc DATE := CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE);
BEGIN
  UPDATE "centros_operacion"@flotamax
     SET "capacidad_maxima" = 20,
         "nombre_centro" = 'PRUEBA DB LINK (actualizado)',
         "version_registro" = "version_registro" + 1,
         "fecha_ultima_mod_utc" = v_utc
   WHERE "centro_id" = 9998;
  COMMIT;
END;
/
SET ECHO OFF
