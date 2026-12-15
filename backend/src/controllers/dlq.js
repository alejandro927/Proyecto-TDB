const { getOracleConnection, getMySQLConnection } = require('../config/db');

//Obtener los conflictos de la bitacora de Mysql
const getDLQ = async (req, res) => {
    let connMysql = null;
    let connOra = null;
    let dlq = [];
    try {
        //MySQL
        try {
            connMysql = await getMySQLConnection();
            //Busca los eventos en CONFLICTO
            const [rows] = await connMysql.execute(`
                SELECT
                    id_evento,
                    tabla_afectada,
                    nodo_origen,
                    tipo_operacion,
                    intentos_replicacion,
                    fecha_hora_utc,
                    mensaje_error,
                    datos_nuevos_json
                FROM bitacora_replicacion
                WHERE estado_replicacion = 'DLQ'
                ORDER BY fecha_hora_utc DESC
            `);
            const dlqMysql = rows.map(row => ({
                id_evento: row.id_evento,
                tabla_afectada: row.tabla_afectada,
                nodo_origen: row.nodo_origen,
                tipo_operacion: row.tipo_operacion,
                intentos_replicacion: row.intentos_replicacion,
                fecha_hora_utc: row.fecha_hora_utc,
                mensaje_error: row.mensaje_error,
                datos_json: row.datos_nuevos_json ? JSON.parse(row.datos_nuevos_json) : {},
                motor: 'MYSQL'
            }));
            dlq = dlq.concat(dlqMysql);
        } catch (e) {
            console.error("Error DLQ MySQL: ", e.message);
        }
        //Oracle
        try {
            connOra = await getOracleConnection();
            //Busca los eventos en CONFLICTO
            const result = await connOra.execute(`
                SELECT
                    id_evento,
                    tabla_afectada,
                    nodo_origen,
                    tipo_operacion,
                    intentos_replicacion,
                    fecha_hora_utc,
                    mensaje_error,
                    datos_nuevos_json
                FROM rutasur.bitacora_replicacion
                WHERE estado_replicacion = 'DLQ'
                ORDER BY fecha_hora_utc DESC
            `);
            const dlqOra = result.rows.map(row => ({
                id_evento: row.ID_EVENTO,
                tabla_afectada: row.TABLA_AFECTADA,
                nodo_origen: row.NODO_ORIGEN,
                tipo_operacion: row.TIPO_OPERACION,
                intentos_replicacion: row.INTENTOS_REPLICACION,
                fecha_hora_utc: row.FECHA_HORA_UTC,
                mensaje_error: row.MENSAJE_ERROR,
                datos_json: row.DATOS_NUEVOS_JSON ? JSON.parse(row.DATOS_NUEVOS_JSON) : {},
                motor: 'ORACLE'
            }));
            dlq = dlq.concat(dlqOra);
        } catch (e) {
            console.error("Error DLQ Oracle: ", e.message);
        }
        dlq.sort((a, b) => new Date(b.fecha_hora_utc) - new Date(a.fecha_hora_utc));
    } catch (error) {
        console.error("Error obteniendo DLQ: ", error);
        res.status(500).json({ error: error.message });
    }
    finally {
        if (connMysql) await connMysql.end();
        if (connOra) await connOra.close();
    }
};


module.exports = { getDLQ };