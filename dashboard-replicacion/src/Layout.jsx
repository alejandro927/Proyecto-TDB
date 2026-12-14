import React from 'react';
import { NavLink, Outlet, useNavigate } from 'react-router-dom';
import { LayoutDashboard, AlertTriangle, Database, RefreshCw, LogOut } from 'lucide-react';

export default function Layout({ rol, setRol}) {
    const navigate = useNavigate();

    const handleLogout = () => {
        setRol(null); //Borra el rol
        navigate('/');//Redirige al login
    };


    //Funcion para estilo de enlace
    const linkStyle = ({ isActive }) => `flex items-center gap-3 px-4 py-3 rounded-lg transition-colors font-medium ${isActive ? 'bg-blue-600 text-white' : 'text-gray-600 hover:bg-gray-100 hover:text-blue-600'
        }`;

    return (
        <div className="flex h-screen bg-gray-50">
            {/*Menu*/}
            <aside className="w-64 bg-white border-r border-gray-200  flex flex-col justify-between">
                <div>
                    <div className="p-6 border-b border-gray-200">
                        <h2 className="text-xl font-bold text-gray-800">RutaSur (Oracle) ⇄ FlotaMax (MySQL)</h2>
                        <p className="text-xs text-gray-500 uppercase tracking-wide mt-1">Dashboard de Replicación</p>
                    </div>
                    <nav className="p-4 space-y-2">
                        {/*Cada link se marca activo automaticamente si la ruta coincide*/}
                        <NavLink to="/dashboard" className={linkStyle}>
                            <LayoutDashboard size={20} />
                            Dashboard
                        </NavLink>
                        <NavLink to="/conflictos" className={linkStyle}>
                            <AlertTriangle size={20} />
                            Conflictos
                        </NavLink>
                        <NavLink to="/dlq" className={linkStyle}>
                            <Database size={20} />
                            DLQ(Errores)
                        </NavLink>
                        <NavLink to="/reconciliacion" className={linkStyle}>
                            <RefreshCw size={20} />
                            Reconciliación
                        </NavLink>
                    </nav>
                </div>
                {/*Seccion de usuario*/}
                <div className="p-4 border-t border-gray-200">
                    <div className="flex items-center gap-3 mb-4 px-2">
                        <div className="w-8 h-8 rounded-full bg-blue-100 flex items-center justify-center text-gray-600 font-bold uppercase">
                            {rol ? rol.charAt(0) : '?'}
                        </div>
                        <div>
                            <p className="text-sm font-semibold text-gray-800 capitalize">{rol || 'Usuario'}</p>
                            <p className="text-xs text-gray-500">Sesion Activa</p>
                        </div>
                    </div>
                    <button onClick={handleLogout} className="flex items-center gap-2 w-full px-4 py-2 text-sm font-medium text-red-600 rounded-lg hover:bg-gray-100 hover:text-blue-600 transition-colors">
                        <LogOut size={20} />
                        Cerrar Sesión
                    </button>
                </div>
            </aside>
            {/*Contenido Principal*/}
            <main className="flex-1 overflow-y-auto">
                {/*Renderizar el contenido de la ruta actual*/}
                <Outlet />
            </main>
        </div>
    );
}