-- quitarle DELETE a repl_mysql: la replicacion usa borrado logico
-- (eliminado = TRUE), un borrado llega como UPDATE
-- correr como root: sudo mysql < 16_quitar_delete_repl.sql
REVOKE DELETE ON flotamax.clientes_flota    FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.centros_operacion FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.tipos_vehiculo    FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.unidades          FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.posicion_flota    FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.contratos         FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.facturas          FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.extras            FROM 'repl_mysql'@'%';
REVOKE DELETE ON flotamax.factura_extras    FROM 'repl_mysql'@'%';

-- no deberia salir DELETE en ninguna linea
SHOW GRANTS FOR 'repl_mysql'@'%';
