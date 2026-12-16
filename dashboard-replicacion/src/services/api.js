const API_URL = '/api'; // Proxy de vite para redirigir al localhost:5000

const peticionFetch = async (endpoint, opciones = {}) => {
    try {
        const res = await fetch(`${API_URL}${endpoint}`, {
            headers: {
                'Content-Type': 'application/json',
                ...opciones.headers
            },
            ...opciones
        });
        if (!res.ok) {
            const errorData = await res.json().catch(() => ({}));
            throw new Error(errorData.error || errorData.message || `Error ${res.status}`);
        }
        return await res.json();
    } catch (error) {
        console.error(`Error en peticion a ${endpoint}: `, error);
        throw error;
    }
}

export const fetchIndicadores = async () => {
    return await peticionFetch('/indicadores');
};

export const fetchEventos = async (filtros = {}) => {
    const params = new URLSearchParams();
    if(filtros.tabla) params.append('tabla', filtros.tabla);
    if(filtros.estado) params.append('estado', filtros.estado);
    if(filtros.origen) params.append('origen', filtros.origen);
    if(filtros.fechaDesde) params.append('fechaDesde', filtros.fechaDesde);
    if(filtros.fechaHasta) params.append('fechaHasta', filtros.fechaHasta);
    const qs = params.toString();
    return await peticionFetch(`/eventos${qs ? '?' + qs : ''}`);
};

//Comandos
export const enviarComando = async (accion, idEvento, parametros = {}) => {
    return await peticionFetch('/comando', {
        method: 'POST',
        body: JSON.stringify({
            accion: accion,
            id_evento: idEvento,
            parametros: parametros
        })
    });
};

//Conflictos

//Obtener todos los conflictos
export const fetchConflictos = async () => {
    return await peticionFetch('/conflictos');
};

//Obtener detalle de conflicto
export const fetchDetalleConflictos = async (idEvento) => {
    return await peticionFetch(`/conflictos/${idEvento}`);
};

//Resolver conflicto manualmente
export const resolverConflicto = async (idConflicto, ganador, datosEditados = null) => {
    const data = await peticionFetch('/conflictos/resolver', {
        method: 'POST',
        body: JSON.stringify({
            id_conflicto: idConflicto,
            ganador: ganador,
            datos_editados: datosEditados
        })
    });
    if (data && data.success === false) {
        throw new Error(data.message || 'Error al resolver conflicto');
    }
    return data;
};

//DLQ

//Obtener los eventos de DLQ
export const fetchDLQ = async () => {
    return await peticionFetch('/dlq');
};

//Obtener evento especifico de DLQ
export const reprocesarDLQ = async (idEvento) => {
    return await enviarComando('REPROCESAR_DLQ', idEvento);
};

//Reconciliacion

//Obtener historial de reconciliaciones
export const fetchHistorialReconciliacion = async () => {
    return await peticionFetch('/reconciliacion');
};

//Lanzar nueva reconciliacion
export const iniciarReconciliacion = async () => {
    return await peticionFetch('/reconciliacion/ejecutar', {
        method: 'POST'
    });
};

export const login = async (username, password) => {
    return await peticionFetch('/login', {
        method: 'POST',
        body: JSON.stringify({ username, password })
    });
};

export const fetchEstadoAccion = async (idAccion) => {
    return await peticionFetch(`/acciones/${idAccion}`);
};