const { getOracleConnection, getMySQLConnection } = require('../config/db');

//Obtener indicadores
const getIndicadores = async (req, res) => {
    //const conexion = await getOracleConnection();
    //ES NECESARIA LA VISTA DE INDICADORES
    //const resultado = await conexion.execute('SELECT * FROM vista_indicadores');
    res.json({
        conexionOracle: 'ONLINE', 
        conexionMysql: 'ONLINE',
        pendientesOracle: 15,
        pendientesMysql: 5,
        retraso: '5',
        conflictos: 10,
        dql: 0,
        ultimaReconsiliacion: '2026-12-01 20:00:00'
    });
};


//Obtener ultimos eventos
const getEventos = async (req, res) => {
    //Query a la bitacora
};

//Comando de resolucion (Conflicto o DLQ)
const enviarComando = async (req, res) => {
    const { accion, parametros } = req.body;
    try{

    } 
    catch (error) {
        res.status(500).json({ success: false, error: error.message});
    }
};

module.exports = { getIndicadores, getEventos, enviarComando };