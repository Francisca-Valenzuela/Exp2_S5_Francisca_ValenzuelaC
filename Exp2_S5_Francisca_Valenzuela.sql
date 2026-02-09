-- =============================================================================
-- SOLUCIÓN CÁLCULO DE APORTES SBIF
-- =============================================================================

SET SERVEROUTPUT ON;

-- Variable Bind para el año (Regla: Año actual - 1)
VAR b_anno_proceso NUMBER;
EXEC :b_anno_proceso := EXTRACT(YEAR FROM SYSDATE) - 1; 

DECLARE
    -- VARRAY 
    TYPE t_lista_transacciones IS VARRAY(2) OF VARCHAR2(50);
    v_tipos_validos t_lista_transacciones := t_lista_transacciones('Avance en Efectivo', 'Súper Avance en Efectivo');
    
    -- Registro PL/SQL 
    TYPE t_reg_calculo IS RECORD (
        monto_total    NUMBER,
        porc_aporte    NUMBER,
        valor_aporte   NUMBER
    );
    v_calculo t_reg_calculo;

    -- Variables de control
    v_contador_iteraciones NUMBER := 0;
    v_total_registros      NUMBER := 0;
    v_acum_monto_mes       NUMBER(12);
    v_acum_aporte_mes      NUMBER(12);
    
    -- Excepciones 
    e_rango_no_encontrado EXCEPTION;
    e_recurso_ocupado EXCEPTION;
    PRAGMA EXCEPTION_INIT(e_recurso_ocupado, -54);

    -- CURSOR 1: Resumen del año procesado
    CURSOR c_resumen_periodo IS
        SELECT DISTINCT 
               TO_CHAR(t.fecha_transaccion, 'MMYYYY') AS mes_anno,
               tt.cod_tptran_tarjeta,
               tt.nombre_tptran_tarjeta
        FROM TRANSACCION_TARJETA_CLIENTE t
        JOIN TIPO_TRANSACCION_TARJETA tt ON t.cod_tptran_tarjeta = tt.cod_tptran_tarjeta
        WHERE EXTRACT(YEAR FROM t.fecha_transaccion) = :b_anno_proceso
          AND (tt.nombre_tptran_tarjeta = v_tipos_validos(1) OR tt.nombre_tptran_tarjeta = v_tipos_validos(2))
        ORDER BY mes_anno ASC, tt.nombre_tptran_tarjeta ASC;

    -- CURSOR 2: Detalle Parametrizado
    CURSOR c_detalle_trans(p_mes VARCHAR2, p_tipo_cod NUMBER) IS
        SELECT c.numrun, c.dvrun, tc.nro_tarjeta, t.nro_transaccion,
               t.fecha_transaccion, tt.nombre_tptran_tarjeta, 
               t.monto_transaccion, t.monto_total_transaccion
        FROM CLIENTE c
        JOIN TARJETA_CLIENTE tc ON c.numrun = tc.numrun
        JOIN TRANSACCION_TARJETA_CLIENTE t ON tc.nro_tarjeta = t.nro_tarjeta
        JOIN TIPO_TRANSACCION_TARJETA tt ON t.cod_tptran_tarjeta = tt.cod_tptran_tarjeta
        WHERE TO_CHAR(t.fecha_transaccion, 'MMYYYY') = p_mes
          AND t.cod_tptran_tarjeta = p_tipo_cod
        ORDER BY t.fecha_transaccion ASC, c.numrun ASC;

    r_det c_detalle_trans%ROWTYPE;

BEGIN
    -- 1. Limpieza de tablas 
    BEGIN
        EXECUTE IMMEDIATE 'TRUNCATE TABLE DETALLE_APORTE_SBIF';
        EXECUTE IMMEDIATE 'TRUNCATE TABLE RESUMEN_APORTE_SBIF';
    EXCEPTION WHEN e_recurso_ocupado THEN 
        DBMS_OUTPUT.PUT_LINE('Error: Tablas bloqueadas.'); RAISE;
    END;

    -- 2. Conteo previo para validación de COMMIT final
    SELECT COUNT(*) INTO v_total_registros
    FROM TRANSACCION_TARJETA_CLIENTE t
    JOIN TIPO_TRANSACCION_TARJETA tt ON t.cod_tptran_tarjeta = tt.cod_tptran_tarjeta
    WHERE EXTRACT(YEAR FROM t.fecha_transaccion) = :b_anno_proceso
      AND (tt.nombre_tptran_tarjeta = v_tipos_validos(1) OR tt.nombre_tptran_tarjeta = v_tipos_validos(2));

    -- 3. Procesamiento principal
    FOR r_res IN c_resumen_periodo LOOP
        v_acum_monto_mes := 0;
        v_acum_aporte_mes := 0;

        OPEN c_detalle_trans(r_res.mes_anno, r_res.cod_tptran_tarjeta);
        LOOP
            FETCH c_detalle_trans INTO r_det;
            EXIT WHEN c_detalle_trans%NOTFOUND;

            -- CÁLCULO: Se usa la tabla TRAMO_APORTE_SBIF
            BEGIN
                SELECT porc_aporte_sbif 
                INTO v_calculo.porc_aporte
                FROM TRAMO_APORTE_SBIF
                WHERE r_det.monto_total_transaccion BETWEEN tramo_inf_av_sav AND tramo_sup_av_sav;

                v_calculo.valor_aporte := ROUND(r_det.monto_total_transaccion * (v_calculo.porc_aporte / 100));
            EXCEPTION
                WHEN NO_DATA_FOUND THEN RAISE e_rango_no_encontrado;
            END;

            INSERT INTO DETALLE_APORTE_SBIF VALUES (
                r_det.numrun, r_det.dvrun, r_det.nro_tarjeta, r_det.nro_transaccion,
                r_det.fecha_transaccion, r_det.nombre_tptran_tarjeta, 
                r_det.monto_total_transaccion, v_calculo.valor_aporte
            );

            -- Se acumula el MONTO TOTAL (con intereses)
            v_acum_monto_mes := v_acum_monto_mes + r_det.monto_total_transaccion;
            
            v_acum_aporte_mes := v_acum_aporte_mes + v_calculo.valor_aporte;
            v_contador_iteraciones := v_contador_iteraciones + 1;
        END LOOP;
        CLOSE c_detalle_trans;

        INSERT INTO RESUMEN_APORTE_SBIF VALUES (
            r_res.mes_anno, r_res.nombre_tptran_tarjeta, v_acum_monto_mes, v_acum_aporte_mes
        );
    END LOOP;

    -- 4. Validación de integridad de la transacción
    IF v_contador_iteraciones = v_total_registros AND v_total_registros > 0 THEN
        COMMIT;
        DBMS_OUTPUT.PUT_LINE('>>> PROCESO EXITOSO: ' || v_contador_iteraciones || ' registros guardados.');
    ELSE
        ROLLBACK;
        DBMS_OUTPUT.PUT_LINE('>>> ROLLBACK: Inconsistencia detectada o no hay datos para el año ' || :b_anno_proceso);
    END IF;

EXCEPTION
    WHEN e_rango_no_encontrado THEN
        ROLLBACK;
        IF c_detalle_trans%ISOPEN THEN CLOSE c_detalle_trans; END IF;
        DBMS_OUTPUT.PUT_LINE('ERROR: No se encontró tramo SBIF para un monto.');
    WHEN OTHERS THEN
        ROLLBACK;
        IF c_detalle_trans%ISOPEN THEN CLOSE c_detalle_trans; END IF;
        DBMS_OUTPUT.PUT_LINE('ERROR SISTEMA: ' || SQLERRM);
END;

/

-- =============================================================================
-- CONSULTAS DE VERIFICACIÓN
-- =============================================================================


-- Verificar DETALLE_APORTE_SBIF
SELECT * FROM DETALLE_APORTE_SBIF 
ORDER BY fecha_transaccion ASC, numrun ASC;


-- Verificar RESUMEN_APORTE_SBIF
-- Ordenamos por los últimos 4 caracteres (año) y luego los primeros 2 (mes)
SELECT * FROM RESUMEN_APORTE_SBIF 
ORDER BY SUBSTR(mes_anno, 3, 4) ASC, SUBSTR(mes_anno, 1, 2) ASC, tipo_transaccion ASC;

