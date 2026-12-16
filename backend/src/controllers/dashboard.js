const { getOracleConnection, getMySQLConnection } = require('../config/db');
const oracledb = require('oracledb');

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

    let retrasoDetalle = { oracle: 0, mysql: 0, max: 0 };

    try {
        //Probar conexion a Oracle y contar registros pendientes
        try {
            conexOracle = await getOracleConnection();
            statusOracle = 'ONLINE';
            const resultOra = await conexOracle.execute(
                `SELECT COUNT(*) AS total FROM rutasur.bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`
            );
            pendOracle = resultOra.rows[0].TOTAL ?? resultOra.rows[0].total ?? 0;

            //Jobs activos
            try {
                const resultJobs = await conexOracle.execute(
                    `SELECT COUNT(*) AS total FROM rutasur.v_estado_jobs WHERE enabled = 'TRUE'`
                );
                jobsActivos = resultJobs.rows[0].TOTAL || 0;
                const resultJobsUlt = await conexOracle.execute(
                    `SELECT MAX(last_start_date) AS ultima FROM rutasur.v_estado_jobs WHERE enabled = 'TRUE'`
                );
                jobsUltimaEjecucion = resultJobsUlt.rows[0].ULTIMA || null;
            } catch (e) {
                console.error("Error jobs v_estado_jobs:", e.message);
            }
            //Eventos en conflicto
            const resultConfOra = await conexOracle.execute(
                `SELECT COUNT(*) AS total FROM rutasur.conflictos_replicacion WHERE estado = 'PENDIENTE'`
            );
            conflictos = resultConfOra.rows[0].TOTAL || 0;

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

            try {
                const resultLagOra = await conexOracle.execute(`
                    SELECT MIN(fecha_hora_utc) AS mas_antiguo 
                    FROM rutasur.bitacora_replicacion 
                    WHERE estado_replicacion = 'PENDIENTE'
                `);
                const masAntiguoOra = resultLagOra.rows[0].MAS_ANTIGUO;
                if (masAntiguoOra) {
                    const diffOra = Math.round((new Date() - new Date(masAntiguoOra)) / 1000);
                    retrasoDetalle.oracle = diffOra > 0 ? diffOra : 0;
                }
            } catch (e) {
                console.error("Error calculando lag: ", e.message);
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
            const [rowsPorDia] = await conexMysql.execute(`SELECT
                DATE_FORMAT(fecha_hora_utc, '%Y-%m-%d') AS dia,
                COUNT(CASE WHEN estado_replicacion = 'APLICADO' THEN 1 END) AS eventos,
                COUNT(CASE WHEN estado_replicacion IN ('ERROR', 'DLQ') THEN 1 END) AS errores
                FROM bitacora_replicacion
                WHERE fecha_hora_utc >= DATE_SUB(UTC_TIMESTAMP(), INTERVAL 7 DAY)
                GROUP BY DATE_FORMAT(fecha_hora_utc, '%Y-%m-%d')
                ORDER BY dia`);

            eventosPorMinuto = rowsPorDia.map(r => ({
                dia: r.dia,
                eventos: Number(r.eventos),
                errores: Number(r.errores)
            }));

            if (eventosPorMinuto.length === 0) {
                eventosPorMinuto = [{ dia: '--', eventos: 0, errores: 0 }];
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
            const [rowsLag] = await conexMysql.execute(
                `SELECT TIMESTAMPDIFF(SECOND, MIN(fecha_hora_utc), UTC_TIMESTAMP()) AS lag_segundos 
                FROM bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`
            );
            retrasoDetalle.mysql = rowsLag[0].lag_segundos || 0;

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

        } catch (e) {
            console.error("Fallo MySql: ", e.message);
        }
        try {
            const resultConfTipoOra = await conexOracle.execute(`
                    SELECT tabla AS tipo, COUNT(*) AS total
                    FROM rutasur.conflictos_replicacion
                    WHERE estado = 'PENDIENTE'
                    GROUP BY tabla
                    ORDER BY total DESC
                `);
            conflictosPorTipo = resultConfTipoOra.rows.map(r => ({
                tipo: r.TIPO || 'Desconocido',
                total: Number(r.TOTAL) || 0
            }));
            if (conflictosPorTipo.length === 0) {
                conflictosPorTipo = [{ tipo: 'Sin conflictos', total: 0 }];
            }
        } catch (e) {
            console.error("Error conflictosPorTipo:", e.message);
        }
        try {
            const resultRec = await conexOracle.execute(`
                SELECT id_reconciliacion, estado,
                       TO_CHAR(fecha_fin_utc, 'YYYY-MM-DD"T"HH24:MI:SS') AS fecha_fin,
                       diferencias, justificadas
                FROM rutasur.reconciliacion_replicacion
                ORDER BY fecha_inicio_utc DESC
                FETCH FIRST 1 ROWS ONLY
            `);
            if (resultRec.rows.length > 0) {
                const rec = resultRec.rows[0];
                ultimaISO = rec.FECHA_FIN || 'N/A';
                ultimaReconciliacionResultado = rec.ESTADO || 'N/A';
            } else {
                ultimaISO = 'N/A';
                ultimaReconciliacionResultado = 'N/A';
            }
        } catch (e) {
            console.error("Error leyendo última reconciliación:", e.message);
        }
        console.log('[getIndicadores] Resultados:', {
            conflictos,
            dlq,
            tablaConMasErrores,
            conflictosPorTipo,
            eventosPorMinuto: eventosPorMinuto.length,
            ultimaSincronizacionPorTabla: ultimaSincronizacionPorTabla.length
        });
        retrasoDetalle.max = Math.max(retrasoDetalle.oracle, retrasoDetalle.mysql);
        retraso = retrasoDetalle.max;
        if (retraso === 0) {
            const [rowsUltimaAplicada] = await conexMysql.execute(`
                SELECT MAX(fecha_aplicacion) AS ultima FROM bitacora_replicacion 
                WHERE estado_replicacion = 'APLICADO'
            `);
            const ultima = rowsUltimaAplicada[0].ultima;
            if (ultima) {
                const diff = Math.round((new Date() - new Date(ultima)) / 1000);
                retraso = diff > 0 ? diff : 0;
            }
        }
        res.json({
            conexionOracle: statusOracle,
            conexionMysql: statusMysql,
            pendientesOracle: pendOracle,
            pendientesMysql: pendMysql,
            retraso: retraso,
            retrasoOracle: retrasoDetalle.oracle,
            retrasoMysql: retrasoDetalle.mysql,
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
};


//Obtener ultimos eventos
const getEventos = async (req, res) => {
    let eventos = [];
    const { tabla, estado, origen, limit, fechaDesde, fechaHasta } = req.query;
    const hayFiltro = !!(tabla || estado || origen || fechaDesde || fechaHasta);

    try {
        const [resMysql, resOra] = await Promise.allSettled([
            (async () => {
                const conn = await getMySQLConnection();
                try {
                    const [rows] = await conn.execute(
                        `SELECT id_evento, tabla_afectada, nodo_origen, tipo_operacion, 
                                estado_replicacion, fecha_hora_utc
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
                    const result = await conn.execute(`
                        SELECT e.id_evento, e.tabla_afectada, e.nodo_origen, e.tipo_operacion,
                            e.estado_replicacion, e.fecha_hora_utc,
                            c.id_conflicto,
                            a.estado AS estado_accion
                        FROM rutasur.bitacora_replicacion e
                        LEFT JOIN rutasur.conflictos_replicacion c
                            ON c.id_evento = e.id_evento AND c.estado = 'PENDIENTE'
                        LEFT JOIN (
                            SELECT id_conflicto, estado
                            FROM rutasur.acciones_operador
                            WHERE tipo_accion = 'RESOLVER_CONFLICTO'
                            AND estado IN ('PENDIENTE', 'EN_PROCESO')
                        ) a ON a.id_conflicto = c.id_conflicto
                        WHERE e.estado_replicacion <> 'CONFLICTO'
                        OR (e.estado_replicacion = 'CONFLICTO' AND c.id_conflicto IS NOT NULL)
                        ORDER BY e.orden_evento DESC
                    `);

                    return result.rows.map(r => ({
                        id_evento: r.ID_EVENTO,
                        tabla_afectada: r.TABLA_AFECTADA,
                        nodo_origen: r.NODO_ORIGEN,
                        tipo_operacion: r.TIPO_OPERACION,
                        estado_replicacion: r.ESTADO_REPLICACION,
                        fecha_hora_utc: r.FECHA_HORA_UTC,
                        id_conflicto: r.ID_CONFLICTO,
                        estado_accion: r.ESTADO_ACCION
                    }));
                } finally {
                    await conn.close();
                }
            })()
        ]);

        if (resMysql.status === 'fulfilled') eventos = eventos.concat(resMysql.value);
        if (resOra.status === 'fulfilled') eventos = eventos.concat(resOra.value);

        const mapaEventos = new Map();
        for (const ev of eventos) {
            const key = ev.id_evento;
            if (!mapaEventos.has(key)) {
                let estadoVisual = (ev.estado_replicacion || '').toUpperCase();
                if (ev.estado_accion) {
                    if (ev.estado_accion === 'PENDIENTE') estadoVisual = 'ENCOLADO';
                    else if (ev.estado_accion === 'EN_PROCESO') estadoVisual = 'EN_PROCESO';
                }
                mapaEventos.set(key, {
                    id_evento: ev.id_evento,
                    tabla_afectada: ev.tabla_afectada,
                    nodo_origen: ev.nodo_origen,
                    tipo_operacion: ev.tipo_operacion,
                    estado_replicacion: ev.estado_replicacion,
                    estado_visual: estadoVisual,
                    fecha_hora_utc: ev.fecha_hora_utc,
                    id_conflicto: ev.id_conflicto
                });
            }
        }

        let normalizados = Array.from(mapaEventos.values());

        //Filtros
        if (tabla) {
            normalizados = normalizados.filter(e =>
                (e.tabla_afectada || '').toLowerCase().includes(tabla.toLowerCase())
            );
        }
        if (estado) {
            normalizados = normalizados.filter(e =>
                (e.estado_visual || e.estado_replicacion || '').toUpperCase() === estado.toUpperCase()
            );
        }
        if (origen) {
            normalizados = normalizados.filter(e =>
                (e.nodo_origen || '').toUpperCase() === origen.toUpperCase()
            );
        }

        if (fechaDesde) {
            const desde = new Date(fechaDesde + 'T00:00:00Z');
            normalizados = normalizados.filter(e => new Date(e.fecha_hora_utc) >= desde);
        }

        if (fechaHasta) {
            const hasta = new Date(fechaHasta + 'T23:59:59Z');
            normalizados = normalizados.filter(e => new Date(e.fecha_hora_utc) <= hasta);
        }
        normalizados.sort((a, b) => new Date(b.fecha_hora_utc) - new Date(a.fecha_hora_utc));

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
    const { accion, id_evento, id_conflicto, resolucion, datos_json, comentario } = req.body;
    let conexOra = null;

    try {
        conexOra = await getOracleConnection();
        let tipoAccion = null;
        if (accion === 'REPROCESAR_DLQ') {
            tipoAccion = 'REPROCESAR_DLQ';
        } else if (accion === 'RESOLVER_CONFLICTO_ORACLE' || accion === 'RESOLVER_CONFLICTO_MYSQL' || accion === 'RESOLVER_CONFLICTO_EDITADA') {
            tipoAccion = 'RESOLVER_CONFLICTO';
        } else if (accion === 'RECONCILIAR') {
            tipoAccion = 'RECONCILIAR';
        } else {
            return res.status(400).json({ success: false, message: 'Acción no válida' });
        }

        const sql = `
            INSERT INTO rutasur.acciones_operador 
                (usuario_web, tipo_accion, id_evento, id_conflicto, resolucion, datos_json, comentario)
            VALUES 
                (:usuario, :tipo, :id_evento, :id_conflicto, :resolucion, :datos_json, :comentario)
            RETURNING id_accion INTO :id_accion
        `;

        const binds = {
            usuario: req.usuario?.username || 'dashboard_web',
            tipo: tipoAccion,
            id_evento: accion === 'REPROCESAR_DLQ' ? id_evento : null,
            id_conflicto: (tipoAccion === 'RESOLVER_CONFLICTO') ? (id_conflicto || id_evento) : null,
            resolucion: accion === 'RESOLVER_CONFLICTO_ORACLE' ? 'ORIGEN'
                : accion === 'RESOLVER_CONFLICTO_MYSQL' ? 'DESTINO'
                    : accion === 'RESOLVER_CONFLICTO_EDITADA' ? 'EDITADA'
                        : null,
            datos_json: accion === 'RESOLVER_CONFLICTO_EDITADA' ? (typeof datos_json === 'string' ? datos_json : JSON.stringify(datos_json)) : null,
            comentario: comentario || null,
            id_accion: { dir: oracledb.BIND_OUT, type: oracledb.NUMBER }
        };

        const result = await conexOra.execute(sql, binds, { autoCommit: true });
        const idAccion = result.outBinds.id_accion[0];

        return res.json({
            success: true,
            id_accion: idAccion,
            message: `Acción encolada (ID ${idAccion}). Se procesará en ~30 segundos.`
        });

    } catch (error) {
        console.error("Error en enviarComando:", error);
        return res.status(500).json({ success: false, error: error.message });
    } finally {
        if (conexOra) await conexOra.close();
    }
};

const getEstadoAccion = async (req, res) => {
    const { id } = req.params;
    let conexOra = null;
    try {
        conexOra = await getOracleConnection();
        const result = await conexOra.execute(
            `SELECT id_accion, tipo_accion, estado, resultado,
                    TO_CHAR(fecha_solicitud_utc, 'YYYY-MM-DD"T"HH24:MI:SS') AS fecha_solicitud,
                    TO_CHAR(fecha_proceso_utc, 'YYYY-MM-DD"T"HH24:MI:SS') AS fecha_proceso
             FROM rutasur.acciones_operador 
             WHERE id_accion = :id`,
            { id: parseInt(id) }
        );
        if (result.rows.length === 0) {
            return res.status(404).json({ error: 'Acción no encontrada' });
        }
        const row = result.rows[0];
        res.json({
            id_accion: row.ID_ACCION,
            tipo_accion: row.TIPO_ACCION,
            estado: row.ESTADO,
            resultado: row.RESULTADO,
            fecha_solicitud: row.FECHA_SOLICITUD,
            fecha_proceso: row.FECHA_PROCESO
        });
    } catch (error) {
        res.status(500).json({ error: error.message });
    } finally {
        if (conexOra) await conexOra.close();
    }
};

module.exports = { getIndicadores, getEventos, enviarComando, getEstadoAccion };