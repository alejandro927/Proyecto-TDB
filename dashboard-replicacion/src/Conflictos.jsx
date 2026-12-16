import React, { useState, useEffect, useActionState } from 'react';
import { AlertTriangle, CheckCircle, ArrowLeftRight, XCircle, RefreshCw } from 'lucide-react';
import { maskJSONData } from './utils/masking';
import { fetchConflictos, resolverConflicto, fetchEstadoAccion } from './services/api';
import { tienePermiso } from './utils/permisos';

export default function Conflictos({ rol }) {
    const puedeResolver = tienePermiso(rol, 'resolverConflicto');
    const [conflictoSelect, setConflictoSelect] = useState(null);
    const [conflictos, setConflictos] = useState([]);
    const [modoEdit, setModoEdit] = useState(false);
    const [datosEdit, setDatosEdit] = useState(null);

    const [cargando, setCargando] = useState(true);
    const [error, setError] = useState(null);

    //Cargar datos del backend
    const cargarConflictos = async () => {
        setCargando(true);
        setError(null);
        try {
            const data = await fetchConflictos();
            console.log('[Conflictos] Datos recibidos:', data);
            if (Array.isArray(data)) {
                setConflictos(data);
            } else {
                console.warn('[Conflictos] Respuesta no es array:', data);
                setConflictos([]);
            }
        } catch (err) {
            console.error('[Conflictos] Error:', err);
            setConflictos([]);
            setError(`Error al cargar conflictos: ${err.message}`);
        } finally {
            setCargando(false);
        }
    };
    const [autoRefresh, setAutoRefresh] = useState(true);
    useEffect(() => {
        cargarConflictos();
        if (!autoRefresh) return;
        const interval = setInterval(cargarConflictos, 10000);
        return () => clearInterval(interval);
    }, [autoRefresh]);

    const handleSelectConflicto = (conflicto) => {
        setConflictoSelect(conflicto);
        setAutoRefresh(false); //pausar auto-refresh
    };
    const handleVolver = () => {
        setConflictoSelect(null);
        setAutoRefresh(true); //reanudar auto-refresh
    };

    //Funcion para iniciar la resolucion
    const handleResolver = async (idEvent, ganador, datosManuales = null) => {
        if (!puedeResolver) return;
        try {
            const res = await resolverConflicto(idEvent, ganador, datosManuales);
            const idAccion = res.id_accion;

            alert(`Conflicto encolado (ID ${idAccion}). Esperando procesamiento...`);

            let intentos = 0;
            const interval = setInterval(async () => {
                try {
                    const estado = await fetchEstadoAccion(idAccion);
                    if (estado.estado === 'HECHA') {
                        clearInterval(interval);
                        alert(`Conflicto resuelto: ${estado.resultado || 'OK'}`);
                        setConflictoSelect(null);
                        setModoEdit(false);
                        setAutoRefresh(true);
                        cargarConflictos();
                    } else if (estado.estado === 'ERROR') {
                        clearInterval(interval);
                        const mensaje = estado.resultado || 'Error desconocido';
                        alert(`ERROR al procesar la accion:\n\n${mensaje}\n\nSugerencia: intenta con "Gana MySQL" si el dato de Oracle parece invalido.`);
                        setConflictoSelect(null);
                        setModoEdit(false);
                        setAutoRefresh(true);
                        cargarConflictos();
                    }
                } catch (err) {
                    console.error('Error consultando estado:', err);
                }
                intentos++;
                if (intentos > 12) {
                    clearInterval(interval);
                    alert('Tiempo de espera agotado. El job puede seguir procesando.');
                }
            }, 5000);

        } catch (err) {
            alert(`Error al encolar: ${err.message}`);
        }
    };

    //Modo manual
    const handleEditarManual = (datos) => {
        setDatosEdit({ ...datos });
        setModoEdit(true);
    };

    if (cargando) {
        return (
            <div className="p-10 flex flex-col items-center justify-center text-gray-500">
                <RefreshCw className="animate-spin mb-4 text-blue-500" size={32} />
                <p>Cargando conflictos desde bitacora...</p>
            </div>
        );
    }
    return (
        <div className="p-6">
            <header className="mb-6">
                <h1 className="text-3xl font-bold text-gray-800 flex items-center gap-3">
                    <AlertTriangle className="text-yellow-500" size={32} />
                    Gestión de Conflictos
                </h1>
                <p className="text-gray-600 mt-2">Se presentan los eventos que presentaron modificaciones simultaneas en ambos motores. Seleccione la version a prevalecer.</p>

                {/*Mensaje de advertencia si backend falla*/}
                {error && (
                    <div className="mt-4 bg-yellow-50 border border-yellow-200 text-yellow-700 px-4 py-2 rounded-lg text-sm">
                        {error}
                    </div>
                )}
            </header>
            {/*Lista de conflictos*/}
            {!conflictoSelect && (
                <div className="bg-white rounded-xl shadow-sm border border-gray-100 overflow-hidden">
                    {conflictos.length === 0 ? (
                        <div className="p-10 text-center text-gray-500">
                            <CheckCircle className="text-green-500 mx-auto mb-4" size={48} />
                            <p className="text-lg font-semibold">¡Todo en orden!</p>
                            <p>No hay conflictos pendientes por resolver.</p>
                        </div>) :
                        (<table className="w-full text-left border-collapse">
                            <thead className="bg-gray-50 text-gray-600 text-sm">
                                <tr>
                                    <th className="px-4 py-3">ID Evento</th>
                                    <th className="px-4 py-3">Tabla Afectada</th>
                                    <th className="px-4 py-3">Fecha/Hora UTC</th>
                                    <th className="px-4 py-3">Motor</th>
                                    <th className="px-4 py-3">Accion</th>
                                </tr>
                            </thead>
                            <tbody className="bg-gray-50 text-gray-600 text-sm">
                                {conflictos.map((conflicto) => (
                                    <tr key={conflicto.id_conflicto} className="border-b text-sm hover:bg-gray-50">
                                        <td className="px-4 py-3 font-mono text-xs">{conflicto.id_conflicto}</td>
                                        <td className="px-4 py-3 font-semibold text-xs">{conflicto.tabla_afectada}</td>
                                        <td className="px-4 py-3">{new Date(conflicto.fecha_hora_utc).toLocaleString()}</td>
                                        <td className="px-4 py-3"><span className={`px-2 py-1 rounded text-xs font-bold ${conflicto.motor === 'ORACLE' ? 'bg-indigo-100 text-indigo-700' : 'bg-orange-100 text-orange-700'}`}>
                                            {conflicto.motor}
                                        </span></td>
                                        <td className="px-4 py-3 text-center">
                                            {conflicto.acciones_pendientes > 0 ? (
                                                <span className="text-xs font-semibold text-yellow-600">Encolado</span>
                                            ) : (
                                                <button
                                                    onClick={() => handleSelectConflicto(conflicto)}
                                                    className="bg-blue-600 text-white px-3 py-1 text-xs font-bold hover:bg-blue-700 flex items-center gap-1 mx-auto"
                                                >
                                                    <ArrowLeftRight size={14} /> Ver Detalle
                                                </button>
                                            )}
                                        </td>
                                    </tr>
                                ))}
                            </tbody>
                        </table>
                        )}
                </div>
            )}

            {/* Detalle de conflicto*/}
            {conflictoSelect && (
                <div className="bg-white rounded-xl shadow-sm border border-gray-100 p-6">
                    <div className="flex items-center justify-between mb-6 border-b pb-4">
                        <div>
                            <h2 className="text-xl font-bold text-gray-800"> Conflicto en: {conflictoSelect.tabla_afectada}</h2>
                            <p className="text-sm text-gray-500 font-mono">ID: {conflictoSelect.id_conflicto}</p>
                        </div>
                        <button onClick={() => handleVolver()} className="text-gray-500 hover:text-gray-800 text-sm font-semibold"> &larr;Volver a la lista
                        </button>
                    </div>
                    <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
                        {/*Columna izquierda Oracle */}
                        <div className="border-2 border-indigo-200 rounded-xl overflow-hidden">
                            <div className="bg-indigo-600 text-white p-3 text-center font-bold">
                                Version Oracle (RutaSur)
                            </div>
                            <div className="p-4 bg-indigo-50">
                                <pre className="text-xs text-indigo-900 whitespace-pre-wrap font-mono">
                                    {JSON.stringify(maskJSONData(conflictoSelect.datos_oracle), null, 2)}
                                </pre>
                            </div>
                            {puedeResolver ? (
                                <>
                                    <div className="p-3 border-t border-indigo-200 bg-white">
                                        <button
                                            onClick={() => handleResolver(conflictoSelect.id_conflicto, 'ORACLE')}
                                            className="w-full bg-indigo-600 text-white py-2 rounded-lg font-bold hover:bg-indigo-700 flex justify-center items-center gap-2"
                                        >
                                            <CheckCircle size={18} /> Elegir Version Oracle
                                        </button>
                                    </div>
                                </>
                            ) : (
                                <div className="p-3 border-t border-indigo-200 bg-gray-100 text-center text-xs text-gray-500 italic">
                                    Solo lectura (rol auditor)
                                </div>
                            )}
                        </div>
                        {/*Columna Derecha MySQL */}
                        <div className="border-2 border-orange-200 rounded-xl overflow-hidden">
                            <div className="bg-orange-500 text-white p-3 text-center font-bold">
                                Version MySQL (FlotaMax)
                            </div>
                            <div className="p-4 bg-orange-50">
                                <pre className="text-xs text-orange-900 whitespace-pre-wrap font-mono">
                                    {JSON.stringify(maskJSONData(conflictoSelect.datos_mysql), null, 2)}
                                </pre>
                            </div>
                            {puedeResolver ? (
                                <>
                                    <div className="p-3 border-t border-orange-200 bg-white">
                                        <button
                                            onClick={() => handleResolver(conflictoSelect.id_conflicto, 'MYSQL')}
                                            className="w-full bg-orange-500 text-white py-2 rounded-lg font-bold hover:bg-orange-600 flex justify-center items-center gap-2"
                                        >
                                            <CheckCircle size={18} /> Elegir version MySQL
                                        </button>
                                    </div>
                                </>
                            ) : (
                                <div className="p-3 border-t border-indigo-200 bg-gray-100 text-center text-xs text-gray-500 italic">
                                    Solo lectura (rol auditor)
                                </div>
                            )}
                        </div>
                    </div>
                    {/*Edicion manual */}
                    {puedeResolver ? (
                        <>
                            <div className="mt-6 text-center">
                                <button
                                    onClick={() => handleEditarManual(conflictoSelect.datos_mysql)}
                                    className="text-sm text-gray-600 border border-gray-300 px-4 py-2 rounded-lg hover:bg-gray-50 transition"
                                >
                                    Editar resultado manualmente
                                </button>
                            </div>
                        </>
                    ) : (
                        <div className="p-3 border-t border-indigo-200 bg-gray-100 text-center text-xs text-gray-500 italic">
                            Solo lectura (rol auditor)
                        </div>
                    )}
                    {/*Modal de edicion manual */}
                    {modoEdit && (
                        <div className="mt-6 bg-gray-50 p-6 rounded-xl border border-gray-300">
                            <h3 className="font-bold text-gray-800 mb-4">Editar el resultado final</h3>
                            <p className="text-sm text-gray-500 mb-4">
                                Escribe el JSON que cosidere correcto. Los datos enmascarados no se modifican en la base hasta que se guarden.
                            </p>
                            <textarea
                                className="w-full h-64 p-3 font-mono text-sm border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 outline-none" value={JSON.stringify(datosEdit, null, 2)} onChange={(e) => {
                                    try {
                                        setDatosEdit(JSON.parse(e.target.value));
                                    } catch (error) {
                                        {/*Errores de tipeo ignorados momentaneamente*/ }
                                    }
                                }}
                            />
                            <div className="flex justify-end gap-3 mt-4">
                                <button onClick={() => setModoEdit(false)} className="px-4 py-2 text-sm font-semibold text-gray-600 hover:bg-gray-200 rounded-lg">
                                    Cancelar
                                </button>
                                <button
                                    onClick={() => handleResolver(conflictoSelect.id_conflicto, 'MANUAL', datosEdit)}
                                    className="px-4 py-2 text-sm font-bold text-white bg-green-600 hover:bg-green-700 rounded-lg flex items-center gap-2"
                                >
                                    <CheckCircle size={16} /> Guardar Resolucion Manual
                                </button>
                            </div>
                        </div>
                    )}
                </div>
            )}
        </div>
    );
}