-- ============================================================================
-- ESTRUCTURA DE LA QUERY: Dependencias entre CTEs (versión optimizada)
-- ============================================================================
--
--  Cambios respecto a la versión sin optimizar:
--    [OPT 1] base_pvar eliminado (era huérfano).
--    [OPT 2] fb_value pre-calcula flags has_* por cuenta (tech / speed /
--            tv / disney) — evita 12 subqueries IN en base_perfilada.
--    [OPT 3] base_perfilada y base_final usan LEFT JOIN en lugar de
--            IN (subquery) sobre base_candidatos, base_cvm_up, pvar y
--            base_modem.
--    [OPT 4] CTEs de deduplicación a nivel cuenta para evitar fan-out al
--            convertir IN (subquery) -> LEFT JOIN. Garantiza 1 fila/cuenta:
--              base_candidatos_acct -> 1 fila/cuenta con flag is_price_increase.
--                                      pi_bill_cat y base_perfilada usan ESTA,
--                                      no base_candidatos directo.
--              base_fmc_acct        -> 1 fila/cuenta. Si la fuente tiene varios
--                                      tipo_convergente por cuenta_fijo, prioriza
--                                      el más fuerte: real_fmc > near_fmc > no_fmc.
--              pvar_acct            -> 1 fila/cuenta. Colapsa la granularidad
--                                      cuenta x cust_prod_no x price_var_code.
--                                      Prioriza el código más restrictivo:
--                                      1.pvar 100% > 2.pvar 5% > 3.pvar_10 > 4.other.
--    Lógica y outputs IDÉNTICOS a la versión previa.
--
--  ──── HOJAS (sin dependencias de otros CTEs) ────────────────────────────
--    parameters   base_candidatos   insta_date   pi_ly
--    base_front   base_fmc          base_cvm_up
--
--  ──── NIVEL 1  (solo parameters) ────────────────────────────────────────
--    parameters ──┬──> base_ciclo
--                 ├──> churn_score_model
--                 └──> pvar
--    base_candidatos ──> base_candidatos_acct  (dedup a 1 fila/cuenta)
--    base_fmc        ──> base_fmc_acct         (dedup a 1 fila/cuenta)
--    pvar            ──> pvar_acct             (dedup a 1 fila/cuenta)
--
--  ──── NIVEL 2 ───────────────────────────────────────────────────────────
--    base_ciclo + base_candidatos_acct   ──> pi_bill_cat
--    base_ciclo + parameters              ──> base_cis
--    base_ciclo + base_cis + parameters   ──> base_modem
--
--  ──── NIVEL 3 ───────────────────────────────────────────────────────────
--    pi_bill_cat + insta_date + pi_ly  ──> base_previa
--    base_cis    + base_front           ──> base_fb
--
--  ──── NIVEL 4 ───────────────────────────────────────────────────────────
--    base_fb  ──> fb_value   (incluye flags has_* pre-calculados)
--
--  ──── NIVEL 5 ───────────────────────────────────────────────────────────
--    base_previa + fb_value  ──> base_cat_mrc
--
--  ──── NIVEL 6 ───────────────────────────────────────────────────────────
--    base_cat_mrc + base_fmc_acct + churn_score_model  ──> base_fmc_flag
--
--  ──── NIVEL 7 ───────────────────────────────────────────────────────────
--    base_fmc_flag + base_candidatos_acct  ──> base_perfilada
--    (los flags has_* ya vienen en base_fmc_flag, no se vuelve a leer base_cis)
--
--  ──── NIVEL 8 ───────────────────────────────────────────────────────────
--    base_perfilada + base_cvm_up + pvar_acct + base_modem  ──> base_final
--
--  ──── NIVEL 9  (bifurcación) ────────────────────────────────────────────
--    base_final ──┬──> base_rcoe
--                 └──> grupo_control
--
--  ──── NIVEL 10 ──────────────────────────────────────────────────────────
--    base_rcoe                  ──> base_margen
--    base_rcoe + grupo_control  ──> base_post_pi
--
--  ──── NIVEL 11  (SALIDA) ────────────────────────────────────────────────
--    base_post_pi + base_margen  ──> base_fijo  ──>  SELECT * FROM base_fijo
--
-- ----------------------------------------------------------------------------
-- Flujo lógico:
--   1)  parameters         -> Fecha de corte (ayer). Centraliza los filtros de
--                             partición date(dt) en todos los CTEs.
--   2)  base_candidatos    -> Universo de cuentas marcadas por modelos
--                             (incluye class_acct = 'price_increase').
--   3)  base_ciclo         -> Universo activa fijo residencial: clientes con
--                             al menos un RGU (Voz/BB/TV) y MRC > 0.
--                             Calcula bill_day, adv_bill_flag, provincia y xp.
--   4)  pi_bill_cat        -> Cruza activa con candidatos del modelo y
--                             clasifica el momento de facturación.
--   5)  insta_date / pi_ly -> Fecha de instalación más reciente y cuentas con
--                             PI aplicado en ejecuciones anteriores.
--   6)  base_previa        -> Activa + clase del modelo + tenure + flag PI ly.
--   7)  base_cis           -> Productos activos del cliente con product_name
--                             canónico (velocidad BB, tier de TV, Disney).
--   8)  base_front / base_fb / fb_value -> MRC actual vs MRC equivalente
--                             a precio front-book + flags has_* a nivel cuenta.
--   9)  base_cat_mrc       -> Brecha vs FB (7 buckets), tenure_cat, cat_fb_2.
--  10)  churn_score_model
--       base_fmc / base_fmc_flag -> Adjunta convergencia FMC y decil de churn.
--  11)  base_perfilada     -> Capa de negocio: simulación PI (5% lineal y
--                             escalonado), tecnología, velocidad, tier TV,
--                             flag Disney — derivados de los has_* de fb_value.
--  12)  pvar / base_modem  -> Price-variations vigentes (descuentos activos)
--                             y modelo de módem instalado (HFC vs FTTH).
--  13)  base_cvm_up        -> Cuentas con upsell CVM 2026 (a excluir).
--  14)  base_final         -> Aplica reglas finales de elegibilidad.
--                             pi_group = 'Jun' = candidato del mes actual.
--  15)  base_rcoe          -> Asigna combinación de retention offers (7
--                             escenarios) según tecnología, velocidad, TV
--                             y pvar vigente.
--  16)  base_margen        -> Margen mensual por cuenta + bucket.
--  17)  grupo_control      -> Asignación determinística de grupo de control
--                             vía hash MD5 mod 100 (0-4 = Control_group ≈5%).
--  18)  base_post_pi       -> RCOE + grupo de control + buckets de brecha vs
--                             FB tras aplicar los escenarios PI.
--  19)  base_fijo          -> Salida final: agrega margen y flag tv_d_standar
--                             (candidato a migrar a Disney+).
-- ============================================================================

WITH parameters AS (
    -- Fecha de referencia para filtrar particiones en el resto de CTEs.
    -- view_date : día anterior (snapshot diario de DNA, CIS, score y pvar).
    -- Se usa en TODOS los filtros date(dt) de tablas particionadas para
    -- garantizar partition pruning y consistencia entre fuentes.
    SELECT current_date - INTERVAL '1' DAY AS view_date
),

base_candidatos AS (
    -- Universo de cuentas generado por modelos analíticos.
    -- Incluye varias clases (class_acct) — la más relevante para esta
    -- ejecución es 'price_increase'. Se usa más adelante para:
    --   * Marcar model_flag en base_perfilada.
    --   * Filtrar el grupo elegible en base_final (pi_group = 'Jun').
    SELECT *
    FROM "cwp-analytics"."base_modelo"
    -- where class_acct = 'price_increase'  -- filtrado se aplica downstream
),

base_candidatos_acct AS (
    -- [OPT 4] Dedup a 1 fila por cuenta.
    -- base_candidatos puede traer varias filas por cuenta si el modelo asigna
    -- más de un class_acct al mismo cliente. Si esto se usara directamente en
    -- LEFT JOIN aguas abajo (pi_bill_cat / base_perfilada) cada cuenta se
    -- multiplicaría por el número de class_acct distintos.
    --
    -- Estrategia:
    --   * is_price_increase     : flag 0/1. 1 si la cuenta tiene al menos una
    --                              fila con class_acct = 'price_increase'.
    --   * class_acct_priorizado : si la cuenta es 'price_increase' se usa ese
    --                              valor (es el class_acct relevante para
    --                              pi_bill_cat.class_acct y para la regla
    --                              de elegibilidad en base_final). Si no,
    --                              cualquier otro class_acct disponible.
    SELECT
        cuenta,
        MAX(CASE WHEN class_acct = 'price_increase' THEN 1 ELSE 0 END) AS is_price_increase,
        -- Si la cuenta tiene class_acct = 'price_increase' lo elegimos
        -- (es el valor que la lógica de elegibilidad busca en base_final).
        -- En caso contrario tomamos cualquiera de los class_acct disponibles
        -- (max alfabético — determinístico y suficiente para el resto del flujo).
        COALESCE(
            MAX(CASE WHEN class_acct = 'price_increase' THEN class_acct END),
            MAX(class_acct)
        ) AS class_acct
    FROM base_candidatos
    GROUP BY cuenta
),

base_ciclo AS (
    -- Universo activa fijo residencial.
    -- Filtros de negocio:
    --   * Cliente residencial (act_cust_typ = 'R')
    --   * Cuenta fija o convergente fijo-móvil (fix_mov_flg IN ('F','FM'))
    --   * Excluye cuentas canceladas (act_acct_stat NOT IN ('C'))
    --   * Debe tener al menos un servicio activo (qty>0) Y facturando (amt>0)
    --     en alguno de los pilares: Voz / BB / TV.
    -- Derivaciones:
    --   * xp_descrip   : 1P/2P/3P/+4P según cantidad de RGUs fijos.
    --   * bill_day     : día calendario de facturación, normalizado desde
    --                    el código de ciclo act_blng_cycl (1..27).
    --   * adv_bill_flag: 1 si la cuenta factura por adelantado
    --                    (property ACCT_ADVANCE_BILLING = 'Y').
    --   * provincia    : agrupación regional desde act_rgn_cd.
    SELECT
        TRIM(CAST(act_acct_cd AS varchar)) AS cuenta,
        act_acct_stat,
        act_blng_cycl,
        COALESCE(fi_tot_mrc_qty, 0) AS fi_tot_mrc_qty,
        COALESCE(fi_tot_mrc_amt, 0) AS fi_tot_mrc_amt,
        COALESCE(fi_vo_mrc_qty,  0) AS fi_vo_mrc_qty,
        COALESCE(fi_bb_mrc_qty,  0) AS fi_bb_mrc_qty,
        COALESCE(fi_tv_mrc_qty,  0) AS fi_tv_mrc_qty,
        CASE WHEN COALESCE(fi_tot_mrc_qty, 0) = 1 THEN '1P'
             WHEN COALESCE(fi_tot_mrc_qty, 0) = 2 THEN '2P'
             WHEN COALESCE(fi_tot_mrc_qty, 0) = 3 THEN '3P'
             ELSE '+4P'
             END AS xp_descrip,
        CASE WHEN act_blng_cycl IN ('C')           THEN 1
             WHEN act_blng_cycl IN ('D')           THEN 3
             WHEN act_blng_cycl IN ('E')           THEN 4
             WHEN act_blng_cycl IN ('F')           THEN 5
             WHEN act_blng_cycl IN ('G', 'H', 'T') THEN 6
             WHEN act_blng_cycl IN ('I', 'J')      THEN 7
             WHEN act_blng_cycl IN ('K')           THEN 8
             WHEN act_blng_cycl IN ('L')           THEN 9
             WHEN act_blng_cycl IN ('M', 'N')      THEN 10
             WHEN act_blng_cycl IN ('O')           THEN 11
             WHEN act_blng_cycl IN ('A')           THEN 12
             WHEN act_blng_cycl IN ('U')           THEN 14
             WHEN act_blng_cycl IN ('Q')           THEN 16
             WHEN act_blng_cycl IN ('R')           THEN 19
             WHEN act_blng_cycl IN ('V')           THEN 20
             WHEN act_blng_cycl IN ('B')           THEN 22
             WHEN act_blng_cycl IN ('S')           THEN 23
             WHEN act_blng_cycl IN ('X')           THEN 25
             WHEN act_blng_cycl IN ('W', 'Y')      THEN 27
             END AS bill_day,
        CASE WHEN TRIM(CAST(act_acct_cd AS varchar)) IN (
                    SELECT TRIM(CAST(asp_acct_no AS varchar)) AS cuenta
                    FROM "transform-cwp-stage-dev"."cst_acct_serv_property"
                    WHERE asp_property_id = 'ACCT_ADVANCE_BILLING'
                      AND date(dt) = (SELECT view_date FROM parameters)
                      AND asp_property_value = 'Y'
                ) THEN 1 ELSE 0
             END AS adv_bill_flag,
        CASE act_rgn_cd
             WHEN 'VER' THEN 'Veraguas'
             WHEN 'SAB' THEN 'Panama'
             WHEN 'PZC' THEN 'Panama'
             WHEN 'PZB' THEN 'Panama'
             WHEN 'PZA' THEN 'Panama'
             WHEN 'PTV' THEN 'Panama'
             WHEN 'PNO' THEN 'Panama Oeste'
             WHEN 'PEN' THEN 'Cocle'
             WHEN 'LST' THEN 'Los Santos'
             WHEN 'HER' THEN 'Herrera'
             WHEN 'COL' THEN 'Colon'
             WHEN 'CLE' THEN 'Cocle'
             WHEN 'CIS' THEN 'Panama Oeste'
             WHEN 'CHI' THEN 'Chiriqui'
             WHEN 'BOC' THEN 'Bocas del Toro'
             WHEN 'AGU' THEN 'Cocle'
             ELSE 'Otro'
             END AS provincia
    FROM "transform-cwp-stage-dev"."dna_conv_account"
    WHERE date(dt) = (SELECT view_date FROM parameters)
      AND act_cust_typ = 'R'
      AND fix_mov_flg IN ('F', 'FM')
      AND (fi_vo_mrc_qty > 0 OR fi_bb_mrc_qty > 0 OR fi_tv_mrc_qty > 0)
      AND act_acct_stat NOT IN ('C')
      AND (fi_vo_mrc_amt > 0 OR fi_bb_mrc_amt > 0 OR fi_tv_mrc_amt > 0)
),

pi_bill_cat AS (
    -- Cruza la base activa con candidatos del modelo y clasifica el momento
    -- del ciclo de facturación. Esto define cuándo se le puede aplicar el PI
    -- al cliente sin afectar facturas en curso.
    --   * '1. ciclo adelantado' : factura por adelantado (adv_bill_flag = 1)
    --   * '2. ciclo vencido'    : bill_day entre 1 y 11 (factura ya pasó)
    --   * '3. ciclo corriente'  : bill_day > 11 (factura próxima)
    SELECT
        b.cuenta,
        a.class_acct,
        CASE WHEN b.adv_bill_flag = 1                  THEN '1. ciclo adelantado'
             WHEN b.bill_day >= 1 AND b.bill_day <= 11 THEN '2. ciclo vencido'
             WHEN b.bill_day > 11                      THEN '3.ciclo corriente'
             END AS bill_type,
        b.act_acct_stat,
        b.act_blng_cycl,
        b.bill_day,
        b.fi_vo_mrc_qty,
        b.fi_bb_mrc_qty,
        b.fi_tv_mrc_qty,
        b.fi_tot_mrc_qty,
        b.fi_tot_mrc_amt,
        b.xp_descrip,
        b.provincia
    FROM base_ciclo AS b
    -- [OPT 4] Usar base_candidatos_acct (1 fila/cuenta) en lugar de
    -- base_candidatos directo, que puede multiplicar si una cuenta tiene
    -- varios class_acct.
    LEFT JOIN base_candidatos_acct AS a ON b.cuenta = a.cuenta
),

insta_date AS (
    -- Fecha de instalación más reciente conocida por cuenta.
    -- Se toma del último snapshot disponible en base_activa_fijo y se usa
    -- aguas abajo para calcular tenure (meses desde instalación).
    -- Granularidad: 1 fila por cuenta.
    SELECT
        cuenta,
        MAX(TRY_CAST(cust_start_date AS date)) AS cust_start_date
    FROM (
        SELECT
            CAST(act_acct_cd AS varchar) AS cuenta,
            cust_start_date,
            tenure_1,
            dt,
            ROW_NUMBER() OVER (
                PARTITION BY CAST(act_acct_cd AS varchar)
                ORDER BY date(dt) DESC
            ) AS rn
        FROM "cwp-churn"."base_activa_fijo"
        WHERE date(dt) = (SELECT MAX(date(dt)) AS dt FROM "cwp-churn"."base_activa_fijo")
          AND cust_start_date IS NOT NULL
    )
    WHERE rn = 1
    GROUP BY 1
),

pi_ly AS (
    -- Cuentas que ya recibieron Price Increase en ejecuciones anteriores.
    -- Sirve para excluirlas (o etiquetarlas) y evitar aumentos repetidos.
    SELECT DISTINCT TRIM(CAST(cuenta AS varchar)) AS cuenta
    FROM "cwp-churn"."price_increase"
),

base_previa AS (
    -- Une pi_bill_cat (activa + clase del modelo + tipo de ciclo) con:
    --   * insta_date : agrega mes_instal (mes truncado de instalación)
    --   * pi_ly      : agrega pi_ly_flag (1 si la cuenta ya recibió PI antes)
    -- Granularidad: 1 fila por cuenta.
    --
    -- [OPT 3] pi_ly_flag se deriva por LEFT JOIN en lugar de IN (subquery).
    SELECT
        a.*,
        date_trunc('month', b.cust_start_date) AS mes_instal,
        CASE WHEN c.cuenta IS NOT NULL THEN 1 ELSE 0 END AS pi_ly_flag
    FROM pi_bill_cat AS a
    LEFT JOIN insta_date AS b ON a.cuenta = b.cuenta
    LEFT JOIN pi_ly      AS c ON a.cuenta = c.cuenta
),

base_cis AS (
    -- Detalle de productos activos por cuenta desde CIS.
    -- Una fila por servicio (cuenta x serv_no) con su producto, cargo y
    -- product_name canónico (velocidad BB, tier TV, con/sin Disney).
    -- Pilares incluidos: TV Digital Planes, Internet Acceso, Voz Servicios.
    -- Sólo cuentas fijas o convergentes (fix_mov_flg IN ('F','FM')).
    -- Volumen aproximado: ~893k filas.
    SELECT
        a.*,
        b.fi_tot_mrc_qty,
        b.fi_tot_mrc_amt
    FROM (
        SELECT
            TRIM(CAST(acct_no AS varchar)) AS cuenta,
            acct_stat,
            serv_type,
            cust_prod_no,
            serv_no,
            product_code,
            familia,
            cargo,
            TRIM(nom_product) AS nom_product,
            CASE WHEN CAST(product_code AS varchar) IN ('1403','1420','1440','1441','1468','1472','1473','1483','1565','1580','1581','1586','1591','1592','1620','1644','1645','1743','1744','2539','2540','3509','3536') THEN 'Less than 300 MB'
                 WHEN CAST(product_code AS varchar) IN ('3850','3851','3855','3856') THEN 'Less than 300 MB with Disney'
                 WHEN CAST(product_code AS varchar) IN ('1474','1475','1484','1566','1593','2538','2541','3427') THEN '300 MB'
                 WHEN CAST(product_code AS varchar) IN ('3852','3857') THEN '300 MB with Disney'
                 WHEN CAST(product_code AS varchar) IN ('1406','1442','1444','1463','1477','1478','1479','1549','1587','1594','1595','2062','2534','2542','3406') THEN '600 & 750 MB'
                 WHEN CAST(product_code AS varchar) IN ('3853','3858') THEN '600 MB with Disney'
                 WHEN CAST(product_code AS varchar) IN ('1407','1589','1596','1748','2535','2536','2543','2923','3407','3428','3446') THEN '1.000 MB'
                 WHEN CAST(product_code AS varchar) IN ('2063','3854','3859','2537') THEN '1.000 MB with Disney'
                 WHEN CAST(product_code AS varchar) IN ('1405','3400','3611','3612','3615','3616','3617') THEN 'Plan_viajero_bb'
                 WHEN CAST(product_code AS varchar) IN ('31003','35000','35001','35003','35004','40001','40056','41004','41108','42004','42008','42504','35010','35011') THEN 'TV Esencial'
                 WHEN CAST(product_code AS varchar) IN ('44201','44301') THEN 'TV Esencial with Disney'
                 WHEN CAST(product_code AS varchar) IN ('40005','41005','42005','42014','42015','42505') THEN 'TV premium lite'
                 WHEN CAST(product_code AS varchar) IN ('44202','44302') THEN 'TV premium lite with Disney'
                 WHEN CAST(product_code AS varchar) IN ('20004','31000','31007','33000','40002','40043','40057','41001','41006','41008','42001','42006','42009','42501','42506','43502') THEN 'TV premium'
                 WHEN CAST(product_code AS varchar) IN ('44203','44303') THEN 'TV premium with Disney'
                 WHEN CAST(product_code AS varchar) IN ('20005','20033','31001','31002','31006','40003','40004','40042','41002','41003','41007','42002','42003','42007','42507') THEN 'TV premium total'
                 WHEN CAST(product_code AS varchar) IN ('44204','44304') THEN 'TV premium total with Dinsey'
                 END AS product_name
        FROM "transform-cwp-stage-dev"."clientes_activos_cis"
        WHERE date(dt) = (SELECT view_date FROM parameters)
          AND TRIM(familia) IN ('TV Digital Planes', 'Internet Acceso', 'Voz Servicios')
          AND fix_mov_flg IN ('F', 'FM')
    ) AS a
    LEFT JOIN base_ciclo AS b ON a.cuenta = b.cuenta
),

base_front AS (
    -- Tabla de precios front-book vigente: precio por product_code según
    -- mix (1P/2P/3P). Se toma el último snapshot disponible y sólo
    -- productos con oferta válida (oferta IS NOT NULL).
    SELECT
        product_code,
        precio_1p,
        precio_2p,
        precio_3p
    FROM "dataload-cwp-npa-pro"."tabla_precios_fix"
    WHERE date(dt) = (SELECT MAX(date(dt)) FROM "dataload-cwp-npa-pro"."tabla_precios_fix")
      AND oferta IS NOT NULL
),

base_fb AS (
    -- Para cada servicio del cliente (base_cis) se asigna el precio front-book
    -- correspondiente a su producto, eligiendo la columna de precio según el
    -- número total de productos fijos de la cuenta:
    --   * fi_tot_mrc_qty >= 3 -> precio_3p
    --   * fi_tot_mrc_qty <= 2 -> precio_2p
    -- Granularidad: cuenta x serv_no.
    SELECT
        a.*,
        CASE WHEN a.fi_tot_mrc_qty >= 3 THEN CAST(fb.precio_3p AS double)
             WHEN a.fi_tot_mrc_qty <= 2 THEN CAST(fb.precio_2p AS double)
             END AS fb_price
    FROM base_cis AS a
    LEFT JOIN base_front AS fb
           ON CAST(a.product_code AS varchar) = CAST(fb.product_code AS varchar)
),

fb_value AS (
    -- Agregación a nivel cuenta. Una sola pasada sobre base_fb produce:
    --   * cargo_total / mrc_fb / rgus / arrays de productos.
    --   * [OPT 2] Flags has_* booleanos (0/1) por cuenta.
    --     Estos flags reemplazan los `cuenta IN (select cuenta from
    --     base_cis where ...)` de base_perfilada — antes había 12
    --     subqueries que re-leían base_cis; ahora se calculan UNA vez
    --     aquí y se propagan vía join.
    --
    -- has_ftth / has_hfc            -> serv_type DS / MO  (technology_flag)
    -- has_1000mb..has_viajero       -> velocidad BB        (speed_flag)
    -- has_tv_esencial..has_tv_pt    -> tier TV              (tv_flag)
    -- has_disney                    -> ¿algún producto con Disney+?
    SELECT
        cuenta,
        array_agg(product_name)         AS product_name,
        array_agg(TRIM(nom_product))    AS productos,
        SUM(cargo)                      AS cargo_total,
        SUM(fb_price)                   AS mrc_fb,
        COUNT(DISTINCT serv_no)         AS rgus,
        -- Tecnología
        MAX(CASE WHEN serv_type = 'DS' THEN 1 ELSE 0 END) AS has_ftth,
        MAX(CASE WHEN serv_type = 'MO' THEN 1 ELSE 0 END) AS has_hfc,
        -- Velocidad BB
        MAX(CASE WHEN product_name IN ('1.000 MB','1.000 MB with Disney')                 THEN 1 ELSE 0 END) AS has_1000mb,
        MAX(CASE WHEN product_name IN ('600 & 750 MB','600 MB with Disney')               THEN 1 ELSE 0 END) AS has_600mb,
        MAX(CASE WHEN product_name IN ('300 MB','300 MB with Disney')                     THEN 1 ELSE 0 END) AS has_300mb,
        MAX(CASE WHEN product_name IN ('Less than 300 MB','Less than 300 MB with Disney') THEN 1 ELSE 0 END) AS has_less300mb,
        MAX(CASE WHEN product_name = 'Plan_viajero_bb'                                    THEN 1 ELSE 0 END) AS has_viajero,
        -- Tier TV
        MAX(CASE WHEN product_name IN ('TV Esencial','TV Esencial with Disney')           THEN 1 ELSE 0 END) AS has_tv_esencial,
        MAX(CASE WHEN product_name IN ('TV premium lite','TV premium lite with Disney')   THEN 1 ELSE 0 END) AS has_tv_premium_lite,
        MAX(CASE WHEN product_name IN ('TV premium','TV premium with Disney')             THEN 1 ELSE 0 END) AS has_tv_premium,
        MAX(CASE WHEN product_name IN ('TV premium total','TV premium total with Dinsey') THEN 1 ELSE 0 END) AS has_tv_premium_total,
        -- ¿Disney+ en cualquier producto?
        MAX(CASE WHEN product_name IN (
                '1.000 MB with Disney','600 MB with Disney','300 MB with Disney','Less than 300 MB with Disney',
                'TV Esencial with Disney','TV premium lite with Disney','TV premium with Disney','TV premium total with Dinsey'
            ) THEN 1 ELSE 0 END) AS has_disney
    FROM base_fb
    GROUP BY 1
),

churn_score_model AS (
    -- Decil de propensión al churn (1 = más bajo riesgo, 10 = más alto).
    -- Se queda con el último valor del día por cuenta (max_by por dt).
    -- Filtros:
    --   * length(act_acct_cd) >= 12 : descarta cuentas malformadas/legacy.
    -- Granularidad: 1 fila por cuenta.
    SELECT
        CAST(act_acct_cd AS varchar) AS cuenta,
        max_by(decile, date(dt))     AS decile
    FROM "cwp_exc_pan_pro_exchange_lf"."score_volchurn"
    WHERE act_acct_cd IS NOT NULL
      AND date(dt) = (SELECT view_date FROM parameters)
      AND length(act_acct_cd) >= 12
    GROUP BY 1
),

base_fmc AS (
    -- Convergencia fijo+móvil (FMC) por cuenta fija.
    -- Mapeo de tipo_convergente al fmc_flag agregado:
    --   * 'real_fmc'  : inscrito en paquete completo / beneficio manual /
    --                   +movil total / blindaje proactivo.
    --   * 'near_fmc'  : Match_ID (pareo por documento, sin paquete formal).
    --   * 'no_fmc'    : resto.
    -- Se toma el snapshot más reciente disponible (date(dt_mes) máx).
    SELECT
        TRIM(CAST(cuenta_fijo AS varchar)) AS cuenta,
        tipo_convergente,
        CASE WHEN tipo_convergente IN ('1. Inscrito en paquete completo','2. Beneficio Manual','2.a +movil total','2.b Blindaje Proactivo') THEN 'real_fmc'
             WHEN tipo_convergente IN ('3. Match_ID')                                                                                       THEN 'near_fmc'
             ELSE 'no_fmc'
             END AS fmc_flag
    FROM "ba_lla_cwp_dev"."base_fmc_fijo"
    WHERE date(dt_mes) = (SELECT MAX(date(dt_mes)) FROM "ba_lla_cwp_dev"."base_fmc_fijo")
),

base_fmc_acct AS (
    -- [OPT 4] Dedup a 1 fila por cuenta.
    -- base_fmc puede traer >1 fila por cuenta_fijo si el cliente aparece con
    -- varios tipo_convergente en el snapshot. Sin esta dedup el LEFT JOIN
    -- en base_fmc_flag multiplica filas.
    --
    -- Prioridad de fmc_flag (de más fuerte a más débil):
    --   real_fmc (rank=1) > near_fmc (rank=2) > no_fmc (rank=3).
    -- Se conserva el tipo_convergente asociado al fmc_flag elegido.
    SELECT
        cuenta,
        fmc_flag,
        tipo_convergente
    FROM (
        SELECT
            cuenta,
            fmc_flag,
            tipo_convergente,
            ROW_NUMBER() OVER (
                PARTITION BY cuenta
                ORDER BY CASE fmc_flag
                              WHEN 'real_fmc' THEN 1
                              WHEN 'near_fmc' THEN 2
                              ELSE 3
                          END
            ) AS rn
        FROM base_fmc
    )
    WHERE rn = 1
),

base_cat_mrc AS (
    -- Calcula la brecha entre lo que paga el cliente y lo que pagaría a
    -- precio front-book, y la categoriza en buckets para segmentación:
    --
    --   delta = fi_tot_mrc_amt - mrc_fb
    --
    --   cat_vs_fb (7 buckets):
    --     1. Paga igual que fb              (delta = 0)
    --     2. Paga más que fb                 (delta > 0)
    --     3. Paga menos que fb (0-1]         (descuento de hasta 1 USD)
    --     4. Paga menos que fb (1-2]
    --     5. Paga menos que fb (2-3]
    --     6. Paga menos que fb (3-4]
    --     7. Paga menos que fb +4            (descuento mayor a 4 USD)
    --
    --   cat_fb_2 : marca clientes "muy desposicionados" (paga +2 USD menos)
    --
    --   tenure / tenure_cat: meses desde la instalación.
    --                        Si mes_instal IS NULL -> tenure = 110594 (sentinel).
    --
    -- [OPT 2] Propaga los flags has_* desde fb_value hacia adelante.
    SELECT *,
        fi_tot_mrc_amt - mrc_fb AS delta,
        CASE WHEN fi_tot_mrc_amt - mrc_fb = 0                                                  THEN '1.Paga igual que fb'
             WHEN fi_tot_mrc_amt - mrc_fb > 0                                                  THEN '2.Paga mÃ¡s que fb'
             WHEN mrc_fb - fi_tot_mrc_amt > 0 AND mrc_fb - fi_tot_mrc_amt <= 1                  THEN '3.Paga menos que fb (0-1]'
             WHEN mrc_fb - fi_tot_mrc_amt > 1 AND mrc_fb - fi_tot_mrc_amt <= 2                  THEN '4.Paga menos que fb (1-2]'
             WHEN mrc_fb - fi_tot_mrc_amt > 2 AND mrc_fb - fi_tot_mrc_amt <= 3                  THEN '5.Paga menos que fb (2-3]'
             WHEN mrc_fb - fi_tot_mrc_amt > 3 AND mrc_fb - fi_tot_mrc_amt <= 4                  THEN '6.Paga menos que fb (3-4]'
             WHEN mrc_fb - fi_tot_mrc_amt > 4                                                   THEN '7.Paga menos que fb +4'
             END AS cat_vs_fb,
        CASE WHEN fi_tot_mrc_amt - mrc_fb <= -2 THEN '1.Paga +2 menos que fb'
             ELSE '2.Otros'
             END AS cat_fb_2,
        COALESCE(date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY), 110594) AS tenure,
        CASE WHEN date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) <= 3                                                                                          THEN '1.<=3'
             WHEN date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) > 3   AND date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) <= 6   THEN '2.(3-6]'
             WHEN date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) > 6   AND date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) <= 12  THEN '3.(6-12]'
             WHEN date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) > 12  AND date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) <= 18  THEN '4.(12-18]'
             WHEN date_diff('month', date(mes_instal), date(current_date) - INTERVAL '3' DAY) > 18                                                                                         THEN '5.>18meses'
             ELSE '6.sin fecha'
             END AS tenure_cat
    FROM (
        SELECT
            a.*,
            b.product_name,
            b.productos,
            b.cargo_total,
            COALESCE(b.mrc_fb, 0)               AS mrc_fb,
            COALESCE(b.has_ftth, 0)             AS has_ftth,
            COALESCE(b.has_hfc, 0)              AS has_hfc,
            COALESCE(b.has_1000mb, 0)           AS has_1000mb,
            COALESCE(b.has_600mb, 0)            AS has_600mb,
            COALESCE(b.has_300mb, 0)            AS has_300mb,
            COALESCE(b.has_less300mb, 0)        AS has_less300mb,
            COALESCE(b.has_viajero, 0)          AS has_viajero,
            COALESCE(b.has_tv_esencial, 0)      AS has_tv_esencial,
            COALESCE(b.has_tv_premium_lite, 0)  AS has_tv_premium_lite,
            COALESCE(b.has_tv_premium, 0)       AS has_tv_premium,
            COALESCE(b.has_tv_premium_total, 0) AS has_tv_premium_total,
            COALESCE(b.has_disney, 0)           AS has_disney
        FROM base_previa AS a
        LEFT JOIN fb_value AS b ON a.cuenta = b.cuenta
    )
),

base_fmc_flag AS (
    -- Adjunta tipo_convergente, fmc_flag y decile de churn al perfil base.
    -- Defaults seguros cuando no hay match en las tablas fuente:
    --   * tipo_convergente NULL -> 'no_fmc'
    --   * fmc_flag         NULL -> 'no_fmc'
    --   * decile           NULL -> 50  (sentinel para "sin score")
    SELECT
        a.*,
        COALESCE(tipo_convergente, 'no_fmc') AS tipo_convergente,
        COALESCE(b.fmc_flag, 'no_fmc')        AS fmc_flag,
        COALESCE(c.decile, 50)                AS decile
    FROM base_cat_mrc AS a
    -- [OPT 4] Usar base_fmc_acct (1 fila/cuenta) en lugar de base_fmc directo.
    LEFT JOIN base_fmc_acct      AS b ON a.cuenta = b.cuenta
    LEFT JOIN churn_score_model  AS c ON a.cuenta = c.cuenta
),

base_perfilada AS (
    -- Capa de negocio. Sobre el perfil base agrega:
    --
    --   * model_flag         : 'price_increase' si la cuenta es candidato
    --                          del modelo PI; 'others' en caso contrario.
    --   * increase_porc      : aumento PI lineal del 5%   (MRC * 0.05)
    --   * new_mrc_porc       : nuevo MRC con PI 5% lineal (MRC * 1.05)
    --   * increase_planned   : aumento PI ESCALONADO según brecha vs FB
    --                          y decil de churn (1, 2 ó 3 USD).
    --   * new_mrc_planed     : nuevo MRC con PI escalonado.
    --
    --   * technology_flag : '1.FTTH' si tiene servicio DS, '2.HFC' si MO.
    --   * speed_flag      : velocidad de BB del cliente (5 buckets + other).
    --   * tv_flag         : tier de TV (Esencial / premium lite / premium /
    --                       premium total / +1TV / sin TV).
    --   * disney_flag     : 1 si tiene CUALQUIER producto con Disney+.
    --
    -- [OPT 2] technology_flag, speed_flag, tv_flag y disney_flag se derivan
    --          de los flags has_* (calculados una sola vez en fb_value)
    --          en lugar de re-consultar base_cis con IN (subquery).
    -- [OPT 3] model_flag se deriva por LEFT JOIN a base_candidatos en lugar
    --          de IN (subquery).
    SELECT
        a.*,
        CASE WHEN bc.cuenta IS NOT NULL THEN 'price_increase' ELSE 'others' END AS model_flag,
        ROUND(a.fi_tot_mrc_amt * 0.05, 2)         AS increase_porc,
        ROUND(a.fi_tot_mrc_amt * (1 + 0.05), 2)   AS new_mrc_porc,
        CASE WHEN a.cat_vs_fb = '4.Paga menos que fb (1-2]'                                                       THEN 1
             WHEN a.cat_vs_fb IN ('5.Paga menos que fb (2-3]', '6.Paga menos que fb (3-4]')                       THEN 2
             WHEN a.cat_vs_fb = '7.Paga menos que fb +4' AND a.decile IN (3,4,5,6)                                THEN 2
             WHEN a.cat_vs_fb = '7.Paga menos que fb +4' AND a.decile IN (7,8,9,50)                               THEN 3
             ELSE 0
             END AS increase_planned,
        CASE WHEN a.cat_vs_fb = '4.Paga menos que fb (1-2]'                                                       THEN a.fi_tot_mrc_amt + 1
             WHEN a.cat_vs_fb IN ('5.Paga menos que fb (2-3]', '6.Paga menos que fb (3-4]')                       THEN a.fi_tot_mrc_amt + 2
             WHEN a.cat_vs_fb = '7.Paga menos que fb +4' AND a.decile IN (3,4,5)                                  THEN a.fi_tot_mrc_amt + 2
             WHEN a.cat_vs_fb = '7.Paga menos que fb +4' AND a.decile IN (6,7,8,9,50)                             THEN a.fi_tot_mrc_amt + 3
             ELSE a.fi_tot_mrc_amt
             END AS new_mrc_planed,
        -- Tecnología BB (DS = FTTH primero, MO = HFC en segundo lugar)
        CASE WHEN a.has_ftth = 1 THEN '1.FTTH'
             WHEN a.has_hfc  = 1 THEN '2.HFC'
             END AS technology_flag,
        -- Velocidad de BB del cliente (prioridad: 1000 > 600 > 300 > <300 > viajero)
        CASE WHEN a.has_1000mb    = 1 THEN '1.1000 MB'
             WHEN a.has_600mb     = 1 THEN '2.600 MB'
             WHEN a.has_300mb     = 1 THEN '3.300 MB'
             WHEN a.has_less300mb = 1 THEN '4.Less than 300 MB'
             WHEN a.has_viajero   = 1 THEN '5.Plan viajero'
             ELSE 'other'
             END AS speed_flag,
        -- Tier de TV (combina cantidad + tipo)
        CASE WHEN a.fi_tv_mrc_qty = 0                                            THEN '1. Sin TV'
             WHEN a.fi_tv_mrc_qty = 1 AND a.has_tv_esencial      = 1             THEN '2.TV Esencial'
             WHEN a.fi_tv_mrc_qty = 1 AND a.has_tv_premium_lite  = 1             THEN '3.TV premium lite'
             WHEN a.fi_tv_mrc_qty = 1 AND a.has_tv_premium       = 1             THEN '4.TV premium'
             WHEN a.fi_tv_mrc_qty = 1 AND a.has_tv_premium_total = 1             THEN '5.TV premium total'
             WHEN a.fi_tv_mrc_qty > 1                                            THEN '6.+1TV'
             END AS tv_flag,
        -- Cliente con al menos un producto que incluye Disney+
        a.has_disney AS disney_flag
    FROM base_fmc_flag AS a
    -- [OPT 4] Reutiliza base_candidatos_acct (1 fila/cuenta). El flag
    -- is_price_increase ya identifica cuentas marcadas como 'price_increase'.
    LEFT JOIN base_candidatos_acct AS bc
           ON a.cuenta = bc.cuenta AND bc.is_price_increase = 1
),

pvar AS (
    -- Última price-variation vigente por cuenta x producto x código.
    -- Filtros:
    --   * date(stop_time_stamp) >= view_date  (todavía vigente)
    --   * sólo price_var_codes con rental_percentage entre 0 y 100
    --     (es decir, descuentos parciales — 100% es "sin descuento")
    --   * sólo cuentas activas residenciales fijas (re-aplica filtros de
    --     base_ciclo) y excluye cuentas en DRC del mes anterior.
    --   * sólo productos activos vigentes en CIS.
    --
    -- pvar_flag categoriza el código de descuento:
    --   * '1.pvar 100%' : códigos 80, 92, Y9   (descuento total)
    --   * '2.pvar 5%'   : código 91
    --   * '3.pvar_10'   : códigos 94, 96
    --   * '4.other'     : resto
    SELECT
        cuenta,
        CASE WHEN price_var_code IN ('80','92','Y9') THEN '1.pvar 100%'
             WHEN price_var_code IN ('91')           THEN '2.pvar 5%'
             WHEN price_var_code IN ('94','96')      THEN '3.pvar_10'
             ELSE '4.other'
             END AS pvar_flag
    FROM (
        SELECT
            TRIM(CAST(acct_no AS varchar)) AS cuenta,
            cust_prod_no,
            price_var_code,
            date(start_time_stamp) AS start_time_stamp,
            date(stop_time_stamp)  AS stop_time_stamp,
            date(time_stamp)       AS time_stamp,
            employee_id,
            jcclml_identity,
            ROW_NUMBER() OVER (
                PARTITION BY acct_no, cust_prod_no, price_var_code
                ORDER BY date(start_time_stamp), date(time_stamp) DESC
            ) AS rn_v
        FROM "transform-cwp-stage-dev"."cst_cust_prod_price_var"
        WHERE date(dt) = (SELECT view_date FROM parameters)
          AND date(stop_time_stamp) >= (SELECT view_date FROM parameters)
          AND price_var_code IN (
              SELECT price_var_code
              FROM "transform-cwp-stage-dev"."cst_price_variation"
              WHERE (rental_percentage > 0 AND rental_percentage < 100)
                AND date(dt) = (SELECT view_date FROM parameters)
          )
          AND TRIM(CAST(acct_no AS varchar)) IN (
              SELECT TRIM(CAST(act_acct_cd AS varchar)) AS cuenta
              FROM "transform-cwp-stage-dev"."dna_conv_account"
              WHERE date(dt) = (SELECT view_date FROM parameters)
                AND act_cust_typ = 'R'
                AND fix_mov_flg IN ('F', 'FM')
                AND (fi_vo_mrc_qty > 0 OR fi_bb_mrc_qty > 0 OR fi_tv_mrc_qty > 0)
                AND act_acct_stat NOT IN ('C')
                AND (fi_vo_mrc_amt > 0 OR fi_bb_mrc_amt > 0 OR fi_tv_mrc_amt > 0)
                AND CAST(act_acct_cd AS varchar) NOT IN (
                    SELECT TRIM(CAST(act_acct_cd AS varchar))
                    FROM "cwp-marketing"."drc_fixed"
                    WHERE date(fecha_drc) = (SELECT date_trunc('month', view_date) - INTERVAL '1' DAY FROM parameters)
                )
          )
          AND cust_prod_no IN (
              SELECT cust_prod_no
              FROM "transform-cwp-stage-dev"."clientes_activos_cis"
              WHERE date(dt) = (SELECT view_date FROM parameters)
                AND TRIM(familia) IN ('TV Digital Planes', 'Internet Acceso', 'Voz Servicios')
                AND fix_mov_flg IN ('F', 'FM')
                AND cust_prod_status NOT IN ('X')
          )
    )
    WHERE rn_v = 1
),

-- [OPT 1] base_pvar eliminado (era huérfano: replicaba el subquery interno
--          de pvar sin pvar_flag y nadie lo referenciaba).

pvar_acct AS (
    -- [OPT 4] Dedup a 1 fila por cuenta.
    -- pvar tiene granularidad cuenta x cust_prod_no x price_var_code. Si se
    -- usara directamente como LEFT JOIN en base_final, una cuenta con varios
    -- productos descontados se multiplicaría.
    --
    -- Estrategia: conservar el código MÁS RESTRICTIVO por cuenta. La regla
    -- de elegibilidad en base_final excluye únicamente cuentas con
    -- '1.pvar 100%', y la categorización pvar_type usa first-match-wins
    -- en el mismo orden, así que basta con quedarse con el rank más alto.
    --
    -- Prioridad (rank ascendente = "más restrictivo primero"):
    --   1.pvar 100% > 2.pvar 5% > 3.pvar_10 > 4.other
    SELECT
        cuenta,
        pvar_flag
    FROM (
        SELECT
            cuenta,
            pvar_flag,
            ROW_NUMBER() OVER (
                PARTITION BY cuenta
                ORDER BY CASE pvar_flag
                              WHEN '1.pvar 100%' THEN 1
                              WHEN '2.pvar 5%'   THEN 2
                              WHEN '3.pvar_10'   THEN 3
                              WHEN '4.other'     THEN 4
                              ELSE 5
                          END
            ) AS rn
        FROM pvar
    )
    WHERE rn = 1
),

----------------------------------------------------------------------
-- 2. Modem from cis
----------------------------------------------------------------------
base_modem AS (
    -- 1 fila por cuenta. flag_modem_value = 1 si algún módem instalado en la
    -- cuenta es D31 Sagemcom F3890 o Sagemcom Fast 3896 Wifi 6 HFC.
    -- También expone modem_principal y array_modem para auditoría.
    SELECT
        cuenta,
        element_at(array_agg(modem_cis ORDER BY serv_type ASC), 1) AS modem_principal,
        array_agg(DISTINCT modem_cis ORDER BY modem_cis ASC)        AS array_modem,
        MAX(CASE WHEN modem_cis IN ('D31 Sagemcom F3890','Sagemcom Fast 3896 Wifi 6 HFC')
                 THEN 1 ELSE 0 END)                                  AS flag_modem_value
    FROM (
        SELECT
            TRIM(CAST(acct_no AS varchar)) AS cuenta,
            serv_no,
            cust_prod_no,
            serv_type,
            product_code,
            CASE WHEN product_code = 1459 THEN 'Compal CH7469'
                 WHEN product_code = 2919 THEN 'D31 Sagemcom F3890'
                 WHEN product_code = 1539 THEN 'ONT Sercomn FG1100R'
                 WHEN product_code = 1598 THEN 'ONT Huawei HG 8245Q2'
                 WHEN product_code = 1429 THEN 'Mercury TG2482A'
                 WHEN product_code = 1462 THEN 'Mercury TG2492'
                 WHEN product_code = 2926 THEN 'Sagemcom Fast 3896 Wifi 6 HFC'
                 WHEN product_code = 2439 THEN 'ONT/GW EVO6022GP'
                 WHEN product_code = 1749 THEN 'Gateway Sagemcom Fast 5670 Wifi 6 FTTH'
                 END AS modem_cis
        FROM "transform-cwp-stage-dev"."clientes_activos_cis"
        WHERE date(dt) = (SELECT view_date FROM parameters)
          AND serv_type IN ('DS', 'MO')
          AND TRIM(familia) IN ('Datos Equipos', 'Internet Equipos')
          AND subfamilia IN ('EQUIPOS ROUTERS/SWITCH', 'Modems', 'Modems FTTH')
          AND acct_stat = cust_prod_status
          AND TRIM(CAST(acct_no AS varchar)) IN (SELECT cuenta FROM base_ciclo)
    )
    GROUP BY cuenta
),

base_cvm_up AS (
    -- Cuentas con upsell CVM completado en Ene-May 2026.
    -- Se usan para EXCLUIR del PI: no apilar dos acciones comerciales sobre
    -- el mismo cliente en el mismo ciclo. Ventana fija (no depende de
    -- view_date) — la define el calendario de la campaña.
    --
    -- [OPT 3] DISTINCT explícito para que el LEFT JOIN downstream no
    --          duplique filas (la tabla origen puede tener varias ventas
    --          por cuenta).
    SELECT DISTINCT CAST(TRIM(n_cuenta) AS varchar) AS cuenta
    FROM "cvm_gold"."mart_ventas_v2"
    WHERE date(CAST(fecha_completada AS timestamp)) BETWEEN date('2026-01-01') AND date('2026-05-31')
),

base_final AS (
    -- Aplica las reglas FINALES de elegibilidad para PI.
    -- Deriva los siguientes flags:
    --
    --   * upsell_cvm_26 : 1 si la cuenta ya tiene upsell CVM en 2026.
    --
    --   * pi_group = 'Jun'  -> CANDIDATO al envío de este mes.
    --                          Requiere TODAS las condiciones:
    --       - tenure NOT IN (1..7)
    --       - fi_tot_mrc_amt > 1
    --       - sin upsell CVM 2026
    --       - cat_fb_2 = '1.Paga +2 menos que fb' (brecha mín 2 USD)
    --       - decile NOT IN (0,1,2)
    --       - pi_ly_flag = 0
    --       - speed_flag <> '5.Plan viajero'
    --       - class_acct = 'price_increase'
    --       - sin pvar 100% activa
    --     Cualquier otra cuenta queda en 'next base'.
    --
    --   * flag_n1_rcoe / flag_n2_rcoe : umbrales mínimos de MRC por tier
    --                                    de TV. N1 más estricto que N2.
    --
    --   * pvar_flag (0/1) y pvar_type (5 buckets).
    --
    --   * flag_modem : 1 si el módem es HFC moderno con Wifi 6
    --                  (D31 Sagemcom F3890 o Sagemcom Fast 3896 Wifi 6).
    --
    -- [OPT 3] Reemplazo de IN (subquery) por LEFT JOIN para base_cvm_up,
    --          pvar y base_modem. pvar y base_modem se materializan UNA
    --          sola vez en lugar de varias veces por cada IN.
    SELECT
        a.*,
        CASE WHEN cvm.cuenta IS NOT NULL THEN 1 ELSE 0 END AS upsell_cvm_26,
        -- Regla maestra de elegibilidad
        CASE WHEN a.tenure NOT IN (1,2,3,4,5,6,7)
              AND a.fi_tot_mrc_amt > 1
              AND cvm.cuenta IS NULL
              AND a.cat_fb_2 = '1.Paga +2 menos que fb'
              AND a.decile NOT IN (0,1,2)
              AND a.pi_ly_flag = 0
              AND a.speed_flag <> '5.Plan viajero'
              AND a.class_acct = 'price_increase'
              AND COALESCE(p.pvar_flag, '') <> '1.pvar 100%'
             THEN 'Jun' ELSE 'next base'
             END AS pi_group,
        -- Umbral N1 de MRC por tier de TV
        CASE WHEN a.tv_flag = '1. Sin TV'                              AND a.fi_tot_mrc_amt >= 27.78 THEN 1
             WHEN a.tv_flag = '2.TV Esencial'                          AND a.fi_tot_mrc_amt >= 27.78 THEN 1
             WHEN a.tv_flag = '3.TV premium lite'                      AND a.fi_tot_mrc_amt >= 33.33 THEN 1
             WHEN a.tv_flag IN ('4.TV premium','5.TV premium total')   AND a.fi_tot_mrc_amt >= 38.89 THEN 1
             ELSE 0
             END AS flag_n1_rcoe,
        -- Umbral N2 (más laxo en sin TV / TV Esencial)
        CASE WHEN a.tv_flag = '1. Sin TV'                              AND a.fi_tot_mrc_amt >= 22.22 THEN 1
             WHEN a.tv_flag = '2.TV Esencial'                          AND a.fi_tot_mrc_amt >= 22.22 THEN 1
             WHEN a.tv_flag = '3.TV premium lite'                      AND a.fi_tot_mrc_amt >= 33.33 THEN 1
             WHEN a.tv_flag IN ('4.TV premium','5.TV premium total')   AND a.fi_tot_mrc_amt >= 38.89 THEN 1
             ELSE 0
             END AS flag_n2_rcoe,
        CASE WHEN p.cuenta IS NOT NULL THEN 1 ELSE 0 END AS pvar_flag,
        CASE WHEN p.pvar_flag = '1.pvar 100%' THEN '1.pvar 100%'
             WHEN p.pvar_flag = '2.pvar 5%'   THEN '2.pvar 5%'
             WHEN p.pvar_flag = '3.pvar_10'   THEN '3.pvar_10'
             WHEN p.pvar_flag = '4.other'     THEN '4.pvar mayor 10'
             ELSE '5.no pvar'
             END AS pvar_type,
             COALESCE(m.flag_modem_value, 0) AS flag_modem
    FROM base_perfilada AS a
    LEFT JOIN base_cvm_up AS cvm ON a.cuenta = cvm.cuenta
    -- [OPT 4] Usar pvar_acct (1 fila/cuenta) en lugar de pvar (granular por
    -- cuenta x cust_prod_no x price_var_code).
    LEFT JOIN pvar_acct   AS p   ON a.cuenta = p.cuenta
    LEFT JOIN base_modem  AS m   ON a.cuenta = m.cuenta
),

base_rcoe AS (
    -- Asigna la combinación de retention offers (RCOE) que el agente debe
    -- ejecutar al cliente, según tecnología, velocidad, TV y pvar vigente.
    -- Lógica de prioridades (first-match-wins):
    --
    --   1. excluir-pvar100%-viajero  -> sale de la oferta (pvar 100% o
    --                                   plan viajero).
    --   2. FTTH velocidad baja-media (<=600 MB) sin pvar relevante,
    --      o HFC velocidad muy baja (<=300 MB) con módem Wifi 6:
    --      OP1 Resaltar / OP2 subir velocidad / OP3 Ajuste 1730 /
    --      OP4 desc 5% x 3m (pvar 91) / OP5 PAD habitual.
    --   3. Mismas tecnologías y velocidades pero con pvar parcial vigente:
    --      sin OP4 de 5% (ya tienen descuento) — 4 opciones.
    --   4. FTTH 1000MB sin pvar / HFC 1000MB ó 600MB sin pvar:
    --      sin "subir velocidad" — el cliente ya está en gama alta.
    --   5. Mismo segmento de gama alta pero con pvar parcial:
    --      sin desc adicional — 3 opciones.
    --   6. Más de 1 TV (fi_tv_mrc_qty NOT IN (0,1)) -> revisión manual.
    --   7. Resto -> fallback completo (5 opciones).
    --
    -- Los comentarios "-- then" en cada rama muestran la versión PREVIA de
    -- las opciones para trazabilidad histórica.
    SELECT *,
        CASE WHEN pvar_type = '1.pvar 100%' OR (speed_flag = '5.Plan viajero') THEN '1.excluir-pvar100%-viajero'
             WHEN (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '1.FTTH' AND speed_flag IN ('4.Less than 300 MB','3.300 MB','2.600 MB') AND pvar_type IN ('1.pvar 100%','5.no pvar'))
               OR (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '2.HFC'  AND speed_flag IN ('4.Less than 300 MB','3.300 MB')           AND flag_modem = 1 AND pvar_type IN ('1.pvar 100%','5.no pvar'))
                  -- then '2.OP1: Quitar PI mes actual, OP2: subir velocidad, OP3: desc 10% x 3 meses (pvar 96)'
                  THEN '2.OP1: Resaltar beneficios, OP2: subir velocidad, OP3: Ajuste por valor PI código 1730, OP4: desc 5% x 3 meses (pvar 91), OP5: PAD habitual'
             WHEN (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '1.FTTH' AND speed_flag IN ('4.Less than 300 MB','3.300 MB','2.600 MB') AND pvar_type IN ('2.pvar 5%','3.pvar_10','4.pvar mayor 10'))
               OR (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '2.HFC'  AND speed_flag IN ('4.Less than 300 MB','3.300 MB','2.600 MB') AND flag_modem = 1 AND pvar_type IN ('2.pvar 5%','3.pvar_10','4.pvar mayor 10'))
                  -- then '3.OP1: Quitar PI mes actual, OP2: subir velocidad, OP3: Reversar PI de forma permanente'
                  THEN '3.OP1: Resaltar beneficios, OP2: subir velocidad, OP3: Ajuste por valor PI código 1730, OP4: PAD habitual'
             WHEN (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '1.FTTH' AND speed_flag IN ('1.1000 MB')           AND pvar_type IN ('1.pvar 100%','5.no pvar'))
               OR (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '2.HFC'  AND speed_flag IN ('1.1000 MB','2.600 MB') AND pvar_type IN ('1.pvar 100%','5.no pvar'))
                  -- then '4.OP1: Quitar PI mes actual, OP2: desc 10% x 3 meses (pvar 96), OP3: Reversar PI de forma permanente'
                  THEN '4.OP1: Resaltar beneficios, OP2: Ajuste por valor PI código 1730, OP3: desc 5% x 3 meses (pvar 91), OP4: PAD habitual'
             WHEN (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '1.FTTH' AND speed_flag IN ('1.1000 MB')           AND pvar_type IN ('2.pvar 5%','3.pvar_10','4.pvar mayor 10'))
               OR (fi_tv_mrc_qty IN (0,1) AND flag_n2_rcoe = 1 AND technology_flag = '2.HFC'  AND speed_flag IN ('1.1000 MB','2.600 MB') AND pvar_type IN ('3.pvar_10','4.pvar mayor 10'))
                  -- then '5.OP1: Quitar PI mes actual, OP2: Reversar PI de forma permanente'
                  THEN '5.OP1: Resaltar beneficios, OP2: Ajuste por valor PI código 1730, OP3: PAD habitual'
             WHEN fi_tv_mrc_qty NOT IN (0,1) THEN '6.Revisar manual'
                  -- else '7.OP1: Quitar PI mes actual, OP2: subir velocidad, OP3: desc 5% x 3 meses (pvar 91), OP4: Reversar PI de forma permanente'
             ELSE '7.OP1: OP1: Resaltar beneficios, OP2: subir velocidad, OP3: Ajuste por valor PI código 1730, OP4: desc 5% x 3 meses (pvar 91), OP5: PAD habitual'
             END AS rcoe_action
    FROM base_final
),

base_margen AS (
    -- Margen mensual agregado por cuenta (cvm_bronze.margen_fijo_mar).
    -- Se categoriza en 5 buckets para análisis de rentabilidad:
    --   '1. margen 0'                margen exactamente 0
    --   '2. margen negativo 0-5'     margen entre -5 y 0
    --   '3. margen negativo +-5'     margen menor a -5 (muy negativo)
    --   '4. margen positivo 0-5'     margen entre 0 y 5
    --   '5. margen positivo +5'      margen mayor a 5
    -- Sólo se calcula para cuentas presentes en base_rcoe (universo final).
    SELECT *,
        CASE WHEN margen = 0                            THEN '1. margen 0'
             WHEN margen < 0 AND margen >= -5           THEN '2. margen negativo 0-5'
             WHEN margen < -5                           THEN '3. margen negativo +-5'
             WHEN margen > 0 AND margen <= 5            THEN '4. margen positivo 0-5'
             WHEN margen > 5                            THEN '5. margen positivo +5'
             ELSE 'otho'
             END AS margen_cat
    FROM (
        SELECT
            CAST(acct_no AS varchar) AS cuenta,
            SUM(margin)              AS margen
        FROM cvm_bronze.margen_fijo_mar
        WHERE CAST(acct_no AS varchar) IN (SELECT cuenta FROM base_rcoe)
        GROUP BY 1
    )
),

grupo_control AS (
    -- Asignación DETERMINÍSTICA de grupo de control:
    --
    --   asignacion_modulo = from_base(substr(to_hex(md5(cuenta)), 1, 8), 16) % 100
    --
    -- - md5(cuenta)                  : hash de 16 bytes
    -- - to_hex(...)                   : representación hexadecimal (32 chars)
    -- - substr(..., 1, 8)             : primeros 8 caracteres (32 bits)
    -- - from_base(..., 16) % 100      : entero 0..99
    --
    -- Misma cuenta -> siempre el MISMO bucket entre corridas (reproducible).
    -- En base_post_pi: 0..4 -> Control_group (5%), 5..99 -> price_increase.
    -- Sólo se calcula para candidatos del mes (pi_group = 'Jun').
    SELECT
        cuenta,
        from_base(substr(to_hex(md5(CAST(cuenta AS varbinary))), 1, 8), 16) % 100 AS asignacion_modulo
    FROM base_final
    WHERE pi_group = 'Jun'
),

base_post_pi AS (
    -- Une RCOE + grupo de control y deriva las categorías de brecha vs FB
    -- TRAS aplicar los dos escenarios de aumento PI:
    --
    --   * cust_type_group        : 'Control_group' (asignacion_modulo 0-4)
    --                              o 'price_increase' (resto). NULL si no es
    --                              candidato del mes.
    --
    --   * cat_vs_fb_new_mrc_porc : brecha vs FB usando new_mrc_porc
    --                              (PI lineal 5%). Mismos 7 buckets que
    --                              cat_vs_fb pero sobre el escenario.
    --
    --   * cat_vs_fb_new_mrc_planed : brecha vs FB usando new_mrc_planed
    --                                (PI escalonado).
    SELECT
        a.*,
        CASE WHEN b.asignacion_modulo BETWEEN 0 AND 4 THEN 'Control_group'
             ELSE 'price_increase'
             END AS cust_type_group,
        CASE WHEN a.new_mrc_porc - a.mrc_fb = 0                                                     THEN '1.Paga igual que fb'
             WHEN a.new_mrc_porc - a.mrc_fb > 0                                                     THEN '2.Paga mÃ¡s que fb'
             WHEN a.mrc_fb - a.new_mrc_porc > 0 AND a.mrc_fb - a.new_mrc_porc <= 1                  THEN '3.Paga menos que fb (0-1]'
             WHEN a.mrc_fb - a.new_mrc_porc > 1 AND a.mrc_fb - a.new_mrc_porc <= 2                  THEN '4.Paga menos que fb (1-2]'
             WHEN a.mrc_fb - a.new_mrc_porc > 2 AND a.mrc_fb - a.new_mrc_porc <= 3                  THEN '5.Paga menos que fb (2-3]'
             WHEN a.mrc_fb - a.new_mrc_porc > 3 AND a.mrc_fb - a.new_mrc_porc <= 4                  THEN '6.Paga menos que fb (3-4]'
             WHEN a.mrc_fb - a.new_mrc_porc > 4                                                     THEN '7.Paga menos que fb +4'
             END AS cat_vs_fb_new_mrc_porc,
        CASE WHEN a.new_mrc_planed - a.mrc_fb = 0                                                   THEN '1.Paga igual que fb'
             WHEN a.new_mrc_planed - a.mrc_fb > 0                                                   THEN '2.Paga mÃ¡s que fb'
             WHEN a.mrc_fb - a.new_mrc_planed > 0 AND a.mrc_fb - a.new_mrc_planed <= 1              THEN '3.Paga menos que fb (0-1]'
             WHEN a.mrc_fb - a.new_mrc_planed > 1 AND a.mrc_fb - a.new_mrc_planed <= 2              THEN '4.Paga menos que fb (1-2]'
             WHEN a.mrc_fb - a.new_mrc_planed > 2 AND a.mrc_fb - a.new_mrc_planed <= 3              THEN '5.Paga menos que fb (2-3]'
             WHEN a.mrc_fb - a.new_mrc_planed > 3 AND a.mrc_fb - a.new_mrc_planed <= 4              THEN '6.Paga menos que fb (3-4]'
             WHEN a.mrc_fb - a.new_mrc_planed > 4                                                   THEN '7.Paga menos que fb +4'
             END AS cat_vs_fb_new_mrc_planed
    FROM base_rcoe AS a
    LEFT JOIN grupo_control AS b ON a.cuenta = b.cuenta
),

base_fijo AS (
    -- Salida final.
    -- Adjunta a cada cuenta:
    --   * margen / margen_cat   : valor y bucket de margen mensual.
    --   * tv_d_standar          : flag de campaña Disney+.
    --     'migrar_disenyS' : cliente con TV premium o premium total SIN
    --                        Disney (candidato a migrar a paquete Disney+).
    --     'pad_pi'         : resto (continúa flujo PI estándar).
    SELECT
        a.*,
        b.margen,
        b.margen_cat,
        CASE WHEN a.tv_flag IN ('4.TV premium', '5.TV premium total') AND a.disney_flag = 0
             THEN 'migrar_disenyS'
             ELSE 'pad_pi'
             END AS tv_d_standar
    FROM base_post_pi AS a
    LEFT JOIN base_margen AS b ON a.cuenta = b.cuenta
)

-- ============================================================================
-- SALIDA FINAL: una fila por cuenta con todo el perfil PI consolidado.
-- ----------------------------------------------------------------------------
-- Incluye: atributos de cuenta, brecha vs FB (real y simulada por escenario),
-- tecnología/velocidad/TV/Disney, FMC, decil de churn, pvar, módem, RCOE,
-- grupo de control determinístico, margen y flag tv_d_standar.
-- Granularidad: 1 fila por `cuenta`.
-- ============================================================================
SELECT *
FROM base_fijo;