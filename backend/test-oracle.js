require('dotenv').config();
const oracledb = require('oracledb');
oracledb.outFormat = oracledb.OUT_FORMAT_OBJECT;

async function testOracle() {
    let conn;
    try {
        conn = await oracledb.getConnection({
            user: process.env.ORA_USER,
            password: process.env.ORA_PASSWORD,
            connectString: process.env.ORA_CONNECT_STRING
        });
        console.log("✅ Conexión a Oracle exitosa como:", process.env.ORA_USER);

        // Probamos leer las tablas autorizadas
        const tablas = [
            'rutasur.bitacora_replicacion',
            'rutasur.eventos_aplicados',
            'rutasur.log_replicacion',
            'rutasur.parametros_replicacion',
            'rutasur.mapeo_replicacion'
        ];

        for (const tabla of tablas) {
            try {
                const result = await conn.execute(`SELECT COUNT(*) AS total FROM ${tabla}`);
                console.log(`  ✅ ${tabla}:`, result.rows[0]); // <-- Imprime el objeto completo
            } catch (e) {
                console.log(`  ❌ ${tabla}: ${e.message}`);
            }
        }
        // Imprimir un registro real para ver los nombres de las columnas
        const result = await conn.execute(`SELECT * FROM rutasur.bitacora_replicacion WHERE ROWNUM <= 1`);
        console.log("Muestra de columnas:", result.rows[0]);
    } catch (err) {
        console.error("❌ Error de conexión:", err.message);
    } finally {
        if (conn) await conn.close();
    }
}

testOracle();