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
scp -i <tu-llave.pem> oracle/07_*.sql oracle/09_*.sql oracle/1*.sql oracle/pruebas/*.sql azureuser@<IP-de-la-VM>:/tmp/
```

| Paso | Archivo | Usuario | Qué deja hecho |
|---|---|---|---|
| 0 | (solo verificación) | REPLICADOR | Se confirma cómo entrega el gateway la bitácora de MySQL |
| 1 | `07_permisos_replicador.sql` | RUTASUR | REPLICADOR puede leer/insertar/actualizar las 10 tablas |
| 2 | package de Tiffany | RUTASUR | `PKG_TRANSFORMACION` instalado y con permiso para REPLICADOR |
| 3 | `09_triggers_bitacora.sql` | RUTASUR | Cada cambio en Oracle queda en la bitácora |
| 4 | `10_control_replicacion.sql` | RUTASUR | Mapeo de columnas, tabla de logs y purga diaria |
| 4b | `14_conflictos.sql` | RUTASUR | Tabla de conflictos (antes del 11) |
| 5 | `11_pkg_replicacion.sql` | REPLICADOR | El motor que envía y recibe |
| 6 | Pruebas a mano | REPLICADOR / RUTASUR | Se confirma que todo funciona antes de automatizar |
| 7 | `12_jobs_replicacion.sql` | REPLICADOR | 4 jobs cada 30 s (se crean apagados) |
| 8 | `13_dashboard_rutasur.sql` y `13_dashboard_replicador.sql` | RUTASUR y REPLICADOR | El dashboard puede reprocesar la DLQ sin tener `UPDATE` |
| 9 | `15_acciones_operador.sql` | RUTASUR | El dashboard pide acciones en una tabla y un job las procesa (antes del 11) |
| 10 | `16_reconciliacion.sql` | RUTASUR | Tablas de resultados de la reconciliación (antes del 11) |
| 11 | `17a_*.sql` y `17b_*.sql` | REPLICADOR y RUTASUR | Carga inicial del lado Oracle |
| 12 | `18_jobs_reconciliacion_acciones.sql` | REPLICADOR | Jobs de reconciliación (10 min) y de acciones (30 s), apagados |
| 13 | `19a`, `19b`, `19c` | RUTASUR, REPLICADOR, RUTASUR | Vista del estado de los jobs para el dashboard |
| 14 | `pruebas/F0` a `F8` | varios | Pruebas de las políticas, la transacción como unidad, las acciones, la reconciliación y la carga inicial |
| 15 | `20_procedimientos_negocio.sql` | RUTASUR | Los 4 procedimientos de negocio, con sus reglas |
| 16 | `21_reglas_negocio.sql` | RUTASUR | Triggers de reglas de negocio, también para lo que llega de MySQL |

**Orden real de instalación:** 07, package de Tiffany, 09, 10, 14, 15, 16, 11,
12, 13, 17a, 17b, 18, 19a, 19b, 19c, 20, 21. El 11 va después del 14, 15 y 16 porque
usa sus tablas.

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

## Paso 4b — Tabla de conflictos (`14_conflictos.sql`)

**Qué hace:** crea `conflictos_replicacion`. Cada conflicto queda con las dos
versiones del registro (`version_origen`: JSON del evento; `version_destino`:
fila del destino antes de resolver), el tipo, la regla aplicada, el
resultado y el estado (`PENDIENTE` o `RESUELTO`). Lo llena
`pkg_replicacion`; el dashboard solo lo lee.

**Orden:** va **antes** del 11. El package escribe en esta tabla y no compila
si no existe.

```sql
-- sesión de RUTASUR
@/tmp/14_conflictos.sql
```

**Prueba:** el último `SELECT` devuelve `CONFLICTOS_REPLICACION`.

**Deshacer:** `DROP TABLE conflictos_replicacion PURGE;` (antes, reinstalar un
11 que no la use).

---

## Paso 5 — Motor de replicación (`11_pkg_replicacion.sql`)

**Qué hace `PKG_REPLICACION`:**

1. Lee tasa, offset y máximo de intentos de `parametros_replicacion`.
2. **Envío:** toma transacciones `PENDIENTE` de la bitácora de Oracle (la más
   antigua primero), las reserva con `FOR UPDATE SKIP LOCKED` y las aplica en MySQL.
3. **Recepción:** lee la bitácora de MySQL por el link, reserva cada evento con
   un `UPDATE` condicionado al estado leído y lo aplica en Oracle.
4. Por cada evento: revisa `eventos_aplicados` (idempotencia), lee versión,
   `eliminado` y `fecha_ultima_mod_utc` del destino, decide si hay conflicto,
   transforma **solo las columnas modificadas** y ejecuta el `INSERT`/`UPDATE`
   con binds.
5. Confirma primero en el destino y después marca el evento en el origen
   (commits separados: el gateway no deja modificar las dos bases en una misma
   transacción).
6. **Orden:** dentro de una transacción, por `secuencia`; entre transacciones,
   por registro. Un evento espera si hay un evento anterior del mismo registro
   (tabla + `id_registro`) en `PENDIENTE`, `ERROR` o `EN_PROCESO`. Esperar no
   suma intentos. Un evento en `DLQ` no bloquea.
7. **Transacción como unidad** (los dos sentidos): todos los eventos de una
   transacción se aplican en el destino y se confirman con **un solo COMMIT**,
   o no se aplica ninguno. Si un evento falla, se deshace todo lo de esa
   transacción en el destino. El evento que falló suma un intento y los
   demás esperan con él, sin sumar. En el quinto fallo, la transacción
   entera va a la DLQ.

| Situación | Resultado |
|---|---|
| Aplicado bien | `APLICADO` + fila en `eventos_aplicados` |
| Evento ya aplicado antes | `APLICADO` (no se repite) |
| INSERT de algo que ya existe con otra versión | `CONFLICTO` DUPLICIDAD (`PENDIENTE_MANUAL`) |
| INSERT de carga inicial (`id_transaccion` `ci-...`) de algo que ya existe | `APLICADO` ("Carga inicial: el registro ya existía") |
| Valor que no se puede transformar (dominio) | `CONFLICTO` DOMINIO (`PENDIENTE_MANUAL`), sin reintentos |
| El destino rechaza el cambio por una regla de negocio (`SIGNAL` en MySQL, -20200 a -20299 en Oracle) | `CONFLICTO` REGLA_NEGOCIO (`RECHAZADO`), sin reintentos |
| UPDATE sobre registro eliminado | `CONFLICTO` ELIMINACION (no se recrea) |
| DELETE | borrado lógico (`eliminado`) |
| Cambio concurrente | según la política de la tabla (abajo) |
| MySQL no responde (ORA-28500, ORA-02063, ORA-03113…) | se libera la reserva **sin sumar intento**; log `CONEXION` "Envío detenido…" / "Recepción detenida…"; la siguiente corrida reintenta |
| Otro error (registro aún no existe…) | `ERROR`, reintento en 5, 15, 45, 135 s |
| Quinto fallo | `DLQ` (con toda su transacción) |
| Evento anterior del mismo registro sin aplicar | espera sin sumar intento |

**Política de conflictos por tabla** (enunciado, "Resolución de conflictos"):

| Tablas | Política | Qué pasa |
|---|---|---|
| `sucursal`, `modelo_vehiculo`, `servicio_renta` | Gana Oracle | Envío: se aplica la fila completa en MySQL. Recepción: el cambio de MySQL se rechaza y queda en `conflictos_replicacion` (`RECHAZADO`, `RESUELTO`) |
| `vehiculo`, `ubicacion_vehiculo` | Último en escribir gana | Gana la `fecha_ultima_mod_utc` más reciente; empate gana Oracle. En `vehiculo` el kilometraje queda en el **mayor** de los dos, gane quien gane |
| `cliente_renta` | Fusión por columna | Cada columna modificada se aplica si en destino sigue igual al "antes" del evento; si cambió en destino, gana el más reciente. Versión = la mayor |
| `contrato_renta` | Gana el confirmado primero | El cambio más antiguo gana; el otro queda `CONFLICTO` `PENDIENTE_MANUAL` para resolver desde el dashboard. Lo mismo con dos reservas del mismo vehículo en fechas que se cruzan (`DOBLE_RESERVA`) |
| `factura`, `detalle_factura`, `traslado_vehiculo` | Solo inserción | UPDATE o DELETE recibido: `CONFLICTO` `SOLO_INSERCION`, rechazado (salvo que sea de la misma transacción que insertó el registro) |
| `contrato_renta` (además) | Contrato cerrado | Cambio recibido sobre un contrato `FINALIZADO` o `CANCELADO` en destino: `CONFLICTO` `ESTADO_CERRADO`, rechazado |

- Todo conflicto queda en `conflictos_replicacion` (paso 4b) y en
  `log_replicacion` (`ADVERTENCIA` / `CONFLICTO`).
- Las fechas se comparan **al segundo**. El gateway entrega
  `DATETIME(6)` de MySQL como `DATE`, sin fracciones: el motor la lee en una
  variable `DATE` (leerla en `TIMESTAMP` da **ORA-28528**). Las dos están en
  UTC; depende de que los relojes de las dos VMs estén sincronizados.
- Misma versión en origen y destino no siempre es el mismo cambio: solo con
  la misma versión **y** la misma fecha se da por ya aplicado.

**Orden de instalación:** 14 (paso 4b), 15 y 16 (pasos 9 y 10) van antes
del 11: el package usa sus tablas y no compila sin ellas.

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

**6.5 Conflictos** (política en el paso 5). El motor revisa el conflicto antes
de transformar. Un evento en `CONFLICTO` no toca la fila de destino, no se
registra en `eventos_aplicados` y es un estado final: no se reintenta ni
bloquea a los siguientes. En `rutasur.log_replicacion` queda una fila
`ADVERTENCIA` / `CONFLICTO`.

- **Caso 1, concurrente:** el mismo registro cambia en las dos bases antes de
  correr los procesos. Gana el cambio más reciente. Se usa la sucursal /
  centro 14 (de la 6.4).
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

**Caso 1, concurrente.** Primero cambia Oracle (T1) y al menos un minuto
después MySQL (T2). Debe ganar MySQL, y las dos bases deben quedar con su
cambio.

```sql
-- como RUTASUR (T1)
UPDATE sucursal SET nombre_sucursal = 'Prueba concurrente Oracle' WHERE id_sucursal = 14;
COMMIT;
-- en MySQL, con el usuario de la aplicación (no repl_mysql), un minuto después (T2)
UPDATE centros_operacion SET capacidad_maxima = 20 WHERE centro_id = 14;
-- como REPLICADOR
EXEC pkg_replicacion.procesar_envio('MANUAL')
EXEC pkg_replicacion.procesar_recepcion('MANUAL')
```

Resultado del 2026-12-15 (fechas en UTC):

| Momento | Oracle (`sucursal` 14) | MySQL (`centros_operacion` 14) |
|---|---|---|
| Antes | Prueba recepcion 6.4b, 12, versión 1 | igual |
| Después de los dos cambios | Prueba concurrente Oracle, 12, versión 2, 17:58:14 (T1) | Prueba recepcion 6.4b, 20, versión 2, 18:05:09 (T2) |
| Envío (orden 81 de Oracle) | `CONFLICTO`: "CONCURRENTE resuelto: gana destino (origen 17:58:14, destino 18:05:09)" | sin cambio |
| Recepción (orden 12 de MySQL) | `APLICADO`: "CONCURRENTE resuelto: gana origen (origen 18:05:09, destino 17:58:14)" | — |
| Final | Prueba recepcion 6.4b, 20, versión 2, 18:05:09.213503 | Prueba recepcion 6.4b, 20, versión 2, 18:05:09 |

- Las dos versiones estaban en 2: el motor lo detectó como concurrente porque
  las fechas eran distintas.
- La recepción aplicó la fila completa de MySQL: el nombre volvió a "Prueba
  recepcion 6.4b" en Oracle. Con solo las columnas modificadas, Oracle se
  habría quedado con el nombre que perdió.
- Log: dos `ADVERTENCIA` `CONFLICTO` (id 102 en el envío y 105 en la
  recepción) y sus `LOTE` (103: "Envío: 0 aplicados, 1 conflictos"; 106:
  "Recepción: 1 aplicados, …").
- El evento de MySQL está en `eventos_aplicados` de Oracle. El de Oracle no
  está en el de MySQL.
- Anti-eco: la bitácora de MySQL quedó en 6 y la de Oracle en 12, antes y
  después.
- Segunda corrida: las dos filas no cambian.
- `DESC "centros_operacion"@flotamax` muestra `fecha_ultima_mod_utc` como
  `DATE`: por eso la comparación se hace al segundo.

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

> **Nota (desde la 6.9):** el evento falso con `"abc"` ya no se reintenta: un
> valor que no se puede transformar ahora es conflicto `DOMINIO` y queda en
> `CONFLICTO` en la primera corrida, sin intentos. La tabla de abajo es del
> 2026-12-14, antes de ese cambio. Para repetir la prueba de orden y DLQ hay
> que usar otro error, por ejemplo un `UPDATE` a un registro que no existe
> (ORA-20103):
> `datos_nuevos_json` = `'{"id_servicio":99999,"costo_diario":124,...}'` con
> `id_registro` `'99999'`.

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

**6.9 Conflicto de dominio** (E6). Un evento falso con un costo que no se
puede convertir y, después, un cambio real del mismo servicio. El falso
queda en `CONFLICTO` DOMINIO y el real se aplica en la misma corrida.

```sql
-- como RUTASUR (servicio 81 de la 6.8: 372 HNL, versión 2)
DECLARE
  v_fecha VARCHAR2(30) := TO_CHAR(SYS_EXTRACT_UTC(SYSTIMESTAMP), 'YYYY-MM-DD"T"HH24:MI:SS.FF6');
BEGIN
  INSERT INTO bitacora_replicacion
    (id_transaccion, tabla_afectada, id_registro, tipo_operacion, columnas_modificadas,
     datos_anteriores_json, datos_nuevos_json, version_anterior, version_nueva)
  VALUES
    ('prueba-dominio', 'servicio_renta', '81', 'UPDATE', '["costo_diario"]',
     '{"id_servicio":81}',
     '{"id_servicio":81,"costo_diario":"abc","version_registro":3,"fecha_ultima_mod_utc":"'
       || v_fecha || '"}',
     2, 3);
  COMMIT;
END;
/
-- cambio real en otra transacción: 496 HNL = 20 USD
UPDATE servicio_renta SET costo_diario = 496 WHERE id_servicio = 81;
COMMIT;
-- como REPLICADOR
EXEC pkg_replicacion.procesar_envio('MANUAL')
```

Resultado del 2026-12-15 (log en `/tmp/paso_6_9.log` de la VM):

| Qué | Resultado |
|---|---|
| Evento falso (orden 82) | `CONFLICTO` "DOMINIO: No se pudo transformar extras.costo_diario valor [abc]: ORA-06502…" (los 2 intentos son de corridas anteriores al arreglo de ORA-28528) |
| Cambio real (orden 83) | `APLICADO` en la misma corrida |
| `extras` 81 en MySQL | 20 USD, versión 3 |
| `conflictos_replicacion` | fila 1: `ORA_A_MYSQL`, `extras`, 81, `DOMINIO`, `PENDIENTE_MANUAL`, `PENDIENTE`; origen = JSON del falso; destino = la fila de MySQL antes (15 USD, versión 2) |
| `log_replicacion` | 113 `CONFLICTO`, 114 `LOTE` "Envío: 1 aplicados, 1 conflictos, 0 con error" |
| Segunda corrida | no hace nada (el falso no se vuelve a tomar) |

- El falso no bloquea al real: un evento en `CONFLICTO` ya terminó, no es un
  "evento anterior sin aplicar".
- Si la lectura de la fecha de MySQL da **ORA-28528**, el 11 instalado es
  anterior al arreglo (la fecha se tiene que leer como `DATE`).

**Reprocesar algo que quedó en la DLQ** (cuando ya se corrigió la causa).
Desde el dashboard se pide con `acciones_operador` (paso 9). A mano, toda la
transacción:

```sql
UPDATE rutasur.bitacora_replicacion
   SET estado_replicacion = 'PENDIENTE', intentos_replicacion = 0,
       proximo_intento = NULL, mensaje_error = NULL
 WHERE id_transaccion = (SELECT id_transaccion FROM rutasur.bitacora_replicacion
                          WHERE id_evento = '<id>')
   AND estado_replicacion = 'DLQ';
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

> **Reemplazado por el paso 9** (`acciones_operador`). Los dos procedimientos
> devuelven a `PENDIENTE` un solo evento. Con la transacción como unidad eso
> no alcanza: si la transacción tiene más eventos en la DLQ, no avanza.
> Quedan instalados mientras la interfaz los use; después se quitan con el
> "Deshacer" de este paso y `REVOKE EXECUTE ... FROM dashboard`.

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

## Paso 9 — Acciones del dashboard (`15_acciones_operador.sql`)

**Qué hace:** la interfaz no cambia datos de replicación. Inserta una fila en
`acciones_operador` y `JOB_ACCIONES` la procesa en el siguiente ciclo (30 s).

| `tipo_accion` | Datos | Qué hace el motor |
|---|---|---|
| `REPROCESAR_DLQ` | `id_evento` (de cualquiera de las dos bitácoras) | devuelve a `PENDIENTE` toda la transacción del evento |
| `RESOLVER_CONFLICTO` | `id_conflicto` + `resolucion` `ORIGEN`, `DESTINO` o `EDITADA` (`datos_json` con nombres de Oracle) | aplica la versión elegida en las dos bases con versión = mayor + 1 y marca el conflicto `RESUELTO` |
| `RECONCILIAR` | — | reconciliación a pedido (paso 10) |

- `DASHBOARD` solo tiene `INSERT` y `SELECT` en la tabla: no puede cambiar
  ni borrar acciones. Un trigger fuerza `estado = 'PENDIENTE'`, la fecha y
  `usuario_bd`.
- Cada acción termina en `HECHA` o `ERROR`, con el texto en `resultado` y un
  log `ACCION`.
- También agrega a `conflictos_replicacion` las columnas `resolucion`,
  `resuelto_por`, `fecha_resolucion_utc` e `id_accion`, y los tipos de log
  `RECONCILIACION` y `ACCION`.

```sql
-- sesión de RUTASUR (después del 14, antes del 11)
@/tmp/15_acciones_operador.sql
```

**Prueba:** `pruebas/F5` (como DASHBOARD) y `F6` (como REPLICADOR), paso 14.

**Deshacer** (como RUTASUR, después de reinstalar un 11 que no la use):

```sql
DROP TABLE acciones_operador PURGE;
DROP INDEX ix_conflictos_evento;
ALTER TABLE conflictos_replicacion DROP CONSTRAINT ck_conflictos_resolucion;
ALTER TABLE conflictos_replicacion DROP (resolucion, resuelto_por, fecha_resolucion_utc, id_accion);
REVOKE SELECT, UPDATE ON conflictos_replicacion FROM replicador;
DELETE FROM log_replicacion WHERE tipo IN ('RECONCILIACION', 'ACCION');
ALTER TABLE log_replicacion DROP CONSTRAINT ck_log_tipo;
ALTER TABLE log_replicacion ADD CONSTRAINT ck_log_tipo CHECK (tipo IN
  ('LOTE','CONEXION','TRANSFORMACION','CONFLICTO','REINTENTO','DLQ','ERROR'));
COMMIT;
```

---

## Paso 10 — Reconciliación (`16_reconciliacion.sql`)

**Qué hace:** crea las tres tablas de resultados. La lógica está en
`pkg_replicacion.reconciliar`:

1. Lee las 10 tablas de las dos bases (MySQL por el link).
2. Compara por id: `SOLO_ORACLE` / `SOLO_MYSQL`.
3. Compara columna a columna, con la misma conversión del motor (HNL↔USD,
   UTC↔local, S/N↔0/1…) y tolerancia de 0.01 en montos. No compara la PK,
   `version_registro` ni `fecha_ultima_mod_utc`.
4. Equivalencias: eliminado en las dos = igual; eliminado en una y ausente en
   la otra = igual.
5. Un registro con eventos en camino (`PENDIENTE`, `EN_PROCESO`, `ERROR`)
   en cualquiera de las dos bitácoras no cuenta (`en_camino`).
6. Una diferencia de un registro con conflicto `PENDIENTE`, o con un evento
   en la DLQ, queda **justificada** (`justificada = 'S'` y el motivo).

| Tabla | Contenido |
|---|---|
| `reconciliacion_replicacion` | una fila por corrida: origen (`JOB`, `OPERADOR`, `MANUAL`), estado (`OK`, `CON_DIFERENCIAS`, `ERROR`), totales |
| `reconciliacion_tabla` | totales por tabla |
| `reconciliacion_detalle` | cada diferencia: tabla, id, tipo, columna, valor en cada base, justificada, motivo |

Se corre cada 10 minutos (`JOB_RECONCILIACION`, paso 12), a pedido desde el
dashboard (`RECONCILIAR`) o a mano: `EXEC pkg_replicacion.reconciliar`.

```sql
-- sesión de RUTASUR (antes del 11)
@/tmp/16_reconciliacion.sql
```

**Prueba:** `pruebas/F7`, paso 14.

**Deshacer** (como RUTASUR):

```sql
DROP TABLE reconciliacion_detalle PURGE;
DROP TABLE reconciliacion_tabla PURGE;
DROP TABLE reconciliacion_replicacion PURGE;
```

---

## Paso 11 — Carga inicial (`17a_carga_inicial_replicador.sql`, `17b_carga_inicial_rutasur.sql`)

**Qué hace:** por cada fila viva de Oracle que no existe en MySQL genera un
evento `INSERT` en la bitácora, con el mismo formato que los triggers y en
orden de dependencias. Después el envío normal las lleva.

- `replicador.fn_ids_mysql(tabla)` (17a): ids que ya existen en MySQL.
- `rutasur.prc_carga_inicial(tabla, solo_contar)` (17b): por defecto solo
  cuenta. Con `'N'` escribe. Cada fila es su propia transacción
  `ci-<32 hex>`.
- No repite registros que ya tienen un evento sin terminar: se puede correr
  varias veces.
- Si al llegar el registro ya existe en el destino, el motor lo da por
  aplicado (sin `DUPLICIDAD`).
- Lo de MySQL hacia Oracle se genera del lado de MySQL, en su bitácora, con
  el mismo formato.

```sql
-- sesión de REPLICADOR
@/tmp/17a_carga_inicial_replicador.sql
-- sesión de RUTASUR
@/tmp/17b_carga_inicial_rutasur.sql
```

**Prueba:** `pruebas/F8`, paso 14.

**Deshacer:**

```sql
-- como RUTASUR
DROP PROCEDURE prc_carga_inicial;
-- eventos generados que todavía no salieron (opcional)
DELETE FROM bitacora_replicacion WHERE id_transaccion LIKE 'ci-%' AND estado_replicacion = 'PENDIENTE';
COMMIT;
-- como REPLICADOR
DROP FUNCTION fn_ids_mysql;
```

---

## Paso 12 — Jobs de reconciliación y acciones (`18_jobs_reconciliacion_acciones.sql`)

**Qué hace:** `JOB_RECONCILIACION` (cada 10 min) y `JOB_ACCIONES` (cada
30 s), **apagados**, como los del paso 7.

```sql
-- sesión de REPLICADOR
@/tmp/18_jobs_reconciliacion_acciones.sql
EXEC DBMS_SCHEDULER.ENABLE('JOB_RECONCILIACION, JOB_ACCIONES')
```

**Prueba:** insertar una acción `RECONCILIAR` como DASHBOARD y, en menos de
30 s, verla `HECHA`. A los 10 min debe aparecer una corrida con origen `JOB`
en `reconciliacion_replicacion`.

**Apagar / deshacer:**

```sql
EXEC DBMS_SCHEDULER.DISABLE('JOB_RECONCILIACION, JOB_ACCIONES', force => TRUE)
EXEC DBMS_SCHEDULER.DROP_JOB('JOB_RECONCILIACION, JOB_ACCIONES', force => TRUE)
```

---

## Paso 13 — Estado de los jobs para el dashboard (`19a`, `19b`, `19c`)

**Qué hace:** la vista `rutasur.v_estado_jobs` muestra los jobs de los dos
dueños (dueño, nombre, encendido, estado, última y próxima corrida, corridas
y fallos). Oracle solo deja ver un job a su dueño, así que cada dueño tiene
una función `fn_estado_jobs` que lee sus propios jobs; la vista las une y
`DASHBOARD` solo recibe `SELECT` sobre ella.

```sql
-- sesión de RUTASUR (tipos t_estado_job / t_estado_jobs)
@/tmp/19a_vista_jobs_tipos.sql
-- sesión de REPLICADOR (sus jobs)
@/tmp/19b_vista_jobs_replicador.sql
-- sesión de RUTASUR (JOB_PURGA y la vista)
@/tmp/19c_vista_jobs_rutasur.sql
```

**Prueba:** el último `SELECT` del 19c muestra `JOB_PURGA` como `RUTASUR` y
los demás como `REPLICADOR`.

**Deshacer:** como RUTASUR `DROP VIEW v_estado_jobs; DROP FUNCTION
fn_estado_jobs;`, como REPLICADOR `DROP FUNCTION fn_estado_jobs;`, y otra vez
como RUTASUR `DROP TYPE t_estado_jobs; DROP TYPE t_estado_job;`.

---

## Paso 14 — Pruebas de políticas, acciones, reconciliación y carga inicial (`pruebas/F0` a `F8`, jobs apagados)

Registros de prueba con ids `99xx`, para no chocar con nada. Todo queda en
`/tmp/pruebas_politicas.log`.

| Script | Como | Qué prueba | Esperado |
|---|---|---|---|
| F0 | RUTASUR | crea sucursal, modelo, vehículo, cliente, 2 contratos y una factura en una transacción | 7 eventos `PENDIENTE` |
| F0b | REPLICADOR | envío | los 7 `APLICADO` (una transacción, un COMMIT) |
| F1 | REPLICADOR | simula cambios de MySQL por el link (sin evento) | — |
| F2 | RUTASUR | cambios del lado de Oracle (T1–T8) | — |
| F3 | REPLICADOR | envío | ver tabla |
| F4 | REPLICADOR | T8 llega a la DLQ | los dos eventos de T8 en `DLQ`; MySQL sin cambio |
| F5 | DASHBOARD | pide REPROCESAR_DLQ, RESOLVER_CONFLICTO (T4) y RECONCILIAR; UPDATE/DELETE dan ORA-01031 | 3 acciones `PENDIENTE` |
| F6 | REPLICADOR | procesa las acciones y reenvía T8 | 3 `HECHA`; contrato 9907 igual en las dos bases; capacidad 25 en MySQL |
| F7 | REPLICADOR | reconciliación con una diferencia hecha a propósito | `CON_DIFERENCIAS`: modelo 9901 `capacidad_pasajeros`; 9911, 9913 y 9915 justificadas |
| F8 | RUTASUR | carga inicial (cuenta y `servicio_renta`) | eventos `ci-...`; la segunda vez no genera nada |

**F3 (una prueba por política):**

| Prueba | Tabla / política | Esperado |
|---|---|---|
| T1 | `sucursal`, gana Oracle | `APLICADO`; MySQL queda con el nombre de Oracle y capacidad 30 |
| T2 | `vehiculo`, último gana + km mayor | `CONFLICTO` gana destino (MySQL más reciente); MySQL `Rentado`, odómetro **60000** (el mayor) |
| T3 | `cliente_renta`, fusión | `APLICADO`: el nombre de Oracle entra; el correo de MySQL se queda (cambió en destino y MySQL es más reciente) |
| T4 | `contrato_renta`, gana el primero | `CONFLICTO` `PENDIENTE_MANUAL` |
| T5 | `factura`, solo inserción | `CONFLICTO` `SOLO_INSERCION` |
| T6 | contrato 9911 `FINALIZADO` | `CONFLICTO` `ESTADO_CERRADO` |
| T7 | contrato 9915 se cruza con el 9916 de MySQL | `CONFLICTO` `DOBLE_RESERVA`, destino = 9916 |
| T8 | transacción con un evento que falla | los dos `ERROR`: el real 0 intentos "Espera: falló el evento…", el falso 1 intento ORA-20103; MySQL sin cambio |

Log `LOTE`: "Envío: 2 aplicados, 5 conflictos, 1 transacciones con error".

Resultado del 2026-12-15:

| Prueba | Resultado |
|---|---|
| F0 + F0b | 7 eventos de una transacción (orden 84 a 90), los 7 `APLICADO` en una corrida |
| F3 | igual a la tabla de arriba; `LOTE` 126 "Envío: 2 aplicados, 5 conflictos, 1 transacciones con error"; conflictos 3 a 9 |
| F4 | evento 99 `DLQ` con 5 intentos; evento 98 `DLQ` con 0 "Transacción en la DLQ por el evento…"; MySQL sigue en capacidad 30 |
| F5 | 3 acciones; `UPDATE` y `DELETE` dan ORA-41900 (falta de privilegio) |
| F6 | acciones 1 y 2 `HECHA`; conflicto 6 `RESUELTO` por `lloyd`, contrato 9907 en versión 3 en las dos bases; T8 reenviado, capacidad 25 |
| F7 | corrida 4 `CON_DIFERENCIAS`: las 10 tablas, 8 diferencias de los registros 99xx (3 justificadas por conflictos pendientes); el resto son los registros que cada base tiene y la otra no, hasta la carga inicial |
| F8 | 69 eventos por generar; 6 de `servicio_renta`, la segunda vez 0 |

- La prueba con el evento 42 de la 6.8 (reprocesado desde la DLQ): con el
  motor nuevo quedó en `CONFLICTO` DOMINIO en la primera corrida, sin
  reintentos.
- **Caída de MySQL (E4):** durante la carga inicial se cortó la conexión con
  MySQL. Con `READTIMEOUT`/`WRITETIMEOUT` en `odbc.ini` (paso A2 del `04`), el
  driver cortó a los 20 s con "Lost connection to MySQL server" (2013). El
  motor lo registró como `CONEXION` (log 138), los eventos quedaron con 0
  intentos y la reserva vence sola a los 5 min. Sin esos parámetros la
  sesión se quedaba esperando en `HS message to agent` indefinidamente.
- **Carga inicial con los jobs encendidos:** 64 de 69 aplicados en unos 8
  minutos, aunque la conexión con MySQL se cortaba seguido. Los 4 traslados
  históricos los rechazó la regla 9 de MySQL (el vehículo ya no está en la
  sucursal de origen): primero llegaron a la DLQ; con el motor corregido
  quedaron como `REGLA_NEGOCIO` (conflictos 11 a 14). El contrato 9915 volvió a
  dar `DOBLE_RESERVA` (conflicto 10).
- **Carga inicial del lado de MySQL y reconciliación final (E9):** 153 eventos
  `ci-` de MySQL; 152 aplicados y 1 conflicto `REGLA_NEGOCIO` (contrato 9916,
  se cruza con el 9915). Tres textos más largos que la columna de Oracle
  fallaban con ORA-12899: el motor recortaba por letras y Oracle mide en bytes
  (una letra con tilde ocupa 2). Corregido en el 11: ahora recorta hasta que
  quepa en bytes y deja la advertencia ("Texto truncado de 200 a 147
  caracteres"). La reconciliación encontró después 2 diferencias del cliente
  9905, de un cambio hecho por el link sin pasar por la bitácora (prueba F1);
  se igualaron y la corrida 48 dio `OK`: 153 comparados, **0 diferencias**, 8
  justificadas por conflictos pendientes y 0 en camino.

---

## Paso 15 — Procedimientos de negocio (`20_procedimientos_negocio.sql`)

**Qué hace:** `activar_contrato`, `finalizar_contrato`, `trasladar_vehiculo` y
`facturar_contrato`, con la misma lógica que los de MySQL. Cada uno es una
transacción: valida, hace todos sus cambios y un solo COMMIT; si una regla no
se cumple, ROLLBACK y un error del -20200 al -20299 (el número es la regla del
enunciado: -20201 R1, -20208 R8, -20211 R11…). Los triggers del paso 3 dan a
todos sus eventos el mismo `id_transaccion`, así que el motor los aplica en
MySQL como una unidad. La llamada tiene que empezar sin transacción abierta
(si no, -20200).

```sql
-- sesión de RUTASUR
@/tmp/20_procedimientos_negocio.sql
-- prueba
@/tmp/F9_procedimientos_rutasur.sql
```

Resultado del 2026-12-15 (`pruebas/F9`):

| Llamada | Errores esperados | Resultado |
|---|---|---|
| `activar_contrato` | -20200 (transacción abierta), -20204 R4, -20201 R1 (mantenimiento y rentado) | Contrato 9931 `ACTIVO`, vehículo 9903 `RENTADO`; 2 eventos |
| `finalizar_contrato` | -20208 R8 (kilometraje que baja) | `FINALIZADO`, vehículo `DISPONIBLE` con 60 500 km en la sucursal 9901; 3 eventos |
| `trasladar_vehiculo` | -20209 R9 (mismo destino y vehículo en otra sucursal) | Traslado 41 de la 9901 a la 9921, 25 km; 3 eventos |
| `facturar_contrato` | -20211 R11 (no finalizado, ya facturado) | Factura 41: 3 líneas, subtotal 4770.00, ISV 670.50, total 5440.50 HNL; 4 eventos |

Cada llamada que funcionó dejó un solo `id_transaccion` con secuencia 1..n;
las que fallaron no dejaron eventos.
Con los jobs encendidos, los 15 eventos llegaron a MySQL como `APLICADO` en
menos de un minuto, sin correr nada a mano.

**Deshacer:** los `DROP PROCEDURE` del final del archivo. Los datos de la
prueba se quedan: facturas, detalle y traslados son solo inserción.

---

## Paso 16 — Reglas de negocio con triggers (`21_reglas_negocio.sql`)

**Qué hace:** 10 triggers `trg_reg_<tabla>` que validan las reglas del
enunciado en **todo** cambio, también en los que aplica REPLICADOR (lo que
llega de MySQL no pasa por los procedimientos del paso 15). Mismos códigos que
el 20 (-20201 es R1, -20205 R5…). Si un cambio replicado viola una regla, el
motor lo registra como conflicto `REGLA_NEGOCIO`, sin reintentos.

- R2 (doble reserva) y R10 (capacidad) consultan su propia tabla, y un trigger
  de fila no puede hacerlo (ORA-04091, tabla mutante). Esos dos son triggers
  compuestos: en cada fila anotan qué revisar y la consulta se hace al final de
  la sentencia.
- Un traslado anterior a la última ubicación del vehículo (histórico, por
  ejemplo de la carga inicial) solo valida los datos de la fila.
- R5 no cuenta las columnas técnicas (`version_registro`,
  `fecha_ultima_mod_utc`).
- Doble reserva: el motor decide quién gana y el trigger impide que el ganador
  entre en la base donde está el perdedor, hasta que el operador cancela al
  perdedor desde el dashboard. Ninguna base queda con dos reservas cruzadas.

```sql
-- pausar la replicación mientras se instala (como REPLICADOR)
EXEC DBMS_SCHEDULER.DISABLE('JOB_ENVIO_1, JOB_ENVIO_2, JOB_RECEPCION_1, JOB_RECEPCION_2');
-- sesión de RUTASUR
@/tmp/21_reglas_negocio.sql
@/tmp/F10_reglas_rutasur.sql
-- volver a encender (como REPLICADOR)
EXEC DBMS_SCHEDULER.ENABLE('JOB_ENVIO_1, JOB_ENVIO_2, JOB_RECEPCION_1, JOB_RECEPCION_2');
```

Resultado del 2026-12-15 (`pruebas/F10`): los 10 triggers `VALID`. Parte A:
cada regla rechazó su caso (R1, R2, R3 por contrato y por cliente, R4, R5, R7,
R8, R9 en tres variantes, R10 por ubicación y por sucursal, R11 y R12 en cuatro
tablas); el traslado histórico y el cambio técnico sobre un contrato cerrado
pasaron; la bitácora quedó en el mismo evento (183) que al empezar. Parte C:
los 4 procedimientos siguen funcionando (factura del 9907: 2480.00 + 372.00 =
2852.00 HNL), cada uno con un solo `id_transaccion`.

**Deshacer:** los `DROP TRIGGER` del final del archivo, o `ALTER TRIGGER ...
DISABLE` para apagarlos sin borrarlos.

---

## Si algo falla

| Síntoma | Qué revisar |
|---|---|
| `ORA-01031` / `ORA-00942` en el package | Paso 1 (permisos) o falta el `GRANT EXECUTE` del paso 2 |
| `PLS-00201: rutasur.pkg_transformacion` | Paso 2 no hecho o el package de Tiffany tiene errores |
| Error con un bind de fecha hacia MySQL | En `11_pkg_replicacion.sql` poner `c_ts_como_fecha := TRUE` y volver a correrlo |
| `ORA-28500` / `ORA-02063` | MySQL apagado o link caído: log `CONEXION`, el evento no suma intentos y se reintenta en la siguiente corrida |
| Una corrida se queda en `HS message to agent` | MySQL desapareció a media consulta. Revisar `READTIMEOUT`/`WRITETIMEOUT` en `/etc/odbc.ini` (paso A2 del `04`) y matar la sesión como sysdba |
| `ORA-28562` (truncamiento) al leer MySQL | Una columna `VARCHAR` grande llega como `LONG`: se lee aparte, una fila a la vez (ver `leer_json_remoto` y la reconciliación) |
| `ORA-01031` al crear tipos o vistas | RUTASUR necesita `CREATE TYPE` y `CREATE VIEW` (`01_usuarios.sql`) |
| `ORA-01438` en la recepción | Id de MySQL más grande que la columna de Oracle (ej. `centro_id` > 9999): reiniciar el `AUTO_INCREMENT` en MySQL; el evento termina en DLQ |
| "Recepción detenida: ORA-02070" en `log_replicacion` | Falta `HS_KEEP_REMOTE_COLUMN_SIZE = ALL` en `initFLOTAMAX.ora` o el `11` es una versión vieja (ver Paso 0) |
| Eventos en `EN_PROCESO` que no avanzan | Se liberan solos a los 5 min (reserva vencida) |
| Bloqueos raros con el link | Sesiones viejas de `dg4odbc`: cerrarlas como usuario oracle |
| `ORA-12514` al conectar | Revisar con `lsnrctl status` que `freepdb1` aparezca `READY`; si no, `ALTER SYSTEM REGISTER;` como sysdba. Último recurso (con la configuración actual no debería hacer falta): `ALTER SYSTEM SET LOCAL_LISTENER='(ADDRESS=(PROTOCOL=IPC)(KEY=EXTPROC1521))' SCOPE=MEMORY;` y de nuevo `ALTER SYSTEM REGISTER;` |

## Pendiente (depende del equipo)

- **Jorge:** prueba de un evento recibido que viole una regla (`pruebas/F10`, parte B2).
- **Tiffany:** la interfaz pide acciones insertando en
  `rutasur.acciones_operador` (paso 9). Lee `conflictos_replicacion` y las
  tablas de reconciliación (paso 10).
- Regla de la reconciliación (ya implementada, paso 10): eliminado en las dos
  bases = igual; eliminado en una y ausente en la otra = igual (servicio 41
  de la 6.5 y 43 de la 6.7 B); los registros con eventos en camino no cuentan.
- **Procedimientos del paso 8:** se quitan cuando la interfaz use
  `acciones_operador`.
- **Tasa de cambio:** `parametros_replicacion` usa 24.80 HNL por USD (ejemplo
  del enunciado); confirmar la del grupo.
- **Facturas:** hoy se convierten subtotal e ISV, y el total se recalcula como
  su suma en destino. El enunciado pide recalcular también subtotal e ISV a
  partir de las líneas convertidas (detalle de factura).
