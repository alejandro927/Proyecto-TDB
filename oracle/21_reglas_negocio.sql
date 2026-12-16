-- =====================================================================
-- 21_reglas_negocio.sql  -  RutaSur (Oracle)
-- Reglas de negocio del enunciado como triggers BEFORE. Se validan SIEMPRE:
-- cambios locales y cambios que aplica el motor como REPLICADOR (a
-- diferencia de los triggers de bitácora, estos NO ignoran a REPLICADOR).
-- Si un cambio replicado viola una regla, el trigger lo rechaza con
-- ORA-202xx y el motor (11) lo registra como conflicto REGLA_NEGOCIO.
-- Mismos criterios que los triggers de FlotaMax (MySQL, archivo 09).
--
-- Códigos (los mismos del 20; el número es la regla):
--   -20201 R1 estado del vehículo       -20208 R8 kilometraje
--   -20202 R2 doble reserva             -20209 R9 traslado
--   -20203 R3 licencia                  -20210 R10 capacidad de la sucursal
--   -20204 R4 ciclo de vida             -20211 R11 facturación
--   -20205 R5 contrato cerrado          -20212 R12 valor inválido
--   -20207 R7 vehículo de baja
--
-- Dónde vive cada regla:
--   R1, R2, R3, R4, R5  contrato_renta (compound: R2 consulta la misma tabla)
--   R3                  cliente_renta (no se quita la licencia con un contrato ACTIVO)
--   R7, R8, R12         vehiculo
--   R9, R10             traslado_vehiculo
--   R10, R12            ubicacion_vehiculo (compound: cuenta en la misma tabla)
--   R10, R12            sucursal
--   R11, R12            factura; R12 en detalle_factura, servicio_renta, modelo_vehiculo
--   R6 (efectos) no va aquí: lo hacen los procedimientos del 20.
--
-- Tabla mutante (ORA-04091): un trigger FOR EACH ROW no puede consultar su
-- propia tabla. R2 (otro contrato del mismo vehículo) y R10 (vehículos en
-- la sucursal) lo necesitan, así que van en COMPOUND TRIGGER: cada fila
-- se anota en una colección y la consulta se hace en AFTER STATEMENT,
-- cuando la tabla ya no está mutando. Las demás reglas consultan otras
-- tablas o solo :OLD/:NEW y van en triggers de fila normales.
-- Todo lo que se puede validar antes va en BEFORE EACH ROW: así R12 salta
-- con -20212 antes que los CHECK de 02_tablas.sql (ORA-02290 el motor lo
-- reintentaría en vez de registrarlo como conflicto).
--
-- Al insertar un contrato no se exige RESERVADO: la carga inicial trae
-- contratos ya cerrados. R4 se valida en los UPDATE.
-- "Una sola factura por contrato" (R11) la garantiza uk_factura_contrato
-- (ORA-00001; el motor lo registra como DUPLICIDAD).
--
-- Ejecutar como RUTASUR, después del 09 (usa pkg_bitacora.distinto).
-- Deshacer: al final del archivo.
-- =====================================================================
SET DEFINE OFF
SET SQLBLANKLINES ON

-- ---------------------------------------------------------------------
-- CONTRATOS: R1, R2, R3, R4, R5
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_contrato_renta
FOR INSERT OR UPDATE ON contrato_renta
COMPOUND TRIGGER

  TYPE t_reserva  IS RECORD (id_contrato NUMBER, id_vehiculo NUMBER, inicio DATE, fin DATE);
  TYPE t_reservas IS TABLE OF t_reserva INDEX BY PLS_INTEGER;
  g_reservas t_reservas;   -- contratos de la sentencia a revisar con R2

  -- TRUE si la fila queda como reserva vigente y cambió algo que afecta R2
  FUNCTION revisa_reserva(p_inserta IN BOOLEAN,
                          p_est_old IN VARCHAR2, p_est_new IN VARCHAR2,
                          p_veh_old IN NUMBER,   p_veh_new IN NUMBER,
                          p_ini_old IN DATE,     p_ini_new IN DATE,
                          p_fin_old IN DATE,     p_fin_new IN DATE,
                          p_eli_old IN VARCHAR2, p_eli_new IN VARCHAR2) RETURN BOOLEAN IS
  BEGIN
    RETURN p_est_new IN ('RESERVADO', 'ACTIVO') AND p_eli_new = 'N'
           AND (p_inserta
                OR pkg_bitacora.distinto(p_est_old, p_est_new)
                OR pkg_bitacora.distinto(p_veh_old, p_veh_new)
                OR pkg_bitacora.distinto(p_ini_old, p_ini_new)
                OR pkg_bitacora.distinto(p_fin_old, p_fin_new)
                OR pkg_bitacora.distinto(p_eli_old, p_eli_new));
  END revisa_reserva;

  BEFORE EACH ROW IS
    v_negocio  BOOLEAN;
    v_estado_v vehiculo.estado_operacion%TYPE;
    v_licencia cliente_renta.licencia_vigente%TYPE;
  BEGIN
    IF UPDATING THEN
      -- cambio de negocio (versión y fecha técnica no cuentan)
      v_negocio := pkg_bitacora.distinto(:OLD.id_cliente, :NEW.id_cliente)
                OR pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo)
                OR pkg_bitacora.distinto(:OLD.sucursal_retiro, :NEW.sucursal_retiro)
                OR pkg_bitacora.distinto(:OLD.sucursal_devolucion, :NEW.sucursal_devolucion)
                OR pkg_bitacora.distinto(:OLD.fecha_inicio, :NEW.fecha_inicio)
                OR pkg_bitacora.distinto(:OLD.fecha_fin, :NEW.fecha_fin)
                OR pkg_bitacora.distinto(:OLD.estado_contrato, :NEW.estado_contrato)
                OR pkg_bitacora.distinto(:OLD.prioridad, :NEW.prioridad)
                OR pkg_bitacora.distinto(:OLD.eliminado, :NEW.eliminado);
      -- R5: un contrato FINALIZADO o CANCELADO no se modifica
      IF v_negocio AND :OLD.estado_contrato IN ('FINALIZADO', 'CANCELADO') THEN
        RAISE_APPLICATION_ERROR(-20205, 'R5: el contrato ' || :OLD.id_contrato || ' está '
                                || :OLD.estado_contrato || ' y no se puede modificar');
      END IF;
      -- R4: solo RESERVADO -> ACTIVO, RESERVADO -> CANCELADO, ACTIVO -> FINALIZADO
      IF :OLD.estado_contrato <> :NEW.estado_contrato
         AND NOT ((:OLD.estado_contrato = 'RESERVADO' AND :NEW.estado_contrato IN ('ACTIVO', 'CANCELADO'))
                  OR (:OLD.estado_contrato = 'ACTIVO' AND :NEW.estado_contrato = 'FINALIZADO')) THEN
        RAISE_APPLICATION_ERROR(-20204, 'R4: el contrato ' || :OLD.id_contrato || ' no puede pasar de '
                                || :OLD.estado_contrato || ' a ' || :NEW.estado_contrato);
      END IF;
    END IF;

    IF revisa_reserva(INSERTING, :OLD.estado_contrato, :NEW.estado_contrato,
                      :OLD.id_vehiculo, :NEW.id_vehiculo, :OLD.fecha_inicio, :NEW.fecha_inicio,
                      :OLD.fecha_fin, :NEW.fecha_fin, :OLD.eliminado, :NEW.eliminado) THEN
      -- bloquear el vehículo: dos reservas simultáneas del mismo vehículo
      -- se validan una después de la otra (R2 en AFTER STATEMENT)
      BEGIN
        SELECT estado_operacion INTO v_estado_v
          FROM vehiculo
         WHERE id_vehiculo = :NEW.id_vehiculo
           FOR UPDATE;
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          v_estado_v := NULL;   -- lo rechaza la FK
      END;
      -- R1: al reservar (INSERT), al cambiar de vehículo o al activar
      IF (INSERTING
          OR pkg_bitacora.distinto(:OLD.id_vehiculo, :NEW.id_vehiculo)
          OR (:NEW.estado_contrato = 'ACTIVO' AND NVL(:OLD.estado_contrato, '-') <> 'ACTIVO'))
         AND v_estado_v IN ('RETENIDO', 'MANTENIMIENTO', 'BAJA') THEN
        RAISE_APPLICATION_ERROR(-20201, 'R1: el vehículo ' || :NEW.id_vehiculo || ' está ' || v_estado_v);
      END IF;
    END IF;

    -- R3: un contrato ACTIVO necesita cliente con licencia vigente
    IF :NEW.estado_contrato = 'ACTIVO' AND :NEW.eliminado = 'N'
       AND (INSERTING
            OR pkg_bitacora.distinto(:OLD.estado_contrato, :NEW.estado_contrato)
            OR pkg_bitacora.distinto(:OLD.id_cliente, :NEW.id_cliente)) THEN
      BEGIN
        SELECT licencia_vigente INTO v_licencia
          FROM cliente_renta
         WHERE id_cliente = :NEW.id_cliente;
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          v_licencia := NULL;
      END;
      IF NVL(v_licencia, 'N') <> 'S' THEN
        RAISE_APPLICATION_ERROR(-20203, 'R3: el cliente ' || :NEW.id_cliente || ' no tiene licencia vigente');
      END IF;
    END IF;
  END BEFORE EACH ROW;

  -- se anota aquí y no en BEFORE: en AFTER el id de identidad ya está asignado
  AFTER EACH ROW IS
    v_r t_reserva;
  BEGIN
    IF revisa_reserva(INSERTING, :OLD.estado_contrato, :NEW.estado_contrato,
                      :OLD.id_vehiculo, :NEW.id_vehiculo, :OLD.fecha_inicio, :NEW.fecha_inicio,
                      :OLD.fecha_fin, :NEW.fecha_fin, :OLD.eliminado, :NEW.eliminado) THEN
      v_r.id_contrato := :NEW.id_contrato;
      v_r.id_vehiculo := :NEW.id_vehiculo;
      v_r.inicio      := :NEW.fecha_inicio;
      v_r.fin         := :NEW.fecha_fin;
      g_reservas(g_reservas.COUNT + 1) := v_r;
    END IF;
  END AFTER EACH ROW;

  -- R2: ningún otro contrato RESERVADO/ACTIVO del mismo vehículo se cruza
  -- (fechas en hora local en los dos)
  AFTER STATEMENT IS
    v_otro NUMBER;
  BEGIN
    FOR i IN 1 .. g_reservas.COUNT LOOP
      SELECT MIN(id_contrato) INTO v_otro
        FROM contrato_renta
       WHERE id_vehiculo  = g_reservas(i).id_vehiculo
         AND id_contrato <> g_reservas(i).id_contrato
         AND eliminado    = 'N'
         AND estado_contrato IN ('RESERVADO', 'ACTIVO')
         AND fecha_inicio < g_reservas(i).fin
         AND fecha_fin    > g_reservas(i).inicio;
      IF v_otro IS NOT NULL THEN
        RAISE_APPLICATION_ERROR(-20202, 'R2: el vehículo ' || g_reservas(i).id_vehiculo
                                || ' ya tiene el contrato ' || v_otro || ' con fechas que se cruzan con el '
                                || g_reservas(i).id_contrato);
      END IF;
    END LOOP;
  END AFTER STATEMENT;

END trg_reg_contrato_renta;
/
SHOW ERRORS TRIGGER trg_reg_contrato_renta

-- ---------------------------------------------------------------------
-- CLIENTES: R3 (no se quita la licencia con un contrato ACTIVO)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_cliente_renta
BEFORE UPDATE OF licencia_vigente ON cliente_renta
FOR EACH ROW
DECLARE
  v_activos NUMBER;
BEGIN
  IF :OLD.licencia_vigente = 'S' AND :NEW.licencia_vigente <> 'S' THEN
    SELECT COUNT(*) INTO v_activos
      FROM contrato_renta
     WHERE id_cliente = :OLD.id_cliente AND estado_contrato = 'ACTIVO' AND eliminado = 'N';
    IF v_activos > 0 THEN
      RAISE_APPLICATION_ERROR(-20203, 'R3: el cliente ' || :OLD.id_cliente
                              || ' tiene un contrato ACTIVO y no puede quedar sin licencia');
    END IF;
  END IF;
END trg_reg_cliente_renta;
/
SHOW ERRORS TRIGGER trg_reg_cliente_renta

-- ---------------------------------------------------------------------
-- VEHÍCULOS: R7, R8, R12
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_vehiculo
BEFORE INSERT OR UPDATE ON vehiculo
FOR EACH ROW
BEGIN
  IF :NEW.kilometraje < 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: el kilometraje no puede ser negativo');
  END IF;
  IF UPDATING THEN
    IF :OLD.estado_operacion = 'BAJA' AND :NEW.estado_operacion <> 'BAJA' THEN
      RAISE_APPLICATION_ERROR(-20207, 'R7: el vehículo ' || :OLD.id_vehiculo
                              || ' está de BAJA y no puede pasar a ' || :NEW.estado_operacion);
    END IF;
    IF :NEW.kilometraje < :OLD.kilometraje THEN
      RAISE_APPLICATION_ERROR(-20208, 'R8: el kilometraje del vehículo ' || :OLD.id_vehiculo
                              || ' no puede bajar de ' || :OLD.kilometraje || ' a ' || :NEW.kilometraje);
    END IF;
  END IF;
END trg_reg_vehiculo;
/
SHOW ERRORS TRIGGER trg_reg_vehiculo

-- ---------------------------------------------------------------------
-- UBICACIÓN: R10, R12
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_ubicacion_vehiculo
FOR INSERT OR UPDATE ON ubicacion_vehiculo
COMPOUND TRIGGER

  TYPE t_sucursales IS TABLE OF BOOLEAN INDEX BY PLS_INTEGER;   -- índice = id_sucursal
  g_sucursales t_sucursales;   -- sucursales a las que entró un vehículo

  BEFORE EACH ROW IS
  BEGIN
    IF :NEW.nivel_combustible NOT BETWEEN 0 AND 100 THEN
      RAISE_APPLICATION_ERROR(-20212, 'R12: nivel de combustible inválido (0 a 100 %)');
    END IF;
    -- el vehículo entra a una sucursal (nuevo, cambio de sucursal o deja de estar eliminado)
    IF :NEW.eliminado = 'N'
       AND (INSERTING
            OR pkg_bitacora.distinto(:OLD.id_sucursal, :NEW.id_sucursal)
            OR :OLD.eliminado = 'S') THEN
      g_sucursales(:NEW.id_sucursal) := TRUE;
    END IF;
  END BEFORE EACH ROW;

  -- R10: la sucursal no supera su capacidad. Bloquea la sucursal para que
  -- dos sesiones no ocupen el último espacio al mismo tiempo.
  AFTER STATEMENT IS
    v_id       PLS_INTEGER;
    v_cap      sucursal.capacidad_vehiculos%TYPE;
    v_ocupados NUMBER;
  BEGIN
    v_id := g_sucursales.FIRST;
    WHILE v_id IS NOT NULL LOOP
      BEGIN
        SELECT capacidad_vehiculos INTO v_cap
          FROM sucursal
         WHERE id_sucursal = v_id
           FOR UPDATE;
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          v_cap := NULL;   -- lo rechaza la FK
      END;
      IF v_cap IS NOT NULL THEN
        SELECT COUNT(*) INTO v_ocupados
          FROM ubicacion_vehiculo
         WHERE id_sucursal = v_id AND eliminado = 'N';
        IF v_ocupados > v_cap THEN
          RAISE_APPLICATION_ERROR(-20210, 'R10: la sucursal ' || v_id || ' quedaría con '
                                  || v_ocupados || ' vehículos y su capacidad es ' || v_cap);
        END IF;
      END IF;
      v_id := g_sucursales.NEXT(v_id);
    END LOOP;
  END AFTER STATEMENT;

END trg_reg_ubicacion_vehiculo;
/
SHOW ERRORS TRIGGER trg_reg_ubicacion_vehiculo

-- ---------------------------------------------------------------------
-- SUCURSALES: R10 (la capacidad no baja de lo ocupado), R12
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_sucursal
BEFORE INSERT OR UPDATE ON sucursal
FOR EACH ROW
DECLARE
  v_ocupados NUMBER;
BEGIN
  IF :NEW.capacidad_vehiculos <= 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: la capacidad de la sucursal debe ser mayor que cero');
  END IF;
  IF UPDATING AND :NEW.capacidad_vehiculos < :OLD.capacidad_vehiculos THEN
    SELECT COUNT(*) INTO v_ocupados
      FROM ubicacion_vehiculo
     WHERE id_sucursal = :OLD.id_sucursal AND eliminado = 'N';
    IF v_ocupados > :NEW.capacidad_vehiculos THEN
      RAISE_APPLICATION_ERROR(-20210, 'R10: la sucursal ' || :OLD.id_sucursal || ' tiene ' || v_ocupados
                              || ' vehículos; la capacidad no puede bajar a ' || :NEW.capacidad_vehiculos);
    END IF;
  END IF;
END trg_reg_sucursal;
/
SHOW ERRORS TRIGGER trg_reg_sucursal

-- ---------------------------------------------------------------------
-- TRASLADOS: R9 (y R10 del destino)
-- Traslado histórico: si la ubicación del vehículo se actualizó en la
-- fecha del traslado o después, el traslado es del pasado (carga inicial
-- o un evento atrasado) y ya no se puede comparar con el estado actual:
-- solo se validan los datos de la fila. Un traslado nuevo (procedimiento
-- del 20, o el de MySQL, que llega antes que su cambio de ubicación)
-- siempre es posterior a la última ubicación.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_traslado_vehiculo
BEFORE INSERT OR UPDATE ON traslado_vehiculo
FOR EACH ROW
DECLARE
  v_actual   ubicacion_vehiculo.id_sucursal%TYPE;
  v_fecha_ub ubicacion_vehiculo.fecha_actualizacion%TYPE;
  v_estado_v vehiculo.estado_operacion%TYPE;
  v_cap      sucursal.capacidad_vehiculos%TYPE;
  v_ocupados NUMBER;
BEGIN
  -- datos de la fila
  IF :NEW.km_recorridos <= 0 THEN
    RAISE_APPLICATION_ERROR(-20209, 'R9: los km recorridos deben ser mayores que cero');
  END IF;
  IF :NEW.motivo NOT IN ('REBALANCEO', 'MANTENIMIENTO', 'DEVOLUCION') THEN
    RAISE_APPLICATION_ERROR(-20209, 'R9: motivo inválido (REBALANCEO, MANTENIMIENTO o DEVOLUCION)');
  END IF;
  IF :NEW.sucursal_destino = :NEW.sucursal_origen THEN
    RAISE_APPLICATION_ERROR(-20209, 'R9: la sucursal de destino debe ser distinta de la de origen');
  END IF;

  IF INSERTING THEN
    BEGIN
      SELECT id_sucursal, fecha_actualizacion INTO v_actual, v_fecha_ub
        FROM ubicacion_vehiculo
       WHERE id_vehiculo = :NEW.id_vehiculo AND eliminado = 'N';
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_actual   := NULL;
        v_fecha_ub := NULL;
    END;
    IF v_fecha_ub IS NULL OR v_fecha_ub < :NEW.fecha_traslado THEN
      -- traslado nuevo: tiene que salir de donde está el vehículo
      IF v_actual IS NULL OR v_actual <> :NEW.sucursal_origen THEN
        RAISE_APPLICATION_ERROR(-20209, 'R9: el vehículo ' || :NEW.id_vehiculo || ' no está en la sucursal '
                                || :NEW.sucursal_origen || ' (está en ' || NVL(TO_CHAR(v_actual), 'ninguna') || ')');
      END IF;
      BEGIN
        SELECT estado_operacion INTO v_estado_v FROM vehiculo WHERE id_vehiculo = :NEW.id_vehiculo;
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          v_estado_v := NULL;   -- lo rechaza la FK
      END;
      IF v_estado_v IS NOT NULL
         AND NOT (v_estado_v = 'DISPONIBLE'
                  OR (v_estado_v = 'MANTENIMIENTO' AND :NEW.motivo = 'MANTENIMIENTO')) THEN
        RAISE_APPLICATION_ERROR(-20209, 'R9: el vehículo ' || :NEW.id_vehiculo || ' está ' || v_estado_v
                                || ' (se traslada DISPONIBLE, o en MANTENIMIENTO con motivo MANTENIMIENTO)');
      END IF;
      -- R9 y R10: capacidad del destino (la revisa de nuevo el cambio de ubicación)
      BEGIN
        SELECT capacidad_vehiculos INTO v_cap FROM sucursal WHERE id_sucursal = :NEW.sucursal_destino;
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          v_cap := NULL;   -- lo rechaza la FK
      END;
      IF v_cap IS NOT NULL THEN
        SELECT COUNT(*) INTO v_ocupados
          FROM ubicacion_vehiculo
         WHERE id_sucursal = :NEW.sucursal_destino AND eliminado = 'N'
           AND id_vehiculo <> :NEW.id_vehiculo;
        IF v_ocupados + 1 > v_cap THEN
          RAISE_APPLICATION_ERROR(-20210, 'R10: la sucursal ' || :NEW.sucursal_destino || ' está llena ('
                                  || v_ocupados || ' de ' || v_cap || ' vehículos)');
        END IF;
      END IF;
    END IF;
  END IF;
END trg_reg_traslado_vehiculo;
/
SHOW ERRORS TRIGGER trg_reg_traslado_vehiculo

-- ---------------------------------------------------------------------
-- FACTURAS: R11, R12
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_factura
BEFORE INSERT OR UPDATE ON factura
FOR EACH ROW
DECLARE
  v_estado contrato_renta.estado_contrato%TYPE;
BEGIN
  IF :NEW.subtotal < 0 OR :NEW.isv < 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: subtotal e ISV no pueden ser negativos');
  END IF;
  IF :NEW.total <> :NEW.subtotal + :NEW.isv THEN
    RAISE_APPLICATION_ERROR(-20211, 'R11: el total (' || :NEW.total || ') no es subtotal + ISV ('
                            || (:NEW.subtotal + :NEW.isv) || ')');
  END IF;
  -- solo se factura un contrato FINALIZADO
  IF INSERTING THEN
    BEGIN
      SELECT estado_contrato INTO v_estado FROM contrato_renta WHERE id_contrato = :NEW.id_contrato;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_estado := NULL;   -- lo rechaza la FK
    END;
    IF v_estado <> 'FINALIZADO' THEN
      RAISE_APPLICATION_ERROR(-20211, 'R11: el contrato ' || :NEW.id_contrato || ' está ' || v_estado
                              || '; solo se factura uno FINALIZADO');
    END IF;
  END IF;
END trg_reg_factura;
/
SHOW ERRORS TRIGGER trg_reg_factura

-- ---------------------------------------------------------------------
-- R12 en las demás tablas con montos, días o capacidades
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER trg_reg_detalle_factura
BEFORE INSERT OR UPDATE ON detalle_factura
FOR EACH ROW
BEGIN
  IF :NEW.dias <= 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: los días de la línea deben ser mayores que cero');
  END IF;
  IF :NEW.subtotal < 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: el subtotal de la línea no puede ser negativo');
  END IF;
END trg_reg_detalle_factura;
/
SHOW ERRORS TRIGGER trg_reg_detalle_factura

CREATE OR REPLACE TRIGGER trg_reg_servicio_renta
BEFORE INSERT OR UPDATE ON servicio_renta
FOR EACH ROW
BEGIN
  IF :NEW.costo_diario < 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: el costo diario no puede ser negativo');
  END IF;
END trg_reg_servicio_renta;
/
SHOW ERRORS TRIGGER trg_reg_servicio_renta

CREATE OR REPLACE TRIGGER trg_reg_modelo_vehiculo
BEFORE INSERT OR UPDATE ON modelo_vehiculo
FOR EACH ROW
BEGIN
  IF :NEW.tarifa_diaria < 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: la tarifa diaria no puede ser negativa');
  END IF;
  IF :NEW.capacidad_pasajeros <= 0 THEN
    RAISE_APPLICATION_ERROR(-20212, 'R12: la capacidad de pasajeros debe ser mayor que cero');
  END IF;
END trg_reg_modelo_vehiculo;
/
SHOW ERRORS TRIGGER trg_reg_modelo_vehiculo

-- Verificación: 10 triggers trg_reg_ en ENABLED, sin errores
COLUMN trigger_name FORMAT A28
COLUMN table_name FORMAT A20
SELECT t.trigger_name, t.table_name, t.trigger_type, t.status, o.status AS compilacion
  FROM user_triggers t
  JOIN user_objects o ON o.object_name = t.trigger_name AND o.object_type = 'TRIGGER'
 WHERE t.trigger_name LIKE 'TRG\_REG\_%' ESCAPE '\'
 ORDER BY t.table_name;

-- =====================================================================
-- DESHACER (como RUTASUR)
-- DROP TRIGGER trg_reg_contrato_renta;
-- DROP TRIGGER trg_reg_cliente_renta;
-- DROP TRIGGER trg_reg_vehiculo;
-- DROP TRIGGER trg_reg_ubicacion_vehiculo;
-- DROP TRIGGER trg_reg_sucursal;
-- DROP TRIGGER trg_reg_traslado_vehiculo;
-- DROP TRIGGER trg_reg_factura;
-- DROP TRIGGER trg_reg_detalle_factura;
-- DROP TRIGGER trg_reg_servicio_renta;
-- DROP TRIGGER trg_reg_modelo_vehiculo;
-- Apagar sin borrar: ALTER TRIGGER <nombre> DISABLE;
-- =====================================================================
