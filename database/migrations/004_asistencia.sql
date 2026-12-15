/*
================================================================================
 Gym System - Migración 004: Registro de asistencia separado de Visitas
 Archivo: database/migrations/004_asistencia.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001, 002 y 003):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/004_asistencia.sql

 PROPÓSITO:
 - Crea dbo.Asistencias: una fila por entrada admitida, con FechaHora (local del gimnasio)
   y FechaUtc, FechaRegistroUtc (cuándo se grabó), IdMiembro, Origen (HUELLA / MANUAL /
   CONTINGENCIA) y operador y motivo obligatorios en MANUAL y CONTINGENCIA. Separada de dbo.Visitas (pases de día con precio).
 - FK_Asistencias_Miembro ON DELETE SET NULL + NombreSocioHistorico: la baja de un socio
   conserva su historial de asistencia.
 - Índice IX_Asistencias_IdMiembro_FechaUtc para la verificación de la ventana anti-duplicado
   (la garantiza la transacción de Asistencia_conexion con UPDLOCK/HOLDLOCK).
 - Si existe el rol rl_GymAppRuntime, concede SELECT/INSERT y deniega UPDATE/DELETE
   (también lo hace scripts/Configure-SqlLeastPrivilege.sql al re-ejecutarse).
 - Idempotente (se puede ejecutar varias veces) y atómica (XACT_ABORT + transacción).
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene dbo.Miembros, dbo.Operadores y dbo.AuditoriaOperaciones. Aplica antes las migraciones 001, 002 y 003.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @MiembrosAntes BIGINT;
SELECT @MiembrosAntes = COUNT_BIG(*) FROM dbo.Miembros;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Tabla dbo.Asistencias (lote compilado separado para no depender de su existencia al compilar)
    IF OBJECT_ID(N'dbo.Asistencias', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.Asistencias
            (
                id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
                IdMiembro BIGINT NULL,
                FechaHora DATETIME2(3) NOT NULL
                    CONSTRAINT DF_Asistencias_FechaHora DEFAULT (SYSDATETIME()),
                FechaUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_Asistencias_FechaUtc DEFAULT (SYSUTCDATETIME()),
                Origen NVARCHAR(20) NOT NULL,
                OperadorId BIGINT NULL,
                OperadorUsuario NVARCHAR(50) NULL,
                Motivo NVARCHAR(300) NULL,
                NombreSocioHistorico NVARCHAR(100) NOT NULL,
                FechaRegistroUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_Asistencias_FechaRegistroUtc DEFAULT (SYSUTCDATETIME()),
                CONSTRAINT CK_Asistencias_Origen
                    CHECK (Origen IN (N''HUELLA'', N''MANUAL'', N''CONTINGENCIA'')),
                CONSTRAINT CK_Asistencias_ManualConOperador
                    CHECK (
                        Origen = N''HUELLA''
                        OR (
                            OperadorId IS NOT NULL
                            AND OperadorUsuario IS NOT NULL
                            AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
                            AND Motivo IS NOT NULL
                            AND LEN(LTRIM(RTRIM(Motivo))) >= 5
                        )
                    ),
                CONSTRAINT CK_Asistencias_Nombre_NoVacio
                    CHECK (LEN(LTRIM(RTRIM(NombreSocioHistorico))) > 0),
                CONSTRAINT FK_Asistencias_Miembro
                    FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id) ON DELETE SET NULL,
                CONSTRAINT FK_Asistencias_Operador
                    FOREIGN KEY (OperadorId) REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END;

    -- 1b. Bases con una versión previa de la tabla: columna FechaRegistroUtc y CHECKs con origen CONTINGENCIA
    IF COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias
            ADD FechaRegistroUtc DATETIME2(3) NOT NULL
                CONSTRAINT DF_Asistencias_FechaRegistroUtc DEFAULT (SYSUTCDATETIME());
        ';
    END;

    -- Origen debe admitir 'CONTINGENCIA' (12 caracteres): ampliar a NVARCHAR(20) quitando antes los CHECK que dependen de la columna.
    IF COL_LENGTH(N'dbo.Asistencias', N'Origen') IS NOT NULL AND COL_LENGTH(N'dbo.Asistencias', N'Origen') < 40
    BEGIN
        IF OBJECT_ID(N'dbo.CK_Asistencias_Origen', N'C') IS NOT NULL
            EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_Origen;';
        IF OBJECT_ID(N'dbo.CK_Asistencias_ManualConOperador', N'C') IS NOT NULL
            EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_ManualConOperador;';
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias ALTER COLUMN Origen NVARCHAR(20) NOT NULL;';
    END;

    IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_Origen' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias') AND definition NOT LIKE N'%CONTINGENCIA%')
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_Origen;';
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_Origen' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias'))
        AND COL_LENGTH(N'dbo.Asistencias', N'Origen') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias WITH CHECK ADD CONSTRAINT CK_Asistencias_Origen
                CHECK (Origen IN (N''HUELLA'', N''MANUAL'', N''CONTINGENCIA''));
        ';
    END;

    IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_ManualConOperador' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias') AND definition NOT LIKE N'%HUELLA%')
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_ManualConOperador;';
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_ManualConOperador' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias'))
        AND COL_LENGTH(N'dbo.Asistencias', N'Motivo') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias WITH CHECK ADD CONSTRAINT CK_Asistencias_ManualConOperador
                CHECK (
                    Origen = N''HUELLA''
                    OR (
                        OperadorId IS NOT NULL
                        AND OperadorUsuario IS NOT NULL
                        AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
                        AND Motivo IS NOT NULL
                        AND LEN(LTRIM(RTRIM(Motivo))) >= 5
                    )
                );
        ';
    END;

    -- 2. Asegurar FK_Asistencias_Miembro con ON DELETE SET NULL (delete_referential_action = 2)
    DECLARE @DeleteAction TINYINT = NULL;
    SELECT @DeleteAction = fk.delete_referential_action
    FROM sys.foreign_keys AS fk
    WHERE fk.name = N'FK_Asistencias_Miembro'
      AND fk.parent_object_id = OBJECT_ID(N'dbo.Asistencias');

    IF @DeleteAction IS NOT NULL AND @DeleteAction <> 2
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT FK_Asistencias_Miembro;';
        SET @DeleteAction = NULL;
    END;

    IF @DeleteAction IS NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias
            WITH CHECK ADD CONSTRAINT FK_Asistencias_Miembro
            FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id) ON DELETE SET NULL;
        ';
    END;

    -- 3. Índices
    IF NOT EXISTS (
        SELECT 1 FROM sys.indexes
        WHERE name = N'IX_Asistencias_IdMiembro_FechaUtc'
          AND object_id = OBJECT_ID(N'dbo.Asistencias')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE INDEX IX_Asistencias_IdMiembro_FechaUtc
                ON dbo.Asistencias (IdMiembro, FechaUtc DESC, id DESC);
        ';
    END;

    IF NOT EXISTS (
        SELECT 1 FROM sys.indexes
        WHERE name = N'IX_Asistencias_FechaHora'
          AND object_id = OBJECT_ID(N'dbo.Asistencias')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE INDEX IX_Asistencias_FechaHora
                ON dbo.Asistencias (FechaHora DESC, id DESC);
        ';
    END;

    -- 4. Permisos del rol de mínimos privilegios, si ya fue configurado (append-only)
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT, INSERT ON dbo.Asistencias TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.Asistencias TO [rl_GymAppRuntime];
        ';
    END;

    -- 5. Verificar que no se alteraron datos existentes
    DECLARE @MiembrosDespues BIGINT;
    SELECT @MiembrosDespues = COUNT_BIG(*) FROM dbo.Miembros;

    IF @MiembrosAntes <> @MiembrosDespues
    BEGIN
        THROW 50040, N'ERROR: Inconsistencia detectada en conteos tras la migración 004. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 004 aplicada correctamente en [' + @DbName + N'] (dbo.Asistencias lista).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
