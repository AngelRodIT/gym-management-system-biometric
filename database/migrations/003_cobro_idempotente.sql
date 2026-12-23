/*
================================================================================
 Gym System - Migración 003: Cobros vinculados a socio y reintentos idempotentes
 Archivo: database/migrations/003_cobro_idempotente.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/003_cobro_idempotente.sql

 PROPÓSITO:
 - Vincula cada cobro nuevo de dbo.Pagos a un socio (IdMiembro, FK ON DELETE SET NULL)
   y captura su instantánea histórica de nombre (NombreSocioHistorico), conservando
   intactos los pagos históricos anteriores con IdMiembro = NULL y ReferenciaOperacion = NULL
   (vinculación desconocida) y permitiendo dar de baja socios sin perder sus pagos.
 - Agrega ReferenciaOperacion NVARCHAR(64) NULL con índice UNIQUE filtrado
   (UX_Pagos_ReferenciaOperacion WHERE ReferenciaOperacion IS NOT NULL) para
   garantizar idempotencia en SQL Server sin impedir múltiples pagos legados con NULL.
 - Agrega instantánea histórica del plan cobrado (NombrePlanHistorico,
   PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico) para
   conservar el plan e importe históricos incluso ante ediciones o retiro del plan.
 - Usa lotes compilados separados (sp_executesql) tras agregar columnas para
   evitar Msg 207 / Msg 1911 al crear FK, CHECK e índices dentro de una misma
   transacción atómica e idempotente.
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
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las tablas requeridas (dbo.Membresias, dbo.Miembros, dbo.Pagos).', 16, 1, @DbName);
    RETURN;
END;

DECLARE @MembresiasAntes BIGINT;
DECLARE @MiembrosAntes BIGINT;
DECLARE @PagosAntes BIGINT;
DECLARE @TotalPagosAntes DECIMAL(18,2);

SELECT @MembresiasAntes = COUNT_BIG(*) FROM dbo.Membresias;
SELECT @MiembrosAntes = COUNT_BIG(*) FROM dbo.Miembros;
SELECT @PagosAntes = COUNT_BIG(*), @TotalPagosAntes = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Agregar columnas de vinculación a socio, referencia única y snapshots históricos
    --    (NULL permitido para conservar pagos anteriores con vinculación desconocida y soportar baja de socio).
    IF COL_LENGTH(N'dbo.Pagos', N'IdMiembro') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD IdMiembro BIGINT NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD ReferenciaOperacion NVARCHAR(64) NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'NombreSocioHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD NombreSocioHistorico NVARCHAR(100) NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'NombrePlanHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD NombrePlanHistorico NVARCHAR(100) NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'PrecioPlanHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD PrecioPlanHistorico DECIMAL(10,2) NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'DuracionPlanHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD DuracionPlanHistorico INT NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'UnidadDuracionHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD UnidadDuracionHistorico NVARCHAR(20) NULL;
    END;

    -- Backfill defensivo solo si hubiera filas previas con ReferenciaOperacion ya poblada pero sin NombreSocioHistorico
    EXEC sp_executesql N'
        UPDATE p
        SET NombreSocioHistorico = COALESCE(NULLIF(LTRIM(RTRIM(m.nombre)), N''''), N''Socio desconocido'')
        FROM dbo.Pagos AS p
        LEFT JOIN dbo.Miembros AS m ON p.IdMiembro = m.id
        WHERE p.ReferenciaOperacion IS NOT NULL
          AND (p.NombreSocioHistorico IS NULL OR LEN(LTRIM(RTRIM(p.NombreSocioHistorico))) = 0);
    ';

    -- 2. Clave foránea FK_Pago_Miembro con ON DELETE SET NULL (delete_referential_action = 2)
    --    en lote compilado separado (evita Msg 207) para permitir baja de socios conservando los pagos.
    DECLARE @DeleteActionMiembro TINYINT = NULL;
    SELECT @DeleteActionMiembro = fk.delete_referential_action
    FROM sys.foreign_keys AS fk
    WHERE fk.name = N'FK_Pago_Miembro'
      AND fk.parent_object_id = OBJECT_ID(N'dbo.Pagos');

    IF @DeleteActionMiembro IS NOT NULL AND @DeleteActionMiembro <> 2
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            DROP CONSTRAINT FK_Pago_Miembro;
        ';
        SET @DeleteActionMiembro = NULL;
    END;

    IF @DeleteActionMiembro IS NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            WITH CHECK ADD CONSTRAINT FK_Pago_Miembro
            FOREIGN KEY (IdMiembro)
            REFERENCES dbo.Miembros(id)
            ON DELETE SET NULL;
        ';
    END;

    -- 3. Restricciones CHECK en lotes compilados separados (evita Msg 207)
    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_Pagos_ReferenciaOperacion_NoVacia'
          AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            WITH CHECK ADD CONSTRAINT CK_Pagos_ReferenciaOperacion_NoVacia
            CHECK (ReferenciaOperacion IS NULL OR LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0);
        ';
    END;

    -- Asegurar que CK_Pagos_OperacionCompleta exija NombreSocioHistorico y snapshot de plan,
    -- permitiendo IdMiembro NULL cuando un socio sea dado de baja (ON DELETE SET NULL).
    DECLARE @CheckDef NVARCHAR(MAX) = NULL;
    SELECT @CheckDef = cc.definition
    FROM sys.check_constraints AS cc
    WHERE cc.name = N'CK_Pagos_OperacionCompleta'
      AND cc.parent_object_id = OBJECT_ID(N'dbo.Pagos');

    IF @CheckDef IS NOT NULL
        AND (
            @CheckDef NOT LIKE N'%NombreSocioHistorico%'
            OR @CheckDef LIKE N'%IdMiembro%IS NOT NULL%'
        )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            DROP CONSTRAINT CK_Pagos_OperacionCompleta;
        ';
        SET @CheckDef = NULL;
    END;

    IF @CheckDef IS NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            WITH CHECK ADD CONSTRAINT CK_Pagos_OperacionCompleta
            CHECK (
                ReferenciaOperacion IS NULL
                OR (
                    LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0
                    AND NombreSocioHistorico IS NOT NULL
                    AND LEN(LTRIM(RTRIM(NombreSocioHistorico))) > 0
                    AND NombrePlanHistorico IS NOT NULL
                    AND LEN(LTRIM(RTRIM(NombrePlanHistorico))) > 0
                    AND PrecioPlanHistorico IS NOT NULL
                    AND DuracionPlanHistorico IS NOT NULL
                    AND DuracionPlanHistorico > 0
                    AND UnidadDuracionHistorico IS NOT NULL
                    AND LEN(LTRIM(RTRIM(UnidadDuracionHistorico))) > 0
                )
            );
        ';
    END;

    -- 4. Índice UNIQUE filtrado sobre ReferenciaOperacion en lote compilado separado (evita Msg 1911/207)
    --    Permite múltiples pagos históricos con ReferenciaOperacion IS NULL y garantiza unicidad de cada operación nueva.
    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'UX_Pagos_ReferenciaOperacion'
          AND object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE UNIQUE NONCLUSTERED INDEX UX_Pagos_ReferenciaOperacion
                ON dbo.Pagos (ReferenciaOperacion)
                WHERE ReferenciaOperacion IS NOT NULL;
        ';
    END;

    -- 5. Índice por socio y fecha para consultas de historial de cobros por socio
    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_Pagos_IdMiembro_Fecha'
          AND object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE NONCLUSTERED INDEX IX_Pagos_IdMiembro_Fecha
                ON dbo.Pagos (IdMiembro, Fecha DESC, id DESC);
        ';
    END;

    -- 6. Verificar conservación exacta de conteos y totales antes de confirmar
    DECLARE @MembresiasDespues BIGINT;
    DECLARE @MiembrosDespues BIGINT;
    DECLARE @PagosDespues BIGINT;
    DECLARE @TotalPagosDespues DECIMAL(18,2);

    SELECT @MembresiasDespues = COUNT_BIG(*) FROM dbo.Membresias;
    SELECT @MiembrosDespues = COUNT_BIG(*) FROM dbo.Miembros;
    SELECT @PagosDespues = COUNT_BIG(*), @TotalPagosDespues = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;

    IF @MembresiasAntes <> @MembresiasDespues
        OR @MiembrosAntes <> @MiembrosDespues
        OR @PagosAntes <> @PagosDespues
        OR @TotalPagosAntes <> @TotalPagosDespues
    BEGIN
        THROW 50030, N'ERROR: Inconsistencia detectada en conteos o totales tras la migración 003. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 003 aplicada correctamente en [' + @DbName + N'].';
    PRINT N'     Membresias=' + CAST(@MembresiasDespues AS NVARCHAR(20))
        + N', Miembros=' + CAST(@MiembrosDespues AS NVARCHAR(20))
        + N', Pagos=' + CAST(@PagosDespues AS NVARCHAR(20))
        + N', TotalPagos=' + CAST(@TotalPagosDespues AS NVARCHAR(30));
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
