import { useState } from 'react';
import Login from './Login';
import Dashboard from './Dashboard';

export default function App() {
  const [rol, setRol] = useState(null);

  if (!rol) {
    return <Login onLogin={setRol} />;
  }

  return (
    <div>
      <Dashboard rol={rol}/>
      //Cerrar sesion
      <div className="fixed bottom-4 right-4">
        <button onClick={() => setRol(null)} className="bg-red-500 text-white px-4 py-2 rounded-full shadow-lg hover:bg-red-600">
          Cerrar Sesión
        </button>
      </div>
    </div>
    
  );
}