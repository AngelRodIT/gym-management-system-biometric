/*
================================================================================
 Gym System - Migración 007: Titularidad de referencias de cobro emitidas
 Archivo: database/migrations/007_anulacion_titularidad.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/007_anulacion_titularidad.sql

 PROPÓSITO:
 - Crea dbo.ReferenciasCobroEmitidas (append-only, UNIQUE en ReferenciaOperacion)
   para vincular cada referencia de cobro pendiente al socio titular en el
   servidor antes del primer intento de cobro.
 - Impide que una anulación enviada con el id de otro socio (o con una
   referencia no vinculada a ese socio) anule la referencia de A, bloquee su
   reintento legítimo o atribuya la anulación al socio equivocado en auditoría.
 - Si el rol [rl_GymAppRuntime] ya existe, aplica automáticamente permisos
   append-only (GRANT SELECT, INSERT; DENY UPDATE, DELETE) sin requerir
   re-ejecutar Configure-SqlLeastPrivilege.sql.
 - Transaccional, idempotente y conserva intactos los pagos y anulaciones previas.
 (Nota: la migración 006 queda reservada para asistencia/sesiones.)
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Membresias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las tablas requeridas (incluyendo dbo.ReferenciasCobroAnuladas de migración 005). Aplica primero las migraciones 001 a 005.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @PagosAntes BIGINT;
DECLARE @TotalPagosAntes DECIMAL(18,2);
DECLARE @AnuladasAntes BIGINT;

SELECT @PagosAntes = COUNT_BIG(*), @TotalPagosAntes = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;
SELECT @AnuladasAntes = COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Registro append-only de titularidad de referencias emitidas antes del intento de cobro
    IF OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.ReferenciasCobroEmitidas
            (
                id BIGINT IDENTITY(1,1) NOT NULL
                    CONSTRAINT PK_ReferenciasCobroEmitidas PRIMARY KEY,
                ReferenciaOperacion NVARCHAR(64) NOT NULL,
                IdMiembro BIGINT NOT NULL,
                OperadorId BIGINT NOT NULL,
                OperadorUsuario NVARCHAR(50) NOT NULL,
                FechaEmisionUtc DATETIME2(0) NOT NULL
                    CONSTRAINT DF_ReferenciasCobroEmitidas_FechaUtc DEFAULT (SYSUTCDATETIME()),
                CONSTRAINT UX_ReferenciasCobroEmitidas_Referencia UNIQUE (ReferenciaOperacion),
                CONSTRAINT CK_ReferenciasCobroEmitidas_Referencia CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),
                CONSTRAINT CK_ReferenciasCobroEmitidas_IdMiembro CHECK (IdMiembro > 0),
                CONSTRAINT CK_ReferenciasCobroEmitidas_Operador CHECK (LEN(LTRIM(RTRIM(OperadorUsuario))) > 0),
                CONSTRAINT FK_ReferenciaEmitida_Operador FOREIGN KEY (OperadorId)
                    REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_ReferenciasCobroEmitidas_IdMiembro'
          AND object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE NONCLUSTERED INDEX IX_ReferenciasCobroEmitidas_IdMiembro
                ON dbo.ReferenciasCobroEmitidas (IdMiembro, FechaEmisionUtc DESC, id DESC);
        ';
    END;

    -- 2. Si el rol de mínimos privilegios ya existe, conceder permisos append-only en dbo.ReferenciasCobroEmitidas
    --    y reafirmarlos en dbo.ReferenciasCobroAnuladas y dbo.Pagos
    IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT, INSERT ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];
            GRANT SELECT, INSERT ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            GRANT SELECT, INSERT ON dbo.Pagos TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.Pagos TO [rl_GymAppRuntime];
        ';
    END;

    -- 3. Verificar conservación exacta de pagos y anulaciones previas
    DECLARE @PagosDespues BIGINT;
    DECLARE @TotalPagosDespues DECIMAL(18,2);
    DECLARE @AnuladasDespues BIGINT;

    SELECT @PagosDespues = COUNT_BIG(*), @TotalPagosDespues = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;
    SELECT @AnuladasDespues = COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;

    IF @PagosAntes <> @PagosDespues
        OR @TotalPagosAntes <> @TotalPagosDespues
        OR @AnuladasAntes <> @AnuladasDespues
    BEGIN
        THROW 50070, N'ERROR: Inconsistencia detectada en conteos o totales tras la migración 007. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 007 (titularidad de referencias de cobro emitidas) aplicada correctamente en [' + @DbName + N'].';
    PRINT N'     Pagos=' + CAST(@PagosDespues AS NVARCHAR(20))
        + N', TotalPagos=' + CAST(@TotalPagosDespues AS NVARCHAR(30))
        + N', Anuladas=' + CAST(@AnuladasDespues AS NVARCHAR(20));
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
