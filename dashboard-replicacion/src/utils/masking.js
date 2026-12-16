// Ocultar correos 
export const maskEmail = (email) => {
    if (!email || !email.includes('@')) return email;
    const [user, domain] = email.split('@');
    const maskedUser = user.length > 2 ? `${user[0]}***${user[user.length - 1]}` : '***';
    const domainParts = domain.split('.');
    const maskedDomain = domainParts.map(part => part.length > 2 ? `${part[0]}***` : part).join('.');
    return `${maskedUser}@${maskedDomain}`;
};

// Ocultar numeros de telefono
export const maskPhone = (phone) => {
    if (!phone) return phone;
    const str = String(phone);
    if (str.length < 4) return '****';
    const visibleInit = str.slice(0, Math.floor(str.length / 3));
    const visibleFin = str.slice(-2);
    return `${visibleInit}****${visibleFin}`;
};

//Ocultar documentos de identidad
export const maskDocument = (doc) => {
    if (!doc) return doc;
    const str = String(doc);
    if (str.length < 6) return '******';
    return `${str.slice(0, 4)}****${str.slice(-4)}`;
};

//
export const maskJSONData = (data) => {
    if (!data) return data;
    const maskedData = {... data};

    //Oracle
    if(maskedData.email) maskedData.email = maskEmail(maskedData.email);
    if(maskedData.telefono_contacto) maskedData.telefono_contacto = maskPhone(maskedData.telefono_contacto);
    if(maskedData.documento) maskedData.documento = maskDocument(maskedData.documento);

    //Mysql
    if(maskedData.correo) maskedData.correo = maskEmail(maskedData.correo);
    if(maskedData.telefono) maskedData.telefono = maskPhone(maskedData.telefono);
    if(maskedData.num_documento) maskedData.num_documento = maskDocument(maskedData.num_documento);
    
    return maskedData;
}
