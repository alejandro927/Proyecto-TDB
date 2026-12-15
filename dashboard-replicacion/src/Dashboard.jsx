import React, { useState, useEffect, useMemo } from 'react';
import {
  Server, Activity, AlertTriangle, Clock, CheckCircle,
  Database, ArrowRightLeft, Download, Play, Filter, X
} from 'lucide-react';
import {
  LineChart, Line, XAxis, YAxis, CartesianGrid, Tooltip, ResponsiveContainer,
  BarChart, Bar
} from 'recharts';
import { fetchIndicadores, fetchEventos, enviarComando } from './services/api';
import { exportarCSV, exportarJSON } from './utils/exportCsv';
import { tienePermiso } from './utils/permisos';

export default function Dashboard({ rol }) {
  const puedeReprocesar = tienePermiso(rol, 'reprocesarDLQ');
  const puedeResolver = tienePermiso(rol, 'resolverConflicto');
  const puedeExportar = tienePermiso(rol, 'exportarLogs');

  const [indicadores, setIndicadores] = useState(null);
  const [eventos, setEventos] = useState([]);
  const [cargando, setCargando] = useState(true);

  //Estados para los filtros
  const [filtroTabla, setFiltroTabla] = useState('');
  const [filtroEstado, setFiltroEstado] = useState('');
  const [filtroOrigen, setFiltroOrigen] = useState('');
  const [mostrarFiltros, setMostrarFiltros] = useState(false);

  // Función para cargar los datos
  const cargarDatos = async () => {
    try {
      const resultados = await Promise.allSettled([fetchIndicadores(), fetchEventos()]);

      if (resultados[0].status === 'fulfilled') {
        setIndicadores(resultados[0].value);
      } else {
        console.error("Error cargando indicadores:", resultados[0].reason);
      }

      if (resultados[1].status === 'fulfilled' && Array.isArray(resultados[1].value)) {
        setEventos(resultados[1].value);
      } else {
        console.error("Error cargando eventos:", resultados[1].reason);
        setEventos([]);
      }
    } catch (error) {
      console.error('Error al cargar datos:', error);
    } finally {
      setCargando(false);
    }
  };
  useEffect(() => {
    cargarDatos();
    const interval = setInterval(cargarDatos, 10000);
    return () => clearInterval(interval);
  }, []);

  // Datos de gráficas
  const dataEventosTiempo = useMemo(() => {
    if (!Array.isArray(eventos) || eventos.length === 0) return;
    const ahora = new Date();
    const buckets = {};
    for (let i = 0; i < 20; i++) {
      const t = new Date(ahora.getTime() - i * 60000);
      const key = `${String(t.getHours()).padStart(2, '0')}:${String(t.getMinutes()).padStart(2, '0')}`;
      buckets[key] = { hora: key, eventos: 0, errores: 0 };
    }
    eventos.forEach(ev => {
      const fecha = ev.FECHA_HORA_UTC || ev.fecha_hora_utc;
      if (!fecha) return;
      const d = new Date(fecha);
      const key = `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
      if (buckets[key]) {
        const estado = (ev.ESTADO_REPLICACION || ev.estado_replicacion || '').toUpperCase();
        if (estado === 'APLICADO') buckets[key].eventos++;
        else if (estado === 'ERROR' || estado === 'DLQ') buckets[key].errores++;
      }
    });
    return Object.values(buckets).reverse();
  }, [eventos]);

  const dataPendientes = useMemo(() => {
    return [
      { direccion: 'Oracle -> MySQL', pendientes: indicadores?.pendientesOracle || 0 },
      { direccion: 'MySQL -> Oracle', pendientes: indicadores?.pendientesMysql || 0 }
    ];
  }, [indicadores]);

  const handleAccion = async (accion, idEvento) => {
    if (!puedeReprocesar && !puedeResolver) return;
    try {
      const res = await enviarComando(accion, idEvento);
      if (res.success) {
        alert(res.message);
        cargarDatos();
      } else {
        alert('Error al ejecutar la accion: ' + res.message);
      }
    } catch (error) {
      console.error('Error al ejecutar accion:', error);
      alert("Error de conexion con backend");
    }
  };

  const eventosFiltrados = useMemo(() => {
    if (!Array.isArray(eventos)) return [];
    return eventos.filter(ev => {
      //Normalizar los datos
      const tabla = (ev.TABLA_AFECTADA || ev.tabla_afectada || '').toLowerCase();
      const estado = (ev.ESTADO_REPLICACION || ev.estado_replicacion || '').toUpperCase();
      const origen = (ev.NODO_ORIGEN || ev.nodo_origen || '').toUpperCase();
      const coincideTabla = filtroTabla === '' || tabla.includes(filtroTabla.toLowerCase());
      const coincideEstado = filtroEstado === '' || estado === filtroEstado;
      const coincideOrigen = filtroOrigen === '' || origen === filtroOrigen;

      return coincideTabla && coincideEstado && coincideOrigen;
    });
  }, [eventos, filtroTabla, filtroEstado, filtroOrigen]);

  //Funcion para limpiar filtros
  const limpiarFiltros = () => {
    setFiltroTabla('');
    setFiltroEstado('');
    setFiltroOrigen('');
  };

  //Funcion para exportar CSV
  const handleExportar = (formato) => {
    //Preparar los datos normalizados para que se vea limpio
    const datosParaExportar = eventosFiltrados.map(ev => ({
      ID_EVENTO: ev.ID_EVENTO || ev.id_evento,
      Tabla: ev.TABLA_AFECTADA || ev.tabla_afectada,
      Origen: ev.NODO_ORIGEN || ev.nodo_origen,
      Operacion: ev.TIPO_OPERACION || ev.tipo_operacion,
      Estado: ev.ESTADO_REPLICACION || ev.estado_replicacion,
      Fecha_UTC: ev.FECHA_HORA_UTC || ev.fecha_hora_utc
    }));

    const fechaArchivo = new Date().toISOString().split('T')[0];

    if (formato === 'CSV') {
      exportarCSV(datosParaExportar, `eventos_replicacion_${fechaArchivo}.csv`);
    }
    else if (formato === 'JSON') {
      exportarJSON(datosParaExportar, `eventos_replicacion_${fechaArchivo}.json`);
    }


  }

  if (cargando) {
    return (
      <div className="p-10 text-center font-bold text-xl"> Cargando datos del dashboard... </div>
    );
  }
  console.log("Indicadores actuales:", indicadores);
  return (
    <div className="p-6">


      {/* TARJETAS DE INDICADORES */}
      <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-4 mb-6">
        <StatusCard title="Conexión" motor="Oracle DB" isConnected={indicadores?.conexionOracle === 'ONLINE'} />
        <StatusCard title="Conexión" motor="MySQL DB" isConnected={indicadores?.conexionMysql === 'ONLINE'} />
        <CardIcon icon={<Clock className="text-blue-500" />} title="Retraso (Lag)" value={`${indicadores?.retraso || 0} seg`} />
        <CardIcon icon={<Activity className="text-purple-500" />} title="Jobs Activos" value={indicadores?.jobsActivos || '0'} />
        <CardIcon icon={<ArrowRightLeft className="text-indigo-500" />} title="Pendientes O->M" value={indicadores?.pendientesOracle} />
        <CardIcon icon={<ArrowRightLeft className="text-indigo-500" />} title="Pendientes M->O" value={indicadores?.pendientesMysql} />
        <CardIcon icon={<AlertTriangle className="text-red-500" />} title="Conflictos" value={indicadores?.conflictos} />
        <CardIcon icon={<Database className="text-orange-500" />} title="Tamaño DLQ" value={indicadores?.dlq} />
        <CardIcon icon={<CheckCircle className="text-green-500" />} title="Última Reconciliación" value={indicadores?.ultimaReconciliacion ? new Date(indicadores.ultimaReconciliacion).toLocaleString() : 'N/A'} />
        <CardIcon icon={<AlertTriangle className="text-yellow-500" />} title="Tabla c/ más errores" value={indicadores?.tablaConMasErrores || 'N/A'} />
      </div>

      {/* GRAFICAS */}
      <div className="grid grid-cols-1 lg:grid-cols-2 gap-6 mb-6">
        {/* Grafica 1: Eventos por minuto */}
        <div className="bg-white p-4 rounded-xl shadow-sm border border-gray-100">
          <h3 className="font-semibold text-gray-700 mb-4">Eventos Procesados por Minuto</h3>
          <div className="h-64">
            <ResponsiveContainer width="100%" height="100%">
              <LineChart data={dataEventosTiempo}>
                <CartesianGrid strokeDasharray="3 3" />
                <XAxis dataKey="hora" />
                <YAxis />
                <Tooltip />
                <Line type="monotone" dataKey="eventos" stroke="#3b82f6" name="Eventos OK" />
                <Line type="monotone" dataKey="errores" stroke="#ef4444" name="Errores" />
              </LineChart>
            </ResponsiveContainer>
          </div>
        </div>

        {/* Pendientes por direccion */}
        <div className="bg-white p-4 rounded-xl shadow-sm border border-gray-100">
          <h3 className="font-semibold text-gray-700 mb-4">Pendientes por Dirección</h3>
          <div className="h-64">
            <ResponsiveContainer width="100%" height="100%">
              <BarChart data={dataPendientes}>
                <CartesianGrid strokeDasharray="3 3" />
                <XAxis dataKey="direccion" />
                <YAxis />
                <Tooltip />
                <Bar dataKey="pendientes" fill="#8b5cf6" />
              </BarChart>
            </ResponsiveContainer>
          </div>
        </div>
      </div>

      {/* TABLA DE EVENTOS */}
      <div className="bg-white p-6 rounded-xl shadow-sm border border-gray-100">
        <div className="flex flex-col md:flex-row justify-between items-start md:items-center mb-4 gap-4">
          <h3 className="font-semibold text-gray-700">Últimos Eventos Procesados</h3>
          <div className="flex gap-2">
            <button onClick={() => setMostrarFiltros(!mostrarFiltros)} className={`flex items-center gap-2 text-sm px-3 py-1 rounded-md border transition ${mostrarFiltros ? 'bg-blue-50 border-blue-300 text-blue-700' : 'text-gray-600 border-gray-300 hover:bg-gray-50'}`}>
              <Filter size={16} /> Filtros
            </button>
            {puedeExportar && (
              <>
                <button onClick={() => handleExportar('CSV')} className="flex items-center gap-2 text-sm text-gray-600 hover:text-green-700 border border-gray-300 px-3 py-1 rounded-md hover:bg-green-50 transition">
                  <Download size={16} /> Exportar CSV
                </button>
                <button onClick={() => handleExportar('JSON')} className="flex items-center gap-2 text-sm text-gray-600 hover:text-green-700 border border-gray-300 px-3 py-1 rounded-md hover:bg-green-50 transition">
                  <Download size={16} /> Exportar JSON
                </button>
              </>
            )}
          </div>
        </div>
        {/* Panel de filtros */}
        {mostrarFiltros && (
          <div className="bg-gray-50 border border-gray-200 p-4 rounded-lg mb-4 flex flex-wrap gap-4 items-end">
            <div>
              <label className="block text-xs font-semibold text-gray-500 mb-1">Tabla</label>
              <input
                type="text"
                placeholder="Ej. clientes_flota"
                value={filtroTabla}
                onChange={(e) => setFiltroTabla(e.target.value)}
                className="border border-gray-300 rounded px-3 py-1 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
              />
            </div>
            <div>
              <label className="block text-xs font-semibold text-gray-500 mb-1">Estado</label>
              <select
                value={filtroEstado}
                onChange={(e) => setFiltroEstado(e.target.value)}
                className="border border-gray-300 rounded px-3 py-1 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
              >
                <option value="">Todos</option>
                <option value="PENDIENTE">PENDIENTE</option>
                <option value="APLICADO">APLICADO</option>
                <option value="CONFLICTO">CONFLICTO</option>
                <option value="DLQ">DLQ</option>
                <option value="ERROR">ERROR</option>
                <option value="DESCARTADO">DESCARTADO</option>
              </select>
            </div>
            <div>
              <label className="block text-xs font-semibold text-gray-500 mb-1">Origen</label>
              <select value={filtroOrigen} onChange={(e) => setFiltroOrigen(e.target.value)} className="border border-gray-300 rounded px-3 py-1 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
              >
                <option value="">Todos</option>
                <option value="ORACLE">ORACLE</option>
                <option value="MYSQL">MYSQL</option>
              </select>
            </div>
            <button
              onClick={limpiarFiltros}
              className="flex items-center gap-1 text-xs font-semibold text-red-500 hover:text-red-700 px-2 py-1">
              <X size={14} /> Limpiar filtros
            </button>
            <span className="text-xs text-gray-500 ml-auto font-medium">
              Mostrando {eventosFiltrados.length} de {eventos.length} eventos
            </span>
          </div>
        )}
        <div className="overflow-x-auto">
          <table className="w-full text-left border-collapse">
            <thead>
              <tr className="border-b text-gray-500 text-sm">
                <th className="py-2 px-4">ID</th>
                <th className="py-2 px-4">Tabla</th>
                <th className="py-2 px-4">Origen</th>
                <th className="py-2 px-4">Operación</th>
                <th className="py-2 px-4">Estado</th>
                <th className="py-2 px-4">Fecha UTC</th>
                {(puedeReprocesar || puedeResolver) && <th className="py-2 px-4 text-center">Acciones</th>}
              </tr>
            </thead>
            <tbody>
              {eventosFiltrados.length === 0 ? (
                <tr>
                  <td colSpan={(puedeReprocesar || puedeResolver) ? 7 : 6} className="text-center py-8 text-gray-500 italic">
                    No se encontraron eventos con los filtros seleccionados
                  </td>
                </tr>
              ) : (
                eventosFiltrados.map((ev) => {
                  const id = ev.ID_EVENTO || ev.id_evento;
                  const tabla = ev.TABLA_AFECTADA || ev.tabla_afectada;
                  const origen = ev.NODO_ORIGEN || ev.nodo_origen;
                  const operacion = ev.TIPO_OPERACION || ev.tipo_operacion;
                  const estado = ev.ESTADO_REPLICACION || ev.estado_replicacion;
                  const fecha = ev.FECHA_HORA_UTC || ev.fecha_hora_utc;

                  return (
                    <tr key={id} className="border-b text-sm hover:bg-gray-50">
                      <td className="py-2 px-4 text-xs font-mono">{id}</td>
                      <td className="py-2 px-4 font-semibold text-gray-700">{tabla}</td>
                      <td className="py-2 px-4">{origen}</td>
                      <td className="py-2 px-4">{operacion}</td>
                      <td className="py-2 px-4">
                        <span className={`px-2 py-1 rounded-full text-xs font-semibold ${estado === 'APLICADO' ? 'bg-green-100 text-green-700' :
                          estado === 'DLQ' ? 'bg-red-100 text-red-700' :
                            estado === 'CONFLICTO' ? 'bg-yellow-100 text-yellow-700' :
                              estado === 'ERROR' ? 'bg-orange-100 text-orange-700' :
                                estado === 'DESCARTADO' ? 'bg-gray-200 text-gray-700' :
                                  'bg-gray-100 text-gray-700'
                          }`}>
                          {estado}
                        </span>
                      </td>
                      <td className="py-2 px-4">{fecha ? new Date(fecha).toLocaleString() : 'N/A'}</td>

                      {(puedeReprocesar || puedeResolver) && (
                        <td className="py-2 text-center">
                          {puedeReprocesar && estado === 'DLQ' && (
                            <button onClick={() => handleAccion('REPROCESAR_DLQ', id)} className="flex items-center gap-1 mx-auto text-xs bg-blue-100 text-blue-700 px-2 py-1 rounded hover:bg-blue-200">
                              <Play size={12} /> Reprocesar DLQ
                            </button>
                          )}
                          {puedeResolver && estado === 'CONFLICTO' && (
                            <div className="flex justify-center gap-1">
                              <button onClick={() => handleAccion('RESOLVER_CONFLICTO_ORACLE', id)} className="text-xs bg-yellow-100 text-yellow-700 px-2 py-1 rounded hover:bg-yellow-200">
                                Gana Oracle
                              </button>
                              <button onClick={() => handleAccion('RESOLVER_CONFLICTO_MYSQL', id)} className="text-xs bg-yellow-100 text-yellow-700 px-2 py-1 rounded hover:bg-yellow-200 ml-2">
                                Gana MySQL
                              </button>
                            </div>
                          )}
                        </td>
                      )}
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  );
}

// Subcomponente para las tarjetas
function CardIcon({ icon, title, value }) {
  return (
    <div className="bg-white p-4 rounded-xl shadow-sm border border-gray-100 flex items-center gap-4">
      <div className="p-2 bg-gray-50 rounded-lg">{icon}</div>
      <div>
        <p className="text-xs text-gray-500 font-medium uppercase">{title}</p>
        <p className="text-xl font-bold text-gray-800">{value}</p>
      </div>
    </div>
  );
}

function StatusCard({ title, isConnected, motor }) {
  return (
    <div className={`p-4 rounded-xl shadow-sm border-2 flex items-center justify-between transition-colors duration-300 ${isConnected ? 'border-green-500 bg-green-50' : 'border-red-500 bg-red-50'
      }`}>
      <div className="flex items-center gap-4">
        <div className={`p-2 rounded-lg ${isConnected ? 'bg-green-100' : 'bg-red-100'}`}>
          <Server size={24} />
        </div>
        <div>
          <p className="text-xs text-gray-500 font-medium uppercase">{title}</p>
          <p className={`text-xl font-bold ${isConnected ? 'text-green-700' : 'text-red-700'}`}>
            {motor}
          </p>
        </div>
      </div>
      <div className="flex flex-col items-end">
        <span className={`px-3 py-1 rounded-full text-xs font-bold uppercase ${isConnected ? 'bg-green-200 text-green-800' : 'bg-red-200 text-red-800'}`}>
          {isConnected ? 'ONLINE' : 'OFFLINE'}
        </span>
        <span className={`mt-2 w-3 h-3 rounded-full ${isConnected ? 'bg-green-500 animate-pulse' : 'bg-red-500'}`}></span>
      </div>
    </div>
  );
}