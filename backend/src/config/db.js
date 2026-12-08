const oracledb = require('oracledb');
const mydql = require('mysql2/promise')

//Configurar Oracle
const configOracle = {
    user: process.env.ORA_USER,
    password: process.env.ORA_PASSWORD,
    connectString: process.env.ORA_CONNECT_STRING
};

//Configurar MySQL
const configMysql = {
    host: process.env.MYSQL_HOST,
    user: process.env.MYSQL_USER,
    password: process.env.MYSQL_PASSWORD,
    database: process.env.MYSQL_DATABASE
};

//Funciones de conexion
async function getOracleConnection() {
    try{
        return await oracledb.getConnection(configOracle);
    }
    catch (err) {
        console.error("Error al conectar a Oracle: ", err);
        throw err;
    }
}

async function getMySQLConnection() {
    try{
        return await mysql.createConnection(configMysql);
    }
    catch (err) {
        console.error("Error al conectar a MySQL: ", err);
        throw err;
    }
}

module.exports = { getOracleConnection, getMySQLConnection };