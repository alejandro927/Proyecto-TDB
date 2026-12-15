# Guía de instalación y pruebas — Replicación (parte Oracle / RutaSur)

Cada paso dice **qué hace**, **con qué usuario**, **cómo probarlo** y **cómo deshacerlo**.
La idea es avanzar paso por paso: si una prueba falla, se corrige solo ese paso,
sin desmontar lo anterior.

Antes de conectarte a SQL*Plus (en la VM), para que los acentos salgan bien:

```bash
export NLS_LANG=AMERICAN_AMERICA.AL32UTF8
```

**Cómo conectarse.** Desde Linux (la clave la pide SQL*Plus):

```bash
sqlplus rutasur@localhost:1521/FREEPDB1
sqlplus replicador@localhost:1521/FREEPDB1
```

Para cambiar de usuario: `EXIT` y volver a entrar con `sqlplus`. No hay alias
`FREEPDB1` en `tnsnames.ora`, y `CONNECT usuario@//host:1521/freepdb1` dentro
de SQL*Plus da `SP2-0306`. Para dejar varias pruebas en un mismo log:
`SPOOL /tmp/archivo.log APPEND`.

Subir los archivos a la VM (desde la carpeta del repo, en tu PC):

```
scp -i <tu-llave.pem> oracle/07_*.sql oracle/09_*.sql oracle/10_*.sql oracle/11_*.sql oracle/12_*.sql azureuser@<IP-de-la-VM>:/tmp/
```

| Paso | Archivo | Usuario | Qué deja hecho |
|---|---|---|---|
| 0 | (solo verificación) | REPLICADOR | Se confirma cómo entrega el gateway la bitácora de MySQL |
| 1 | `07_permisos_replicador.sql` | RUTASUR | REPLICADOR puede leer/insertar/actualizar las 10 tablas |
| 2 | package de Tiffany | RUTASUR | `PKG_TRANSFORMACION` instalado y con permiso para REPLICADOR |
| 3 | `09_triggers_bitacora.sql` | RUTASUR | Cada cambio en Oracle queda en la bitácora |
| 4 | `10_control_replicacion.sql` | RUTASUR | Mapeo de columnas, tabla de logs y purga diaria |
| 5 | `11_pkg_replicacion.sql` | REPLICADOR | El motor que envía y recibe |
| 6 | Pruebas a mano | REPLICADOR / RUTASUR | Se confirma que todo funciona antes de automatizar |
| 7 | `12_jobs_replicacion.sql` | REPLICADOR | 4 jobs cada 30 s (se crean apagados) |

---

## Paso 0 — Cómo ve el gateway la bitácora de MySQL

**Qué pasa:** el driver ODBC de MySQL (utf8mb4) reporta cada columna al doble de
su tamaño: `CHAR(36)` llega como `CHAR(72)` y el JSON, `VARCHAR(4000)`, como 8000
bytes. Eso pasa el límite de `VARCHAR2` y Oracle lo convierte en `LONG`. Con
columnas `LONG` el gateway no acepta `ORDER BY` (ORA-02070).

**Cómo lo resuelve el motor (`11_pkg_replicacion.sql`):** lee en dos tiempos.
1. La lista de eventos pendientes **sin** los JSON, con `WHERE` y `ORDER BY "orden_evento"`.
2. Por cada evento que va a aplicar, sus dos JSON con `WHERE "id_evento" = :1`
   (`leer_json_remoto`), en variables `VARCHAR2(32767)`.

Las columnas `CHAR` se leen en variables anchas y se les aplica `TRIM`.

> Se probó `HS_KEEP_REMOTE_COLUMN_SIZE = ALL` en `initFLOTAMAX.ora`: no cambia
> nada, porque el tamaño ya viene doblado desde el driver. No se usa.

**Prueba** (como REPLICADOR):

```sql
DESC "bitacora_replicacion"@flotamax
```

Esperado: `datos_anteriores_json` y `datos_nuevos_json` salen como `LONG`, y
`columnas_modificadas` como `VARCHAR2(2000)`. Si algún día salen como
`VARCHAR2`, la lectura en dos tiempos sigue funcionando igual.

La lectura en dos tiempos se comprueba en el Paso 6 (recepción a mano).

---

## Paso 1 — Permisos de REPLICADOR (`07_permisos_replicador.sql`)

**Qué hace:** da `SELECT, INSERT, UPDATE` en las 10 tablas y `SELECT` en
`parametros_replicacion`. **No da DELETE**: los borrados que llegan de MySQL se
aplican como `eliminado = 'S'` (tombstone).

```sql
-- sesión de RUTASUR (ver "Cómo conectarse")
@/tmp/07_permisos_replicador.sql
```

**Prueba:** el `SELECT` final muestra **35 filas**: 30 de las tablas, 1 de
parámetros y las 4 que ya tenía la bitácora. Si el paso 4 ya se había corrido,
salen **38**: se suman SELECT en `mapeo_replicacion` y SELECT/INSERT en
`log_replicacion`. Como REPLICADOR:

```sql
SELECT COUNT(*) FROM rutasur.vehiculo;   -- ya no da ORA-00942
```

**Deshacer:** `REVOKE SELECT, INSERT, UPDATE ON <tabla> FROM replicador;`

---

## Paso 2 — Package de transformación de Tiffany

**Qué hace:** instala `PKG_TRANSFORMACION` (las reglas de conversión). Es el
package de Tiffany: rama `tiffanny`, carpeta `Paquete_transformacion/`, archivos
`PKG_TRANSFORMACION.sql` (spec) y `PKG_TRANSFORMACION_BODY.sql` (body). Se suben
a la VM con `scp` como `/tmp/pkg_spec.sql` y `/tmp/pkg_body.sql`.

> Si el body da `PLS-00103` en las líneas 138 y 147: en PL/SQL `CAST` no
> acepta `NUMBER(12,2)`. Cambiar `CAST(ROUND(...) AS NUMBER(12,2))` por
> `ROUND(..., 2)` (`v_resultado` ya es `NUMBER(12,2)`).

```sql
-- sesión de RUTASUR (ver "Cómo conectarse")
@/tmp/pkg_spec.sql
@/tmp/pkg_body.sql
SHOW ERRORS PACKAGE BODY PKG_TRANSFORMACION
GRANT EXECUTE ON pkg_transformacion TO replicador;
```

**Prueba:**

```sql
SELECT pkg_transformacion.mapear_enum('TIPO_SUCURSAL','CIUDAD','ORA_TO_MYSQL') FROM dual;  -- Urbana
SELECT pkg_transformacion.combustible_oracle_to_mysql(70) FROM dual;                     -- 3/4
SELECT pkg_transformacion.pais_oracle_to_mysql('HN') FROM dual;                          -- Honduras
```

> Las funciones de moneda y fecha devuelven NULL si se llaman solas, porque el
> package todavía no carga la tasa/offset por sí mismo. **No afecta** a la
> replicación: `pkg_replicacion` le carga esos valores antes de usarlo.

**Deshacer:** `DROP PACKAGE pkg_transformacion;`

---

## Paso 3 — Triggers de bitácora (`09_triggers_bitacora.sql`)

**Qué hace:**

- `PKG_BITACORA`: registra un evento (id de transacción, secuencia, hash SHA-256).
  Si el cambio lo hace REPLICADOR, **no registra nada** (anti-eco).
- Por cada tabla, 2 triggers (20 en total):
  - `TRG_VER_<tabla>_BU` (BEFORE UPDATE): sube `version_registro` y
    `fecha_ultima_mod_utc` solo si cambió alguna columna de negocio.
  - `TRG_BIT_<tabla>_AIUD` (AFTER INSERT/UPDATE/DELETE): guarda el antes y
    después en JSON y la lista de `columnas_modificadas`.

```sql
-- sesión de RUTASUR (ver "Cómo conectarse")
@/tmp/09_triggers_bitacora.sql
```

**Prueba 3.1 — sí registra (como RUTASUR):**

```sql
UPDATE vehiculo SET kilometraje = kilometraje + 1 WHERE id_vehiculo = 1;
SELECT version_registro FROM vehiculo WHERE id_vehiculo = 1;   -- subió en 1
SELECT tipo_operacion, columnas_modificadas, version_anterior, version_nueva, estado_replicacion
  FROM bitacora_replicacion ORDER BY orden_evento DESC FETCH FIRST 1 ROWS ONLY;
-- UPDATE | ["kilometraje"] | n | n+1 | PENDIENTE
ROLLBACK;   -- se deshace el cambio y el evento juntos
```

**Prueba 3.2 — una transacción = un id:** dos `UPDATE` seguidos y un `SELECT`
de `id_transaccion, secuencia`: mismo id, secuencias 1 y 2. `ROLLBACK`.

**Prueba 3.3 — anti-eco (como REPLICADOR).** El cambio tiene que ser real: un
`UPDATE` que no cambia nada no se registra nunca, sea quien sea el usuario, así
que no prueba el anti-eco.

```sql
SELECT COUNT(*) FROM rutasur.bitacora_replicacion;                          -- n
SELECT version_registro, kilometraje FROM rutasur.vehiculo WHERE id_vehiculo = 1;
UPDATE rutasur.vehiculo SET kilometraje = kilometraje + 1 WHERE id_vehiculo = 1;
SELECT COUNT(*) FROM rutasur.bitacora_replicacion;                          -- sigue en n
SELECT version_registro, kilometraje FROM rutasur.vehiculo WHERE id_vehiculo = 1;
-- el km subió 1, la versión NO cambió
ROLLBACK;
```

**Deshacer** (como RUTASUR):

```sql
BEGIN
  FOR t IN (SELECT trigger_name FROM user_triggers
             WHERE trigger_name LIKE 'TRG\_VER\_%' ESCAPE '\'
                OR trigger_name LIKE 'TRG\_BIT\_%' ESCAPE '\') LOOP
    EXECUTE IMMEDIATE 'DROP TRIGGER ' || t.trigger_name;
  END LOOP;
END;
/
DROP PACKAGE pkg_bitacora;
```

Para apagarlos sin borrarlos: `ALTER TRIGGER <nombre> DISABLE;`

---

## Paso 4 — Tablas de control (`10_control_replicacion.sql`)

**Qué hace:**

- `MAPEO_REPLICACION` (97 filas): qué columna de Oracle va con cuál de MySQL y
  qué transformación lleva. El motor lee esta tabla, así que la **adenda de la
  semana 6** (cambio de esquema) se resuelve agregando o cambiando filas aquí.
  `es_corporativo` no está mapeado a propósito: Oracle nunca lo sobrescribe.
- `LOG_REPLICACION`: errores, advertencias de transformación (texto truncado,
  redondeos), conflictos, reintentos, DLQ y resumen de cada lote. Es lo que va a
  leer el dashboard.
- `PRC_PURGAR_BITACORA` + `JOB_PURGA` (diario, 3:00 a. m.): borra eventos
  `APLICADO`/`DESCARTADO` de más de 7 días y logs de más de 30 días (los de
  conflicto y DLQ se quedan).

```sql
-- sesión de RUTASUR (ver "Cómo conectarse")
@/tmp/10_control_replicacion.sql
```

**Prueba:** el primer `SELECT` da 10 tablas (de 7 a 13 columnas cada una) y el
segundo muestra `JOB_PURGA` con `ENABLED = TRUE`. Probar la purga a mano:

```sql
EXEC prc_purgar_bitacora
SELECT mensaje FROM log_replicacion ORDER BY id_log DESC FETCH FIRST 1 ROWS ONLY;
```

**Deshacer:**

```sql
EXEC DBMS_SCHEDULER.DROP_JOB('JOB_PURGA', force => TRUE)
DROP PROCEDURE prc_purgar_bitacora;
DROP TABLE log_replicacion PURGE;
DROP TABLE mapeo_replicacion PURGE;
```

---

## Paso 5 — Motor de replicación (`11_pkg_replicacion.sql`)

**Qué hace `PKG_REPLICACION`:**

1. Lee tasa, offset y máximo de intentos de `parametros_replicacion`.
2. **Envío:** toma transacciones `PENDIENTE` de la bitácora de Oracle (la más
   antigua primero), las reserva con `FOR UPDATE SKIP LOCKED` y las aplica en MySQL.
3. **Recepción:** lee la bitácora de MySQL por el link, reserva cada evento con
   un `UPDATE` condicionado al estado leído y lo aplica en Oracle.
4. Por cada evento: revisa `eventos_aplicados` (idempotencia), lee versión y
   `eliminado` del destino, decide si hay conflicto, transforma **solo las
   columnas modificadas** y ejecuta el `INSERT`/`UPDATE` con binds.
5. Confirma primero en el destino y después marca el evento en el origen
   (commits separados: el gateway no deja modificar las dos bases en una misma
   transacción).

| Situación | Resultado |
|---|---|
| Aplicado bien | `APLICADO` + fila en `eventos_aplicados` |
| Evento ya aplicado antes | `APLICADO` (no se repite) |
| INSERT de algo que ya existe | `CONFLICTO` DUPLICIDAD |
| UPDATE con versión distinta en destino | `CONFLICTO` CONCURRENTE |
| UPDATE sobre registro eliminado | `CONFLICTO` ELIMINACION (no se recrea) |
| DELETE | borrado lógico (`eliminado`) |
| Error (link caído, registro aún no existe…) | `ERROR`, reintento en 5, 15, 45, 135 s |
| quinto fallo | `DLQ` |

```sql
-- sesión de REPLICADOR (ver "Cómo conectarse")
@/tmp/11_pkg_replicacion.sql
```

**Prueba:** el último `SELECT` muestra `PACKAGE` y `PACKAGE BODY` en `VALID`.
Transformaciones sueltas (no tocan ninguna tabla):

```sql
SELECT pkg_replicacion.probar_conversion('vehiculo','placa','PCB1234','ORA_A_MYSQL') FROM dual;            -- PCB-1234
SELECT pkg_replicacion.probar_conversion('modelo_vehiculo','tarifa_diaria','1240','ORA_A_MYSQL') FROM dual; -- 50
SELECT pkg_replicacion.probar_conversion('contrato_renta','prioridad','1','ORA_A_MYSQL') FROM dual;         -- 5
SELECT pkg_replicacion.probar_conversion('contrato_renta','fecha_inicio','2026-12-13T08:00:00','ORA_A_MYSQL') FROM dual; -- 14:00
SELECT pkg_replicacion.probar_conversion('ubicacion_vehiculo','nivel_combustible','70','ORA_A_MYSQL') FROM dual;  -- 3/4 (+ advertencia en log)
SELECT pkg_replicacion.probar_conversion('ubicacion_vehiculo','nivel_combustible','3/4','MYSQL_A_ORA') FROM dual; -- 75
```

**Deshacer:** `DROP PACKAGE pkg_replicacion;` (como REPLICADOR).

---

## Paso 6 — Pruebas a mano (antes de encender los jobs)

> **Importante:** cada base tiene sus propios datos de prueba (ids impares en
> Oracle, pares en MySQL), así que un registro de Oracle **todavía no existe en
> MySQL**. Para las pruebas de UPDATE usá un registro que primero hayas creado
> con INSERT (prueba 6.1), o esperá la carga inicial (ver "Pendiente").
>
> Si la bitácora de Oracle tiene eventos viejos de pruebas en `PENDIENTE`,
> descartalos antes para que no se envíen (si está vacía, no hace falta):
>
> ```sql
> -- como RUTASUR
> UPDATE bitacora_replicacion SET estado_replicacion = 'DESCARTADO'
>  WHERE estado_replicacion = 'PENDIENTE';
> COMMIT;
> ```

**Cómo trabajar:** dos ventanas SSH abiertas a la vez, una como RUTASUR (hace
los cambios) y otra como REPLICADOR (envía). Guardar todo en un mismo log con
`SPOOL /tmp/paso_6_envio.log APPEND`.

> **SQL*Plus: capturar un id con `NEW_VALUE`.** `COLUMN id_servicio NEW_VALUE v_id`
> guarda el número con el formato de pantalla, con espacios adelante
> (`'        41'`), y `id_registro = '&v_id'` no encuentra nada. Se captura como
> texto: `SELECT TO_CHAR(id_servicio) AS id_servicio ...`. Así `&v_id` sirve
> igual como texto (`'41'`) y como número (`"extra_id" = 41`). Requiere
> `SET DEFINE ON` (el script `11` deja `DEFINE OFF`).

**6.0 Permisos de escritura de `repl_mysql`** (antes de escribir en MySQL).
`UPDATE ... WHERE 1 = 0` en cada tabla: MySQL valida el permiso sin tocar
filas ni disparar los triggers de FlotaMax.

```sql
-- como REPLICADOR
SET SERVEROUTPUT ON
DECLARE
  TYPE t_lista IS TABLE OF VARCHAR2(200);
  v_tabs t_lista;
  PROCEDURE probar(p_tabla IN VARCHAR2, p_col IN VARCHAR2) IS
  BEGIN
    EXECUTE IMMEDIATE 'UPDATE "' || p_tabla || '"@flotamax SET "' || p_col || '" = "' || p_col || '" WHERE 1 = 0';
    ROLLBACK;
    DBMS_OUTPUT.PUT_LINE('OK     ' || p_tabla);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      DBMS_OUTPUT.PUT_LINE('ERROR  ' || p_tabla || ': ' || SQLERRM);
  END probar;
BEGIN
  SELECT DISTINCT tabla_mysql BULK COLLECT INTO v_tabs FROM rutasur.mapeo_replicacion ORDER BY tabla_mysql;
  FOR i IN 1 .. v_tabs.COUNT LOOP
    probar(v_tabs(i), 'version_registro');
  END LOOP;
  probar('bitacora_replicacion', 'estado_replicacion');
END;
/
```

Esperado: `OK` en las 11. `UPDATE command denied` (MySQL 1142) = falta el
permiso en esa tabla; pedírselo a Jorge. No prueba el `INSERT`: eso se ve en 6.1.

> Resultado del 2026-12-14: 10 de 11. Falta `UPDATE` en `movimientos_flota`
> (par de `traslado_vehiculo`); pendiente del lado de MySQL.

**Anti-eco de MySQL (en cada envío).** Contar la bitácora de MySQL antes y
después de `procesar_envio`. Si el número sube, los triggers de FlotaMax no
están ignorando a `repl_mysql` y el cambio volvería a Oracle como eco.

```sql
SELECT COUNT(*) FROM "bitacora_replicacion"@flotamax;   -- antes
COMMIT;
EXEC pkg_replicacion.procesar_envio('MANUAL')
SELECT COUNT(*) FROM "bitacora_replicacion"@flotamax;   -- después: igual
COMMIT;
```

**6.1 Envío de un INSERT** (RUTASUR crea, REPLICADOR envía):

```sql
-- como RUTASUR
INSERT INTO servicio_renta (descripcion, costo_diario, requiere_autorizacion, tipo_servicio)
VALUES ('Prueba replicacion 6.1', 248, 'N', 'EQUIPO');
COMMIT;

-- como REPLICADOR
SET DEFINE ON
COLUMN id_servicio NEW_VALUE v_id
COLUMN id_evento   NEW_VALUE v_ev
SELECT TO_CHAR(id_servicio) AS id_servicio FROM rutasur.servicio_renta
 WHERE descripcion = 'Prueba replicacion 6.1';
EXEC pkg_replicacion.procesar_envio('MANUAL')
SELECT id_evento, estado_replicacion, mensaje_error FROM rutasur.bitacora_replicacion
 WHERE tabla_afectada = 'servicio_renta' AND id_registro = '&v_id';         -- APLICADO
SELECT "detalle", "costo_dia_usd", "autorizacion_previa", "categoria", "version_registro", "eliminado"
  FROM "extras"@flotamax WHERE "extra_id" = &v_id;    -- 10, 0, Equipo, 1, 0
SELECT COUNT(*) FROM "eventos_aplicados"@flotamax WHERE "id_evento" = '&v_ev';   -- 1
COMMIT;
```

Esto prueba también el bind `TIMESTAMP` hacia MySQL (`fecha_ultima_mod_utc`):
si la fila llegó, `c_ts_como_fecha` se queda en `FALSE`.

**6.2 Envío de un UPDATE** (el trigger registra solo la columna cambiada):

```sql
-- como RUTASUR
UPDATE servicio_renta SET costo_diario = 496 WHERE descripcion = 'Prueba replicacion 6.1';
COMMIT;
-- evento: UPDATE, ["costo_diario"], versión 1 -> 2
-- como REPLICADOR
EXEC pkg_replicacion.procesar_envio('MANUAL')
SELECT "costo_dia_usd", "version_registro" FROM "extras"@flotamax WHERE "extra_id" = &v_id;  -- 20, versión 2
COMMIT;
```

**6.3 Idempotencia:** volver a poner el último evento en `PENDIENTE` y correr
el envío otra vez. Debe quedar `APLICADO` con
"Ya estaba aplicado en MySQL (idempotencia)" en `mensaje_error` (ahí también
van las notas de los eventos que salen bien), y MySQL no cambia.

```sql
-- como REPLICADOR (tiene UPDATE sobre la bitácora)
SELECT id_evento FROM rutasur.bitacora_replicacion
 WHERE tabla_afectada = 'servicio_renta' AND id_registro = '&v_id'
 ORDER BY orden_evento DESC FETCH FIRST 1 ROWS ONLY;
UPDATE rutasur.bitacora_replicacion SET estado_replicacion = 'PENDIENTE' WHERE id_evento = '&v_ev';
COMMIT;
EXEC pkg_replicacion.procesar_envio('MANUAL')
```

**6.4 Recepción:** pedirle a Jorge un cambio en MySQL (o hacerlo vos con su
usuario de aplicación), luego:

```sql
-- como REPLICADOR
EXEC pkg_replicacion.procesar_recepcion('MANUAL')
SELECT "estado_replicacion", "mensaje_error" FROM "bitacora_replicacion"@flotamax
 ORDER BY "orden_evento" DESC FETCH FIRST 3 ROWS ONLY;
```

**6.5 Conflicto concurrente:** cambiar el mismo registro en las dos bases antes
de correr los procesos. El que llega segundo queda en `CONFLICTO` y en
`rutasur.log_replicacion` aparece una fila `tipo = 'CONFLICTO'`.

**6.6 Reintentos y DLQ** (evento falso que apunta a un registro que no existe):

```sql
-- como RUTASUR
INSERT INTO bitacora_replicacion
  (id_transaccion, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas,
   datos_anteriores_json, datos_nuevos_json, version_anterior, version_nueva)
VALUES
  ('prueba-dlq', 'vehiculo', '999999', 'UPDATE', '["kilometraje"]',
   '{"id_vehiculo":999999}',
   '{"id_vehiculo":999999,"kilometraje":1,"version_registro":2,"fecha_ultima_mod_utc":"2026-12-13T00:00:00.000000"}',
   1, 2);
COMMIT;
```

Repetir 5 veces (como REPLICADOR), adelantando la espera para no esperar los
segundos reales:

```sql
EXEC pkg_replicacion.procesar_envio('MANUAL')
UPDATE rutasur.bitacora_replicacion
   SET proximo_intento = SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '1' SECOND
 WHERE id_transaccion = 'prueba-dlq';
COMMIT;
SELECT estado_replicacion, intentos_replicacion FROM rutasur.bitacora_replicacion
 WHERE id_transaccion = 'prueba-dlq';
```

Resultado: `ERROR` 1, 2, 3, 4 y al quinto `DLQ` (con `proximo_intento` vacío).
Una sexta corrida no lo toma: un evento en DLQ ya no se reintenta. En el log:
4 filas `REINTENTO` (esperas de 5, 15, 45 y 135 s) y 1 `DLQ`.

```sql
SELECT nivel, tipo, mensaje FROM rutasur.log_replicacion
 WHERE id_evento = (SELECT id_evento FROM rutasur.bitacora_replicacion WHERE id_transaccion = 'prueba-dlq')
 ORDER BY id_log;
```

Al terminar se puede dejar en `DLQ` (sirve de ejemplo para el dashboard) o
pasarlo a `DESCARTADO`.

**6.7 Borrados.** Dos casos, con servicios de prueba distintos:

- **A. Borrado lógico en Oracle** (la convención del proyecto). El trigger lo
  registra como `UPDATE` de `["eliminado"]` y en MySQL llega `eliminado = 1`.

  ```sql
  -- como RUTASUR
  UPDATE servicio_renta SET eliminado = 'S' WHERE descripcion = 'Prueba replicacion 6.1';
  COMMIT;
  -- como REPLICADOR: procesar_envio -> "extras" con eliminado 1 y versión 3
  ```

- **B. `DELETE` físico en Oracle.** El trigger guarda un evento `DELETE` con el
  JSON del antes (sin versión nueva). El motor **no borra** en MySQL: hace
  `UPDATE ... eliminado = 1` con versión = la de MySQL + 1, y el evento queda
  `APLICADO` con el mensaje "Eliminado lógico". Primero hay que enviar el
  INSERT y confirmar que llegó: si no, el DELETE sale `APLICADO` con "No existe
  en destino, no hay nada que eliminar" y no prueba nada.

  ```sql
  -- como RUTASUR
  INSERT INTO servicio_renta (descripcion, costo_diario, requiere_autorizacion, tipo_servicio)
  VALUES ('Prueba replicacion 6.5 DELETE', 124, 'S', 'SEGURO');
  COMMIT;
  -- como REPLICADOR: procesar_envio -> "extras": 5 USD, autorizacion_previa 1, Seguro
  -- como RUTASUR
  DELETE FROM servicio_renta WHERE descripcion = 'Prueba replicacion 6.5 DELETE';
  COMMIT;
  -- como REPLICADOR (la fila ya no está en Oracle: el id sale de la bitácora)
  SELECT id_registro FROM rutasur.bitacora_replicacion
   WHERE tabla_afectada = 'servicio_renta' AND tipo_operacion = 'DELETE'
   ORDER BY orden_evento DESC FETCH FIRST 1 ROWS ONLY;
  EXEC pkg_replicacion.procesar_envio('MANUAL')
  -- "extras": la fila sigue, eliminado 1, versión 2
  ```

  Queda a propósito una diferencia: la fila existe en MySQL (eliminada) y no
  en Oracle. La reconciliación no debería contarla como inconsistencia.

**Reprocesar algo que quedó en la DLQ** (cuando ya se corrigió la causa):

```sql
UPDATE rutasur.bitacora_replicacion
   SET estado_replicacion = 'PENDIENTE', intentos_replicacion = 0, proximo_intento = NULL
 WHERE id_evento = '<id>';
COMMIT;
```

**Consultas útiles:**

```sql
-- cuántos eventos hay en cada estado
SELECT estado_replicacion, COUNT(*) FROM rutasur.bitacora_replicacion GROUP BY estado_replicacion;
-- últimos logs
SELECT fecha_hora_utc, nivel, tipo, tabla, columna, valor_original, valor_convertido, mensaje
  FROM rutasur.log_replicacion ORDER BY id_log DESC FETCH FIRST 20 ROWS ONLY;
```

---

## Paso 7 — Jobs (`12_jobs_replicacion.sql`)

**Qué hace:** crea `JOB_ENVIO_1/2` y `JOB_RECEPCION_1/2`, cada 30 s, **apagados**.

```sql
-- sesión de REPLICADOR (ver "Cómo conectarse")
@/tmp/12_jobs_replicacion.sql
```

**Encender** (solo si el paso 6 salió bien):

```sql
EXEC DBMS_SCHEDULER.ENABLE('JOB_ENVIO_1, JOB_ENVIO_2, JOB_RECEPCION_1, JOB_RECEPCION_2')
```

**Prueba:** hacer un cambio como RUTASUR, esperar 30 s y ver que el evento quedó
`APLICADO` sin correr nada a mano. Revisar:

```sql
SELECT job_name, status, actual_start_date, errors FROM user_scheduler_job_run_details
 WHERE job_name LIKE 'JOB_%' ORDER BY log_date DESC FETCH FIRST 10 ROWS ONLY;
```

**Apagar / deshacer:**

```sql
EXEC DBMS_SCHEDULER.DISABLE('JOB_ENVIO_1, JOB_ENVIO_2, JOB_RECEPCION_1, JOB_RECEPCION_2', force => TRUE)
-- o borrarlos: volver a correr la primera parte de 12_jobs_replicacion.sql
```

---

## Si algo falla

| Síntoma | Qué revisar |
|---|---|
| `ORA-01031` / `ORA-00942` en el package | Paso 1 (permisos) o falta el `GRANT EXECUTE` del paso 2 |
| `PLS-00201: rutasur.pkg_transformacion` | Paso 2 no hecho o el package de Tiffany tiene errores |
| Error con un bind de fecha hacia MySQL | En `11_pkg_replicacion.sql` poner `c_ts_como_fecha := TRUE` y volver a correrlo |
| `ORA-28500` / `ORA-02063` | MySQL apagado o link caído: el evento se reintenta solo |
| Eventos en `EN_PROCESO` que no avanzan | Se liberan solos a los 5 min (reserva vencida) |
| Bloqueos raros con el link | Sesiones viejas de `dg4odbc`: cerrarlas como usuario oracle |
| `ORA-12514` al conectar | Revisar con `lsnrctl status` que `freepdb1` aparezca `READY`; si no, `ALTER SYSTEM REGISTER;` como sysdba. Último recurso (con la configuración actual no debería hacer falta): `ALTER SYSTEM SET LOCAL_LISTENER='(ADDRESS=(PROTOCOL=IPC)(KEY=EXTPROC1521))' SCOPE=MEMORY;` y de nuevo `ALTER SYSTEM REGISTER;` |

## Pendiente (depende del equipo)

- **Jorge (MySQL):** el usuario `repl_mysql` necesita `SELECT, INSERT, UPDATE`
  en las 10 tablas de FlotaMax (sin DELETE), y confirmar que un DELETE que
  viene de Oracle se aplica como `eliminado = TRUE`.
- **Tiffany:** declarar `cargar_parametros` en la especificación y llamarlo
  en un bloque de inicialización del package.
- **Equipo:** carga inicial (que cada base tenga los registros de la otra),
  reconciliación y la tabla/política final de conflictos
  (`registrar_conflicto` en `pkg_replicacion` es el punto donde se conecta).
- **Facturas:** por ahora se convierten subtotal e ISV, y el total se recalcula
  como su suma en destino. Si se requiere que el subtotal también se recalcule
  desde las líneas, se agrega después.
