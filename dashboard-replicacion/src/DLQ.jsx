import React, { useState, useEffect } from 'react';
import { AlertOctagon, Play, Eye, X, RefreshCw } from 'lucide-react';
import { fetchDLQ, reprocesarDLQ } from './services/api';
import { tienePermiso } from './utils/permisos';

// Datos simulados
const dlqRespaldo = [
    {
        id_evento: 'a1b2c3d4-0003-4000-8000-000000000003',
        tabla_afectada: 'facturas',
        nodo_origen: 'ORACLE',
        tipo_operacion: 'INSERT',
        intentos_replicacion: 5,
        fecha_hora_utc: '2026-11-20T16:45:00Z',
        mensaje_error: 'ORA-02291: integrity constraint violated - parent key not found.',
        datos_json: { factura_id: 5002, contrato_id: 9999, subtotal_usd: 250.00 }
    }
];

export default function DLQ({rol}) {
    const puedeReprocesar = tienePermiso(rol, 'reprocesarDLQ');
    const [dlq, setDlq] = useState([]);
    const [eventoSelect, setEventoSelect] = useState(null);
    const [procesando, setProcesando] = useState(false);

    const [cargando, setCargando] = useState(true);
    const [error, setError] = useState(null);

    // Cargar datos del backend
    const cargarDlq = async () => {
        setCargando(true);
        setError(null);
        try {
            const data = await fetchDLQ();
            setDlq(data);
        } catch (err) {
            console.warn("Backend no disponible o ruta no implementada. Usando datos de respaldo.", err);
            setDlq(dlqRespaldo);
            setError("No se pudo conectar al servidor. Mostrando datos de prueba");
        } finally {
            setCargando(false);
        }
    };

    useEffect(() => {
        cargarDlq();
    }, []);

    // Reprocesar un evento
    const handleReprocesar = async (id_evento) => {
        if (!puedeReprocesar) return;
        setProcesando(true);
        try {
            const res = await reprocesarDLQ(id_evento);
            if (res.success && res.id_accion) {
                alert(`Evento encolado (ID ${res.id_accion}). Esperando...`);
                
                let intentos = 0;
                const interval = setInterval(async () => {
                    try {
                        const estado = await fetchEstadoAccion(res.id_accion);
                        if (estado.estado === 'HECHA') {
                            clearInterval(interval);
                            alert(`${estado.resultado || 'Reprocesado'}`);
                            setEventoSelect(null);
                            cargarDlq();
                            setProcesando(false);
                        } else if (estado.estado === 'ERROR') {
                            clearInterval(interval);
                            alert(`Error: ${estado.resultado}`);
                            setProcesando(false);
                        }
                    } catch (err) {
                        console.error('Error consultando estado:', err);
                    }
                    intentos++;
                    if (intentos > 12) {
                        clearInterval(interval);
                        alert('Tiempo de espera agotado.');
                        setProcesando(false);
                    }
                }, 5000);
            }
        } catch (err) {
            alert(`Error al encolar: ${err.message}`);
            setProcesando(false);
        }
    };

    if (cargando) {
        return (
            <div className="p-10 flex flex-col items-center justify-center text-gray-500">
                <RefreshCw className="animate-spin mb-4 text-blue-500" size={32} />
                <p>Cargando eventos DLQ...</p>
            </div>
        );
    }

    return (
        <div className="p-6">
            <header className="mb-6 flex justify-between items-center">
                <div>
                    <h1 className="text-3xl font-bold text-gray-800 flex items-center gap-3">
                        <AlertOctagon className="text-red-500" size={32} />
                        Dead Letter Queue (DLQ)
                    </h1>
                    <p className="text-gray-500 mt-2">
                        Eventos que excedieron el número máximo de replicación. Requieren intervención manual.
                    </p>
                </div>
                <div className="bg-red-50 border border-red-200 text-red-700 px-4 py-2 rounded-lg font-semibold">
                    {dlq.length} Eventos en cola
                </div>
            </header>

            {/* Mensaje de advertencia si falla la conexión */}
            {error && (
                <div className="mb-4 bg-yellow-50 border border-yellow-200 text-yellow-700 px-4 py-2 rounded-lg text-sm">
                    {error}
                </div>
            )}

            {/* Tabla */}
            <div className="bg-white rounded-xl shadow-sm border border-gray-100 overflow-hidden">
                {dlq.length === 0 ? (
                    <div className="p-10 text-center text-gray-500">
                        <p className="text-lg font-semibold">La cola está vacía</p>
                        <p>No hay eventos pendientes en la DLQ.</p>
                    </div>
                ) : (
                    <table className="w-full text-left border-collapse">
                        <thead className="bg-gray-50 text-gray-600 text-sm">
                            <tr>
                                <th className="py-3 px-4">ID Evento</th>
                                <th className="py-3 px-4">Tabla</th>
                                <th className="py-3 px-4">Origen</th>
                                <th className="py-3 px-4">Operación</th>
                                <th className="py-3 px-4 text-center">Intentos</th>
                                <th className="py-3 px-4">Fecha UTC</th>
                                <th className="py-3 px-4 text-center">Acciones</th>
                            </tr>
                        </thead>
                        <tbody>
                            {dlq.map((ev) => (
                                <tr key={ev.id_evento} className="border-b text-sm hover:bg-gray-50">
                                    <td className="py-3 px-4 font-mono text-xs">{ev.id_evento}</td>
                                    <td className="py-3 px-4 font-semibold text-gray-700">{ev.tabla_afectada}</td>
                                    <td className="py-3 px-4">
                                        <span className={`px-2 py-1 rounded text-xs font-bold ${ev.nodo_origen === 'ORACLE' ? 'bg-indigo-100 text-indigo-700' : 'bg-orange-100 text-orange-700'}`}>
                                            {ev.nodo_origen}
                                        </span>
                                    </td>
                                    <td className="py-3 px-4">{ev.tipo_operacion}</td>
                                    <td className="py-3 px-4 text-center">
                                        <span className={`font-bold ${ev.intentos_replicacion >= 5 ? 'text-red-600' : 'text-yellow-600'}`}>
                                            {ev.intentos_replicacion} / 5
                                        </span>
                                    </td>
                                    <td className="py-3 px-4 text-xs">
                                        {new Date(ev.fecha_hora_utc).toLocaleString()}
                                    </td>
                                    <td className="py-3 px-4">
                                        <div className="flex justify-center gap-2">
                                            <button
                                                onClick={() => setEventoSelect(ev)}
                                                className="flex items-center gap-1 text-xs bg-gray-100 text-gray-700 px-2 py-1 rounded hover:bg-gray-200"
                                                title="Ver Detalle del Error"
                                            >
                                                <Eye size={14} /> Ver
                                            </button>
                                            {puedeReprocesar && (
                                            <button
                                                onClick={() => handleReprocesar(ev.id_evento)}
                                                disabled={procesando}
                                                className={`flex items-center gap-1 text-xs text-white px-2 py-1 rounded ${procesando ? 'bg-gray-400 cursor-not-allowed' : 'bg-blue-600 hover:bg-blue-700'}`}
                                                title="Reintentar Evento"
                                            >
                                                <Play size={14} /> Reprocesar
                                            </button>
                                            )}
                                        </div>
                                    </td>
                                </tr>
                            ))}
                        </tbody>
                    </table>
                )}
            </div>

            {/* Detalle del error (MODAL) - AHORA ESTÁ DENTRO DEL DIV PRINCIPAL */}
            {eventoSelect && (
                <div className="fixed inset-0 bg-black bg-opacity-50 flex items-center justify-center p-4 z-50">
                    <div className="bg-white rounded-xl shadow-lg w-full max-w-3xl overflow-hidden">
                        {/* Cabecera modal */}
                        <div className="flex justify-between items-center p-4 border-b bg-gray-50">
                            <h3 className="font-bold text-gray-800 text-lg">
                                Detalle de error en DLQ
                            </h3>
                            <button onClick={() => setEventoSelect(null)} className="text-gray-500 hover:text-red-500">
                                <X size={24} />
                            </button>
                        </div>

                        {/* Cuerpo modal */}
                        <div className="p-6">
                            <div className="grid grid-cols-2 gap-4 mb-4 text-sm">
                                <div><span className="font-semibold text-gray-500">ID Evento: </span>{eventoSelect.id_evento}</div>
                                <div><span className="font-semibold text-gray-500">Tabla: </span>{eventoSelect.tabla_afectada}</div>
                                <div><span className="font-semibold text-gray-500">Origen: </span>{eventoSelect.nodo_origen}</div>
                                <div><span className="font-semibold text-gray-500">Operación: </span>{eventoSelect.tipo_operacion}</div>
                            </div>
                            
                            <div className="mb-4">
                                <h4 className="font-semibold text-gray-700 mb-2">Mensaje de Error:</h4>
                                <div className="bg-red-50 border border-red-200 text-red-700 p-3 rounded-lg font-mono text-sm">
                                    {eventoSelect.mensaje_error}
                                </div>
                            </div>
                            
                            <div>
                                <h4 className="font-semibold text-gray-700 mb-2">Datos del Evento (JSON):</h4>
                                <pre className="bg-gray-900 text-green-400 p-4 rounded-lg text-xs overflow-auto max-h-60 font-mono">
                                    {JSON.stringify(eventoSelect.datos_json, null, 2)}
                                </pre>
                            </div>
                        </div>

                        {/* Pie del modal */}
                        <div className="p-4 border-t bg-gray-50 flex justify-end gap-3">
                            <button onClick={() => setEventoSelect(null)} className="px-4 py-2 text-sm font-semibold text-gray-600 hover:bg-gray-200 rounded-lg">
                                Cerrar
                            </button>
                            {puedeReprocesar && (
                            <button 
                                onClick={() => handleReprocesar(eventoSelect.id_evento)}
                                disabled={procesando}
                                className={`px-4 py-2 text-sm font-bold text-white rounded-lg flex items-center gap-2 ${procesando ? 'bg-gray-400 cursor-not-allowed' : 'bg-blue-600 hover:bg-blue-700'}`}
                            >
                                <Play size={16} /> {procesando ? 'Procesando...' : 'Reprocesar este evento'}
                            </button>
                            )}
                        </div>
                    </div>
                </div>
            )}
        </div>
    );
}