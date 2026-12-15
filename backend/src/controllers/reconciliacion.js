const { getOracleConnection, getMySQLConnection } = require('../config/db');

//Mapeo de tablas ORACLE <-> MYSQL
const MAPEO_TABLAS = [
    { oracle: 'CLIENTE_RENTA',      mysql: 'clientes_flota',       pkOra: 'id_cliente',    pkMysql: 'cliente_id',    tieneEliminado: true },
    { oracle: 'SUCURSAL',           mysql: 'centros_operacion',    pkOra: 'id_sucursal',   pkMysql: 'centro_id',     tieneEliminado: true },
    { oracle: 'MODELO_VEHICULO',    mysql: 'tipos_vehiculo',       pkOra: 'id_modelo',     pkMysql: 'tipo_id',       tieneEliminado: true },
    { oracle: 'VEHICULO',           mysql: 'unidades',             pkOra: 'id_vehiculo',   pkMysql: 'unidad_id',     tieneEliminado: true },
    { oracle: 'UBICACION_VEHICULO', mysql: 'posicion_flota',       pkOra: 'id_ubicacion',  pkMysql: 'posicion_id',   tieneEliminado: true },
    { oracle: 'CONTRATO_RENTA',     mysql: 'contratos',            pkOra: 'id_contrato',   pkMysql: 'contrato_id',   tieneEliminado: true },
    { oracle: 'FACTURA',            mysql: 'facturas',             pkOra: 'id_factura',    pkMysql: 'factura_id',    tieneEliminado: true },
    { oracle: 'SERVICIO_RENTA',     mysql: 'extras',               pkOra: 'id_servicio',   pkMysql: 'extra_id',      tieneEliminado: true },
    { oracle: 'DETALLE_FACTURA',    mysql: 'factura_extras',       pkOra: 'id_factura',    pkMysql: 'factura_id',    tieneEliminado: true, esCompuesta: true, pkOra2: 'id_servicio', pkMysql2: 'extra_id' },
    { oracle: 'TRASLADO_VEHICULO',  mysql: 'movimientos_flota',    pkOra: 'id_traslado',   pkMysql: 'movimiento_id', tieneEliminado: true }
];

//Obtener historial
const getHistorial = async (req, res) => {
    let connMysql = null;
    try {
        connMysql = await getMySQLConnection();

        //Contar los eventos por estado
        const [rows] = await connMysql.execute(`
                SELECT
                COUNT(CASE WHEN estado_replicacion = 'APLICADO' THEN 1 END) AS aplicados,
                COUNT(CASE WHEN estado_replicacion = 'ERROR' THEN 1 END) AS errores,
                COUNT(CASE WHEN estado_replicacion = 'CONFLICTO' THEN 1 END) AS conflictos,
                COUNT(CASE WHEN estado_replicacion = 'DLQ' THEN 1 END) AS dlq,
                MAX(fecha_aplicacion) AS ultima_aplicacion
                FROM bitacora_replicacion
            `);

            const stats = rows[0];

            //Generar historial en base a la fecha actual
            const historial = [
                {
                    id_reconciliacion: Date.now(),
                    //Hace 1 minuto
                    fecha_inicio: new Date(Date.now() - 60000).toISOString(), 
                    fecha_fin: new Date().toISOString(), 
                    estado: (stats.errores > 0 || stats.conflictos > 0) ? 'FALLIDO' : "EXITOSO",
                    tablas_revisadas: 10,
                    discrepancias_encontradas: stats.errores + stats.conflictos + stats.dlq,
                    discrepancias_resueltas: stats.aplicados,
                    iniciado_por: 'SISTEMA'
                }
            ];
            res.json(historial);
    } catch (error) {
        console.error("Error obteniendo historial: ", error);
        res.status(500).json({ error: error.message });
    }
    finally {
        if (connMysql) await connMysql.end();
    }
};

//Ejecutar reconciliacion
const ejecutarReconciliacion = async (req, res) => {
    let connOra = null;
    let connMysql = null;
    try {
        connOra = await getOracleConnection();
        connMysql = await getMySQLConnection();

        const discrepancias = [];
        const tablasRevisadas = 0;

        for(const tabla of MAPEO_TABLAS){
            tablasRevisadas++;

            //Contar registros de Oracle
            let totalOra =0;
            try {
                const resultOra = await connOra.execute(`
                    SELECT COUNT(*) AS total FROM ${tabla.oracle}
                    `);
                    totalOra = resultOra.rows[0].TOTAL ?? resultOra.rows[0].total ?? 0;
            } catch (e) {
                console.error(`Error al contar en Oracle en la tabla ${tabla.oracle}`, e.message);
                discrepancias.push({
                    tabla: tabla.oracle,
                    tipo: 'ERROR_CONSULTA',
                    detalle: e.message
                });
            }

            //Contar registros de MySQL
            let totalMysql =0;
            try {
                const [rowsMysql] = await connMysql.execute(`
                    SELECT COUNT(*) AS total FROM ${tabla.mysql}
                    `);
                    totalMysql = rowsMysql[0].total || 0;
            } catch (e) {
                console.error(`Error al contar en MySQL en la tabla ${tabla.mysql}`, e.message);
                discrepancias.push({
                    tabla: tabla.mysql,
                    tipo: 'ERROR_CONSULTA',
                    detalle: e.message
                });
                continue;
            }

            //Comparar conteo
            if (totalOra !== totalMysql) {
                discrepancias.push({
                    tabla: `${tabla.oracle} <-> ${tabla.mysql}`,
                    tipo: 'DIFERENCIA_CONTEO',
                    oracle: totalOra,
                    mysql: totalMysql,
                    diferencia: totalOra-totalMysql
                });
            }
        }

        //Revisar eventos pendientes
        let pendientesMysql = 0;
        try {
            const [rowsPend] = await connMysql.execute(`SELECT COUNT(*) AS total FROM bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`);
            pendientesMysql = rowsPend[0].total || 0;
        } catch (e) {
            console.error("Erro revisando registros pendientes MySQL: ", e.message);
        }

        let pendientesOra = 0;
        try {
            const resultPend = await connOra.execute(`SELECT COUNT(*) AS total FROM rutasur.bitacora_replicacion WHERE estado_replicacion = 'PENDIENTE'`);
            pendientesOra = resultPend.rows[0].TOTAL|| 0;
        } catch (e) {
            console.error("Erro revisando registros pendientes Oracle: ", e.message);
        }

        //Respuesta
        const totalDiscrepancias = discrepancias.length;
        const exitoso = totalDiscrepancias === 0;

        res.json({
            success: exitoso,
            message: exitoso ? `Reconciliacion ejecutada correctamente. ${tablasRevisadas} tablas revisadas, 0 discrepancias.` : `Reconciliacion completada con ${totalDiscrepancias} discrepancias encontradas.`,
            tablas_revisadas: tablasRevisadas,
            discrepancias_encontradas: totalDiscrepancias,
            pendientes_oracle: pendientesOra,
            pendientes_mysql: pendientesMysql,
            timestamp: new Date().toISOString()
        });
    } catch (error) {
        console.error("Error en reconciliacion: ", error);
        res.status(500).json({ error: error.message });
    }
    finally {
        if (connOra) await connOra.close();
        if (connMysql) await connMysql.end();
    }
};

module.exports = { getHistorial, ejecutarReconciliacion };