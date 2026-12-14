const express = require('express');
const router = express.Router();
const dashboardController = require('../controllers/dashboard');

//Rutas de consulta
router.get('/indicadores', dashboardController.getIndicadores);
router.get('/eventos', dashboardController.getEventos);

//Rutas de accion
router.post('/comando', dashboardController.enviarComando);

module.exports=router;