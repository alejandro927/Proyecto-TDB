-- Las contrasenas reales NO van en el repositorio (estan en el .env local).
-- Para ejecutarlo: copiar este archivo como 01_usuarios.local.sql (ese nombre
-- esta en .gitignore), poner ahi las claves reales y correr la copia.
SET NAMES utf8mb4;
-- 1. Base de datos
CREATE DATABASE IF NOT EXISTS flotamax
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_0900_ai_ci;
-- 2. Estrategia de identificadores: rangos por nodo (PARES en MySQL)
SET PERSIST auto_increment_increment = 2;
SET PERSIST auto_increment_offset    = 2;

-- FlotaMax guarda las fechas en UTC
SET PERSIST time_zone = '+00:00';

-- 3. Usuario de operación normal (FlotaMax)
CREATE USER IF NOT EXISTS 'flotamax_app'@'%'
  IDENTIFIED BY '<CLAVE_FLOTAMAX_APP>';

-- 4. Usuario de replicacion  y la password (el que usa el database link de Oracle)
CREATE USER IF NOT EXISTS 'repl_mysql'@'%'
  IDENTIFIED BY '<CLAVE_REPL_MYSQL>'
  REQUIRE SSL;

-- 5. Verificación
SELECT user, host, ssl_type
FROM   mysql.user
WHERE  user IN ('flotamax_app', 'repl_mysql');

SHOW GLOBAL VARIABLES WHERE Variable_name IN
  ('auto_increment_increment', 'auto_increment_offset', 'time_zone', 'version');
