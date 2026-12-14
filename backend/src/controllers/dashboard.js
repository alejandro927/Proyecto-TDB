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

    try {
        //Probar conexion a Oracle y contar registros pendientes
        try {
            conexOracle = await getOracleConnection();
            statusOracle = 'ONLINE';
            const resultOra = await conexOracle.execute(
                `SELECT COUNT(*) AS total FROM bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`
            );
            pendOracle = resultOra.rows[0].TOTAL || 0;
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
            conflictos = rowsConf[0].total;

            //Contar DLQ
            const [rowsDlq] = await conexMysql.execute(
                `SELECT COUNT(*) AS total FROM bitacora_replicacion WHERE estado_replicacion = 'DLQ'`
            );
            dlq = rowsDlq[0].total;
        } catch (e) {
            console.error("Fallo MySql: ", e.message);
        }
        res.json({
            conexionOracle: statusOracle,
            conexionMysql: statusMysql,
            pendientesOracle: pendOracle,
            pendientesMysql: pendMysql,
            retraso: '0',
            conflictos: conflictos,
            dlq: dlq,
            ultimaReconsiliacion: '2026-12-01 20:00:00' //Simulado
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
    try {
        conexMysql = await getMySQLConnection();
        const [rows] = await conexMysql.execute(
            `SELECT id_evento, tabla_afectada, nodo_origen, tipo_operacion, estado_replicacion, fecha_hora_utc
             FROM bitacora_replicacion
             ORDER BY orden_evento 
             DESC LIMIT 10`
        );
        res.json(rows);
    }
    catch (error) {
        res.status(500).json({ error: error.message });
    }
    finally {
        if (conexMysql) await conexMysql.end();
    }
};

//Comando de resolucion (Conflicto o DLQ)
const enviarComando = async (req, res) => {
    const { accion, id_evento, parametros } = req.body;
    let conexMysql = null;
    try {
        conexMysql = await getMySQLConnection();
        if (accion === 'REPROCESAR_DLQ'){
            //El evento vuelve a ser PENDIENTE para que el job lo procese nuevamente
            const query = `UPDATE bitacora_replicacion 
            SET estado_replicacion = 'PENDIENTE',
            intentos_replicacion = 0,
            mensaje_error = NULL
            WHERE id_evento = ? AND estado_replicacion = 'DLQ'
            `;
            const [result] = await conexMysql.execute(query, [id_evento]);
            if (result.affectedRows === 0) {
                res.status(404).json({ success: false, message: 'Evento no encontrado o no esta en DLQ'});
            }
            res.json({ success: true, message: `Evento ${id_evento} re-procesado desde DLQ` });
        }
        else if (accion === 'RESOLVER_CONFLICTO_ORACLE'){
            //Colocar el evento en PENDIENTE con Oracle
            const query = `UPDATE bitacora_replicacion 
            SET estado_replicacion = 'PENDIENTE',
            mensaje_error = 'Conflicto resuelto manualmente ORACLE'
            WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
            `;
            const [result] = await conexMysql.execute(query, [id_evento]);
            if (result.affectedRows === 0) {
                res.status(404).json({ success: false, message: 'Conflicto no encontrado'});
            }
            res.json({ success: true, message: `Conflicto ${id_evento} resuelto manualmente. Se aplicara la version de Oracle` });
        }
        else if (accion === 'RESOLVER_CONFLICTO_MYSQL'){
            //Colocar el evento en PENDIENTE con MySQL
            const query = `UPDATE bitacora_replicacion 
            SET estado_replicacion = 'PENDIENTE',
            mensaje_error = 'Conflicto resuelto manualmente MySQL'
            WHERE id_evento = ? AND estado_replicacion = 'CONFLICTO'
            `;
            const [result] = await conexMysql.execute(query, [id_evento]);
            if (result.affectedRows === 0) {
                res.status(404).json({ success: false, message: 'Conflicto no encontrado'});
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