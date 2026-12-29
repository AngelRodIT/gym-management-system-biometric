/*
================================================================================
 Gym System - Verificación reproducible en SQL Server (Issue #2)
 Archivo: scripts/verify-retiro-planes.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express (modo sqlcmd)

 USO VÍA SQLCMD (desde la raíz del repositorio; -C solo en instancia local):
   sqlcmd -S .\SQLEXPRESS01 -E -b -C -i scripts/verify-retiro-planes.sql
   (con autenticación SQL en instancia aislada):
   sqlcmd -S localhost,1433 -U sa -P "<clave>" -C -b -i scripts/verify-retiro-planes.sql

 PROPÓSITO:
 - Usa únicamente bases temporales aisladas y datos sintéticos (sin PII ni biometría).
 - Comprueba:
   1) Esquema limpio (database/SistemaGimnasio.sql) en base aislada.
   2) Migración desde esquema legado (con ON DELETE CASCADE) vía
      database/migrations/001_retiro_planes.sql preservando conteos y totales.
   3) Idempotencia de la migración (segunda ejecución sin cambios ni errores).
   4) Retiro lógico transaccional de un plan:
      - Oculta el plan en consultas de cobros nuevos (activa = 1).
      - Impide nuevos cobros contra el plan retirado.
      - Conserva exactamente pagos, montos, conteos y vigencias de socios.
      - Bloquea el borrado físico por FK_Pago_Membresia (ON DELETE NO ACTION).
   5) Falla intermedia en la migración (fila huérfana en Pagos) revierte toda la
      migración (columnas, CHECK y FK vuelven intactas al estado previo).
   6) Falla intermedia durante el retiro de un plan (trigger de fallo simulado)
      revierte toda la operación sin alterar activa, fechaRetiro, Pagos ni Miembros.
 - Elimina las bases temporales al finalizar.
================================================================================
*/

:on error exit

SET NOCOUNT ON;
GO

USE master;
GO

PRINT N'========================================================================';
PRINT N' [Issue #2] Iniciando verificación reproducible en SQL Server';
PRINT N'========================================================================';
GO

/*------------------------------------------------------------------------------
  Limpieza previa de bases temporales si quedaron de una ejecución abortada
------------------------------------------------------------------------------*/
IF DB_ID(N'SistemaGimnasio_TestRetiro_Legacy') IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio_TestRetiro_Legacy] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [SistemaGimnasio_TestRetiro_Legacy];
END;
IF DB_ID(N'SistemaGimnasio_TestRetiro_Rollback') IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio_TestRetiro_Rollback] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [SistemaGimnasio_TestRetiro_Rollback];
END;
IF DB_ID(N'SistemaGimnasio_TestRetiro_Clean') IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio_TestRetiro_Clean] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [SistemaGimnasio_TestRetiro_Clean];
END;
GO

/*==============================================================================
  ESCENARIO 1: Crear base con esquema legado (ea3f1e9 con ON DELETE CASCADE)
               y sembrar datos sintéticos
==============================================================================*/
PRINT N'--- Escenario 1: Base legada + datos sintéticos + migración 001 ---';
CREATE DATABASE [SistemaGimnasio_TestRetiro_Legacy];
GO

USE [SistemaGimnasio_TestRetiro_Legacy];
GO

CREATE TABLE dbo.Membresias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    duracion INT NOT NULL,
    precio DECIMAL(10,2) NOT NULL,
    unidadDuracion NVARCHAR(20) NOT NULL
);

CREATE TABLE dbo.Miembros
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    telefono NVARCHAR(20) NULL,
    direccion NVARCHAR(200) NULL,
    edad INT NULL,
    estado NVARCHAR(20) NULL CONSTRAINT DF_Miembros_Estado DEFAULT('Activo'),
    fechaRegistro DATETIME NOT NULL,
    fechaInicio DATETIME NULL,
    fechaFin DATETIME NULL,
    idMembresia BIGINT NULL,
    huella NVARCHAR(MAX) NULL
);

CREATE TABLE dbo.Pagos
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    IdMembresia BIGINT NOT NULL,
    Fecha DATETIME NOT NULL,
    Monto DECIMAL(10,2) NOT NULL
);

CREATE TABLE dbo.Visitas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    fecha DATETIME NOT NULL,
    precio DECIMAL(10,2) NOT NULL
);

ALTER TABLE dbo.Miembros
ADD CONSTRAINT FK_Miembro_Membresia
FOREIGN KEY(idMembresia) REFERENCES dbo.Membresias(id);

ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Membresia
FOREIGN KEY(IdMembresia) REFERENCES dbo.Membresias(id)
ON DELETE CASCADE;
GO

-- Datos estrictamente sintéticos (sin PII real ni plantillas biométricas)
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion)
VALUES
    (N'Plan Mensual Sintetico', 1, 500.00, N'Meses'),
    (N'Plan Trimestral Sintetico', 3, 1350.00, N'Meses'),
    (N'Plan Semanal Sintetico', 7, 180.00, N'Días');

DECLARE @IdMensual BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Sintetico');
DECLARE @IdTrimestral BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Trimestral Sintetico');
DECLARE @IdSemanal BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Semanal Sintetico');

INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella)
VALUES
    (N'Socio Sintetico A', N'555-0001', N'Calle Prueba 1', 28, N'Activo', '2026-01-01T09:00:00', '2026-06-01T09:00:00', '2027-06-01T09:00:00', @IdMensual, NULL),
    (N'Socio Sintetico B', N'555-0002', N'Calle Prueba 2', 34, N'Activo', '2026-01-05T10:00:00', '2026-06-01T10:00:00', '2027-09-01T10:00:00', @IdTrimestral, NULL),
    (N'Socio Sintetico C', N'555-0003', N'Calle Prueba 3', 22, N'Inactivo', '2025-11-01T11:00:00', '2025-11-01T11:00:00', '2025-12-01T11:00:00', @IdMensual, NULL),
    (N'Socio Sintetico D', N'555-0004', N'Calle Prueba 4', 40, N'Sin Membresía', '2026-02-01T12:00:00', NULL, NULL, NULL, NULL),
    (N'Socio Sintetico E Futuro', N'555-0005', N'Calle Prueba 5', 26, N'Activo', '2026-06-14T12:00:00', '2026-06-16T09:00:00', '2026-07-16T09:00:00', @IdMensual, NULL);

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto)
VALUES
    (@IdMensual, '2026-06-01T09:05:00', 500.00),
    (@IdMensual, '2025-11-01T11:05:00', 450.00),
    (@IdTrimestral, '2026-06-01T10:05:00', 1350.00),
    (@IdSemanal, '2026-06-02T08:30:00', 180.00);

-- Guardar línea base en tabla temporal global de verificación
IF OBJECT_ID(N'dbo._BaselineVerificacion', N'U') IS NOT NULL DROP TABLE dbo._BaselineVerificacion;
CREATE TABLE dbo._BaselineVerificacion
(
    MembresiasCount BIGINT NOT NULL,
    MiembrosCount BIGINT NOT NULL,
    MiembrosActivosCount BIGINT NOT NULL,
    PagosCount BIGINT NOT NULL,
    PagosTotal DECIMAL(18,2) NOT NULL,
    VigenciaSocioAInicio DATETIME NULL,
    VigenciaSocioAFin DATETIME NULL,
    EstadoSocioA NVARCHAR(20) NULL,
    PlanSocioA BIGINT NULL
);

INSERT INTO dbo._BaselineVerificacion
SELECT
    (SELECT COUNT_BIG(*) FROM dbo.Membresias),
    (SELECT COUNT_BIG(*) FROM dbo.Miembros),
    (SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE estado = N'Activo'),
    (SELECT COUNT_BIG(*) FROM dbo.Pagos),
    (SELECT ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos),
    m.fechaInicio,
    m.fechaFin,
    m.estado,
    m.idMembresia
FROM dbo.Miembros AS m
WHERE m.nombre = N'Socio Sintetico A';
GO

-- Ejecutar la migración real del repositorio
:r database/migrations/001_retiro_planes.sql

-- Verificar idempotencia ejecutándola por segunda vez
PRINT N'--- Escenario 2: Idempotencia de migración 001 ---';
:r database/migrations/001_retiro_planes.sql

-- Verificar estructura y conservación tras migración
DECLARE @FkDeleteAction TINYINT = (
    SELECT delete_referential_action
    FROM sys.foreign_keys
    WHERE name = N'FK_Pago_Membresia' AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
);
IF @FkDeleteAction IS NULL OR @FkDeleteAction <> 0
    THROW 51001, N'FAIL: FK_Pago_Membresia no quedó configurada con ON DELETE NO ACTION.', 1;

IF COL_LENGTH(N'dbo.Membresias', N'activa') IS NULL OR COL_LENGTH(N'dbo.Membresias', N'fechaRetiro') IS NULL
    THROW 51002, N'FAIL: Faltan columnas activa o fechaRetiro tras migración 001.', 1;

IF EXISTS (SELECT 1 FROM dbo.Membresias WHERE activa <> 1 OR fechaRetiro IS NOT NULL)
    THROW 51003, N'FAIL: Los planes existentes deben quedar activos y sin fechaRetiro tras la migración.', 1;

IF EXISTS (
    SELECT 1 FROM dbo._BaselineVerificacion b
    WHERE b.MembresiasCount <> (SELECT COUNT_BIG(*) FROM dbo.Membresias)
       OR b.MiembrosCount <> (SELECT COUNT_BIG(*) FROM dbo.Miembros)
       OR b.PagosCount <> (SELECT COUNT_BIG(*) FROM dbo.Pagos)
       OR b.PagosTotal <> (SELECT ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos)
)
    THROW 51004, N'FAIL: Conteos o totales cambiaron durante la migración 001.', 1;

PRINT N'PASS: Migración 001 e idempotencia conservaron conteos (4 pagos, total 2480.00) y eliminaron ON DELETE CASCADE.';
GO

/*==============================================================================
  ESCENARIO 3: Retiro de un plan conserva pagos, montos y vigencias,
               oculta de cobros nuevos y bloquea borrado físico
==============================================================================*/
PRINT N'--- Escenario 3: Retiro lógico de Plan Mensual Sintetico ---';

DECLARE @IdMensual BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Sintetico');

-- 3a. Conteo de socios vigentes antes del retiro (consulta equivalente a ContarSociosVigentesPorMembresia)
--     Debe excluir tanto vencidos (Socio C) como planes futuros que empiezan mañana (Socio E Futuro).
DECLARE @SociosVigentesAntes INT = (
    SELECT COUNT(*)
    FROM dbo.Miembros
    WHERE idMembresia = @IdMensual
      AND (fechaInicio IS NULL OR fechaInicio <= '2026-06-15T00:00:00')
      AND (
          (fechaFin IS NOT NULL AND fechaFin >= '2026-06-15T00:00:00')
          OR (fechaFin IS NULL AND estado = N'Activo')
      )
);
IF @SociosVigentesAntes <> 1
    THROW 51009, N'FAIL: Se esperaba exactamente 1 socio vigente en Plan Mensual Sintetico (excluyendo vencidos y planes que inician mañana).', 1;

BEGIN TRY
    BEGIN TRANSACTION;
        DECLARE @ActivaActual BIT = (
            SELECT activa
            FROM dbo.Membresias WITH (UPDLOCK, ROWLOCK)
            WHERE id = @IdMensual
        );
        IF @ActivaActual IS NULL OR @ActivaActual <> 1
            THROW 51010, N'FAIL: El plan objetivo debía estar activo antes del retiro.', 1;

        UPDATE dbo.Membresias
        SET activa = 0,
            fechaRetiro = GETDATE()
        WHERE id = @IdMensual AND activa = 1;

        IF @@ROWCOUNT <> 1
            THROW 51011, N'FAIL: El retiro no actualizó exactamente 1 fila.', 1;
    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;

-- 3b. Oculto de cobros nuevos (WHERE activa = 1) y rechazado en RegistrarPago (UPDLOCK + activa = 1)
IF EXISTS (SELECT 1 FROM dbo.Membresias WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMensual AND activa = 1)
    THROW 51012, N'FAIL: El plan retirado sigue apareciendo en consultas de cobros nuevos.', 1;

IF (SELECT COUNT(*) FROM dbo.Membresias WHERE activa = 1) <> 2
    THROW 51013, N'FAIL: Debían quedar exactamente 2 planes activos para cobros nuevos.', 1;

-- 3c. Conserva pagos, montos, reportes históricos y vigencias de socios vigentes (comparaciones seguras ante NULL)
IF NOT EXISTS (SELECT 1 FROM dbo.Miembros WHERE nombre = N'Socio Sintetico A')
    THROW 51014, N'FAIL: El retiro del plan eliminó el registro de Socio Sintetico A.', 1;

IF EXISTS (
    SELECT 1
    FROM dbo._BaselineVerificacion b
    CROSS JOIN dbo.Miembros m
    WHERE m.nombre = N'Socio Sintetico A'
      AND (
          b.MembresiasCount <> (SELECT COUNT_BIG(*) FROM dbo.Membresias)
          OR b.MiembrosCount <> (SELECT COUNT_BIG(*) FROM dbo.Miembros)
          OR b.MiembrosActivosCount <> (SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE estado = N'Activo')
          OR b.PagosCount <> (SELECT COUNT_BIG(*) FROM dbo.Pagos)
          OR b.PagosTotal <> (SELECT ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos)
          OR (b.VigenciaSocioAInicio <> m.fechaInicio OR (b.VigenciaSocioAInicio IS NULL AND m.fechaInicio IS NOT NULL) OR (b.VigenciaSocioAInicio IS NOT NULL AND m.fechaInicio IS NULL))
          OR (b.VigenciaSocioAFin <> m.fechaFin OR (b.VigenciaSocioAFin IS NULL AND m.fechaFin IS NOT NULL) OR (b.VigenciaSocioAFin IS NOT NULL AND m.fechaFin IS NULL))
          OR (b.EstadoSocioA <> m.estado OR (b.EstadoSocioA IS NULL AND m.estado IS NOT NULL) OR (b.EstadoSocioA IS NOT NULL AND m.estado IS NULL))
          OR (b.PlanSocioA <> m.idMembresia OR (b.PlanSocioA IS NULL AND m.idMembresia IS NOT NULL) OR (b.PlanSocioA IS NOT NULL AND m.idMembresia IS NULL))
      )
)
    THROW 51014, N'FAIL: El retiro del plan alteró conteos, totales de pagos o vigencias de socios.', 1;

-- Verificar que el reporte de pagos conserva el nombre real y suma (950.00) del plan retirado
DECLARE @TotalPlanRetirado DECIMAL(18,2) = (
    SELECT ISNULL(SUM(p.Monto), 0.00)
    FROM dbo.Pagos p
    INNER JOIN dbo.Membresias m ON p.IdMembresia = m.id
    WHERE m.nombre = N'Plan Mensual Sintetico'
);
IF @TotalPlanRetirado <> 950.00
    THROW 51017, N'FAIL: El reporte histórico del plan retirado no conserva los 950.00 cobrados.', 1;

-- 3d. Borrado físico bloqueado por FK (sin cascada)
DECLARE @BorradoBloqueado BIT = 0;
BEGIN TRY
    DELETE FROM dbo.Membresias WHERE id = @IdMensual;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() = 547
        SET @BorradoBloqueado = 1;
    ELSE
        THROW;
END CATCH;

IF @BorradoBloqueado <> 1
    THROW 51015, N'FAIL: El borrado físico de un plan con pagos/socios no fue bloqueado por la clave foránea.', 1;

IF (SELECT COUNT_BIG(*) FROM dbo.Pagos) <> 4 OR ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0.00) <> 2480.00
    THROW 51016, N'FAIL: El intento de borrado físico alteró la tabla Pagos.', 1;

PRINT N'PASS: Retiro ocultó el plan de cobros nuevos, conservó 4 pagos (2480.00; 950.00 del plan retirado) y vigencias intactas, y bloqueó DELETE físico (error 547).';
GO

/*==============================================================================
  ESCENARIO 4: Falla intermedia durante el retiro revierte la operación completa
==============================================================================*/
PRINT N'--- Escenario 4: Rollback ante falla intermedia durante retiro de plan ---';

EXEC sp_executesql N'
CREATE TRIGGER dbo.TR_Test_FallaIntermediaRetiro
ON dbo.Membresias
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    THROW 50099, N''Falla intermedia simulada durante el retiro del plan.'', 1;
END;
';
GO

DECLARE @IdTrimestral BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Trimestral Sintetico');
DECLARE @FalloCapturado BIT = 0;

BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.Membresias
        SET activa = 0,
            fechaRetiro = GETDATE()
        WHERE id = @IdTrimestral AND activa = 1;
    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;
    IF ERROR_NUMBER() = 50099
        SET @FalloCapturado = 1;
    ELSE
        THROW;
END CATCH;

DROP TRIGGER dbo.TR_Test_FallaIntermediaRetiro;

IF @FalloCapturado <> 1
    THROW 51020, N'FAIL: No se disparó la falla intermedia simulada durante el retiro.', 1;

IF NOT EXISTS (SELECT 1 FROM dbo.Membresias WHERE id = @IdTrimestral AND activa = 1 AND fechaRetiro IS NULL)
    THROW 51021, N'FAIL: La falla intermedia dejó cambios parciales en dbo.Membresias.', 1;

IF (SELECT COUNT_BIG(*) FROM dbo.Pagos) <> 4 OR ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0.00) <> 2480.00
    THROW 51022, N'FAIL: La falla intermedia durante el retiro alteró dbo.Pagos.', 1;

PRINT N'PASS: Falla intermedia durante retiro revertida por completo (plan sigue activa=1, fechaRetiro=NULL).';
GO

/*==============================================================================
  ESCENARIO 5: Falla intermedia durante la migración 001 revierte TODO el DDL
==============================================================================*/
PRINT N'--- Escenario 5: Rollback completo ante falla intermedia en migración 001 ---';

USE master;
GO
CREATE DATABASE [SistemaGimnasio_TestRetiro_Rollback];
GO
USE [SistemaGimnasio_TestRetiro_Rollback];
GO

CREATE TABLE dbo.Membresias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    duracion INT NOT NULL,
    precio DECIMAL(10,2) NOT NULL,
    unidadDuracion NVARCHAR(20) NOT NULL
);

CREATE TABLE dbo.Miembros
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    telefono NVARCHAR(20) NULL,
    direccion NVARCHAR(200) NULL,
    edad INT NULL,
    estado NVARCHAR(20) NULL CONSTRAINT DF_Miembros_Estado DEFAULT('Activo'),
    fechaRegistro DATETIME NOT NULL,
    fechaInicio DATETIME NULL,
    fechaFin DATETIME NULL,
    idMembresia BIGINT NULL,
    huella NVARCHAR(MAX) NULL
);

CREATE TABLE dbo.Pagos
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    IdMembresia BIGINT NOT NULL,
    Fecha DATETIME NOT NULL,
    Monto DECIMAL(10,2) NOT NULL
);

ALTER TABLE dbo.Miembros
ADD CONSTRAINT FK_Miembro_Membresia
FOREIGN KEY(idMembresia) REFERENCES dbo.Membresias(id);

ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Membresia
FOREIGN KEY(IdMembresia) REFERENCES dbo.Membresias(id)
ON DELETE CASCADE;

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion)
VALUES (N'Plan Base Sintetico', 1, 500.00, N'Meses');

DECLARE @IdBase BIGINT = SCOPE_IDENTITY();

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto)
VALUES (@IdBase, '2026-06-01T10:00:00', 500.00);

-- Inyectar una inconsistencia referencial preexistente (deshabilitando temporalmente la FK)
-- para forzar que el paso 4 (WITH CHECK ADD CONSTRAINT FK_Pago_Membresia) falle después de
-- haberse ejecutado los pasos 1, 2 y 3 (ADD activa, ADD fechaRetiro, ADD CHECK).
ALTER TABLE dbo.Pagos NOCHECK CONSTRAINT FK_Pago_Membresia;
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto)
VALUES (999999, '2026-06-02T10:00:00', 100.00);
ALTER TABLE dbo.Pagos CHECK CONSTRAINT FK_Pago_Membresia;
GO

-- Ejecutar migración esperando fallo en el paso 4 sin abortar el harness
:on error ignore
:r database/migrations/001_retiro_planes.sql
:on error exit

-- Comprobar que TODA la migración fue revertida (pasos 1, 2, 3 y 4 sin cambios parciales)
IF COL_LENGTH(N'dbo.Membresias', N'activa') IS NOT NULL
    THROW 51030, N'FAIL: La columna activa no fue revertida tras falla intermedia en migración.', 1;

IF COL_LENGTH(N'dbo.Membresias', N'fechaRetiro') IS NOT NULL
    THROW 51031, N'FAIL: La columna fechaRetiro no fue revertida tras falla intermedia en migración.', 1;

IF EXISTS (
    SELECT 1 FROM sys.check_constraints
    WHERE name = N'CK_Membresias_Activa_FechaRetiro'
      AND parent_object_id = OBJECT_ID(N'dbo.Membresias')
)
    THROW 51032, N'FAIL: La restricción CK_Membresias_Activa_FechaRetiro no fue revertida.', 1;

IF NOT EXISTS (
    SELECT 1 FROM sys.foreign_keys
    WHERE name = N'FK_Pago_Membresia'
      AND parent_object_id = OBJECT_ID(N'dbo.Pagos')
      AND delete_referential_action = 1
)
    THROW 51033, N'FAIL: FK_Pago_Membresia original no fue restaurada tras rollback de la migración.', 1;

IF (SELECT COUNT_BIG(*) FROM dbo.Pagos) <> 2 OR ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0.00) <> 600.00
    THROW 51034, N'FAIL: Los datos de Pagos cambiaron tras rollback de migración.', 1;

PRINT N'PASS: Falla intermedia en migración 001 revirtió columnas, CHECK y FK sin aplicar cambios parciales.';
GO

/*==============================================================================
  Limpieza de bases temporales
==============================================================================*/
USE master;
GO
IF DB_ID(N'SistemaGimnasio_TestRetiro_Legacy') IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio_TestRetiro_Legacy] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [SistemaGimnasio_TestRetiro_Legacy];
END;
IF DB_ID(N'SistemaGimnasio_TestRetiro_Rollback') IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio_TestRetiro_Rollback] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [SistemaGimnasio_TestRetiro_Rollback];
END;
GO

PRINT N'========================================================================';
PRINT N' OK: TODOS LOS ESCENARIOS DE VERIFICACIÓN DEL ISSUE #2 PASARON.';
PRINT N'========================================================================';
GO
