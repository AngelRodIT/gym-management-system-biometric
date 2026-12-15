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
        )
);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Pagos_ReferenciaOperacion
    ON dbo.Pagos (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;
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
