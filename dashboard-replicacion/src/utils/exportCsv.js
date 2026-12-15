//Funcion para convertir un arreglo de objetos a formato CSV y descargarlo
export const exportarCSV = (datos, nombreArchivo = 'reporte.csv') => {
    if (!datos || datos.length === 0) {
        alert('No hay datos para reportar');
        return;
    }

    //Obtener cabeceras
    const cabeceras = Object.keys(datos[0]);

    //Crear la primera fila con las cabeceras
    const filaCabeceras = cabeceras.join(',');

    //Crear las filas con los datos
    const filasDatos = datos.map(obj => {
        return cabeceras.map(cabecera => {
            let valor = obj[cabecera] === null || obj[cabecera] === undefined ? '' : String(obj[cabecera]);
            //Si el valor contiene comas, comillas o saltos de linea se agrega entre comillas dobles internas
            if (valor.includes(',') || valor.includes('"') || valor.includes('\n')) {
                valor = `"${valor.replace(/"/g, '""')}"`; //Comillas dobles como internas
            }
            return valor;
        }).join(',');
    }).join('\n');

    //Unir todo
    const contenidoCSV = `${filaCabeceras}\n${filasDatos}`;

    //Crear el archivo y descargarlo
    const blob = new Blob([contenidoCSV], { type: 'text/csv;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.setAttribute('download', nombreArchivo);
    document.body.appendChild(link);
    link.click();
    document.body.removeChild(link);
};

//Exportar en JSON
export const exportarJSON = (datos, nombreArchivo = 'reporte.json') => {
    if (!datos || datos.length === 0) {
        alert('No hay datos para reportar');
        return;
    }

    //Convertir a JSON con formato
    const contenidoJSON = JSON.stringify(datos, null, 2);

    const blob = new Blob([contenidoJSON], { type: 'application/json;charset=utf-8;' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.setAttribute('download', nombreArchivo);
    document.body.appendChild(link);
    link.click();
    document.body.removeChild(link);
};