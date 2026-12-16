-- =====================================================================
-- 14_conflictos.sql  -  RutaSur (Oracle)
-- Tabla de conflictos: cada conflicto con ambas versiones del registro,
-- la regla aplicada y el resultado. La llena pkg_replicacion
-- (registrar_conflicto) y la consulta el dashboard.
-- Ejecutar como RUTASUR, antes de reinstalar el 11.
-- =====================================================================
SET DEFINE OFF

-- version_origen : JSON del evento (nombres de columna del origen)
-- version_destino: fila del destino antes de resolver (nombres del destino)
CREATE TABLE conflictos_replicacion (
  id_conflicto     NUMBER(12) GENERATED ALWAYS AS IDENTITY
                   CONSTRAINT pk_conflictos_replicacion PRIMARY KEY,
  fecha_utc        TIMESTAMP(6)  DEFAULT SYS_EXTRACT_UTC(SYSTIMESTAMP) NOT NULL,
  direccion        VARCHAR2(12),
  tabla            VARCHAR2(30)  NOT NULL,
  id_registro      VARCHAR2(30),
  id_evento        VARCHAR2(36),
  tipo             VARCHAR2(20)  NOT NULL,
  version_origen   CLOB,
  version_destino  CLOB,
  regla_aplicada   VARCHAR2(400),
  resultado        VARCHAR2(20)  NOT NULL,
  estado           VARCHAR2(10)  DEFAULT 'PENDIENTE' NOT NULL,
  CONSTRAINT ck_conflictos_tipo CHECK (tipo IN
      ('CONCURRENTE','ELIMINACION','DUPLICIDAD','DOMINIO',
       'ESTADO_CERRADO','DOBLE_RESERVA','SOLO_INSERCION','REGLA_NEGOCIO')),
  CONSTRAINT ck_conflictos_resultado CHECK (resultado IN
      ('GANA_ORIGEN','GANA_DESTINO','RECHAZADO','PENDIENTE_MANUAL')),
  CONSTRAINT ck_conflictos_estado  CHECK (estado IN ('RESUELTO','PENDIENTE')),
  CONSTRAINT ck_conflictos_origen  CHECK (version_origen IS JSON),
  CONSTRAINT ck_conflictos_destino CHECK (version_destino IS JSON)
);
CREATE INDEX ix_conflictos_estado   ON conflictos_replicacion (estado, fecha_utc);
CREATE INDEX ix_conflictos_registro ON conflictos_replicacion (tabla, id_registro);

-- REPLICADOR solo agrega conflictos; el dashboard solo los lee
GRANT INSERT ON conflictos_replicacion TO replicador;
GRANT SELECT ON conflictos_replicacion TO dashboard;

-- Verificación
SELECT table_name FROM user_tables WHERE table_name = 'CONFLICTOS_REPLICACION';
