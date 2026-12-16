/*
===========================================================
 Gym System
 Base de Datos: SistemaGimnasio

 Autor: Angel Rodriguez || AetherAngell

 Descripción:
 Script para crear la base de datos del sistema de gimnasio.


 Compatible con:
 - SQL Server Express
 - SQL Server 2019+

===========================================================
*/

USE master;
GO

IF DB_ID('SistemaGimnasio') IS NULL
BEGIN
    CREATE DATABASE SistemaGimnasio;
END
GO

USE SistemaGimnasio;
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/*==========================================================
  TABLA: Membresias
==========================================================*/

CREATE TABLE dbo.Membresias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    duracion INT NOT NULL,

    precio DECIMAL(10,2) NOT NULL,

    unidadDuracion NVARCHAR(20) NOT NULL,

    activa BIT NOT NULL
        CONSTRAINT DF_Membresias_Activa
        DEFAULT (1),

    fechaRetiro DATETIME NULL,

    CONSTRAINT CK_Membresias_Activa_FechaRetiro
        CHECK (activa = 0 OR fechaRetiro IS NULL)
);
GO


/*==========================================================
  TABLA: Miembros
==========================================================*/

CREATE TABLE dbo.Miembros
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    telefono NVARCHAR(20) NULL,

    direccion NVARCHAR(200) NULL,

    edad INT NULL,

    estado NVARCHAR(20) NULL
        CONSTRAINT DF_Miembros_Estado
        DEFAULT('Activo'),

    fechaRegistro DATETIME NOT NULL,

    fechaInicio DATETIME NULL,

    fechaFin DATETIME NULL,

    idMembresia BIGINT NULL,

    huella NVARCHAR(MAX) NULL
);
GO


/*==========================================================
  TABLA: Pagos
==========================================================*/

CREATE TABLE dbo.Pagos
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    IdMembresia BIGINT NOT NULL,

    IdMiembro BIGINT NULL,

    Fecha DATETIME NOT NULL,

    Monto DECIMAL(10,2) NOT NULL,

    ReferenciaOperacion NVARCHAR(64) NULL,

    NombreSocioHistorico NVARCHAR(100) NULL,

    NombrePlanHistorico NVARCHAR(100) NULL,

    PrecioPlanHistorico DECIMAL(10,2) NULL,

    DuracionPlanHistorico INT NULL,

    UnidadDuracionHistorico NVARCHAR(20) NULL,

    MedioPago NVARCHAR(40) NULL,

    OperadorId BIGINT NULL,

    OperadorUsuario NVARCHAR(50) NULL,

    OperadorNombreHistorico NVARCHAR(120) NULL,

    VigenciaInicioHistorico DATETIME NULL,

    VigenciaFinHistorico DATETIME NULL,

    FolioComprobante AS (
        CASE
            WHEN MedioPago IS NOT NULL AND LEN(LTRIM(RTRIM(MedioPago))) > 0
            THEN CONVERT(
                NVARCHAR(32),
                N'COMP-' + CASE
                    WHEN id < 1000000 THEN RIGHT(N'000000' + CAST(id AS NVARCHAR(20)), 6)
                    ELSE CAST(id AS NVARCHAR(20))
                END
            )
            ELSE NULL
        END
    ) PERSISTED,

    CONSTRAINT CK_Pagos_ReferenciaOperacion_NoVacia
        CHECK (ReferenciaOperacion IS NULL OR LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),

    CONSTRAINT CK_Pagos_OperacionCompleta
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
        ),

    CONSTRAINT CK_Pagos_MedioPago_NoVacio
        CHECK (MedioPago IS NULL OR LEN(LTRIM(RTRIM(MedioPago))) > 0),

    CONSTRAINT CK_Pagos_Comprobante_Obligatorio
        CHECK (
            MedioPago IS NOT NULL
            AND LEN(LTRIM(RTRIM(MedioPago))) > 0
            AND OperadorId IS NOT NULL
            AND OperadorUsuario IS NOT NULL
            AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
        ),

    CONSTRAINT CK_Pagos_VigenciaHistorica_Coherente
        CHECK (
            VigenciaInicioHistorico IS NULL
            OR VigenciaFinHistorico IS NULL
            OR VigenciaFinHistorico >= VigenciaInicioHistorico
        )
);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Pagos_ReferenciaOperacion
    ON dbo.Pagos (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Pagos_FolioComprobante
    ON dbo.Pagos (FolioComprobante)
    WHERE MedioPago IS NOT NULL;
GO

CREATE NONCLUSTERED INDEX IX_Pagos_IdMiembro_Fecha
    ON dbo.Pagos (IdMiembro, Fecha DESC, id DESC);
GO


/*==========================================================
  TABLA: Visitas
==========================================================*/

CREATE TABLE dbo.Visitas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    fecha DATETIME NOT NULL,

    precio DECIMAL(10,2) NOT NULL
);
GO


/*==========================================================
  FOREIGN KEYS
==========================================================*/

ALTER TABLE dbo.Miembros
ADD CONSTRAINT FK_Miembro_Membresia
FOREIGN KEY(idMembresia)
REFERENCES dbo.Membresias(id);
GO


ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Membresia
FOREIGN KEY(IdMembresia)
REFERENCES dbo.Membresias(id)
ON DELETE NO ACTION;
GO


ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Miembro
FOREIGN KEY(IdMiembro)
REFERENCES dbo.Miembros(id)
ON DELETE SET NULL;
GO


/*==========================================================
  TABLA: Operadores (cuentas de operador con hash+sal PBKDF2)
==========================================================*/

CREATE TABLE dbo.Operadores
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    usuario NVARCHAR(50) NOT NULL,

    nombreCompleto NVARCHAR(120) NOT NULL,

    rol NVARCHAR(20) NOT NULL,

    claveHash NVARCHAR(256) NOT NULL,

    claveSal NVARCHAR(128) NOT NULL,

    claveIteraciones INT NOT NULL
        CONSTRAINT DF_Operadores_ClaveIteraciones
        DEFAULT (600000),

    claveAlgoritmo NVARCHAR(40) NOT NULL
        CONSTRAINT DF_Operadores_ClaveAlgoritmo
        DEFAULT (N'PBKDF2-SHA256'),

    activo BIT NOT NULL
        CONSTRAINT DF_Operadores_Activo
        DEFAULT (1),

    requiereCambioClave BIT NOT NULL
        CONSTRAINT DF_Operadores_RequiereCambioClave
        DEFAULT (0),

    fechaCreacionUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_Operadores_FechaCreacionUtc
        DEFAULT (SYSUTCDATETIME()),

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
GO

ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Operador
FOREIGN KEY(OperadorId)
REFERENCES dbo.Operadores(id)
ON DELETE NO ACTION;
GO


/*==========================================================
  TABLA: ReferenciasCobroAnuladas (migración 005, append-only)
  - Anulación definitiva y auditada de la referencia de un cobro
    pendiente sin resolver; ningún pago puede usar una referencia anulada.
==========================================================*/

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
    -- Migración 007: toda anulación nueva identifica a su socio (y se vincula a su emisión con FK_ReferenciaAnulada_Emision)
    CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta CHECK (IdMiembro IS NOT NULL AND IdMiembro > 0),
    CONSTRAINT FK_ReferenciaAnulada_Operador FOREIGN KEY (OperadorId)
        REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
);
GO


/*==========================================================
  TABLA: ReferenciasCobroEmitidas (migración 007, append-only)
  - Vincula cada referencia de cobro pendiente a su socio titular
    en el servidor antes del intento de cobro, impidiendo que otro
    socio anule o se apropie de la referencia.
==========================================================*/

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
    CONSTRAINT UX_ReferenciasCobroEmitidas_ReferenciaMiembro UNIQUE (ReferenciaOperacion, IdMiembro),
    CONSTRAINT CK_ReferenciasCobroEmitidas_Referencia CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),
    CONSTRAINT CK_ReferenciasCobroEmitidas_IdMiembro CHECK (IdMiembro > 0),
    CONSTRAINT CK_ReferenciasCobroEmitidas_Operador CHECK (LEN(LTRIM(RTRIM(OperadorUsuario))) > 0),
    CONSTRAINT FK_ReferenciaEmitida_Operador FOREIGN KEY (OperadorId)
        REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
);
GO

CREATE NONCLUSTERED INDEX IX_ReferenciasCobroEmitidas_IdMiembro
    ON dbo.ReferenciasCobroEmitidas (IdMiembro, FechaEmisionUtc DESC, id DESC);
GO

-- Titularidad en servidor (migración 007): una anulación solo puede registrarse para la referencia
-- emitida a ese mismo socio; un INSERT directo que atribuya a B la referencia de A falla con 547.
ALTER TABLE dbo.ReferenciasCobroAnuladas WITH CHECK
    ADD CONSTRAINT FK_ReferenciaAnulada_Emision FOREIGN KEY (ReferenciaOperacion, IdMiembro)
        REFERENCES dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro)
        ON DELETE NO ACTION ON UPDATE NO ACTION;
GO


/*==========================================================
  TABLA: AuditoriaOperaciones (append-only, sin UPDATE/DELETE en runtime)
==========================================================*/

CREATE TABLE dbo.AuditoriaOperaciones
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    fechaUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_AuditoriaOperaciones_FechaUtc
        DEFAULT (SYSUTCDATETIME()),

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
        CONSTRAINT DF_AuditoriaOperaciones_Resultado
        DEFAULT (N'EXITOSO'),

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
GO

CREATE INDEX IX_AuditoriaOperaciones_FechaUtc
    ON dbo.AuditoriaOperaciones (fechaUtc DESC, id DESC);
GO

CREATE INDEX IX_AuditoriaOperaciones_Trimestre_Categoria
    ON dbo.AuditoriaOperaciones (trimestre, categoria, fechaUtc DESC);
GO


/*==========================================================
  TABLA: AuditoriaArchivoTrimestral (append-only: revisión trimestral sin borrado)
==========================================================*/

CREATE TABLE dbo.AuditoriaArchivoTrimestral
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    trimestre CHAR(7) NOT NULL,

    archivadoUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_AuditoriaArchivoTrimestral_ArchivadoUtc
        DEFAULT (SYSUTCDATETIME()),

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
GO

CREATE INDEX IX_AuditoriaArchivoTrimestral_Trimestre_HastaId
    ON dbo.AuditoriaArchivoTrimestral (trimestre, hastaAuditoriaId ASC, id ASC);
GO


/*==========================================================
  TABLA: ExcepcionesAcceso (decisiones de acceso con motivo obligatorio)
==========================================================*/

CREATE TABLE dbo.ExcepcionesAcceso
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    fechaUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_ExcepcionesAcceso_FechaUtc
        DEFAULT (SYSUTCDATETIME()),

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
GO

CREATE INDEX IX_ExcepcionesAcceso_FechaUtc
    ON dbo.ExcepcionesAcceso (fechaUtc DESC, id DESC);
GO


/*==========================================================
  TABLA: Asistencias (registro de entradas admitidas, separado de Visitas)
  - FechaHora / FechaUtc: hora de la entrada (servidor SQL o zona ZonaHorariaGimnasio);
    en CONTINGENCIA es la hora real declarada en la hoja. FechaRegistroUtc: cuándo se grabó.
  - Origen HUELLA (lector), MANUAL (sin lector) o CONTINGENCIA (carga posterior de la hoja);
    MANUAL y CONTINGENCIA exigen operador y motivo.
  - La ventana anti-duplicado (5 min por defecto) se garantiza en la transacción
    de Asistencia_conexion con UPDLOCK/HOLDLOCK, no con una restricción.
  - Append-only para la app: rl_GymAppRuntime solo tiene SELECT/INSERT.
==========================================================*/

CREATE TABLE dbo.Asistencias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    IdMiembro BIGINT NULL,

    FechaHora DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaHora
        DEFAULT (SYSDATETIME()),

    FechaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaUtc
        DEFAULT (SYSUTCDATETIME()),

    Origen NVARCHAR(20) NOT NULL,

    OperadorId BIGINT NULL,

    OperadorUsuario NVARCHAR(50) NULL,

    Motivo NVARCHAR(300) NULL,

    NombreSocioHistorico NVARCHAR(100) NOT NULL,

    FechaRegistroUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaRegistroUtc
        DEFAULT (SYSUTCDATETIME()),

    RequiereRevision BIT NOT NULL
        CONSTRAINT DF_Asistencias_RequiereRevision
        DEFAULT (0),

    CONSTRAINT CK_Asistencias_Origen
        CHECK (Origen IN (N'HUELLA', N'MANUAL', N'CONTINGENCIA')),
    CONSTRAINT CK_Asistencias_ManualConOperador
        CHECK (
            Origen = N'HUELLA'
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
        FOREIGN KEY (IdMiembro)
        REFERENCES dbo.Miembros(id)
        ON DELETE SET NULL,
    CONSTRAINT FK_Asistencias_Operador
        FOREIGN KEY (OperadorId)
        REFERENCES dbo.Operadores(id)
        ON DELETE NO ACTION
);
GO

CREATE INDEX IX_Asistencias_IdMiembro_FechaUtc
    ON dbo.Asistencias (IdMiembro, FechaUtc DESC, id DESC);
GO

CREATE INDEX IX_Asistencias_FechaHora
    ON dbo.Asistencias (FechaHora DESC, id DESC);
GO

/*==========================================================
  Carga de contingencia: solo por procedimiento almacenado
  (valida en servidor y audita en la misma transacción)
==========================================================*/

CREATE OR ALTER TRIGGER dbo.TR_Asistencias_ContingenciaSoloPorProcedimiento
ON dbo.Asistencias
AFTER INSERT
AS
BEGIN
    -- Las filas CONTINGENCIA solo pueden entrar por dbo.usp_Asistencia_RegistrarContingencia
    -- (EXECUTE AS OWNER => USER_NAME() = dbo). Un INSERT directo del rol de la app se rechaza.
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE Origen = N'CONTINGENCIA') AND USER_NAME() <> N'dbo'
    BEGIN
        THROW 50099, N'Las entradas CONTINGENCIA solo pueden registrarse mediante dbo.usp_Asistencia_RegistrarContingencia (valida y audita).', 1;
    END;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RegistrarContingencia
    @IdMiembro BIGINT,
    @FechaHora DATETIME2(3),
    @FechaUtc DATETIME2(3),
    @InicioLocal DATETIME2(3),
    @FinLocal DATETIME2(3),
    @InicioUtc DATETIME2(3),
    @FinUtc DATETIME2(3),
    @VentanaSegundos INT,
    @OperadorId BIGINT,
    @Motivo NVARCHAR(300),
    @NombreSocio NVARCHAR(100),
    @Decision NVARCHAR(30),
    @RequiereRevision BIT,
    @AsistenciaId BIGINT OUTPUT,
    @YaRegistrada BIT OUTPUT,
    @FechaHoraExistente DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Única vía para registrar entradas CONTINGENCIA: valida en servidor e inserta la entrada y su auditoría
    -- en la transacción del llamador. El trigger TR_Asistencias_ContingenciaSoloPorProcedimiento rechaza
    -- cualquier INSERT directo de origen CONTINGENCIA hecho por el rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Usuario NVARCHAR(50);
    DECLARE @Rol NVARCHAR(20);
    DECLARE @MotivoLimpio NVARCHAR(300) = LTRIM(RTRIM(@Motivo));

    IF @MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 5
    BEGIN
        THROW 50090, N'La carga de contingencia exige un motivo de al menos 5 caracteres.', 1;
    END;
    IF @FechaHora IS NULL OR @FechaUtc IS NULL OR @InicioUtc IS NULL OR @FinUtc IS NULL OR @InicioLocal IS NULL OR @FinLocal IS NULL
    BEGIN
        THROW 50091, N'Faltan la hora declarada o el periodo de caída.', 1;
    END;
    IF @FinUtc <= @InicioUtc OR DATEDIFF(MINUTE, @InicioUtc, @FinUtc) > 7 * 24 * 60
    BEGIN
        THROW 50092, N'El periodo de caída no es válido (fin posterior al inicio, máximo 7 días).', 1;
    END;
    IF @FechaUtc < @InicioUtc OR @FechaUtc > @FinUtc
    BEGIN
        THROW 50093, N'La hora declarada está fuera del periodo de caída.', 1;
    END;
    IF @FechaUtc > @Ahora OR @FinUtc > @Ahora
    BEGIN
        THROW 50094, N'La hora declarada y el fin de la caída no pueden ser futuros.', 1;
    END;
    IF @InicioUtc < DATEADD(DAY, -30, @Ahora)
    BEGIN
        THROW 50095, N'La caída es anterior al límite de carga posterior (30 días).', 1;
    END;
    IF @VentanaSegundos IS NULL OR @VentanaSegundos < 60 OR @VentanaSegundos > 7200
    BEGIN
        THROW 50096, N'Ventana anti-duplicado fuera de rango (1 a 120 minutos).', 1;
    END;

    SELECT @Usuario = usuario, @Rol = rol
    FROM dbo.Operadores
    WHERE id = @OperadorId AND activo = 1;

    IF @Usuario IS NULL OR @Rol <> N'admin'
    BEGIN
        THROW 50097, N'Solo un administrador activo puede cargar la hoja de contingencia.', 1;
    END;
    IF NOT EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK) WHERE id = @IdMiembro)
    BEGIN
        THROW 50098, N'El socio indicado no existe.', 1;
    END;

    SET @AsistenciaId = NULL;
    SET @YaRegistrada = 0;
    SET @FechaHoraExistente = NULL;

    -- Ventana anti-duplicado alrededor de la hora declarada (antes y después).
    SELECT TOP (1) @AsistenciaId = id, @FechaHoraExistente = FechaHora
    FROM dbo.Asistencias WITH (UPDLOCK, HOLDLOCK)
    WHERE IdMiembro = @IdMiembro
      AND FechaUtc > DATEADD(SECOND, -@VentanaSegundos, @FechaUtc)
      AND FechaUtc < DATEADD(SECOND, @VentanaSegundos, @FechaUtc)
    ORDER BY FechaUtc DESC, id DESC;

    IF @AsistenciaId IS NOT NULL
    BEGIN
        SET @YaRegistrada = 1;
    END
    ELSE
    BEGIN
        INSERT INTO dbo.Asistencias
            (IdMiembro, FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, RequiereRevision)
        VALUES
            (@IdMiembro, @FechaHora, @FechaUtc, N'CONTINGENCIA', @OperadorId, @Usuario, @MotivoLimpio, @NombreSocio, ISNULL(@RequiereRevision, 0));
        SET @AsistenciaId = CAST(SCOPE_IDENTITY() AS BIGINT);
    END;

    INSERT INTO dbo.AuditoriaOperaciones
        (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
    VALUES
        (@Ahora, @OperadorId, @Usuario, @Rol, N'ACCESO', N'ASISTENCIA_CONTINGENCIA', N'Asistencia', @AsistenciaId, @MotivoLimpio,
         LEFT(N'SocioId=' + CAST(@IdMiembro AS NVARCHAR(20))
              + N'; Decision=' + ISNULL(@Decision, N'?')
              + N'; Resultado=' + CASE WHEN @YaRegistrada = 1 THEN N'DUPLICADA_EN_VENTANA' ELSE N'REGISTRADA' END
              + N'; Revision=' + CASE WHEN @YaRegistrada = 0 AND @RequiereRevision = 1 THEN N'A_REVISAR' ELSE N'NO' END
              + N'; HoraDeclarada=' + CONVERT(NVARCHAR(16), @FechaHora, 120)
              + N'; Caida=' + CONVERT(NVARCHAR(16), @InicioLocal, 120) + N'..' + CONVERT(NVARCHAR(16), @FinLocal, 120), 500),
         N'EXITOSO',
         CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));
END
GO
