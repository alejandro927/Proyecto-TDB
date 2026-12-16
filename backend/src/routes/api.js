const express = require('express');
const router = express.Router();
const dashboardController = require('../controllers/dashboard');
const conflictosController = require('../controllers/conflictos');
const dlqController = require('../controllers/dlq');
const reconciliacionController = require('../controllers/reconciliacion');
const authController = require('../controllers/auth');

//Dashboard
//Rutas de consulta
router.get('/indicadores', dashboardController.getIndicadores);
router.get('/eventos', dashboardController.getEventos);
router.get('/acciones/:id', dashboardController.getEstadoAccion);

//Comandos generales
router.post('/comando', dashboardController.enviarComando);

//Conflictos
router.get('/conflictos', conflictosController.getConflictos);
router.get('/conflictos/:id', conflictosController.getDetalleConflicto);
router.post('/conflictos/resolver', conflictosController.resolverConflicto);

//DLQ
router.get('/dlq', dlqController.getDLQ);

//Reconciliacion
router.get('/reconciliacion', reconciliacionController.getHistorial);
router.post('/reconciliacion/ejecutar', reconciliacionController.ejecutarReconciliacion);

//Autenticacion
router.post('/login', authController.login);

module.exports=router;