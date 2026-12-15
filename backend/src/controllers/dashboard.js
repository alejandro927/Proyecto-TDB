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

    try {
        //Probar conexion a Oracle y contar registros pendientes
        try {
            conexOracle = await getOracleConnection();
            statusOracle = 'ONLINE';
            const resultOra = await conexOracle.execute(
                `SELECT COUNT(*) AS total FROM rutasur.bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`
            );
            pendOracle = resultOra.rows[0].TOTAL ?? resultOra.rows[0].total ?? 0;
            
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
            const [rowsUltima]  = await conexMysql.execute(
                `SELECT MAX(fecha_aplicacion) AS ultima
                FROM bitacora_replicacion
                WHERE estado_replicacion = 'APLICADO'`
            );
            const ultimaMysql = rowsUltima[0].ultima;
            if (ultimaMysql) {
                const diff = (new Date() - new Date(ultimaMysql)) / 1000;
                if (diff > retraso) retraso = diff;
                if (!ultimaReconciliacion || new Date(ultimaMysql) > new Date(ultimaReconciliacion)){
                    ultimaReconciliacion = ultimaMysql;
                }
            }

        } catch (e) {
            console.error("Fallo MySql: ", e.message);
        }

        //Calcular Jobs activos
        const jobsActivos = 4;
        res.json({
            conexionOracle: statusOracle,
            conexionMysql: statusMysql,
            pendientesOracle: pendOracle,
            pendientesMysql: pendMysql,
            retraso: retraso.toFixed(1),
            conflictos: conflictos,
            dlq: dlq,
            jobsActivos: jobsActivos,
            ultimaReconciliacion: ultimaReconciliacion || 'N/A',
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
    let conexMysql = null;
    let conexOra = null;
    let eventos = [];
    try {
        try {
            //probar con mysql
            conexMysql = await getMySQLConnection();
            const [rows] = await conexMysql.execute(
                `SELECT id_evento, tabla_afectada, nodo_origen, tipo_operacion, estado_replicacion, fecha_hora_utc
             FROM bitacora_replicacion
             ORDER BY orden_evento 
             DESC LIMIT 10`
            );
            eventos = eventos.concat(rows);
        }
        catch (Mysqlerror) {
            console.warn("MySQL no esta disponible. ", Mysqlerror.message);
        }
        try {
            //probar con oracle
            conexOra = await getOracleConnection();
            const result = await conexOra.execute(
                `SELECT id_evento, tabla_afectada, nodo_origen, tipo_operacion, estado_replicacion, fecha_hora_utc
             FROM rutasur.bitacora_replicacion
             ORDER BY orden_evento 
             DESC FETCH FIRST 10 ROWS ONLY`
            );
            eventos = eventos.concat(result.rows);
        }
        catch (Oraerror) {
            console.warn("Oracle no esta disponible. ", Oraerror.message);
        }

        //Ordenar por fecha
        eventos.sort((a, b) => new Date(b.fecha_hora_utc || b.FECHA_HORA_UTC) - new Date(a.fecha_hora_utc || a.FECHA_HORA_UTC));
        eventos = eventos.slice(0, 10);
        res.json(eventos);
    } catch (error) {
        console.error("Error en getEventos:", error);
        res.status(500).json({ error: error.message });
    }
    finally {
        if (conexMysql) await conexMysql.end();
        if (conexOra) await conexOra.close();
    }
};

//Comando de resolucion (Conflicto o DLQ)
const enviarComando = async (req, res) => {
    const { accion, id_evento, parametros } = req.body;
    let conexMysql = null;
    try {
        conexMysql = await getMySQLConnection();
        if (accion === 'REPROCESAR_DLQ') {
            //El evento vuelve a ser PENDIENTE para que el job lo procese nuevamente
            const query = `UPDATE bitacora_replicacion 
            SET estado_replicacion = 'PENDIENTE',
            intentos_replicacion = 0,
            mensaje_error = NULL,
            proximo_intento = NULL
            WHERE id_evento = ? AND estado_replicacion = 'DLQ'
            `;
            const [result] = await conexMysql.execute(query, [id_evento]);
            if (result.affectedRows === 0) {
                res.status(404).json({ success: false, message: 'Evento no encontrado o no esta en DLQ' });
            }
            res.json({ success: true, message: `Evento ${id_evento} re-procesado desde DLQ` });
        }
        else if (accion === 'RESOLVER_CONFLICTO_ORACLE') {
            //Colocar el evento en PENDIENTE con Oracle
            const query = `UPDATE bitacora_replicacion 
            SET estado_replicacion = 'PENDIENTE',
            mensaje_error = 'Conflicto resuelto manualmente ORACLE'
            WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
            `;
            const [result] = await conexMysql.execute(query, [id_evento]);
            if (result.affectedRows === 0) {
                res.status(404).json({ success: false, message: 'Conflicto no encontrado' });
            }
            res.json({ success: true, message: `Conflicto ${id_evento} resuelto manualmente. Se aplicara la version de Oracle` });
        }
        else if (accion === 'RESOLVER_CONFLICTO_MYSQL') {
            //Colocar el evento en PENDIENTE con MySQL
            const query = `UPDATE bitacora_replicacion 
            SET estado_replicacion = 'PENDIENTE',
            mensaje_error = 'Conflicto resuelto manualmente MySQL'
            WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
            `;
            const [result] = await conexMysql.execute(query, [id_evento]);
            if (result.affectedRows === 0) {
                res.status(404).json({ success: false, message: 'Conflicto no encontrado' });
            }
            res.json({ success: true, message: `Conflicto ${id_evento} resuelto manualmente. Se aplicara la version de MySQL` });
        }
        else {
            res.status(400).json({ success: false, message: 'Accion no valida' });
        }
    }
    catch (error) {
        console.error("Error al enviar comando: ", error);
        res.status(500).json({ success: false, error: error.message });
    }
    finally {
        if (conexMysql) await conexMysql.end();
    }
};

module.exports = { getIndicadores, getEventos, enviarComando };