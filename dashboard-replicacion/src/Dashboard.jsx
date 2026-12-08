import React, { useState } from 'react';
import { 
  Server, Activity, AlertTriangle, Clock, CheckCircle, 
  Database, ArrowRightLeft, RefreshCw, Download 
} from 'lucide-react';
import { 
  LineChart, Line, XAxis, YAxis, CartesianGrid, Tooltip, ResponsiveContainer,
  BarChart, Bar, PieChart, Pie, Cell 
} from 'recharts';

// --- DATOS SIMULADOS (Luego los traerás de tu backend Node.js) ---
const dataEventosTiempo = [
  { hora: '10:00', eventos: 40, errores: 2 },
  { hora: '10:05', eventos: 55, errores: 0 },
  { hora: '10:10', eventos: 30, errores: 5 },
  { hora: '10:15', eventos: 70, errores: 1 },
  { hora: '10:20', eventos: 85, errores: 0 },
];

const dataPendientes = [
  { direccion: 'Oracle -> MySQL', pendientes: 12 },
  { direccion: 'MySQL -> Oracle', pendientes: 5 },
];

const dataConflictos = [
  { name: 'Por Versión', value: 3 },
  { name: 'Por Fecha', value: 1 },
  { name: 'Por Borrado', value: 2 },
];
const COLORS = ['#ef4444', '#f59e0b', '#3b82f6'];

const ultimosEventos = [
  { id: 105, tabla: 'factura', dir: 'Ora->My', estado: 'Procesado', fecha: '10:20:15' },
  { id: 104, tabla: 'contrato_renta', dir: 'My->Ora', estado: 'Procesado', fecha: '10:20:10' },
  { id: 103, tabla: 'vehiculo', dir: 'Ora->My', estado: 'Error', fecha: '10:19:55' },
  { id: 102, tabla: 'cliente_renta', dir: 'My->Ora', estado: 'Procesado', fecha: '10:19:40' },
];

export default function Dashboard({ rol }) {
  const esAuditor = rol === 'auditor';

  return (
    <div className="min-h-screen bg-gray-50 p-6">
      {/* CABECERA */}
      <header className="flex justify-between items-center mb-6">
        <div>
          <h1 className="text-3xl font-bold text-gray-800">Dashboard de Replicación</h1>
          <p className="text-gray-500">RutaSur (Oracle) ⇄ FlotaMax (MySQL)</p>
        </div>
        <div className="flex gap-4">
          <span className="px-3 py-1 bg-blue-100 text-blue-700 rounded-full text-sm font-semibold capitalize">
            Rol: {rol}
          </span>
          {!esAuditor && (
            <button className="flex items-center gap-2 bg-blue-600 text-white px-4 py-2 rounded-lg hover:bg-blue-700 transition">
              <RefreshCw size={18} /> Reconciliar Todo
            </button>
          )}
        </div>
      </header>

      {/* TARJETAS DE INDICADORES (Los 10 obligatorios) */}
      <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-4 mb-6">
        <CardIcon icon={<Server className="text-green-500" />} title="Conexión Oracle" value="ONLINE" />
        <CardIcon icon={<Server className="text-green-500" />} title="Conexión MySQL" value="ONLINE" />
        <CardIcon icon={<Clock className="text-blue-500" />} title="Retraso (Lag)" value="2.5 seg" />
        <CardIcon icon={<Activity className="text-purple-500" />} title="Jobs Activos" value="4 / 4" />
        <CardIcon icon={<ArrowRightLeft className="text-indigo-500" />} title="Pendientes O->M" value="12" />
        <CardIcon icon={<ArrowRightLeft className="text-indigo-500" />} title="Pendientes M->O" value="5" />
        <CardIcon icon={<AlertTriangle className="text-red-500" />} title="Conflictos" value="6" />
        <CardIcon icon={<Database className="text-orange-500" />} title="Tamaño DLQ" value="0 regs" />
        <CardIcon icon={<CheckCircle className="text-green-500" />} title="Última Reconciliación" value="Hace 5 min" />
        <CardIcon icon={<AlertTriangle className="text-yellow-500" />} title="Tabla c/ más errores" value="factura" />
      </div>

      {/* GRÁFICAS (Mínimo 4 requeridas) */}
      <div className="grid grid-cols-1 lg:grid-cols-2 gap-6 mb-6">
        {/* Gráfica 1: Eventos por minuto */}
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

        {/* Gráfica 2: Pendientes por dirección */}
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

        {/* Gráfica 3: Conflictos por tipo */}
        <div className="bg-white p-4 rounded-xl shadow-sm border border-gray-100">
          <h3 className="font-semibold text-gray-700 mb-4">Conflictos por Tipo</h3>
          <div className="h-64 flex justify-center">
            <ResponsiveContainer width="100%" height="100%">
              <PieChart>
                <Pie data={dataConflictos} cx="50%" cy="50%" outerRadius={80} fill="#8884d8" dataKey="value" label>
                  {dataConflictos.map((entry, index) => (
                    <Cell key={`cell-${index}`} fill={COLORS[index % COLORS.length]} />
                  ))}
                </Pie>
                <Tooltip />
              </PieChart>
            </ResponsiveContainer>
          </div>
        </div>

        {/* Gráfica 4: Placeholder para Retraso en el tiempo */}
        <div className="bg-white p-4 rounded-xl shadow-sm border border-gray-100">
          <h3 className="font-semibold text-gray-700 mb-4">Retraso (Lag) en el Tiempo</h3>
          <div className="h-64">
             <ResponsiveContainer width="100%" height="100%">
              <LineChart data={dataEventosTiempo}>
                <CartesianGrid strokeDasharray="3 3" />
                <XAxis dataKey="hora" />
                <YAxis />
                <Tooltip />
                <Line type="step" dataKey="eventos" stroke="#f59e0b" name="Lag (seg)" />
              </LineChart>
            </ResponsiveContainer>
          </div>
        </div>
      </div>

      {/* TABLA DE ÚLTIMOS EVENTOS Y BOTÓN DE DESCARGA */}
      <div className="bg-white p-6 rounded-xl shadow-sm border border-gray-100">
        <div className="flex justify-between items-center mb-4">
          <h3 className="font-semibold text-gray-700">Últimos Eventos Procesados</h3>
          <button className="flex items-center gap-2 text-sm text-gray-600 hover:text-blue-600 border px-3 py-1 rounded-md">
            <Download size={16} /> Exportar CSV/JSON
          </button>
        </div>
        <table className="w-full text-left border-collapse">
          <thead>
            <tr className="border-b text-gray-500 text-sm">
              <th className="py-2">ID</th>
              <th className="py-2">Tabla</th>
              <th className="py-2">Dirección</th>
              <th className="py-2">Estado</th>
              <th className="py-2">Hora</th>
            </tr>
          </thead>
          <tbody>
            {ultimosEventos.map((ev) => (
              <tr key={ev.id} className="border-b text-sm hover:bg-gray-50">
                <td className="py-2">{ev.id}</td>
                <td className="py-2 font-mono text-gray-700">{ev.tabla}</td>
                <td className="py-2">{ev.dir}</td>
                <td className="py-2">
                  <span className={`px-2 py-1 rounded-full text-xs font-semibold ${ev.estado === 'Procesado' ? 'bg-green-100 text-green-700' : 'bg-red-100 text-red-700'}`}>
                    {ev.estado}
                  </span>
                </td>
                <td className="py-2">{ev.fecha}</td>
              </tr>
            ))}
          </tbody>
        </table>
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