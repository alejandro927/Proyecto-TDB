-- =====================================================================
-- 10_control_replicacion.sql  -  RutaSur (Oracle)
-- Tablas de control que usan los jobs de replicación:
--   1. mapeo_replicacion : qué columna de Oracle corresponde a cuál de
--                          MySQL y qué transformación lleva.
--   2. log_replicacion   : logs del sistema (errores, advertencias de
--                          transformación, conflictos, lotes, reintentos).
--   3. Purga: eventos APLICADO/DESCARTADO con más de 7 días.
-- Ejecutar como RUTASUR.
--
-- Con el mapeo en una tabla, el job es genérico: para la adenda de la
-- semana 6 (cambio de esquema) basta con agregar o cambiar filas aquí.
-- =====================================================================
SET DEFINE OFF
SET SQLBLANKLINES ON

-- ---------------------------------------------------------------------
-- 1. Mapeo de columnas Oracle <-> MySQL
-- transformacion:
--   DIRECTO_N   número sin cambios          TEXTO       texto, se trunca al largo destino
--   BOOL        'S'/'N' <-> 1/0             FECHA_LOCAL hora local <-> UTC (±6 h)
--   FECHA_UTC   fecha ya en UTC (técnica)   MONEDA      HNL <-> USD con la tasa
--   PRIORIDAD   1..3 <-> 1..5               COMBUSTIBLE % <-> fracciones
--   PLACA       PCB1234 <-> PCB-1234        PAIS        HN <-> Honduras
--   ENUM        según el dominio (columna dominio)
--   TOTAL       se recalcula como suma de las columnas en dominio (facturas)
-- es_corporativo (MySQL) no tiene equivalente: no se mapea, así Oracle
-- nunca lo sobrescribe.
-- ---------------------------------------------------------------------
CREATE TABLE mapeo_replicacion (
  tabla_oracle    VARCHAR2(30)  NOT NULL,
  tabla_mysql     VARCHAR2(30)  NOT NULL,
  columna_oracle  VARCHAR2(30)  NOT NULL,
  columna_mysql   VARCHAR2(30)  NOT NULL,
  es_pk           CHAR(1)       DEFAULT 'N' NOT NULL,
  transformacion  VARCHAR2(20)  NOT NULL,
  dominio         VARCHAR2(30),
  largo_oracle    NUMBER(5),
  largo_mysql     NUMBER(5),
  orden           NUMBER(3)     NOT NULL,
  CONSTRAINT pk_mapeo_replicacion PRIMARY KEY (tabla_oracle, columna_oracle),
  CONSTRAINT uk_mapeo_mysql       UNIQUE (tabla_mysql, columna_mysql),
  CONSTRAINT ck_mapeo_pk          CHECK (es_pk IN ('S','N')),
  CONSTRAINT ck_mapeo_transf      CHECK (transformacion IN
      ('DIRECTO_N','TEXTO','BOOL','FECHA_LOCAL','FECHA_UTC','MONEDA',
       'PRIORIDAD','COMBUSTIBLE','PLACA','PAIS','ENUM','TOTAL'))
);

-- cliente_renta <-> clientes_flota
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','id_cliente','cliente_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','nombre_completo','nombre_cliente','N','TEXTO',NULL,120,150,2);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','tipo_documento','tipo_doc','N','ENUM','TIPO_DOCUMENTO',NULL,NULL,3);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','num_documento','documento','N','TEXTO',NULL,20,25,4);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','telefono','telefono_contacto','N','TEXTO',NULL,20,25,5);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','correo','email','N','TEXTO',NULL,100,120,6);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','pais_origen','pais','N','PAIS',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','licencia_vigente','licencia_valida','N','BOOL',NULL,NULL,NULL,8);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','fecha_registro','fecha_alta','N','FECHA_LOCAL',NULL,NULL,NULL,9);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,10);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,11);
INSERT INTO mapeo_replicacion VALUES ('cliente_renta','clientes_flota','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,12);
-- sucursal <-> centros_operacion
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','id_sucursal','centro_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','nombre_sucursal','nombre_centro','N','TEXTO',NULL,100,120,2);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','ciudad','municipio','N','TEXTO',NULL,80,100,3);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','pais','pais_operacion','N','PAIS',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','tipo_sucursal','categoria','N','ENUM','TIPO_SUCURSAL',NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','capacidad_vehiculos','capacidad_maxima','N','DIRECTO_N',NULL,NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,8);
INSERT INTO mapeo_replicacion VALUES ('sucursal','centros_operacion','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,9);
-- modelo_vehiculo <-> tipos_vehiculo
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','id_modelo','tipo_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','marca','fabricante','N','TEXTO',NULL,40,50,2);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','modelo','linea','N','TEXTO',NULL,40,50,3);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','categoria','segmento','N','ENUM','CATEGORIA_MODELO',NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','capacidad_pasajeros','pasajeros','N','DIRECTO_N',NULL,NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','tarifa_diaria','tarifa_dia_usd','N','MONEDA',NULL,NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,8);
INSERT INTO mapeo_replicacion VALUES ('modelo_vehiculo','tipos_vehiculo','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,9);
-- vehiculo <-> unidades
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','id_vehiculo','unidad_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','placa','placa','N','PLACA',NULL,NULL,NULL,2);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','vin','vin','N','TEXTO',NULL,17,17,3);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','id_modelo','tipo_id','N','DIRECTO_N',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','anio','anio_fabricacion','N','DIRECTO_N',NULL,NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','kilometraje','odometro_km','N','DIRECTO_N',NULL,NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','transmision_automatica','es_automatico','N','BOOL',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','estado_operacion','estado','N','ENUM','ESTADO_VEHICULO',NULL,NULL,8);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,9);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,10);
INSERT INTO mapeo_replicacion VALUES ('vehiculo','unidades','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,11);
-- ubicacion_vehiculo <-> posicion_flota
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','id_ubicacion','posicion_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','id_vehiculo','unidad_id','N','DIRECTO_N',NULL,NULL,NULL,2);
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','id_sucursal','centro_id','N','DIRECTO_N',NULL,NULL,NULL,3);
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','nivel_combustible','combustible','N','COMBUSTIBLE',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','fecha_actualizacion','fecha_modificacion','N','FECHA_LOCAL',NULL,NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('ubicacion_vehiculo','posicion_flota','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,8);
-- contrato_renta <-> contratos
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','id_contrato','contrato_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','id_cliente','cliente_id','N','DIRECTO_N',NULL,NULL,NULL,2);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','id_vehiculo','unidad_id','N','DIRECTO_N',NULL,NULL,NULL,3);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','sucursal_retiro','centro_salida','N','DIRECTO_N',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','sucursal_devolucion','centro_retorno','N','DIRECTO_N',NULL,NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','fecha_inicio','fecha_salida','N','FECHA_LOCAL',NULL,NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','fecha_fin','fecha_retorno','N','FECHA_LOCAL',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','estado_contrato','estatus','N','ENUM','ESTADO_CONTRATO',NULL,NULL,8);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','prioridad','nivel_prioridad','N','PRIORIDAD',NULL,NULL,NULL,9);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,10);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,11);
INSERT INTO mapeo_replicacion VALUES ('contrato_renta','contratos','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,12);
-- factura <-> facturas
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','id_factura','factura_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','id_contrato','contrato_id','N','DIRECTO_N',NULL,NULL,NULL,2);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','fecha_emision','fecha','N','FECHA_LOCAL',NULL,NULL,NULL,3);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','subtotal','subtotal_usd','N','MONEDA',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','isv','impuesto_usd','N','MONEDA',NULL,NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','total','monto_total_usd','N','TOTAL','subtotal,isv',NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','observaciones','comentarios','N','TEXTO',NULL,150,4000,7);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,8);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,9);
INSERT INTO mapeo_replicacion VALUES ('factura','facturas','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,10);
-- servicio_renta <-> extras
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','id_servicio','extra_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','descripcion','detalle','N','TEXTO',NULL,120,150,2);
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','costo_diario','costo_dia_usd','N','MONEDA',NULL,NULL,NULL,3);
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','requiere_autorizacion','autorizacion_previa','N','BOOL',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','tipo_servicio','categoria','N','ENUM','TIPO_SERVICIO',NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('servicio_renta','extras','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,8);
-- detalle_factura <-> factura_extras
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','id_factura','factura_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','id_servicio','extra_id','S','DIRECTO_N',NULL,NULL,NULL,2);
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','dias','dias','N','DIRECTO_N',NULL,NULL,NULL,3);
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','subtotal','subtotal_usd','N','MONEDA',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','aplica_isv','incluye_impuesto','N','BOOL',NULL,NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('detalle_factura','factura_extras','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,8);
-- traslado_vehiculo <-> movimientos_flota
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','id_traslado','movimiento_id','S','DIRECTO_N',NULL,NULL,NULL,1);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','id_vehiculo','unidad_id','N','DIRECTO_N',NULL,NULL,NULL,2);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','sucursal_origen','centro_origen','N','DIRECTO_N',NULL,NULL,NULL,3);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','sucursal_destino','centro_destino','N','DIRECTO_N',NULL,NULL,NULL,4);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','km_recorridos','km_recorridos','N','DIRECTO_N',NULL,NULL,NULL,5);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','motivo','motivo','N','ENUM','MOTIVO_TRASLADO',NULL,NULL,6);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','fecha_traslado','fecha_movimiento','N','FECHA_LOCAL',NULL,NULL,NULL,7);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','version_registro','version_registro','N','DIRECTO_N',NULL,NULL,NULL,8);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','fecha_ultima_mod_utc','fecha_ultima_mod_utc','N','FECHA_UTC',NULL,NULL,NULL,9);
INSERT INTO mapeo_replicacion VALUES ('traslado_vehiculo','movimientos_flota','eliminado','eliminado','N','BOOL',NULL,NULL,NULL,10);
COMMIT;

-- ---------------------------------------------------------------------
-- 2. Logs del sistema (los consulta la interfaz; se exportan a CSV/JSON)
-- nivel: INFO, ADVERTENCIA, ERROR
-- tipo : LOTE, CONEXION, TRANSFORMACION, CONFLICTO, REINTENTO, DLQ, ERROR
-- ---------------------------------------------------------------------
CREATE TABLE log_replicacion (
  id_log            NUMBER(12) GENERATED ALWAYS AS IDENTITY
                    CONSTRAINT pk_log_replicacion PRIMARY KEY,
  fecha_hora_utc    TIMESTAMP(6)   DEFAULT SYS_EXTRACT_UTC(SYSTIMESTAMP) NOT NULL,
  nivel             VARCHAR2(12)   NOT NULL,
  tipo              VARCHAR2(20)   NOT NULL,
  direccion         VARCHAR2(12),
  job               VARCHAR2(40),
  tabla             VARCHAR2(30),
  id_evento         VARCHAR2(36),
  id_registro       VARCHAR2(30),
  columna           VARCHAR2(30),
  valor_original    VARCHAR2(400),
  valor_convertido  VARCHAR2(400),
  mensaje           VARCHAR2(1000),
  registros         NUMBER(8),
  duracion_ms       NUMBER(10),
  CONSTRAINT ck_log_nivel CHECK (nivel IN ('INFO','ADVERTENCIA','ERROR')),
  CONSTRAINT ck_log_tipo  CHECK (tipo IN
      ('LOTE','CONEXION','TRANSFORMACION','CONFLICTO','REINTENTO','DLQ','ERROR'))
);
CREATE INDEX ix_log_fecha ON log_replicacion (fecha_hora_utc);
CREATE INDEX ix_log_tipo  ON log_replicacion (tipo, nivel);

-- REPLICADOR lee el mapeo y escribe logs; no puede borrar ni modificar logs
GRANT SELECT ON mapeo_replicacion TO replicador;
GRANT SELECT, INSERT ON log_replicacion TO replicador;

-- ---------------------------------------------------------------------
-- 3. Purga: APLICADO/DESCARTADO > 7 días (bitácora), logs > 30 días.
-- La corre RUTASUR (dueño), así REPLICADOR no necesita DELETE.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE prc_purgar_bitacora AS
  v_bitacora NUMBER;
  v_logs     NUMBER;
BEGIN
  DELETE FROM bitacora_replicacion
   WHERE estado_replicacion IN ('APLICADO','DESCARTADO')
     AND fecha_aplicacion < SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '7' DAY;
  v_bitacora := SQL%ROWCOUNT;

  DELETE FROM log_replicacion
   WHERE fecha_hora_utc < SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '30' DAY
     AND tipo NOT IN ('CONFLICTO','DLQ');
  v_logs := SQL%ROWCOUNT;

  INSERT INTO log_replicacion (nivel, tipo, job, mensaje, registros)
  VALUES ('INFO', 'LOTE', 'JOB_PURGA',
          'Purga: ' || v_bitacora || ' eventos, ' || v_logs || ' logs', v_bitacora + v_logs);
  COMMIT;
END prc_purgar_bitacora;
/
SHOW ERRORS PROCEDURE prc_purgar_bitacora

BEGIN
  DBMS_SCHEDULER.DROP_JOB('JOB_PURGA', force => TRUE);
EXCEPTION
  WHEN OTHERS THEN NULL;
END;
/
BEGIN
  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => 'JOB_PURGA',
    job_type        => 'STORED_PROCEDURE',
    job_action      => 'PRC_PURGAR_BITACORA',
    start_date      => SYSTIMESTAMP,
    repeat_interval => 'FREQ=DAILY; BYHOUR=3; BYMINUTE=0',
    enabled         => TRUE,
    comments        => 'Purga diaria de la bitácora (APLICADO > 7 días) y logs (> 30 días)');
END;
/

-- ---------------------------------------------------------------------
-- Verificación
-- ---------------------------------------------------------------------
SELECT tabla_oracle, tabla_mysql, COUNT(*) AS columnas
  FROM mapeo_replicacion GROUP BY tabla_oracle, tabla_mysql ORDER BY 1;
SELECT job_name, enabled, state, repeat_interval FROM user_scheduler_jobs
 WHERE job_name = 'JOB_PURGA';
