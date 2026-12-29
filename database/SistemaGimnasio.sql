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
        CHECK (activa = 0 OR fechaRetiro IS NULL),

    -- Importes (migración 012): 0 es una cortesía; un importe negativo no es válido.
    CONSTRAINT CK_Membresias_Precio_NoNegativo
        CHECK (precio >= 0)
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

    AplicaVigencia BIT NULL,

    Periodos INT NOT NULL
        CONSTRAINT DF_Pagos_Periodos DEFAULT (1),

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
        ),

    CONSTRAINT CK_Pagos_Monto_NoNegativo
        CHECK (Monto >= 0),

    CONSTRAINT CK_Pagos_PrecioPlanHistorico_NoNegativo
        CHECK (PrecioPlanHistorico >= 0),

    -- Varios periodos en un solo pago (migración 014)
    CONSTRAINT CK_Pagos_Periodos_Rango
        CHECK (Periodos BETWEEN 1 AND 12),

    CONSTRAINT CK_Pagos_Periodos_Coherente
        CHECK (
            Periodos = 1
            OR (
                PrecioPlanHistorico IS NOT NULL
                AND Monto = PrecioPlanHistorico * Periodos
                AND ReferenciaOperacion IS NOT NULL
                AND VigenciaInicioHistorico IS NOT NULL
                AND VigenciaFinHistorico IS NOT NULL
                AND AplicaVigencia IS NOT NULL
                AND AplicaVigencia = 1
            )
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

-- Totales por periodo de Inicio y Pagos (migración 013)
CREATE NONCLUSTERED INDEX IX_Pagos_Fecha
    ON dbo.Pagos (Fecha) INCLUDE (Monto);
GO


/*==========================================================
  TABLA: Visitas
==========================================================*/

CREATE TABLE dbo.Visitas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    fecha DATETIME NOT NULL,

    precio DECIMAL(10,2) NOT NULL,

    CONSTRAINT CK_Visitas_Precio_NoNegativo
        CHECK (precio >= 0)
);
GO

-- Totales por periodo de Inicio y Pagos (migración 013)
CREATE NONCLUSTERED INDEX IX_Visitas_Fecha
    ON dbo.Visitas (fecha) INCLUDE (precio);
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

-- Rechazos de acceso por huella (#59): deduplicación por socio y motivo sin bloquear el resto de la auditoría.
CREATE NONCLUSTERED INDEX IX_AuditoriaOperaciones_RechazoHuella
    ON dbo.AuditoriaOperaciones (entidadId, motivo, fechaUtc DESC)
    INCLUDE (categoria)
    WHERE operacion = N'ACCESO_RECHAZO_HUELLA';
GO


/*==========================================================
  TABLA: AuditoriaLoginRechazado (migración 008)
  - Cuenta real y motivo de los inicios de sesión rechazados. Solo
    DBA: el rol de la aplicación no la lee ni la escribe.
==========================================================*/

CREATE TABLE dbo.AuditoriaLoginRechazado
(
    AuditoriaId BIGINT NOT NULL
        CONSTRAINT PK_AuditoriaLoginRechazado PRIMARY KEY,
    OperadorId BIGINT NULL,
    Motivo NVARCHAR(30) NOT NULL
        CONSTRAINT CK_AuditoriaLoginRechazado_Motivo
            CHECK (Motivo IN (N'CUENTA_INEXISTENTE', N'CUENTA_INACTIVA', N'CLAVE_INCORRECTA')),
    FechaUtc DATETIME2(0) NOT NULL,
    CONSTRAINT FK_AuditoriaLoginRechazado_Auditoria
        FOREIGN KEY (AuditoriaId) REFERENCES dbo.AuditoriaOperaciones(id)
);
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

/*==========================================================
  TABLA: SesionesOperador (sesiones emitidas por el servidor)
  - usp_SesionOperador_Abrir compara el derivado PBKDF2 con
    dbo.Operadores (sin exponer claveHash) y devuelve un token de 32 bytes
    (se guarda solo su SHA-256) con expiración deslizante de 12 min (bloqueo local
    de 10 min + intervalo de renovación de 2 min) y tope de 12 h.
  - El rol de la app no lee ni escribe la tabla: solo los procedimientos.
==========================================================*/

CREATE TABLE dbo.SesionesOperador
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    OperadorId BIGINT NOT NULL,
    TokenHash VARBINARY(32) NOT NULL,
    EmitidaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_SesionesOperador_EmitidaUtc DEFAULT (SYSUTCDATETIME()),
    UltimaActividadUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_SesionesOperador_UltimaActividadUtc DEFAULT (SYSUTCDATETIME()),
    ExpiraUtc DATETIME2(3) NOT NULL,
    ExpiracionAbsolutaUtc DATETIME2(3) NOT NULL,
    CerradaUtc DATETIME2(3) NULL,
    CONSTRAINT UQ_SesionesOperador_TokenHash UNIQUE (TokenHash),
    CONSTRAINT CK_SesionesOperador_Expira CHECK (ExpiraUtc > EmitidaUtc),
    CONSTRAINT CK_SesionesOperador_Absoluta CHECK (ExpiracionAbsolutaUtc >= ExpiraUtc),
    CONSTRAINT FK_SesionesOperador_Operador
        FOREIGN KEY (OperadorId) REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
);
GO

-- Cerrar las sesiones de un operador sin recorrer ni bloquear las de los demás (migración 015)
CREATE NONCLUSTERED INDEX IX_SesionesOperador_OperadorId
    ON dbo.SesionesOperador (OperadorId) INCLUDE (CerradaUtc);
GO

/*==========================================================
  TABLA: ConfiguracionGimnasio (la fija el DBA; la app solo lee)
  - ZonaHorariaGimnasio: con ella el servidor deriva la hora local
    de las entradas de contingencia a partir de su UTC.
==========================================================*/

CREATE TABLE dbo.ConfiguracionGimnasio
(
    Clave NVARCHAR(64) NOT NULL PRIMARY KEY,
    Valor NVARCHAR(256) NOT NULL,
    ActualizadoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_ConfiguracionGimnasio_ActualizadoUtc DEFAULT (SYSUTCDATETIME())
);
GO

/*==========================================================
  TABLAS: SecretosServidor e IntentosLoginFallidos (solo procedimientos)
  - SecretosServidor guarda el secreto HMAC con el que se derivan la
    sal falsa de cuentas inexistentes y la clave de limitación de intentos.
  - IntentosLoginFallidos guarda solo el HMAC del usuario tecleado y la hora.
  - El rol de la app no lee ni escribe ninguna de las dos.
==========================================================*/

CREATE TABLE dbo.SecretosServidor
(
    Clave NVARCHAR(64) NOT NULL PRIMARY KEY,
    Valor VARBINARY(64) NOT NULL,
    CreadoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_SecretosServidor_CreadoUtc DEFAULT (SYSUTCDATETIME())
);
GO

INSERT INTO dbo.SecretosServidor (Clave, Valor) VALUES (N'HmacUsuariosLogin', CRYPT_GEN_RANDOM(32));
GO

CREATE TABLE dbo.IntentosLoginFallidos
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    UsuarioMac VARBINARY(32) NOT NULL,
    FechaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_IntentosLoginFallidos_FechaUtc DEFAULT (SYSUTCDATETIME())
);
GO

CREATE INDEX IX_IntentosLoginFallidos_Usuario ON dbo.IntentosLoginFallidos (UsuarioMac, FechaUtc);
GO

CREATE OR ALTER FUNCTION dbo.fn_Operador_HmacUsuario
(
    @Proposito NVARCHAR(20),
    @UsuarioLimpio NVARCHAR(50)
)
RETURNS VARBINARY(32)
AS
BEGIN
    -- HMAC-SHA256 (RFC 2104) con el secreto del servidor dbo.SecretosServidor('HmacUsuariosLogin').
    -- Solo la invocan procedimientos de dbo (cadena de propiedad); el rol de la app tiene DENY EXECUTE.
    DECLARE @Secreto VARBINARY(64) = (SELECT Valor FROM dbo.SecretosServidor WHERE Clave = N'HmacUsuariosLogin');
    IF @Secreto IS NULL RETURN NULL;

    DECLARE @K BINARY(64) = CAST(@Secreto AS BINARY(64));
    DECLARE @Ipad VARBINARY(64) = 0x, @Opad VARBINARY(64) = 0x, @I INT = 1, @B INT;
    WHILE @I <= 64
    BEGIN
        SET @B = CAST(SUBSTRING(@K, @I, 1) AS INT);
        SET @Ipad = @Ipad + CAST(@B ^ 54 AS BINARY(1));
        SET @Opad = @Opad + CAST(@B ^ 92 AS BINARY(1));
        SET @I = @I + 1;
    END;

    DECLARE @Mensaje VARBINARY(200) = CAST(ISNULL(@Proposito, N'') + N'|' + ISNULL(@UsuarioLimpio, N'') AS VARBINARY(200));
    RETURN HASHBYTES('SHA2_256', @Opad + HASHBYTES('SHA2_256', @Ipad + @Mensaje));
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Configuracion_FijarZonaHoraria
    @Zona NVARCHAR(128)
AS
BEGIN
    -- Solo DBA: no se concede EXECUTE al rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @ZonaLimpia NVARCHAR(128) = LTRIM(RTRIM(@Zona));
    IF @ZonaLimpia IS NULL OR NOT EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @ZonaLimpia)
    BEGIN
        THROW 50088, N'La zona horaria no existe en sys.time_zone_info (usa el identificador de Windows, p. ej. «Central Standard Time (Mexico)»).', 1;
    END;
    MERGE dbo.ConfiguracionGimnasio WITH (HOLDLOCK) AS t
    USING (SELECT N'ZonaHorariaGimnasio' AS Clave, @ZonaLimpia AS Valor) AS s
    ON t.Clave = s.Clave
    WHEN MATCHED THEN UPDATE SET Valor = s.Valor, ActualizadoUtc = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN INSERT (Clave, Valor) VALUES (s.Clave, s.Valor);
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_ObtenerParametrosClave
    @Usuario NVARCHAR(50),
    @ClaveSal NVARCHAR(128) OUTPUT,
    @ClaveIteraciones INT OUTPUT,
    @ClaveAlgoritmo NVARCHAR(40) OUTPUT,
    @Encontrado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Devuelve únicamente la sal y parámetros PBKDF2 para derivar en cliente; nunca expone claveHash.
    -- No permite enumerar cuentas: para usuarios inexistentes o inactivos devuelve una sal determinista falsa
    -- (HMAC-SHA256 con el secreto del servidor, 32 bytes en base64 como una sal real) e iteraciones elegidas de
    -- forma determinista por usuario (HMAC-SHA256 con etiqueta 'iter') siguiendo la misma distribución empírica
    -- de iteraciones que las cuentas activas (mínimo 600 000), y @Encontrado = 1 siempre.
    -- Así, incluso si coexisten cuentas activas con 600 000 y 900 000 iteraciones, los valores devueltos para
    -- cuentas inexistentes siguen la misma distribución y no revelan si el usuario existe.
    -- La decisión real la toma dbo.usp_SesionOperador_Abrir (limitada por intentos).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @ClaveSal = NULL;
    SET @ClaveIteraciones = NULL;
    SET @ClaveAlgoritmo = NULL;
    SET @Encontrado = 0;

    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    IF @UsuarioLimpio IS NULL OR LEN(@UsuarioLimpio) = 0 RETURN;

    SELECT
        @ClaveSal = claveSal,
        @ClaveIteraciones = claveIteraciones,
        @ClaveAlgoritmo = claveAlgoritmo
    FROM dbo.Operadores
    WHERE usuario = @UsuarioLimpio AND activo = 1;

    IF @ClaveSal IS NULL
    BEGIN
        DECLARE @TotalActivas INT;
        SELECT @TotalActivas = COUNT(*)
        FROM dbo.Operadores
        WHERE activo = 1 AND claveAlgoritmo = N'PBKDF2-SHA256' AND claveIteraciones >= 600000;

        DECLARE @IteracionesFalsas INT = 600000;
        IF @TotalActivas > 0
        BEGIN
            DECLARE @HmacIter VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N'iter', @UsuarioLimpio);
            -- 7 bytes precedidos de 0x00 -> BIGINT siempre >= 0 (56 bits sin riesgo de desbordamiento en ABS)
            DECLARE @Posicion BIGINT = CONVERT(BIGINT, 0x00 + SUBSTRING(@HmacIter, 1, 7)) % @TotalActivas;

            ;WITH ActivasOrdenadas AS
            (
                SELECT
                    claveIteraciones,
                    ROW_NUMBER() OVER (ORDER BY claveIteraciones ASC, id ASC) - 1 AS Rn
                FROM dbo.Operadores
                WHERE activo = 1 AND claveAlgoritmo = N'PBKDF2-SHA256' AND claveIteraciones >= 600000
            )
            SELECT @IteracionesFalsas = claveIteraciones
            FROM ActivasOrdenadas
            WHERE Rn = @Posicion;
        END;

        DECLARE @SalFalsa VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N'sal', @UsuarioLimpio);
        SET @ClaveSal = CAST(N'' AS XML).value('xs:base64Binary(sql:variable("@SalFalsa"))', 'NVARCHAR(128)');
        SET @ClaveIteraciones = CASE WHEN @IteracionesFalsas >= 600000 THEN @IteracionesFalsas ELSE 600000 END;
        SET @ClaveAlgoritmo = N'PBKDF2-SHA256';
    END;

    SET @Encontrado = 1;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Abrir
    @Usuario NVARCHAR(50),
    @ClaveHash NVARCHAR(256),
    @TokenSesion VARBINARY(32) OUTPUT,
    @OperadorId BIGINT OUTPUT,
    @Rol NVARCHAR(20) OUTPUT,
    @NombreCompleto NVARCHAR(120) = NULL OUTPUT,
    @RequiereCambioClave BIT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Compara el derivado PBKDF2 enviado por la app con claveHash sin exponer el valor almacenado.
    -- La comparación y el INSERT del token ocurren en la MISMA transacción con la fila del operador bloqueada
    -- (UPDLOCK, HOLDLOCK): un restablecimiento o cambio de clave confirmado en medio no deja una sesión válida
    -- con la credencial anterior. Emite token de 32 bytes (solo se guarda su SHA-256) con expiración deslizante
    -- de 12 min (bloqueo local de 10 min + intervalo de renovación de 2 min) y tope absoluto de 12 h.
    -- Limitación de intentos por usuario (HMAC con secreto del servidor; no revela si la cuenta existe):
    -- 10 fallos en 15 minutos pausan nuevos intentos (50079).
    -- Un rechazo se audita SIEMPRE igual en dbo.AuditoriaOperaciones (legible por el rol de la app), exista o no la
    -- cuenta; la cuenta real y el motivo quedan en dbo.AuditoriaLoginRechazado (sin acceso para el rol de la app).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @TokenSesion = NULL;
    SET @OperadorId = NULL;
    SET @Rol = NULL;
    SET @NombreCompleto = NULL;
    SET @RequiereCambioClave = NULL;

    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    IF @UsuarioLimpio IS NULL OR LEN(@UsuarioLimpio) = 0
    BEGIN
        THROW 50080, N'Credenciales no válidas para abrir la sesión de operador en el servidor.', 1;
    END;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Mac VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N'intentos', @UsuarioLimpio);

    IF (SELECT COUNT(*) FROM dbo.IntentosLoginFallidos
        WHERE UsuarioMac = @Mac AND FechaUtc > DATEADD(MINUTE, -15, @Ahora)) >= 10
    BEGIN
        THROW 50079, N'Demasiados intentos fallidos para este usuario. Espera unos minutos antes de volver a intentar.', 1;
    END;

    DECLARE @Id BIGINT, @UsuarioReal NVARCHAR(50), @RolActual NVARCHAR(20), @Hash NVARCHAR(256),
            @Nombre NVARCHAR(120), @ReqCambio BIT, @Activo BIT, @Valida BIT = 0;
    DECLARE @Token VARBINARY(32) = CRYPT_GEN_RANDOM(32);
    DECLARE @ExpiraDeslizante DATETIME2(3) = DATEADD(MINUTE, 12, @Ahora);
    DECLARE @ExpiraAbsoluta DATETIME2(3) = DATEADD(HOUR, 12, @Ahora);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_SesionOperadorAbrir;

    BEGIN TRY
        SELECT
            @Id = id,
            @UsuarioReal = usuario,
            @RolActual = rol,
            @Hash = claveHash,
            @Nombre = nombreCompleto,
            @ReqCambio = requiereCambioClave,
            @Activo = activo
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE usuario = @UsuarioLimpio;

        IF @Id IS NOT NULL AND @Activo = 1 AND @ClaveHash IS NOT NULL AND LEN(@ClaveHash) > 0
            AND CONVERT(VARBINARY(512), @Hash) = CONVERT(VARBINARY(512), @ClaveHash)
            SET @Valida = 1;

        IF @Valida = 0
        BEGIN
            -- Fallo: se registra el intento (por HMAC, nunca el texto tecleado). La fila de auditoría es idéntica
            -- exista o no la cuenta; el detalle forense va a una tabla que el rol de la app no puede leer.
            INSERT INTO dbo.IntentosLoginFallidos (UsuarioMac, FechaUtc) VALUES (@Mac, @Ahora);
            DELETE FROM dbo.IntentosLoginFallidos WHERE UsuarioMac = @Mac AND FechaUtc < DATEADD(DAY, -1, @Ahora);

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@Ahora AS DATETIME2(0)), NULL, N'desconocido', N'sistema',
                 N'SESION', N'SESION_LOGIN', N'Operador', NULL, NULL,
                 N'Intento de inicio de sesión rechazado.',
                 N'DENEGADO',
                 CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

            INSERT INTO dbo.AuditoriaLoginRechazado (AuditoriaId, OperadorId, Motivo, FechaUtc)
            VALUES
                (CAST(SCOPE_IDENTITY() AS BIGINT), @Id,
                 CASE WHEN @Id IS NULL THEN N'CUENTA_INEXISTENTE'
                      WHEN @Activo = 0 THEN N'CUENTA_INACTIVA'
                      ELSE N'CLAVE_INCORRECTA' END,
                 CAST(@Ahora AS DATETIME2(0)));

            IF @TranPropia = 1
                COMMIT TRANSACTION;
        END
        ELSE
        BEGIN
            INSERT INTO dbo.SesionesOperador
                (OperadorId, TokenHash, EmitidaUtc, UltimaActividadUtc, ExpiraUtc, ExpiracionAbsolutaUtc)
            VALUES
                (@Id, HASHBYTES('SHA2_256', @Token), @Ahora, @Ahora, @ExpiraDeslizante, @ExpiraAbsoluta);

            UPDATE dbo.Operadores
            SET ultimoAccesoUtc = CAST(@Ahora AS DATETIME2(0))
            WHERE id = @Id;

            DELETE FROM dbo.IntentosLoginFallidos WHERE UsuarioMac = @Mac;

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@Ahora AS DATETIME2(0)), @Id, @UsuarioReal, @RolActual, N'SESION', N'SESION_LOGIN', N'Operador', @Id, NULL,
                 N'Inicio de sesión correcto.', N'EXITOSO',
                 CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

            IF @TranPropia = 1
                COMMIT TRANSACTION;
        END;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_SesionOperadorAbrir;
        END;
        THROW;
    END CATCH;

    IF @Valida = 0
    BEGIN
        THROW 50080, N'Credenciales no válidas para abrir la sesión de operador en el servidor.', 1;
    END;

    SET @TokenSesion = @Token;
    SET @OperadorId = @Id;
    SET @Rol = @RolActual;
    SET @NombreCompleto = @Nombre;
    SET @RequiereCambioClave = @ReqCambio;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Renovar
    @TokenSesion VARBINARY(32),
    @Vigente BIT OUTPUT,
    @ExpiraUtc DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Vigente = 0;
    SET @ExpiraUtc = NULL;

    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;

    DECLARE @TokenHash VARBINARY(32) = HASHBYTES('SHA2_256', @TokenSesion);
    DECLARE @Candidato BIGINT, @Activo BIT, @SesionId BIGINT;
    DECLARE @Expira DATETIME2(3), @Absoluta DATETIME2(3), @Cerrada DATETIME2(3), @Ahora DATETIME2(3), @NuevaExpira DATETIME2(3);

    SELECT @Candidato = OperadorId FROM dbo.SesionesOperador WHERE TokenHash = @TokenHash;
    IF @Candidato IS NULL RETURN;

    -- Mismo orden de bloqueo que las demás operaciones (operador -> sesión), mantenido hasta escribir.
    BEGIN TRANSACTION;

    SELECT @Activo = activo
    FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
    WHERE id = @Candidato;

    SELECT @SesionId = id, @Expira = ExpiraUtc, @Absoluta = ExpiracionAbsolutaUtc, @Cerrada = CerradaUtc
    FROM dbo.SesionesOperador WITH (UPDLOCK, HOLDLOCK)
    WHERE TokenHash = @TokenHash AND OperadorId = @Candidato;

    -- La hora se toma DESPUÉS de obtener los bloqueos (#69): una sesión que caduca mientras se espera ya no autoriza.
    SET @Ahora = SYSUTCDATETIME();

    IF @SesionId IS NOT NULL AND @Activo = 1 AND @Cerrada IS NULL AND @Expira > @Ahora AND @Absoluta > @Ahora
    BEGIN
        SET @NuevaExpira = CASE
            WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora)
            ELSE @Absoluta
        END;

        UPDATE dbo.SesionesOperador
        SET UltimaActividadUtc = @Ahora,
            ExpiraUtc = @NuevaExpira
        WHERE id = @SesionId;

        SET @Vigente = 1;
        SET @ExpiraUtc = @NuevaExpira;
    END;

    COMMIT TRANSACTION;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Cerrar
    @TokenSesion VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;
    UPDATE dbo.SesionesOperador
    SET CerradaUtc = SYSUTCDATETIME()
    WHERE TokenHash = HASHBYTES('SHA2_256', @TokenSesion) AND CerradaUtc IS NULL;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_CerrarPorHash
    @TokenHash VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @TokenHash IS NULL OR DATALENGTH(@TokenHash) <> 32 RETURN;
    UPDATE dbo.SesionesOperador
    SET CerradaUtc = SYSUTCDATETIME()
    WHERE TokenHash = @TokenHash AND CerradaUtc IS NULL;
END
GO

/*==========================================================
  PROCEDIMIENTO INTERNO: Validación de la sesión dentro de la transacción (migraciones 008 y 010)
  - Lo invocan otros procedimientos WITH EXECUTE AS OWNER; rl_GymAppRuntime no puede ejecutarlo.
==========================================================*/

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_ValidarEnTransaccion
    @TokenSesion VARBINARY(32),
    @ExigirAdmin BIT,
    @PermitirCambioClavePendiente BIT,
    @NumeroErrorSesion INT,
    @MensajeErrorSesion NVARCHAR(400),
    @SesionId BIGINT OUTPUT,
    @OperadorId BIGINT OUTPUT,
    @Usuario NVARCHAR(50) OUTPUT,
    @Rol NVARCHAR(20) OUTPUT,
    @ClaveHash NVARCHAR(256) OUTPUT
AS
BEGIN
    -- Solo la invocan procedimientos WITH EXECUTE AS OWNER dentro de SU transacción (rl_GymAppRuntime: DENY EXECUTE).
    -- Orden de bloqueo: fila del operador y después fila de la sesión (UPDLOCK, HOLDLOCK), el mismo que siguen
    -- restablecer clave, editar perfil y cambiar la clave propia (operador -> sesiones). Así, un restablecimiento,
    -- una desactivación o un cierre confirmados antes ya se ven aquí, y los posteriores esperan al COMMIT de la operación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @SesionId = NULL;
    SET @OperadorId = NULL;
    SET @Usuario = NULL;
    SET @Rol = NULL;
    SET @ClaveHash = NULL;

    IF @@TRANCOUNT = 0
    BEGIN
        THROW 50077, N'La validación de la sesión de operador debe ejecutarse dentro de la transacción de la operación.', 1;
    END;

    DECLARE @Ahora DATETIME2(3), @Expira DATETIME2(3), @Cerrada DATETIME2(3);
    DECLARE @TokenHash VARBINARY(32), @Candidato BIGINT, @Activo BIT, @ReqCambio BIT, @Absoluta DATETIME2(3);
    DECLARE @OpId BIGINT, @OpUsuario NVARCHAR(50), @OpRol NVARCHAR(20), @OpHash NVARCHAR(256), @Sid BIGINT;

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SET @TokenHash = HASHBYTES('SHA2_256', @TokenSesion);
        SELECT @Candidato = OperadorId FROM dbo.SesionesOperador WHERE TokenHash = @TokenHash;
    END;

    IF @Candidato IS NOT NULL
    BEGIN
        SELECT
            @OpId = id,
            @OpUsuario = usuario,
            @OpRol = rol,
            @OpHash = claveHash,
            @Activo = activo,
            @ReqCambio = requiereCambioClave
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Candidato;

        SELECT @Sid = id, @Absoluta = ExpiracionAbsolutaUtc, @Expira = ExpiraUtc, @Cerrada = CerradaUtc
        FROM dbo.SesionesOperador WITH (UPDLOCK, HOLDLOCK)
        WHERE TokenHash = @TokenHash
          AND OperadorId = @Candidato;
    END;

    -- La hora se toma DESPUÉS de obtener los bloqueos (#69): una sesión que caduca mientras se espera ya no autoriza.
    SET @Ahora = SYSUTCDATETIME();

    IF @Sid IS NULL OR @Cerrada IS NOT NULL OR @Expira <= @Ahora OR @Absoluta <= @Ahora
        OR @OpId IS NULL OR ISNULL(@Activo, 0) = 0 OR (@ExigirAdmin = 1 AND ISNULL(@OpRol, N'') <> N'admin')
    BEGIN
        THROW @NumeroErrorSesion, @MensajeErrorSesion, 1;
    END;

    IF ISNULL(@PermitirCambioClavePendiente, 0) = 0 AND @ReqCambio = 1
    BEGIN
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @Sid;

    SET @SesionId = @Sid;
    SET @OperadorId = @OpId;
    SET @Usuario = @OpUsuario;
    SET @Rol = @OpRol;
    SET @ClaveHash = @OpHash;
END
GO


/*==========================================================
  PROCEDIMIENTOS: Vigencia de la sesión (migraciones 008 y 010) y nombre del operador en comprobantes (008)
  - Core los exige en cada escritura con sesión; si faltan, no escribe nada.
==========================================================*/

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_VerificarVigente
    @TokenSesion VARBINARY(32),
    @Renovar BIT = 0
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @@TRANCOUNT = 0
    BEGIN
        THROW 50077, N'La verificación de la sesión de operador debe ejecutarse dentro de la transacción de la operación.', 1;
    END;

    DECLARE @Ahora DATETIME2(3), @Expira DATETIME2(3), @Cerrada DATETIME2(3);
    DECLARE @TokenHash VARBINARY(32), @Candidato BIGINT, @Activo BIT, @ReqCambio BIT, @Absoluta DATETIME2(3);
    DECLARE @OpId BIGINT, @Sid BIGINT;

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SET @TokenHash = HASHBYTES('SHA2_256', @TokenSesion);
        SELECT @Candidato = OperadorId FROM dbo.SesionesOperador WHERE TokenHash = @TokenHash;
    END;

    IF @Candidato IS NOT NULL
    BEGIN
        SELECT
            @OpId = id,
            @Activo = activo,
            @ReqCambio = requiereCambioClave
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Candidato;

        SELECT @Sid = id, @Absoluta = ExpiracionAbsolutaUtc, @Expira = ExpiraUtc, @Cerrada = CerradaUtc
        FROM dbo.SesionesOperador WITH (UPDLOCK, HOLDLOCK)
        WHERE TokenHash = @TokenHash
          AND OperadorId = @Candidato;
    END;

    -- La hora se toma DESPUÉS de obtener los bloqueos (#69): una sesión que caduca mientras se espera ya no autoriza.
    SET @Ahora = SYSUTCDATETIME();

    IF @Sid IS NULL OR @Cerrada IS NOT NULL OR @Expira <= @Ahora OR @Absoluta <= @Ahora
        OR @OpId IS NULL OR ISNULL(@Activo, 0) = 0
    BEGIN
        THROW 50097, N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).', 1;
    END;

    IF @ReqCambio = 1
    BEGIN
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    IF ISNULL(@Renovar, 0) = 1
    BEGIN
        UPDATE dbo.SesionesOperador
        SET UltimaActividadUtc = @Ahora,
            ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
        WHERE id = @Sid;
    END;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_ConsultarVigencia
    @TokenSesion VARBINARY(32),
    @Vigente BIT OUTPUT,
    @ExpiraUtc DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Vigente = 0;
    SET @ExpiraUtc = NULL;

    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    SELECT
        @Vigente = 1,
        @ExpiraUtc = s.ExpiraUtc
    FROM dbo.SesionesOperador AS s
    INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
    WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
      AND s.CerradaUtc IS NULL
      AND s.ExpiraUtc > @Ahora
      AND s.ExpiracionAbsolutaUtc > @Ahora
      AND o.activo = 1;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Pago_ObtenerNombreOperador
    @TokenSesion VARBINARY(32),
    @PagoId BIGINT,
    @NombreCompleto NVARCHAR(120) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Resuelve el nombre completo del operador de un comprobante cuando OperadorNombreHistorico es NULL,
    -- sin conceder SELECT directo sobre dbo.Operadores al rol de la app. Exige sesión vigente y solo
    -- consulta el operador vinculado al pago indicado (no admite enumeración por OperadorId).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @NombreCompleto = NULL;
    IF @PagoId IS NULL OR @PagoId <= 0 RETURN;
    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    IF NOT EXISTS (
        SELECT 1
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1
          AND o.requiereCambioClave = 0
    )
    BEGIN
        RETURN;
    END;

    IF OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
        OR COL_LENGTH(N'dbo.Pagos', N'OperadorId') IS NULL
        OR COL_LENGTH(N'dbo.Pagos', N'OperadorNombreHistorico') IS NULL
        OR COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL
        OR COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NULL
    BEGIN
        RETURN;
    END;

    DECLARE @Sql NVARCHAR(MAX) = N'
        SELECT @NombreOut = NULLIF(LTRIM(RTRIM(COALESCE(p.OperadorNombreHistorico, o.nombreCompleto))), N'''')
        FROM dbo.Pagos AS p
        LEFT JOIN dbo.Operadores AS o ON o.id = p.OperadorId
        WHERE p.id = @IdPago
          AND p.MedioPago IS NOT NULL
          AND p.FolioComprobante IS NOT NULL;';

    EXEC sp_executesql
        @Sql,
        N'@IdPago BIGINT, @NombreOut NVARCHAR(120) OUTPUT',
        @IdPago = @PagoId,
        @NombreOut = @NombreCompleto OUTPUT;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_HayRegistrados
    @Hay BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Solo indica si existe alguna cuenta (pantalla de primer arranque); no lista ni cuenta usuarios.
    SET NOCOUNT ON;
    SET @Hay = CASE WHEN EXISTS (SELECT 1 FROM dbo.Operadores) THEN 1 ELSE 0 END;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_ObtenerPorId
    @TokenSesion VARBINARY(32),
    @OperadorId BIGINT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Lectura de una cuenta por token, nunca por acceso directo a dbo.Operadores:
    --   * La propia cuenta del token (revalidación de rol y estado en la app): se devuelve aunque la sesión ya esté
    --     cerrada o caducada, para que la app vea activo/rol reales; permitida aunque falte cambiar la clave.
    --   * Otra cuenta: exige sesión vigente de un admin activo sin cambio de clave pendiente (50081 / 50078).
    -- Un token desconocido no devuelve filas.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesOperador BIGINT, @SesVigente BIT, @SesRol NVARCHAR(20), @SesReqCambio BIT, @SesActivo BIT;

    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 OR @OperadorId IS NULL RETURN;

    SELECT
        @SesOperador = s.OperadorId,
        @SesVigente = CASE WHEN s.CerradaUtc IS NULL AND s.ExpiraUtc > @Ahora AND s.ExpiracionAbsolutaUtc > @Ahora THEN 1 ELSE 0 END
    FROM dbo.SesionesOperador AS s
    WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion);

    IF @SesOperador IS NULL RETURN;

    IF @SesOperador <> @OperadorId
    BEGIN
        SELECT @SesRol = rol, @SesReqCambio = requiereCambioClave, @SesActivo = activo
        FROM dbo.Operadores
        WHERE id = @SesOperador;

        IF @SesVigente = 0 OR ISNULL(@SesActivo, 0) = 0 OR ISNULL(@SesRol, N'') <> N'admin'
            THROW 50081, N'Solo un administrador activo con sesión vigente en el servidor puede consultar otras cuentas.', 1;
        IF @SesReqCambio = 1
            THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    SELECT id, usuario, nombreCompleto, rol, activo, requiereCambioClave, fechaCreacionUtc, fechaActualizacionUtc, ultimoAccesoUtc
    FROM dbo.Operadores
    WHERE id = @OperadorId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_Listar
    @TokenSesion VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Listado de cuentas solo para un admin activo con sesión vigente y sin cambio de clave pendiente.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesOperador BIGINT, @SesRol NVARCHAR(20), @SesReqCambio BIT;

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @SesOperador = o.id, @SesRol = o.rol, @SesReqCambio = o.requiereCambioClave
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @SesOperador IS NULL OR @SesRol <> N'admin'
        THROW 50081, N'Solo un administrador activo con sesión vigente en el servidor puede listar las cuentas de operador.', 1;
    IF @SesReqCambio = 1
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;

    SELECT id, usuario, nombreCompleto, rol, activo, requiereCambioClave, fechaCreacionUtc, fechaActualizacionUtc, ultimoAccesoUtc
    FROM dbo.Operadores
    ORDER BY activo DESC, rol ASC, usuario ASC;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_Crear
    @TokenSesion VARBINARY(32),
    @Usuario NVARCHAR(50),
    @NombreCompleto NVARCHAR(120),
    @Rol NVARCHAR(20),
    @ClaveHash NVARCHAR(256),
    @ClaveSal NVARCHAR(128),
    @ClaveIteraciones INT,
    @ClaveAlgoritmo NVARCHAR(40),
    @RequiereCambioClave BIT,
    @NuevoOperadorId BIGINT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @NuevoOperadorId = NULL;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @AdminHash NVARCHAR(256);
    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorCrear;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50081,
            @MensajeErrorSesion = N'Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @AdminId OUTPUT,
            @Usuario = @AdminUsuario OUTPUT,
            @Rol = @AdminRol OUTPUT,
            @ClaveHash = @AdminHash OUTPUT;

        IF @UsuarioLimpio IS NULL OR LEN(@UsuarioLimpio) < 3 OR LEN(@UsuarioLimpio) > 50
            THROW 50085, N'El usuario del operador no es válido.', 1;
        IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) < 2 OR LEN(@NombreLimpio) > 120
            THROW 50085, N'El nombre completo del operador no es válido.', 1;
        IF @RolLimpio NOT IN (N'admin', N'recepcion')
            THROW 50085, N'El rol del operador debe ser admin o recepcion.', 1;
        IF @ClaveHash IS NULL OR LEN(@ClaveHash) = 0 OR @ClaveSal IS NULL OR LEN(@ClaveSal) = 0
            OR @ClaveIteraciones IS NULL OR @ClaveIteraciones < 600000
            OR @ClaveAlgoritmo <> N'PBKDF2-SHA256'
            THROW 50085, N'Los parámetros criptográficos de la contraseña no cumplen la política.', 1;

        IF EXISTS (SELECT 1 FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE usuario = @UsuarioLimpio)
        BEGIN
            THROW 50082, N'Ya existe un operador con el usuario indicado.', 1;
        END;

        INSERT INTO [dbo].[Operadores]
        (
            usuario,
            nombreCompleto,
            rol,
            claveHash,
            claveSal,
            claveIteraciones,
            claveAlgoritmo,
            activo,
            requiereCambioClave,
            fechaCreacionUtc,
            creadoPorOperadorId
        )
        VALUES
        (
            @UsuarioLimpio,
            @NombreLimpio,
            @RolLimpio,
            @ClaveHash,
            @ClaveSal,
            @ClaveIteraciones,
            @ClaveAlgoritmo,
            1,
            ISNULL(@RequiereCambioClave, 1),
            CAST(@Ahora AS DATETIME2(0)),
            @AdminId
        );

        SET @NuevoOperadorId = CAST(SCOPE_IDENTITY() AS BIGINT);

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N'OPERADOR', N'OPERADOR_CREAR', N'Operador', @NuevoOperadorId, NULL,
             LEFT(N'Usuario=' + @UsuarioLimpio + N'; Rol=' + @RolLimpio + N'; RequiereCambioClave=' + CASE WHEN ISNULL(@RequiereCambioClave, 1) = 1 THEN N'True' ELSE N'False' END, 500),
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorCrear;
        END;
        SET @NuevoOperadorId = NULL;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_ActualizarPerfil
    @TokenSesion VARBINARY(32),
    @OperadorId BIGINT,
    @NombreCompleto NVARCHAR(120),
    @Rol NVARCHAR(20),
    @Activo BIT,
    @Actualizado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Actualizado = 0;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @AdminHash NVARCHAR(256);
    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorEditar;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50081,
            @MensajeErrorSesion = N'Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @AdminId OUTPUT,
            @Usuario = @AdminUsuario OUTPUT,
            @Rol = @AdminRol OUTPUT,
            @ClaveHash = @AdminHash OUTPUT;

        IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) < 2 OR LEN(@NombreLimpio) > 120
            THROW 50085, N'El nombre completo del operador no es válido.', 1;
        IF @RolLimpio NOT IN (N'admin', N'recepcion')
            THROW 50085, N'El rol del operador debe ser admin o recepcion.', 1;

        DECLARE @UsuarioObj NVARCHAR(50), @RolActual NVARCHAR(20), @ActivoActual BIT;
        SELECT @UsuarioObj = usuario, @RolActual = rol, @ActivoActual = activo
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @OperadorId;

        IF @UsuarioObj IS NULL
        BEGIN
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        IF @ActivoActual = 1 AND @RolActual = N'admin' AND NOT (@Activo = 1 AND @RolLimpio = N'admin')
        BEGIN
            DECLARE @OtrosAdmins INT;
            SELECT @OtrosAdmins = COUNT(*)
            FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
            WHERE rol = N'admin' AND activo = 1 AND id <> @OperadorId;

            IF @OtrosAdmins < 1
            BEGIN
                THROW 50083, N'No se puede desactivar ni cambiar de rol al último administrador activo del sistema.', 1;
            END;
        END;

        UPDATE dbo.Operadores
        SET nombreCompleto = @NombreLimpio,
            rol = @RolLimpio,
            activo = @Activo,
            fechaActualizacionUtc = CAST(@Ahora AS DATETIME2(0))
        WHERE id = @OperadorId;

        IF @Activo = 0
        BEGIN
            UPDATE dbo.SesionesOperador
            SET CerradaUtc = @Ahora
            WHERE OperadorId = @OperadorId AND CerradaUtc IS NULL;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N'OPERADOR', N'OPERADOR_EDITAR', N'Operador', @OperadorId, NULL,
             LEFT(N'Usuario=' + @UsuarioObj + N'; Rol=' + @RolActual + N'->' + @RolLimpio + N'; Activo=' + CASE WHEN @Activo = 1 THEN N'True' ELSE N'False' END, 500),
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        SET @Actualizado = 1;

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorEditar;
        END;
        SET @Actualizado = 0;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_RestablecerClave
    @TokenSesion VARBINARY(32),
    @OperadorId BIGINT,
    @ClaveHash NVARCHAR(256),
    @ClaveSal NVARCHAR(128),
    @ClaveIteraciones INT,
    @ClaveAlgoritmo NVARCHAR(40),
    @RequiereCambioClave BIT,
    @Actualizado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Actualizado = 0;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @AdminHash NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorResetClave;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50081,
            @MensajeErrorSesion = N'Solo un administrador activo con sesión vigente en el servidor puede restablecer contraseñas.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @AdminId OUTPUT,
            @Usuario = @AdminUsuario OUTPUT,
            @Rol = @AdminRol OUTPUT,
            @ClaveHash = @AdminHash OUTPUT;

        IF @ClaveHash IS NULL OR LEN(@ClaveHash) = 0 OR @ClaveSal IS NULL OR LEN(@ClaveSal) = 0
            OR @ClaveIteraciones IS NULL OR @ClaveIteraciones < 600000
            OR @ClaveAlgoritmo <> N'PBKDF2-SHA256'
            THROW 50085, N'Los parámetros criptográficos de la contraseña no cumplen la política.', 1;

        DECLARE @UsuarioObj NVARCHAR(50);
        SELECT @UsuarioObj = usuario FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE id = @OperadorId;

        IF @UsuarioObj IS NULL
        BEGIN
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        UPDATE dbo.Operadores
        SET claveHash = @ClaveHash,
            claveSal = @ClaveSal,
            claveIteraciones = @ClaveIteraciones,
            claveAlgoritmo = @ClaveAlgoritmo,
            requiereCambioClave = ISNULL(@RequiereCambioClave, 1),
            fechaActualizacionUtc = CAST(@Ahora AS DATETIME2(0))
        WHERE id = @OperadorId;

        UPDATE dbo.SesionesOperador
        SET CerradaUtc = @Ahora
        WHERE OperadorId = @OperadorId
          AND CerradaUtc IS NULL
          AND id <> @SesionId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N'OPERADOR', N'OPERADOR_RESTABLECER_CLAVE', N'Operador', @OperadorId,
             N'Restablecimiento administrativo de credencial',
             LEFT(N'Usuario=' + @UsuarioObj + N'; RequiereCambioClave=' + CASE WHEN ISNULL(@RequiereCambioClave, 1) = 1 THEN N'True' ELSE N'False' END, 500),
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        SET @Actualizado = 1;

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorResetClave;
        END;
        SET @Actualizado = 0;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_CambiarClavePropia
    @TokenSesion VARBINARY(32),
    @ClaveHashActual NVARCHAR(256),
    @ClaveHashNueva NVARCHAR(256),
    @ClaveSalNueva NVARCHAR(128),
    @ClaveIteracionesNueva INT,
    @ClaveAlgoritmoNueva NVARCHAR(40),
    @Actualizado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- La prueba de la contraseña actual se compara con la fila del operador BLOQUEADA dentro de la transacción:
    -- si un administrador la restablece en medio, el cambio propio espera y después falla (sesión cerrada).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Actualizado = 0;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @HashGuardado NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorCambiarClave;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 1,
            @NumeroErrorSesion = 50084,
            @MensajeErrorSesion = N'Se requiere una sesión vigente en el servidor para cambiar la contraseña propia.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @HashGuardado OUTPUT;

        IF @ClaveHashActual IS NULL OR LEN(@ClaveHashActual) = 0
            OR CONVERT(VARBINARY(512), @HashGuardado) <> CONVERT(VARBINARY(512), @ClaveHashActual)
        BEGIN
            THROW 50080, N'La contraseña actual no es correcta.', 1;
        END;

        IF @ClaveHashNueva IS NULL OR LEN(@ClaveHashNueva) = 0 OR @ClaveSalNueva IS NULL OR LEN(@ClaveSalNueva) = 0
            OR @ClaveIteracionesNueva IS NULL OR @ClaveIteracionesNueva < 600000
            OR @ClaveAlgoritmoNueva <> N'PBKDF2-SHA256'
            THROW 50085, N'Los parámetros criptográficos de la nueva contraseña no cumplen la política.', 1;

        UPDATE dbo.Operadores
        SET claveHash = @ClaveHashNueva,
            claveSal = @ClaveSalNueva,
            claveIteraciones = @ClaveIteracionesNueva,
            claveAlgoritmo = @ClaveAlgoritmoNueva,
            requiereCambioClave = 0,
            fechaActualizacionUtc = CAST(@Ahora AS DATETIME2(0))
        WHERE id = @OperadorId;

        UPDATE dbo.SesionesOperador
        SET CerradaUtc = @Ahora
        WHERE OperadorId = @OperadorId
          AND CerradaUtc IS NULL
          AND id <> @SesionId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'OPERADOR', N'OPERADOR_CAMBIAR_CLAVE', N'Operador', @OperadorId, NULL,
             N'Cambio de contraseña realizado por el propio operador.',
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        SET @Actualizado = 1;

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorCambiarClave;
        END;
        SET @Actualizado = 0;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RegistrarContingencia
    @TokenSesion VARBINARY(32),
    @IdMiembro BIGINT,
    @FechaUtc DATETIME2(3),
    @InicioUtc DATETIME2(3),
    @FinUtc DATETIME2(3),
    @ZonaHorariaPuesto NVARCHAR(128),
    @VentanaSegundos INT,
    @Motivo NVARCHAR(300),
    @NombreSocio NVARCHAR(100),
    @Decision NVARCHAR(30),
    @RequiereRevision BIT,
    @AsistenciaId BIGINT OUTPUT,
    @YaRegistrada BIT OUTPUT,
    @FechaHoraExistente DATETIME2(3) OUTPUT,
    @FechaHoraRegistrada DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Única vía para registrar entradas CONTINGENCIA (el trigger TR_Asistencias_ContingenciaSoloPorProcedimiento
    -- rechaza el INSERT directo). La entrada y su auditoría se confirman juntas o no se confirma ninguna, y la sesión
    -- del administrador se valida con su fila bloqueada en esa misma transacción: un restablecimiento hecho en otro
    -- puesto antes del COMMIT impide la carga.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @MotivoLimpio NVARCHAR(300) = LTRIM(RTRIM(@Motivo));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @HashOperador NVARCHAR(256);
    DECLARE @Zona NVARCHAR(128);
    DECLARE @FechaHora DATETIME2(3), @InicioLocal DATETIME2(3), @FinLocal DATETIME2(3);

    SET @AsistenciaId = NULL;
    SET @YaRegistrada = 0;
    SET @FechaHoraExistente = NULL;
    SET @FechaHoraRegistrada = NULL;

    IF @MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 5
    BEGIN
        THROW 50090, N'La carga de contingencia exige un motivo de al menos 5 caracteres.', 1;
    END;
    IF @FechaUtc IS NULL OR @InicioUtc IS NULL OR @FinUtc IS NULL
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

    -- Transacción propia (autocommit) o punto de guardado (transacción del llamador).
    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_AsistenciaContingencia;

    BEGIN TRY
        -- Identidad: la de la sesión emitida por el servidor, validada con la fila del operador y la de la sesión
        -- bloqueadas hasta el COMMIT (expiración deslizante de 12 min y tope de 12 h).
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador activo con una sesión abierta en el servidor puede cargar la hoja de contingencia.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @HashOperador OUTPUT;

        -- Hora local derivada de la UTC con la zona que fijó el DBA (no se acepta una hora local del llamador).
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';
        IF @Zona IS NULL
        BEGIN
            THROW 50089, N'Falta la zona horaria del gimnasio en el servidor: el DBA debe ejecutar dbo.usp_Configuracion_FijarZonaHoraria (Docs/OPERATIONS.md §6.6).', 1;
        END;
        IF @ZonaHorariaPuesto IS NULL OR @ZonaHorariaPuesto <> @Zona
        BEGIN
            THROW 50089, N'La zona horaria del puesto (ZonaHorariaGimnasio) no coincide con la del servidor; corrige App.config o la configuración del servidor.', 1;
        END;
        SET @FechaHora = CONVERT(DATETIME2(3), (CAST(@FechaUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
        SET @InicioLocal = CONVERT(DATETIME2(3), (CAST(@InicioUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
        SET @FinLocal = CONVERT(DATETIME2(3), (CAST(@FinUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));

        IF NOT EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK) WHERE id = @IdMiembro)
        BEGIN
            THROW 50098, N'El socio indicado no existe.', 1;
        END;

        -- Ventana anti-duplicado alrededor de la hora declarada (antes y después).
        SELECT TOP (1) @AsistenciaId = id, @FechaHoraExistente = FechaHora
        FROM dbo.Asistencias WITH (UPDLOCK, HOLDLOCK)
        WHERE IdMiembro = @IdMiembro
          AND FechaUtc > DATEADD(SECOND, -@VentanaSegundos, @FechaUtc)
          AND FechaUtc < DATEADD(SECOND, @VentanaSegundos, @FechaUtc)
        ORDER BY FechaUtc DESC, id DESC;

        DECLARE @AhoraRegistro DATETIME2(3) = SYSUTCDATETIME();

        IF @AsistenciaId IS NOT NULL
        BEGIN
            SET @YaRegistrada = 1;
            SET @FechaHoraRegistrada = @FechaHoraExistente;
        END
        ELSE
        BEGIN
            INSERT INTO dbo.Asistencias
                (IdMiembro, FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc, RequiereRevision)
            VALUES
                (@IdMiembro, @FechaHora, @FechaUtc, N'CONTINGENCIA', @OperadorId, @Usuario, @MotivoLimpio, @NombreSocio, @AhoraRegistro, ISNULL(@RequiereRevision, 0));
            SET @AsistenciaId = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @FechaHoraRegistrada = @FechaHora;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraRegistro AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'ACCESO', N'ASISTENCIA_CONTINGENCIA', N'Asistencia', @AsistenciaId, @MotivoLimpio,
             LEFT(N'SocioId=' + CAST(@IdMiembro AS NVARCHAR(20))
                  + N'; Decision=' + ISNULL(@Decision, N'?')
                  + N'; Resultado=' + CASE WHEN @YaRegistrada = 1 THEN N'DUPLICADA_EN_VENTANA' ELSE N'REGISTRADA' END
                  + N'; Revision=' + CASE WHEN @YaRegistrada = 0 AND @RequiereRevision = 1 THEN N'A_REVISAR' ELSE N'NO' END
                  + N'; HoraDeclarada=' + CONVERT(NVARCHAR(16), @FechaHora, 120)
                  + N'; Caida=' + CONVERT(NVARCHAR(16), @InicioLocal, 120) + N'..' + CONVERT(NVARCHAR(16), @FinLocal, 120)
                  + N'; Zona=' + @Zona, 500),
             N'EXITOSO',
             CAST(YEAR(@AhoraRegistro) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraRegistro) AS NCHAR(1)));

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_AsistenciaContingencia;
        END;
        SET @AsistenciaId = NULL;
        SET @YaRegistrada = 0;
        SET @FechaHoraRegistrada = NULL;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RepararFechaRegistroUtc
    @MarcaMigracion004Utc DATETIME2(3),
    @FilasReparadas INT = NULL OUTPUT
AS
BEGIN
    -- Solo DBA: no se concede EXECUTE al rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @FilasReparadas = 0;
    IF @MarcaMigracion004Utc IS NULL RETURN;

    DECLARE @Total INT = 0;

    UPDATE dbo.Asistencias
    SET FechaRegistroUtc = FechaUtc
    WHERE Origen IN (N'HUELLA', N'MANUAL')
      AND FechaRegistroUtc = @MarcaMigracion004Utc
      AND FechaUtc < @MarcaMigracion004Utc;
    SET @Total += @@ROWCOUNT;

    UPDATE a
    SET FechaRegistroUtc = CAST(au.fechaUtc AS DATETIME2(3))
    FROM dbo.Asistencias AS a
    CROSS APPLY (
        SELECT TOP (1) x.fechaUtc
        FROM dbo.AuditoriaOperaciones AS x
        WHERE x.operacion = N'ASISTENCIA_CONTINGENCIA'
          AND x.entidad = N'Asistencia'
          AND x.entidadId = a.id
          AND x.detalle LIKE N'%Resultado=REGISTRADA%'
        ORDER BY x.id ASC
    ) AS au
    WHERE a.Origen = N'CONTINGENCIA'
      AND a.FechaRegistroUtc = @MarcaMigracion004Utc
      AND CAST(au.fechaUtc AS DATETIME2(3)) < @MarcaMigracion004Utc;
    SET @Total += @@ROWCOUNT;

    SET @FilasReparadas = @Total;
END
GO


/*==========================================================
  PROCEDIMIENTOS: Emisión y anulación de referencias de cobro (migraciones 007 y 010)
  - Únicas vías de alta para rl_GymAppRuntime (DENY INSERT directo en
    dbo.ReferenciasCobroEmitidas y dbo.ReferenciasCobroAnuladas).
  - El operador sale del token de su sesión vigente, nunca de un parámetro.
==========================================================*/

-- Forma canónica de la referencia: misma regla que AuditoriaSanitizador.ColapsarEspacios en Core.
CREATE OR ALTER FUNCTION dbo.fn_ReferenciaCobro_Canonica (@Referencia NVARCHAR(64))
RETURNS NVARCHAR(128)
AS
BEGIN
    -- Todo espacio Unicode (y los controles habituales) pasa a N' ' y cada tramo se reduce a uno solo.
    DECLARE @Espacios NVARCHAR(40) =
            NCHAR(0x0009) + NCHAR(0x000A) + NCHAR(0x000B) + NCHAR(0x000C) + NCHAR(0x000D) + NCHAR(0x0001)
            + NCHAR(0x0085) + NCHAR(0x00A0) + NCHAR(0x1680) + NCHAR(0x2000) + NCHAR(0x2001) + NCHAR(0x2002)
            + NCHAR(0x2003) + NCHAR(0x2004) + NCHAR(0x2005) + NCHAR(0x2006) + NCHAR(0x2007) + NCHAR(0x2008)
            + NCHAR(0x2009) + NCHAR(0x200A) + NCHAR(0x2028) + NCHAR(0x2029) + NCHAR(0x202F) + NCHAR(0x205F)
            + NCHAR(0x3000);
    DECLARE @Marca NCHAR(1) = NCHAR(0x0001);
    DECLARE @Texto NVARCHAR(200) = @Referencia;
    -- REPLACE por carácter: la función TRANSLATE exige un nivel de compatibilidad que una base restaurada puede no tener.
    DECLARE @i INT = 1;
    WHILE @i <= DATALENGTH(@Espacios) / 2
    BEGIN
        SET @Texto = REPLACE(@Texto COLLATE Latin1_General_100_BIN2, SUBSTRING(@Espacios, @i, 1), N' ');
        SET @i += 1;
    END;

    SET @Texto = REPLACE(@Texto COLLATE Latin1_General_100_BIN2, N' ', N' ' + @Marca);
    SET @Texto = REPLACE(@Texto COLLATE Latin1_General_100_BIN2, @Marca + N' ', N'');
    SET @Texto = REPLACE(@Texto COLLATE Latin1_General_100_BIN2, @Marca, N'');
    RETURN LTRIM(RTRIM(@Texto));
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_ReferenciaCobro_Emitir
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @IdMiembro BIGINT,
    @ExigirSocioExistente BIT = 1,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    IF @Ref IS NULL OR LEN(@Ref) = 0
    BEGIN
        THROW 50072, N'La referencia de operación es obligatoria.', 1;
    END;

    IF @IdMiembro IS NULL OR @IdMiembro <= 0
    BEGIN
        THROW 50072, N'El identificador del socio debe ser mayor a cero.', 1;
    END;

    -- Identidad: solo la de la sesión emitida por el servidor (migración 010); no se acepta un operador declarado.
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @OpUsuario NVARCHAR(50), @OpRol NVARCHAR(20), @OpClaveHash NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_RefCobroEmitir;

    BEGIN TRY
        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada del negocio.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @OpUsuario OUTPUT,
            @Rol = @OpRol OUTPUT,
            @ClaveHash = @OpClaveHash OUTPUT;

        IF @OpRol IS NULL OR @OpRol NOT IN (N'admin', N'recepcion')
        BEGIN
            THROW 50073, N'El rol del operador no permite registrar referencias de cobro.', 1;
        END;

        -- Orden consistente de bloqueos (Miembros -> Pagos -> ReferenciasCobroAnuladas -> ReferenciasCobroEmitidas)
        DECLARE @MiembroExiste BIT = 0;
        IF EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro)
            SET @MiembroExiste = 1;

        DECLARE @PagoId BIGINT = NULL;
        DECLARE @PagoMiembroId BIGINT = NULL;
        DECLARE @PagoRef NVARCHAR(64) = NULL;
        SELECT TOP (1) @PagoId = id, @PagoMiembroId = IdMiembro, @PagoRef = ReferenciaOperacion
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @PagoId IS NOT NULL
        BEGIN
            IF @PagoMiembroId IS NOT NULL
            BEGIN
                IF @PagoMiembroId <> @IdMiembro
                BEGIN
                    THROW 50075, N'La referencia de operación pertenece al cobro de otro socio.', 1;
                END;
            END
            ELSE
            BEGIN
                IF @MiembroExiste = 1
                BEGIN
                    THROW 50075, N'La referencia de operación pertenece al cobro de otro socio.', 1;
                END;

                DECLARE @PatronSocioPago NVARCHAR(60) = N'SocioId=' + CAST(@IdMiembro AS NVARCHAR(20)) + N';%';
                DECLARE @SegmentoRefPago NVARCHAR(140) = N'; Ref=' + dbo.fn_ReferenciaCobro_Canonica(@PagoRef) + N';';
                DECLARE @TotalAuditPago BIGINT = 0;
                DECLARE @CoincidenAuditPago BIGINT = 0;
                SELECT
                    @TotalAuditPago = COUNT_BIG(*),
                    @CoincidenAuditPago = ISNULL(SUM(CASE
                        WHEN resultado = N'EXITOSO'
                         AND detalle COLLATE Latin1_General_100_BIN2 LIKE @PatronSocioPago
                         AND CHARINDEX(@SegmentoRefPago COLLATE Latin1_General_100_BIN2, detalle + N';') > 0
                        THEN CAST(1 AS BIGINT)
                        ELSE CAST(0 AS BIGINT)
                    END), 0)
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N'COBRO_PLAN'
                  AND entidad = N'Pago'
                  AND entidadId = @PagoId;

                IF @TotalAuditPago <> 1 OR @CoincidenAuditPago <> 1
                BEGIN
                    THROW 50075, N'La referencia de operación pertenece al cobro de otro socio.', 1;
                END;
            END;

            SET @Estado = N'YA_PAGADA';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        DECLARE @AnulId BIGINT = NULL;
        DECLARE @AnulMiembroId BIGINT = NULL;
        SELECT TOP (1) @AnulId = id, @AnulMiembroId = IdMiembro
        FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @AnulId IS NOT NULL
        BEGIN
            IF @AnulMiembroId IS NULL OR @AnulMiembroId <> @IdMiembro
            BEGIN
                THROW 50076, N'La referencia de operación fue anulada para otro socio.', 1;
            END;

            SET @Estado = N'YA_ANULADA';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        DECLARE @EmitidoMiembroId BIGINT = NULL;
        SELECT TOP (1) @EmitidoMiembroId = IdMiembro
        FROM dbo.ReferenciasCobroEmitidas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoMiembroId IS NOT NULL
        BEGIN
            IF @EmitidoMiembroId <> @IdMiembro
            BEGIN
                THROW 50075, N'La referencia de operación pertenece a otro socio.', 1;
            END;

            SET @Estado = N'YA_EMITIDA';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        IF @MiembroExiste = 0
        BEGIN
            IF ISNULL(@ExigirSocioExistente, 1) = 1
            BEGIN
                THROW 50074, N'No se encontró el socio indicado para registrar la referencia de cobro.', 1;
            END;

            SET @Estado = N'SOCIO_NO_EXISTE';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
        VALUES (@Ref, @IdMiembro, @OperadorId, @OpUsuario);

        SET @Estado = N'EMITIDA';
        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_RefCobroEmitir;
        END;
        SET @Estado = NULL;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_ReferenciaCobro_Anular
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @IdMiembro BIGINT,
    @Motivo NVARCHAR(250),
    @IdAnulacion BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @IdAnulacion = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    IF @Ref IS NULL OR LEN(@Ref) = 0
    BEGIN
        THROW 50072, N'La referencia de operación es obligatoria.', 1;
    END;

    IF @IdMiembro IS NULL OR @IdMiembro <= 0
    BEGIN
        THROW 50072, N'El identificador del socio debe ser mayor a cero.', 1;
    END;

    DECLARE @MotivoLimpio NVARCHAR(250) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''), NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')));
    IF LEN(@MotivoLimpio) < 3
    BEGIN
        THROW 50072, N'Indica el motivo de la anulación (mínimo 3 caracteres).', 1;
    END;

    -- Identidad: solo la de la sesión emitida por el servidor (migración 010); no se acepta un operador declarado.
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @OpUsuario NVARCHAR(50), @OpRol NVARCHAR(20), @OpClaveHash NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_RefCobroAnular;

    BEGIN TRY
        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada del negocio.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @OpUsuario OUTPUT,
            @Rol = @OpRol OUTPUT,
            @ClaveHash = @OpClaveHash OUTPUT;

        IF @OpRol IS NULL OR @OpRol NOT IN (N'admin', N'recepcion')
        BEGIN
            THROW 50073, N'El rol del operador no permite anular referencias de cobro.', 1;
        END;

        -- 1. Serializar con cualquier cobro del mismo socio
        DECLARE @MiembroExiste BIT = 0;
        IF EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro)
            SET @MiembroExiste = 1;

        -- 2. Nunca anular una referencia ya pagada (lectura bloqueante válida bajo RCSI)
        DECLARE @PagoId BIGINT = NULL;
        DECLARE @PagoMiembroId BIGINT = NULL;
        DECLARE @PagoRef NVARCHAR(64) = NULL;
        SELECT TOP (1) @PagoId = id, @PagoMiembroId = IdMiembro, @PagoRef = ReferenciaOperacion
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @PagoId IS NOT NULL
        BEGIN
            IF @PagoMiembroId IS NOT NULL
            BEGIN
                IF @PagoMiembroId <> @IdMiembro
                BEGIN
                    THROW 50075, N'La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.', 1;
                END;
            END
            ELSE
            BEGIN
                IF @MiembroExiste = 1
                BEGIN
                    THROW 50075, N'La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.', 1;
                END;

                DECLARE @PatronSocioPago NVARCHAR(60) = N'SocioId=' + CAST(@IdMiembro AS NVARCHAR(20)) + N';%';
                DECLARE @SegmentoRefPago NVARCHAR(140) = N'; Ref=' + dbo.fn_ReferenciaCobro_Canonica(@PagoRef) + N';';
                DECLARE @TotalAuditPago BIGINT = 0;
                DECLARE @CoincidenAuditPago BIGINT = 0;
                SELECT
                    @TotalAuditPago = COUNT_BIG(*),
                    @CoincidenAuditPago = ISNULL(SUM(CASE
                        WHEN resultado = N'EXITOSO'
                         AND detalle COLLATE Latin1_General_100_BIN2 LIKE @PatronSocioPago
                         AND CHARINDEX(@SegmentoRefPago COLLATE Latin1_General_100_BIN2, detalle + N';') > 0
                        THEN CAST(1 AS BIGINT)
                        ELSE CAST(0 AS BIGINT)
                    END), 0)
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N'COBRO_PLAN'
                  AND entidad = N'Pago'
                  AND entidadId = @PagoId;

                IF @TotalAuditPago <> 1 OR @CoincidenAuditPago <> 1
                BEGIN
                    THROW 50075, N'La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.', 1;
                END;
            END;

            SET @Estado = N'YA_REGISTRADO';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        -- 3. ¿Ya anulada? (idempotente solo para el mismo socio)
        DECLARE @IdAnulPrev BIGINT = NULL;
        DECLARE @SocioAnulPrev BIGINT = NULL;
        SELECT TOP (1) @IdAnulPrev = id, @SocioAnulPrev = IdMiembro
        FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @IdAnulPrev IS NOT NULL
        BEGIN
            IF @SocioAnulPrev IS NULL OR @SocioAnulPrev <> @IdMiembro
            BEGIN
                THROW 50076, N'La referencia de operación fue anulada para otro socio.', 1;
            END;

            SET @IdAnulacion = @IdAnulPrev;
            SET @Estado = N'YA_ANULADA';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        -- 4. Titularidad en servidor: exigir emisión previa vinculada exactamente a este socio
        DECLARE @SocioEmitido BIGINT = NULL;
        SELECT TOP (1) @SocioEmitido = IdMiembro
        FROM dbo.ReferenciasCobroEmitidas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @SocioEmitido IS NULL
        BEGIN
            THROW 50077, N'La referencia de operación no está vinculada a este socio en el servidor y no puede anularse.', 1;
        END;

        IF @SocioEmitido <> @IdMiembro
        BEGIN
            THROW 50075, N'La referencia de operación pertenece a otro socio; no se anuló.', 1;
        END;

        -- 5. Registrar anulación y auditoría COBRO_ANULAR_REFERENCIA en la misma transacción
        INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
        VALUES (@Ref, @IdMiembro, @MotivoLimpio, @OperadorId, @OpUsuario);

        SET @IdAnulacion = CAST(SCOPE_IDENTITY() AS BIGINT);

        DECLARE @AhoraUtc DATETIME2(0) = CAST(SYSUTCDATETIME() AS DATETIME2(0));
        DECLARE @Detalle NVARCHAR(500) = LEFT(N'SocioId=' + CAST(@IdMiembro AS NVARCHAR(20)) + N'; Ref=' + @Ref, 500);
        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @OpUsuario, @OpRol, N'COBRO', N'COBRO_ANULAR_REFERENCIA', N'ReferenciaCobro', @IdAnulacion,
             @MotivoLimpio, @Detalle, N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N'ANULADA';
        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_RefCobroAnular;
        END;
        SET @IdAnulacion = NULL;
        SET @Estado = NULL;
        THROW;
    END CATCH;
END
GO


/*==========================================================
  TABLA: VersionHuellas (migración 011)
  - Una fila que cambia al registrar, reemplazar o eliminar una huella:
    cada puesto la compara para saber si su copia en memoria sigue vigente.
==========================================================*/

CREATE TABLE dbo.VersionHuellas
(
    id TINYINT NOT NULL
        CONSTRAINT PK_VersionHuellas PRIMARY KEY
        CONSTRAINT CK_VersionHuellas_Unica CHECK (id = 1),
    Version BIGINT NOT NULL
);
GO

INSERT INTO dbo.VersionHuellas (id, Version) VALUES (1, 1);
GO

CREATE OR ALTER TRIGGER dbo.TR_Miembros_VersionHuellas
ON dbo.Miembros
AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    -- Cubre cualquier vía (aplicación de cualquier puesto, importación o script). La tabla es del mismo dueño (dbo): el rol
    -- de la aplicación no necesita, ni tiene, permiso para escribirla.
    SET NOCOUNT ON;

    IF EXISTS (SELECT 1 FROM inserted) AND NOT UPDATE(huella)
        RETURN;

    IF EXISTS (SELECT 1 FROM inserted WHERE huella IS NOT NULL) OR EXISTS (SELECT 1 FROM deleted WHERE huella IS NOT NULL)
    BEGIN
        UPDATE dbo.VersionHuellas SET Version = Version + 1 WHERE id = 1;
        IF @@ROWCOUNT <> 1
        BEGIN
            THROW 50111, N'Falta la fila de dbo.VersionHuellas: vuelve a aplicar la migración 011 antes de cambiar huellas.', 1;
        END;
    END;
END
GO


/*==========================================================
  CONFIGURACIÓN Y LIMPIEZA DE SOCIOS (migración 013)
  - Plazo de limpieza y respaldo previo, solo con sesión de administrador.
==========================================================*/

CREATE OR ALTER PROCEDURE dbo.usp_Configuracion_FijarMesesLimpieza
    @TokenSesion VARBINARY(32),
    @Meses INT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Plazo, en meses con la membresía vencida, para proponer la limpieza de socios. Solo administración.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Anterior NVARCHAR(256);

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede cambiar la configuración.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Meses IS NULL OR @Meses NOT BETWEEN 3 AND 12
            THROW 50120, N'El plazo de limpieza debe estar entre 3 y 12 meses.', 1;

        SELECT @Anterior = Valor FROM dbo.ConfiguracionGimnasio WITH (UPDLOCK, HOLDLOCK) WHERE Clave = N'LimpiezaMesesVencido';

        IF @Anterior IS NULL
            INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'LimpiezaMesesVencido', CONVERT(NVARCHAR(10), @Meses));
        ELSE
            UPDATE dbo.ConfiguracionGimnasio
            SET Valor = CONVERT(NVARCHAR(10), @Meses), ActualizadoUtc = SYSUTCDATETIME()
            WHERE Clave = N'LimpiezaMesesVencido';

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (SYSUTCDATETIME(), @OperadorId, @Usuario, @Rol, N'CONFIGURACION', N'CONFIGURACION_EDITAR', N'Configuracion', NULL, NULL,
             N'LimpiezaMesesVencido: ' + ISNULL(@Anterior, N'12') + N' -> ' + CONVERT(NVARCHAR(10), @Meses), N'EXITOSO',
             CONVERT(CHAR(4), YEAR(SYSUTCDATETIME())) + '-Q' + CONVERT(CHAR(1), DATEPART(QUARTER, SYSUTCDATETIME())));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Limpieza_Respaldar
    @TokenSesion VARBINARY(32),
    @Archivo NVARCHAR(400) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Respaldo completo previo a una limpieza de socios, en la carpeta de respaldos de la instancia. La ruta la decide el servidor.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    SET @Archivo = NULL;

    IF @@TRANCOUNT > 0
        THROW 50121, N'El respaldo no puede ejecutarse dentro de una transacción.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede respaldar antes de una limpieza.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH;

    DECLARE @Carpeta NVARCHAR(260) = CONVERT(NVARCHAR(260), SERVERPROPERTY('InstanceDefaultBackupPath'));
    IF @Carpeta IS NULL OR LEN(@Carpeta) = 0
        THROW 50121, N'La instancia no tiene una carpeta de respaldos configurada.', 1;
    IF RIGHT(@Carpeta, 1) NOT IN (N'\', N'/')
        SET @Carpeta += N'\';

    DECLARE @Base SYSNAME = DB_NAME();
    DECLARE @Ruta NVARCHAR(400) = @Carpeta + @Base + N'_antes_limpieza_' + FORMAT(SYSDATETIME(), N'yyyyMMdd_HHmmss_fff') + N'.bak';

    BACKUP DATABASE @Base TO DISK = @Ruta WITH COPY_ONLY, CHECKSUM, STOP_ON_ERROR, INIT;
    SET @Archivo = @Ruta;
END
GO


/*==========================================================
  VENTAS DE PRODUCTOS (migraciones 016 y 017)
  - Catálogo de categorías y productos con precio, ventas con varios renglones y cancelación completa.
  - Las ventas, sus renglones y sus cancelaciones solo se añaden: nadie las modifica ni las borra.
  - Toda escritura pasa por un procedimiento que valida el token de la sesión: el catálogo solo administración;
    vender, recepción y administración; cancelar, solo administración.
==========================================================*/

CREATE TABLE dbo.CategoriasProducto
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_CategoriasProducto PRIMARY KEY,

    Nombre NVARCHAR(60) NOT NULL,

    Activa BIT NOT NULL
        CONSTRAINT DF_CategoriasProducto_Activa DEFAULT (1),

    CreadaUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_CategoriasProducto_CreadaUtc DEFAULT (SYSUTCDATETIME()),

    CONSTRAINT CK_CategoriasProducto_Nombre
        CHECK (LEN(LTRIM(RTRIM(Nombre))) >= 2)
);
GO

-- Dos categorías activas no pueden llamarse igual; una retirada no impide reutilizar su nombre.
CREATE UNIQUE NONCLUSTERED INDEX UX_CategoriasProducto_Nombre_Activa
    ON dbo.CategoriasProducto (Nombre)
    WHERE Activa = 1;
GO

CREATE TABLE dbo.Productos
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_Productos PRIMARY KEY,

    CategoriaId BIGINT NOT NULL
        CONSTRAINT FK_Productos_Categoria REFERENCES dbo.CategoriasProducto (id),

    Nombre NVARCHAR(100) NOT NULL,

    Precio DECIMAL(10,2) NOT NULL,

    Activo BIT NOT NULL
        CONSTRAINT DF_Productos_Activo DEFAULT (1),

    CreadoUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_Productos_CreadoUtc DEFAULT (SYSUTCDATETIME()),

    ActualizadoUtc DATETIME2(0) NULL,

    CONSTRAINT CK_Productos_Nombre
        CHECK (LEN(LTRIM(RTRIM(Nombre))) >= 2),

    CONSTRAINT CK_Productos_Precio_NoNegativo
        CHECK (Precio >= 0)
);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Productos_Nombre_Activo
    ON dbo.Productos (Nombre)
    WHERE Activo = 1;
GO

CREATE NONCLUSTERED INDEX IX_Productos_CategoriaId
    ON dbo.Productos (CategoriaId, Activo);
GO

CREATE TABLE dbo.Ventas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_Ventas PRIMARY KEY,

    Folio AS (
        CONVERT(
            NVARCHAR(32),
            N'VTA-' + CASE
                WHEN id < 1000000 THEN RIGHT(N'000000' + CAST(id AS NVARCHAR(20)), 6)
                ELSE CAST(id AS NVARCHAR(20))
            END
        )
    ) PERSISTED,

    -- Hora local del gimnasio puesta por el servidor; con ella cuentan Inicio y Pagos.
    FechaHora DATETIME NOT NULL,

    RegistradoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Ventas_RegistradoUtc DEFAULT (SYSUTCDATETIME()),

    Total DECIMAL(10,2) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_Ventas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    OperadorNombreHistorico NVARCHAR(120) NOT NULL,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    CONSTRAINT CK_Ventas_Total_NoNegativo
        CHECK (Total >= 0),

    CONSTRAINT CK_Ventas_MedioPago_NoVacio
        CHECK (LEN(LTRIM(RTRIM(MedioPago))) > 0),

    CONSTRAINT CK_Ventas_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Ventas_ReferenciaOperacion
    ON dbo.Ventas (ReferenciaOperacion);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Ventas_Folio
    ON dbo.Ventas (Folio);
GO

-- Totales por periodo de Inicio y Pagos
CREATE NONCLUSTERED INDEX IX_Ventas_FechaHora
    ON dbo.Ventas (FechaHora) INCLUDE (Total);
GO

-- Cada renglón guarda el nombre, la categoría y el precio del momento: editar el catálogo no cambia ventas anteriores.
CREATE TABLE dbo.VentasDetalle
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasDetalle PRIMARY KEY,

    VentaId BIGINT NOT NULL
        CONSTRAINT FK_VentasDetalle_Venta REFERENCES dbo.Ventas (id),

    Renglon INT NOT NULL,

    ProductoId BIGINT NOT NULL
        CONSTRAINT FK_VentasDetalle_Producto REFERENCES dbo.Productos (id),

    NombreHistorico NVARCHAR(100) NOT NULL,

    CategoriaHistorica NVARCHAR(60) NOT NULL,

    PrecioUnitario DECIMAL(10,2) NOT NULL,

    Cantidad INT NOT NULL,

    Importe DECIMAL(10,2) NOT NULL,

    CONSTRAINT UQ_VentasDetalle_Renglon UNIQUE (VentaId, Renglon),

    CONSTRAINT UQ_VentasDetalle_Producto UNIQUE (VentaId, ProductoId),

    CONSTRAINT CK_VentasDetalle_Cantidad
        CHECK (Cantidad BETWEEN 1 AND 999),

    CONSTRAINT CK_VentasDetalle_Precio_NoNegativo
        CHECK (PrecioUnitario >= 0),

    CONSTRAINT CK_VentasDetalle_Importe
        CHECK (Importe = PrecioUnitario * Cantidad)
);
GO

-- Cancelación completa de una venta. La venta se conserva; Inicio y Pagos restan su total el día de la cancelación.
CREATE TABLE dbo.VentasCanceladas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasCanceladas PRIMARY KEY,

    VentaId BIGINT NOT NULL
        CONSTRAINT FK_VentasCanceladas_Venta REFERENCES dbo.Ventas (id),

    Motivo NVARCHAR(250) NULL,

    FechaHora DATETIME NOT NULL,

    RegistradoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VentasCanceladas_RegistradoUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VentasCanceladas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    OperadorNombreHistorico NVARCHAR(120) NOT NULL,

    MedioPago NVARCHAR(40) NULL,

    Importe DECIMAL(10,2) NULL,

    ReferenciaOperacion NVARCHAR(64) NULL,

    CONSTRAINT UQ_VentasCanceladas_Venta UNIQUE (VentaId)
);
GO

CREATE NONCLUSTERED INDEX IX_VentasCanceladas_FechaHora
    ON dbo.VentasCanceladas (FechaHora) INCLUDE (VentaId);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_VentasCanceladas_ReferenciaOperacion
    ON dbo.VentasCanceladas (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;
GO

-- Devolución completa de un cobro de membresía por el mismo medio de pago (migración 020).
-- El cobro original en dbo.Pagos se conserva; Inicio y Pagos restan lo devuelto el día de la devolución.
CREATE TABLE dbo.PagosDevoluciones
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_PagosDevoluciones PRIMARY KEY,

    PagoId BIGINT NOT NULL
        CONSTRAINT FK_PagosDevoluciones_Pago REFERENCES dbo.Pagos (id),

    Folio AS (
        CONVERT(
            NVARCHAR(32),
            N'DEV-' + CASE
                WHEN id < 1000000 THEN RIGHT(N'000000' + CAST(id AS NVARCHAR(20)), 6)
                ELSE CAST(id AS NVARCHAR(20))
            END
        )
    ) PERSISTED,

    Importe DECIMAL(10,2) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    Motivo NVARCHAR(250) NOT NULL,

    -- Hora local del gimnasio puesta por el servidor; con ella cuentan Inicio y Pagos.
    FechaHora DATETIME NOT NULL,

    DiaRegistro DATE NOT NULL,

    RegistradoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_PagosDevoluciones_RegistradoUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_PagosDevoluciones_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    OperadorNombreHistorico NVARCHAR(120) NOT NULL,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    VigenciaRestaurada BIT NOT NULL,

    EstadoMiembroAnterior NVARCHAR(20) NULL,

    EstadoMiembroNuevo NVARCHAR(20) NULL,

    VigenciaDetalle NVARCHAR(200) NULL,

    CONSTRAINT UQ_PagosDevoluciones_Pago UNIQUE (PagoId),

    CONSTRAINT UQ_PagosDevoluciones_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_PagosDevoluciones_Importe_NoNegativo
        CHECK (Importe >= 0),

    CONSTRAINT CK_PagosDevoluciones_MedioPago_NoVacio
        CHECK (LEN(LTRIM(RTRIM(MedioPago))) > 0),

    CONSTRAINT CK_PagosDevoluciones_Motivo_NoVacio
        CHECK (LEN(LTRIM(RTRIM(Motivo))) >= 3),

    CONSTRAINT CK_PagosDevoluciones_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_PagosDevoluciones_Folio
    ON dbo.PagosDevoluciones (Folio);
GO

CREATE NONCLUSTERED INDEX IX_PagosDevoluciones_FechaHora
    ON dbo.PagosDevoluciones (FechaHora) INCLUDE (PagoId, Importe);
GO

-- Intentos de venta abandonados sin saber si llegaron a registrarse: su referencia ya no puede registrar ninguna venta.
CREATE TABLE dbo.VentasReferenciasAnuladas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasReferenciasAnuladas PRIMARY KEY,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    AnuladaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VentasReferenciasAnuladas_AnuladaUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VentasReferenciasAnuladas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    CONSTRAINT UQ_VentasReferenciasAnuladas_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_VentasReferenciasAnuladas_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);
GO

-- Cada venta se anuncia aquí antes de cobrarla. Sin venta ni anulación, el intento quedó sin resolver.
CREATE TABLE dbo.VentasReferenciasEmitidas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasReferenciasEmitidas PRIMARY KEY,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    EmitidaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VentasReferenciasEmitidas_EmitidaUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VentasReferenciasEmitidas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    -- Instalación de la aplicación que la emitió. El nombre del equipo (HOST_NAME) solo se muestra: puede repetirse o cambiar.
    PuestoId UNIQUEIDENTIFIER NOT NULL,

    Puesto NVARCHAR(128) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    -- <r n="1" p="ProductoId" c="Cantidad" precio="Precio que vio el operador"/> por producto
    Renglones XML NOT NULL,

    -- Productos y cantidades, sin orden ni precios: dos ventas iguales tienen el mismo
    ContenidoHash BINARY(32) NOT NULL,

    CONSTRAINT UQ_VentasReferenciasEmitidas_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_VentasReferenciasEmitidas_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);
GO

CREATE NONCLUSTERED INDEX IX_VentasReferenciasEmitidas_EmitidaUtc
    ON dbo.VentasReferenciasEmitidas (EmitidaUtc);
GO

CREATE NONCLUSTERED INDEX IX_VentasReferenciasEmitidas_ContenidoHash
    ON dbo.VentasReferenciasEmitidas (ContenidoHash);
GO

-- Ninguna venta se guarda sin haberse emitido antes, venga del procedimiento que venga.
ALTER TABLE dbo.Ventas ADD CONSTRAINT FK_Ventas_ReferenciaEmitida
    FOREIGN KEY (ReferenciaOperacion) REFERENCES dbo.VentasReferenciasEmitidas (ReferenciaOperacion);
GO

CREATE OR ALTER VIEW dbo.vw_Ingresos
AS
    -- Única fuente de los ingresos de Inicio y Pagos: membresías, visitas, productos y, en negativo, las devoluciones de
    -- membresías y las ventas canceladas el día en que se hacen (no cambia lo ya reportado de días anteriores).
    SELECT N'MEMBRESIA' AS Origen, p.id AS OrigenId, p.Fecha AS Fecha, p.Monto AS Importe
    FROM dbo.Pagos AS p
    UNION ALL
    SELECT N'MEMBRESIA_DEVUELTA', d.PagoId, d.FechaHora, -d.Importe
    FROM dbo.PagosDevoluciones AS d
    UNION ALL
    SELECT N'VISITA', v.id, v.fecha, v.precio
    FROM dbo.Visitas AS v
    UNION ALL
    SELECT N'PRODUCTO', s.id, s.FechaHora, s.Total
    FROM dbo.Ventas AS s
    UNION ALL
    SELECT N'PRODUCTO_CANCELADO', c.VentaId, c.FechaHora, -s.Total
    FROM dbo.VentasCanceladas AS c
    INNER JOIN dbo.Ventas AS s ON s.id = c.VentaId;
GO

CREATE OR ALTER PROCEDURE dbo.usp_CategoriaProducto_Guardar
    @TokenSesion VARBINARY(32),
    @Id BIGINT = NULL,
    @Nombre NVARCHAR(60),
    @IdResultado BIGINT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Alta (@Id NULL) o cambio de nombre de una categoría de productos. Solo administración.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Limpio NVARCHAR(60) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Nombre, N''), NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')));
    DECLARE @Anterior NVARCHAR(60), @Activa BIT, @Detalle NVARCHAR(500);
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();
    SET @IdResultado = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede cambiar el catálogo de productos.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF LEN(@Limpio) < 2
            THROW 50150, N'El nombre de la categoría debe tener al menos 2 caracteres.', 1;

        IF @Id IS NOT NULL
        BEGIN
            SELECT @Anterior = Nombre, @Activa = Activa
            FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
            WHERE id = @Id;

            IF @Anterior IS NULL
                THROW 50151, N'La categoría ya no existe.', 1;
        END;

        IF EXISTS (SELECT 1 FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
                   WHERE Activa = 1 AND Nombre = @Limpio AND (@Id IS NULL OR id <> @Id))
            THROW 50155, N'Ya hay una categoría activa con ese nombre.', 1;

        IF @Id IS NULL
        BEGIN
            INSERT INTO dbo.CategoriasProducto (Nombre) VALUES (@Limpio);
            SET @IdResultado = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @Detalle = N'Nombre=' + @Limpio;
        END
        ELSE
        BEGIN
            SET @IdResultado = @Id;
            IF @Anterior COLLATE Latin1_General_100_BIN2 = @Limpio
            BEGIN
                COMMIT TRANSACTION;
                RETURN;
            END;

            UPDATE dbo.CategoriasProducto SET Nombre = @Limpio WHERE id = @Id;
            SET @Detalle = N'Nombre: ' + @Anterior + N' -> ' + @Limpio;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N'VENTA', CASE WHEN @Id IS NULL THEN N'CATEGORIA_CREAR' ELSE N'CATEGORIA_EDITAR' END,
             N'CategoriaProducto', @IdResultado, NULL, LEFT(@Detalle, 500), N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @IdResultado = NULL;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_CategoriaProducto_CambiarEstado
    @TokenSesion VARBINARY(32),
    @Id BIGINT,
    @Activa BIT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Retira o reactiva una categoría; nunca se borra. No se retira mientras tenga productos activos. Solo administración.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Nombre NVARCHAR(60), @Actual BIT, @ConProductos INT;
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede cambiar el catálogo de productos.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Activa IS NULL
            THROW 50150, N'Indica si la categoría queda activa o retirada.', 1;

        SELECT @Nombre = Nombre, @Actual = Activa
        FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Id;

        IF @Nombre IS NULL
            THROW 50151, N'La categoría ya no existe.', 1;

        IF @Actual = @Activa
        BEGIN
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @Activa = 0
        BEGIN
            SELECT @ConProductos = COUNT(*) FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK) WHERE CategoriaId = @Id AND Activo = 1;
            IF @ConProductos > 0
            BEGIN
                DECLARE @Mensaje NVARCHAR(300) = N'No se puede retirar la categoría: tiene ' + CAST(@ConProductos AS NVARCHAR(10)) +
                    N' producto(s) activo(s). Retíralos o pásalos a otra categoría antes.';
                THROW 50154, @Mensaje, 1;
            END;
        END
        ELSE IF EXISTS (SELECT 1 FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK) WHERE Activa = 1 AND Nombre = @Nombre AND id <> @Id)
            THROW 50155, N'Ya hay una categoría activa con ese nombre.', 1;

        UPDATE dbo.CategoriasProducto SET Activa = @Activa WHERE id = @Id;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N'VENTA', CASE WHEN @Activa = 1 THEN N'CATEGORIA_REACTIVAR' ELSE N'CATEGORIA_RETIRAR' END,
             N'CategoriaProducto', @Id, NULL, LEFT(N'Nombre=' + @Nombre, 500), N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Producto_Guardar
    @TokenSesion VARBINARY(32),
    @Id BIGINT = NULL,
    @CategoriaId BIGINT,
    @Nombre NVARCHAR(100),
    @Precio DECIMAL(10,2),
    @IdResultado BIGINT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Alta (@Id NULL) o edición de un producto: nombre, categoría y precio. Solo administración.
    -- Las ventas ya registradas conservan el nombre, la categoría y el precio que tenían.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Limpio NVARCHAR(100) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Nombre, N''), NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')));
    DECLARE @Categoria NVARCHAR(60), @CategoriaActiva BIT;
    DECLARE @NombreAnt NVARCHAR(100), @CategoriaAnt BIGINT, @PrecioAnt DECIMAL(10,2), @Activo BIT, @CategoriaAntNombre NVARCHAR(60);
    DECLARE @Detalle NVARCHAR(500);
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();
    SET @IdResultado = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede cambiar el catálogo de productos.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF LEN(@Limpio) < 2
            THROW 50150, N'El nombre del producto debe tener al menos 2 caracteres.', 1;

        IF @Precio IS NULL OR @Precio < 0
            THROW 50150, N'El precio del producto no puede ser negativo.', 1;

        -- Orden de bloqueo: categoría y después producto, el mismo que al retirar una categoría.
        SELECT @Categoria = Nombre, @CategoriaActiva = Activa
        FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @CategoriaId;

        IF @Categoria IS NULL
            THROW 50151, N'La categoría ya no existe.', 1;

        IF @Id IS NOT NULL
        BEGIN
            SELECT @NombreAnt = p.Nombre, @CategoriaAnt = p.CategoriaId, @PrecioAnt = p.Precio, @Activo = p.Activo, @CategoriaAntNombre = c.Nombre
            FROM dbo.Productos AS p WITH (UPDLOCK, HOLDLOCK)
            INNER JOIN dbo.CategoriasProducto AS c ON c.id = p.CategoriaId
            WHERE p.id = @Id;

            IF @NombreAnt IS NULL
                THROW 50151, N'El producto ya no existe.', 1;
        END;

        IF @CategoriaActiva = 0 AND (@Id IS NULL OR @Activo = 1)
            THROW 50150, N'La categoría está retirada: elige una categoría activa.', 1;

        IF (@Id IS NULL OR @Activo = 1)
            AND EXISTS (SELECT 1 FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK) WHERE Activo = 1 AND Nombre = @Limpio AND (@Id IS NULL OR id <> @Id))
            THROW 50155, N'Ya hay un producto activo con ese nombre.', 1;

        IF @Id IS NULL
        BEGIN
            INSERT INTO dbo.Productos (CategoriaId, Nombre, Precio) VALUES (@CategoriaId, @Limpio, @Precio);
            SET @IdResultado = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @Detalle = N'Nombre=' + @Limpio + N'; Categoria=' + @Categoria + N'; Precio=' + CONVERT(NVARCHAR(20), @Precio);
        END
        ELSE
        BEGIN
            SET @IdResultado = @Id;
            IF @NombreAnt COLLATE Latin1_General_100_BIN2 = @Limpio AND @CategoriaAnt = @CategoriaId AND @PrecioAnt = @Precio
            BEGIN
                COMMIT TRANSACTION;
                RETURN;
            END;

            UPDATE dbo.Productos
            SET Nombre = @Limpio, CategoriaId = @CategoriaId, Precio = @Precio, ActualizadoUtc = @AhoraUtc
            WHERE id = @Id;

            SET @Detalle = N'Producto=' + @Limpio
                + CASE WHEN @PrecioAnt <> @Precio THEN N'; Precio: ' + CONVERT(NVARCHAR(20), @PrecioAnt) + N' -> ' + CONVERT(NVARCHAR(20), @Precio) ELSE N'' END
                + CASE WHEN @NombreAnt COLLATE Latin1_General_100_BIN2 <> @Limpio THEN N'; Nombre: ' + @NombreAnt + N' -> ' + @Limpio ELSE N'' END
                + CASE WHEN @CategoriaAnt <> @CategoriaId THEN N'; Categoria: ' + @CategoriaAntNombre + N' -> ' + @Categoria ELSE N'' END;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N'VENTA', CASE WHEN @Id IS NULL THEN N'PRODUCTO_CREAR' ELSE N'PRODUCTO_EDITAR' END,
             N'Producto', @IdResultado, NULL, LEFT(@Detalle, 500), N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @IdResultado = NULL;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Producto_CambiarEstado
    @TokenSesion VARBINARY(32),
    @Id BIGINT,
    @Activo BIT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Retira o reactiva un producto; nunca se borra y sigue visible en las ventas anteriores. Solo administración.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @CategoriaId BIGINT, @CategoriaActiva BIT, @Nombre NVARCHAR(100), @Actual BIT;
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede cambiar el catálogo de productos.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Activo IS NULL
            THROW 50150, N'Indica si el producto queda activo o retirado.', 1;

        -- Orden de bloqueo: categoría y después producto.
        SELECT @CategoriaId = CategoriaId FROM dbo.Productos WHERE id = @Id;
        SELECT @CategoriaActiva = Activa FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK) WHERE id = @CategoriaId;

        SELECT @Nombre = Nombre, @Actual = Activo, @CategoriaId = CategoriaId
        FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Id;

        IF @Nombre IS NULL
            THROW 50151, N'El producto ya no existe.', 1;

        IF @Actual = @Activo
        BEGIN
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @Activo = 1
        BEGIN
            IF ISNULL(@CategoriaActiva, 0) = 0 OR NOT EXISTS (SELECT 1 FROM dbo.CategoriasProducto WHERE id = @CategoriaId AND Activa = 1)
                THROW 50150, N'Su categoría está retirada: reactívala o pasa el producto a otra categoría antes.', 1;

            IF EXISTS (SELECT 1 FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK) WHERE Activo = 1 AND Nombre = @Nombre AND id <> @Id)
                THROW 50155, N'Ya hay un producto activo con ese nombre.', 1;
        END;

        UPDATE dbo.Productos SET Activo = @Activo, ActualizadoUtc = @AhoraUtc WHERE id = @Id;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N'VENTA', CASE WHEN @Activo = 1 THEN N'PRODUCTO_REACTIVAR' ELSE N'PRODUCTO_RETIRAR' END,
             N'Producto', @Id, NULL, LEFT(N'Nombre=' + @Nombre, 500), N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Venta_EmitirReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @MedioPago NVARCHAR(40),
    @Renglones XML,
    @PuestoId UNIQUEIDENTIFIER,
    @UltimaEmisionVista BIGINT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Deja constancia de una venta antes de cobrarla: quién, cuándo, en qué puesto y qué productos. Recepción y administración.
    -- No cobra nada. Si la aplicación se cierra sin saber el resultado, una referencia emitida sin venta ni anulación permite
    -- reconocer el intento al volver a abrirla. Repetirla con el mismo contenido no hace nada más; con otro se rechaza (50153).
    -- @UltimaEmisionVista: MAX(id) entre las ventas iguales al consultar lo que se mostró al operador (0 sin ninguna). Si después apareció otra venta igual,
    -- registrada o en curso, se rechaza (50159) para que la vea antes de cobrar.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @Medio NVARCHAR(40) = LTRIM(RTRIM(@MedioPago));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @EmitidoMedio NVARCHAR(40), @Emitidos XML, @Contenido XML, @ContenidoHash BINARY(32), @Recurso NVARCHAR(255), @Bloqueo INT;
    DECLARE @Pedido TABLE (Renglon INT NOT NULL PRIMARY KEY, ProductoId BIGINT NULL, Cantidad INT NULL, PrecioVisto DECIMAL(10,2) NULL);

    IF @Ref IS NULL OR LEN(@Ref) = 0
        THROW 50150, N'La referencia de operación es obligatoria.', 1;

    IF @Medio IS NULL OR LEN(@Medio) = 0
        THROW 50150, N'Elige el medio de pago.', 1;

    INSERT INTO @Pedido (Renglon, ProductoId, Cantidad, PrecioVisto)
    SELECT r.value('@n', 'INT'), r.value('@p', 'BIGINT'), r.value('@c', 'INT'), r.value('@precio', 'DECIMAL(10,2)')
    FROM @Renglones.nodes('/r') AS x(r);

    IF (SELECT COUNT(*) FROM @Pedido) NOT BETWEEN 1 AND 50
        THROW 50150, N'La venta debe tener entre 1 y 50 productos distintos.', 1;

    IF EXISTS (SELECT 1 FROM @Pedido WHERE ProductoId IS NULL OR ProductoId <= 0 OR Cantidad IS NULL OR Cantidad NOT BETWEEN 1 AND 999)
        THROW 50150, N'Cada producto de la venta debe tener una cantidad de 1 a 999.', 1;

    IF (SELECT COUNT(DISTINCT ProductoId) FROM @Pedido) <> (SELECT COUNT(*) FROM @Pedido)
        THROW 50150, N'Un producto aparece dos veces en la venta: junta sus cantidades en un solo renglón.', 1;

    IF @PuestoId IS NULL OR @UltimaEmisionVista IS NULL
        THROW 50150, N'Falta el puesto o lo que se mostró al operador antes de confirmar la venta.', 1;

    SELECT @ContenidoHash = HASHBYTES('SHA2_256', STRING_AGG(CONCAT(ProductoId, N':', Cantidad), N',') WITHIN GROUP (ORDER BY ProductoId)) FROM @Pedido;
    SET @Contenido = (SELECT Renglon AS [@n], ProductoId AS [@p], Cantidad AS [@c], PrecioVisto AS [@precio]
                      FROM @Pedido ORDER BY Renglon FOR XML PATH('r'), TYPE);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la venta.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50157, N'El rol del operador no permite vender productos.', 1;

        -- Las ventas iguales, de una en una: sus id se confirman en orden y @UltimaEmisionVista separa las que el operador vio de las
        -- posteriores. Solo espera quien vende lo mismo; por eso las lecturas de abajo tampoco tocan filas de otras ventas.
        SET @Recurso = N'Venta:' + CONVERT(NVARCHAR(64), @ContenidoHash, 2);
        EXEC @Bloqueo = sp_getapplock @Resource = @Recurso, @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
        IF @Bloqueo < 0
            THROW 50160, N'Otra venta igual se está preparando y el servidor dejó de esperar. La venta no se envió a cobrar: vuelve a intentarlo.', 1;

        SELECT @EmitidoMedio = MedioPago, @Emitidos = Renglones
        FROM dbo.VentasReferenciasEmitidas
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoMedio IS NULL
        BEGIN
            IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasEmitidas AS e WITH (FORCESEEK (IX_VentasReferenciasEmitidas_ContenidoHash (ContenidoHash)))
                       WHERE e.id > @UltimaEmisionVista AND e.ContenidoHash = @ContenidoHash
                         AND NOT EXISTS (SELECT 1 FROM dbo.VentasReferenciasAnuladas AS a WITH (FORCESEEK) WHERE a.ReferenciaOperacion = e.ReferenciaOperacion))
                THROW 50159, N'Mientras se confirmaba esta venta se empezó otra igual. No se cobró nada: revísala antes de cobrar.', 1;

            INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, EmitidaUtc, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones, ContenidoHash)
            VALUES (@Ref, SYSUTCDATETIME(), @OperadorId, @Usuario, @PuestoId, ISNULL(HOST_NAME(), N''), @Medio, @Contenido, @ContenidoHash);
        END
        ELSE IF @EmitidoMedio COLLATE Latin1_General_100_BIN2 <> @Medio
            OR CONVERT(NVARCHAR(MAX), @Emitidos) COLLATE Latin1_General_100_BIN2 <> CONVERT(NVARCHAR(MAX), @Contenido)
            THROW 50153, N'La referencia de operación ya se emitió para otra venta con distinto contenido. No se cobró nada.', 1;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupados los datos de la sesión o una venta igual y el servidor dejó de esperar. La venta no se envió a cobrar: vuelve a intentarlo.', 1;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Venta_Registrar
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @MedioPago NVARCHAR(40),
    @Renglones XML,
    @TotalEsperado DECIMAL(10,2),
    @VentaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Registra una venta de productos: cabecera, renglones y auditoría en una sola transacción. Recepción y administración.
    -- @Renglones: <r n="1" p="ProductoId" c="Cantidad" precio="Precio que vio el operador"/> por producto.
    -- El total lo calcula el servidor con los precios vigentes. Si un precio cambió o un producto ya no se vende desde que se
    -- mostró, se rechaza (50152) sin cobrar nada. La hora la pone el servidor.
    -- Reintentar con la misma referencia devuelve la venta original (YA_REGISTRADA); con otro contenido se rechaza (50153).
    -- La referencia tiene que haberse emitido antes con dbo.usp_Venta_EmitirReferencia (50158), hace menos de 12 horas,
    -- y no estar anulada (50156).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VentaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @Medio NVARCHAR(40) = LTRIM(RTRIM(@MedioPago));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Existente BIGINT, @ExistenteOperador BIGINT, @ExistenteMedio NVARCHAR(40);
    DECLARE @EmitidoMedio NVARCHAR(40), @Emitidos XML, @EmitidaUtc DATETIME2(3);
    DECLARE @Total DECIMAL(18,2), @NombreOperador NVARCHAR(120), @Zona NVARCHAR(128), @Folio NVARCHAR(32);
    DECLARE @AhoraUtc DATETIME2(3), @AhoraLocal DATETIME;
    DECLARE @Pedido TABLE (Renglon INT NOT NULL PRIMARY KEY, ProductoId BIGINT NULL, Cantidad INT NULL, PrecioVisto DECIMAL(10,2) NULL);
    DECLARE @Vigente TABLE (ProductoId BIGINT NOT NULL PRIMARY KEY, Nombre NVARCHAR(100) NOT NULL, Categoria NVARCHAR(60) NOT NULL,
                            Precio DECIMAL(10,2) NOT NULL, Disponible BIT NOT NULL);
    DECLARE @Insertada TABLE (id BIGINT NOT NULL);

    IF @Ref IS NULL OR LEN(@Ref) = 0
        THROW 50150, N'La referencia de operación es obligatoria.', 1;

    IF @Medio IS NULL OR LEN(@Medio) = 0
        THROW 50150, N'Elige el medio de pago.', 1;

    INSERT INTO @Pedido (Renglon, ProductoId, Cantidad, PrecioVisto)
    SELECT r.value('@n', 'INT'), r.value('@p', 'BIGINT'), r.value('@c', 'INT'), r.value('@precio', 'DECIMAL(10,2)')
    FROM @Renglones.nodes('/r') AS x(r);

    IF (SELECT COUNT(*) FROM @Pedido) NOT BETWEEN 1 AND 50
        THROW 50150, N'La venta debe tener entre 1 y 50 productos distintos.', 1;

    IF EXISTS (SELECT 1 FROM @Pedido WHERE ProductoId IS NULL OR ProductoId <= 0 OR Cantidad IS NULL OR Cantidad NOT BETWEEN 1 AND 999)
        THROW 50150, N'Cada producto de la venta debe tener una cantidad de 1 a 999.', 1;

    IF (SELECT COUNT(DISTINCT ProductoId) FROM @Pedido) <> (SELECT COUNT(*) FROM @Pedido)
        THROW 50150, N'Un producto aparece dos veces en la venta: junta sus cantidades en un solo renglón.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la venta.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50157, N'El rol del operador no permite vender productos.', 1;

        -- Reintento de la misma venta: se devuelve la original sin cobrar otra vez.
        -- FORCESEEK: siempre el bloqueo del índice de la referencia, el mismo que toma dbo.usp_Venta_AnularReferencia. Si el
        -- plan recorriera la tabla, los bloqueos podrían no coincidir.
        SELECT @Existente = id, @ExistenteOperador = OperadorId, @ExistenteMedio = MedioPago
        FROM dbo.Ventas WITH (FORCESEEK (UX_Ventas_ReferenciaOperacion (ReferenciaOperacion)), UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Existente IS NOT NULL
        BEGIN
            IF @ExistenteOperador <> @OperadorId
                OR @ExistenteMedio COLLATE Latin1_General_100_BIN2 <> @Medio
                OR EXISTS (SELECT ProductoId, Cantidad FROM @Pedido
                           EXCEPT SELECT ProductoId, Cantidad FROM dbo.VentasDetalle WHERE VentaId = @Existente)
                OR EXISTS (SELECT ProductoId, Cantidad FROM dbo.VentasDetalle WHERE VentaId = @Existente
                           EXCEPT SELECT ProductoId, Cantidad FROM @Pedido)
                THROW 50153, N'La referencia de operación ya se usó en otra venta con distinto contenido. No se cobró nada.', 1;

            SET @VentaId = @Existente;
            SET @Estado = N'YA_REGISTRADA';
            COMMIT TRANSACTION;
            RETURN;
        END;

        -- El operador abandonó este intento sin saber su resultado: ya no puede registrarse.
        IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
            THROW 50156, N'Este intento de venta se anuló y ya no puede registrarse. Revisa la venta y vuelve a cobrar.', 1;

        -- Sin emisión, un cierre inesperado no dejaría rastro de este intento en el servidor: no se cobra.
        SELECT @EmitidoMedio = MedioPago, @Emitidos = Renglones, @EmitidaUtc = EmitidaUtc
        FROM dbo.VentasReferenciasEmitidas
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoMedio IS NULL
            THROW 50158, N'La aplicación de este puesto es de una versión anterior a la base de datos y no puede vender productos sin riesgo de cobrarlos dos veces. Actualízala.', 1;

        IF @EmitidoMedio COLLATE Latin1_General_100_BIN2 <> @Medio
            OR EXISTS (SELECT ProductoId, Cantidad FROM @Pedido
                       EXCEPT SELECT r.value('@p', 'BIGINT'), r.value('@c', 'INT') FROM @Emitidos.nodes('/r') AS x(r))
            OR EXISTS (SELECT r.value('@p', 'BIGINT'), r.value('@c', 'INT') FROM @Emitidos.nodes('/r') AS x(r)
                       EXCEPT SELECT ProductoId, Cantidad FROM @Pedido)
            THROW 50153, N'La referencia de operación se emitió para otra venta con distinto contenido. No se cobró nada.', 1;

        -- Precios y disponibilidad vigentes. El bloqueo hace esperar a quien edite estos productos hasta el COMMIT.
        INSERT INTO @Vigente (ProductoId, Nombre, Categoria, Precio, Disponible)
        SELECT p.id, p.Nombre, c.Nombre, p.Precio, CASE WHEN p.Activo = 1 AND c.Activa = 1 THEN 1 ELSE 0 END
        FROM dbo.Productos AS p WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN dbo.CategoriasProducto AS c ON c.id = p.CategoriaId
        WHERE p.id IN (SELECT ProductoId FROM @Pedido);

        SELECT @Total = SUM(CAST(v.Precio AS DECIMAL(18,2)) * pe.Cantidad)
        FROM @Pedido AS pe
        INNER JOIN @Vigente AS v ON v.ProductoId = pe.ProductoId;

        IF EXISTS (SELECT 1 FROM @Pedido AS pe LEFT JOIN @Vigente AS v ON v.ProductoId = pe.ProductoId
                   WHERE v.ProductoId IS NULL OR v.Disponible = 0 OR pe.PrecioVisto IS NULL OR pe.PrecioVisto <> v.Precio)
            OR @TotalEsperado IS NULL OR @Total IS NULL OR @TotalEsperado <> @Total
            THROW 50152, N'El catálogo cambió desde que se mostró la venta: un precio es distinto o un producto ya no está a la venta. Revisa el total y confirma de nuevo. No se cobró nada.', 1;

        IF @Total > 99999999.99
            THROW 50150, N'El total de la venta es demasiado alto.', 1;

        SELECT @NombreOperador = nombreCompleto FROM dbo.Operadores WHERE id = @OperadorId;

        -- Hora local del gimnasio: con la zona configurada en el servidor (ZonaHorariaGimnasio) o, sin ella, la del servidor SQL.
        SET @AhoraUtc = SYSUTCDATETIME();
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        -- A las 12 horas la aplicación deja de mostrar el intento como sin resolver: desde entonces tampoco puede registrarse. Se
        -- comprueba aquí, después de esperar los bloqueos.
        IF @EmitidaUtc <= DATEADD(HOUR, -12, SYSUTCDATETIME())
            THROW 50156, N'Este intento de venta se empezó hace más de 12 horas y ya no puede registrarse. Revisa la venta y vuelve a cobrar.', 1;

        INSERT INTO dbo.Ventas
            (FechaHora, RegistradoUtc, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES
            (@AhoraLocal, @AhoraUtc, @Total, @Medio, @OperadorId, @Usuario, ISNULL(NULLIF(LTRIM(RTRIM(@NombreOperador)), N''), @Usuario), @Ref);

        SELECT @VentaId = id FROM @Insertada;

        INSERT INTO dbo.VentasDetalle (VentaId, Renglon, ProductoId, NombreHistorico, CategoriaHistorica, PrecioUnitario, Cantidad, Importe)
        SELECT @VentaId, ROW_NUMBER() OVER (ORDER BY pe.Renglon), pe.ProductoId, v.Nombre, v.Categoria, v.Precio, pe.Cantidad, v.Precio * pe.Cantidad
        FROM @Pedido AS pe
        INNER JOIN @Vigente AS v ON v.ProductoId = pe.ProductoId;

        SELECT @Folio = Folio FROM dbo.Ventas WHERE id = @VentaId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'VENTA', N'VENTA_REGISTRAR', N'Venta', @VentaId, NULL,
             LEFT(N'Folio=' + @Folio + N'; Total=' + CONVERT(NVARCHAR(20), CAST(@Total AS DECIMAL(10,2))) + N' MXN; Medio=' + @Medio +
                  N'; Productos=' + CAST((SELECT COUNT(*) FROM @Pedido) AS NVARCHAR(10)) + N'; Ref=' + @Ref, 500),
             N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N'REGISTRADA';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VentaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupados los datos de la venta y el servidor dejó de esperar. Verifica su estado antes de cobrar otra.', 1;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Venta_AnularReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @PuestoId UNIQUEIDENTIFIER = NULL,
    @VentaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Anula un intento de venta cuyo resultado se desconoce, antes de abandonarlo. Recepción y administración.
    -- Con el mismo bloqueo por referencia que dbo.usp_Venta_Registrar: o la venta ya está registrada (YA_REGISTRADA, con su
    -- @VentaId, y no se anula nada) o la referencia queda anulada y un intento que siga en curso se rechazará (50156).
    -- La emitida por otro puesto (@PuestoId) hace menos de 5 minutos no se anula (50161): puede estar cobrándola ahora.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VentaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @AnulacionId BIGINT, @AhoraUtc DATETIME2(3);

    IF @Ref IS NULL OR LEN(@Ref) = 0
        THROW 50150, N'La referencia de operación es obligatoria.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50157, N'El rol del operador no permite vender productos.', 1;

        SELECT @VentaId = id
        FROM dbo.Ventas WITH (FORCESEEK (UX_Ventas_ReferenciaOperacion (ReferenciaOperacion)), UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @VentaId IS NOT NULL
        BEGIN
            SET @Estado = N'YA_REGISTRADA';
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
        BEGIN
            SET @Estado = N'YA_ANULADA';
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasEmitidas
                   WHERE ReferenciaOperacion = @Ref AND EmitidaUtc > DATEADD(MINUTE, -5, SYSUTCDATETIME())
                     AND (@PuestoId IS NULL OR PuestoId <> @PuestoId))
            THROW 50161, N'Otro puesto empezó esta venta hace menos de 5 minutos y puede estar cobrándola. No se anuló: espera e inténtalo de nuevo.', 1;

        SET @AhoraUtc = SYSUTCDATETIME();
        INSERT INTO dbo.VentasReferenciasAnuladas (ReferenciaOperacion, AnuladaUtc, OperadorId, OperadorUsuario)
        VALUES (@Ref, @AhoraUtc, @OperadorId, @Usuario);
        SET @AnulacionId = CAST(SCOPE_IDENTITY() AS BIGINT);

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'VENTA', N'VENTA_ANULAR_REFERENCIA', N'ReferenciaVenta', @AnulacionId, NULL,
             LEFT(N'Ref=' + @Ref, 500), N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N'ANULADA';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VentaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupado este intento de venta y el servidor dejó de esperar. No se anuló: vuelve a intentarlo.', 1;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Venta_Cancelar
    @TokenSesion VARBINARY(32),
    @VentaId BIGINT,
    @Motivo NVARCHAR(250) = NULL,
    @Estado NVARCHAR(30) = NULL OUTPUT,
    @ReferenciaOperacion NVARCHAR(64) = NULL,
    @ExigirMotivo BIT = 0
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Cancela/devuelve una venta completa por el mismo medio de pago hasta 7 días naturales después. La venta se conserva. Solo administración.
    -- Sin @ReferenciaOperacion (Ventas -> Historial): repetirla devuelve YA_CANCELADA y el motivo es opcional (salvo @ExigirMotivo = 1).
    -- Con @ReferenciaOperacion (Configuración -> Devoluciones): repetir con la misma referencia es idempotente (YA_CANCELADA);
    -- intentar devolver de nuevo con otra referencia se rechaza (50164), y reutilizar una referencia en otra venta se rechaza (50163).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @Estado = NULL;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Folio NVARCHAR(32), @Total DECIMAL(10,2), @MedioPago NVARCHAR(40), @FechaVenta DATETIME, @NombreOperador NVARCHAR(120), @Zona NVARCHAR(128);
    DECLARE @AhoraUtc DATETIME2(3), @AhoraLocal DATETIME;
    DECLARE @CancelacionExistenteId BIGINT, @RefExistente NVARCHAR(64);
    DECLARE @MotivoLimpio NVARCHAR(250) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''), NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' '))), N'');
    DECLARE @Ref NVARCHAR(64) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@ReferenciaOperacion, N''), NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' '))), N'');

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede cancelar ventas.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        SELECT @Folio = Folio, @Total = Total, @MedioPago = MedioPago, @FechaVenta = FechaHora
        FROM dbo.Ventas WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @VentaId;

        IF @Folio IS NULL
            THROW 50151, N'La venta no existe.', 1;

        SELECT @CancelacionExistenteId = id, @RefExistente = ReferenciaOperacion
        FROM dbo.VentasCanceladas WITH (UPDLOCK, HOLDLOCK)
        WHERE VentaId = @VentaId;

        IF @CancelacionExistenteId IS NOT NULL
        BEGIN
            IF @Ref IS NULL OR (@RefExistente IS NOT NULL AND @RefExistente COLLATE Latin1_General_100_BIN2 = @Ref)
            BEGIN
                SET @Estado = N'YA_CANCELADA';
                COMMIT TRANSACTION;
                RETURN;
            END;

            THROW 50164, N'Esta venta ya fue cancelada o devuelta anteriormente. No se registró ninguna segunda devolución.', 1;
        END;

        IF @Ref IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.VentasCanceladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
            THROW 50163, N'La referencia de operación ya se usó en la devolución de otra venta. No se registró nada.', 1;

        IF ISNULL(@ExigirMotivo, 0) = 1 AND (@MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 3)
            THROW 50150, N'Escribe el motivo de la devolución (al menos 3 caracteres).', 1;

        SET @AhoraUtc = SYSUTCDATETIME();
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        IF DATEDIFF(DAY, CONVERT(DATE, @FechaVenta), CONVERT(DATE, @AhoraLocal)) > 7
            THROW 50162, N'La venta supera el plazo máximo de 7 días naturales para devolución o cancelación.', 1;

        SELECT @NombreOperador = nombreCompleto FROM dbo.Operadores WHERE id = @OperadorId;

        INSERT INTO dbo.VentasCanceladas
            (VentaId, Motivo, FechaHora, RegistradoUtc, OperadorId, OperadorUsuario, OperadorNombreHistorico, MedioPago, Importe, ReferenciaOperacion)
        VALUES
            (@VentaId, @MotivoLimpio, @AhoraLocal, @AhoraUtc, @OperadorId, @Usuario,
             ISNULL(NULLIF(LTRIM(RTRIM(@NombreOperador)), N''), @Usuario), @MedioPago, @Total, @Ref);

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'VENTA', N'VENTA_CANCELAR', N'Venta', @VentaId, @MotivoLimpio,
             LEFT(N'Folio=' + @Folio + N'; Total=' + CONVERT(NVARCHAR(20), @Total) + N' MXN; MedioPago=' + @MedioPago +
                  CASE WHEN @Ref IS NOT NULL THEN N'; Ref=' + @Ref ELSE N'' END, 500), N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N'CANCELADA';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupada la venta y el servidor dejó de esperar. No se canceló: vuelve a intentarlo.', 1;
        IF ERROR_NUMBER() IN (2601, 2627) AND @Ref IS NOT NULL
            THROW 50163, N'Esta venta o esta referencia de devolución ya se registró en otra operación. Verifica su estado antes de repetir.', 1;
        THROW;
    END CATCH;
END
GO


/*==========================================================
  DATOS DE COBRO PARA LA CAJA (migración 018, Docs/CIERRE_CAJA.md)
  - Hora y día de registro, vigencia previa de cada cobro, medio y operador de las visitas, y sus intentos.
==========================================================*/

CREATE FUNCTION dbo.fn_DiaGimnasio()
RETURNS DATE
AS
BEGIN
    -- Día del gimnasio ahora mismo: con ZonaHorariaGimnasio o, sin ella, el del servidor. La misma regla que las ventas y FechaCobro.
    -- No se puede alterar mientras la use un DEFAULT: por eso la migración solo la crea si falta.
    DECLARE @Zona NVARCHAR(128) = (SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio');
    IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
        RETURN CONVERT(DATE, CAST(SYSUTCDATETIME() AS DATETIMEOFFSET) AT TIME ZONE @Zona);
    RETURN CONVERT(DATE, SYSDATETIME());
END
GO

-- Cada visita se anuncia aquí antes de cobrarla. Sin visita ni anulación, el intento quedó sin resolver.
CREATE TABLE dbo.VisitasReferencias
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VisitasReferencias PRIMARY KEY,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    Nombre NVARCHAR(100) NOT NULL,

    Fecha DATETIME NOT NULL,

    Precio DECIMAL(10,2) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VisitasReferencias_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    -- Instalación de la aplicación que la emitió. El nombre del equipo solo se muestra: puede repetirse o cambiar.
    InstalacionId UNIQUEIDENTIFIER NOT NULL,

    Equipo NVARCHAR(128) NOT NULL,

    EmitidaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VisitasReferencias_EmitidaUtc DEFAULT (SYSUTCDATETIME()),

    AnuladaUtc DATETIME2(3) NULL,

    AnuladaPorId BIGINT NULL
        CONSTRAINT FK_VisitasReferencias_AnuladaPor REFERENCES dbo.Operadores (id),

    CONSTRAINT UQ_VisitasReferencias_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_VisitasReferencias_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),

    CONSTRAINT CK_VisitasReferencias_Precio_NoNegativo
        CHECK (Precio >= 0)
);
GO

CREATE NONCLUSTERED INDEX IX_VisitasReferencias_Instalacion
    ON dbo.VisitasReferencias (InstalacionId, EmitidaUtc);
GO

-- Lo que hará falta para deshacer un cobro. Los pagos existentes quedan sin hora ni día de registro y con VigenciaPreviaGuardada = 0
-- («no se sabe»). Sin FK: es una copia y sobrevive a la limpieza del socio.
ALTER TABLE dbo.Pagos ADD
    RegistradoUtc DATETIME2(3) NULL
        CONSTRAINT DF_Pagos_RegistradoUtc DEFAULT (SYSUTCDATETIME()),
    DiaRegistro DATE NULL
        CONSTRAINT DF_Pagos_DiaRegistro DEFAULT (dbo.fn_DiaGimnasio()),
    VigenciaInicioPrevia DATETIME NULL,
    VigenciaFinPrevia DATETIME NULL,
    IdMembresiaPrevia BIGINT NULL,
    VigenciaPagoIdPrevio BIGINT NULL,
    VigenciaPreviaGuardada BIT NOT NULL
        CONSTRAINT DF_Pagos_VigenciaPreviaGuardada DEFAULT (0);
GO

-- Pago que dio la vigencia actual. NULL: no consta.
ALTER TABLE dbo.Miembros ADD VigenciaPagoId BIGINT NULL;
GO

-- NULL en las visitas anteriores y en las que cobre una versión anterior de la aplicación.
ALTER TABLE dbo.Visitas ADD
    RegistradoUtc DATETIME2(3) NULL
        CONSTRAINT DF_Visitas_RegistradoUtc DEFAULT (SYSUTCDATETIME()),
    DiaRegistro DATE NULL
        CONSTRAINT DF_Visitas_DiaRegistro DEFAULT (dbo.fn_DiaGimnasio()),
    MedioPago NVARCHAR(40) NULL,
    OperadorId BIGINT NULL
        CONSTRAINT FK_Visitas_Operador REFERENCES dbo.Operadores (id),
    OperadorUsuario NVARCHAR(50) NULL,
    ReferenciaOperacion NVARCHAR(64) NULL
        CONSTRAINT FK_Visitas_Referencia REFERENCES dbo.VisitasReferencias (ReferenciaOperacion);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Visitas_ReferenciaOperacion
    ON dbo.Visitas (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;
GO

CREATE OR ALTER TRIGGER dbo.TR_Miembros_VigenciaPago
ON dbo.Miembros
AFTER UPDATE
AS
BEGIN
    -- VigenciaPagoId dice qué pago dio la vigencia actual. Si cambian el inicio, el fin, el plan o el propio vínculo, solo se conserva
    -- cuando se asigna en ese mismo UPDATE y señala un pago del socio que dio justo esa vigencia. Cualquier otra vía (una aplicación
    -- anterior, un script) lo deja en NULL: no consta.
    SET NOCOUNT ON;

    -- También corta la recursión del UPDATE de abajo si la base tiene RECURSIVE_TRIGGERS activado.
    IF NOT EXISTS (SELECT 1 FROM inserted WHERE VigenciaPagoId IS NOT NULL)
        RETURN;

    -- EXCEPT compara también los NULL.
    UPDATE m
    SET VigenciaPagoId = NULL
    FROM dbo.Miembros AS m
    INNER JOIN inserted AS i ON i.id = m.id
    INNER JOIN deleted AS d ON d.id = i.id
    WHERE i.VigenciaPagoId IS NOT NULL
      AND EXISTS (SELECT i.fechaInicio, i.fechaFin, i.idMembresia, i.VigenciaPagoId
                  EXCEPT SELECT d.fechaInicio, d.fechaFin, d.idMembresia, d.VigenciaPagoId)
      AND (i.VigenciaPagoId = d.VigenciaPagoId
           OR NOT EXISTS (SELECT 1 FROM dbo.Pagos AS p
                          WHERE p.id = i.VigenciaPagoId
                            AND p.IdMiembro = i.id
                            AND p.AplicaVigencia = 1
                            AND p.VigenciaInicioHistorico = i.fechaInicio
                            AND p.VigenciaFinHistorico = i.fechaFin
                            AND p.IdMembresia = i.idMembresia));
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Visita_EmitirReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @Nombre NVARCHAR(100),
    @Precio DECIMAL(10,2),
    @Fecha DATETIME,
    @MedioPago NVARCHAR(40),
    @InstalacionId UNIQUEIDENTIFIER,
    @UltimaIgualVista BIGINT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Guarda el intento antes de cobrar la visita, sin cobrarla. Recepción y administración; con una fecha que no es la del día, solo
    -- administración (50176). Repetirla con el mismo contenido no hace nada más, tampoco pasada la medianoche; con otro se rechaza (50171).
    -- Una instalación tiene un solo intento sin resolver a la vez (50174). @UltimaIgualVista: id de la última visita igual que vio el
    -- operador (0 sin ninguna); si después se registró otra, se rechaza (50175) para que la vea antes de cobrar.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @NombreLimpio NVARCHAR(100) = LTRIM(RTRIM(@Nombre));
    DECLARE @Medio NVARCHAR(40) = LTRIM(RTRIM(@MedioPago));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Recurso NVARCHAR(255), @Bloqueo INT;
    DECLARE @EmitidoNombre NVARCHAR(100), @EmitidoPrecio DECIMAL(10,2), @EmitidaFecha DATETIME, @EmitidoMedio NVARCHAR(40);

    IF @Ref IS NULL OR LEN(@Ref) = 0 OR @InstalacionId IS NULL OR @UltimaIgualVista IS NULL
        THROW 50170, N'Falta la referencia, la instalación o lo que se mostró al operador antes de cobrar la visita.', 1;

    IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) = 0 OR @Fecha IS NULL OR @Precio IS NULL OR @Precio < 0
        THROW 50170, N'La visita necesita un nombre, una fecha y un precio que no sea negativo.', 1;

    IF @Medio IS NULL OR LEN(@Medio) = 0
        THROW 50170, N'Elige el medio de pago.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la visita.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50178, N'El rol del operador no permite cobrar visitas.', 1;

        -- Dos ventanas de la misma instalación, de una en una: la segunda ve el intento de la primera.
        SET @Recurso = N'Visita:' + CONVERT(NVARCHAR(36), @InstalacionId);
        EXEC @Bloqueo = sp_getapplock @Resource = @Recurso, @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
        IF @Bloqueo < 0
            THROW 50160, N'Otra ventana está preparando una visita y el servidor dejó de esperar. No se cobró nada: vuelve a intentarlo.', 1;

        SELECT @EmitidoNombre = Nombre, @EmitidoPrecio = Precio, @EmitidaFecha = Fecha, @EmitidoMedio = MedioPago
        FROM dbo.VisitasReferencias
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoNombre IS NOT NULL
        BEGIN
            IF @EmitidoNombre COLLATE Latin1_General_100_BIN2 <> @NombreLimpio
                OR @EmitidoMedio COLLATE Latin1_General_100_BIN2 <> @Medio
                OR @EmitidoPrecio <> @Precio
                OR @EmitidaFecha <> @Fecha
                THROW 50171, N'La referencia de operación ya se emitió para otra visita. No se cobró nada.', 1;

            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @Rol <> N'admin' AND CONVERT(DATE, @Fecha) <> dbo.fn_DiaGimnasio()
            THROW 50176, N'Solo un administrador puede cobrar una visita con otra fecha. No se cobró nada.', 1;

        IF EXISTS (SELECT 1 FROM dbo.VisitasReferencias AS r
                   WHERE r.InstalacionId = @InstalacionId
                     AND r.AnuladaUtc IS NULL
                     AND r.EmitidaUtc > DATEADD(HOUR, -12, SYSUTCDATETIME())
                     AND NOT EXISTS (SELECT 1 FROM dbo.Visitas AS v WHERE v.ReferenciaOperacion = r.ReferenciaOperacion))
            THROW 50174, N'En este puesto quedó otra visita sin resolver. No se cobró nada: resuélvela antes de cobrar otra.', 1;

        -- READCOMMITTEDLOCK: también con READ_COMMITTED_SNAPSHOT espera a una visita igual que se esté registrando.
        IF EXISTS (SELECT 1 FROM dbo.Visitas AS v WITH (READCOMMITTEDLOCK)
                   WHERE v.id > @UltimaIgualVista
                     AND v.nombre = @NombreLimpio
                     AND v.precio = @Precio
                     AND v.RegistradoUtc > DATEADD(HOUR, -12, SYSUTCDATETIME()))
            THROW 50175, N'Mientras se confirmaba esta visita se registró otra igual. No se cobró nada: revísala antes de cobrar.', 1;

        INSERT INTO dbo.VisitasReferencias (ReferenciaOperacion, Nombre, Fecha, Precio, MedioPago, OperadorId, OperadorUsuario, InstalacionId, Equipo)
        VALUES (@Ref, @NombreLimpio, @Fecha, @Precio, @Medio, @OperadorId, @Usuario, @InstalacionId, ISNULL(HOST_NAME(), N''));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupados los datos de la visita y el servidor dejó de esperar. No se cobró nada: vuelve a intentarlo.', 1;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Visita_Registrar
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @InstalacionId UNIQUEIDENTIFIER,
    @VisitaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Registra la visita emitida con dbo.usp_Visita_EmitirReferencia y su auditoría en una sola transacción. Recepción y administración.
    -- Los datos salen de la referencia: también la fecha autorizada y el operador que la emitió, aunque la complete otro u otro día. La
    -- auditoría guarda a quien la ejecuta. Si la visita ya existe la devuelve (YA_REGISTRADA), sin límite de tiempo y sin cobrar otra vez.
    -- Si no, rechaza una referencia sin emitir (50172), anulada o de hace más de 12 horas (50173), o de otra instalación durante sus
    -- primeros 5 minutos (50177): puede estar cobrándola.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VisitaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Nombre NVARCHAR(100), @Fecha DATETIME, @Precio DECIMAL(10,2), @Medio NVARCHAR(40), @CobroId BIGINT, @CobroUsuario NVARCHAR(50);
    DECLARE @Instalacion UNIQUEIDENTIFIER, @EmitidaUtc DATETIME2(3), @AnuladaUtc DATETIME2(3), @AhoraUtc DATETIME2(3);
    DECLARE @Insertada TABLE (id BIGINT NOT NULL);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la visita.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50178, N'El rol del operador no permite cobrar visitas.', 1;

        -- La fila de la referencia ordena los reintentos y la anulación: quien espera aquí ve después lo que hizo el otro.
        SELECT @Nombre = Nombre, @Fecha = Fecha, @Precio = Precio, @Medio = MedioPago, @CobroId = OperadorId, @CobroUsuario = OperadorUsuario,
               @Instalacion = InstalacionId, @EmitidaUtc = EmitidaUtc, @AnuladaUtc = AnuladaUtc
        FROM dbo.VisitasReferencias WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Nombre IS NULL
            THROW 50172, N'Esta visita no se preparó antes de cobrarla. No se cobró nada: vuelve a capturarla.', 1;

        SELECT @VisitaId = id FROM dbo.Visitas WHERE ReferenciaOperacion = @Ref;
        IF @VisitaId IS NOT NULL
        BEGIN
            SET @Estado = N'YA_REGISTRADA';
            COMMIT TRANSACTION;
            RETURN;
        END;

        SET @AhoraUtc = SYSUTCDATETIME();
        IF @AnuladaUtc IS NOT NULL
            THROW 50173, N'Este intento se anuló y ya no puede registrarse. No se cobró nada: vuelve a capturar la visita.', 1;

        IF @EmitidaUtc <= DATEADD(HOUR, -12, @AhoraUtc)
            THROW 50173, N'Este intento se empezó hace más de 12 horas y ya no puede registrarse. No se cobró nada: vuelve a capturar la visita.', 1;

        IF @EmitidaUtc > DATEADD(MINUTE, -5, @AhoraUtc) AND (@InstalacionId IS NULL OR @InstalacionId <> @Instalacion)
            THROW 50177, N'Otro puesto empezó esta visita hace menos de 5 minutos y puede estar cobrándola. Espera e inténtalo de nuevo.', 1;

        INSERT INTO dbo.Visitas (nombre, fecha, precio, MedioPago, OperadorId, OperadorUsuario, ReferenciaOperacion)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES (@Nombre, @Fecha, @Precio, @Medio, @CobroId, @CobroUsuario, @Ref);

        SELECT @VisitaId = id FROM @Insertada;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'COBRO', N'COBRO_VISITA', N'Visita', @VisitaId, NULL,
             LEFT(N'Monto=' + CONVERT(NVARCHAR(20), @Precio) + N' MXN; Fecha=' + CONVERT(NCHAR(10), @Fecha, 23) + N'; MedioPago=' + @Medio +
                  N'; Cobro=' + @CobroUsuario + N'; Ref=' + @Ref, 500),
             N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N'REGISTRADA';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VisitaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupados los datos de la visita y el servidor dejó de esperar. Verifica su estado antes de cobrar otra.', 1;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Visita_AnularReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @InstalacionId UNIQUEIDENTIFIER,
    @VisitaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Anula un intento de visita cuyo resultado se desconoce, antes de abandonarlo. Recepción y administración.
    -- Con el mismo bloqueo que dbo.usp_Visita_Registrar: o la visita ya está registrada (YA_REGISTRADA, con su @VisitaId, y no se anula
    -- nada) o queda anulada y un intento que siga en curso se rechazará (50173). Repetirla no hace nada más.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VisitaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Id BIGINT, @Instalacion UNIQUEIDENTIFIER, @EmitidaUtc DATETIME2(3), @AnuladaUtc DATETIME2(3), @AhoraUtc DATETIME2(3);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la visita.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50178, N'El rol del operador no permite cobrar visitas.', 1;

        SELECT @Id = id, @Instalacion = InstalacionId, @EmitidaUtc = EmitidaUtc, @AnuladaUtc = AnuladaUtc
        FROM dbo.VisitasReferencias WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Id IS NULL
            THROW 50172, N'Ese intento de visita no existe. No se anuló nada.', 1;

        SELECT @VisitaId = id FROM dbo.Visitas WHERE ReferenciaOperacion = @Ref;
        IF @VisitaId IS NOT NULL
        BEGIN
            SET @Estado = N'YA_REGISTRADA';
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @AnuladaUtc IS NULL
        BEGIN
            SET @AhoraUtc = SYSUTCDATETIME();
            IF @EmitidaUtc > DATEADD(MINUTE, -5, @AhoraUtc) AND (@InstalacionId IS NULL OR @InstalacionId <> @Instalacion)
                THROW 50177, N'Otro puesto empezó esta visita hace menos de 5 minutos y puede estar cobrándola. No se anuló: espera e inténtalo de nuevo.', 1;

            UPDATE dbo.VisitasReferencias SET AnuladaUtc = @AhoraUtc, AnuladaPorId = @OperadorId WHERE id = @Id;

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'COBRO', N'VISITA_ANULAR_REFERENCIA', N'ReferenciaVisita', @Id, NULL,
                 LEFT(N'Ref=' + @Ref, 500), N'EXITOSO',
                 CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));
        END;

        SET @Estado = N'ANULADA';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VisitaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupado este intento de visita y el servidor dejó de esperar. No se anuló: vuelve a intentarlo.', 1;
        THROW;
    END CATCH;
END
GO


/*==========================================================
  DEVOLUCIONES DE MEMBRESÍAS (migración 020, #139)
  - Solo administración; plazo de 7 días; mismo medio de pago; restaura vigencia previa o exige confirmación expresa.
==========================================================*/

CREATE OR ALTER PROCEDURE dbo.usp_Pago_Devolver
    @TokenSesion VARBINARY(32),
    @PagoId BIGINT,
    @Motivo NVARCHAR(250),
    @ReferenciaOperacion NVARCHAR(64),
    @ConfirmarSinRestaurarVigencia BIT = 0,
    @DevolucionId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT,
    @VigenciaRestaurada BIT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Devuelve un cobro de membresía completo por el mismo medio de pago. Solo administración.
    -- El cobro original en dbo.Pagos se conserva intacto; la devolución queda en dbo.PagosDevoluciones y auditada.
    -- Reglas: plazo máximo 7 días naturales; sin cobros posteriores vigentes del socio; restaura la vigencia previa si consta
    -- (migración 018) o exige confirmación expresa sin tocar la vigencia si no consta.
    -- Idempotente por @ReferenciaOperacion sobre el mismo @PagoId (YA_DEVUELTO); un segundo intento con otra referencia se rechaza (50182).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @DevolucionId = NULL;
    SET @Estado = NULL;
    SET @VigenciaRestaurada = NULL;

    DECLARE @Ref NVARCHAR(64) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@ReferenciaOperacion, N''), NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' '))), N'');
    DECLARE @MotivoLimpio NVARCHAR(250) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''), NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' '))), N'');
    DECLARE @Confirmar BIT = ISNULL(@ConfirmarSinRestaurarVigencia, 0);

    IF @PagoId IS NULL OR @PagoId <= 0
        THROW 50180, N'Selecciona un cobro de membresía válido para devolver.', 1;

    IF @Ref IS NULL
        THROW 50180, N'La referencia de operación es obligatoria.', 1;

    IF @MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 3
        THROW 50180, N'Escribe el motivo de la devolución (al menos 3 caracteres).', 1;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @IdMiembroInicial BIGINT, @IdMiembro BIGINT, @IdMembresia BIGINT;
    DECLARE @FechaPago DATETIME, @DiaRegistro DATE, @Monto DECIMAL(10,2), @MedioPago NVARCHAR(40), @FolioPago NVARCHAR(32);
    DECLARE @AplicaVigencia BIT, @VigenciaPreviaGuardada BIT;
    DECLARE @VigenciaInicioPrevia DATETIME, @VigenciaFinPrevia DATETIME, @IdMembresiaPrevia BIGINT, @VigenciaPagoIdPrevio BIGINT;
    DECLARE @MiembroExiste BIT = 0, @MiembroEstadoAnterior NVARCHAR(20) = NULL, @MiembroEstadoNuevo NVARCHAR(20) = NULL;
    DECLARE @MiembroVigenciaPagoId BIGINT = NULL;
    DECLARE @DevIdExistente BIGINT, @DevRefExistente NVARCHAR(64), @DevVigExistente BIT, @DevFolioExistente NVARCHAR(32), @DevUsuarioExistente NVARCHAR(50), @DevFechaExistente DATETIME;
    DECLARE @PosteriorId BIGINT, @PosteriorFolio NVARCHAR(32), @PosteriorFecha DATETIME;
    DECLARE @AhoraUtc DATETIME2(3), @AhoraLocal DATETIME, @Hoy DATE, @DiaBase DATE, @Zona NVARCHAR(128);
    DECLARE @VigenciaPagoIdRestaurar BIGINT, @VigenciaDetalle NVARCHAR(200), @NombreOperador NVARCHAR(120), @FolioDevolucion NVARCHAR(32);
    DECLARE @Mensaje NVARCHAR(400);
    DECLARE @Insertada TABLE (id BIGINT NOT NULL);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- 1. Primero la sesión (Operadores -> SesionesOperador), antes de bloquear tablas de negocio.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'Solo un administrador con sesión vigente puede devolver cobros de membresía.',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        -- 2. Orden canónico de bloqueos: Miembros antes que Pagos (igual que RegistrarPago y LimpiezaSocios).
        SELECT @IdMiembroInicial = IdMiembro FROM dbo.Pagos WHERE id = @PagoId;
        IF @IdMiembroInicial IS NOT NULL
        BEGIN
            SELECT @MiembroExiste = 1,
                   @MiembroEstadoAnterior = estado,
                   @MiembroVigenciaPagoId = VigenciaPagoId
            FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK)
            WHERE id = @IdMiembroInicial;
        END;

        SELECT @IdMiembro = IdMiembro,
               @IdMembresia = IdMembresia,
               @FechaPago = Fecha,
               @DiaRegistro = DiaRegistro,
               @Monto = Monto,
               @MedioPago = MedioPago,
               @FolioPago = FolioComprobante,
               @AplicaVigencia = AplicaVigencia,
               @VigenciaPreviaGuardada = VigenciaPreviaGuardada,
               @VigenciaInicioPrevia = VigenciaInicioPrevia,
               @VigenciaFinPrevia = VigenciaFinPrevia,
               @IdMembresiaPrevia = IdMembresiaPrevia,
               @VigenciaPagoIdPrevio = VigenciaPagoIdPrevio
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @PagoId;

        IF @FechaPago IS NULL
            THROW 50181, N'El cobro de membresía no existe.', 1;

        IF @IdMiembro IS NULL
        BEGIN
            SET @MiembroExiste = 0;
            SET @MiembroEstadoAnterior = NULL;
            SET @MiembroVigenciaPagoId = NULL;
        END
        ELSE IF @IdMiembro <> ISNULL(@IdMiembroInicial, -1)
        BEGIN
            SET @MiembroExiste = 0;
            SELECT @MiembroExiste = 1,
                   @MiembroEstadoAnterior = estado,
                   @MiembroVigenciaPagoId = VigenciaPagoId
            FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK)
            WHERE id = @IdMiembro;
        END;

        -- 3. Idempotencia y protección contra doble devolución (antes del plazo: un reintento tras medianoche conserva su resultado).
        SELECT @DevIdExistente = id,
               @DevRefExistente = ReferenciaOperacion,
               @DevVigExistente = VigenciaRestaurada,
               @DevFolioExistente = Folio,
               @DevUsuarioExistente = OperadorUsuario,
               @DevFechaExistente = FechaHora
        FROM dbo.PagosDevoluciones WITH (UPDLOCK, HOLDLOCK)
        WHERE PagoId = @PagoId;

        IF @DevIdExistente IS NOT NULL
        BEGIN
            IF @DevRefExistente COLLATE Latin1_General_100_BIN2 = @Ref
            BEGIN
                SET @DevolucionId = @DevIdExistente;
                SET @Estado = N'YA_DEVUELTO';
                SET @VigenciaRestaurada = @DevVigExistente;
                COMMIT TRANSACTION;
                RETURN;
            END;

            SET @Mensaje = N'Este cobro ya fue devuelto (' + @DevFolioExistente + N', el ' + CONVERT(NCHAR(10), @DevFechaExistente, 103) +
                N' por ' + @DevUsuarioExistente + N'). No se registró ninguna segunda devolución.';
            THROW 50182, @Mensaje, 1;
        END;

        IF EXISTS (SELECT 1 FROM dbo.PagosDevoluciones WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
            THROW 50182, N'La referencia de operación ya se usó en la devolución de otro cobro. No se registró nada.', 1;

        -- 4. Mismo medio de pago obligatorio.
        SET @MedioPago = NULLIF(LTRIM(RTRIM(@MedioPago)), N'');
        IF @MedioPago IS NULL
            THROW 50183, N'Este cobro no tiene medio de pago registrado y no puede devolverse.', 1;

        -- 5. Plazo máximo de 7 días naturales en la hora del gimnasio (incluido el séptimo día).
        SET @AhoraUtc = SYSUTCDATETIME();
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        SET @Hoy = CONVERT(DATE, @AhoraLocal);
        SET @DiaBase = COALESCE(@DiaRegistro, CONVERT(DATE, @FechaPago));
        IF DATEDIFF(DAY, @DiaBase, @Hoy) > 7
            THROW 50184, N'El cobro supera el plazo máximo de 7 días naturales para devolución. No se devolvió nada.', 1;

        -- 6. Efecto sobre la vigencia del socio.
        SET @MiembroEstadoNuevo = @MiembroEstadoAnterior;
        IF ISNULL(@AplicaVigencia, 1) = 0
        BEGIN
            SET @VigenciaRestaurada = 0;
            SET @VigenciaDetalle = N'Pago sin efecto en vigencia';
        END
        ELSE IF @IdMiembro IS NULL OR @MiembroExiste = 0
        BEGIN
            SET @VigenciaRestaurada = 0;
            SET @VigenciaDetalle = N'Socio eliminado; solo se devolvió el importe';
        END
        ELSE
        BEGIN
            -- Cobro posterior vigente del mismo socio: siempre bloquea, incluso con confirmación expresa.
            SELECT TOP (1)
                   @PosteriorId = p2.id,
                   @PosteriorFolio = p2.FolioComprobante,
                   @PosteriorFecha = p2.Fecha
            FROM dbo.Pagos AS p2 WITH (READCOMMITTEDLOCK)
            WHERE p2.IdMiembro = @IdMiembro
              AND p2.id > @PagoId
              AND ISNULL(p2.AplicaVigencia, 1) = 1
              AND NOT EXISTS (SELECT 1 FROM dbo.PagosDevoluciones AS d2 WHERE d2.PagoId = p2.id)
            ORDER BY p2.id DESC;

            IF @PosteriorId IS NOT NULL
            BEGIN
                SET @Mensaje = N'No se puede devolver este cobro porque el socio tiene un cobro posterior vigente (' +
                    COALESCE(@PosteriorFolio, N'#' + CAST(@PosteriorId AS NVARCHAR(20))) + N' del ' +
                    CONVERT(NCHAR(10), @PosteriorFecha, 103) + N'). Devuelve primero el cobro más reciente.';
                THROW 50185, @Mensaje, 1;
            END;

            IF @VigenciaPreviaGuardada = 1 AND @MiembroVigenciaPagoId = @PagoId
            BEGIN
                SET @VigenciaPagoIdRestaurar = @VigenciaPagoIdPrevio;
                IF @VigenciaPagoIdRestaurar IS NOT NULL
                    AND EXISTS (SELECT 1 FROM dbo.PagosDevoluciones WHERE PagoId = @VigenciaPagoIdRestaurar)
                    SET @VigenciaPagoIdRestaurar = NULL;

                IF @IdMembresiaPrevia IS NOT NULL
                    AND @VigenciaFinPrevia IS NOT NULL
                    AND (@VigenciaInicioPrevia IS NULL OR CONVERT(DATE, @VigenciaInicioPrevia) <= @Hoy)
                    AND CONVERT(DATE, @VigenciaFinPrevia) >= @Hoy
                    SET @MiembroEstadoNuevo = N'Activo';
                ELSE
                    SET @MiembroEstadoNuevo = N'Inactivo';

                UPDATE dbo.Miembros
                SET fechaInicio = @VigenciaInicioPrevia,
                    fechaFin = @VigenciaFinPrevia,
                    idMembresia = @IdMembresiaPrevia,
                    VigenciaPagoId = @VigenciaPagoIdRestaurar,
                    estado = @MiembroEstadoNuevo
                WHERE id = @IdMiembro;

                SET @VigenciaRestaurada = 1;
                SET @VigenciaDetalle = CASE
                    WHEN @VigenciaFinPrevia IS NOT NULL THEN N'Restaurada hasta ' + CONVERT(NCHAR(10), @VigenciaFinPrevia, 103) + N' (' + @MiembroEstadoNuevo + N')'
                    ELSE N'Sin vigencia previa (Inactivo)'
                END;
            END
            ELSE
            BEGIN
                IF @Confirmar = 0
                BEGIN
                    IF @VigenciaPreviaGuardada = 0
                        THROW 50186, N'Este cobro no tiene vigencia previa registrada (anterior a la migración 018 o cobrado con una versión anterior). Requiere confirmación expresa para devolver el importe sin modificar la vigencia del socio.', 1;
                    ELSE
                        THROW 50186, N'La vigencia actual del socio ya no corresponde a este cobro (fue modificada fuera de la aplicación). Requiere confirmación expresa para devolver el importe sin modificar la vigencia del socio.', 1;
                END;

                SET @VigenciaRestaurada = 0;
                SET @VigenciaDetalle = CASE
                    WHEN @VigenciaPreviaGuardada = 0 THEN N'No modificada (cobro sin vigencia previa registrada)'
                    ELSE N'No modificada (vigencia cambiada fuera de la aplicación)'
                END;
            END;
        END;

        SELECT @NombreOperador = nombreCompleto FROM dbo.Operadores WHERE id = @OperadorId;

        INSERT INTO dbo.PagosDevoluciones
            (PagoId, Importe, MedioPago, Motivo, FechaHora, DiaRegistro, RegistradoUtc, OperadorId, OperadorUsuario,
             OperadorNombreHistorico, ReferenciaOperacion, VigenciaRestaurada, EstadoMiembroAnterior, EstadoMiembroNuevo, VigenciaDetalle)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES
            (@PagoId, @Monto, @MedioPago, @MotivoLimpio, @AhoraLocal, @Hoy, @AhoraUtc, @OperadorId, @Usuario,
             ISNULL(NULLIF(LTRIM(RTRIM(@NombreOperador)), N''), @Usuario), @Ref, @VigenciaRestaurada,
             @MiembroEstadoAnterior, @MiembroEstadoNuevo, @VigenciaDetalle);

        SELECT @DevolucionId = id FROM @Insertada;
        SELECT @FolioDevolucion = Folio FROM dbo.PagosDevoluciones WHERE id = @DevolucionId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'COBRO', N'PAGO_DEVOLVER', N'Pago', @PagoId, @MotivoLimpio,
             LEFT(N'FolioDev=' + @FolioDevolucion + N'; FolioPago=' + ISNULL(@FolioPago, N'#' + CAST(@PagoId AS NVARCHAR(20))) +
                  N'; Monto=' + CONVERT(NVARCHAR(20), @Monto) + N' MXN; MedioPago=' + @MedioPago +
                  N'; VigenciaRestaurada=' + CAST(@VigenciaRestaurada AS NCHAR(1)) +
                  CASE WHEN @Confirmar = 1 AND @VigenciaRestaurada = 0 THEN N'; ConfirmadaSinRestaurar=1' ELSE N'' END +
                  N'; Ref=' + @Ref, 500),
             N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N'DEVUELTO';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @DevolucionId = NULL;
        SET @Estado = NULL;
        SET @VigenciaRestaurada = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupados los datos del cobro y el servidor dejó de esperar. Verifica si se devolvió antes de repetir.', 1;
        IF ERROR_NUMBER() IN (2601, 2627)
            THROW 50182, N'Este cobro o esta referencia de devolución ya se registró en otra operación. Verifica su estado antes de repetir.', 1;
        THROW;
    END CATCH;
END
GO


/*==========================================================
  DATOS DE COBRO PARA LA CAJA (migración 018, Docs/CIERRE_CAJA.md)
  - Hora y día de registro, vigencia previa de cada cobro, medio y operador de las visitas, y sus intentos.
==========================================================*/

CREATE FUNCTION dbo.fn_DiaGimnasio()
RETURNS DATE
AS
BEGIN
    -- Día del gimnasio ahora mismo: con ZonaHorariaGimnasio o, sin ella, el del servidor. La misma regla que las ventas y FechaCobro.
    -- No se puede alterar mientras la use un DEFAULT: por eso la migración solo la crea si falta.
    DECLARE @Zona NVARCHAR(128) = (SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio');
    IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
        RETURN CONVERT(DATE, CAST(SYSUTCDATETIME() AS DATETIMEOFFSET) AT TIME ZONE @Zona);
    RETURN CONVERT(DATE, SYSDATETIME());
END
GO

-- Cada visita se anuncia aquí antes de cobrarla. Sin visita ni anulación, el intento quedó sin resolver.
CREATE TABLE dbo.VisitasReferencias
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VisitasReferencias PRIMARY KEY,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    Nombre NVARCHAR(100) NOT NULL,

    Fecha DATETIME NOT NULL,

    Precio DECIMAL(10,2) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VisitasReferencias_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    -- Instalación de la aplicación que la emitió. El nombre del equipo solo se muestra: puede repetirse o cambiar.
    InstalacionId UNIQUEIDENTIFIER NOT NULL,

    Equipo NVARCHAR(128) NOT NULL,

    EmitidaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VisitasReferencias_EmitidaUtc DEFAULT (SYSUTCDATETIME()),

    AnuladaUtc DATETIME2(3) NULL,

    AnuladaPorId BIGINT NULL
        CONSTRAINT FK_VisitasReferencias_AnuladaPor REFERENCES dbo.Operadores (id),

    CONSTRAINT UQ_VisitasReferencias_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_VisitasReferencias_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),

    CONSTRAINT CK_VisitasReferencias_Precio_NoNegativo
        CHECK (Precio >= 0)
);
GO

CREATE NONCLUSTERED INDEX IX_VisitasReferencias_Instalacion
    ON dbo.VisitasReferencias (InstalacionId, EmitidaUtc);
GO

-- Lo que hará falta para deshacer un cobro. Los pagos existentes quedan sin hora ni día de registro y con VigenciaPreviaGuardada = 0
-- («no se sabe»). Sin FK: es una copia y sobrevive a la limpieza del socio.
ALTER TABLE dbo.Pagos ADD
    RegistradoUtc DATETIME2(3) NULL
        CONSTRAINT DF_Pagos_RegistradoUtc DEFAULT (SYSUTCDATETIME()),
    DiaRegistro DATE NULL
        CONSTRAINT DF_Pagos_DiaRegistro DEFAULT (dbo.fn_DiaGimnasio()),
    VigenciaInicioPrevia DATETIME NULL,
    VigenciaFinPrevia DATETIME NULL,
    IdMembresiaPrevia BIGINT NULL,
    VigenciaPagoIdPrevio BIGINT NULL,
    VigenciaPreviaGuardada BIT NOT NULL
        CONSTRAINT DF_Pagos_VigenciaPreviaGuardada DEFAULT (0);
GO

-- Pago que dio la vigencia actual. NULL: no consta.
ALTER TABLE dbo.Miembros ADD VigenciaPagoId BIGINT NULL;
GO

-- NULL en las visitas anteriores y en las que cobre una versión anterior de la aplicación.
ALTER TABLE dbo.Visitas ADD
    RegistradoUtc DATETIME2(3) NULL
        CONSTRAINT DF_Visitas_RegistradoUtc DEFAULT (SYSUTCDATETIME()),
    DiaRegistro DATE NULL
        CONSTRAINT DF_Visitas_DiaRegistro DEFAULT (dbo.fn_DiaGimnasio()),
    MedioPago NVARCHAR(40) NULL,
    OperadorId BIGINT NULL
        CONSTRAINT FK_Visitas_Operador REFERENCES dbo.Operadores (id),
    OperadorUsuario NVARCHAR(50) NULL,
    ReferenciaOperacion NVARCHAR(64) NULL
        CONSTRAINT FK_Visitas_Referencia REFERENCES dbo.VisitasReferencias (ReferenciaOperacion);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Visitas_ReferenciaOperacion
    ON dbo.Visitas (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;
GO

CREATE OR ALTER TRIGGER dbo.TR_Miembros_VigenciaPago
ON dbo.Miembros
AFTER UPDATE
AS
BEGIN
    -- VigenciaPagoId dice qué pago dio la vigencia actual. Si cambian el inicio, el fin, el plan o el propio vínculo, solo se conserva
    -- cuando se asigna en ese mismo UPDATE y señala un pago del socio que dio justo esa vigencia. Cualquier otra vía (una aplicación
    -- anterior, un script) lo deja en NULL: no consta.
    SET NOCOUNT ON;

    -- También corta la recursión del UPDATE de abajo si la base tiene RECURSIVE_TRIGGERS activado.
    IF NOT EXISTS (SELECT 1 FROM inserted WHERE VigenciaPagoId IS NOT NULL)
        RETURN;

    -- EXCEPT compara también los NULL.
    UPDATE m
    SET VigenciaPagoId = NULL
    FROM dbo.Miembros AS m
    INNER JOIN inserted AS i ON i.id = m.id
    INNER JOIN deleted AS d ON d.id = i.id
    WHERE i.VigenciaPagoId IS NOT NULL
      AND EXISTS (SELECT i.fechaInicio, i.fechaFin, i.idMembresia, i.VigenciaPagoId
                  EXCEPT SELECT d.fechaInicio, d.fechaFin, d.idMembresia, d.VigenciaPagoId)
      AND (i.VigenciaPagoId = d.VigenciaPagoId
           OR NOT EXISTS (SELECT 1 FROM dbo.Pagos AS p
                          WHERE p.id = i.VigenciaPagoId
                            AND p.IdMiembro = i.id
                            AND p.AplicaVigencia = 1
                            AND p.VigenciaInicioHistorico = i.fechaInicio
                            AND p.VigenciaFinHistorico = i.fechaFin
                            AND p.IdMembresia = i.idMembresia));
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Visita_EmitirReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @Nombre NVARCHAR(100),
    @Precio DECIMAL(10,2),
    @Fecha DATETIME,
    @MedioPago NVARCHAR(40),
    @InstalacionId UNIQUEIDENTIFIER,
    @UltimaIgualVista BIGINT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Guarda el intento antes de cobrar la visita, sin cobrarla. Recepción y administración; con una fecha que no es la del día, solo
    -- administración (50176). Repetirla con el mismo contenido no hace nada más, tampoco pasada la medianoche; con otro se rechaza (50171).
    -- Una instalación tiene un solo intento sin resolver a la vez (50174). @UltimaIgualVista: id de la última visita igual que vio el
    -- operador (0 sin ninguna); si después se registró otra, se rechaza (50175) para que la vea antes de cobrar.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @NombreLimpio NVARCHAR(100) = LTRIM(RTRIM(@Nombre));
    DECLARE @Medio NVARCHAR(40) = LTRIM(RTRIM(@MedioPago));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Recurso NVARCHAR(255), @Bloqueo INT;
    DECLARE @EmitidoNombre NVARCHAR(100), @EmitidoPrecio DECIMAL(10,2), @EmitidaFecha DATETIME, @EmitidoMedio NVARCHAR(40);

    IF @Ref IS NULL OR LEN(@Ref) = 0 OR @InstalacionId IS NULL OR @UltimaIgualVista IS NULL
        THROW 50170, N'Falta la referencia, la instalación o lo que se mostró al operador antes de cobrar la visita.', 1;

    IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) = 0 OR @Fecha IS NULL OR @Precio IS NULL OR @Precio < 0
        THROW 50170, N'La visita necesita un nombre, una fecha y un precio que no sea negativo.', 1;

    IF @Medio IS NULL OR LEN(@Medio) = 0
        THROW 50170, N'Elige el medio de pago.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la visita.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50178, N'El rol del operador no permite cobrar visitas.', 1;

        -- Dos ventanas de la misma instalación, de una en una: la segunda ve el intento de la primera.
        SET @Recurso = N'Visita:' + CONVERT(NVARCHAR(36), @InstalacionId);
        EXEC @Bloqueo = sp_getapplock @Resource = @Recurso, @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
        IF @Bloqueo < 0
            THROW 50160, N'Otra ventana está preparando una visita y el servidor dejó de esperar. No se cobró nada: vuelve a intentarlo.', 1;

        SELECT @EmitidoNombre = Nombre, @EmitidoPrecio = Precio, @EmitidaFecha = Fecha, @EmitidoMedio = MedioPago
        FROM dbo.VisitasReferencias
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoNombre IS NOT NULL
        BEGIN
            IF @EmitidoNombre COLLATE Latin1_General_100_BIN2 <> @NombreLimpio
                OR @EmitidoMedio COLLATE Latin1_General_100_BIN2 <> @Medio
                OR @EmitidoPrecio <> @Precio
                OR @EmitidaFecha <> @Fecha
                THROW 50171, N'La referencia de operación ya se emitió para otra visita. No se cobró nada.', 1;

            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @Rol <> N'admin' AND CONVERT(DATE, @Fecha) <> dbo.fn_DiaGimnasio()
            THROW 50176, N'Solo un administrador puede cobrar una visita con otra fecha. No se cobró nada.', 1;

        IF EXISTS (SELECT 1 FROM dbo.VisitasReferencias AS r
                   WHERE r.InstalacionId = @InstalacionId
                     AND r.AnuladaUtc IS NULL
                     AND r.EmitidaUtc > DATEADD(HOUR, -12, SYSUTCDATETIME())
                     AND NOT EXISTS (SELECT 1 FROM dbo.Visitas AS v WHERE v.ReferenciaOperacion = r.ReferenciaOperacion))
            THROW 50174, N'En este puesto quedó otra visita sin resolver. No se cobró nada: resuélvela antes de cobrar otra.', 1;

        -- READCOMMITTEDLOCK: también con READ_COMMITTED_SNAPSHOT espera a una visita igual que se esté registrando.
        IF EXISTS (SELECT 1 FROM dbo.Visitas AS v WITH (READCOMMITTEDLOCK)
                   WHERE v.id > @UltimaIgualVista
                     AND v.nombre = @NombreLimpio
                     AND v.precio = @Precio
                     AND v.RegistradoUtc > DATEADD(HOUR, -12, SYSUTCDATETIME()))
            THROW 50175, N'Mientras se confirmaba esta visita se registró otra igual. No se cobró nada: revísala antes de cobrar.', 1;

        INSERT INTO dbo.VisitasReferencias (ReferenciaOperacion, Nombre, Fecha, Precio, MedioPago, OperadorId, OperadorUsuario, InstalacionId, Equipo)
        VALUES (@Ref, @NombreLimpio, @Fecha, @Precio, @Medio, @OperadorId, @Usuario, @InstalacionId, ISNULL(HOST_NAME(), N''));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupados los datos de la visita y el servidor dejó de esperar. No se cobró nada: vuelve a intentarlo.', 1;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Visita_Registrar
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @InstalacionId UNIQUEIDENTIFIER,
    @VisitaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Registra la visita emitida con dbo.usp_Visita_EmitirReferencia y su auditoría en una sola transacción. Recepción y administración.
    -- Los datos salen de la referencia: también la fecha autorizada y el operador que la emitió, aunque la complete otro u otro día. La
    -- auditoría guarda a quien la ejecuta. Si la visita ya existe la devuelve (YA_REGISTRADA), sin límite de tiempo y sin cobrar otra vez.
    -- Si no, rechaza una referencia sin emitir (50172), anulada o de hace más de 12 horas (50173), o de otra instalación durante sus
    -- primeros 5 minutos (50177): puede estar cobrándola.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VisitaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Nombre NVARCHAR(100), @Fecha DATETIME, @Precio DECIMAL(10,2), @Medio NVARCHAR(40), @CobroId BIGINT, @CobroUsuario NVARCHAR(50);
    DECLARE @Instalacion UNIQUEIDENTIFIER, @EmitidaUtc DATETIME2(3), @AnuladaUtc DATETIME2(3), @AhoraUtc DATETIME2(3);
    DECLARE @Insertada TABLE (id BIGINT NOT NULL);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la visita.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50178, N'El rol del operador no permite cobrar visitas.', 1;

        -- La fila de la referencia ordena los reintentos y la anulación: quien espera aquí ve después lo que hizo el otro.
        SELECT @Nombre = Nombre, @Fecha = Fecha, @Precio = Precio, @Medio = MedioPago, @CobroId = OperadorId, @CobroUsuario = OperadorUsuario,
               @Instalacion = InstalacionId, @EmitidaUtc = EmitidaUtc, @AnuladaUtc = AnuladaUtc
        FROM dbo.VisitasReferencias WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Nombre IS NULL
            THROW 50172, N'Esta visita no se preparó antes de cobrarla. No se cobró nada: vuelve a capturarla.', 1;

        SELECT @VisitaId = id FROM dbo.Visitas WHERE ReferenciaOperacion = @Ref;
        IF @VisitaId IS NOT NULL
        BEGIN
            SET @Estado = N'YA_REGISTRADA';
            COMMIT TRANSACTION;
            RETURN;
        END;

        SET @AhoraUtc = SYSUTCDATETIME();
        IF @AnuladaUtc IS NOT NULL
            THROW 50173, N'Este intento se anuló y ya no puede registrarse. No se cobró nada: vuelve a capturar la visita.', 1;

        IF @EmitidaUtc <= DATEADD(HOUR, -12, @AhoraUtc)
            THROW 50173, N'Este intento se empezó hace más de 12 horas y ya no puede registrarse. No se cobró nada: vuelve a capturar la visita.', 1;

        IF @EmitidaUtc > DATEADD(MINUTE, -5, @AhoraUtc) AND (@InstalacionId IS NULL OR @InstalacionId <> @Instalacion)
            THROW 50177, N'Otro puesto empezó esta visita hace menos de 5 minutos y puede estar cobrándola. Espera e inténtalo de nuevo.', 1;

        INSERT INTO dbo.Visitas (nombre, fecha, precio, MedioPago, OperadorId, OperadorUsuario, ReferenciaOperacion)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES (@Nombre, @Fecha, @Precio, @Medio, @CobroId, @CobroUsuario, @Ref);

        SELECT @VisitaId = id FROM @Insertada;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'COBRO', N'COBRO_VISITA', N'Visita', @VisitaId, NULL,
             LEFT(N'Monto=' + CONVERT(NVARCHAR(20), @Precio) + N' MXN; Fecha=' + CONVERT(NCHAR(10), @Fecha, 23) + N'; MedioPago=' + @Medio +
                  N'; Cobro=' + @CobroUsuario + N'; Ref=' + @Ref, 500),
             N'EXITOSO',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N'REGISTRADA';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VisitaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupados los datos de la visita y el servidor dejó de esperar. Verifica su estado antes de cobrar otra.', 1;
        THROW;
    END CATCH;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Visita_AnularReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @InstalacionId UNIQUEIDENTIFIER,
    @VisitaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Anula un intento de visita cuyo resultado se desconoce, antes de abandonarlo. Recepción y administración.
    -- Con el mismo bloqueo que dbo.usp_Visita_Registrar: o la visita ya está registrada (YA_REGISTRADA, con su @VisitaId, y no se anula
    -- nada) o queda anulada y un intento que siga en curso se rechazará (50173). Repetirla no hace nada más.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VisitaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Id BIGINT, @Instalacion UNIQUEIDENTIFIER, @EmitidaUtc DATETIME2(3), @AnuladaUtc DATETIME2(3), @AhoraUtc DATETIME2(3);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la visita.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N'La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N'admin', N'recepcion')
            THROW 50178, N'El rol del operador no permite cobrar visitas.', 1;

        SELECT @Id = id, @Instalacion = InstalacionId, @EmitidaUtc = EmitidaUtc, @AnuladaUtc = AnuladaUtc
        FROM dbo.VisitasReferencias WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Id IS NULL
            THROW 50172, N'Ese intento de visita no existe. No se anuló nada.', 1;

        SELECT @VisitaId = id FROM dbo.Visitas WHERE ReferenciaOperacion = @Ref;
        IF @VisitaId IS NOT NULL
        BEGIN
            SET @Estado = N'YA_REGISTRADA';
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @AnuladaUtc IS NULL
        BEGIN
            SET @AhoraUtc = SYSUTCDATETIME();
            IF @EmitidaUtc > DATEADD(MINUTE, -5, @AhoraUtc) AND (@InstalacionId IS NULL OR @InstalacionId <> @Instalacion)
                THROW 50177, N'Otro puesto empezó esta visita hace menos de 5 minutos y puede estar cobrándola. No se anuló: espera e inténtalo de nuevo.', 1;

            UPDATE dbo.VisitasReferencias SET AnuladaUtc = @AhoraUtc, AnuladaPorId = @OperadorId WHERE id = @Id;

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'COBRO', N'VISITA_ANULAR_REFERENCIA', N'ReferenciaVisita', @Id, NULL,
                 LEFT(N'Ref=' + @Ref, 500), N'EXITOSO',
                 CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));
        END;

        SET @Estado = N'ANULADA';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VisitaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N'Otra operación tiene ocupado este intento de visita y el servidor dejó de esperar. No se anuló: vuelve a intentarlo.', 1;
        THROW;
    END CATCH;
END
GO


/*==========================================================
  TRIGGER DE BASE: versiones sin sesión de los procedimientos de referencias de cobro (migración 010)
  - Va al final: rechaza que un script anterior los reemplace.
==========================================================*/

CREATE OR ALTER TRIGGER TR_GymReferenciasCobro_ExigirSesion
ON DATABASE
FOR CREATE_PROCEDURE, ALTER_PROCEDURE
AS
BEGIN
    -- La versión de estos procedimientos se reconoce por su firma: todas las que exigen la sesión tienen @TokenSesion y las
    -- anteriores a la 010 reciben el operador como parámetro. Se comprueba el resultado, venga del script que venga.
    SET NOCOUNT ON;

    IF EXISTS (
        SELECT 1
        FROM (VALUES (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P')), (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P'))) AS v(id)
        WHERE v.id IS NOT NULL
          AND (NOT EXISTS (SELECT 1 FROM sys.parameters AS p WHERE p.object_id = v.id AND p.name = N'@TokenSesion')
               OR EXISTS (SELECT 1 FROM sys.parameters AS p WHERE p.object_id = v.id AND p.name IN (N'@OperadorId', N'@OperadorUsuario')))
    )
    BEGIN
        THROW 50110, N'Esta base ya tiene la migración 010: no se admite una versión de usp_ReferenciaCobro_Emitir o usp_ReferenciaCobro_Anular que no exija la sesión del operador. El paquete o el script es anterior a la base; usa uno igual o más reciente.', 1;
    END;
END
GO
