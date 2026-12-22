/*
================================================================================
 Gym System - Migración 005: Medio de pago y comprobante interno en dbo.Pagos
 Archivo: database/migrations/005_comprobantes.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/005_comprobantes.sql

 PROPÓSITO:
 - Agrega MedioPago, OperadorId (FK ON DELETE NO ACTION), OperadorUsuario,
   OperadorNombreHistorico, VigenciaInicioHistorico y VigenciaFinHistorico.
 - Exige en servidor mediante CK_Pagos_Comprobante_Obligatorio que TODO pago nuevo
   (id > @MaxIdLegado005 en bases migradas; todos en instalación nueva) tenga
   MedioPago, OperadorId y OperadorUsuario no vacíos; únicamente quedan exentas
   las filas anteriores a la migración (id <= corte histórico, imposible de
   falsificar por rl_GymAppRuntime al ser id IDENTITY y existir DENY UPDATE).
 - Agrega FolioComprobante como columna calculada persistida derivada del id
   (formato COMP-000001) ÚNICAMENTE para pagos con MedioPago no vacío (NULL en
   pagos legados sin medio de pago), con índice UNIQUE filtrado
   UX_Pagos_FolioComprobante WHERE MedioPago IS NOT NULL.
 - Crea dbo.ReferenciasCobroAnuladas (append-only): anulación definitiva y auditada de la
   referencia de un cobro pendiente; ningún pago puede registrarse con una referencia anulada.
 - Usa lotes compilados separados (sp_executesql) tras agregar columnas para
   evitar Msg 207 / Msg 1911 dentro de una transacción atómica e idempotente.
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
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las tablas requeridas (dbo.Membresias, dbo.Miembros, dbo.Pagos, dbo.Operadores). Aplica primero las migraciones 001 a 003.', 16, 1, @DbName);
    RETURN;
END;

IF COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NULL
    OR COL_LENGTH(N'dbo.Pagos', N'NombreSocioHistorico') IS NULL
BEGIN
    RAISERROR(N'ERROR: La tabla dbo.Pagos en [%s] no contiene las columnas de la migración 003. Aplica primero database/migrations/003_cobro_idempotente.sql.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @PagosAntes BIGINT;
DECLARE @TotalPagosAntes DECIMAL(18,2);

SELECT @PagosAntes = COUNT_BIG(*), @TotalPagosAntes = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Columnas nuevas para medio de pago, operador, vigencia histórica y folio único solo con medio de pago
    IF COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD MedioPago NVARCHAR(40) NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'OperadorId') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD OperadorId BIGINT NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'OperadorUsuario') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD OperadorUsuario NVARCHAR(50) NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'OperadorNombreHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD OperadorNombreHistorico NVARCHAR(120) NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'VigenciaInicioHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD VigenciaInicioHistorico DATETIME NULL;
    END;

    IF COL_LENGTH(N'dbo.Pagos', N'VigenciaFinHistorico') IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        ADD VigenciaFinHistorico DATETIME NULL;
    END;

    -- Si existía una versión preliminar de FolioComprobante que asignaba folio sin MedioPago, recrearla
    DECLARE @FolioDef NVARCHAR(MAX) = NULL;
    SELECT @FolioDef = cc.definition
    FROM sys.computed_columns AS cc
    WHERE cc.object_id = OBJECT_ID(N'dbo.Pagos')
      AND cc.name = N'FolioComprobante';

    IF @FolioDef IS NOT NULL AND @FolioDef NOT LIKE N'%MedioPago%'
    BEGIN
        IF EXISTS (
            SELECT 1
            FROM sys.indexes
            WHERE name = N'UX_Pagos_FolioComprobante'
              AND object_id = OBJECT_ID(N'dbo.Pagos')
        )
        BEGIN
            EXEC sp_executesql N'DROP INDEX UX_Pagos_FolioComprobante ON dbo.Pagos;';
        END;

        EXEC sp_executesql N'ALTER TABLE dbo.Pagos DROP COLUMN FolioComprobante;';
        SET @FolioDef = NULL;
    END;

    IF @FolioDef IS NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            ADD FolioComprobante AS (
                CASE
                    WHEN MedioPago IS NOT NULL AND LEN(LTRIM(RTRIM(MedioPago))) > 0
                    THEN CONVERT(
                        NVARCHAR(32),
                        N''COMP-'' + CASE
                            WHEN id < 1000000 THEN RIGHT(N''000000'' + CAST(id AS NVARCHAR(20)), 6)
                            ELSE CAST(id AS NVARCHAR(20))
                        END
                    )
                    ELSE NULL
                END
            ) PERSISTED;
        ';
    END;

    -- 2. Clave foránea FK_Pago_Operador (ON DELETE NO ACTION) en lote compilado separado
    IF NOT EXISTS (
        SELECT 1
        FROM sys.foreign_keys
        WHERE name = N'FK_Pago_Operador'
          AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            WITH CHECK ADD CONSTRAINT FK_Pago_Operador
            FOREIGN KEY (OperadorId)
            REFERENCES dbo.Operadores(id)
            ON DELETE NO ACTION;
        ';
    END;

    -- 3. Restricciones CHECK en lotes compilados separados (evita Msg 207)
    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_Pagos_MedioPago_NoVacio'
          AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            WITH CHECK ADD CONSTRAINT CK_Pagos_MedioPago_NoVacio
            CHECK (MedioPago IS NULL OR LEN(LTRIM(RTRIM(MedioPago))) > 0);
        ';
    END;

    -- Retirar restricción preliminar CK_Pagos_Comprobante_Coherente si existiera
    IF EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_Pagos_Comprobante_Coherente'
          AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Pagos DROP CONSTRAINT CK_Pagos_Comprobante_Coherente;';
    END;

    -- Exigir MedioPago, OperadorId y OperadorUsuario en TODO pago nuevo posterior a la migración 005.
    -- Solo las filas históricas previas sin medio/operador (id <= @MaxIdLegado005) quedan exentas.
    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_Pagos_Comprobante_Obligatorio'
          AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        DECLARE @MaxIdLegado005 BIGINT = 0;
        EXEC sp_executesql
            N'SELECT @MaxOut = ISNULL(MAX(id), 0) FROM dbo.Pagos WHERE MedioPago IS NULL OR OperadorId IS NULL OR OperadorUsuario IS NULL;',
            N'@MaxOut BIGINT OUTPUT',
            @MaxOut = @MaxIdLegado005 OUTPUT;

        DECLARE @SqlCheckObligatorio NVARCHAR(MAX);
        IF @MaxIdLegado005 > 0
        BEGIN
            SET @SqlCheckObligatorio = N'
                ALTER TABLE dbo.Pagos
                WITH CHECK ADD CONSTRAINT CK_Pagos_Comprobante_Obligatorio
                CHECK (
                    id <= ' + CAST(@MaxIdLegado005 AS NVARCHAR(20)) + N'
                    OR (
                        MedioPago IS NOT NULL
                        AND LEN(LTRIM(RTRIM(MedioPago))) > 0
                        AND OperadorId IS NOT NULL
                        AND OperadorUsuario IS NOT NULL
                        AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
                    )
                );';
        END
        ELSE
        BEGIN
            SET @SqlCheckObligatorio = N'
                ALTER TABLE dbo.Pagos
                WITH CHECK ADD CONSTRAINT CK_Pagos_Comprobante_Obligatorio
                CHECK (
                    MedioPago IS NOT NULL
                    AND LEN(LTRIM(RTRIM(MedioPago))) > 0
                    AND OperadorId IS NOT NULL
                    AND OperadorUsuario IS NOT NULL
                    AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
                );';
        END;

        EXEC sp_executesql @SqlCheckObligatorio;
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_Pagos_VigenciaHistorica_Coherente'
          AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos
            WITH CHECK ADD CONSTRAINT CK_Pagos_VigenciaHistorica_Coherente
            CHECK (
                VigenciaInicioHistorico IS NULL
                OR VigenciaFinHistorico IS NULL
                OR VigenciaFinHistorico >= VigenciaInicioHistorico
            );
        ';
    END;

    -- 4. Índice UNIQUE filtrado sobre FolioComprobante (solo pagos con folio / medio de pago)
    DECLARE @HasFilteredFolioIdx BIT = 0;
    SELECT @HasFilteredFolioIdx = CASE WHEN is_unique = 1 AND has_filter = 1 THEN 1 ELSE 0 END
    FROM sys.indexes
    WHERE name = N'UX_Pagos_FolioComprobante'
      AND object_id = OBJECT_ID(N'dbo.Pagos');

    IF EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'UX_Pagos_FolioComprobante'
          AND object_id = OBJECT_ID(N'dbo.Pagos')
    ) AND @HasFilteredFolioIdx = 0
    BEGIN
        EXEC sp_executesql N'DROP INDEX UX_Pagos_FolioComprobante ON dbo.Pagos;';
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'UX_Pagos_FolioComprobante'
          AND object_id = OBJECT_ID(N'dbo.Pagos')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE UNIQUE NONCLUSTERED INDEX UX_Pagos_FolioComprobante
                ON dbo.Pagos (FolioComprobante)
                WHERE MedioPago IS NOT NULL;
        ';
    END;

    -- 4b. Registro append-only de referencias de cobro anuladas: cancelación definitiva de un cobro
    --     pendiente sin resolver. RegistrarPago rechaza cualquier referencia presente aquí.
    IF OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.ReferenciasCobroAnuladas
            (
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_ReferenciasCobroAnuladas PRIMARY KEY,
    ReferenciaOperacion NVARCHAR(64) NOT NULL,
    IdMiembro BIGINT NULL,
    Motivo NVARCHAR(250) NOT NULL,
    OperadorId BIGINT NOT NULL,
    OperadorUsuario NVARCHAR(50) NOT NULL,
    FechaAnulacionUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_ReferenciasCobroAnuladas_FechaUtc DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT UX_ReferenciasCobroAnuladas_Referencia UNIQUE (ReferenciaOperacion),
    CONSTRAINT CK_ReferenciasCobroAnuladas_Referencia CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),
    CONSTRAINT CK_ReferenciasCobroAnuladas_Motivo CHECK (LEN(LTRIM(RTRIM(Motivo))) >= 3),
    CONSTRAINT CK_ReferenciasCobroAnuladas_Operador CHECK (LEN(LTRIM(RTRIM(OperadorUsuario))) > 0),
    CONSTRAINT FK_ReferenciaAnulada_Operador FOREIGN KEY (OperadorId)
        REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END;

    -- 5. Si el rol de mínimos privilegios ya existe, reafirmar permisos append-only en dbo.Pagos
    --    y en dbo.ReferenciasCobroAnuladas (sin debilitar DENY INSERT cuando la migración 007 ya está aplicada)
    IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT, INSERT ON dbo.Pagos TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.Pagos TO [rl_GymAppRuntime];
        ';
        IF OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
        BEGIN
            EXEC sp_executesql N'
                GRANT SELECT, INSERT ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
                DENY UPDATE, DELETE ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            ';
        END
        ELSE
        BEGIN
            EXEC sp_executesql N'
                GRANT SELECT ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
                REVOKE INSERT ON dbo.ReferenciasCobroAnuladas FROM [rl_GymAppRuntime];
                DENY INSERT, UPDATE, DELETE ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            ';
        END;
    END;

    -- 6. Verificar conservación exacta de conteos y totales antes de confirmar
    DECLARE @PagosDespues BIGINT;
    DECLARE @TotalPagosDespues DECIMAL(18,2);

    SELECT @PagosDespues = COUNT_BIG(*), @TotalPagosDespues = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;

    IF @PagosAntes <> @PagosDespues
        OR @TotalPagosAntes <> @TotalPagosDespues
    BEGIN
        THROW 50050, N'ERROR: Inconsistencia detectada en conteos o totales tras la migración 005. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 005 (comprobantes internos y medio de pago) aplicada correctamente en [' + @DbName + N'].';
    PRINT N'     Pagos=' + CAST(@PagosDespues AS NVARCHAR(20))
        + N', TotalPagos=' + CAST(@TotalPagosDespues AS NVARCHAR(30));
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
