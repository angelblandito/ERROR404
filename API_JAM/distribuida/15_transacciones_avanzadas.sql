/* =====================================================================
   JAM - Base de datos distribuida
   15. Manejo de transacciones (Unidad 4), segunda parte
   ---------------------------------------------------------------------
   Requisitos: 01, 06, 07 y 13 ejecutados.

   Solo AGREGA objetos (en JAM_db y una tabla de bitácora en cada nodo);
   no cambia tablas existentes ni borra datos. Se puede ejecutar varias
   veces.

   Qué aplica de la unidad (lo que el script 13 no cubría):

   4.1.3 y 4.1.4  Serialización
       dist.sp_probar_serializacion recibe una historia, por ejemplo
       'R1(tijuana.saldo) R2(cdmx.total) W1(cdmx.total) W2(tijuana.saldo)',
       arma el grafo de precedencias (un arco Ti -> Tj por cada par de
       operaciones en conflicto) y dice si es serializable: lo es solo si
       el grafo no tiene ciclos. Si lo es, da el orden serial equivalente.

   4.2.3  Estampas de tiempo y control optimista
       - dist.sp_simular_estampas aplica las reglas RT(x) / WT(x) a una
         historia (con o sin la regla de escritura de Thomas) y dice qué
         operación se ejecuta, se ignora o aborta su transacción.
       - Control optimista (OCC) real sobre el inventario:
         dist.sp_occ_leer (fase de lectura: devuelve el dato y su versión)
         y dist.sp_occ_ajustar (fase de validación + fase de escritura:
         solo escribe si nadie cambió el dato desde la lectura; si alguien
         lo cambió, aborta con el error 50131).

   4.2.4  Interbloqueo
       - dist.fn_prevencion_interbloqueo: esquemas Wait-Die y Wound-Wait.
       - dist.sp_detectar_ciclos: busca ciclos en el grafo de espera
         (Wait-For Graph). Acepta arcos de "otros nodos" para armar el
         grafo global, porque ningún nodo ve por sí solo un ciclo que
         cruza servidores.

   4.3.2  Confirmación en dos fases (2PC) explícita
       dist.sp_2pc_traspasar hace un traspaso de inventario siguiendo el
       protocolo paso a paso, con bitácora del coordinador y bitácora de
       cada participante:
         Fase 1: BEGIN-COMMIT -> PREPARE a cada nodo -> cada nodo escribe
                 READY (preparada) y vota VOTE-COMMIT, o vota VOTE-ABORT.
         Fase 2: COMMIT o ABORT -> cada nodo aplica la decisión -> ACK
                 -> END.
       @falla simula los fallos de la Tabla 8 de la unidad.
       dist.sp_2pc_pendientes lista lo que quedó preparado sin decisión
       (lo mismo que XA RECOVER) y dist.sp_2pc_recuperar termina esas
       transacciones como lo haría el coordinador al reiniciar.

   4.3.3  Quórum
       dist.vw_quorum y dist.fn_hay_quorum: el sistema es "Primary"
       mientras está en línea la mayoría de los nodos (la mitad más uno).
       Sin quórum (non-Primary), el 2PC y el ajuste optimista rechazan
       las escrituras con el error 50146.

   Errores propios: 50130-50134 (OCC), 50140-50149 (2PC y quórum),
   50150-50153 (historias y grafo de espera).
   ===================================================================== */

USE JAM_db;
GO
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
SET NOCOUNT ON;
GO

/* ---------------------------------------------------------------------
   1. Bitácora del coordinador del 2PC (en JAM_db)
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dist.tpc_transaction', N'U') IS NULL
CREATE TABLE dist.tpc_transaction (
    gtrid              VARCHAR(40)  NOT NULL,   -- identificador global, ej. jam-2pc-25
    id_transaction     BIGINT       NOT NULL,   -- su renglón en dist.transaction_log
    state              VARCHAR(12)  NOT NULL,   -- BEGIN-COMMIT | COMMIT | ABORT | END
    decision           VARCHAR(6)   NULL,       -- COMMIT | ABORT (NULL = sin decisión todavía)
    simulated_failure  VARCHAR(30)  NULL,
    id_variant         INT          NOT NULL,
    from_store         INT          NOT NULL,
    to_store           INT          NOT NULL,
    quantity           INT          NOT NULL,
    id_from            INT          NOT NULL,   -- id_inventory de origen
    id_to              INT          NOT NULL,   -- id_inventory de destino
    created_at         DATETIME2(3) NOT NULL CONSTRAINT df_tpc_transaction_created DEFAULT SYSUTCDATETIME(),
    decided_at         DATETIME2(3) NULL,
    ended_at           DATETIME2(3) NULL,
    CONSTRAINT pk_tpc_transaction PRIMARY KEY (gtrid),
    CONSTRAINT fk_tpc_transaction_log FOREIGN KEY (id_transaction) REFERENCES dist.transaction_log (id_transaction),
    CONSTRAINT ck_tpc_transaction_state CHECK (state IN ('BEGIN-COMMIT', 'COMMIT', 'ABORT', 'END')),
    CONSTRAINT ck_tpc_transaction_decision CHECK (decision IN ('COMMIT', 'ABORT'))
);
GO

IF OBJECT_ID(N'dist.tpc_participant', N'U') IS NULL
CREATE TABLE dist.tpc_participant (
    gtrid      VARCHAR(40)   NOT NULL,
    node_name  VARCHAR(20)   NOT NULL,
    db_name    SYSNAME       NOT NULL,
    vote       VARCHAR(11)   NULL,       -- VOTE-COMMIT | VOTE-ABORT | NULL (sin respuesta)
    ack        BIT           NOT NULL CONSTRAINT df_tpc_participant_ack DEFAULT 0,
    message    NVARCHAR(300) NULL,
    CONSTRAINT pk_tpc_participant PRIMARY KEY (gtrid, node_name),
    CONSTRAINT fk_tpc_participant_tx FOREIGN KEY (gtrid) REFERENCES dist.tpc_transaction (gtrid),
    CONSTRAINT ck_tpc_participant_vote CHECK (vote IN ('VOTE-COMMIT', 'VOTE-ABORT'))
);
GO

/* ---------------------------------------------------------------------
   2. Bitácora de cada participante (una tabla en cada nodo)
      Es lo que el participante escribe al votar: READY = 'preparada'.
      Con ella el participante sabe, después de una falla, qué tiene
      pendiente y qué debe preguntarle al coordinador.
   --------------------------------------------------------------------- */
DECLARE @db SYSNAME, @sql NVARCHAR(MAX);

DECLARE bases CURSOR LOCAL FAST_FORWARD FOR
    SELECT db_name FROM dist.node
    WHERE node_role <> 'nube' AND dist.fn_nodo_en_linea(db_name) = 1;

OPEN bases;
FETCH NEXT FROM bases INTO @db;

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = REPLACE(N'
IF OBJECT_ID(N''{db}.dbo.tpc_participant_log'', N''U'') IS NULL
CREATE TABLE {db}.dbo.tpc_participant_log (
    id_entry      INT          IDENTITY(1,1) NOT NULL,
    gtrid         VARCHAR(40)  NOT NULL,
    id_inventory  INT          NOT NULL,
    id_store      INT          NOT NULL,
    delta         INT          NOT NULL,   -- piezas que entran (+) o salen (-)
    stock_before  INT          NULL,
    stock_after   INT          NULL,
    state         VARCHAR(10)  NOT NULL,   -- preparada (READY) | confirmada | abortada
    prepared_at   DATETIME2(3) NOT NULL CONSTRAINT df_tpc_participant_log_prepared DEFAULT SYSUTCDATETIME(),
    decided_at    DATETIME2(3) NULL,
    CONSTRAINT pk_tpc_participant_log PRIMARY KEY (id_entry),
    CONSTRAINT uq_tpc_participant_log UNIQUE (gtrid, id_inventory),
    CONSTRAINT ck_tpc_participant_log_state CHECK (state IN (''preparada'', ''confirmada'', ''abortada''))
);', N'{db}', QUOTENAME(@db));
    EXEC sys.sp_executesql @sql;

    FETCH NEXT FROM bases INTO @db;
END;

CLOSE bases;
DEALLOCATE bases;
GO

/* ---------------------------------------------------------------------
   3. Quórum (mayoría de nodos en línea)
      4 nodos (central y 3 fragmentos): quórum = 4 / 2 + 1 = 3.
      Con un nodo caído sigue siendo Primary; con dos, non-Primary.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dist.vw_quorum
AS
SELECT COUNT(*)                                                     AS nodos_total,
       SUM(CAST(dist.fn_nodo_en_linea(db_name) AS INT))             AS nodos_en_linea,
       COUNT(*) / 2 + 1                                             AS quorum,
       CASE WHEN SUM(CAST(dist.fn_nodo_en_linea(db_name) AS INT)) >= COUNT(*) / 2 + 1
            THEN 'Primary' ELSE 'non-Primary' END                   AS estado,
       STRING_AGG(CASE WHEN dist.fn_nodo_en_linea(db_name) = 0 THEN node_name END, ', ')
                                                                    AS nodos_fuera
FROM dist.node
WHERE node_role <> 'nube';
GO

CREATE OR ALTER FUNCTION dist.fn_hay_quorum ()
RETURNS BIT
AS
BEGIN
    RETURN (SELECT CASE WHEN estado = 'Primary' THEN 1 ELSE 0 END FROM dist.vw_quorum);
END;
GO

/* ---------------------------------------------------------------------
   4. Historias: R<n>(dato) = Tn lee el dato, W<n>(dato) = Tn lo escribe.
      El dato puede llevar el nodo: R1(tijuana.saldo).
      Separador: espacio o coma.
   --------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dist.fn_parsear_historia (@historia NVARCHAR(2000))
RETURNS @ops TABLE (
    posicion     INT          NOT NULL PRIMARY KEY,
    token        NVARCHAR(60) NOT NULL,
    transaccion  INT          NULL,
    operacion    CHAR(1)      NULL,
    item         NVARCHAR(40) NULL,
    valido       BIT          NOT NULL
)
AS
BEGIN
    DECLARE @texto NVARCHAR(2000) = LTRIM(RTRIM(
                REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(@historia, N''), NCHAR(9), N' '), NCHAR(13), N' '), NCHAR(10), N' '), N',', N' ')));
    DECLARE @pos INT = 0, @esp INT, @tok NVARCHAR(2000), @abre INT, @num NVARCHAR(2000), @item NVARCHAR(2000), @op NCHAR(1);

    WHILE LEN(@texto) > 0
    BEGIN
        SET @esp = CHARINDEX(N' ', @texto);
        IF @esp = 0
            SET @esp = LEN(@texto) + 1;
        SET @tok = LEFT(@texto, @esp - 1);
        SET @texto = LTRIM(SUBSTRING(@texto, @esp + 1, 2000));
        IF @tok = N''
            CONTINUE;

        SET @pos += 1;
        SET @op = UPPER(LEFT(@tok, 1));
        SET @abre = CHARINDEX(N'(', @tok);

        IF @op IN (N'R', N'W') AND @abre > 2 AND RIGHT(@tok, 1) = N')' AND LEN(@tok) - @abre > 1
        BEGIN
            SET @num = SUBSTRING(@tok, 2, @abre - 2);
            SET @item = SUBSTRING(@tok, @abre + 1, LEN(@tok) - @abre - 1);
            IF LEN(@num) BETWEEN 1 AND 4 AND @num NOT LIKE N'%[^0-9]%'
               AND LEN(@item) BETWEEN 1 AND 40 AND @item NOT LIKE N'%[^A-Za-z0-9_.]%'
            BEGIN
                INSERT INTO @ops (posicion, token, transaccion, operacion, item, valido)
                VALUES (@pos, LEFT(@tok, 60), CAST(@num AS INT), CAST(@op AS CHAR(1)), LOWER(@item), 1);
                CONTINUE;
            END;
        END;

        INSERT INTO @ops (posicion, token, valido) VALUES (@pos, LEFT(@tok, 60), 0);
    END;

    RETURN;
END;
GO

/* Valida una historia ya separada; lanza el error con el detalle. */
CREATE OR ALTER PROCEDURE dist.sp_validar_historia
    @historia NVARCHAR(2000)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @malos NVARCHAR(1000), @total INT, @mensaje NVARCHAR(1200);

    SELECT @total = COUNT(*),
           @malos = STRING_AGG(CASE WHEN valido = 0 THEN token END, N' ')
    FROM dist.fn_parsear_historia(@historia);

    IF @total = 0
        THROW 50150, N'Escribe la historia: operaciones R<n>(dato) y W<n>(dato) separadas por espacios, por ejemplo R1(C) R2(P) W1(P) W2(C).', 1;

    IF @malos IS NOT NULL
    BEGIN
        SET @mensaje = CONCAT(N'Operaciones no válidas: ', LEFT(@malos, 300), N'. Usa R<n>(dato) o W<n>(dato), por ejemplo R1(C) W2(C).');
        THROW 50151, @mensaje, 1;
    END;

    IF @total > 100
        THROW 50152, N'La historia tiene más de 100 operaciones.', 1;
END;
GO

/* ---------------------------------------------------------------------
   5. Prueba de serialización con el grafo de precedencias (4.1.3, 4.1.4)
      Arco Ti -> Tj si una operación de Ti precede y está en conflicto con
      una de Tj: mismo dato, transacciones distintas y al menos una es W.
      Serializable  <=>  el grafo no tiene ciclos (se comprueba quitando
      una a una las transacciones sin arcos de entrada: orden topológico).
      Devuelve: 1) los arcos, 2) el veredicto, 3) las historias locales de
      cada nodo (si los datos llevan el nodo, ej. tijuana.saldo).
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dist.sp_probar_serializacion
    @historia NVARCHAR(2000) = N'R1(tijuana.saldo) R2(cdmx.total) W1(cdmx.total) W2(tijuana.saldo)'
AS
BEGIN
    SET NOCOUNT ON;
    EXEC dist.sp_validar_historia @historia;

    DECLARE @ops TABLE (posicion INT PRIMARY KEY, token NVARCHAR(60), transaccion INT, operacion CHAR(1), item NVARCHAR(40));
    INSERT INTO @ops (posicion, token, transaccion, operacion, item)
    SELECT posicion, token, transaccion, operacion, item FROM dist.fn_parsear_historia(@historia);

    DECLARE @arcos TABLE (desde INT NOT NULL, hacia INT NOT NULL, conflicto NVARCHAR(MAX) NOT NULL, PRIMARY KEY (desde, hacia));
    INSERT INTO @arcos (desde, hacia, conflicto)
    SELECT a.transaccion, b.transaccion,
           STRING_AGG(CAST(CONCAT(a.token, N' antes de ', b.token) AS NVARCHAR(MAX)), N'; ')
               WITHIN GROUP (ORDER BY a.posicion, b.posicion)
    FROM @ops AS a
    JOIN @ops AS b
      ON b.posicion > a.posicion
     AND b.item = a.item
     AND b.transaccion <> a.transaccion
     AND (a.operacion = 'W' OR b.operacion = 'W')
    GROUP BY a.transaccion, b.transaccion;

    /* Orden topológico */
    DECLARE @nodos TABLE (tx INT PRIMARY KEY, primera INT NOT NULL, quitado BIT NOT NULL DEFAULT 0, orden INT NULL);
    INSERT INTO @nodos (tx, primera)
    SELECT transaccion, MIN(posicion) FROM @ops GROUP BY transaccion;

    DECLARE @paso INT = 0, @siguiente INT;
    WHILE 1 = 1
    BEGIN
        SET @siguiente = NULL;
        SELECT TOP (1) @siguiente = n.tx
        FROM @nodos AS n
        WHERE n.quitado = 0
          AND NOT EXISTS (SELECT 1
                          FROM @arcos AS a
                          JOIN @nodos AS m ON m.tx = a.desde AND m.quitado = 0
                          WHERE a.hacia = n.tx)
        ORDER BY n.primera;

        IF @siguiente IS NULL
            BREAK;
        SET @paso += 1;
        UPDATE @nodos SET quitado = 1, orden = @paso WHERE tx = @siguiente;
    END;

    SELECT CONCAT('T', desde, ' -> T', hacia) AS arco, conflicto
    FROM @arcos
    ORDER BY desde, hacia;

    SELECT CASE WHEN EXISTS (SELECT 1 FROM @nodos WHERE quitado = 0) THEN 'no' ELSE 'si' END AS serializable,
           CASE WHEN EXISTS (SELECT 1 FROM @nodos WHERE quitado = 0)
                THEN N'El grafo de precedencias tiene un ciclo: no existe un orden serial equivalente.'
                ELSE N'El grafo de precedencias no tiene ciclos: la historia equivale al orden serial indicado.'
           END AS explicacion,
           CASE WHEN NOT EXISTS (SELECT 1 FROM @nodos WHERE quitado = 0)
                THEN (SELECT STRING_AGG(CONCAT('T', tx), ' -> ') WITHIN GROUP (ORDER BY orden) FROM @nodos)
           END AS orden_serial,
           (SELECT STRING_AGG(CONCAT('T', tx), ', ') WITHIN GROUP (ORDER BY tx) FROM @nodos WHERE quitado = 0)
               AS transacciones_en_ciclo,
           (SELECT COUNT(*) FROM @arcos) AS arcos,
           (SELECT COUNT(*) FROM @nodos) AS transacciones;

    SELECT nodo,
           STRING_AGG(token, N' ') WITHIN GROUP (ORDER BY posicion) AS historia_local
    FROM (SELECT posicion, token,
                 LEFT(item, CASE WHEN CHARINDEX('.', item) > 1 THEN CHARINDEX('.', item) - 1 ELSE 0 END) AS nodo
          FROM @ops) AS o
    WHERE nodo <> N''
    GROUP BY nodo
    ORDER BY nodo;
END;
GO

/* ---------------------------------------------------------------------
   6. Control por estampas de tiempo (4.2.3), simulado sobre una historia
      ts(Ti) = 10, 20, 30... en el orden en que empieza cada transacción.
      read(x):  ts < WT(x)  -> aborta;  si no, RT(x) = max(RT(x), ts).
      write(x): ts < RT(x)  -> aborta;
                ts < WT(x)  -> se ignora (regla de Thomas) o aborta;
                si no, WT(x) = ts.
      Una transacción abortada se reiniciaría con una estampa nueva; en la
      simulación sus operaciones siguientes aparecen como omitidas.
      Devuelve: 1) cada operación, 2) el resultado de cada transacción.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dist.sp_simular_estampas
    @historia     NVARCHAR(2000) = N'R1(tijuana.saldo) R2(cdmx.total) W1(cdmx.total) W2(tijuana.saldo)',
    @regla_thomas BIT = 1
AS
BEGIN
    SET NOCOUNT ON;
    EXEC dist.sp_validar_historia @historia;

    DECLARE @ops TABLE (posicion INT PRIMARY KEY, token NVARCHAR(60), transaccion INT, operacion CHAR(1), item NVARCHAR(40));
    INSERT INTO @ops (posicion, token, transaccion, operacion, item)
    SELECT posicion, token, transaccion, operacion, item FROM dist.fn_parsear_historia(@historia);

    DECLARE @tx TABLE (tx INT PRIMARY KEY, estampa INT NOT NULL, abortada BIT NOT NULL DEFAULT 0, motivo NVARCHAR(300) NULL);
    INSERT INTO @tx (tx, estampa)
    SELECT transaccion, 10 * ROW_NUMBER() OVER (ORDER BY MIN(posicion))
    FROM @ops
    GROUP BY transaccion;

    DECLARE @items TABLE (item NVARCHAR(40) PRIMARY KEY, rt INT NOT NULL DEFAULT 0, wt INT NOT NULL DEFAULT 0);
    INSERT INTO @items (item) SELECT DISTINCT item FROM @ops;

    DECLARE @res TABLE (posicion INT, operacion NVARCHAR(60), transaccion VARCHAR(8), estampa INT,
                        rt_antes INT, wt_antes INT, accion VARCHAR(20), motivo NVARCHAR(300),
                        rt_despues INT, wt_despues INT);

    DECLARE @p INT = 1, @max INT = (SELECT MAX(posicion) FROM @ops),
            @t INT, @op CHAR(1), @item NVARCHAR(40), @tok NVARCHAR(60),
            @ts INT, @abortada BIT, @rt INT, @wt INT, @accion VARCHAR(20), @motivo NVARCHAR(300);

    WHILE @p <= @max
    BEGIN
        SELECT @t = transaccion, @op = operacion, @item = item, @tok = token FROM @ops WHERE posicion = @p;
        SELECT @ts = estampa, @abortada = abortada FROM @tx WHERE tx = @t;
        SELECT @rt = rt, @wt = wt FROM @items WHERE item = @item;
        SET @motivo = NULL;

        IF @abortada = 1
        BEGIN
            SET @accion = 'omitida';
            SET @motivo = CONCAT(N'T', @t, N' ya fue abortada; se reiniciaría con una estampa nueva.');
        END
        ELSE IF @op = 'R' AND @ts < @wt
        BEGIN
            SET @accion = 'aborta';
            SET @motivo = CONCAT(N'ts(T', @t, N') = ', @ts, N' < WT(', @item, N') = ', @wt, N': intenta leer un valor que ya reemplazó una transacción más reciente.');
        END
        ELSE IF @op = 'R'
        BEGIN
            SET @accion = 'ejecutada';
            UPDATE @items SET rt = CASE WHEN rt > @ts THEN rt ELSE @ts END WHERE item = @item;
        END
        ELSE IF @ts < @rt
        BEGIN
            SET @accion = 'aborta';
            SET @motivo = CONCAT(N'ts(T', @t, N') = ', @ts, N' < RT(', @item, N') = ', @rt, N': la escritura llega tarde, una transacción más reciente ya leyó el dato.');
        END
        ELSE IF @ts < @wt AND @regla_thomas = 1
        BEGIN
            SET @accion = 'ignorada';
            SET @motivo = CONCAT(N'ts(T', @t, N') = ', @ts, N' < WT(', @item, N') = ', @wt, N': escritura obsoleta, se ignora (regla de Thomas).');
        END
        ELSE IF @ts < @wt
        BEGIN
            SET @accion = 'aborta';
            SET @motivo = CONCAT(N'ts(T', @t, N') = ', @ts, N' < WT(', @item, N') = ', @wt, N': escritura obsoleta (sin regla de Thomas).');
        END
        ELSE
        BEGIN
            SET @accion = 'ejecutada';
            UPDATE @items SET wt = @ts WHERE item = @item;
        END;

        IF @accion = 'aborta'
            UPDATE @tx SET abortada = 1, motivo = @motivo WHERE tx = @t;

        INSERT INTO @res (posicion, operacion, transaccion, estampa, rt_antes, wt_antes, accion, motivo, rt_despues, wt_despues)
        SELECT @p, @tok, CONCAT('T', @t), @ts, @rt, @wt, @accion, @motivo, rt, wt
        FROM @items WHERE item = @item;

        SET @p += 1;
    END;

    SELECT posicion, operacion, transaccion, estampa, rt_antes, wt_antes, accion, motivo, rt_despues, wt_despues
    FROM @res
    ORDER BY posicion;

    SELECT CONCAT('T', tx) AS transaccion,
           estampa,
           CASE WHEN abortada = 1 THEN 'abortada' ELSE 'confirmada' END AS resultado,
           motivo
    FROM @tx
    ORDER BY estampa;
END;
GO

/* ---------------------------------------------------------------------
   7. Prevención del interbloqueo por estampas (4.2.4)
      Ti (solicitante) pide un bloqueo que tiene Tj (poseedor).
      Menor estampa = transacción más antigua.
   --------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dist.fn_prevencion_interbloqueo
    (@esquema VARCHAR(10), @ts_solicitante BIGINT, @ts_poseedor BIGINT)
RETURNS NVARCHAR(150)
AS
BEGIN
    RETURN CASE
        WHEN @ts_solicitante IS NULL OR @ts_poseedor IS NULL OR @ts_solicitante = @ts_poseedor
            THEN N'Datos no válidos: las dos estampas deben existir y ser distintas.'
        WHEN LOWER(@esquema) = 'wait-die' AND @ts_solicitante < @ts_poseedor
            THEN N'Espera: el solicitante es más antiguo.'
        WHEN LOWER(@esquema) = 'wait-die'
            THEN N'Muere: el solicitante es más joven; aborta y se reinicia con su misma estampa.'
        WHEN LOWER(@esquema) = 'wound-wait' AND @ts_solicitante < @ts_poseedor
            THEN N'Hiere: el solicitante es más antiguo; obliga a abortar al poseedor.'
        WHEN LOWER(@esquema) = 'wound-wait'
            THEN N'Espera: el solicitante es más joven.'
        ELSE N'Esquema no válido: usa wait-die o wound-wait.'
    END;
END;
GO

/* ---------------------------------------------------------------------
   8. Detección de ciclos en el grafo de espera (4.2.4)
      Arcos locales: dist.vw_grafo_espera (S<sesión> -> S<sesión>).
      @arcos_extra: arcos que reportan otros nodos, ej. 'T1>T2, T2>T1'.
      Cada ciclo se cuenta una vez: empieza en su etiqueta menor.
      Devuelve: 1) los arcos, 2) los ciclos, 3) el veredicto.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dist.sp_detectar_ciclos
    @arcos_extra NVARCHAR(2000) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    CREATE TABLE #arco (desde VARCHAR(20) NOT NULL, hacia VARCHAR(20) NOT NULL, origen VARCHAR(10) NOT NULL);
    DECLARE @sin_permiso BIT = 0, @malos NVARCHAR(1000), @mensaje NVARCHAR(1200);

    BEGIN TRY
        INSERT INTO #arco (desde, hacia, origen)
        SELECT DISTINCT CONCAT('S', sesion_que_espera), CONCAT('S', sesion_que_bloquea), 'local'
        FROM dist.vw_grafo_espera;
    END TRY
    BEGIN CATCH
        SET @sin_permiso = 1;   -- sin VIEW SERVER STATE solo se usan los arcos extra
    END CATCH;

    DECLARE @extra TABLE (texto NVARCHAR(4000), a NVARCHAR(4000), b NVARCHAR(4000));
    INSERT INTO @extra (texto, a, b)
    SELECT t.texto,
           CASE WHEN CHARINDEX(N'>', t.texto) > 1 THEN LTRIM(RTRIM(LEFT(t.texto, CHARINDEX(N'>', t.texto) - 1))) END,
           CASE WHEN CHARINDEX(N'>', t.texto) > 1 THEN LTRIM(RTRIM(SUBSTRING(t.texto, CHARINDEX(N'>', t.texto) + 1, 4000))) END
    FROM (SELECT LTRIM(RTRIM(value)) AS texto
          FROM STRING_SPLIT(ISNULL(@arcos_extra, N''), N',')) AS t
    WHERE t.texto <> N'';

    SELECT @malos = STRING_AGG(texto, N', ')
    FROM @extra
    WHERE a IS NULL OR b IS NULL
       OR LEN(a) NOT BETWEEN 1 AND 20 OR LEN(b) NOT BETWEEN 1 AND 20
       OR a LIKE N'%[^A-Za-z0-9_]%' OR b LIKE N'%[^A-Za-z0-9_]%';

    IF @malos IS NOT NULL
    BEGIN
        SET @mensaje = CONCAT(N'Arcos no válidos: ', LEFT(@malos, 300), N'. Escribe cada arco como T1>T2 y sepáralos con comas.');
        THROW 50153, @mensaje, 1;
    END;

    INSERT INTO #arco (desde, hacia, origen)
    SELECT DISTINCT CAST(UPPER(a) AS VARCHAR(20)), CAST(UPPER(b) AS VARCHAR(20)), 'otro nodo'
    FROM @extra;

    SELECT desde + ' -> ' + hacia AS arco, origen FROM #arco ORDER BY desde, hacia;

    WITH caminos AS (
        SELECT desde AS inicio, hacia AS actual,
               CAST(desde + ' -> ' + hacia AS VARCHAR(500)) AS camino, 1 AS largo
        FROM #arco
        WHERE hacia > desde
        UNION ALL
        SELECT c.inicio, a.hacia,
               CAST(c.camino + ' -> ' + a.hacia AS VARCHAR(500)), c.largo + 1
        FROM caminos AS c
        JOIN #arco AS a ON a.desde = c.actual
        WHERE c.actual <> c.inicio
          AND c.largo < 20
          AND (a.hacia = c.inicio
               OR (a.hacia > c.inicio AND CHARINDEX(' ' + a.hacia + ' ', ' ' + c.camino + ' ') = 0))
    )
    SELECT DISTINCT camino AS ciclo, largo AS transacciones
    INTO #ciclo
    FROM caminos
    WHERE actual = inicio
    OPTION (MAXRECURSION 100);

    SELECT ciclo, transacciones FROM #ciclo ORDER BY transacciones, ciclo;

    SELECT CASE WHEN EXISTS (SELECT 1 FROM #ciclo) THEN 'si' ELSE 'no' END AS hay_interbloqueo,
           (SELECT COUNT(*) FROM #arco)  AS arcos,
           (SELECT COUNT(*) FROM #ciclo) AS ciclos,
           CASE WHEN @sin_permiso = 1
                THEN N'Sin permiso para leer las esperas locales: solo se analizaron los arcos indicados.'
                WHEN EXISTS (SELECT 1 FROM #ciclo)
                THEN N'Hay espera circular: se debe abortar una víctima de cada ciclo.'
                ELSE N'No hay ciclos: las esperas se resolverán solas.'
           END AS mensaje;
END;
GO

/* ---------------------------------------------------------------------
   9. Control optimista (OCC) sobre el inventario (4.2.3)
      Versión = huella (SHA-256, primeros 8 bytes) de stock, mínimo,
      borrado y updated_at. Cualquier cambio de la fila cambia la versión
      (el disparador trg_inventory_touch actualiza updated_at).
   --------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dist.fn_version_inventario (@id_inventory INT)
RETURNS VARCHAR(18)
AS
BEGIN
    RETURN (
        SELECT LEFT(CONVERT(VARCHAR(66),
                    HASHBYTES('SHA2_256', CONCAT(stock, '|', min_stock, '|', deleted, '|', CONVERT(VARCHAR(27), updated_at, 121))),
                    1), 18)
        FROM dbo.inventory
        WHERE id_inventory = @id_inventory);
END;
GO

/* Fase de lectura: el dato y su versión. La transacción trabaja con su
   copia (en la aplicación o en SSMS) sin bloquear a nadie. */
CREATE OR ALTER PROCEDURE dist.sp_occ_leer
    @id_store   INT,
    @id_variant INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM dbo.inventory WHERE id_store = @id_store AND id_variant = @id_variant)
        THROW 50130, N'Esa sucursal no tiene registro de inventario para esa talla y color.', 1;

    SELECT i.id_inventory,
           i.id_store,
           i.id_variant,
           i.stock,
           dist.fn_version_inventario(i.id_inventory) AS version,
           CONVERT(VARCHAR(23), i.updated_at, 126)    AS leido_de_updated_at
    FROM dbo.inventory AS i
    WHERE i.id_store = @id_store AND i.id_variant = @id_variant;
END;
GO

/* Fase de validación y fase de escritura, en una transacción corta:
   si la versión actual no es la que se leyó, otra transacción confirmó
   un cambio en medio: se aborta (50131) y hay que volver a leer. */
CREATE OR ALTER PROCEDURE dist.sp_occ_ajustar
    @id_store      INT,
    @id_variant    INT,
    @nuevo_stock   INT,
    @version_leida VARCHAR(18)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @nodo VARCHAR(20), @db SYSNAME, @id INT, @stock_antes INT, @actual VARCHAR(18),
            @id_tx BIGINT, @error INT, @mensaje NVARCHAR(400), @sql NVARCHAR(MAX);

    IF @nuevo_stock IS NULL OR @nuevo_stock < 0 OR @nuevo_stock > 100000
        THROW 50132, N'Las existencias nuevas deben estar entre 0 y 100,000 piezas.', 1;

    IF @version_leida IS NULL OR LEN(@version_leida) <> 18 OR LEFT(@version_leida, 2) <> '0x'
       OR SUBSTRING(@version_leida, 3, 16) LIKE '%[^0-9A-Fa-f]%'
        THROW 50133, N'La versión leída no es válida: usa la que devolvió dist.sp_occ_leer (0x seguido de 16 dígitos hexadecimales).', 1;

    SELECT @nodo = node_name, @db = db_name FROM dist.node WHERE id_store = @id_store;
    IF @db IS NULL
        THROW 50134, N'La sucursal debe ser un fragmento de la base distribuida: 1 Tijuana, 2 CDMX o 4 Tienda en línea.', 1;

    SELECT @id = id_inventory FROM dbo.inventory WHERE id_store = @id_store AND id_variant = @id_variant;
    IF @id IS NULL
        THROW 50130, N'Esa sucursal no tiene registro de inventario para esa talla y color.', 1;

    IF dist.fn_hay_quorum() = 0
        THROW 50146, N'No hay quórum (non-Primary): está en línea menos de la mitad más uno de los nodos y se rechazan las escrituras coordinadas.', 1;

    INSERT INTO dist.transaction_log (tx_type, state, participants, detail)
    VALUES ('ajuste_optimista', 'activa', CONCAT('central, ', @nodo),
            CONCAT(N'Control optimista: variante ', @id_variant, N' en ', @nodo, N' a ', @nuevo_stock, N' piezas; versión leída ', @version_leida));
    SET @id_tx = CAST(SCOPE_IDENTITY() AS BIGINT);

    BEGIN TRY
        IF dist.fn_nodo_en_linea(@db) = 0
            THROW 50124, N'La sucursal no está en línea: el ajuste se abortó sin cambiar nada.', 1;

        BEGIN TRANSACTION;

        /* Validación: se bloquea la fila solo durante la validación y la escritura */
        SELECT @stock_antes = stock FROM dbo.inventory WITH (UPDLOCK, ROWLOCK) WHERE id_inventory = @id;
        SET @actual = dist.fn_version_inventario(@id);

        IF @actual <> @version_leida
            THROW 50131, N'Validación fallida: otra transacción cambió estas existencias después de tu lectura. La transacción se abortó; vuelve a leer y reintenta.', 1;

        /* Escritura: central y fragmento */
        UPDATE dbo.inventory SET stock = @nuevo_stock WHERE id_inventory = @id;

        SET @sql = REPLACE(N'
MERGE {db}.dbo.inventory AS f
USING (SELECT id_inventory, id_store, id_variant, stock, min_stock, source_node, updated_at, deleted
       FROM JAM_db.dbo.inventory
       WHERE id_inventory = @id) AS c
ON f.id_inventory = c.id_inventory
WHEN MATCHED THEN
    UPDATE SET f.stock = c.stock, f.min_stock = c.min_stock, f.updated_at = c.updated_at, f.deleted = c.deleted
WHEN NOT MATCHED THEN
    INSERT (id_inventory, id_store, id_variant, stock, min_stock, source_node, updated_at, deleted)
    VALUES (c.id_inventory, c.id_store, c.id_variant, c.stock, c.min_stock, c.source_node, c.updated_at, c.deleted);', N'{db}', QUOTENAME(@db));
        EXEC sys.sp_executesql @sql, N'@id INT', @id = @id;

        COMMIT TRANSACTION;

        UPDATE dist.transaction_log
        SET state = 'confirmada', attempts = 1, ended_at = SYSUTCDATETIME()
        WHERE id_transaction = @id_tx;
    END TRY
    BEGIN CATCH
        SET @error = ERROR_NUMBER();
        SET @mensaje = LEFT(ERROR_MESSAGE(), 400);
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        UPDATE dist.transaction_log
        SET state = 'abortada', attempts = 1, error_number = @error, error_message = @mensaje, ended_at = SYSUTCDATETIME()
        WHERE id_transaction = @id_tx;

        THROW;
    END CATCH;

    SELECT @id_tx                              AS id_transaction,
           'confirmada'                        AS estado,
           @stock_antes                        AS stock_anterior,
           @nuevo_stock                        AS stock_nuevo,
           @version_leida                      AS version_leida,
           dist.fn_version_inventario(@id)     AS version_nueva;
END;
GO

/* ---------------------------------------------------------------------
   10. 2PC explícito (4.3.2): procedimientos de los participantes
   --------------------------------------------------------------------- */

/* Fase 1 en un participante: PREPARE -> escribe READY ('preparada') en
   su bitácora y vota. Vota VOTE-ABORT si quedarían existencias
   negativas o si @forzar_abort = 1 (falla simulada). */
CREATE OR ALTER PROCEDURE dist.sp_2pc_preparar
    @gtrid        VARCHAR(40),
    @nodo         VARCHAR(20),
    @forzar_abort BIT = 0,
    @voto         VARCHAR(11)   OUTPUT,
    @mensaje      NVARCHAR(300) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @db SYSNAME, @id_store INT, @sql NVARCHAR(MAX), @negativos INT = 0,
            @id_from INT, @id_to INT, @from INT, @to INT, @cantidad INT;

    SELECT @voto = NULL, @mensaje = NULL;
    SELECT @db = db_name, @id_store = id_store FROM dist.node WHERE node_name = @nodo;
    SELECT @id_from = id_from, @id_to = id_to, @from = from_store, @to = to_store, @cantidad = quantity
    FROM dist.tpc_transaction WHERE gtrid = @gtrid;

    IF dist.fn_nodo_en_linea(@db) = 0
    BEGIN
        SET @mensaje = N'Sin respuesta: la base no está en línea (el coordinador agota el tiempo de espera).';
        RETURN;
    END;

    BEGIN TRY
        SET @sql = REPLACE(N'
BEGIN TRANSACTION;

INSERT INTO {db}.dbo.tpc_participant_log (gtrid, id_inventory, id_store, delta, stock_before, stock_after, state)
SELECT @gtrid, c.id_inventory, c.id_store, c.delta, i.stock, ISNULL(i.stock, ci.stock) + c.delta, ''preparada''
FROM (VALUES (@id_from, @from, -@cantidad), (@id_to, @to, @cantidad)) AS c (id_inventory, id_store, delta)
JOIN JAM_db.dbo.inventory AS ci ON ci.id_inventory = c.id_inventory
LEFT JOIN {db}.dbo.inventory AS i ON i.id_inventory = c.id_inventory
WHERE (@id_store IS NULL OR c.id_store = @id_store)
  AND NOT EXISTS (SELECT 1 FROM {db}.dbo.tpc_participant_log AS l
                  WHERE l.gtrid = @gtrid AND l.id_inventory = c.id_inventory);

SELECT @negativos = COUNT(*)
FROM {db}.dbo.tpc_participant_log
WHERE gtrid = @gtrid AND stock_after < 0;

IF @negativos > 0 OR @forzar_abort = 1
    UPDATE {db}.dbo.tpc_participant_log
    SET state = ''abortada'', decided_at = SYSUTCDATETIME()
    WHERE gtrid = @gtrid AND state = ''preparada'';

COMMIT TRANSACTION;', N'{db}', QUOTENAME(@db));

        EXEC sys.sp_executesql @sql,
            N'@gtrid VARCHAR(40), @id_from INT, @id_to INT, @from INT, @to INT, @cantidad INT, @id_store INT, @forzar_abort BIT, @negativos INT OUTPUT',
            @gtrid = @gtrid, @id_from = @id_from, @id_to = @id_to, @from = @from, @to = @to,
            @cantidad = @cantidad, @id_store = @id_store, @forzar_abort = @forzar_abort, @negativos = @negativos OUTPUT;

        IF @forzar_abort = 1
            SELECT @voto = 'VOTE-ABORT', @mensaje = N'El participante no puede confirmar (falla simulada): escribió ABORT y deshizo lo suyo.';
        ELSE IF @negativos > 0
            SELECT @voto = 'VOTE-ABORT', @mensaje = N'Existencias insuficientes: confirmar dejaría existencias negativas.';
        ELSE
            SELECT @voto = 'VOTE-COMMIT', @mensaje = N'READY escrito en su bitácora: ya no puede abortar por su cuenta.';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SELECT @voto = 'VOTE-ABORT', @mensaje = LEFT(CONCAT(N'Error al preparar: ', ERROR_MESSAGE()), 300);
    END CATCH;
END;
GO

/* Fase 2 en un participante: aplica la decisión del coordinador y
   responde ACK. Es idempotente: solo toca lo que sigue 'preparada'.
   La central suma o resta las piezas; el fragmento copia su fila de la
   central (por eso, con COMMIT, la central se aplica primero). */
CREATE OR ALTER PROCEDURE dist.sp_2pc_aplicar
    @gtrid    VARCHAR(40),
    @nodo     VARCHAR(20),
    @decision VARCHAR(6)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @db SYSNAME, @id_store INT, @sql NVARCHAR(MAX);
    SELECT @db = db_name, @id_store = id_store FROM dist.node WHERE node_name = @nodo;

    IF @decision NOT IN ('COMMIT', 'ABORT')
        THROW 50149, N'La decisión debe ser COMMIT o ABORT.', 1;

    IF dist.fn_nodo_en_linea(@db) = 0
        THROW 50145, N'El participante no está en línea: no recibió la decisión.', 1;

    IF @decision = 'COMMIT' AND @id_store IS NOT NULL
       AND EXISTS (SELECT 1 FROM dbo.tpc_participant_log WHERE gtrid = @gtrid AND state = 'preparada')
        EXEC dist.sp_2pc_aplicar @gtrid = @gtrid, @nodo = 'central', @decision = 'COMMIT';

    IF @decision = 'ABORT'
        SET @sql = N'
UPDATE {db}.dbo.tpc_participant_log
SET state = ''abortada'', decided_at = SYSUTCDATETIME()
WHERE gtrid = @gtrid AND state = ''preparada'';';
    ELSE IF @id_store IS NULL
        SET @sql = N'
BEGIN TRANSACTION;
UPDATE i
SET i.stock = i.stock + l.delta, i.deleted = 0
FROM JAM_db.dbo.inventory AS i
JOIN JAM_db.dbo.tpc_participant_log AS l ON l.id_inventory = i.id_inventory
WHERE l.gtrid = @gtrid AND l.state = ''preparada'';

UPDATE JAM_db.dbo.tpc_participant_log
SET state = ''confirmada'', decided_at = SYSUTCDATETIME()
WHERE gtrid = @gtrid AND state = ''preparada'';
COMMIT TRANSACTION;';
    ELSE
        SET @sql = N'
BEGIN TRANSACTION;
MERGE {db}.dbo.inventory AS f
USING (SELECT c.id_inventory, c.id_store, c.id_variant, c.stock, c.min_stock, c.source_node, c.updated_at, c.deleted
       FROM JAM_db.dbo.inventory AS c
       JOIN {db}.dbo.tpc_participant_log AS l ON l.id_inventory = c.id_inventory
       WHERE l.gtrid = @gtrid AND l.state = ''preparada'') AS c
ON f.id_inventory = c.id_inventory
WHEN MATCHED THEN
    UPDATE SET f.stock = c.stock, f.min_stock = c.min_stock, f.updated_at = c.updated_at, f.deleted = c.deleted
WHEN NOT MATCHED THEN
    INSERT (id_inventory, id_store, id_variant, stock, min_stock, source_node, updated_at, deleted)
    VALUES (c.id_inventory, c.id_store, c.id_variant, c.stock, c.min_stock, c.source_node, c.updated_at, c.deleted);

UPDATE {db}.dbo.tpc_participant_log
SET state = ''confirmada'', decided_at = SYSUTCDATETIME()
WHERE gtrid = @gtrid AND state = ''preparada'';
COMMIT TRANSACTION;';

    SET @sql = REPLACE(@sql, N'{db}', QUOTENAME(@db));
    EXEC sys.sp_executesql @sql, N'@gtrid VARCHAR(40)', @gtrid = @gtrid;

    UPDATE dist.tpc_participant
    SET ack = 1,
        message = CASE WHEN @decision = 'COMMIT' THEN N'Aplicó COMMIT y respondió ACK.' ELSE N'Aplicó ABORT y respondió ACK.' END
    WHERE gtrid = @gtrid AND node_name = @nodo;
END;
GO

/* El coordinador envía la decisión a los participantes que votaron
   VOTE-COMMIT y aún no responden ACK (la central primero).
   @omitir_nodo simula un participante que cayó en READY. */
CREATE OR ALTER PROCEDURE dist.sp_2pc_enviar_decision
    @gtrid       VARCHAR(40),
    @decision    VARCHAR(6),
    @omitir_nodo VARCHAR(20) = NULL,
    @pendientes  INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @lista TABLE (orden INT IDENTITY(1,1), nodo VARCHAR(20));
    DECLARE @i INT = 1, @n INT, @nodo VARCHAR(20);

    INSERT INTO @lista (nodo)
    SELECT node_name
    FROM dist.tpc_participant
    WHERE gtrid = @gtrid AND vote = 'VOTE-COMMIT' AND ack = 0
    ORDER BY CASE WHEN node_name = 'central' THEN 0 ELSE 1 END, node_name;

    SET @n = (SELECT COUNT(*) FROM @lista);

    WHILE @i <= @n
    BEGIN
        SELECT @nodo = nodo FROM @lista WHERE orden = @i;

        IF @nodo = @omitir_nodo
            UPDATE dist.tpc_participant
            SET message = N'Cayó después de votar: quedó en READY, sin saber la decisión.'
            WHERE gtrid = @gtrid AND node_name = @nodo;
        ELSE
        BEGIN
            BEGIN TRY
                EXEC dist.sp_2pc_aplicar @gtrid = @gtrid, @nodo = @nodo, @decision = @decision;
            END TRY
            BEGIN CATCH
                IF @@TRANCOUNT > 0
                    ROLLBACK TRANSACTION;
                UPDATE dist.tpc_participant
                SET message = LEFT(CONCAT(N'No recibió la decisión: ', ERROR_MESSAGE()), 300)
                WHERE gtrid = @gtrid AND node_name = @nodo;
            END CATCH;
        END;

        SET @i += 1;
    END;

    /* Los que votaron VOTE-ABORT ya deshicieron lo suyo */
    IF @decision = 'ABORT'
        UPDATE dist.tpc_participant SET ack = 1 WHERE gtrid = @gtrid AND vote = 'VOTE-ABORT';

    SELECT @pendientes = COUNT(*)
    FROM dist.tpc_participant
    WHERE gtrid = @gtrid AND vote = 'VOTE-COMMIT' AND ack = 0;
END;
GO

/* Resultado de una transacción 2PC: una fila por participante */
CREATE OR ALTER PROCEDURE dist.sp_2pc_estado
    @gtrid VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;

    SELECT t.gtrid,
           t.id_transaction,
           t.state                         AS estado_coordinador,
           COALESCE(t.decision, N'sin decisión') AS decision,
           l.state                         AS estado,
           t.simulated_failure             AS falla_simulada,
           p.node_name                     AS participante,
           p.db_name                       AS base,
           COALESCE(p.vote, N'sin respuesta') AS voto,
           p.ack,
           p.message                       AS mensaje,
           (SELECT stock FROM dbo.inventory WHERE id_inventory = t.id_from) AS stock_origen,
           (SELECT stock FROM dbo.inventory WHERE id_inventory = t.id_to)   AS stock_destino
    FROM dist.tpc_transaction AS t
    JOIN dist.transaction_log AS l ON l.id_transaction = t.id_transaction
    JOIN dist.tpc_participant AS p ON p.gtrid = t.gtrid
    WHERE t.gtrid = @gtrid
    ORDER BY CASE WHEN p.node_name = 'central' THEN 0 ELSE 1 END, p.node_name;
END;
GO

/* ---------------------------------------------------------------------
   11. 2PC explícito: el coordinador
      @falla (NULL = sin falla):
        participante_sin_respuesta    el destino no vota: se agota el
                                      tiempo y el coordinador aborta
        participante_vota_abort       el destino vota VOTE-ABORT: aborta
        participante_en_ready         el destino vota VOTE-COMMIT y cae:
                                      queda en READY; al volver pregunta
                                      la decisión (sp_2pc_recuperar)
        coordinador_antes_de_decidir  todos votan VOTE-COMMIT y el
                                      coordinador cae antes de decidir:
                                      al reiniciar aborta
        coordinador_tras_commit       el coordinador escribe COMMIT y cae
                                      antes de avisar: al reiniciar
                                      reenvía COMMIT
      Las filas se protegen con bloqueos de aplicación (sp_getapplock) de
      la sesión, siempre en el mismo orden de id_store, mientras dura el
      protocolo.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dist.sp_2pc_traspasar
    @id_variant  INT,
    @desde_store INT,
    @hacia_store INT,
    @cantidad    INT,
    @falla       VARCHAR(30) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @nodo_desde VARCHAR(20), @db_desde SYSNAME, @nodo_hacia VARCHAR(20), @db_hacia SYSNAME,
            @id_tx BIGINT, @gtrid VARCHAR(40), @id_from INT, @id_to INT,
            @recurso1 NVARCHAR(255), @recurso2 NVARCHAR(255), @r INT, @bloqueos TINYINT = 0,
            @voto VARCHAR(11), @mensaje NVARCHAR(300), @votos_si INT, @sin_voto INT,
            @pendientes INT, @error INT, @texto NVARCHAR(400);

    /* ---------- Validaciones ---------- */
    IF @cantidad IS NULL OR @cantidad <= 0 OR @cantidad > 10000
        THROW 50140, N'La cantidad a traspasar debe estar entre 1 y 10,000 piezas.', 1;

    IF @desde_store IS NULL OR @hacia_store IS NULL OR @desde_store = @hacia_store
        THROW 50141, N'La sucursal de origen y la de destino deben ser distintas.', 1;

    IF @falla IS NOT NULL AND @falla NOT IN ('participante_sin_respuesta', 'participante_vota_abort',
                                             'participante_en_ready', 'coordinador_antes_de_decidir',
                                             'coordinador_tras_commit')
        THROW 50149, N'Falla no válida: participante_sin_respuesta, participante_vota_abort, participante_en_ready, coordinador_antes_de_decidir o coordinador_tras_commit.', 1;

    SELECT @nodo_desde = node_name, @db_desde = db_name FROM dist.node WHERE id_store = @desde_store;
    SELECT @nodo_hacia = node_name, @db_hacia = db_name FROM dist.node WHERE id_store = @hacia_store;
    IF @db_desde IS NULL OR @db_hacia IS NULL
        THROW 50142, N'Las dos sucursales deben ser fragmentos de la base distribuida: 1 Tijuana, 2 CDMX o 4 Tienda en línea.', 1;

    SELECT @id_from = id_inventory FROM dbo.inventory
    WHERE id_store = @desde_store AND id_variant = @id_variant AND deleted = 0;
    IF @id_from IS NULL
        THROW 50143, N'La sucursal de origen no tiene esa talla y color en su inventario.', 1;

    IF dist.fn_hay_quorum() = 0
        THROW 50146, N'No hay quórum (non-Primary): está en línea menos de la mitad más uno de los nodos y se rechazan las escrituras coordinadas.', 1;

    SELECT @id_to = id_inventory FROM dbo.inventory WHERE id_store = @hacia_store AND id_variant = @id_variant;
    IF @id_to IS NULL
    BEGIN
        INSERT INTO dbo.inventory (id_store, id_variant, stock, min_stock, source_node)
        VALUES (@hacia_store, @id_variant, 0, 0, 'transfer_node');
        SET @id_to = CAST(SCOPE_IDENTITY() AS INT);
    END;

    INSERT INTO dist.transaction_log (tx_type, state, participants, detail)
    VALUES ('2pc_traspaso', 'activa', CONCAT('central, ', @nodo_desde, ', ', @nodo_hacia),
            CONCAT(N'2PC explícito: variante ', @id_variant, N', ', @cantidad, N' piezas de ', @nodo_desde, N' a ', @nodo_hacia,
                   CASE WHEN @falla IS NULL THEN N'' ELSE CONCAT(N' (falla simulada: ', @falla, N')') END));
    SET @id_tx = CAST(SCOPE_IDENTITY() AS BIGINT);
    SET @gtrid = CONCAT('jam-2pc-', @id_tx);

    BEGIN TRY
        /* Bloqueos de las dos filas, en orden de id_store */
        SET @recurso1 = CONCAT(N'jam-inventario-', @id_variant, N'-', CASE WHEN @desde_store < @hacia_store THEN @desde_store ELSE @hacia_store END);
        SET @recurso2 = CONCAT(N'jam-inventario-', @id_variant, N'-', CASE WHEN @desde_store < @hacia_store THEN @hacia_store ELSE @desde_store END);

        EXEC @r = sys.sp_getapplock @Resource = @recurso1, @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 5000;
        IF @r < 0
            THROW 50147, N'Otra transacción tiene bloqueadas estas existencias y se agotó el tiempo de espera (5 s).', 1;
        SET @bloqueos = 1;

        EXEC @r = sys.sp_getapplock @Resource = @recurso2, @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 5000;
        IF @r < 0
            THROW 50147, N'Otra transacción tiene bloqueadas estas existencias y se agotó el tiempo de espera (5 s).', 1;
        SET @bloqueos = 2;

        /* ---------- Fase 1: votación ---------- */
        INSERT INTO dist.tpc_transaction (gtrid, id_transaction, state, simulated_failure, id_variant,
                                          from_store, to_store, quantity, id_from, id_to)
        VALUES (@gtrid, @id_tx, 'BEGIN-COMMIT', @falla, @id_variant, @desde_store, @hacia_store, @cantidad, @id_from, @id_to);

        INSERT INTO dist.tpc_participant (gtrid, node_name, db_name)
        VALUES (@gtrid, 'central', 'JAM_db'), (@gtrid, @nodo_desde, @db_desde), (@gtrid, @nodo_hacia, @db_hacia);

        /* PREPARE a la central */
        EXEC dist.sp_2pc_preparar @gtrid = @gtrid, @nodo = 'central', @forzar_abort = 0, @voto = @voto OUTPUT, @mensaje = @mensaje OUTPUT;
        UPDATE dist.tpc_participant SET vote = @voto, message = @mensaje WHERE gtrid = @gtrid AND node_name = 'central';

        /* PREPARE al origen */
        EXEC dist.sp_2pc_preparar @gtrid = @gtrid, @nodo = @nodo_desde, @forzar_abort = 0, @voto = @voto OUTPUT, @mensaje = @mensaje OUTPUT;
        UPDATE dist.tpc_participant SET vote = @voto, message = @mensaje WHERE gtrid = @gtrid AND node_name = @nodo_desde;

        /* PREPARE al destino */
        IF @falla = 'participante_sin_respuesta'
            UPDATE dist.tpc_participant
            SET vote = NULL, message = N'Sin respuesta dentro del tiempo de espera (falla simulada).'
            WHERE gtrid = @gtrid AND node_name = @nodo_hacia;
        ELSE
        BEGIN
            SET @r = CASE WHEN @falla = 'participante_vota_abort' THEN 1 ELSE 0 END;
            EXEC dist.sp_2pc_preparar @gtrid = @gtrid, @nodo = @nodo_hacia, @forzar_abort = @r, @voto = @voto OUTPUT, @mensaje = @mensaje OUTPUT;
            UPDATE dist.tpc_participant SET vote = @voto, message = @mensaje WHERE gtrid = @gtrid AND node_name = @nodo_hacia;
        END;

        SELECT @votos_si = SUM(CASE WHEN vote = 'VOTE-COMMIT' THEN 1 ELSE 0 END),
               @sin_voto = SUM(CASE WHEN vote IS NULL THEN 1 ELSE 0 END)
        FROM dist.tpc_participant WHERE gtrid = @gtrid;

        /* ---------- Fase 2: decisión ---------- */
        IF @votos_si = 3
        BEGIN
            IF @falla = 'coordinador_antes_de_decidir'
            BEGIN
                UPDATE dist.transaction_log
                SET detail = CONCAT(detail, N'. Todos votaron VOTE-COMMIT y el coordinador cayó antes de decidir: transacción en duda.')
                WHERE id_transaction = @id_tx;
                GOTO resultado;
            END;

            UPDATE dist.tpc_transaction SET state = 'COMMIT', decision = 'COMMIT', decided_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;

            IF @falla = 'coordinador_tras_commit'
            BEGIN
                UPDATE dist.transaction_log
                SET detail = CONCAT(detail, N'. El coordinador escribió COMMIT y cayó antes de avisar a los participantes.')
                WHERE id_transaction = @id_tx;
                GOTO resultado;
            END;

            SET @texto = CASE WHEN @falla = 'participante_en_ready' THEN @nodo_hacia END;
            EXEC dist.sp_2pc_enviar_decision @gtrid = @gtrid, @decision = 'COMMIT', @omitir_nodo = @texto, @pendientes = @pendientes OUTPUT;

            IF @pendientes = 0
            BEGIN
                UPDATE dist.tpc_transaction SET state = 'END', ended_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;
                UPDATE dist.transaction_log SET state = 'confirmada', attempts = 1, ended_at = SYSUTCDATETIME() WHERE id_transaction = @id_tx;
            END
            ELSE
                UPDATE dist.transaction_log
                SET detail = CONCAT(detail, N'. COMMIT decidido; faltan ', @pendientes, N' ACK: se completa con dist.sp_2pc_recuperar.')
                WHERE id_transaction = @id_tx;
        END
        ELSE
        BEGIN
            SET @error = CASE WHEN @sin_voto > 0 THEN 50145 ELSE 50144 END;
            SET @texto = CASE WHEN @sin_voto > 0
                              THEN N'Un participante no respondió dentro del tiempo de espera: el coordinador abortó la transacción en todos los nodos.'
                              ELSE N'Un participante votó VOTE-ABORT: el coordinador abortó la transacción en todos los nodos.' END;

            UPDATE dist.tpc_transaction SET state = 'ABORT', decision = 'ABORT', decided_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;
            EXEC dist.sp_2pc_enviar_decision @gtrid = @gtrid, @decision = 'ABORT', @pendientes = @pendientes OUTPUT;

            IF @pendientes = 0
                UPDATE dist.tpc_transaction SET state = 'END', ended_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;

            UPDATE dist.transaction_log
            SET state = 'abortada', attempts = 1, error_number = @error, error_message = @texto, ended_at = SYSUTCDATETIME()
            WHERE id_transaction = @id_tx;
        END;

        resultado:
        IF @bloqueos >= 2 EXEC sys.sp_releaseapplock @Resource = @recurso2, @LockOwner = 'Session';
        IF @bloqueos >= 1 EXEC sys.sp_releaseapplock @Resource = @recurso1, @LockOwner = 'Session';
        SET @bloqueos = 0;
    END TRY
    BEGIN CATCH
        SET @error = ERROR_NUMBER();
        SET @texto = LEFT(ERROR_MESSAGE(), 400);
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        IF @bloqueos >= 2 EXEC sys.sp_releaseapplock @Resource = @recurso2, @LockOwner = 'Session';
        IF @bloqueos >= 1 EXEC sys.sp_releaseapplock @Resource = @recurso1, @LockOwner = 'Session';

        IF EXISTS (SELECT 1 FROM dist.tpc_transaction WHERE gtrid = @gtrid AND decision IS NULL)
        BEGIN
            UPDATE dist.tpc_transaction SET state = 'ABORT', decision = 'ABORT', decided_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;
            EXEC dist.sp_2pc_enviar_decision @gtrid = @gtrid, @decision = 'ABORT', @pendientes = @pendientes OUTPUT;
            IF @pendientes = 0
                UPDATE dist.tpc_transaction SET state = 'END', ended_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;
        END;

        UPDATE dist.transaction_log
        SET state = 'abortada', attempts = 1, error_number = @error, error_message = @texto, ended_at = SYSUTCDATETIME()
        WHERE id_transaction = @id_tx AND state = 'activa';

        THROW;
    END CATCH;

    EXEC dist.sp_2pc_estado @gtrid = @gtrid;
END;
GO

/* ---------------------------------------------------------------------
   12. Transacciones preparadas sin terminar (equivale a XA RECOVER)
      Lee la bitácora de cada participante en línea: lo que sigue en READY
      ('preparada'), con la decisión que tiene el coordinador.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dist.sp_2pc_pendientes
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @sql NVARCHAR(MAX);

    SELECT @sql = STRING_AGG(CAST(
        N'SELECT ''' + node_name + N''' AS participante, l.gtrid, l.id_inventory, l.id_store, l.delta, l.stock_before, l.stock_after, l.prepared_at FROM '
        + QUOTENAME(db_name) + N'.dbo.tpc_participant_log AS l WHERE l.state = ''preparada''' AS NVARCHAR(MAX)), N' UNION ALL ')
    FROM dist.node
    WHERE node_role <> 'nube'
      AND dist.fn_nodo_en_linea(db_name) = 1
      AND OBJECT_ID(QUOTENAME(db_name) + N'.dbo.tpc_participant_log', N'U') IS NOT NULL;

    IF @sql IS NULL
        SET @sql = N'SELECT CAST(NULL AS VARCHAR(20)) AS participante, CAST(NULL AS VARCHAR(40)) AS gtrid, CAST(NULL AS INT) AS id_inventory, CAST(NULL AS INT) AS id_store, CAST(NULL AS INT) AS delta, CAST(NULL AS INT) AS stock_before, CAST(NULL AS INT) AS stock_after, CAST(NULL AS DATETIME2(3)) AS prepared_at WHERE 1 = 0';

    SET @sql = N'
SELECT p.participante, p.gtrid, p.id_inventory, p.id_store, p.delta, p.stock_before, p.stock_after,
       CONVERT(VARCHAR(23), p.prepared_at, 126) AS preparada_en,
       COALESCE(t.state, N''desconocida'') AS estado_coordinador,
       COALESCE(t.decision, N''sin decisión'') AS decision
FROM (' + @sql + N') AS p
LEFT JOIN dist.tpc_transaction AS t ON t.gtrid = p.gtrid
ORDER BY p.prepared_at, p.participante;';

    EXEC sys.sp_executesql @sql;
END;
GO

/* ---------------------------------------------------------------------
   13. Recuperación del 2PC (lo que hace el coordinador al reiniciar)
      - BEGIN-COMMIT sin decisión: aborto presunto -> ABORT a todos.
      - COMMIT sin todos los ACK: reenvía COMMIT a los que faltan.
      - ABORT sin todos los ACK: reenvía ABORT.
      Si un participante sigue fuera de línea, la transacción queda
      pendiente y se intenta de nuevo en la siguiente recuperación.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dist.sp_2pc_recuperar
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @res TABLE (gtrid VARCHAR(40), id_transaction BIGINT, estado_antes VARCHAR(12),
                        accion NVARCHAR(200), estado_despues VARCHAR(12), pendientes INT);
    DECLARE @lista TABLE (orden INT IDENTITY(1,1), gtrid VARCHAR(40));
    DECLARE @i INT = 1, @n INT, @gtrid VARCHAR(40), @estado VARCHAR(12), @id_tx BIGINT,
            @pendientes INT, @accion NVARCHAR(200);

    INSERT INTO @lista (gtrid)
    SELECT gtrid FROM dist.tpc_transaction WHERE state <> 'END' ORDER BY created_at;
    SET @n = (SELECT COUNT(*) FROM @lista);

    WHILE @i <= @n
    BEGIN
        SELECT @gtrid = gtrid FROM @lista WHERE orden = @i;
        SELECT @estado = state, @id_tx = id_transaction FROM dist.tpc_transaction WHERE gtrid = @gtrid;

        IF @estado = 'BEGIN-COMMIT'
        BEGIN
            UPDATE dist.tpc_transaction SET state = 'ABORT', decision = 'ABORT', decided_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;
            EXEC dist.sp_2pc_enviar_decision @gtrid = @gtrid, @decision = 'ABORT', @pendientes = @pendientes OUTPUT;
            SET @accion = N'Sin decisión registrada: aborto presunto, se envió ABORT a los participantes en READY.';
            UPDATE dist.transaction_log
            SET state = 'abortada', attempts = 1, error_number = 50148,
                error_message = N'El coordinador falló antes de decidir: al reiniciar abortó la transacción (aborto presunto).',
                ended_at = SYSUTCDATETIME()
            WHERE id_transaction = @id_tx AND state = 'activa';
        END
        ELSE IF @estado = 'COMMIT'
        BEGIN
            EXEC dist.sp_2pc_enviar_decision @gtrid = @gtrid, @decision = 'COMMIT', @pendientes = @pendientes OUTPUT;
            SET @accion = N'La decisión era COMMIT: se reenvió COMMIT a los participantes que no respondieron ACK.';
            IF @pendientes = 0
                UPDATE dist.transaction_log
                SET state = 'confirmada', attempts = 1, ended_at = SYSUTCDATETIME()
                WHERE id_transaction = @id_tx AND state = 'activa';
        END
        ELSE
        BEGIN
            EXEC dist.sp_2pc_enviar_decision @gtrid = @gtrid, @decision = 'ABORT', @pendientes = @pendientes OUTPUT;
            SET @accion = N'La decisión era ABORT: se reenvió ABORT a los participantes que faltaban.';
        END;

        IF @pendientes = 0
            UPDATE dist.tpc_transaction SET state = 'END', ended_at = SYSUTCDATETIME() WHERE gtrid = @gtrid;

        INSERT INTO @res (gtrid, id_transaction, estado_antes, accion, estado_despues, pendientes)
        SELECT @gtrid, @id_tx, @estado, @accion, state, @pendientes
        FROM dist.tpc_transaction WHERE gtrid = @gtrid;

        SET @i += 1;
    END;

    SELECT gtrid, id_transaction, estado_antes, accion, estado_despues, pendientes
    FROM @res
    ORDER BY id_transaction;
END;
GO

/* ---------------------------------------------------------------------
   14. Permisos de jam_api para lo nuevo (si existe; en la laptop no)
      La API ejecuta los procedimientos; las tablas de bitácora de los
      fragmentos las escribe con los permisos que ya tiene en cada nodo.
   --------------------------------------------------------------------- */
DECLARE @db SYSNAME, @sql NVARCHAR(MAX);

DECLARE bases CURSOR LOCAL FAST_FORWARD FOR
    SELECT db_name FROM dist.node
    WHERE node_role <> 'nube' AND dist.fn_nodo_en_linea(db_name) = 1;

OPEN bases;
FETCH NEXT FROM bases INTO @db;

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'USE ' + QUOTENAME(@db) + N';
IF USER_ID(N''jam_api'') IS NOT NULL
    GRANT SELECT, INSERT, UPDATE ON dbo.tpc_participant_log TO jam_api;';
    EXEC sys.sp_executesql @sql;

    FETCH NEXT FROM bases INTO @db;
END;

CLOSE bases;
DEALLOCATE bases;
GO

/* ---------------------------------------------------------------------
   15. Comprobación
   --------------------------------------------------------------------- */
USE JAM_db;
GO

SELECT * FROM dist.vw_quorum;
GO

SELECT OBJECT_SCHEMA_NAME(object_id) + N'.' + name AS objeto, type_desc AS tipo
FROM sys.objects
WHERE SCHEMA_NAME(schema_id) = N'dist'
  AND name IN (N'tpc_transaction', N'tpc_participant', N'vw_quorum', N'fn_hay_quorum',
               N'fn_parsear_historia', N'sp_validar_historia', N'sp_probar_serializacion',
               N'sp_simular_estampas', N'fn_prevencion_interbloqueo', N'sp_detectar_ciclos',
               N'fn_version_inventario', N'sp_occ_leer', N'sp_occ_ajustar',
               N'sp_2pc_preparar', N'sp_2pc_aplicar', N'sp_2pc_enviar_decision', N'sp_2pc_estado',
               N'sp_2pc_traspasar', N'sp_2pc_pendientes', N'sp_2pc_recuperar')
ORDER BY name;
GO

EXEC dist.sp_probar_serializacion;   -- caso de la unidad: no serializable (ciclo T1 -> T2 -> T1)
GO
