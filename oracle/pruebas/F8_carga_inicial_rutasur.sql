-- F8: carga inicial. Como RUTASUR. Primero solo cuenta; después genera
-- los eventos de UNA tabla (servicio_renta) para probar.
-- Luego, como REPLICADOR: EXEC pkg_replicacion.procesar_envio('MANUAL')
-- (las veces que haga falta) y F7 de nuevo para ver que bajan las diferencias.
SET ECHO ON
SET SERVEROUTPUT ON
SPOOL /tmp/pruebas_politicas.log APPEND
-- 1. solo cuenta (no escribe nada)
EXEC prc_carga_inicial
-- 2. genera los de servicio_renta
EXEC prc_carga_inicial('servicio_renta', 'N')
-- esperado: un INSERT PENDIENTE por servicio que falta en MySQL, id_transaccion 'ci-...'
SELECT orden_evento, id_transaccion, id_registro, tipo_operacion, version_nueva, estado_replicacion
  FROM bitacora_replicacion
 WHERE id_transaccion LIKE 'ci-%' AND estado_replicacion = 'PENDIENTE'
 ORDER BY orden_evento;
-- 3. otra vez: ya no genera nada (los registros tienen un evento en camino)
EXEC prc_carga_inicial('servicio_renta', 'N')
SPOOL OFF
-- Todas las tablas, cuando la prueba salga bien:  EXEC prc_carga_inicial(NULL, 'N')
