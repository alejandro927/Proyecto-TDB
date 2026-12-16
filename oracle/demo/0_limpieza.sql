-- Borra de MySQL los centros de prueba 9996 y 9998 (deja la demo en cero).
SET ECHO ON
DELETE FROM "centros_operacion"@flotamax WHERE "centro_id" IN (9996, 9998);
COMMIT;
SET ECHO OFF
