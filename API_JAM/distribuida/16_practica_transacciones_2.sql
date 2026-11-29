/* =====================================================================
   JAM - Base de datos distribuida
   16. Práctica de la Unidad 4, segunda parte: anomalías, serialización,
       estampas de tiempo, control optimista, interbloqueo distribuido,
       2PC explícito con fallas y quórum
   ---------------------------------------------------------------------
   Requisitos: 13 y 15 ejecutados. La primera parte es el script 14.
   Se ejecuta en SSMS con un usuario administrador (no con jam_api).

   Cómo usarla (igual que el 14):
     - "UNA SESIÓN": se ejecuta de corrido con F5 y deja todo como estaba.
     - "DOS SESIONES": está comentada; se copia a dos ventanas (New Query)
       y se ejecuta paso a paso.
     - "SOLO EN LA LAPTOP": apaga bases; no se hace en la VM.

   Etapas:
     A. Anomalías y niveles de aislamiento              (4.2.1)
     B. Serialización y grafo de precedencias           (4.1.3 y 4.1.4)
     C. Estampas de tiempo y control optimista          (4.2.3)
     D. Interbloqueo: Wait-Die, Wound-Wait y detección  (4.2.4)
     E. 2PC explícito, fallas y recuperación            (4.3.2, etapa C)
     F. Quórum                                          (4.3.3, etapa E)
   La etapa D del documento (espejeo) está en el script 14, etapa D.
   Al final viene la tabla de evidencias.
   ===================================================================== */

USE JAM_db;
GO
SET NOCOUNT ON;
SET XACT_ABORT OFF;
GO

/* ---------------------------------------------------------------------
   Preparación (UNA SESIÓN)
   1. Una talla y color con existencias en Tijuana (1) y CDMX (2); su id
      queda en la sesión.
   2. Una tabla de práctica para las anomalías, así no se tocan datos de
      la tienda. Se borra al final.
   --------------------------------------------------------------------- */
DECLARE @v INT = (
    SELECT TOP (1) a.id_variant
    FROM dbo.inventory AS a
    JOIN dbo.inventory AS b ON b.id_variant = a.id_variant AND b.id_store = 2 AND b.deleted = 0 AND b.stock >= 5
    WHERE a.id_store = 1 AND a.deleted = 0 AND a.stock >= 5
    ORDER BY a.id_variant);

EXEC sys.sp_set_session_context @key = N'v', @value = @v;
PRINT CONCAT(N'Variante de prueba: ', @v, N'. Úsala en los bloques de DOS SESIONES.');

SELECT 'antes' AS momento, i.id_store, i.id_variant, i.stock
FROM dbo.inventory AS i
WHERE i.id_variant = @v AND i.id_store IN (1, 2)
ORDER BY i.id_store;
GO

IF OBJECT_ID(N'dist.practica_cuenta', N'U') IS NOT NULL
    DROP TABLE dist.practica_cuenta;

CREATE TABLE dist.practica_cuenta (
    id_cuenta INT           NOT NULL PRIMARY KEY,
    cliente   NVARCHAR(40)  NOT NULL,
    nodo      VARCHAR(10)   NOT NULL,
    saldo     DECIMAL(10,2) NOT NULL
);
CREATE INDEX ix_practica_cuenta_nodo ON dist.practica_cuenta (nodo);

INSERT INTO dist.practica_cuenta (id_cuenta, cliente, nodo, saldo)
VALUES (1, N'Cliente Tijuana A', 'tijuana', 1000.00),
       (2, N'Cliente Tijuana B', 'tijuana',  500.00),
       (3, N'Cliente CDMX A',    'cdmx',     800.00);

SELECT * FROM dist.practica_cuenta;
GO

/* =====================================================================
   ETAPA A. Anomalías y niveles de aislamiento (4.2.1)
   Recordatorio: las cuatro bases tienen READ_COMMITTED_SNAPSHOT, así que
   READ COMMITTED lee la última versión confirmada sin esperar.
   Antes de cada bloque:  UPDATE dist.practica_cuenta SET saldo = 1000 WHERE id_cuenta = 1;
   ===================================================================== */

/* A1. Lectura sucia (DOS SESIONES)

   -- SESIÓN 1
   USE JAM_db;
   BEGIN TRANSACTION;
   UPDATE dist.practica_cuenta SET saldo = 0 WHERE id_cuenta = 1;   -- sin confirmar

   -- SESIÓN 2
   USE JAM_db;
   SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 0.00  <- lectura sucia
   SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 1000.00 al instante (versión confirmada)

   -- SESIÓN 1
   ROLLBACK;   -- el 0 que leyó la sesión 2 nunca existió
*/

/* A2. Lectura no repetible (DOS SESIONES), tres niveles

   (a) READ COMMITTED: la anomalía ocurre
   -- SESIÓN 1
   SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
   BEGIN TRANSACTION;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 1000.00
   -- SESIÓN 2
   UPDATE dist.practica_cuenta SET saldo = 900 WHERE id_cuenta = 1;   -- no espera
   -- SESIÓN 1
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 900.00  <- cambió dentro de la misma transacción
   COMMIT;

   (b) REPEATABLE READ: 2PL, la sesión 2 espera
   UPDATE dist.practica_cuenta SET saldo = 1000 WHERE id_cuenta = 1;
   -- SESIÓN 1
   SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
   BEGIN TRANSACTION;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 1000.00 (bloqueo S hasta el COMMIT)
   -- SESIÓN 2
   UPDATE dist.practica_cuenta SET saldo = 900 WHERE id_cuenta = 1;   -- se queda esperando
   -- SESIÓN 1
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 1000.00 otra vez
   COMMIT;   -- ahora termina la sesión 2

   (c) SNAPSHOT: MVCC, nadie espera y la lectura se repite
   UPDATE dist.practica_cuenta SET saldo = 1000 WHERE id_cuenta = 1;
   -- SESIÓN 1
   SET TRANSACTION ISOLATION LEVEL SNAPSHOT;
   BEGIN TRANSACTION;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 1000.00
   -- SESIÓN 2
   UPDATE dist.practica_cuenta SET saldo = 900 WHERE id_cuenta = 1;   -- no espera
   -- SESIÓN 1
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 1000.00 (versión del inicio de la transacción)
   COMMIT;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 900.00 (transacción nueva)
*/

/* A3. Lectura fantasma (DOS SESIONES)

   (a) REPEATABLE READ: aparece un renglón nuevo
   -- SESIÓN 1
   SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
   BEGIN TRANSACTION;
   SELECT COUNT(*) AS cuentas_tijuana FROM dist.practica_cuenta WHERE nodo = 'tijuana';   -- 2
   -- SESIÓN 2
   INSERT INTO dist.practica_cuenta VALUES (4, N'Cliente Tijuana C', 'tijuana', 300);   -- no espera
   -- SESIÓN 1
   SELECT COUNT(*) AS cuentas_tijuana FROM dist.practica_cuenta WHERE nodo = 'tijuana';   -- 3  <- fantasma
   COMMIT;

   (b) SERIALIZABLE: bloqueo de rango, la inserción espera
   DELETE FROM dist.practica_cuenta WHERE id_cuenta = 4;
   -- SESIÓN 1
   SET TRANSACTION ISOLATION LEVEL SERIALIZABLE;
   BEGIN TRANSACTION;
   SELECT COUNT(*) AS cuentas_tijuana FROM dist.practica_cuenta WHERE nodo = 'tijuana';   -- 2
   -- SESIÓN 2
   INSERT INTO dist.practica_cuenta VALUES (4, N'Cliente Tijuana C', 'tijuana', 300);   -- se queda esperando
   -- SESIÓN 1 (en una tercera ventana se ve el bloqueo de rango RangeS-S):
   --   SELECT request_session_id, resource_type, request_mode, request_status
   --   FROM sys.dm_tran_locks WHERE resource_database_id = DB_ID(N'JAM_db') AND request_mode LIKE 'Range%';
   SELECT COUNT(*) AS cuentas_tijuana FROM dist.practica_cuenta WHERE nodo = 'tijuana';   -- 2 otra vez
   COMMIT;   -- ahora entra la inserción
   DELETE FROM dist.practica_cuenta WHERE id_cuenta = 4;
*/

/* A4. Actualización perdida (DOS SESIONES, iniciar la segunda antes de
   que pasen los 10 segundos de la primera)

   (a) Leer, calcular y escribir sin bloqueo: se pierde un retiro
   UPDATE dist.practica_cuenta SET saldo = 1000 WHERE id_cuenta = 1;
   -- SESIÓN 1 y SESIÓN 2 (el mismo código en las dos)
   BEGIN TRANSACTION;
   DECLARE @s DECIMAL(10,2) = (SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1);
   WAITFOR DELAY '00:00:10';
   UPDATE dist.practica_cuenta SET saldo = @s - 100 WHERE id_cuenta = 1;
   COMMIT;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 900.00, debía ser 800.00

   (b) La misma lectura con UPDLOCK (2PL): la segunda espera y no se pierde nada
   UPDATE dist.practica_cuenta SET saldo = 1000 WHERE id_cuenta = 1;
   -- SESIÓN 1 y SESIÓN 2
   BEGIN TRANSACTION;
   DECLARE @s DECIMAL(10,2) = (SELECT saldo FROM dist.practica_cuenta WITH (UPDLOCK) WHERE id_cuenta = 1);
   WAITFOR DELAY '00:00:10';
   UPDATE dist.practica_cuenta SET saldo = @s - 100 WHERE id_cuenta = 1;
   COMMIT;
   SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1;   -- 800.00

   (c) SNAPSHOT: la segunda escritura detecta el conflicto y aborta
   UPDATE dist.practica_cuenta SET saldo = 1000 WHERE id_cuenta = 1;
   -- SESIÓN 1 y SESIÓN 2
   SET TRANSACTION ISOLATION LEVEL SNAPSHOT;
   BEGIN TRANSACTION;
   DECLARE @s DECIMAL(10,2) = (SELECT saldo FROM dist.practica_cuenta WHERE id_cuenta = 1);
   WAITFOR DELAY '00:00:10';
   UPDATE dist.practica_cuenta SET saldo = @s - 100 WHERE id_cuenta = 1;
   COMMIT;
   -- Una sesión termina bien; la otra recibe el error 3960 (conflicto de
   -- actualización en aislamiento snapshot): se deshace y hay que reintentar.
   SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
*/

/* A5 (UNA SESIÓN): qué nivel usa cada sesión abierta */
SELECT sesion, estado, aislamiento, base, programa
FROM dist.vw_transacciones_activas;

SELECT session_id,
       CASE transaction_isolation_level
            WHEN 1 THEN 'READ UNCOMMITTED' WHEN 2 THEN 'READ COMMITTED'
            WHEN 3 THEN 'REPEATABLE READ'  WHEN 4 THEN 'SERIALIZABLE'
            WHEN 5 THEN 'SNAPSHOT' END AS aislamiento_de_esta_sesion
FROM sys.dm_exec_sessions
WHERE session_id = @@SPID;
GO

/* =====================================================================
   ETAPA B. Serialización (4.1.3 y 4.1.4)
   T1 (registro de pago): lee el saldo del cliente en Tijuana y marca el
   pedido como pagado en CDMX. T2 (cancelación): lee el total del pedido
   en CDMX y ajusta el saldo del cliente en Tijuana.
   ===================================================================== */

/* B1 (UNA SESIÓN): la historia intercalada del caso de la unidad.
   Esperado: arcos T1 -> T2 y T2 -> T1, "serializable = no". La historia
   local de Tijuana ordena T1 antes que T2 y la de CDMX al revés. */
EXEC dist.sp_probar_serializacion
     @historia = N'R1(tijuana.saldo) R2(cdmx.total) W1(cdmx.total) W2(tijuana.saldo)';
GO

/* B2 (UNA SESIÓN): la misma historia en orden serial (lo que produce el
   2PL: T2 espera a que T1 confirme). Esperado: "si", orden T1 -> T2. */
EXEC dist.sp_probar_serializacion
     @historia = N'R1(tijuana.saldo) W1(cdmx.total) R2(cdmx.total) W2(tijuana.saldo)';
GO

/* B3 (UNA SESIÓN): una historia intercalada que sí es serializable
   (equivale a T2 -> T1 -> T3). */
EXEC dist.sp_probar_serializacion
     @historia = N'R2(x) R1(y) W2(x) R1(x) W3(y) W1(x)';
GO

/* =====================================================================
   ETAPA C. Estampas de tiempo y control optimista (4.2.3)
   ===================================================================== */

/* C1 (UNA SESIÓN): la historia de B1 con estampas: ts(T1) = 10, ts(T2) = 20.
   Esperado: W1(cdmx.total) aborta a T1 (10 < RT = 20); T2 confirma.
   El protocolo impide la historia no serializable sin bloquear a nadie. */
EXEC dist.sp_simular_estampas
     @historia = N'R1(tijuana.saldo) R2(cdmx.total) W1(cdmx.total) W2(tijuana.saldo)';
GO

/* C2 (UNA SESIÓN): regla de escritura de Thomas.
   W1(x) llega después de W2(x): con la regla se ignora; sin ella, T1 aborta. */
EXEC dist.sp_simular_estampas @historia = N'R1(y) W2(x) W1(x)', @regla_thomas = 1;
EXEC dist.sp_simular_estampas @historia = N'R1(y) W2(x) W1(x)', @regla_thomas = 0;
GO

/* C3 (UNA SESIÓN): control optimista real sobre el inventario de Tijuana.
   T1 y T2 leen la misma versión; T1 valida y escribe; T2 falla la
   validación (error 50131) porque el dato cambió; T2 vuelve a leer y
   reintenta. Al final las existencias quedan como estaban. */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
DECLARE @lectura TABLE (id_inventory INT, id_store INT, id_variant INT, stock INT, version VARCHAR(18), leido_de_updated_at VARCHAR(23));
DECLARE @version VARCHAR(18), @stock INT, @stock_t1 INT, @stock_t2 INT;

-- Fase de lectura de T1 y T2: los dos ven la misma versión
INSERT INTO @lectura EXEC dist.sp_occ_leer @id_store = 1, @id_variant = @v;
SELECT @version = version, @stock = stock FROM @lectura;
SET @stock_t1 = @stock + 1;   -- lo que escribe T1
SET @stock_t2 = @stock - 1;   -- lo que intenta escribir T2
SELECT 'C3 lectura de T1 y T2' AS paso, @stock AS stock, @version AS version;

-- T1: validación correcta y escritura
EXEC dist.sp_occ_ajustar @id_store = 1, @id_variant = @v, @nuevo_stock = @stock_t1, @version_leida = @version;

-- T2: valida con la versión vieja
BEGIN TRY
    EXEC dist.sp_occ_ajustar @id_store = 1, @id_variant = @v, @nuevo_stock = @stock_t2, @version_leida = @version;
END TRY
BEGIN CATCH
    SELECT 'C3 T2 con la versión vieja' AS paso, ERROR_NUMBER() AS error, ERROR_MESSAGE() AS mensaje;   -- 50131
END CATCH;

-- T2 reinicia: vuelve a leer y escribe el valor original
DELETE FROM @lectura;
INSERT INTO @lectura EXEC dist.sp_occ_leer @id_store = 1, @id_variant = @v;
SELECT @version = version FROM @lectura;
EXEC dist.sp_occ_ajustar @id_store = 1, @id_variant = @v, @nuevo_stock = @stock, @version_leida = @version;

SELECT TOP (3) id_transaction, tx_type, state, error_number, error_message
FROM dist.transaction_log
WHERE tx_type = 'ajuste_optimista'
ORDER BY id_transaction DESC;   -- confirmada, abortada (50131), confirmada
GO

/* C4. OCC desde dos ventanas (DOS SESIONES): lo mismo que C3 a mano.
   -- SESIÓN 1 y SESIÓN 2
   EXEC JAM_db.dist.sp_occ_leer @id_store = 1, @id_variant = <v>;   -- copiar la versión
   -- SESIÓN 1
   EXEC JAM_db.dist.sp_occ_ajustar 1, <v>, <stock + 1>, '<versión>';   -- confirmada
   -- SESIÓN 2
   EXEC JAM_db.dist.sp_occ_ajustar 1, <v>, <stock>, '<versión>';       -- error 50131
*/

/* =====================================================================
   ETAPA D. Interbloqueo: prevención y detección (4.2.4)
   ===================================================================== */

/* D1 (UNA SESIÓN): Wait-Die y Wound-Wait.
   T10 es más antigua que T20 (menor estampa). */
SELECT c.caso, c.ts_solicitante, c.ts_poseedor,
       dist.fn_prevencion_interbloqueo('wait-die',   c.ts_solicitante, c.ts_poseedor) AS wait_die,
       dist.fn_prevencion_interbloqueo('wound-wait', c.ts_solicitante, c.ts_poseedor) AS wound_wait
FROM (VALUES (N'La antigua pide lo que tiene la joven', 10, 20),
             (N'La joven pide lo que tiene la antigua', 20, 10)) AS c (caso, ts_solicitante, ts_poseedor);
GO

/* D2 (UNA SESIÓN): grafo de espera global. Cada nodo solo ve sus arcos:
   Tijuana ve T1 -> T2 y CDMX ve T2 -> T1. Juntos forman el ciclo. */
EXEC dist.sp_detectar_ciclos @arcos_extra = N'T1>T2, T2>T1';            -- hay_interbloqueo = si
EXEC dist.sp_detectar_ciclos @arcos_extra = N'T1>T2, T2>T3, T3>T1, T3>T4';   -- ciclo de tres
EXEC dist.sp_detectar_ciclos @arcos_extra = N'T1>T2, T2>T3';            -- cadena sin ciclo
GO

/* D3. Esperas reales (DOS SESIONES + una tercera para mirar)
   -- SESIÓN 1
   BEGIN TRANSACTION;
   UPDATE dist.practica_cuenta SET saldo = saldo + 1 WHERE id_cuenta = 1;
   -- SESIÓN 2
   UPDATE dist.practica_cuenta SET saldo = saldo + 1 WHERE id_cuenta = 1;   -- espera
   -- SESIÓN 3
   EXEC JAM_db.dist.sp_detectar_ciclos;   -- arco S<sesión 2> -> S<sesión 1>, sin ciclo
   EXEC JAM_db.dist.sp_detectar_ciclos @arcos_extra = N'S<sesión 1>>S<sesión 2>';   -- con el arco que daría otro nodo: ciclo
   -- SESIÓN 1
   ROLLBACK;
*/

/* D4. Tiempo de espera como red de seguridad (DOS SESIONES)
   Un ciclo entre dos servidores no lo ve ningún detector local; se rompe
   cuando a una de las dos se le acaba el tiempo de espera.
   -- SESIÓN 1
   BEGIN TRANSACTION;
   UPDATE dist.practica_cuenta SET saldo = saldo + 1 WHERE id_cuenta = 1;
   -- SESIÓN 2
   SET LOCK_TIMEOUT 3000;   -- 3 segundos
   UPDATE dist.practica_cuenta SET saldo = saldo + 1 WHERE id_cuenta = 1;
   -- a los 3 s: Msg 1222 "Lock request time out period exceeded"
   SET LOCK_TIMEOUT -1;     -- sin límite otra vez
   -- SESIÓN 1
   ROLLBACK;
*/

/* =====================================================================
   ETAPA E. Confirmación en dos fases explícita (4.3.2 y etapa C)
   Coordinador: JAM_db (dist.tpc_transaction). Participantes: la central y
   los dos fragmentos (dbo.tpc_participant_log en cada uno).
   dist.sp_2pc_pendientes hace lo que XA RECOVER: lista lo que quedó en
   READY sin terminar. Todo se mueve de a 1 pieza y al final se regresa.
   ===================================================================== */

/* Comparación central / fragmentos de la variante (se usa en cada paso) */
CREATE OR ALTER PROCEDURE dist.sp_practica_stock
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
    SELECT c.id_store,
           c.stock                                   AS central,
           CASE c.id_store WHEN 1 THEN t.stock WHEN 2 THEN m.stock END AS fragmento
    FROM JAM_db.dbo.inventory AS c
    LEFT JOIN JAM_tijuana.dbo.inventory AS t ON t.id_inventory = c.id_inventory
    LEFT JOIN JAM_cdmx.dbo.inventory    AS m ON m.id_inventory = c.id_inventory
    WHERE c.id_variant = @v AND c.id_store IN (1, 2)
    ORDER BY c.id_store;
END;
GO

/* E1 (UNA SESIÓN): sin fallas. XA RECOVER antes y después: vacío.
   Esperado: tres VOTE-COMMIT, tres ACK, coordinador END, "confirmada". */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
EXEC dist.sp_2pc_pendientes;
EXEC dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 1, @hacia_store = 2, @cantidad = 1;
EXEC dist.sp_2pc_pendientes;
EXEC dist.sp_practica_stock;
GO

/* E2 (UNA SESIÓN): un participante vota VOTE-ABORT.
   Esperado: ABORT -> END, "abortada" (50144), existencias sin cambio. */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
EXEC dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 1, @hacia_store = 2, @cantidad = 1,
     @falla = 'participante_vota_abort';
GO

/* E3 (UNA SESIÓN): un participante no responde antes de votar.
   Esperado: el coordinador agota el tiempo y aborta (50145). */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
EXEC dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 1, @hacia_store = 2, @cantidad = 1,
     @falla = 'participante_sin_respuesta';
GO

/* E4 (UNA SESIÓN): un participante cae en READY (votó VOTE-COMMIT).
   Esperado: COMMIT decidido, Tijuana sin ACK; sp_2pc_pendientes lo
   muestra "preparada" con decisión COMMIT; al recuperarse pregunta la
   decisión, aplica COMMIT y el coordinador escribe END. */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
EXEC dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 2, @hacia_store = 1, @cantidad = 1,
     @falla = 'participante_en_ready';
EXEC dist.sp_practica_stock;     -- Tijuana: la central ya cambió y el fragmento todavía no
EXEC dist.sp_2pc_pendientes;     -- XA RECOVER: tijuana en READY
EXEC dist.sp_2pc_recuperar;
EXEC dist.sp_2pc_pendientes;     -- vacío
EXEC dist.sp_practica_stock;     -- central = fragmento
GO

/* E5 (UNA SESIÓN): el coordinador cae antes de decidir.
   Esperado: los tres en READY "sin decisión"; al reiniciar el coordinador
   aborta (aborto presunto, 50148) y nada cambia. */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
EXEC dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 1, @hacia_store = 2, @cantidad = 1,
     @falla = 'coordinador_antes_de_decidir';
EXEC dist.sp_2pc_pendientes;     -- tres participantes en READY, sin decisión
EXEC dist.sp_2pc_recuperar;      -- ABORT
EXEC dist.sp_2pc_pendientes;     -- vacío
GO

/* E6 (UNA SESIÓN): el coordinador cae después de escribir COMMIT.
   Esperado: nadie aplicó todavía; los tres en READY con decisión COMMIT;
   al reiniciar reenvía COMMIT y se aplica en todos. */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
EXEC dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 1, @hacia_store = 2, @cantidad = 1,
     @falla = 'coordinador_tras_commit';
EXEC dist.sp_2pc_pendientes;     -- tres en READY, decisión COMMIT
EXEC dist.sp_2pc_recuperar;      -- COMMIT
EXEC dist.sp_2pc_pendientes;     -- vacío
EXEC dist.sp_practica_stock;
GO

/* E7 (UNA SESIÓN): se regresa la pieza que quedó en CDMX (E1 - E4 + E6 = 1) */
DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
EXEC dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 2, @hacia_store = 1, @cantidad = 1;
EXEC dist.sp_practica_stock;

SELECT TOP (8) t.gtrid, t.state AS coordinador, t.decision, t.simulated_failure AS falla,
       l.state AS estado, l.error_number
FROM dist.tpc_transaction AS t
JOIN dist.transaction_log AS l ON l.id_transaction = t.id_transaction
ORDER BY t.created_at DESC;
GO

/* E8. Participante realmente fuera de línea (SOLO EN LA LAPTOP)
   DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
   ALTER DATABASE JAM_cdmx SET OFFLINE WITH ROLLBACK IMMEDIATE;
   EXEC JAM_db.dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 1, @hacia_store = 2, @cantidad = 1;
   -- cdmx "sin respuesta" -> ABORT, 50145
   ALTER DATABASE JAM_cdmx SET ONLINE;
   EXEC JAM_db.dist.sp_sincronizar_nodos;
*/

/* =====================================================================
   ETAPA F. Quórum (4.3.3, etapa E)
   4 nodos: quórum = 3. Con un nodo caído el sistema sigue "Primary" y
   acepta escrituras coordinadas; con dos, queda "non-Primary" y las
   rechaza (error 50146) hasta que vuelve la mayoría.
   ===================================================================== */

/* F1 (UNA SESIÓN) */
SELECT * FROM dist.vw_quorum;   -- 4 en línea, Primary
GO

/* F2 a F4 (SOLO EN LA LAPTOP, en esta misma ventana)
   DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);

   -- F2: cae un nodo -> sigue Primary
   ALTER DATABASE JAM_online SET OFFLINE WITH ROLLBACK IMMEDIATE;
   SELECT * FROM JAM_db.dist.vw_quorum;   -- 3 de 4, Primary, nodos_fuera = online
   EXEC JAM_db.dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 1, @hacia_store = 2, @cantidad = 1;   -- se acepta

   -- F3: cae otro -> non-Primary
   ALTER DATABASE JAM_cdmx SET OFFLINE WITH ROLLBACK IMMEDIATE;
   SELECT * FROM JAM_db.dist.vw_quorum;   -- 2 de 4, non-Primary
   EXEC JAM_db.dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 2, @hacia_store = 1, @cantidad = 1;   -- error 50146
   EXEC JAM_db.dist.sp_occ_ajustar 1, @v, 0, '0x0000000000000000';                                         -- error 50146

   -- F4: vuelven los nodos -> Primary otra vez
   ALTER DATABASE JAM_cdmx SET ONLINE;
   ALTER DATABASE JAM_online SET ONLINE;
   EXEC JAM_db.dist.sp_sincronizar_nodos;
   SELECT * FROM JAM_db.dist.vw_quorum;   -- 4 de 4, Primary
   EXEC JAM_db.dist.sp_2pc_traspasar @id_variant = @v, @desde_store = 2, @hacia_store = 1, @cantidad = 1;   -- regresa la pieza de F2
*/

/* =====================================================================
   Cierre (UNA SESIÓN): se borra la tabla de práctica y se comprueba que
   las existencias son las del principio.
   ===================================================================== */
IF OBJECT_ID(N'dist.practica_cuenta', N'U') IS NOT NULL
    DROP TABLE dist.practica_cuenta;
DROP PROCEDURE IF EXISTS dist.sp_practica_stock;
GO

DECLARE @v INT = CAST(SESSION_CONTEXT(N'v') AS INT);
SELECT 'después' AS momento, i.id_store, i.id_variant, i.stock
FROM dbo.inventory AS i
WHERE i.id_variant = @v AND i.id_store IN (1, 2)
ORDER BY i.id_store;
-- Las existencias deben ser las mismas que en "antes".

SELECT TOP (25) id_transaction, tx_type, state, attempts, error_number, started_at, ended_at
FROM dist.transaction_log
ORDER BY id_transaction DESC;
GO

/* =====================================================================
   Evidencias de la práctica (segunda parte)
   ---------------------------------------------------------------------
   Etapa  Concepto                         Evidencia (captura)
   A      Lectura sucia                    A1: 0.00 con READ UNCOMMITTED; 1000.00 con READ COMMITTED
   A      Lectura no repetible             A2: 1000 -> 900 (READ COMMITTED); espera (REPEATABLE READ);
                                           mismo valor sin espera (SNAPSHOT)
   A      Fantasma                         A3: 2 -> 3 (REPEATABLE READ); espera y RangeS-S (SERIALIZABLE)
   A      Actualización perdida            A4: 900 en vez de 800; 800 con UPDLOCK; error 3960 con SNAPSHOT
   B      Serialización                    B1: arcos T1->T2 y T2->T1, "no"; B2 y B3: "si" y su orden serial
   C      Estampas de tiempo               C1: T1 aborta (10 < RT = 20); C2: "ignorada" (Thomas) / "aborta"
   C      Control optimista                C3: confirmada, abortada 50131, confirmada
   D      Wait-Die / Wound-Wait            D1: tabla de decisiones
   D      Detección distribuida            D2: ciclo con arcos de dos nodos; D3: arco local real
   D      Tiempo de espera                 D4: Msg 1222
   E      2PC con XA RECOVER               E1: pendientes vacío antes y después; END con tres ACK
   E      Fallas de la Tabla 8             E2 a E6: estado del coordinador, votos, pendientes antes y
                                           después de sp_2pc_recuperar
   F      Quórum                           F1 a F4: vw_quorum en cada paso y el error 50146
   ===================================================================== */
