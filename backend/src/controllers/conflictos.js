const { getOracleConnection, getMySQLConnection } = require('../config/db');
const oracledb = require('oracledb');

const getConflictos = async (req, res) => {
    let conexOra = null;
    try {
        conexOra = await getOracleConnection();
        const result = await conexOra.execute(`
            SELECT id_conflicto, 
                   fecha_utc, 
                   direccion, 
                   tabla, 
                   id_registro, 
                   id_evento,
                   tipo, 
                   TO_CHAR(version_origen) AS version_origen_txt,
                   TO_CHAR(version_destino) AS version_destino_txt,
                   regla_aplicada,
                   resultado, 
                   estado, 
                   resolucion, 
                   resuelto_por,
                   TO_CHAR(fecha_resolucion_utc, 'YYYY-MM-DD"T"HH24:MI:SS') AS fecha_resolucion,
                    (SELECT COUNT(*) FROM rutasur.acciones_operador a 
                            WHERE a.id_conflicto = c.id_conflicto 
                            AND a.estado IN ('PENDIENTE', 'EN_PROCESO')) AS acciones_pendientes
                    FROM rutasur.conflictos_replicacion c
                    WHERE c.estado = 'PENDIENTE'
                    AND NOT EXISTS (
                        SELECT 1 FROM rutasur.acciones_operador a
                        WHERE a.id_conflicto = c.id_conflicto 
                            AND a.estado IN ('PENDIENTE', 'EN_PROCESO')
                    )
            ORDER BY fecha_utc DESC
        `);

        const conflictos = result.rows.map(row => {
            let datosOracle = {};
            let datosMysql = {};
            try {
                datosOracle = row.VERSION_ORIGEN_TXT ? JSON.parse(row.VERSION_ORIGEN_TXT) : {};
            } catch (e) { console.warn("Error parseando version_origen:", e.message); }
            try {
                datosMysql = row.VERSION_DESTINO_TXT ? JSON.parse(row.VERSION_DESTINO_TXT) : {};
            } catch (e) { console.warn("Error parseando version_destino:", e.message); }

            return {
                id_conflicto: row.ID_CONFLICTO,
                id_evento: row.ID_EVENTO,
                tabla_afectada: row.TABLA,
                id_registro: row.ID_REGISTRO,
                direccion: row.DIRECCION,
                tipo: row.TIPO,
                fecha_hora_utc: row.FECHA_UTC,
                regla_aplicada: row.REGLA_APLICADA,
                resultado: row.RESULTADO,
                estado: row.ESTADO,
                motor: row.DIRECCION === 'ORA_A_MYSQL' ? 'ORACLE' : 'MYSQL',
                datos_oracle: datosOracle,
                datos_mysql: datosMysql,
                acciones_pendientes: row.ACCIONES_PENDIENTES
            };
        });

        console.log(`[getConflictos] Total: ${conflictos.length}`);
        res.json(conflictos);
    } catch (error) {
        console.error("Error getConflictos:", error);
        res.status(500).json({ error: error.message });
    } finally {
        if (conexOra) await conexOra.close();
    }
};

// Detalle
const getDetalleConflicto = async (req, res) => {
    const { id } = req.params;
    let connMysql = null;
    try {
        connMysql = await getMySQLConnection();
        const [rows] = await connMysql.execute(
            `SELECT * FROM bitacora_replicacion WHERE id_conflicto = ? AND estado_replicacion = 'CONFLICTO'`,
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
    const { id_conflicto, ganador, datos_editados } = req.body;
    let conexOra = null;

    console.log(`[resolverConflicto] Recibido: id_conflicto=${id_conflicto}, ganador=${ganador}`);

    try {
        conexOra = await getOracleConnection();

        const idConflictoNum = parseInt(id_conflicto);
        if (isNaN(idConflictoNum)) {
            console.error("[resolverConflicto] id_conflicto no es válido:", id_conflicto);
            return res.status(400).json({ success: false, message: 'id_conflicto inválido' });
        }

        const check = await conexOra.execute(
            `SELECT id_conflicto, estado FROM rutasur.conflictos_replicacion WHERE id_conflicto = :id`,
            { id: idConflictoNum }
        );

        console.log(`[resolverConflicto] Check conflicto ${idConflictoNum}: ${check.rows.length} filas`);

        if (check.rows.length === 0) {
            return res.status(404).json({ success: false, message: `Conflicto ${idConflictoNum} no encontrado en la BD` });
        }

        if (check.rows[0].ESTADO !== 'PENDIENTE') {
            return res.status(400).json({ success: false, message: `Conflicto ya fue resuelto (estado: ${check.rows[0].ESTADO})` });
        }

        let resolucion = null;
        let datosJson = null;
        if (ganador === 'ORACLE') {
            resolucion = 'ORIGEN';
        } else if (ganador === 'MYSQL') {
            resolucion = 'DESTINO';
        } else if (ganador === 'MANUAL') {
            resolucion = 'EDITADA';
            datosJson = JSON.stringify(datos_editados);
        } else {
            return res.status(400).json({ success: false, message: 'Ganador no válido' });
        }

        const sql = `
            INSERT INTO rutasur.acciones_operador
                (usuario_web, tipo_accion, id_conflicto, resolucion, datos_json, comentario)
            VALUES
                (:usuario, 'RESOLVER_CONFLICTO', :id_conflicto, :resolucion, :datos_json, :comentario)
            RETURNING id_accion INTO :id_accion
        `;

        const binds = {
            usuario: 'dashboard_web',
            id_conflicto: idConflictoNum,
            resolucion: resolucion,
            datos_json: datosJson,
            comentario: null,
            id_accion: { dir: oracledb.BIND_OUT, type: oracledb.NUMBER }
        };

        const result = await conexOra.execute(sql, binds, { autoCommit: true });
        const idAccion = result.outBinds.id_accion[0];

        console.log(`[resolverConflicto] Acción encolada con id_accion=${idAccion}`);

        return res.json({
            success: true,
            id_accion: idAccion,
            message: `Conflicto encolado (ID ${idAccion}). Se resolverá en ~30 segundos.`
        });

    } catch (error) {
        console.error("[resolverConflicto] Error:", error);
        return res.status(500).json({
            success: false,
            message: `Error al resolver conflicto: ${error.message}`,
            error: error.message
        });
    } finally {
        if (conexOra) await conexOra.close();
    }
};

module.exports = { getConflictos, getDetalleConflicto, resolverConflicto };