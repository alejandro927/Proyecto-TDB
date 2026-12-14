import { useState, useEffect } from 'react';
import { BrowserRouter, Routes, Route, Navigate } from 'react-router-dom';
import Login from './Login';
import Layout from './Layout';
import Dashboard from './Dashboard';
import Conflictos from './Conflictos';
import DLQ from './DLQ';
import Reconciliacion from './Reconciliacion';

export default function App() {
  const [rol, setRol] = useState(() => {
    return localStorage.getItem('usuario_rol') || null;
  });
  
  const handleLogin = (nuevoRol) => {
    setRol(nuevoRol);
  };
  //Cerrar sesion
  const handleLogout = () => {
    localStorage.removeItem('usuario_rol');
    localStorage.removeItem('usuario_nombre');
    localStorage.removeItem('usuario_id');
    setRol(null);
  };

  return (
    <BrowserRouter>
      <Routes>
        {/*Ruta publica*/}
        <Route path="/" element={!rol ? <Login onLogin={handleLogin} /> : <Navigate to="/dashboard" />} />
        {/*Rutas privadas*/}
        <Route element={rol ? <Layout rol={rol} onLogout={handleLogout} /> : <Navigate to="/" />}>
          <Route path="/dashboard" element={<Dashboard rol={rol} />} />
          <Route path="/conflictos" element={<Conflictos rol={rol} />} />
          <Route path="/dlq" element={<DLQ rol={rol} />} />
          <Route path="/reconciliacion" element={<Reconciliacion rol={rol} />} />
        </Route>
        {/*Cualquier otra ruta*/}
        <Route path="*" element={<Navigate to={rol ? "/dashboard" : "/"} />} />
      </Routes>
    </BrowserRouter>
  );
}