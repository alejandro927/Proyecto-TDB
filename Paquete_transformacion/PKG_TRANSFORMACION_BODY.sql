create or replace PACKAGE BODY PKG_TRANSFORMACION AS

	-- Transformaciones basicas

	-- Oracle char → mysql boolean (char(1) 's'/'n' → 0/1)
	FUNCTION bool_oracle_to_mysql(p_valor IN CHAR) RETURN NUMBER DETERMINISTIC is 
	begin
		IF UPPER(p_valor) = 'S' THEN
			RETURN 1;
		ELSE
			RETURN 0;
		END IF;
	END bool_oracle_to_mysql;


	-- Mysql boolean → oracle char (0/1 → char(1) 's'/'n')
	FUNCTION bool_mysql_to_oracle(p_valor IN NUMBER) RETURN CHAR DETERMINISTIC is 
	begin
		IF p_valor = 1 THEN
			RETURN 'S';
		ELSE
			RETURN 'N';
		END IF;
	END bool_mysql_to_oracle;

	-- Oracle date → mysql datetime (Hora local UTC-6 → UTC)
	FUNCTION fecha_oracle_to_mysql(p_fecha IN DATE) RETURN TIMESTAMP DETERMINISTIC is 
	begin
		-- Sumar 6 horas y se castea a TIMESTAMP para precision
		RETURN CAST(p_fecha + (c_offset_horas/24) AS TIMESTAMP);
	END fecha_oracle_to_mysql;

	-- Mysql datetime → oracle date (UTC → Hora local UTC-6)
	FUNCTION fecha_mysql_to_oracle(p_fecha IN TIMESTAMP) RETURN DATE DETERMINISTIC is 
	begin
		-- Restar 6 horas y se castea a DATE para evitar microsegundos y un error en oracle
		RETURN CAST(p_fecha - (c_offset_horas/24) AS DATE);
	END fecha_mysql_to_oracle;

	-- Truncar texto para evitar error en insercion en Oracle
	FUNCTION truncar_texto(p_texto IN VARCHAR2, p_limite IN NUMBER) RETURN VARCHAR2 DETERMINISTIC is
	begin
		-- Si el tecto es nulo
		IF p_texto IS NULL THEN
			RETURN NULL;
		END IF;
		-- Truncar el texto
		RETURN SUBSTR(p_texto, 1, p_limite);
	END truncar_texto;

	-- Tranformaciones de dominio

	-- Prioridad (oracle 1=alta → mysql 5=alta)
	FUNCTION prioridad_oracle_to_mysql(p_prioridad IN NUMBER) RETURN NUMBER DETERMINISTIC IS
	BEGIN
		-- Datos de diccionario dados por el ingeniero
		CASE p_prioridad
			WHEN 1 THEN RETURN 5;
			WHEN 2 THEN RETURN 3;
			WHEN 3 THEN RETURN 1;
			ELSER RETURN 3; -- Cualquier valor fuera de la escala obtendra el mas bajo
		END CASE;
	END prioridad_oracle_to_mysql;

	-- Prioridad (mysql 5=alta → oracle 1=alta)
	FUNCTION prioridad_mysql_to_oracle(p_prioridad IN NUMBER) RETURN NUMBER DETERMINISTIC IS
	BEGIN
		-- Datos de diccionario dados por el ingeniero
		CASE p_prioridad
			WHEN 1 THEN RETURN 3;
			WHEN 2 THEN RETURN 3;
			WHEN 3 THEN RETURN 2;
			WHEN 4 THEN RETURN 1;
			WHEN 5 THEN RETURN 1;
			ELSER RETURN 1; -- Cualquier valor fuera de la escala obtendra el mas bajo
		END CASE;
	END prioridad_mysql_to_oracle;

	-- Combustible (oracle 0-100 → mysql fracciones)
	FUNCTION combustible_oracle_to_mysql(p_porcentaje IN NUMBER) RETURN VARCHAR2 DETERMINISTIC IS
	BEGIN
		IF p_porcentaje BETWEEN 0 AND 12 THEN
			RETURN 'Vacío';
		ELSIF p_porcentaje BETWEEN 13 AND 37 THEN
			RETURN '1/4';
		ELSIF p_porcentaje BETWEEN 38 AND 62 THEN
			RETURN '1/2';
		ELSIF p_porcentaje BETWEEN 63 AND 87 THEN
			RETURN '3/2';
		ELSIF p_porcentaje BETWEEN 88 AND 100 THEN
			RETURN 'Lleno';
		ELSE
			RETURN 'Vacío';
		END IF;
	END combustible_oracle_to_mysql;

	-- Combustible (mysql fracciones → oracle 0-100)
	FUNCTION combustible_mysql_to_oracle(p_fraccion IN VARCHAR2) RETURN NUMBER DETERMINISTIC IS
	BEGIN
		-- Datos de diccionario dados por el ingeniero
		CASE p_fraccion
			WHEN 'Vacío' THEN RETURN 0;
			WHEN '1/4' THEN RETURN 25;
			WHEN '1/2' THEN RETURN 50;
			WHEN '3/4' THEN RETURN 75;
			WHEN 'Lleno' THEN RETURN 100;
			ELSER RETURN 0; -- Cualquier valor fuera de la escala obtendra el mas bajo
		END CASE;
	END combustible_mysql_to_oracle;

	-- Tranformaciones de moneda

	-- HNL → USD
	FUNCTION moneda_oracle_to_mysql(p_monto IN NUMBER) RETURN NUMBER DETERMINISTIC IS
	BEGIN
		-- (monto/tasa, redondeado a 2 decimales)
		RETURN ROUND(p_monto/c_tasa_cambio, 2);
	END moneda_oracle_to_mysql;

	-- USD → HNL
	FUNCTION moneda_mysql_to_oracle(p_monto IN NUMBER) RETURN NUMBER DETERMINISTIC IS
	BEGIN
		-- (monto*tasa, reondeo a 2 decimales)
		RETURN ROUND(p_monto*c_tasa_cambio, 2);
	END moneda_mysql_to_oracle;

	-- Tranformaciones especificas

	-- Placa oracle → mysql
	FUNCTION placa_oracle_to_mysql(p_placa IN VARCHAR2) RETURN VARCHAR2 DETERMINISTIC IS
	BEGIN
		-- Agregar el guion
		IF p_placa IS NOT NULL AND LENGTH(p_placa) = 7 THEN
			RETURN SUBSTR(p_placa, 1, 3) || '-' || SUBSTR(p_placa, 4);
		ELSE
			RETURN p_placa;
		END IF;
	END placa_oracle_to_mysql;

	-- Placa mysql → oracle
	FUNCTION placa_mysql_to_oracle(p_placa IN VARCHAR2) RETURN VARCHAR2 DETERMINISTIC IS
	BEGIN
		-- Quitar el guion
		IF p_placa IS NOT NULL
			RETURN REPLACE(p_placa, '-', '');
		ELSE
			RETURN p_placa;
		END IF;
	END placa_mysql_to_oracle;

	-- Pais oracle → mysql (HN → Honduras)
	FUNCTION pais_oracle_to_mysql(p_pais IN CHAR) RETURN VARCHAR2 DETERMINISTIC IS
		v_nombre VARCHAR2(80);
	BEGIN
		SELECT nombre_pais INTO v_nombre
		FROM catalogo_pais
		WHERE codigo_iso = p_pais;
		RETURN v_nombre;
	EXCEPTION
		WHEN NO_DATA_FOUND THEN
			RETURN NULL;	
	END pais_oracle_to_mysql;

	-- Pais mysql → oracle (Honduras → HN)
	FUNCTION pais_mysql_to_oracle(p_pais IN VARCHAR2) RETURN CHAR DETERMINISTIC IS
		v_codigo CHAR(2);
	BEGIN
		SELECT codigo_iso INTO v_codigo
		FROM catalogo_pais
		WHERE UPPER(nombre_pais) = UPPER(p_pais);
		RETURN v_codigo;
	EXCEPTION
		WHEN NO_DATA_FOUND THEN
			RETURN NULL;
	END pais_mysql_to_oracle;

END PKG_TRANSFORMACION;
/
