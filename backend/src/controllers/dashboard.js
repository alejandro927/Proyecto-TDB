const { getOracleConnection, getMySQLConnection } = require('../config/db');

//Obtener indicadores
const getIndicadores = async (req, res) => {
    let conexOracle = null;
    let conexMysql = null;
    let statusOracle = 'OFFLINE';
    let statusMysql = 'OFFLINE';
    let pendOracle = 0;
    let pendMysql = 0;
    let conflictos = 0;
    let dlq = 0;
    let retraso = 0;
    let ultimaReconciliacion = null;
    let tablaConMasErrores = 'N/A';
    let jobsActivos = 0;
    let ultimaISO = 'N/A';

    try {
        //Probar conexion a Oracle y contar registros pendientes
        try {
            conexOracle = await getOracleConnection();
            statusOracle = 'ONLINE';
            const resultOra = await conexOracle.execute(
                `SELECT COUNT(*) AS total FROM rutasur.bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`
            );
            pendOracle = resultOra.rows[0].TOTAL ?? resultOra.rows[0].total ?? 0;

            //Jobs activos en Oracle
            try {
                const resultJobs = await conexOracle.execute(
                    `SELECT COUNT(*) AS total FROM dba_scheduler_jobs WHERE enabled = 'TRUE' AND job_name LIKE 'JOB_REPL%'`
                );
                jobsActivos = resultJobs.rows[0].TOTAL || 0;
            } catch (e) {
                console.error("No se pueden consultar los jobs de Oracle: ", e.message);
            }
            //Eventos en conflicto
            const resultConfOra = await conexOracle.execute(
                `SELECT COUNT(*) AS total FROM rutasur.bitacora_replicacion WHERE estado_replicacion = 'CONFLICTO'`
            );
            const conflictosOra = resultConfOra.rows[0].TOTAL ?? resultConfOra.rows[0].total ?? 0;
            conflictos += conflictosOra;

            //Eventos DLQ
            const resultDlqOra = await conexOracle.execute(
                `SELECT COUNT(*) AS total FROM rutasur.bitacora_replicacion WHERE estado_replicacion = 'DLQ'`
            );
            const dlqOra = resultDlqOra.rows[0].TOTAL ?? resultDlqOra.rows[0].total ?? 0;
            dlq += dlqOra;

            //Ultimo evento aplicado
            const resultUltimoOra = await conexOracle.execute(
                `SELECT MAX(fecha_aplicacion) AS ultima FROM rutasur.bitacora_replicacion WHERE estado_replicacion = 'APLICADO'`
            );
            const ultimoOra = resultUltimoOra.rows[0].ULTIMA ?? resultUltimoOra.rows[0].ultima;
            if (ultimoOra) {
                const diff = (new Date() - new Date(ultimoOra)) / 1000;
                if (diff > retraso) retraso = diff;
                if (!ultimaReconciliacion || new Date(ultimoOra) > new Date(ultimaReconciliacion)) {
                    ultimaReconciliacion = ultimoOra;
                }
            }
        } catch (e) {
            console.error("Fallo Oracle: ", e.message);
        }

        //Probar conexion a Mysql y contar registros pendientes
        try {
            conexMysql = await getMySQLConnection();
            statusMysql = 'ONLINE';

            //Contar pendientes
            const [rowsPend] = await conexMysql.execute(
                `SELECT COUNT(*) AS total FROM bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`
            );
            pendMysql = rowsPend[0].total;

            //Contar conflictos
            const [rowsConf] = await conexMysql.execute(
                `SELECT COUNT(*) AS total FROM bitacora_replicacion WHERE estado_replicacion = 'CONFLICTO'`
            );
            conflictos += rowsConf[0].total;

            //Contar DLQ
            const [rowsDlq] = await conexMysql.execute(
                `SELECT COUNT(*) AS total FROM bitacora_replicacion WHERE estado_replicacion = 'DLQ'`
            );
            dlq += rowsDlq[0].total;

            //Retraso
            const [rowsLag] = await conexMysql.execute(`SELECT TIMESTAMPDIFF(SECOND, MIN(fecha_hora_utc), UTC_TIMESTAMP()) AS lag FROM bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`);
            retraso = rowsLag[0].lag || 0;

            //Tabla con mas errores
            const [rowsTablaErr] = await conexMysql.execute(
                `SELECT tabla_afectada, COUNT(*) AS total
                FROM bitacora_replicacion
                WHERE estado_replicacion IN ('ERROR', 'DLQ')
                GROUP BY tabla_afectada
                ORDER BY total DESC
                LIMIT 1`
            );

            if (rowsTablaErr.length > 0) {
                tablaConMasErrores = rowsTablaErr[0].tabla_afectada;
            }

            //Ultima reconciliacion
            const [rowsUltima] = await conexMysql.execute(
                `SELECT MAX(fecha_aplicacion) AS ultima
                FROM bitacora_replicacion
                WHERE estado_replicacion = 'APLICADO'`
            );
            const ultimaMysql = rowsUltima[0].ultima;
            if (ultimaMysql) {
                if (!ultimaReconciliacion || new Date(ultimaMysql) > new Date(ultimaReconciliacion)) {
                    ultimaReconciliacion = ultimaMysql;
                }
            }
            if (typeof ultimaMysql === 'string' && !ultimaMysql.endsWith('Z')) {
                ultimaMysql = ultimaMysql.replace(' ', 'T') + 'Z';
            }
            if (ultimaReconciliacion) {
                const d = new Date(ultimaReconciliacion);
                if (!isNaN(d.getTime())) {
                    ultimaISO = d.toISOString();
                }
            }

        } catch (e) {
            console.error("Fallo MySql: ", e.message);
        }

        //Calcular Jobs activos
        res.json({
            conexionOracle: statusOracle,
            conexionMysql: statusMysql,
            pendientesOracle: pendOracle,
            pendientesMysql: pendMysql,
            retraso: retraso,
            conflictos: conflictos,
            dlq: dlq,
            jobsActivos: jobsActivos,
            ultimaReconciliacion: ultimaISO,
            tablaConMasErrores: tablaConMasErrores
        });
    }
    catch (error) {
        res.status(500).json({ error: error.message });
    }
    finally {
        if (conexOracle) await conexOracle.close();
        if (conexMysql) await conexMysql.end();
    }
};


//Obtener ultimos eventos
const getEventos = async (req, res) => {
    let eventos = [];

    const { tabla, estado, origen, limit } = req.query;
    const hayFiltro = !!(tabla || estado || origen);

    try {
        //Ejecutar ambas consultas en paralelo
        const [resMysql, resOra] = await Promise.allSettled([
            (async () => {
                const conn = await getMySQLConnection();
                try {
                    const [rows] = await conn.execute(
                        `SELECT id_evento, tabla_afectada, nodo_origen, tipo_operacion, estado_replicacion, fecha_hora_utc
                         FROM bitacora_replicacion
                         ORDER BY orden_evento DESC`
                    );
                    return rows;
                } finally {
                    await conn.end();
                }
            })(),
            (async () => {
                const conn = await getOracleConnection();
                try {
                    const result = await conn.execute(
                        `SELECT id_evento, tabla_afectada, nodo_origen, tipo_operacion, estado_replicacion, fecha_hora_utc
                         FROM rutasur.bitacora_replicacion
                         ORDER BY orden_evento DESC`
                    );
                    return result.rows.map(r => ({
                        id_evento: r.ID_EVENTO,
                        tabla_afectada: r.TABLA_AFECTADA,
                        nodo_origen: r.NODO_ORIGEN,
                        tipo_operacion: r.TIPO_OPERACION,
                        estado_replicacion: r.ESTADO_REPLICACION,
                        fecha_hora_utc: r.FECHA_HORA_UTC
                    }));
                } finally {
                    await conn.close();
                }
            })()
        ]);

        if (resMysql.status === 'fulfilled') {
            eventos = eventos.concat(resMysql.value);
        } else {
            console.warn("MySQL no disponible:", resMysql.reason?.message);
        }

        if (resOra.status === 'fulfilled') {
            eventos = eventos.concat(resOra.value);
        } else {
            console.warn("Oracle no disponible:", resOra.reason?.message);
        }

        //Normalizar claves
        let normalizados = eventos.map(ev => ({
            id_evento: ev.id_evento,
            tabla_afectada: ev.tabla_afectada,
            nodo_origen: ev.nodo_origen,
            tipo_operacion: ev.tipo_operacion,
            estado_replicacion: ev.estado_replicacion,
            fecha_hora_utc: ev.fecha_hora_utc
        }));

        //Aplicar filtros
        if (tabla) {
            normalizados = normalizados.filter(e => (e.tabla_afectada || '').toLowerCase().includes(tabla.toLowerCase()));
        }
        if (estado) {
            normalizados = normalizados.filter(e => (e.estado_replicacion || '').toUpperCase() === estado.toUpperCase());
        }
        if (origen) {
            normalizados = normalizados.filter(e => (e.nodo_origen || '').toUpperCase() === origen.toUpperCase());
        }

        //Ordenar por fecha descendente
        normalizados.sort((a, b) => new Date(b.fecha_hora_utc || b.FECHA_HORA_UTC) - new Date(a.fecha_hora_utc || a.FECHA_HORA_UTC));

        //Si no hay filtros, limitar a 10
        if (!hayFiltro) {
            const n = parseInt(limit) || 10;
            normalizados = normalizados.slice(0, n);
        }

        res.json(normalizados);
    } catch (error) {
        console.error("Error en getEventos:", error);
        res.status(500).json({ error: error.message });
    }
};

//Comando de resolucion (Conflicto o DLQ)
const enviarComando = async (req, res) => {
    const { accion, id_evento } = req.body;
    let conexMysql = null;
    let conexOra = null;
    try {
        conexMysql = await getMySQLConnection();
        if (accion === 'REPROCESAR_DLQ') {
            //MySQL
            try {
                conexMysql = await getMySQLConnection();
                //Verificar si existe en DLQ de Mysql
                const [rows] = await conexMysql.execute(`SELECT id_evento FROM bitacora_replicacion WHERE id_evento = ? AND estado_replicacion = 'DLQ'`, [id_evento]);
                if (rows.length > 0) {
                    //Se maneja el procedimiento
                    try {
                        await conexMysql.execute(`CALL replicador.prc_reprocesar_dlq_mysql(?)`, [id_evento]);
                    } catch (procError) {
                        await conexMysql.execute(`UPDATE bitacora_replicacion SET estado_replicacion = 'PENDIENTE', intentos_replicacion = 0, mensaje_error = NULL, proximo_intento = NULL WHERE id_evento = ? AND estado_replicacion = 'DLQ'`, [id_evento]);
                    }
                    return res.json({ success: true, message: `Evento ${id_evento} reprocesado desde DLQ (MySQL).` });
                }
            } catch (e) {
                console.error("Error intentando reprocesar en MySQL: ", e.message);
            }
            finally {
                if (conexMysql) {
                    await conexMysql.end();
                    conexMysql = null;
                }
            }
            //Oracle
            try {
                conexOra = await getOracleConnection();
                //Verificar si existe en DLQ de Mysql
                const result = await conexOra.execute(`SELECT id_evento FROM rutasur.bitacora_replicacion WHERE id_evento = :id AND estado_replicacion = 'DLQ'`, { id: id_evento });
                if (result.rows.length > 0) {
                    try {
                        await conexOra.execute(`BEGIN rutasur.prc_reprocesar_dlq(:id); END;`, { id: id_evento }, { autoCommit: true });
                        return res.json({ success: true, message: `Evento ${id_evento} reprocesado desde DLQ (Oracle).` });
                    } catch (procErr) {
                        //Capturar ORA-20201
                        if (procErr.message && procErr.message.includes('ORA-20201')) {
                            return res.status(404).json({ success: false, message: 'El evento no esta en DLQ (Oracle).' });
                        }
                        throw procErr;
                    }
                }
            } catch (e) {
                console.error("Error intentando reprocesar en Oracle: ", e.message);
            }
            finally {
                if (conexOra) {
                    await conexOra.close();
                    conexOra = null;
                }
            }
            return res.status(404).json({ success: false, message: 'El evento no encontrado en ningun motor.' });
        }
        if (accion === 'RESOLVER_CONFLICTO_ORACLE' || accion === 'RESOLVER_CONFLICTO_MYSQL') {
            //Colocar el evento en PENDIENTE
            conexMysql = await getMySQLConnection();
            const nuevoEstado = accion === 'RESOLVER_CONFLICTO_ORACLE' ? 'PENDIENTE' : 'DESCARTADO';
            const mensaje = accion === 'RESOLVER_CONFLICTO_ORACLE'
                ? 'Resuelto manualmente: Gana Oracle'
                : 'Resuelto manualmente: Gana MySQL';

            const query = `UPDATE bitacora_replicacion 
            SET estado_replicacion = ?, mensaje_error = ?
                WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
            `;
            const [result] = await conexMysql.execute(query, [nuevoEstado, mensaje, id_evento]);
            if (result.affectedRows === 0) {
                return res.status(404).json({ success: false, message: 'Conflicto no encontrado en MySQL.' });
            }
            return res.json({ success: true, message: `Conflicto ${id_evento} resuelto. ${nuevoEstado === 'PENDIENTE' ? 'Se aplicará versión de Oracle.' : 'Se mantiene versión de MySQL.'}` });
        }
        return res.status(400).json({ success: false, message: 'Accion no valida' });
    }
    catch (error) {
        console.error("Error al enviar comando: ", error);
        return res.status(500).json({ success: false, error: error.message });
    }
    finally {
        if (conexMysql) await conexMysql.end();
        if (conexOra) await conexOra.close();
    }
};



module.exports = { getIndicadores, getEventos, enviarComando };