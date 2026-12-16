require('dotenv').config();
const express = require('express');
const cors = require('cors');
const apiRouters = require('./src/routes/api');

const app = express();

//Permite que React en el puerto 5173 se conecte
app.use(cors());
//Permite recibir datos en formato JSON
app.use(express.json());

//Ruta de prueba para verificar que funciona
app.get('/', (req, res) => {
    res.send('Backend funcionando correctamente');
});
//Usar rutas propias
app.use('/api', apiRouters);

//Configuracion del puerto
const PORT = process.env.PORT || 5000;
app.listen(PORT, '0.0.0.0', () => {
    console.log(`Servidor backend corriendo en http://localhost:${PORT}`);
});