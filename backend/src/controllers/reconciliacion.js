const { getOracleConnection, getMySQLConnection } = require('../config/db');
const oracledb = require('oracledb');

//Mapeo de tablas ORACLE <-> MYSQL
const MAPEO_TABLAS = [
    { oracle: 'CLIENTE_RENTA',      mysql: 'clientes_flota',       pkOra: 'id_cliente',    pkMysql: 'cliente_id',    tieneEliminado: true },
    { oracle: 'SUCURSAL',           mysql: 'centros_operacion',    pkOra: 'id_sucursal',   pkMysql: 'centro_id',     tieneEliminado: true },
    { oracle: 'MODELO_VEHICULO',    mysql: 'tipos_vehiculo',       pkOra: 'id_modelo',     pkMysql: 'tipo_id',       tieneEliminado: true },
    { oracle: 'VEHICULO',           mysql: 'unidades',             pkOra: 'id_vehiculo',   pkMysql: 'unidad_id',     tieneEliminado: true },
    { oracle: 'UBICACION_VEHICULO', mysql: 'posicion_flota',       pkOra: 'id_ubicacion',  pkMysql: 'posicion_id',   tieneEliminado: true },
    { oracle: 'CONTRATO_RENTA',     mysql: 'contratos',            pkOra: 'id_contrato',   pkMysql: 'contrato_id',   tieneEliminado: true },
    { oracle: 'FACTURA',            mysql: 'facturas',             pkOra: 'id_factura',    pkMysql: 'factura_id',    tieneEliminado: true },
    { oracle: 'SERVICIO_RENTA',     mysql: 'extras',               pkOra: 'id_servicio',   pkMysql: 'extra_id',      tieneEliminado: true },
    { oracle: 'DETALLE_FACTURA',    mysql: 'factura_extras',       pkOra: 'id_factura',    pkMysql: 'factura_id',    tieneEliminado: true, esCompuesta: true, pkOra2: 'id_servicio', pkMysql2: 'extra_id' },
    { oracle: 'TRASLADO_VEHICULO',  mysql: 'movimientos_flota',    pkOra: 'id_traslado',   pkMysql: 'movimiento_id', tieneEliminado: true }
];

//Obtener historial
const getHistorial = async (req, res) => {
    let conexOra = null;
    try {
        conexOra = await getOracleConnection();
        const result = await conexOra.execute(`
            SELECT id_reconciliacion, 
                   TO_CHAR(fecha_inicio_utc, 'YYYY-MM-DD"T"HH24:MI:SS') AS fecha_inicio,
                   TO_CHAR(fecha_fin_utc, 'YYYY-MM-DD"T"HH24:MI:SS') AS fecha_fin,
                   origen, estado, comparados, diferencias, justificadas, en_camino, mensaje
            FROM rutasur.reconciliacion_replicacion
            ORDER BY fecha_inicio_utc DESC
            FETCH FIRST 20 ROWS ONLY
        `);

        const historial = result.rows.map(row => ({
            id_reconciliacion: row.ID_RECONCILIACION,
            fecha_inicio: row.FECHA_INICIO,
            fecha_fin: row.FECHA_FIN,
            estado: row.ESTADO,
            tablas_revisadas: row.COMPARADOS || 0,
            discrepancias_encontradas: row.DIFERENCIAS || 0,
            discrepancias_resueltas: row.JUSTIFICADAS || 0,
            iniciado_por: row.ORIGEN,
            mensaje: row.MENSAJE,
            en_camino: row.EN_CAMINO || 0
        }));

        res.json(historial);
    } catch (error) {
        console.error("Error getHistorial:", error);
        res.status(500).json({ error: error.message });
    } finally {
        if (conexOra) await conexOra.close();
    }
};

//Ejecutar reconciliacion
const ejecutarReconciliacion = async (req, res) => {
    let conexOra = null;
    try {
        conexOra = await getOracleConnection();

        const sql = `
            INSERT INTO rutasur.acciones_operador
                (usuario_web, tipo_accion)
            VALUES
                (:usuario, 'RECONCILIAR')
            RETURNING id_accion INTO :id_accion
        `;

        const binds = {
            usuario: 'dashboard_web',
            id_accion: { dir: oracledb.BIND_OUT, type: oracledb.NUMBER }
        };

        const result = await conexOra.execute(sql, binds, { autoCommit: true });
        const idAccion = result.outBinds.id_accion[0];

        res.json({
            success: true,
            id_accion: idAccion,
            message: `Reconciliación encolada (ID ${idAccion}). Se ejecutará en ~30 segundos.`
        });

    } catch (error) {
        console.error("Error ejecutarReconciliacion:", error);
        res.status(500).json({ success: false, error: error.message });
    } finally {
        if (conexOra) await conexOra.close();
    }
};

module.exports = { getHistorial, ejecutarReconciliacion };