/*
================================================================================
 Gym System - Migración 002: Operadores, permisos, excepciones de acceso y auditoría
 Archivo: database/migrations/002_operadores_auditoria.sql
 Motor: Microsoft SQL Server 2019+ / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/002_operadores_auditoria.sql

 PROPÓSITO:
 - Crea dbo.Operadores para autenticación propia con hash PBKDF2-HMAC-SHA256 y sal
   (600,000 iteraciones según OWASP; nunca contraseñas en texto plano ni cuentas
   admin por defecto en el repositorio).
 - Crea dbo.AuditoriaOperaciones (estrictamente append-only: solo INSERT/SELECT,
   sin UPDATE ni DELETE en runtime) y dbo.AuditoriaArchivoTrimestral (append-only)
   para retención trimestral mediante revisión/archivado sin borrado automático.
 - Crea dbo.ExcepcionesAcceso con FK_ExcepcionesAcceso_Miembro ON DELETE SET NULL
   para permitir eliminar socios sin romper la integridad referencial ni perder
   el historial de excepciones registradas.
 - Operación idempotente y completamente transaccional: ante cualquier fallo
   intermedio se revierte toda la migración sin cambios parciales.
================================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Membresias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Visitas', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las tablas base requeridas (dbo.Membresias, dbo.Miembros, dbo.Pagos, dbo.Visitas).', 16, 1, @DbName);
    RETURN;
END;

DECLARE @MembresiasAntes BIGINT;
DECLARE @MiembrosAntes BIGINT;
DECLARE @PagosAntes BIGINT;
DECLARE @VisitasAntes BIGINT;

SELECT @MembresiasAntes = COUNT_BIG(*) FROM dbo.Membresias;
SELECT @MiembrosAntes = COUNT_BIG(*) FROM dbo.Miembros;
SELECT @PagosAntes = COUNT_BIG(*) FROM dbo.Pagos;
SELECT @VisitasAntes = COUNT_BIG(*) FROM dbo.Visitas;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Tabla dbo.Operadores (cuentas con rol admin o recepcion; hash+sal PBKDF2 600,000 iteraciones)
    IF OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.Operadores
        (
            id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
            usuario NVARCHAR(50) NOT NULL,
            nombreCompleto NVARCHAR(120) NOT NULL,
            rol NVARCHAR(20) NOT NULL,
            claveHash NVARCHAR(256) NOT NULL,
            claveSal NVARCHAR(128) NOT NULL,
            claveIteraciones INT NOT NULL
                CONSTRAINT DF_Operadores_ClaveIteraciones DEFAULT (600000),
            claveAlgoritmo NVARCHAR(40) NOT NULL
                CONSTRAINT DF_Operadores_ClaveAlgoritmo DEFAULT (N'PBKDF2-SHA256'),
            activo BIT NOT NULL
                CONSTRAINT DF_Operadores_Activo DEFAULT (1),
            requiereCambioClave BIT NOT NULL
                CONSTRAINT DF_Operadores_RequiereCambioClave DEFAULT (0),
            fechaCreacionUtc DATETIME2(0) NOT NULL
                CONSTRAINT DF_Operadores_FechaCreacionUtc DEFAULT (SYSUTCDATETIME()),
            fechaActualizacionUtc DATETIME2(0) NULL,
            ultimoAccesoUtc DATETIME2(0) NULL,
            creadoPorOperadorId BIGINT NULL,

            CONSTRAINT UQ_Operadores_Usuario UNIQUE (usuario),
            CONSTRAINT CK_Operadores_Usuario_NoVacio CHECK (LEN(LTRIM(RTRIM(usuario))) >= 3),
            CONSTRAINT CK_Operadores_Nombre_NoVacio CHECK (LEN(LTRIM(RTRIM(nombreCompleto))) >= 2),
            CONSTRAINT CK_Operadores_Rol CHECK (rol IN (N'admin', N'recepcion')),
            CONSTRAINT CK_Operadores_ClaveIteraciones CHECK (claveIteraciones >= 600000),
            CONSTRAINT FK_Operadores_CreadoPor
                FOREIGN KEY (creadoPorOperadorId)
                REFERENCES dbo.Operadores(id)
                ON DELETE NO ACTION
        );
    END;

    -- 2. Tabla dbo.AuditoriaOperaciones (append-only: sin UPDATE ni DELETE en runtime)
    IF OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.AuditoriaOperaciones
        (
            id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
            fechaUtc DATETIME2(0) NOT NULL
                CONSTRAINT DF_AuditoriaOperaciones_FechaUtc DEFAULT (SYSUTCDATETIME()),
            operadorId BIGINT NULL,
            operadorUsuario NVARCHAR(50) NOT NULL,
            operadorRol NVARCHAR(20) NOT NULL,
            categoria NVARCHAR(30) NOT NULL,
            operacion NVARCHAR(60) NOT NULL,
            entidad NVARCHAR(40) NULL,
            entidadId BIGINT NULL,
            motivo NVARCHAR(300) NULL,
            detalle NVARCHAR(500) NULL,
            resultado NVARCHAR(20) NOT NULL
                CONSTRAINT DF_AuditoriaOperaciones_Resultado DEFAULT (N'EXITOSO'),
            trimestre CHAR(7) NOT NULL,

            CONSTRAINT CK_AuditoriaOperaciones_Rol
                CHECK (operadorRol IN (N'admin', N'recepcion', N'sistema')),
            CONSTRAINT CK_AuditoriaOperaciones_Resultado
                CHECK (resultado IN (N'EXITOSO', N'DENEGADO', N'ERROR')),
            CONSTRAINT CK_AuditoriaOperaciones_Trimestre
                CHECK (trimestre LIKE '[0-9][0-9][0-9][0-9]-Q[1-4]'),
            CONSTRAINT FK_AuditoriaOperaciones_Operador
                FOREIGN KEY (operadorId)
                REFERENCES dbo.Operadores(id)
                ON DELETE NO ACTION
        );
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_AuditoriaOperaciones_FechaUtc'
          AND object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones')
    )
    BEGIN
        CREATE INDEX IX_AuditoriaOperaciones_FechaUtc
            ON dbo.AuditoriaOperaciones (fechaUtc DESC, id DESC);
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_AuditoriaOperaciones_Trimestre_Categoria'
          AND object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones')
    )
    BEGIN
        CREATE INDEX IX_AuditoriaOperaciones_Trimestre_Categoria
            ON dbo.AuditoriaOperaciones (trimestre, categoria, fechaUtc DESC);
    END;

    -- 3. Tabla dbo.AuditoriaArchivoTrimestral (append-only: registra cortes de revisión/archivado trimestral por hastaAuditoriaId sin UPDATE/DELETE)
    IF OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.AuditoriaArchivoTrimestral
        (
            id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
            trimestre CHAR(7) NOT NULL,
            archivadoUtc DATETIME2(0) NOT NULL
                CONSTRAINT DF_AuditoriaArchivoTrimestral_ArchivadoUtc DEFAULT (SYSUTCDATETIME()),
            archivadoPorOperadorId BIGINT NOT NULL,
            hastaAuditoriaId BIGINT NOT NULL,
            totalEventosAlArchivar BIGINT NOT NULL,
            observacion NVARCHAR(300) NULL,

            CONSTRAINT CK_AuditoriaArchivoTrimestral_Trimestre
                CHECK (trimestre LIKE '[0-9][0-9][0-9][0-9]-Q[1-4]'),
            CONSTRAINT CK_AuditoriaArchivoTrimestral_HastaIdNoNegativo
                CHECK (hastaAuditoriaId >= 0),
            CONSTRAINT CK_AuditoriaArchivoTrimestral_TotalNoNegativo
                CHECK (totalEventosAlArchivar >= 0),
            CONSTRAINT FK_AuditoriaArchivoTrimestral_Operador
                FOREIGN KEY (archivadoPorOperadorId)
                REFERENCES dbo.Operadores(id)
                ON DELETE NO ACTION
        );
    END
    ELSE
    BEGIN
        IF COL_LENGTH(N'dbo.AuditoriaArchivoTrimestral', N'hastaAuditoriaId') IS NULL
        BEGIN
            -- Agregar inicialmente como NULL para rellenar revisiones previas con el máximo id
            -- de auditoría con fechaUtc <= archivadoUtc (sin desmarcar revisiones previas con 0).
            ALTER TABLE dbo.AuditoriaArchivoTrimestral
            ADD hastaAuditoriaId BIGINT NULL;

            EXEC sp_executesql N'
                UPDATE a
                SET hastaAuditoriaId = ISNULL(
                    (
                        SELECT MAX(o.id)
                        FROM dbo.AuditoriaOperaciones AS o
                        WHERE o.trimestre = a.trimestre
                          AND o.fechaUtc <= a.archivadoUtc
                          AND o.operacion <> N''AUDITORIA_ARCHIVAR_TRIMESTRE''
                    ),
                    0
                )
                FROM dbo.AuditoriaArchivoTrimestral AS a
                WHERE a.hastaAuditoriaId IS NULL;
            ';

            EXEC sp_executesql N'
                ALTER TABLE dbo.AuditoriaArchivoTrimestral
                ALTER COLUMN hastaAuditoriaId BIGINT NOT NULL;
            ';
        END;

        IF NOT EXISTS (
            SELECT 1
            FROM sys.check_constraints
            WHERE name = N'CK_AuditoriaArchivoTrimestral_HastaIdNoNegativo'
              AND parent_object_id = OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral')
        )
        BEGIN
            -- SQL dinámico para evitar Msg 207 al compilar el CHECK en el mismo lote donde se agregó la columna.
            EXEC sp_executesql N'
                ALTER TABLE dbo.AuditoriaArchivoTrimestral
                WITH CHECK ADD CONSTRAINT CK_AuditoriaArchivoTrimestral_HastaIdNoNegativo
                CHECK (hastaAuditoriaId >= 0);
            ';
        END;

        IF EXISTS (
            SELECT 1
            FROM sys.key_constraints
            WHERE name = N'UQ_AuditoriaArchivoTrimestral_Trimestre'
              AND parent_object_id = OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral')
        )
        BEGIN
            ALTER TABLE dbo.AuditoriaArchivoTrimestral
            DROP CONSTRAINT UQ_AuditoriaArchivoTrimestral_Trimestre;
        END;
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_AuditoriaArchivoTrimestral_Trimestre_HastaId'
          AND object_id = OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral')
    )
    BEGIN
        -- SQL dinámico para evitar Msg 1911/207 si la columna hastaAuditoriaId se agregó en este mismo lote.
        EXEC sp_executesql N'
            CREATE INDEX IX_AuditoriaArchivoTrimestral_Trimestre_HastaId
                ON dbo.AuditoriaArchivoTrimestral (trimestre, hastaAuditoriaId ASC, id ASC);
        ';
    END;

    -- 4. Tabla dbo.ExcepcionesAcceso (excepciones de acceso con motivo obligatorio y ON DELETE SET NULL en miembroId)
    IF OBJECT_ID(N'dbo.ExcepcionesAcceso', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.ExcepcionesAcceso
        (
            id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
            fechaUtc DATETIME2(0) NOT NULL
                CONSTRAINT DF_ExcepcionesAcceso_FechaUtc DEFAULT (SYSUTCDATETIME()),
            miembroId BIGINT NULL,
            socioReferencia NVARCHAR(100) NULL,
            decision NVARCHAR(20) NOT NULL,
            motivo NVARCHAR(300) NOT NULL,
            operadorId BIGINT NOT NULL,
            operadorUsuario NVARCHAR(50) NOT NULL,

            CONSTRAINT CK_ExcepcionesAcceso_Decision
                CHECK (decision IN (N'PERMITIDO', N'DENEGADO')),
            CONSTRAINT CK_ExcepcionesAcceso_Motivo_NoVacio
                CHECK (LEN(LTRIM(RTRIM(motivo))) >= 5),
            CONSTRAINT FK_ExcepcionesAcceso_Miembro
                FOREIGN KEY (miembroId)
                REFERENCES dbo.Miembros(id)
                ON DELETE SET NULL,
            CONSTRAINT FK_ExcepcionesAcceso_Operador
                FOREIGN KEY (operadorId)
                REFERENCES dbo.Operadores(id)
                ON DELETE NO ACTION
        );
    END
    ELSE
    BEGIN
        -- Idempotencia: asegurar que FK_ExcepcionesAcceso_Miembro use ON DELETE SET NULL (delete_referential_action = 2)
        DECLARE @DeleteActionExcepcion TINYINT = NULL;
        SELECT @DeleteActionExcepcion = fk.delete_referential_action
        FROM sys.foreign_keys AS fk
        WHERE fk.name = N'FK_ExcepcionesAcceso_Miembro'
          AND fk.parent_object_id = OBJECT_ID(N'dbo.ExcepcionesAcceso');

        IF @DeleteActionExcepcion IS NOT NULL AND @DeleteActionExcepcion <> 2
        BEGIN
            ALTER TABLE dbo.ExcepcionesAcceso
            DROP CONSTRAINT FK_ExcepcionesAcceso_Miembro;

            ALTER TABLE dbo.ExcepcionesAcceso
            WITH CHECK ADD CONSTRAINT FK_ExcepcionesAcceso_Miembro
            FOREIGN KEY (miembroId)
            REFERENCES dbo.Miembros(id)
            ON DELETE SET NULL;
        END
        ELSE IF @DeleteActionExcepcion IS NULL
        BEGIN
            ALTER TABLE dbo.ExcepcionesAcceso
            WITH CHECK ADD CONSTRAINT FK_ExcepcionesAcceso_Miembro
            FOREIGN KEY (miembroId)
            REFERENCES dbo.Miembros(id)
            ON DELETE SET NULL;
        END;
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_ExcepcionesAcceso_FechaUtc'
          AND object_id = OBJECT_ID(N'dbo.ExcepcionesAcceso')
    )
    BEGIN
        CREATE INDEX IX_ExcepcionesAcceso_FechaUtc
            ON dbo.ExcepcionesAcceso (fechaUtc DESC, id DESC);
    END;

    -- 5. Verificar conservación intacta de tablas existentes antes de confirmar
    DECLARE @MembresiasDespues BIGINT;
    DECLARE @MiembrosDespues BIGINT;
    DECLARE @PagosDespues BIGINT;
    DECLARE @VisitasDespues BIGINT;

    SELECT @MembresiasDespues = COUNT_BIG(*) FROM dbo.Membresias;
    SELECT @MiembrosDespues = COUNT_BIG(*) FROM dbo.Miembros;
    SELECT @PagosDespues = COUNT_BIG(*) FROM dbo.Pagos;
    SELECT @VisitasDespues = COUNT_BIG(*) FROM dbo.Visitas;

    IF @MembresiasAntes <> @MembresiasDespues
        OR @MiembrosAntes <> @MiembrosDespues
        OR @PagosAntes <> @PagosDespues
        OR @VisitasAntes <> @VisitasDespues
    BEGIN
        THROW 50020, N'ERROR: Inconsistencia detectada en las tablas base tras la migración 002. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 002 aplicada correctamente en [' + @DbName + N'].';
    PRINT N'     Nota: No se crearon cuentas por defecto. Ejecute scripts/Initialize-FirstAdmin.ps1 para dar de alta al primer administrador.';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
