-- =====================================================================
-- 15_acciones_operador.sql  -  RutaSur (Oracle)
-- Acciones del dashboard. La interfaz no cambia datos: inserta una
-- solicitud en acciones_operador y JOB_ACCIONES (archivo 18) la procesa
-- en el siguiente ciclo con pkg_replicacion.procesar_acciones.
--   REPROCESAR_DLQ     : id_evento (de cualquiera de las dos bitácoras);
--                        vuelve a PENDIENTE toda su transacción
--   RESOLVER_CONFLICTO : id_conflicto + resolucion ORIGEN, DESTINO o
--                        EDITADA (datos_json con nombres de columna de Oracle)
--   RECONCILIAR        : reconciliación a pedido
-- También: columnas de resolución en conflictos_replicacion y tipos nuevos
-- en log_replicacion. Ejecutar como RUTASUR, después del 14 y antes del 11.
-- =====================================================================
SET DEFINE OFF

-- ---------------------------------------------------------------------
-- 1. Tipos de log nuevos: RECONCILIACION y ACCION
-- ---------------------------------------------------------------------
ALTER TABLE log_replicacion DROP CONSTRAINT ck_log_tipo;
ALTER TABLE log_replicacion ADD CONSTRAINT ck_log_tipo CHECK (tipo IN
  ('LOTE','CONEXION','TRANSFORMACION','CONFLICTO','REINTENTO','DLQ','ERROR',
   'RECONCILIACION','ACCION'));

-- ---------------------------------------------------------------------
-- 2. Conflictos: quién y cómo se resolvió
-- ---------------------------------------------------------------------
ALTER TABLE conflictos_replicacion ADD (
  resolucion            VARCHAR2(10),
  resuelto_por          VARCHAR2(60),
  fecha_resolucion_utc  TIMESTAMP(6),
  id_accion             NUMBER(12),
  CONSTRAINT ck_conflictos_resolucion CHECK (resolucion IN ('ORIGEN','DESTINO','EDITADA')));
-- el motor revisa por id_evento que un conflicto no se registre dos veces
CREATE INDEX ix_conflictos_evento ON conflictos_replicacion (id_evento);
-- REPLICADOR la lee y la cierra al resolver (ya tenía INSERT)
GRANT SELECT, UPDATE ON conflictos_replicacion TO replicador;

-- ---------------------------------------------------------------------
-- 3. Acciones del operador
-- ---------------------------------------------------------------------
CREATE TABLE acciones_operador (
  id_accion            NUMBER(12) GENERATED ALWAYS AS IDENTITY
                       CONSTRAINT pk_acciones_operador PRIMARY KEY,
  fecha_solicitud_utc  TIMESTAMP(6)  DEFAULT SYS_EXTRACT_UTC(SYSTIMESTAMP) NOT NULL,
  usuario_web          VARCHAR2(60)  NOT NULL,   -- usuario que inició sesión en la interfaz
  usuario_bd           VARCHAR2(60),             -- lo pone el trigger
  tipo_accion          VARCHAR2(20)  NOT NULL,
  id_evento            VARCHAR2(36),
  id_conflicto         NUMBER(12),
  resolucion           VARCHAR2(10),
  datos_json           CLOB,
  comentario           VARCHAR2(400),
  estado               VARCHAR2(12)  DEFAULT 'PENDIENTE' NOT NULL,
  procesado_por        VARCHAR2(40),
  fecha_proceso_utc    TIMESTAMP(6),
  resultado            VARCHAR2(1000),
  CONSTRAINT ck_acciones_tipo   CHECK (tipo_accion IN ('REPROCESAR_DLQ','RESOLVER_CONFLICTO','RECONCILIAR')),
  CONSTRAINT ck_acciones_estado CHECK (estado IN ('PENDIENTE','EN_PROCESO','HECHA','ERROR')),
  CONSTRAINT ck_acciones_resol  CHECK (resolucion IN ('ORIGEN','DESTINO','EDITADA')),
  CONSTRAINT ck_acciones_json   CHECK (datos_json IS JSON),
  -- cada tipo trae lo que necesita
  CONSTRAINT ck_acciones_datos  CHECK (
       (tipo_accion = 'REPROCESAR_DLQ'     AND id_evento IS NOT NULL)
    OR (tipo_accion = 'RESOLVER_CONFLICTO' AND id_conflicto IS NOT NULL AND resolucion IS NOT NULL
        AND (resolucion <> 'EDITADA' OR datos_json IS NOT NULL))
    OR  tipo_accion = 'RECONCILIAR'),
  CONSTRAINT fk_acciones_conflicto FOREIGN KEY (id_conflicto)
    REFERENCES conflictos_replicacion (id_conflicto)
);
CREATE INDEX ix_acciones_estado ON acciones_operador (estado, id_accion);

-- La solicitud siempre entra PENDIENTE y sin resultado, aunque la interfaz
-- mande otra cosa; el usuario de base de datos se toma de la sesión
CREATE OR REPLACE TRIGGER trg_acciones_operador_bi
BEFORE INSERT ON acciones_operador
FOR EACH ROW
BEGIN
  :NEW.estado              := 'PENDIENTE';
  :NEW.fecha_solicitud_utc := SYS_EXTRACT_UTC(SYSTIMESTAMP);
  :NEW.usuario_bd          := SYS_CONTEXT('USERENV', 'SESSION_USER');
  :NEW.procesado_por       := NULL;
  :NEW.fecha_proceso_utc   := NULL;
  :NEW.resultado           := NULL;
END;
/
SHOW ERRORS TRIGGER trg_acciones_operador_bi

-- DASHBOARD inserta y lee (para mostrar el estado de sus acciones), pero no
-- las cambia ni las borra; REPLICADOR (JOB_ACCIONES) lee y cambia el estado
GRANT SELECT, INSERT ON acciones_operador TO dashboard;
GRANT SELECT, UPDATE ON acciones_operador TO replicador;

-- ---------------------------------------------------------------------
-- Verificación
-- ---------------------------------------------------------------------
SELECT table_name FROM user_tables WHERE table_name = 'ACCIONES_OPERADOR';
SELECT column_name FROM user_tab_columns
 WHERE table_name = 'CONFLICTOS_REPLICACION'
   AND column_name IN ('RESOLUCION','RESUELTO_POR','FECHA_RESOLUCION_UTC','ID_ACCION');
SELECT grantee, table_name, privilege FROM user_tab_privs_made
 WHERE table_name IN ('ACCIONES_OPERADOR','CONFLICTOS_REPLICACION')
 ORDER BY table_name, grantee, privilege;

-- ---------------------------------------------------------------------
-- Uso desde la interfaz (usuario DASHBOARD):
--   INSERT INTO rutasur.acciones_operador (usuario_web, tipo_accion, id_evento)
--   VALUES (:usuario, 'REPROCESAR_DLQ', :id_evento);
--   INSERT INTO rutasur.acciones_operador (usuario_web, tipo_accion, id_conflicto, resolucion)
--   VALUES (:usuario, 'RESOLVER_CONFLICTO', :id_conflicto, 'ORIGEN');
--   INSERT INTO rutasur.acciones_operador (usuario_web, tipo_accion)
--   VALUES (:usuario, 'RECONCILIAR');
--   COMMIT;
-- ---------------------------------------------------------------------
