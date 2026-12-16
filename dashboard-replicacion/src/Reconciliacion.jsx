import React, { useState, useEffect } from 'react';
import { RefreshCw, CheckCircle, XCircle, Clock, Download } from 'lucide-react';
import { fetchHistorialReconciliacion, iniciarReconciliacion, fetchEstadoAccion } from './services/api';
import { tienePermiso } from './utils/permisos';
import { exportarCSV } from './utils/exportCsv';

export default function Reconciliacion({ rol }) {
    const puedeReconciliar = tienePermiso(rol, 'ejecutarReconciliacion');
    const [historial, setHistorial] = useState([]);
    const [ejecutando, setEjecutando] = useState(false);
    const [ultimaReconciliacion, setUltimaReconciliacion] = useState(null);

    const [cargando, setCargando] = useState(true);
    const [error, setError] = useState(null);

    //Cargar datos del backend
    const cargarHistorial = async () => {
        setCargando(true);
        setError(null);
        try {
            const data = await fetchHistorialReconciliacion();
            setHistorial(data);
            if (data.length > 0) {
                setUltimaReconciliacion(data[0]);
            }
        } catch (err) {
            console.warn("Backend no disponible o ruta no implementada. Usando datos de respaldo.", err);
            setHistorial(historialRespaldo);
            setUltimaReconciliacion(historialRespaldo[0]);
            setError("No se pudo conectar al servidor. Mostrando datos de prueba");
        }
        finally {
            setCargando(false);
        }
    };

    useEffect(() => {
        cargarHistorial();
    }, []);


    const handleReconciliar = async () => {
        if (!puedeReconciliar) return;
        setEjecutando(true);
        try {
            const res = await iniciarReconciliacion();
            if (res.success && res.id_accion) {
                alert(`Reconciliación encolada (ID ${res.id_accion}). Esperando...`);
                
                let intentos = 0;
                const interval = setInterval(async () => {
                    try {
                        const estado = await fetchEstadoAccion(res.id_accion);
                        if (estado.estado === 'HECHA') {
                            clearInterval(interval);
                            alert(`${estado.resultado || 'Reconciliación completada'}`);
                            await cargarHistorial();
                            setEjecutando(false);
                        } else if (estado.estado === 'ERROR') {
                            clearInterval(interval);
                            alert(`Error: ${estado.resultado} || 'Error desconocido'`);
                            setEjecutando(false);
                        }
                    } catch (err) {
                        console.error('Error consultando estado:', err);
                    }
                    intentos++;
                    if (intentos > 24) {
                        clearInterval(interval);
                        alert('Tiempo de espera agotado.');
                        setEjecutando(false);
                    }
                }, 5000);
            }
        } catch (err) {
            alert(`Error al encolar: ${err.message}`);
            setEjecutando(false);
        }
    };

    const handleExportarLog = () => {
        if (!historial || historial.length === 0) {
            alert('No hay historial para exportar');
            return;
        }
        const datos = historial.map(item => ({
            ID: item.id_reconciliacion,
            Inicio: item.fecha_inicio,
            Fin: item.fecha_fin,
            Estado: item.estado,
            Tablas_revisadas: item.tablas_revisadas,
            Discrepancias: item.discrepancias_encontradas,
            Resueltas: item.discrepancias_resueltas,
            Iniciado_Por: item.iniciado_por
        }));
        const fecha = new Date().toISOString().split('T')[0];
        exportarCSV(datos, `historial_reconciliacion_${fecha}.csv`);
    };

    if (cargando) {
        return (
            <div className="p-10 flex flex-col items-center justify-center text-gray-500">
                <RefreshCw className="animate-spin mb-4 text-blue-500" size={32} />
                <p>Cargando historial de reconciliaciones...</p>
            </div>
        );
    }

    return (
        <div className="p-6">
            {/*Cabecera*/}
            <header className="mb-6">
                <h1 className="text-3xl font-bold text-gray-800 flex items-center gap-3">
                    <RefreshCw className="text-blue-500" size={32} />
                    Reconciliacion de Bases de Datos
                </h1>
                <p className="text-gray-500 mt-2">
                    Compara los datos entre ambas bases para asegurar que ambos motores esten perfectamente sincronizados.
                </p>
            </header>
            {error && (
                <div className="mb-4 bg-yellow-50 border border-yellow-200 text-yellow-700 px-4 py-2 rounded-lg text-sm">
                    {error}
                </div>
            )}
            {/*Panel de control*/}
            <div className="grid grid-cols-1 lg:grid-cols-3 gap-6 mb-8">
                <div className="bg-white p-6 rounded-xl shadow-sm border border-gray-100 lg:col-span-2 flex flex-col justify-center items-center text-center">
                    <div className="w-20 h-20 bg-blue-100 text-blue-600 rounded-full flex items-center justify-center mb-4">
                        <RefreshCw size={40} className={ejecutando ? 'animate-spin' : ''} />
                    </div>
                    <h2 className="text-xl font-bold text-gray-800 mb-2">
                        Ejecutar Reconciliacion Manual
                    </h2>
                    <p className="text-gray-500 mb-6 max-w-md">
                        Lee las tablas de ambos motores, compara los registros y resuelve las discrepancias menores de forma automatica.
                    </p>
                    {puedeReconciliar ? (
                        <button
                            onClick={handleReconciliar}
                            disabled={ejecutando}
                            className={`px-8 py-3 rounded-lg font-bold text-white text-lg shadow-lg transition-all ${ejecutando ? 'bg-gray-400 cursor-not-allowed' : 'bg-blue-600 hover:bg-blue-700 hover:scale-105'
                                }`}
                        >
                            {ejecutando ? 'Reconciliando...' : 'Iniciar Reconciliacion'}
                        </button>
                    ) : (
                        <div className="bg-gray-100 text-gray-500 p-4 rounded-lg text-sm italic">
                            El rol auditor no tiene permiso para ejecutar reconciliaciones.
                        </div>
                    )}
                    {ejecutando && <p className="text-sm text-blue-600 mt-4 animate-pulse"> Comparando registros...</p>}
                </div>
                {/*Ultima reconciliacion*/}
                {ultimaReconciliacion && (
                    <div className="bg-white p-6 rounded-xl shadow-sm border border-gray-100 flex flex-col">
                        <h3 className="font-semibold text-gray-700 mb-4 flex items-center gap-2">
                            <Clock size={18} /> Ultima Reconciliacion
                        </h3>
                        <div className={`p-4 rounded-lg border-2 text-center mb-4 ${ultimaReconciliacion.estado === 'EXITOSO' ? 'border-green-500 bg-green-50' : 'border-red-500 bg-red-50'
                            }`}>
                            {ultimaReconciliacion.estado === 'EXITOSO' ? (<CheckCircle size={48} className="text-green-500 mx-auto mb-2" />) : (<XCircle size={48} className="text-red-500 mx-auto mb-2" />)}
                            <p className="font-bold text-gray-800 text-lg">{ultimaReconciliacion.estado}</p>
                            <p className="text-sm text-gray-500">{new Date(ultimaReconciliacion.fecha_fin).toLocaleString('es-HN', {timeZone: 'America/Tegucigalpa'})}</p>
                        </div>
                        <ul className="text-sm text-gray-600 space-y-2">
                            <li className="flex justify-between border-b pb-1">
                                <span>Tablas Revisadas</span>
                                <span className="font-bold">{ultimaReconciliacion.tablas_revisadas}</span>
                            </li>
                            <li className="flex justify-between border-b pb-1">
                                <span>
                                    Discrepancias:
                                </span>
                                <span className="font-bold text-yellow-600">{ultimaReconciliacion.discrepancias_encontradas}</span>
                            </li>
                            <li className="flex justify-between">
                                <span>
                                    Resueltas:
                                </span>
                                <span className="font-bold text-yellow-600">{ultimaReconciliacion.discrepancias_resueltas}</span>
                            </li>
                        </ul>
                    </div>
                )}
            </div>
            {/*Historial reconciliacion*/}
            <div className="bg-white rounded-xl shadow-sm border border-gray-100 overflow-hidden">
                <div className="p-4 border-b flex justify-between items-center bg-gray-50">
                    <h3 className="font-semibold text-gray-700">
                        Historial de Reconciliaciones
                    </h3>
                    <button onClick={handleExportarLog} className="flex items-center gap-2 text-sm text-gray-600 hover:text-blue-600 font-medium">
                        <Download size={16} /> Exportar Log
                    </button>
                </div>
                <table className="w-full text-left border-collapse">
                    <thead className="bg-white text-gray-600 text-sm">
                        <tr>
                            <th className="py-3 px-4 border-b">ID</th>
                            <th className="py-3 px-4 border-b">Inicio</th>
                            <th className="py-3 px-4 border-b">Fin</th>
                            <th className="py-3 px-4 border-b text-center">Estado</th>
                            <th className="py-3 px-4 border-b text-center">Revisadas</th>
                            <th className="py-3 px-4 border-b text-center">Discrepancias</th>
                            <th className="py-3 px-4 border-b">Iniciado por</th>
                        </tr>
                    </thead>
                    <tbody>
                        {historial.map((item) => (
                            <tr key={item.id_reconciliacion} className="border-b text-sm hover:bg-gray-50">
                                <td className="py-3 px-4 font-mono text-gray-500">#{item.id_reconciliacion}</td>
                                <td className="py-3 px-4">{new Date(item.fecha_inicio).toLocaleString()}</td>
                                <td className="py-3 px-4">{new Date(item.fecha_fin).toLocaleString()}</td>
                                <td className="py-3 px-4 text-center">
                                    <span className={`px-2 py-1 rounded-full text-xs font-bold ${item.estado === 'EXITOSO' ? 'bg-green-100 text-green-700' : 'bg-red-100 text-red-700'}`}>
                                        {item.estado}
                                    </span>
                                </td>
                                <td className="py-3 px-4 text-center font-semibold">
                                    {item.tablas_revisadas}
                                </td>
                                <td className="py-3 px-4 text-center font-semibold text-yellow-600">
                                    {item.discrepancias_encontradas}
                                </td>
                                <td className="py-3 px-4">
                                    <span className={`text-xs font-bold ${item.iniciado_por === 'OPERADOR' ? 'text-blue-600' : 'text-gray-500'}`}>
                                        {item.iniciado_por}
                                    </span>
                                </td>
                            </tr>
                        ))}
                    </tbody>
                </table>
            </div>
        </div>
    );
}