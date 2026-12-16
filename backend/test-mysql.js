require('dotenv').config();
const mysql = require('mysql2/promise');

async function testMySQL() {
    let conn;
    try {
        conn = await mysql.createConnection({
            host: process.env.MYSQL_HOST,
            user: process.env.MYSQL_USER,
            password: process.env.MYSQL_PASSWORD,
            database: process.env.MYSQL_DATABASE
        });
        console.log("✅ Conexión a MySQL exitosa como:", process.env.MYSQL_USER);

        const tablas = [
            'bitacora_replicacion',
            'eventos_aplicados',
            'clientes_flota',
            'unidades',
            'contratos'
        ];

        for (const tabla of tablas) {
            try {
                const [rows] = await conn.execute(`SELECT COUNT(*) AS total FROM ${tabla}`);
                console.log(`  ✅ ${tabla}: ${rows[0].total} registros`);
            } catch (e) {
                console.log(`  ❌ ${tabla}: ${e.message}`);
            }
        }
    } catch (err) {
        console.error("❌ Error de conexión:", err.message);
    } finally {
        if (conn) await conn.end();
    }
}

testMySQL();