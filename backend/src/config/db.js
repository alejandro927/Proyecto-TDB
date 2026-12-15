const oracledb = require('oracledb');
const mysql = require('mysql2/promise')

// Para que Oracle devuelva objetos JSON en lugar de arreglos
oracledb.outFormat = oracledb.OUT_FORMAT_OBJECT;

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
    database: process.env.MYSQL_DATABASE,
    ssl: { 
        rejectUnauthorized: false 
    },
    connectTimeout: 3000
};

//Timeout en ms
const contTimeout = (promesa, ms, mensaje) => {
    return Promise.race([
        promesa,
        new Promise((_, reject) => setTimeout(() => reject(new Error(mensaje)), ms))
    ]);
};

//Funciones de conexion
async function getOracleConnection() {
    try {
        const conn = await contTimeout(
            oracledb.getConnection(configOracle),
            4000,
            'Timeout conectando a Oracle'
        );
        return conn;
    }
    catch (err) {
        console.error("Error al conectar a Oracle: ", err);
        throw err;
    }
}

async function getMySQLConnection() {
    try {
        return await mysql.createConnection(configMysql);
    }
    catch (err) {
        console.error("Error al conectar a MySQL: ", err);
        throw err;
    }
}

module.exports = { getOracleConnection, getMySQLConnection };