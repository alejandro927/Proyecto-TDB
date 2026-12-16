# Oracle (RutaSur) — instalación y scripts

Motor orquestador del proyecto. Corre en una máquina virtual de Azure.

## Entorno

| Elemento | Valor |
|---|---|
| Nube | Microsoft Azure (Azure for Students), región West US 2 |
| Máquina | Standard_B2als_v2 (2 vCPU, 4 GB RAM), 4 GB de swap |
| Sistema operativo | Oracle Linux 8.10 (imagen oficial de Oracle) |
| Base de datos | Oracle AI Database 26ai Free 23.26.3 |
| CDB / PDB | `FREE` / `FREEPDB1` (las tablas viven en `FREEPDB1`) |
| ORACLE_HOME | `/opt/oracle/product/26ai/dbhomeFree` |
| Gateway | DG4ODBC (incluido en `ORACLE_HOME/bin`) |
| ODBC | unixODBC + MySQL Connector/ODBC 26.10 |

La IP pública, la llave SSH y las contraseñas **no** se guardan en el repositorio.

## Orden de ejecución de los scripts

| Script | Se ejecuta como | Qué hace |
|---|---|---|
| `01_usuarios.sql` | `SYSTEM` en `FREEPDB1` | Crea `RUTASUR` (dueño del esquema), `REPLICADOR` (replicación) y `DASHBOARD` (interfaz web) |
| `02_tablas.sql` | `RUTASUR` | Crea `catalogo_pais`, `parametros_replicacion` y las 10 tablas del enunciado |
| `03_datos_prueba.sql` | `RUTASUR` | Carga 195 países, 6 parámetros de replicación y los datos de prueba de las 10 tablas |
| `04_database_link.sql` | `REPLICADOR` | Documenta la configuración (ODBC, DG4ODBC, listener, tnsnames) y el database link `flotamax`; trae una prueba repetible de SELECT, INSERT, UPDATE y DELETE |
| `05_bitacora.sql` | `RUTASUR` | Crea `bitacora_replicacion` y `eventos_aplicados` (misma estructura que en MySQL) |
| `demo/06_job_prueba_link.sql` | `REPLICADOR` | Procedimiento y job de DBMS_SCHEDULER que escribe en MySQL por el link (evidencia del avance) |
| `demo/*.sql` | `REPLICADOR` | Scripts de la demo en vivo: `0_limpieza`, `1_insert`, `2_update`, `3_delete` sobre `centros_operacion` de MySQL |
| `07_permisos_replicador.sql` | `RUTASUR` | `SELECT, INSERT, UPDATE` de `REPLICADOR` sobre las 10 tablas (sin `DELETE`) y `SELECT` sobre `parametros_replicacion` |
| 08 (`PKG_TRANSFORMACION`) | `RUTASUR` | Package de transformación de Tiffany. **No está en esta carpeta**: viene de su rama `tiffanny` (`Paquete_transformacion/`). Se instala y se le da `EXECUTE` a `REPLICADOR` (paso 2 de la guía) |
| `09_triggers_bitacora.sql` | `RUTASUR` | `PKG_BITACORA` y 20 triggers (2 por tabla): versión, bitácora y anti-eco |
| `10_control_replicacion.sql` | `RUTASUR` | `mapeo_replicacion`, `log_replicacion`, `prc_purgar_bitacora` y `JOB_PURGA` |
| `14_conflictos.sql` | `RUTASUR` | `conflictos_replicacion`: cada conflicto con las dos versiones, la regla aplicada y el resultado (va antes del 11) |
| `15_acciones_operador.sql` | `RUTASUR` | `acciones_operador`: el dashboard pide reprocesar la DLQ, resolver un conflicto o reconciliar, y un job lo procesa (va antes del 11) |
| `16_reconciliacion.sql` | `RUTASUR` | Tablas de resultados de la reconciliación (va antes del 11) |
| `11_pkg_replicacion.sql` | `REPLICADOR` | `PKG_REPLICACION`: el motor de envío y recepción, la política de conflictos por tabla, la transacción como unidad, la reconciliación y las acciones del dashboard |
| `12_jobs_replicacion.sql` | `REPLICADOR` | 4 jobs de envío y recepción cada 30 s (se crean apagados) |
| `13_dashboard_rutasur.sql` | `RUTASUR` | `SELECT` de las tablas de control y `prc_reprocesar_dlq` (devuelve a `PENDIENTE` un evento de la DLQ de Oracle, envío) para `DASHBOARD` |
| `13_dashboard_replicador.sql` | `REPLICADOR` | `prc_reprocesar_dlq_mysql`: lo mismo para la DLQ de MySQL (recepción), por el link; `EXECUTE` para `DASHBOARD` |
| `17a_carga_inicial_replicador.sql` | `REPLICADOR` | `fn_ids_mysql`: ids que ya existen en MySQL |
| `17b_carga_inicial_rutasur.sql` | `RUTASUR` | `prc_carga_inicial`: un evento `INSERT` por cada fila de Oracle que falta en MySQL |
| `18_jobs_reconciliacion_acciones.sql` | `REPLICADOR` | `JOB_RECONCILIACION` (cada 10 min) y `JOB_ACCIONES` (cada 30 s), apagados |
| `19a`, `19b`, `19c` | `RUTASUR`, `REPLICADOR`, `RUTASUR` | Vista `v_estado_jobs` con los jobs de los dos dueños, de solo lectura para `DASHBOARD` |
| `20_procedimientos_negocio.sql` | `RUTASUR` | `activar_contrato`, `finalizar_contrato`, `trasladar_vehiculo` y `facturar_contrato`: cada uno es una transacción que valida las reglas de negocio |
| `21_reglas_negocio.sql` | `RUTASUR` | Triggers que validan las reglas de negocio en todo cambio, también en los que llegan de MySQL |
| `pruebas/F0` a `F10` | varios | Pruebas de las políticas, la transacción como unidad, las acciones, la reconciliación, la carga inicial los procedimientos y los triggers de reglas de negocio |

Los pasos 07 a 21, con sus pruebas y el orden de instalación, están en `GUIA_REPLICACION.md`.

```bash
export NLS_LANG=AMERICAN_AMERICA.AL32UTF8   # para que las tildes se guarden bien
sqlplus rutasur@localhost:1521/FREEPDB1
SQL> @02_tablas.sql
SQL> @03_datos_prueba.sql
SQL> @05_bitacora.sql
```

## Estrategia de identificadores

Oracle genera IDs **impares** y MySQL **pares**. En Oracle cada PK es:

```sql
GENERATED BY DEFAULT ON NULL AS IDENTITY (START WITH 1 INCREMENT BY 2)
```

`BY DEFAULT ON NULL` asigna un impar solo cuando el INSERT no trae ID; los IDs pares que
llegan replicados desde MySQL se insertan tal cual. Así cada registro tiene el mismo ID en
ambos motores y las llaves foráneas se replican sin traducción.

## Instalación de la máquina (resumen)

```bash
# 1. Swap de 4 GB (la máquina trae 0)
sudo fallocate -l 4G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab

# 2. Oracle AI Database 26ai Free (el preinstall se instala como dependencia)
curl -L -o /tmp/oracle-free.rpm https://download.oracle.com/otn-pub/otn_software/db-free/oracle-ai-database-free-26ai-23.26.3-1.el8.x86_64.rpm
sudo dnf -y install /tmp/oracle-free.rpm
sudo /etc/init.d/oracle-free-26ai configure
sudo systemctl enable oracle-free-26ai      # arranque automático

# 3. Variables de entorno (~/.bashrc)
export ORACLE_HOME=/opt/oracle/product/26ai/dbhomeFree
export ORACLE_SID=FREE
export PATH=$ORACLE_HOME/bin:$PATH

# 4. ODBC para el database link hacia MySQL
sudo dnf -y install unixODBC
sudo dnf -y install https://dev.mysql.com/get/mysql84-community-release-el8-1.noarch.rpm
sudo dnf -y install mysql-connector-odbc     # /usr/lib64/libmyodbc26w.so
```

## Configuración de hora

RutaSur guarda las fechas de negocio en hora local de Honduras (UTC-6, sin horario de verano).
Hay tres relojes que configurar, y cada uno se ajusta por separado:

| Reloj | De dónde lo toma | Valor |
|---|---|---|
| Sistema operativo | `/etc/localtime` | `America/Tegucigalpa` (CST, -06:00) |
| `SYSDATE` / `SYSTIMESTAMP` | Zona del sistema operativo **cuando arrancó Oracle** | -06:00 |
| `DBMS_SCHEDULER` (jobs) | Atributo `default_timezone` de cada PDB | `America/Tegucigalpa` |

```bash
# Como azureuser
sudo timedatectl set-local-rtc 0                     # reloj de hardware en UTC
sudo timedatectl set-timezone America/Tegucigalpa
sudo reboot                                          # Oracle toma la zona nueva al arrancar
```

```sql
-- Como sysdba: el atributo es por PDB y no necesita reinicio
ALTER SESSION SET CONTAINER = FREEPDB1;
EXEC DBMS_SCHEDULER.SET_SCHEDULER_ATTRIBUTE('default_timezone', 'America/Tegucigalpa')
```

Verificación:

```sql
SELECT SYSTIMESTAMP FROM dual;                       -- ... -06:00
SELECT DBMS_SCHEDULER.STIME FROM dual;               -- ... AMERICA/TEGUCIGALPA
SELECT value FROM dba_scheduler_global_attribute
WHERE  attribute_name = 'DEFAULT_TIMEZONE';
```

`DBTIMEZONE` no se cambia: solo afecta columnas `TIMESTAMP WITH LOCAL TIME ZONE` y no se usan.
`fecha_ultima_mod_utc` no depende de nada de esto, porque `SYS_EXTRACT_UTC(SYSTIMESTAMP)` ya convierte a UTC.

## Arranque automático

El servicio `oracle-free-26ai` (habilitado) levanta el listener y la instancia al encender la VM.
FREEPDB1 se abre sola porque su estado está guardado (`ALTER PLUGGABLE DATABASE FREEPDB1 SAVE STATE`),
y se registra en el listener por `LOCAL_LISTENER = LISTENER_FREE` (alias de `tnsnames.ora`).
Comprobación: `lsnrctl status` debe mostrar el servicio `freepdb1` en `READY`.

## Notas de SQL*Plus

- Una sentencia no puede tener líneas en blanco por dentro (o se usa `SET SQLBLANKLINES ON`).
- No poner comentarios después del `;` en la misma línea: SQL*Plus une esa sentencia con la siguiente.

## Database link hacia MySQL

Cadena: Oracle → listener → DG4ODBC → unixODBC → MySQL Connector/ODBC → MySQL (TLS 1.3).

| Archivo | Qué contiene |
|---|---|
| `/etc/odbc.ini` | DSN `FLOTAMAX`: host, puerto, base, driver ANSI, `SSLMODE=REQUIRED`, `READTIMEOUT`/`WRITETIMEOUT` |
| `$ORACLE_HOME/hs/admin/initFLOTAMAX.ora` | DSN, librería unixODBC y juego de caracteres del gateway |
| `$ORACLE_HOME/network/admin/listener.ora` | Servicio `FLOTAMAX` con `PROGRAM = dg4odbc` |
| `$ORACLE_HOME/network/admin/tnsnames.ora` | Alias `FLOTAMAX` con `HS = OK` |

El link `flotamax` es privado de `REPLICADOR` y entra a MySQL con `repl_mysql`. El detalle está en `04_database_link.sql`.

## Pendiente
- Carga inicial del lado de MySQL (FlotaMax).
- Ver también "Pendiente" en `GUIA_REPLICACION.md`.
