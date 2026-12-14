const { getOracleConnection, getMySQLConnection } = require('../config/db');

//Obtener los conflictos de la bitacora de Mysql
const getDLQ = async (req, res) => {
    let connMysql = null;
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
        const dlqFormat = rows.map(row => ({
            id_evento: row.id_evento,
            tabla_afectada: row.tabla_afectada,
            nodo_origen: row.nodo_origen,
            tipo_operacion: row.tipo_operacion,
            intentos_replicacion: row.intentos_replicacion,
            fecha_hora_utc: row.fecha_hora_utc,
            mensaje_error: row.mensaje_error,
            datos_json: row.datos_nuevos_json ? JSON.parse(row.datos_nuevos_json) : {}
        }));
        res.json(dlqFormat);
    } catch (error) {
        console.error("Error obteniendo DLQ: ", error);
        res.status(500).json({ error: error.message });
    }
    finally {
        if (connMysql) await connMysql.end();
    }
};


module.exports = { getDLQ };