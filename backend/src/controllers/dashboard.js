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

    let porcentajeExito = 0;
    let tiempoPromedio = 0;
    let eventosPorMinuto = [];
    let conflictosPorTipo = [];
    let ultimaSincronizacionPorTabla = [];
    let ultimaReconciliacionResultado = 'N/A';
    let jobsUltimaEjecucion = null;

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

            //Ultima ejecucion de Jobs
            try {
                const resultJobsUlt = await conexOracle.execute(
                    `SELECT MAX(last_start_date) AS ultima FROM dba_scheduler_jobs WHERE enabled = 'TRUE' AND job_name LIKE 'JOB_REPL%'`);
                jobsUltimaEjecucion = resultJobsUlt.rows[0].ULTIMA ?? resultJobsUlt.rows[0].ultima ?? null;
            } catch (e) {
                console.error("No se pueden consultar ultimo job en ejecucion de Oracle: ", e.message);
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

            try {
                const resultTopErr = await conexOracle.execute(`
                    SELECT tabla_afectada, COUNT(*) AS total
                    FROM rutasur.bitacora_replicacion
                    WHERE estado_replicacion NOT IN ('APLICADO')
                    GROUP BY tabla_afectada
                    ORDER BY total DESC FETCH FIRST 1 ROWS ONLY
                `);
                if (resultTopErr.rows.length > 0 && tablaConMasErrores === 'N/A') {
                    tablaConMasErrores = resultTopErr.rows[0].TABLA_AFECTADA;
                }
            } catch (e) {
                console.error("Error top errores Oracle:", e.message);
            }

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

            //Porcentaje de exito y tiempo rpomedio
            const [rowsTotales] = await conexMysql.execute(`SELECT
                COUNT(*) AS total,
                COUNT(CASE WHEN estado_replicacion = 'APLICADO' THEN 1 END) AS aplicados
                FROM bitacora_replicacion`);
            const totalEv = rowsTotales[0].total || 0;
            const aplicadosEv = rowsTotales[0].aplicados || 0;
            porcentajeExito = totalEv > 0 ? Math.round((aplicadosEv / totalEv) * 100) : 0;

            const [rowsProm] = await conexMysql.execute(`SELECT AVG(TIMESTAMPDIFF(SECOND, fecha_hora_utc, fecha_aplicacion)) AS prom
                FROM bitacora_replicacion
                WHERE estado_replicacion = 'APLICADO' AND fecha_aplicacion IS NOT NULL`);
            tiempoPromedio = Math.round(rowsProm[0].prom || 0);

            //Eventos por minuto (ultimos 20 minutos)
            const [rowsPorMin] = await conexMysql.execute(`SELECT
                DATE_FORMAT(fecha_hora_utc, '%H:%i') AS hora,
                COUNT(CASE WHEN estado_replicacion = 'APLICADO' THEN 1 END) AS eventos,
                COUNT(CASE WHEN estado_replicacion IN ('ERROR', 'DLQ') THEN 1 END) AS errores
                FROM bitacora_replicacion
                WHERE fecha_hora_utc >= DATE_SUB(UTC_TIMESTAMP(), INTERVAL 20 MINUTE)
                GROUP BY DATE_FORMAT(fecha_hora_utc, '%H:%i')
                ORDER BY hora`);

            eventosPorMinuto = rowsPorMin.map(r => ({
                hora: r.hora,
                eventos: Number(r.eventos),
                errores: Number(r.errores)
            }));

            if (eventosPorMinuto.length === 0) {
                eventosPorMinuto = [{ hora: '--', eventos: 0, errores: 0 }];
            }

            // Conflictos por tipo (combinando ambos motores)
            try {
                const [rowsConfTipoMysql] = await conexMysql.execute(`
                    SELECT tabla_afectada AS tipo, COUNT(*) AS total
                    FROM bitacora_replicacion
                    WHERE estado_replicacion = 'CONFLICTO'
                    GROUP BY tabla_afectada
                `);
                let mapa = {};
                rowsConfTipoMysql.forEach(r => { mapa[r.tipo] = (mapa[r.tipo] || 0) + Number(r.total); });

                if (conexOracle) {
                    const resultConfTipoOra = await conexOracle.execute(`
                        SELECT tabla_afectada AS tipo, COUNT(*) AS total
                        FROM rutasur.bitacora_replicacion
                        WHERE estado_replicacion = 'CONFLICTO'
                        GROUP BY tabla_afectada
                    `);
                    resultConfTipoOra.rows.forEach(r => {
                        const tipo = r.TIPO ?? r.tipo;
                        mapa[tipo] = (mapa[tipo] || 0) + Number(r.TOTAL ?? r.total ?? 0);
                    });
                }

                conflictosPorTipo = Object.keys(mapa).map(k => ({ tipo: k || 'Desconocido', total: mapa[k] })).sort((a, b) => b.total - a.total);
                if (conflictosPorTipo.length === 0) {
                    conflictosPorTipo = [{ tipo: 'Sin conflictos', total: 0 }];
                }
            } catch (e) {
                console.error("Error conflictosPorTipo:", e.message);
            }

            //Ultima sincronizacion por tabla
            const [rowsUltPorTabla] = await conexMysql.execute(`
                SELECT
                tabla_afectada AS tabla,
                nodo_origen AS direccion,
                MAX(fecha_aplicacion) AS ultima
                FROM bitacora_replicacion
                WHERE estado_replicacion = 'APLICADO'
                GROUP BY tabla_afectada, nodo_origen
                ORDER BY ultima DESC`);
            ultimaSincronizacionPorTabla = rowsUltPorTabla.map(r => ({
                tabla: r.tabla,
                direccion: r.direccion,
                ultima: r.ultima ? new Date(r.ultima).toISOString() : null
            }));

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
                if (tablaConMasErrores === 'N/A') {
                    tablaConMasErrores = rowsTablaErr[0].tabla_afectada;
                }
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
        console.log('[getIndicadores] Resultados:', {
            conflictos,
            dlq,
            tablaConMasErrores,
            conflictosPorTipo,
            eventosPorMinuto: eventosPorMinuto.length,
            ultimaSincronizacionPorTabla: ultimaSincronizacionPorTabla.length
        });

        res.json({
            conexionOracle: statusOracle,
            conexionMysql: statusMysql,
            pendientesOracle: pendOracle,
            pendientesMysql: pendMysql,
            retraso: retraso,
            conflictos: conflictos,
            dlq: dlq,
            jobsActivos: jobsActivos,
            jobsUltimaEjecucion: jobsUltimaEjecucion ? new Date(jobsUltimaEjecucion).toISOString() : null,
            ultimaReconciliacion: ultimaISO,
            ultimaReconciliacionResultado: ultimaReconciliacionResultado,
            tablaConMasErrores: tablaConMasErrores,
            porcentajeExito: porcentajeExito,
            tiempoPromedio: tiempoPromedio,
            eventosPorMinuto: eventosPorMinuto,
            conflictosPorTipo: conflictosPorTipo,
            ultimaSincronizacionPorTabla: ultimaSincronizacionPorTabla
        });
    }
    catch (error) {
        res.status(500).json({ error: error.message });
    }
    finally {
        if (conexOracle) await conexOracle.close();
        if (conexMysql) await conexMysql.end();
    }
    ultimaReconciliacionResultado = (conflictos > 0 || dlq > 0) ? 'FALLIDO' : 'EXITOSO';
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
        if (accion === 'REPROCESAR_DLQ') {
            try {
                conexMysql = await getMySQLConnection();
                const [rows] = await conexMysql.execute(
                    `SELECT id_evento FROM bitacora_replicacion WHERE id_evento = ? AND estado_replicacion = 'DLQ'`,
                    [id_evento]
                );
                if (rows.length > 0) {
                    try {
                        await conexMysql.execute(`CALL replicador.prc_reprocesar_dlq_mysql(?)`, [id_evento]);
                    } catch (procError) {
                        await conexMysql.execute(
                            `UPDATE bitacora_replicacion 
                             SET estado_replicacion = 'PENDIENTE', intentos_replicacion = 0,
                                 mensaje_error = NULL, proximo_intento = NULL
                             WHERE id_evento = ? AND estado_replicacion = 'DLQ'`,
                            [id_evento]
                        );
                    }
                    return res.json({ success: true, message: `Evento ${id_evento} reprocesado desde DLQ (MySQL).` });
                }
            } catch (e) {
                console.error("Error reprocesando en MySQL:", e.message);
            } finally {
                if (conexMysql) { await conexMysql.end(); conexMysql = null; }
            }

            try {
                conexOra = await getOracleConnection();
                const result = await conexOra.execute(
                    `SELECT id_evento FROM rutasur.bitacora_replicacion WHERE id_evento = :id AND estado_replicacion = 'DLQ'`,
                    { id: id_evento }
                );
                if (result.rows.length > 0) {
                    try {
                        await conexOra.execute(
                            `BEGIN rutasur.prc_reprocesar_dlq(:id); END;`,
                            { id: id_evento },
                            { autoCommit: true }
                        );
                        return res.json({ success: true, message: `Evento ${id_evento} reprocesado desde DLQ (Oracle).` });
                    } catch (procErr) {
                        if (procErr.message && procErr.message.includes('ORA-20201')) {
                            return res.status(404).json({ success: false, message: 'El evento ya no está en DLQ (Oracle).' });
                        }
                        throw procErr;
                    }
                }
            } catch (e) {
                console.error("Error reprocesando en Oracle:", e.message);
            } finally {
                if (conexOra) { await conexOra.close(); conexOra = null; }
            }

            return res.status(404).json({ success: false, message: 'Evento no encontrado en DLQ de ningún motor.' });
        }

        if (accion === 'RESOLVER_CONFLICTO_ORACLE' || accion === 'RESOLVER_CONFLICTO_MYSQL') {
            const esOracle = accion === 'RESOLVER_CONFLICTO_ORACLE';
            const nuevoEstado = esOracle ? 'PENDIENTE' : 'DESCARTADO';
            const mensaje = esOracle ? 'Resuelto manualmente: Gana Oracle' : 'Resuelto manualmente: Gana MySQL';

            try {
                conexMysql = await getMySQLConnection();
                const [rows] = await conexMysql.execute(
                    `SELECT id_evento FROM bitacora_replicacion WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'`,
                    [id_evento]
                );
                if (rows.length > 0) {
                    if (esOracle) {
                        // Usar el procedimiento de DLQ (debería poner PENDIENTE)
                        try {
                            await conexMysql.execute(`CALL replicador.prc_reprocesar_dlq_mysql(?)`, [id_evento]);
                        } catch (procErr) {
                            console.warn("Procedimiento MySQL falló, haciendo UPDATE directo:", procErr.message);
                            await conexMysql.execute(
                                `UPDATE bitacora_replicacion 
                         SET estado_replicacion = 'PENDIENTE', mensaje_error = ?
                         WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'`,
                                [mensaje, id_evento]
                            );
                        }
                    } else {
                        await conexMysql.execute(
                            `UPDATE bitacora_replicacion 
                     SET estado_replicacion = 'DESCARTADO', mensaje_error = ?
                     WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'`,
                            [mensaje, id_evento]
                        );
                    }
                    return res.json({
                        success: true,
                        message: `Conflicto ${id_evento} resuelto en MySQL. ${esOracle ? 'Se aplicará versión de Oracle.' : 'Se mantiene versión de MySQL.'}`
                    });
                }
            } catch (e) {
                console.error("Error conflicto MySQL:", e.message);
            } finally {
                if (conexMysql) { await conexMysql.end(); conexMysql = null; }
            }

            try {
                conexOra = await getOracleConnection();
                const result = await conexOra.execute(
                    `SELECT id_evento FROM rutasur.bitacora_replicacion WHERE id_evento = :id AND estado_replicacion = 'CONFLICTO'`,
                    { id: id_evento }
                );
                if (result.rows.length > 0) {
                    if (esOracle) {
                        try {
                            await conexOra.execute(
                                `BEGIN rutasur.prc_reprocesar_dlq(:id); END;`,
                                { id: id_evento },
                                { autoCommit: true }
                            );
                            return res.json({
                                success: true,
                                message: `Conflicto ${id_evento} resuelto en Oracle con prc_reprocesar_dlq (PENDIENTE).`
                            });
                        } catch (procErr) {
                            if (procErr.message && procErr.message.includes('ORA-20201')) {
                                return res.status(404).json({ success: false, message: 'El evento ya no está en CONFLICTO (Oracle).' });
                            }
                            console.error("Error con procedimiento Oracle:", procErr.message);
                            return res.status(500).json({
                                success: false,
                                message: 'El procedimiento de Oracle no pudo resolver el conflicto: ' + procErr.message
                            });
                        }
                    } else {
                        return res.status(403).json({
                            success: false,
                            message: 'El conflicto está en Oracle y el usuario dashboard es solo lectura.'
                        });
                    }
                }
            } catch (e) {
                console.error("Error conflicto Oracle:", e.message);
            } finally {
                if (conexOra) { await conexOra.close(); conexOra = null; }
            }

            return res.status(404).json({
                success: false,
                message: 'Conflicto no encontrado en ningún motor.'
            });
        }

        return res.status(400).json({ success: false, message: 'Acción no válida' });
    } catch (error) {
        console.error("Error en enviarComando:", error);
        return res.status(500).json({ success: false, error: error.message });
    } finally {
        if (conexMysql) await conexMysql.end();
        if (conexOra) await conexOra.close();
    }
};


module.exports = { getIndicadores, getEventos, enviarComando };