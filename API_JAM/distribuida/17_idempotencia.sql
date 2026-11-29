/* =====================================================================
   JAM - Base de datos distribuida
   17. Claves de idempotencia (Idempotency-Key)
   ---------------------------------------------------------------------
   Requisitos: db_jam.sql y 09_tokens_y_accesos.sql ejecutados.

   Solo AGREGA una tabla; no borra ni modifica lo que ya existe:
     dbo.idempotency_keys: respuesta guardada de cada POST que llegó con
     el encabezado Idempotency-Key a una ruta protegida (/orders/checkout
     y /distributed/2pc/transfer). Si el cliente reintenta con la misma
     clave (porque se cayó la red y no supo si su compra pasó), la API
     devuelve la respuesta guardada en lugar de cobrar o transferir dos
     veces.

   La clave es única por cuenta (id_customer + idem_key). request_hash es
   el SHA-256 de método + ruta + cuerpo: la misma clave con otro cuerpo
   es un error del cliente (422). status NULL = la primera petición sigue
   en curso (409 si llega un reintento mientras tanto).

   Vive solo en el nodo central (JAM_db): no se fragmenta, no se replica
   y no se copia al espejo de Azure. Los renglones de más de 24 horas se
   pueden borrar (la API los ignora y los reemplaza).

   El usuario jam_api (script 06) ya tiene permiso sobre el esquema dbo.

   Se puede ejecutar varias veces.
   ===================================================================== */

USE JAM_db;
GO
SET NOCOUNT ON;
GO

IF OBJECT_ID(N'dbo.idempotency_keys', N'U') IS NULL
CREATE TABLE dbo.idempotency_keys (
    id_key         INT IDENTITY(1,1) NOT NULL,
    id_customer    INT            NOT NULL,
    idem_key       VARCHAR(100)   NOT NULL,
    request_hash   CHAR(64)       NOT NULL,
    status         SMALLINT       NULL,      -- NULL = en curso
    response_body  NVARCHAR(MAX)  NULL,
    created_at     DATETIME2(0)   NOT NULL CONSTRAINT df_idempotency_keys_created DEFAULT SYSUTCDATETIME(),
    CONSTRAINT pk_idempotency_keys PRIMARY KEY (id_key),
    CONSTRAINT uq_idempotency_keys UNIQUE (id_customer, idem_key),
    CONSTRAINT ck_idempotency_keys_status CHECK (status IS NULL OR status BETWEEN 100 AND 599)
);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'ix_idempotency_keys_created' AND object_id = OBJECT_ID(N'dbo.idempotency_keys'))
CREATE INDEX ix_idempotency_keys_created ON dbo.idempotency_keys (created_at);
GO

/* Limpieza opcional (también se puede programar en un Job del Agent):
   DELETE FROM dbo.idempotency_keys WHERE created_at < DATEADD(HOUR, -24, SYSUTCDATETIME()); */

/* Resultado esperado: la tabla, vacía la primera vez */
SELECT N'idempotency_keys' AS tabla, COUNT(*) AS renglones FROM dbo.idempotency_keys;
GO
