/*
================================================================================
 Gym System - Migración 002: Operadores, permisos, excepciones de acceso y auditoría
 Archivo: database/migrations/002_operadores_auditoria.sql
 Motor: Microsoft SQL Server 2019+ / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/002_operadores_auditoria.sql

 PROPÓSITO:
 - Crea dbo.Operadores para autenticación propia con hash PBKDF2-HMAC-SHA256 y sal
   (nunca contraseñas en texto plano ni cuentas admin por defecto en el repositorio).
 - Crea dbo.AuditoriaOperaciones para registrar quién, cuándo y qué operación se
   ejecutó en cobros, cambios de plan, excepciones de acceso y administración de
   cuentas, sin huellas biométricas ni secretos, con retención trimestral mediante
   archivado/revisión explícito (SIN borrado automático).
 - Crea dbo.ExcepcionesAcceso para registrar decisiones manuales de acceso con
   motivo obligatorio atribuido al operador autenticado.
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

    -- 1. Tabla dbo.Operadores (cuentas con rol admin o recepcion; hash+sal PBKDF2)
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
                CONSTRAINT DF_Operadores_ClaveIteraciones DEFAULT (100000),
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
            CONSTRAINT CK_Operadores_ClaveIteraciones CHECK (claveIteraciones >= 100000),
            CONSTRAINT FK_Operadores_CreadoPor
                FOREIGN KEY (creadoPorOperadorId)
                REFERENCES dbo.Operadores(id)
                ON DELETE NO ACTION
        );
    END;

    -- 2. Tabla dbo.AuditoriaOperaciones (retención trimestral sin borrado automático)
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
            archivadoUtc DATETIME2(0) NULL,
            archivadoPorOperadorId BIGINT NULL,

            CONSTRAINT CK_AuditoriaOperaciones_Rol
                CHECK (operadorRol IN (N'admin', N'recepcion', N'sistema')),
            CONSTRAINT CK_AuditoriaOperaciones_Resultado
                CHECK (resultado IN (N'EXITOSO', N'DENEGADO', N'ERROR')),
            CONSTRAINT CK_AuditoriaOperaciones_Trimestre
                CHECK (trimestre LIKE '[0-9][0-9][0-9][0-9]-Q[1-4]'),
            CONSTRAINT CK_AuditoriaOperaciones_ArchivadoCoherente
                CHECK (archivadoUtc IS NULL OR archivadoPorOperadorId IS NOT NULL),
            CONSTRAINT FK_AuditoriaOperaciones_Operador
                FOREIGN KEY (operadorId)
                REFERENCES dbo.Operadores(id)
                ON DELETE NO ACTION,
            CONSTRAINT FK_AuditoriaOperaciones_ArchivadoPor
                FOREIGN KEY (archivadoPorOperadorId)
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
        WHERE name = N'IX_AuditoriaOperaciones_Trimestre_Archivado'
          AND object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones')
    )
    BEGIN
        CREATE INDEX IX_AuditoriaOperaciones_Trimestre_Archivado
            ON dbo.AuditoriaOperaciones (trimestre, archivadoUtc, categoria);
    END;

    -- 3. Tabla dbo.ExcepcionesAcceso (excepciones de acceso con motivo obligatorio)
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
                ON DELETE NO ACTION,
            CONSTRAINT FK_ExcepcionesAcceso_Operador
                FOREIGN KEY (operadorId)
                REFERENCES dbo.Operadores(id)
                ON DELETE NO ACTION
        );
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

    -- 4. Verificar conservación intacta de tablas existentes antes de confirmar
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
