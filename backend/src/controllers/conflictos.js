const { getOracleConnection, getMySQLConnection } = require('../config/db');

//Obtener los conflictos de la bitacora de Mysql
const getConflictos = async (req, res) => {
    let connMysql = null;
    try {
        connMysql = await getMySQLConnection();

        //Busca los eventos en CONFLICTO
        const [rows] = await connMysql.execute(`
                SELECT
                    id_evento,
                    tabla_afectada,
                    nodo_origen,
                    fecha_hora_utc,
                    datos_anteriores_json,
                    datos_nuevos_json
                FROM bitacora_replicacion
                WHERE estado_replicacion = 'CONFLICTO'
                ORDER BY fecha_hora_utc DESC
            `);
        const conflictosFormat = rows.map(row => {
            let datosMysql = {};
            let datosOracle = {};

            try {
                datosMysql = row.datos_anteriores_json ? JSON.parse(row.datos_anteriores_json) : {};
                datosOracle = row.datos_nuevos_json ? JSON.parse(row.datos_nuevos_json) : {};
            } catch (e) {
                console.error("Error en parseo JSON del conflicto: ", row.id_evento);
            }
            return {
                id_evento: row.id_evento,
                tabla_afectada: row.tabla_afectada,
                fecha_hora_utc: row.fecha_hora_utc,
                datos_mysql: datosMysql,
                datos_oracle: datosOracle
            };
        });
        res.json(conflictosFormat);
    } catch (error) {
        console.error("Error obteniendo conflictos: ", error);
        res.status(500).json({ error: error.message });
    }
    finally {
        if (connMysql) await connMysql.end();
    }
};

//Detalle de conflicto en especifico
const getDetalleConflicto = async (req, res) => {
    const { id } = req.params;
    let connMysql = null;
    try {
        connMysql = await getMySQLConnection();
        const [rows] = await connMysql.execute(`
            SELECT * 
            FROM bitacora_replicacion
            WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
            `, [id]);

        if (rows.length === 0) {
            return res.status(404).json({ message: 'Conflicto no encontrado' });
        }
        res.json(rows[0]);
    } catch (error) {
        res.status(500).json({ error: error.message });
    }
    finally {
        if (connMysql) await connMysql.end();
    }
};

//Resolver conflicto (ORACLE, MYSQL O MANUAL)
const resolverConflicto = async (req, res) => {
    const { id_evento, ganador, datos_editados } = req.body;
    let connMysql = null;

    try {
        connMysql = await getMySQLConnection();

        if (ganador === 'ORACLE') {
            //Si gana Oracle, el evento se vulve a poner PENDIENTE
            await connMysql.execute(`
                    UPDATE bitacora_replicacion
                    SET estado_replicacion = 'PENDIENTE', mensaje_error = 'Resuelto manualmente: Ganador ORACLE'
                    WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
                `, [id_evento]);
            return res.json({ success: true, message: 'Conflicto resuelto. Se aplicara la version de Oracle.' });
        }
        else if (ganador === 'MYSQL') {
            //Si gana Mysql, se descarta el evento de Oracle
            await connMysql.execute(`
                    UPDATE bitacora_replicacion
                    SET estado_replicacion = 'DESCARTADO', mensaje_error = 'Resuelto manualmente: Ganador MYSQL'
                    WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
                `, [id_evento]);
            return res.json({ success: true, message: 'Conflicto resuelto. Se aplicara la version de Mysql.' });
        }
        else if (ganador === 'MANUAL') {
            //Actualiza el JSON con los datos editados y se envia como pendiente
            const datosString = JSON.stringify(datos_editados);
            await connMysql.execute(`
                    UPDATE bitacora_replicacion
                    SET estado_replicacion = 'PENDIENTE',
                    datos_nuevos_json = ?,
                    mensaje_error = 'Resuelto manualmente: Datos personalizados'
                    WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
                `, [datosString, id_evento]);
            return res.json({ success: true, message: 'Conflicto resuelto con datos manuales.' });
        }
        res.status(400).json({ message: 'Ganador no valido' });
    } catch (error) {
        console.error("Error resolviendo conflictos: ", error);
        res.status(500).json({ error: error.message });
    }
    finally {
        if (connMysql) await connMysql.end();
    }
};

module.exports = { getConflictos, getDetalleConflicto, resolverConflicto };