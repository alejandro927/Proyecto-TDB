const { getOracleConnection, getMySQLConnection } = require('../config/db');

const getConflictos = async (req, res) => {
    let conflictos = [];

    try {
        const [resMysql, resOra] = await Promise.allSettled([
            (async () => {
                const conn = await getMySQLConnection();
                try {
                    const [rows] = await conn.execute(`
                        SELECT id_evento, tabla_afectada, nodo_origen, fecha_hora_utc,
                               datos_anteriores_json, datos_nuevos_json
                        FROM bitacora_replicacion
                        WHERE estado_replicacion = 'CONFLICTO'
                        ORDER BY fecha_hora_utc DESC
                    `);
                    return rows.map(row => ({
                        id_evento: row.id_evento,
                        tabla_afectada: row.tabla_afectada,
                        nodo_origen: row.nodo_origen,
                        fecha_hora_utc: row.fecha_hora_utc,
                        datos_mysql: row.datos_anteriores_json ? JSON.parse(row.datos_anteriores_json) : {},
                        datos_oracle: row.datos_nuevos_json ? JSON.parse(row.datos_nuevos_json) : {},
                        motor: 'MYSQL'
                    }));
                } finally {
                    await conn.end();
                }
            })(),
            (async () => {
                const conn = await getOracleConnection();
                try {
                    const result = await conn.execute(`
                        SELECT id_evento, tabla_afectada, nodo_origen, fecha_hora_utc,
                               datos_anteriores_json, datos_nuevos_json
                        FROM rutasur.bitacora_replicacion
                        WHERE estado_replicacion = 'CONFLICTO'
                        ORDER BY fecha_hora_utc DESC
                    `);
                    return result.rows.map(row => ({
                        id_evento: row.ID_EVENTO,
                        tabla_afectada: row.TABLA_AFECTADA,
                        nodo_origen: row.NODO_ORIGEN,
                        fecha_hora_utc: row.FECHA_HORA_UTC,
                        datos_mysql: row.DATOS_ANTERIORES_JSON ? JSON.parse(row.DATOS_ANTERIORES_JSON) : {},
                        datos_oracle: row.DATOS_NUEVOS_JSON ? JSON.parse(row.DATOS_NUEVOS_JSON) : {},
                        motor: 'ORACLE'
                    }));
                } finally {
                    await conn.close();
                }
            })()
        ]);

        if (resMysql.status === 'fulfilled') conflictos = conflictos.concat(resMysql.value);
        else console.warn("Conflictos MySQL falló:", resMysql.reason?.message);

        if (resOra.status === 'fulfilled') conflictos = conflictos.concat(resOra.value);
        else console.warn("Conflictos Oracle falló:", resOra.reason?.message);

        conflictos.sort((a, b) => new Date(b.fecha_hora_utc) - new Date(a.fecha_hora_utc));

        console.log(`[getConflictos] Total conflictos: ${conflictos.length}`);
        res.json(conflictos);
    } catch (error) {
        console.error("Error general getConflictos:", error);
        res.status(500).json({ error: error.message });
    }
};

// Detalle
const getDetalleConflicto = async (req, res) => {
    const { id } = req.params;
    let connMysql = null;
    try {
        connMysql = await getMySQLConnection();
        const [rows] = await connMysql.execute(
            `SELECT * FROM bitacora_replicacion WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'`,
            [id]
        );
        if (rows.length === 0) return res.status(404).json({ message: 'Conflicto no encontrado' });
        res.json(rows[0]);
    } catch (error) {
        res.status(500).json({ error: error.message });
    } finally {
        if (connMysql) await connMysql.end();
    }
};

// Resolver
const resolverConflicto = async (req, res) => {
    const { id_evento, ganador, datos_editados } = req.body;
    console.log(`[resolverConflicto] Recibido: id=${id_evento}, ganador=${ganador}`);
    let connMysql = null;
    let connOra = null;

    const esOracle = ganador === 'ORACLE';
    const nuevoEstado = esOracle ? 'PENDIENTE' : (ganador === 'MYSQL' ? 'DESCARTADO' : 'PENDIENTE');
    const mensaje = esOracle
        ? 'Resuelto manualmente: Ganador ORACLE'
        : ganador === 'MYSQL'
            ? 'Resuelto manualmente: Ganador MYSQL'
            : 'Resuelto manualmente: Datos personalizados';

    try {
        // 1. MySQL
        try {
            connMysql = await getMySQLConnection();
            const [rows] = await connMysql.execute(
                `SELECT id_evento FROM bitacora_replicacion WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'`,
                [id_evento]
            );
            if (rows.length > 0) {
                if (ganador === 'MANUAL') {
                    const datosString = JSON.stringify(datos_editados);
                    await connMysql.execute(
                        `UPDATE bitacora_replicacion
                         SET estado_replicacion = 'PENDIENTE', datos_nuevos_json = ?, mensaje_error = ?
                         WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'`,
                        [datosString, mensaje, id_evento]
                    );
                } else {
                    await connMysql.execute(
                        `UPDATE bitacora_replicacion
                         SET estado_replicacion = ?, mensaje_error = ?
                         WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'`,
                        [nuevoEstado, mensaje, id_evento]
                    );
                }
                return res.json({ success: true, message: `Conflicto ${id_evento} resuelto en MySQL.` });
            }
        } catch (e) {
            console.error("Error conflicto MySQL:", e.message);
        } finally {
            if (connMysql) { await connMysql.end(); connMysql = null; }
        }

        // 2. Oracle
        try {
            connOra = await getOracleConnection();
            const result = await connOra.execute(
                `SELECT id_evento FROM rutasur.bitacora_replicacion WHERE id_evento = :id AND estado_replicacion = 'CONFLICTO'`,
                { id: id_evento }
            );
            if (result.rows.length > 0) {
                if (ganador === 'ORACLE' || ganador === 'MANUAL') {
                    try {
                        await connOra.execute(
                            `BEGIN rutasur.prc_reprocesar_dlq(:id); END;`,
                            { id: id_evento },
                            { autoCommit: true }
                        );
                        return res.json({ success: true, message: `Conflicto ${id_evento} resuelto en Oracle con prc_reprocesar_dlq.` });
                    } catch (procErr) {
                        if (procErr.message && procErr.message.includes('ORA-20201')) {
                            return res.status(404).json({ success: false, message: 'El evento ya no está en CONFLICTO (Oracle).' });
                        }
                        return res.status(500).json({ success: false, message: 'Error en procedimiento Oracle: ' + procErr.message });
                    }
                } else {
                    return res.status(403).json({
                        success: false,
                        message: 'El conflicto está en Oracle y dashboard es solo lectura. Pide a tus compañeros un procedimiento para DESCARTAR en Oracle.'
                    });
                }
            }
        } catch (e) {
            console.error("Error conflicto Oracle:", e.message);
        } finally {
            if (connOra) { await connOra.close(); connOra = null; }
        }

        return res.status(404).json({ success: false, message: 'Conflicto no encontrado en ningún motor.' });
    } catch (error) {
        console.error("Error resolviendo conflicto:", error);
        res.status(500).json({ error: error.message });
    }
};

module.exports = { getConflictos, getDetalleConflicto, resolverConflicto };