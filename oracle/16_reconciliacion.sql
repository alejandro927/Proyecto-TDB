-- =====================================================================
-- 16_reconciliacion.sql  -  RutaSur (Oracle)
-- Resultado de la reconciliación (pkg_replicacion.reconciliar):
--   reconciliacion_replicacion : una fila por corrida (resumen)
--   reconciliacion_tabla       : conteos por tabla de cada corrida
--   reconciliacion_detalle     : cada diferencia encontrada
-- La llena REPLICADOR (JOB_RECONCILIACION cada 10 min, o la acción
-- RECONCILIAR del dashboard). Ejecutar como RUTASUR, antes del 11.
-- =====================================================================
SET DEFINE OFF

-- diferencias  : no justificadas (deberían ser 0)
-- justificadas : el registro tiene un conflicto PENDIENTE
-- en_camino    : registros con eventos sin terminar en alguna bitácora (no se comparan)
CREATE TABLE reconciliacion_replicacion (
  id_reconciliacion  NUMBER(10) GENERATED ALWAYS AS IDENTITY
                     CONSTRAINT pk_reconciliacion PRIMARY KEY,
  fecha_inicio_utc   TIMESTAMP(6)  DEFAULT SYS_EXTRACT_UTC(SYSTIMESTAMP) NOT NULL,
  fecha_fin_utc      TIMESTAMP(6),
  origen             VARCHAR2(10)  NOT NULL,
  estado             VARCHAR2(16)  DEFAULT 'EN_CURSO' NOT NULL,
  comparados         NUMBER(10),
  diferencias        NUMBER(10),
  justificadas       NUMBER(10),
  en_camino          NUMBER(10),
  mensaje            VARCHAR2(1000),
  CONSTRAINT ck_reconciliacion_origen CHECK (origen IN ('JOB','OPERADOR','MANUAL')),
  CONSTRAINT ck_reconciliacion_estado CHECK (estado IN ('EN_CURSO','OK','CON_DIFERENCIAS','ERROR'))
);

CREATE TABLE reconciliacion_tabla (
  id_reconciliacion  NUMBER(10)    NOT NULL,
  tabla              VARCHAR2(30)  NOT NULL,
  filas_oracle       NUMBER(10),
  filas_mysql        NUMBER(10),
  comparados         NUMBER(10),
  diferencias        NUMBER(10),
  justificadas       NUMBER(10),
  en_camino          NUMBER(10),
  CONSTRAINT pk_reconciliacion_tabla PRIMARY KEY (id_reconciliacion, tabla),
  CONSTRAINT fk_reconciliacion_tabla FOREIGN KEY (id_reconciliacion)
    REFERENCES reconciliacion_replicacion (id_reconciliacion)
);

-- tipo: SOLO_ORACLE / SOLO_MYSQL (paso 1, ids) o COLUMNA (paso 2)
CREATE TABLE reconciliacion_detalle (
  id_detalle         NUMBER(12) GENERATED ALWAYS AS IDENTITY
                     CONSTRAINT pk_reconciliacion_detalle PRIMARY KEY,
  id_reconciliacion  NUMBER(10)    NOT NULL,
  tabla              VARCHAR2(30)  NOT NULL,
  id_registro        VARCHAR2(40)  NOT NULL,
  tipo               VARCHAR2(12)  NOT NULL,
  columna            VARCHAR2(30),
  valor_oracle       VARCHAR2(400),
  valor_mysql        VARCHAR2(400),
  justificada        CHAR(1)       DEFAULT 'N' NOT NULL,
  motivo             VARCHAR2(200),
  CONSTRAINT ck_reconciliacion_tipo   CHECK (tipo IN ('SOLO_ORACLE','SOLO_MYSQL','COLUMNA')),
  CONSTRAINT ck_reconciliacion_just   CHECK (justificada IN ('S','N')),
  CONSTRAINT fk_reconciliacion_detalle FOREIGN KEY (id_reconciliacion)
    REFERENCES reconciliacion_replicacion (id_reconciliacion)
);
CREATE INDEX ix_reconciliacion_detalle ON reconciliacion_detalle (id_reconciliacion, tabla);

-- REPLICADOR escribe; el dashboard lee
GRANT SELECT, INSERT, UPDATE ON reconciliacion_replicacion TO replicador;
GRANT SELECT, INSERT         ON reconciliacion_tabla       TO replicador;
GRANT SELECT, INSERT         ON reconciliacion_detalle     TO replicador;
GRANT SELECT ON reconciliacion_replicacion TO dashboard;
GRANT SELECT ON reconciliacion_tabla       TO dashboard;
GRANT SELECT ON reconciliacion_detalle     TO dashboard;

-- Verificación: 3 tablas
SELECT table_name FROM user_tables WHERE table_name LIKE 'RECONCILIACION%' ORDER BY table_name;
