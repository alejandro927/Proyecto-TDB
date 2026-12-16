-- 15_carga_inicial.sql  -  FlotaMax (MySQL)

SET NAMES utf8mb4;
USE flotamax;


-- 1. VISTA PREVIA: cuantos eventos se van a generar por tabla

SELECT 'centros_operacion' AS tabla, COUNT(*) AS eventos
  FROM centros_operacion c
 WHERE  c.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'centros_operacion'
                              AND b.id_registro = CAST(c.centro_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'tipos_vehiculo' AS tabla, COUNT(*) AS eventos
  FROM tipos_vehiculo t
 WHERE  t.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'tipos_vehiculo'
                              AND b.id_registro = CAST(t.tipo_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'extras' AS tabla, COUNT(*) AS eventos
  FROM extras e
 WHERE  e.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'extras'
                              AND b.id_registro = CAST(e.extra_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'clientes_flota' AS tabla, COUNT(*) AS eventos
  FROM clientes_flota cl
 WHERE  cl.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'clientes_flota'
                              AND b.id_registro = CAST(cl.cliente_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'unidades' AS tabla, COUNT(*) AS eventos
  FROM unidades u
 WHERE  u.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'unidades'
                              AND b.id_registro = CAST(u.unidad_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'posicion_flota' AS tabla, COUNT(*) AS eventos
  FROM posicion_flota p
 WHERE  p.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'posicion_flota'
                              AND b.id_registro = CAST(p.posicion_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'contratos' AS tabla, COUNT(*) AS eventos
  FROM contratos co
 WHERE  co.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'contratos'
                              AND b.id_registro = CAST(co.contrato_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'facturas' AS tabla, COUNT(*) AS eventos
  FROM facturas f
 WHERE  f.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'facturas'
                              AND b.id_registro = CAST(f.factura_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'factura_extras' AS tabla, COUNT(*) AS eventos
  FROM factura_extras fe
 WHERE  fe.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'factura_extras'
                              AND b.id_registro = CAST(CONCAT(fe.factura_id, '-', fe.extra_id) AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
UNION ALL
SELECT 'movimientos_flota' AS tabla, COUNT(*) AS eventos
  FROM movimientos_flota m
 WHERE  m.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'movimientos_flota'
                              AND b.id_registro = CAST(m.movimiento_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'));

-- ---------------------------------------------------------------------
-- 2. GENERAR LOS EVENTOS (padres primero)
-- ---------------------------------------------------------------------

-- 2.1 centros_operacion
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'centros_operacion', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(c.centro_id AS CHAR) AS id_registro, c.version_registro,
               JSON_OBJECT('centro_id', c.centro_id,
                   'nombre_centro', c.nombre_centro,
                   'municipio', c.municipio,
                   'pais_operacion', c.pais_operacion,
                   'categoria', c.categoria,
                   'capacidad_maxima', c.capacidad_maxima,
                   'version_registro', c.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(c.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', c.eliminado) AS j
          FROM centros_operacion c
         WHERE  c.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'centros_operacion'
                              AND b.id_registro = CAST(c.centro_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY c.centro_id) x;
SELECT 'centros_operacion' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.2 tipos_vehiculo
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'tipos_vehiculo', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(t.tipo_id AS CHAR) AS id_registro, t.version_registro,
               JSON_OBJECT('tipo_id', t.tipo_id,
                   'fabricante', t.fabricante,
                   'linea', t.linea,
                   'segmento', t.segmento,
                   'pasajeros', t.pasajeros,
                   'tarifa_dia_usd', t.tarifa_dia_usd,
                   'version_registro', t.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(t.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', t.eliminado) AS j
          FROM tipos_vehiculo t
         WHERE  t.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'tipos_vehiculo'
                              AND b.id_registro = CAST(t.tipo_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY t.tipo_id) x;
SELECT 'tipos_vehiculo' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.3 extras
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'extras', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(e.extra_id AS CHAR) AS id_registro, e.version_registro,
               JSON_OBJECT('extra_id', e.extra_id,
                   'detalle', e.detalle,
                   'costo_dia_usd', e.costo_dia_usd,
                   'autorizacion_previa', e.autorizacion_previa,
                   'categoria', e.categoria,
                   'version_registro', e.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(e.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', e.eliminado) AS j
          FROM extras e
         WHERE  e.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'extras'
                              AND b.id_registro = CAST(e.extra_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY e.extra_id) x;
SELECT 'extras' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.4 clientes_flota
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'clientes_flota', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(cl.cliente_id AS CHAR) AS id_registro, cl.version_registro,
               JSON_OBJECT('cliente_id', cl.cliente_id,
                   'nombre_cliente', cl.nombre_cliente,
                   'tipo_doc', cl.tipo_doc,
                   'documento', cl.documento,
                   'telefono_contacto', cl.telefono_contacto,
                   'email', cl.email,
                   'pais', cl.pais,
                   'licencia_valida', cl.licencia_valida,
                   'es_corporativo', cl.es_corporativo,
                   'fecha_alta', DATE_FORMAT(cl.fecha_alta, '%Y-%m-%dT%H:%i:%s'),
                   'version_registro', cl.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(cl.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', cl.eliminado) AS j
          FROM clientes_flota cl
         WHERE  cl.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'clientes_flota'
                              AND b.id_registro = CAST(cl.cliente_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY cl.cliente_id) x;
SELECT 'clientes_flota' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.5 unidades
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'unidades', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(u.unidad_id AS CHAR) AS id_registro, u.version_registro,
               JSON_OBJECT('unidad_id', u.unidad_id,
                   'placa', u.placa,
                   'vin', u.vin,
                   'tipo_id', u.tipo_id,
                   'anio_fabricacion', u.anio_fabricacion,
                   'odometro_km', u.odometro_km,
                   'es_automatico', u.es_automatico,
                   'estado', u.estado,
                   'version_registro', u.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(u.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', u.eliminado) AS j
          FROM unidades u
         WHERE  u.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'unidades'
                              AND b.id_registro = CAST(u.unidad_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY u.unidad_id) x;
SELECT 'unidades' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.6 posicion_flota
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'posicion_flota', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(p.posicion_id AS CHAR) AS id_registro, p.version_registro,
               JSON_OBJECT('posicion_id', p.posicion_id,
                   'unidad_id', p.unidad_id,
                   'centro_id', p.centro_id,
                   'combustible', p.combustible,
                   'fecha_modificacion', DATE_FORMAT(p.fecha_modificacion, '%Y-%m-%dT%H:%i:%s'),
                   'version_registro', p.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(p.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', p.eliminado) AS j
          FROM posicion_flota p
         WHERE  p.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'posicion_flota'
                              AND b.id_registro = CAST(p.posicion_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY p.posicion_id) x;
SELECT 'posicion_flota' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.7 contratos
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'contratos', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(co.contrato_id AS CHAR) AS id_registro, co.version_registro,
               JSON_OBJECT('contrato_id', co.contrato_id,
                   'cliente_id', co.cliente_id,
                   'unidad_id', co.unidad_id,
                   'centro_salida', co.centro_salida,
                   'centro_retorno', co.centro_retorno,
                   'fecha_salida', DATE_FORMAT(co.fecha_salida, '%Y-%m-%dT%H:%i:%s'),
                   'fecha_retorno', DATE_FORMAT(co.fecha_retorno, '%Y-%m-%dT%H:%i:%s'),
                   'estatus', co.estatus,
                   'nivel_prioridad', co.nivel_prioridad,
                   'version_registro', co.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(co.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', co.eliminado) AS j
          FROM contratos co
         WHERE  co.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'contratos'
                              AND b.id_registro = CAST(co.contrato_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY co.contrato_id) x;
SELECT 'contratos' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.8 facturas
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'facturas', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(f.factura_id AS CHAR) AS id_registro, f.version_registro,
               JSON_OBJECT('factura_id', f.factura_id,
                   'contrato_id', f.contrato_id,
                   'fecha', DATE_FORMAT(f.fecha, '%Y-%m-%dT%H:%i:%s'),
                   'subtotal_usd', f.subtotal_usd,
                   'impuesto_usd', f.impuesto_usd,
                   'monto_total_usd', f.monto_total_usd,
                   'comentarios', LEFT(f.comentarios, 2000),
                   'version_registro', f.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(f.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', f.eliminado) AS j
          FROM facturas f
         WHERE  f.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'facturas'
                              AND b.id_registro = CAST(f.factura_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY f.factura_id) x;
SELECT 'facturas' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.9 factura_extras
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'factura_extras', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(CONCAT(fe.factura_id, '-', fe.extra_id) AS CHAR) AS id_registro, fe.version_registro,
               JSON_OBJECT('factura_id', fe.factura_id,
                   'extra_id', fe.extra_id,
                   'dias', fe.dias,
                   'subtotal_usd', fe.subtotal_usd,
                   'incluye_impuesto', fe.incluye_impuesto,
                   'version_registro', fe.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(fe.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', fe.eliminado) AS j
          FROM factura_extras fe
         WHERE  fe.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'factura_extras'
                              AND b.id_registro = CAST(CONCAT(fe.factura_id, '-', fe.extra_id) AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY fe.factura_id, fe.extra_id) x;
SELECT 'factura_extras' AS tabla, ROW_COUNT() AS eventos_generados;

-- 2.10 movimientos_flota
INSERT INTO bitacora_replicacion
    (id_transaccion, secuencia, tabla_afectada, id_registro, tipo_operacion,
     columnas_modificadas, datos_anteriores_json, datos_nuevos_json,
     nodo_origen, usuario_bd, ip_origen, version_anterior, version_nueva, hash_registro)
SELECT CONCAT('ci-', REPLACE(UUID(), '-', '')), 1, 'movimientos_flota', x.id_registro, 'INSERT',
       NULL, NULL, x.j,
       'MYSQL', USER(), SUBSTRING_INDEX(USER(), '@', -1), NULL, x.version_registro, SHA2(x.j, 256)
  FROM (SELECT CAST(m.movimiento_id AS CHAR) AS id_registro, m.version_registro,
               JSON_OBJECT('movimiento_id', m.movimiento_id,
                   'unidad_id', m.unidad_id,
                   'centro_origen', m.centro_origen,
                   'centro_destino', m.centro_destino,
                   'km_recorridos', m.km_recorridos,
                   'motivo', m.motivo,
                   'fecha_movimiento', DATE_FORMAT(m.fecha_movimiento, '%Y-%m-%dT%H:%i:%s'),
                   'version_registro', m.version_registro,
                   'fecha_ultima_mod_utc', DATE_FORMAT(m.fecha_ultima_mod_utc, '%Y-%m-%dT%H:%i:%s.%f'),
                   'eliminado', m.eliminado) AS j
          FROM movimientos_flota m
         WHERE  m.eliminado = 0
           AND NOT EXISTS (SELECT 1 FROM bitacora_replicacion b
                            WHERE b.tabla_afectada = 'movimientos_flota'
                              AND b.id_registro = CAST(m.movimiento_id AS CHAR)
                              AND (b.estado_replicacion IN ('PENDIENTE','EN_PROCESO','ERROR','DLQ')
                                   OR b.id_transaccion LIKE 'ci-%'))
         ORDER BY m.movimiento_id) x;
SELECT 'movimientos_flota' AS tabla, ROW_COUNT() AS eventos_generados;

-- ---------------------------------------------------------------------
-- 3. REVISION: eventos de carga inicial por tabla y estado.
-- Correrla varias veces: tienen que ir pasando de PENDIENTE a APLICADO
-- (o CONFLICTO si Oracle los rechaza por una regla).
-- ---------------------------------------------------------------------
SELECT tabla_afectada, estado_replicacion, COUNT(*) AS eventos
FROM   bitacora_replicacion
WHERE  id_transaccion LIKE 'ci-%'
GROUP  BY tabla_afectada, estado_replicacion
ORDER  BY FIELD(tabla_afectada, 'centros_operacion','tipos_vehiculo','extras','clientes_flota',
                'unidades','posicion_flota','contratos','facturas','factura_extras','movimientos_flota'),
          estado_replicacion;
