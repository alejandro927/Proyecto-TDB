//Definir permisos por rol
const PERMISOS_POR_ROL ={
    operador: {
        verDashboard:true,
        verConflictos:true,
        verDLQ:true,
        verReconciliacion:true,
        reprocesarDLQ:true,
        resolverConflicto:true,
        ejecutarReconciliacion:true,
        exportarLogs:true,
    },
    auditor: {
        verDashboard:true,
        verConflictos:true,
        verDLQ:true,
        verReconciliacion:true,
        reprocesarDLQ:false,
        resolverConflicto:false,
        ejecutarReconciliacion:false,
        exportarLogs:true,
    }
};

export const tienePermiso = (rol, permiso) => {
    if (!rol) return false;
    const permisos = PERMISOS_POR_ROL[rol];
    if (!permisos)return false;
    return permisos[permiso] === true;
};
export const esAuditor = (rol) => rol === 'auditor';