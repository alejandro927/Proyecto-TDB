require('dotenv').config();

const login = async (req, res) => {
    const {username,password} = req.body;
    //Validacion basica
    if (!username || !password) {
        return res.status(400).json({ success: false, message: 'Usuario y contraseña son requeridos'});
    }
    try {
        //Validar usuario de prueba
        if (username === process.env.DASHBOARD_TEST_USER && password === process.env.DASHBOARD_TEST_PASS) {
            return res.json({
                success: true,
                usuario: {
                    id: 0,
                    username: username,
                    rol: process.env.DASHBOARD_TEST_ROL || 'operador',
                    nombre: 'USUARIO DE PRUEBAS'
                }
            });
        }

        //Validar usuario operador
        if (username === process.env.DASHBOARD_OPERATOR_USER && password === process.env.DASHBOARD_OPERATOR_PASS) {
            return res.json({
                success: true,
                usuario: {
                    id: 1,
                    username: username,
                    rol: 'operador',
                    nombre: 'OPERADOR DEL SISTEMA'
                }
            });
        }

        
        //Validar usuario auditor
        if (username === process.env.DASHBOARD_AUDITOR_USER && password === process.env.DASHBOARD_AUDITOR_PASS) {
            return res.json({
                success: true,
                usuario: {
                    id: 2,
                    username: username,
                    rol: 'auditor',
                    nombre: 'AUDITOR DEL SISTEMA'
                }
            });
        }
        //Si no coincide ninguno
        return res.status(401).json({ success: false, message: 'Credenciales invalidas' });
    } catch (error) {
        console.error("Error en login: ", error);
        return res.status(500).json({ success: false, message: 'Error interno del servidor'});
    }
};

module.exports = { login };