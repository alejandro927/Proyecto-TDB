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
scp -i <tu-llave.pem> oracle/07_*.sql oracle/09_*.sql oracle/10_*.sql oracle/11_*.sql oracle/12_*.sql oracle/13_*.sql azureuser@<IP-de-la-VM>:/tmp/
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
| 8 | `13_dashboard_rutasur.sql` y `13_dashboard_replicador.sql` | RUTASUR y REPLICADOR | El dashboard puede reprocesar la DLQ sin tener `UPDATE` |

---

## Paso 0 — Cómo ve el gateway la bitácora de MySQL

**Qué pasa:** el gateway agranda el tamaño de las columnas de MySQL (utf8mb4).
Cuánto depende de `HS_KEEP_REMOTE_COLUMN_SIZE` en `initFLOTAMAX.ora`:

| | Sin el parámetro (x24) | Con `HS_KEEP_REMOTE_COLUMN_SIZE = ALL` (x2) |
|---|---|---|
| `id_evento` `CHAR(36)` | `CHAR(864)` | `CHAR(72)` |
| `columnas_modificadas`, `mensaje_error` | `LONG` | `VARCHAR2(2000)` |
| JSON `VARCHAR(4000)` | `LONG` | `LONG` (8000 bytes) |

El parámetro **se usa** (está en `initFLOTAMAX.ora`): reduce de x24 a x2. Aun así
los JSON pasan el límite de `VARCHAR2` y siguen como `LONG`. Con columnas `LONG`
el gateway no acepta `ORDER BY` (ORA-02070). El parámetro se lee al abrir la
sesión: después de cambiarlo, salir de SQL*Plus y entrar de nuevo.

**Cómo lo resuelve el motor (`11_pkg_replicacion.sql`):** lee en dos tiempos, así
que funciona con o sin el parámetro.
1. La lista de eventos pendientes **sin** `columnas_modificadas` ni los JSON,
   con `WHERE` y `ORDER BY "orden_evento"`.
2. Por cada evento que va a aplicar, `columnas_modificadas` y los dos JSON con
   `WHERE "id_evento" = :1` (`leer_json_remoto`), en variables `VARCHAR2(32767)`.

Las demás columnas de texto se leen en variables `VARCHAR2(4000)` y se les aplica
`TRIM` (los `CHAR` llegan rellenos con espacios).

**Prueba** (como REPLICADOR):

```sql
DESC "bitacora_replicacion"@flotamax
```

Esperado (con el parámetro): `id_evento` como `CHAR(72)`, `columnas_modificadas`
como `VARCHAR2(2000)`, y `datos_anteriores_json` y `datos_nuevos_json` como `LONG`.
Si sale `CHAR(864)`, falta el parámetro en `initFLOTAMAX.ora`.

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
6. **Orden:** dentro de una transacción, por `secuencia`; entre transacciones,
   por registro. Un evento espera si hay un evento anterior del mismo registro
   (tabla + `id_registro`) en `PENDIENTE`, `ERROR` o `EN_PROCESO`. Esperar no
   suma intentos. Un evento en `DLQ` no bloquea.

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
| Evento anterior del mismo registro sin aplicar | espera sin sumar intento (envío: `ERROR` "Espera a un evento anterior del mismo registro"; recepción: sigue `PENDIENTE`) |

```sql
-- sesión de REPLICADOR (ver "Cómo conectarse")
@/tmp/11_pkg_replicacion.sql
```

**Prueba:** el último `SELECT` muestra `PACKAGE` y `PACKAGE BODY` en `VALID`.
Transformaciones sueltas (no tocan ninguna tabla):

```sql
-- esperado: PCB-1234
SELECT pkg_replicacion.probar_conversion('vehiculo','placa','PCB1234','ORA_A_MYSQL') FROM dual;
-- esperado: 50
SELECT pkg_replicacion.probar_conversion('modelo_vehiculo','tarifa_diaria','1240','ORA_A_MYSQL') FROM dual;
-- esperado: 5
SELECT pkg_replicacion.probar_conversion('contrato_renta','prioridad','1','ORA_A_MYSQL') FROM dual;
-- esperado: 14:00
SELECT pkg_replicacion.probar_conversion('contrato_renta','fecha_inicio','2026-12-13T08:00:00','ORA_A_MYSQL') FROM dual;
-- esperado: 3/4 (+ advertencia en log)
SELECT pkg_replicacion.probar_conversion('ubicacion_vehiculo','nivel_combustible','70','ORA_A_MYSQL') FROM dual;
-- esperado: 75
SELECT pkg_replicacion.probar_conversion('ubicacion_vehiculo','nivel_combustible','3/4','MYSQL_A_ORA') FROM dual;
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
permiso en esa tabla; hay que darlo del lado de MySQL. No prueba el `INSERT`: eso se ve en 6.1.

> Resultado del 2026-12-14: primero 10 de 11 (faltaba `UPDATE` en
> `movimientos_flota`, par de `traslado_vehiculo`). Después de habilitarlo en
> MySQL: 11 de 11.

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

**6.4 Recepción** (MySQL -> Oracle). El cambio se hace en MySQL con el usuario
de aplicación de FlotaMax, no con `repl_mysql` (sus triggers lo ignoran y no
quedaría en la bitácora). Luego, como REPLICADOR:

```sql
-- anti-eco: el conteo de la bitácora de Oracle no debe cambiar
SELECT COUNT(*) FROM rutasur.bitacora_replicacion;
EXEC pkg_replicacion.procesar_recepcion('MANUAL')
-- orden_evento = orden real; sin ORDER BY por si mensaje_error llega como LONG
SELECT "orden_evento", "tipo_operacion", "id_registro", "estado_replicacion",
       "intentos_replicacion", "proximo_intento", "mensaje_error"
  FROM "bitacora_replicacion"@flotamax
 WHERE "tabla_afectada" = 'centros_operacion';
COMMIT;
SELECT COUNT(*) FROM rutasur.bitacora_replicacion;
```

Para no esperar los reintentos, adelantar `proximo_intento` del evento en MySQL.
La fecha se calcula en una variable: el gateway no manda funciones a MySQL
(ORA-02070).

```sql
DECLARE
  v_prox DATE := CAST(SYS_EXTRACT_UTC(SYSTIMESTAMP) AS DATE) - 1/1440;
BEGIN
  UPDATE "bitacora_replicacion"@flotamax
     SET "proximo_intento" = v_prox
   WHERE "id_evento" = '<id>' AND "estado_replicacion" = 'ERROR';
  COMMIT;
END;
/
```

Resultado del 2026-12-14 (`centros_operacion`):

| Evento | Resultado |
|---|---|
| UPDATE centro 2 (orden 2; el centro no existe en Oracle) | `ERROR` 1 a 4 con ORA-20103 (5, 15, 45, 135 s) y `DLQ` al quinto |
| INSERT centro 14 (orden 8) | `APLICADO` en una corrida en que el centro 2 fallaba: HN, TALLER, San Pedro Sula, 12, versión 1, `N`; está en `eventos_aplicados` |
| UPDATE centro 2 (orden 10, otra transacción) | `PENDIENTE` con 0 intentos mientras el orden 2 estaba en `ERROR` (orden por registro); en la corrida en que el orden 2 pasó a `DLQ`, intentó por su cuenta (`ERROR` 1) |
| INSERT y DELETE centro 10000 | `DESCARTADO` en MySQL (ver el límite de abajo) |

La bitácora de Oracle quedó en 6 antes y después de cada corrida (anti-eco).
El orden 10 quedó en `ERROR`: el centro 2 no existe en Oracle, así que llegará
a `DLQ` cuando la recepción siga corriendo.

> **Límite conocido: `id_sucursal` es `NUMBER(4)`** (hasta 9999). Si MySQL
> genera un `centro_id` mayor, la recepción falla con ORA-01438 y el evento
> termina en la DLQ. Pasó en esta prueba: la demo del `04` inserta los centros
> 9996 y 9998 con id explícito, el `AUTO_INCREMENT` de `centros_operacion`
> subió y el siguiente id par fue 10000. Después de la demo hay que reiniciar
> el `AUTO_INCREMENT` en MySQL (lo hace el `04` del lado de MySQL).

**6.5 Conflictos.** El motor revisa el conflicto antes de transformar. Un
evento en `CONFLICTO` no toca la fila de destino, no se registra en
`eventos_aplicados` y es un estado final: no se reintenta ni bloquea a los
siguientes. En `rutasur.log_replicacion` queda una fila `ADVERTENCIA` /
`CONFLICTO`.

- **Caso 1, concurrente** (pendiente, con FlotaMax): cambiar el mismo registro
  en las dos bases antes de correr los procesos. El que llega segundo encuentra
  otra versión en destino y queda en `CONFLICTO`.
- **Caso 2, eliminación:** un `UPDATE` sobre un registro que en destino ya está
  eliminado. Se usa el servicio 41 (eliminado en la 6.7 A).
- **Caso 3, duplicidad:** un `INSERT` de un registro que ya existe en destino
  con otra versión. Se usa un evento falso del servicio 81 (de la 6.8) con
  versión 1; en MySQL está en la 2. Con la misma versión el motor lo daría por
  ya aplicado.

```sql
-- como RUTASUR
-- caso 2: 620 HNL = 25 USD; el trigger registra versión 3 -> 4
UPDATE servicio_renta SET costo_diario = 620 WHERE id_servicio = 41;
COMMIT;
-- caso 3: mismo formato que un INSERT del trigger, con versión 1
DECLARE
  v_json VARCHAR2(4000);
BEGIN
  SELECT JSON_OBJECT(
           'id_servicio' VALUE id_servicio,
           'descripcion' VALUE descripcion,
           'costo_diario' VALUE costo_diario,
           'requiere_autorizacion' VALUE requiere_autorizacion,
           'tipo_servicio' VALUE tipo_servicio,
           'version_registro' VALUE 1,
           'fecha_ultima_mod_utc' VALUE TO_CHAR(fecha_ultima_mod_utc, 'YYYY-MM-DD"T"HH24:MI:SS.FF6'),
           'eliminado' VALUE eliminado
           RETURNING VARCHAR2(4000))
    INTO v_json
    FROM servicio_renta
   WHERE id_servicio = 81;
  INSERT INTO bitacora_replicacion
    (id_transaccion, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas,
     datos_anteriores_json, datos_nuevos_json, version_anterior, version_nueva)
  VALUES
    ('prueba-duplicidad', 'servicio_renta', '81', 'INSERT', NULL,
     NULL, v_json, NULL, 1);
  COMMIT;
END;
/
```

Después, como REPLICADOR, `EXEC pkg_replicacion.procesar_envio('MANUAL')` y:

```sql
SELECT orden_evento, tipo_operacion, id_registro, estado_replicacion,
       intentos_replicacion, mensaje_error
  FROM rutasur.bitacora_replicacion
 WHERE tabla_afectada = 'servicio_renta' AND id_registro IN ('41', '81')
 ORDER BY orden_evento;
SELECT "extra_id", "costo_dia_usd", "version_registro", "eliminado"
  FROM "extras"@flotamax WHERE "extra_id" IN (41, 81);
COMMIT;
SELECT id_log, nivel, tipo, mensaje FROM rutasur.log_replicacion
 WHERE tipo = 'CONFLICTO' ORDER BY id_log DESC FETCH FIRST 2 ROWS ONLY;
```

Resultado del 2026-12-14:

| | Caso 2 (orden 61, UPDATE 41) | Caso 3 (orden 62, INSERT 81) |
|---|---|---|
| Estado | `CONFLICTO`, 0 intentos | `CONFLICTO`, 0 intentos |
| Mensaje | ELIMINACION: UPDATE sobre un registro eliminado (tombstone); no se recrea | DUPLICIDAD: el registro ya existe en destino (versión 2) |
| `extras` en MySQL | sin cambio: 20 USD, versión 3, eliminado 1 | sin cambio: 15 USD, versión 2, eliminado 0 |
| `eventos_aplicados` de MySQL | no está | no está |
| Log | id 81, `ADVERTENCIA` `CONFLICTO` | id 82, `ADVERTENCIA` `CONFLICTO` |

- El `LOTE` de la corrida (id 83): "Envío: 0 aplicados, 2 conflictos, 0 con error".
- Segunda corrida: no toma ninguno de los dos ni escribe log (el último
  `id_log` siguió en 83).
- Anti-eco: la bitácora de MySQL quedó en 5 antes y después.
- Queda a propósito una diferencia en el servicio 41: en Oracle 620 HNL,
  versión 4, eliminado `S`; en MySQL versión 3. Gana la eliminación, así que no
  se corrige (ver la regla de reconciliación en "Pendiente").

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

**6.8 Orden por registro en el envío.** Dos UPDATE del mismo registro en
transacciones distintas: el primero falla a propósito y el segundo no debe
aplicarse antes que él.

```sql
-- como RUTASUR: servicio de prueba (124 HNL = 5 USD); como REPLICADOR: procesar_envio
INSERT INTO servicio_renta (descripcion, costo_diario, requiere_autorizacion, tipo_servicio)
VALUES ('Prueba orden 6.8', 124, 'N', 'EQUIPO');
COMMIT;

-- como RUTASUR: UPDATE 1, evento falso ("abc" no es un número: falla al transformar)
SET SERVEROUTPUT ON
DECLARE
  v_id VARCHAR2(30);
BEGIN
  SELECT TO_CHAR(id_servicio) INTO v_id FROM servicio_renta
   WHERE descripcion = 'Prueba orden 6.8';
  INSERT INTO bitacora_replicacion
    (id_transaccion, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas,
     datos_anteriores_json, datos_nuevos_json, version_anterior, version_nueva)
  VALUES
    ('prueba-orden', 'servicio_renta', v_id, 'UPDATE', '["costo_diario"]',
     '{"id_servicio":' || v_id || '}',
     '{"id_servicio":' || v_id || ',"costo_diario":"abc","version_registro":2,'
       || '"fecha_ultima_mod_utc":"2026-12-14T00:00:00.000000"}',
     1, 2);
  COMMIT;
END;
/
-- UPDATE 2, cambio real en otra transacción (372 HNL = 15 USD)
UPDATE servicio_renta SET costo_diario = 372 WHERE descripcion = 'Prueba orden 6.8';
COMMIT;
```

Después, como REPLICADOR, correr `procesar_envio` y entre corridas adelantar
los eventos en `ERROR` del servicio:

```sql
UPDATE rutasur.bitacora_replicacion
   SET proximo_intento = SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '1' SECOND
 WHERE tabla_afectada = 'servicio_renta'
   AND id_registro = (SELECT TO_CHAR(id_servicio) FROM rutasur.servicio_renta
                       WHERE descripcion = 'Prueba orden 6.8')
   AND estado_replicacion = 'ERROR';
COMMIT;
```

Atajo para no hacer tres corridas más: antes de la corrida 3, dejar el evento
falso en 4 intentos (el siguiente fallo lo manda a la DLQ) y adelantar.

```sql
UPDATE rutasur.bitacora_replicacion SET intentos_replicacion = 4
 WHERE id_transaccion = 'prueba-orden' AND estado_replicacion = 'ERROR';
COMMIT;
```

Resultado del 2026-12-14 (servicio 81):

| Corrida | UPDATE 1 (falso, orden 42) | UPDATE 2 (real, orden 43) | `extras` 81 en MySQL |
|---|---|---|---|
| Antes (envío del INSERT) | — | — | 5 USD, versión 1 |
| 1 | `ERROR` 1: ORA-20110 (`abc` no convierte) | `ERROR` **0 intentos**: "Espera a un evento anterior del mismo registro" | sin cambio |
| 2 | `ERROR` 2 | sigue en 0 intentos, esperando | sin cambio |
| 3 (con el atajo) | `DLQ` 5 | `APLICADO` en la misma corrida | 15 USD, versión 2 |
| 4 | no se toca | no se toca | sin cambio |

- `eventos_aplicados` de MySQL tiene el INSERT y el UPDATE real; el falso no.
- Log: un `REINTENTO` por cada fallo (5 y 15 s), un `DLQ` y un `LOTE` por
  corrida. La espera del UPDATE 2 no escribe log ni cuenta como error.
- Anti-eco: la bitácora de MySQL quedó en 5 antes y después de cada corrida.

**Reprocesar algo que quedó en la DLQ** (cuando ya se corrigió la causa; desde
el dashboard se hace con los procedimientos del paso 8):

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

## Paso 8 — Reprocesar la DLQ desde el dashboard (`13_dashboard_*.sql`)

**Qué hace:** dos procedimientos para el botón "Reprocesar" del dashboard.
Solo devuelven a `PENDIENTE` un evento que esté en `DLQ` (intentos en 0, sin
`proximo_intento` ni `mensaje_error`) y lo dejan en `log_replicacion`
(`tipo = 'DLQ'`, `job = 'DASHBOARD'`). El usuario `DASHBOARD` no tiene `UPDATE`
sobre las bitácoras: solo `EXECUTE` sobre estos dos procedimientos y `SELECT`
sobre `bitacora_replicacion`, `eventos_aplicados`, `parametros_replicacion`,
`log_replicacion` y `mapeo_replicacion` (los da `13_dashboard_rutasur.sql`).

| Procedimiento | Se instala como | Bitácora que toca |
|---|---|---|
| `rutasur.prc_reprocesar_dlq` | RUTASUR (`13_dashboard_rutasur.sql`) | Oracle (eventos de envío) |
| `replicador.prc_reprocesar_dlq_mysql` | REPLICADOR (`13_dashboard_replicador.sql`) | MySQL (eventos de recepción), por el link. Confirma primero en MySQL y después escribe el log en Oracle |

Requiere que exista el usuario `DASHBOARD` (se crea en `01_usuarios.sql`).

```sql
-- sesión de RUTASUR
@/tmp/13_dashboard_rutasur.sql
-- sesión de REPLICADOR
@/tmp/13_dashboard_replicador.sql
```

**Prueba** (como `DASHBOARD`): con un id que no existe, los dos rechazan sin
tocar nada.

```sql
-- esperado: ORA-20201: El evento no existe o no está en la DLQ
EXEC rutasur.prc_reprocesar_dlq('no-existe')
-- esperado: ORA-20201
EXEC replicador.prc_reprocesar_dlq_mysql('no-existe')
```

Con un evento que sí está en la DLQ, queda en `PENDIENTE` y la siguiente
corrida lo vuelve a intentar.

**Deshacer:**

```sql
-- como RUTASUR
DROP PROCEDURE prc_reprocesar_dlq;
-- como REPLICADOR
DROP PROCEDURE prc_reprocesar_dlq_mysql;
```

---

## Si algo falla

| Síntoma | Qué revisar |
|---|---|
| `ORA-01031` / `ORA-00942` en el package | Paso 1 (permisos) o falta el `GRANT EXECUTE` del paso 2 |
| `PLS-00201: rutasur.pkg_transformacion` | Paso 2 no hecho o el package de Tiffany tiene errores |
| Error con un bind de fecha hacia MySQL | En `11_pkg_replicacion.sql` poner `c_ts_como_fecha := TRUE` y volver a correrlo |
| `ORA-28500` / `ORA-02063` | MySQL apagado o link caído: el evento se reintenta solo |
| `ORA-01438` en la recepción | Id de MySQL más grande que la columna de Oracle (ej. `centro_id` > 9999): reiniciar el `AUTO_INCREMENT` en MySQL; el evento termina en DLQ |
| "Recepción detenida: ORA-02070" en `log_replicacion` | Falta `HS_KEEP_REMOTE_COLUMN_SIZE = ALL` en `initFLOTAMAX.ora` o el `11` es una versión vieja (ver Paso 0) |
| Eventos en `EN_PROCESO` que no avanzan | Se liberan solos a los 5 min (reserva vencida) |
| Bloqueos raros con el link | Sesiones viejas de `dg4odbc`: cerrarlas como usuario oracle |
| `ORA-12514` al conectar | Revisar con `lsnrctl status` que `freepdb1` aparezca `READY`; si no, `ALTER SYSTEM REGISTER;` como sysdba. Último recurso (con la configuración actual no debería hacer falta): `ALTER SYSTEM SET LOCAL_LISTENER='(ADDRESS=(PROTOCOL=IPC)(KEY=EXTPROC1521))' SCOPE=MEMORY;` y de nuevo `ALTER SYSTEM REGISTER;` |

## Pendiente (depende del equipo)

- **Tiffany:** declarar `cargar_parametros` en la especificación y llamarlo
  en un bloque de inicialización del package.
- **Equipo:** carga inicial (que cada base tenga los registros de la otra),
  reconciliación y la tabla/política final de conflictos
  (`registrar_conflicto` en `pkg_replicacion` es el punto donde se conecta).
  Regla acordada para la reconciliación: un registro eliminado en las dos bases
  cuenta como equivalente, aunque el resto de las columnas difiera (caso del
  servicio 41 en la 6.5). Un registro eliminado en una base que no existe en
  la otra también cuenta como equivalente (servicio 43, 6.7 B).
- **Jorge:** caso 1 de la prueba 6.5 (conflicto concurrente).
- **Facturas:** por ahora se convierten subtotal e ISV, y el total se recalcula
  como su suma en destino. Si se requiere que el subtotal también se recalcule
  desde las líneas, se agrega después.
