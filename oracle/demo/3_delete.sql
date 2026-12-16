-- Borra (físicamente) en MySQL el centro de prueba 9998.
SET ECHO ON
DELETE FROM "centros_operacion"@flotamax WHERE "centro_id" = 9998;
COMMIT;
SET ECHO OFF
