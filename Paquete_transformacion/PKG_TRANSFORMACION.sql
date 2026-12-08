create or replace package PKG_TRANSFORMACION as

	-- Constantes del negocio

	-- Tasa de cambio
	c_tasa_cambio CONSTANT NUMBER(10,4) := 24.80;
	-- Diferencia horaria
	c_offset_horas CONSTANT NUMBER :=6;

	-- Constantes de dominio
	c_tipo_documento CONSTANT VARCHAR2(30) := 'TIPO_DOCUMENTO';
	c_tipo_sucursal CONSTANT VARCHAR2(30) := 'TIPO_SUCURSAL';
	c_categoria_modelo CONSTANT VARCHAR2(30) := 'CATEGORIA_MODELO';
	c_estado_vehiculo CONSTANT VARCHAR2(30) := 'ESTADO_VEHICULO';
	c_estado_contrato CONSTANT VARCHAR2(30) := 'ESTADO_CONTRATO';
	c_tipo_servicio CONSTANT VARCHAR2(30) := 'TIPO_SERVICIO';
	c_motivo_traslado CONSTANT VARCHAR2(30) := 'MOTIVO_TRASLADO';

	-- Constantes de direccion
	c_oracle_to_mysql CONSTANT VARCHAR2(30) := 'ORA_TO_MYSQL';
	c_mysql_to_oracle CONSTANT VARCHAR2(30) := 'MYSQL_TO_ORA';

	-- Transformaciones basicas

	-- Oracle char → mysql boolean (char(1) 's'/'n' → 0/1)
	FUNCTION bool_oracle_to_mysql(p_valor IN CHAR) RETURN NUMBER DETERMINISTIC;

	-- Mysql boolean → oracle char (0/1 → char(1) 's'/'n')
	FUNCTION bool_mysql_to_oracle(p_valor IN NUMBER) RETURN CHAR DETERMINISTIC;

	-- Oracle date → mysql datetime (Hora local UTC-6 → UTC)
	FUNCTION fecha_oracle_to_mysql(p_fecha IN DATE) RETURN TIMESTAMP DETERMINISTIC;

	-- Mysql datetime → oracle date (UTC → Hora local UTC-6)
	FUNCTION fecha_mysql_to_oracle(p_fecha IN TIMESTAMP) RETURN DATE DETERMINISTIC;

	-- Truncar texto para evitar error en insercion en Oracle
	FUNCTION truncar_texto(p_texto IN VARCHAR2, p_limite IN NUMBER) RETURN VARCHAR2 DETERMINISTIC;

	-- Tranformaciones de dominio

	-- Prioridad (oracle 1=alta → mysql 5=alta)
	FUNCTION prioridad_oracle_to_mysql(p_prioridad IN NUMBER) RETURN NUMBER DETERMINISTIC;

	-- Prioridad (mysql 5=alta → oracle 1=alta)
	FUNCTION prioridad_mysql_to_oracle(p_prioridad IN NUMBER) RETURN NUMBER DETERMINISTIC;

	-- Combustible (oracle 0-100 → mysql fracciones)
	FUNCTION combustible_oracle_to_mysql(p_porcentaje IN NUMBER) RETURN VARCHAR2 DETERMINISTIC;

	-- Combustible (mysql fracciones → oracle 0-100)
	FUNCTION combustible_mysql_to_oracle(p_fraccion IN VARCHAR2) RETURN NUMBER DETERMINISTIC;

	-- Tranformaciones de moneda

	-- HNL → USD
	FUNCTION moneda_oracle_to_mysql(p_monto IN NUMBER) RETURN NUMBER DETERMINISTIC;

	-- USD → HNL
	FUNCTION moneda_mysql_to_oracle(p_monto IN NUMBER) RETURN NUMBER DETERMINISTIC;

	-- Tranformaciones especificas

	-- Placa oracle → mysql
	FUNCTION placa_oracle_to_mysql(p_placa IN VARCHAR2) RETURN VARCHAR2 DETERMINISTIC;

	-- Placa mysql → oracle
	FUNCTION placa_mysql_to_oracle(p_placa IN VARCHAR2) RETURN VARCHAR2 DETERMINISTIC;

	-- Pais oracle → mysql (HN → Honduras)
	FUNCTION pais_oracle_to_mysql(p_pais IN CHAR) RETURN VARCHAR2 DETERMINISTIC;

	-- Pais mysql → oracle (Honduras → HN)
	FUNCTION pais_mysql_to_oracle(p_pais IN VARCHAR2) RETURN CHAR DETERMINISTIC;

	-- tranformacion de ENUMS

	FUNCTION mapear_enum(p_dominio IN VARCHAR2, p_valor IN VARCHAR2, p_direccion IN VARCHAR2) RETURN VARCHAR2 DETERMINISTIC;

END PKG_TRANSFORMACION;
/