/*
================================================================================
 Gym System - Verificación reproducible en SQL Server (Issue #3)
 Archivo: scripts/verify-ingresos-reportes.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express (modo sqlcmd)

 USO VÍA SQLCMD (desde la raíz del repositorio; -C solo en instancia local):
   sqlcmd -S .\SQLEXPRESS01 -E -b -C -i scripts/verify-ingresos-reportes.sql
   (con autenticación SQL en instancia aislada):
   sqlcmd -S localhost,1433 -U sa -P "<clave>" -C -b -i scripts/verify-ingresos-reportes.sql

 PROPÓSITO:
 - Usa únicamente una base temporal aislada y datos sintéticos (sin PII ni biometría).
 - Demuestra que el tablero (tarjetas + gráficos) y los reportes de detalle cuadran:
   1) Base vacía devuelve 0.00 en todos los acumulados y totales.
   2) Solo Pagos (Visitas vacía): el acumulado refleja los pagos (no cae a 0 por NULL).
   3) Solo Visitas (Pagos vacía): acumulados, gráfico semanal, semanas del mes y
      acumulado mensual por año reflejan las visitas.
   4) Cruce de año (Lun 2025-12-29 a Dom 2026-01-04), límites de fin de día
      (00:00:00.000, 23:59:59.997, 00:00:00.000 siguiente) e independencia de
      @@DATEFIRST (SET DATEFIRST 7 y SET DATEFIRST 1).
   5) Criterio contable de planes retirados (#20 menor):
      - Planes retirados sin socios activos NO ensucian ObtenerReporteMembresiasActivos.
      - Planes retirados con socios activos SÍ aparecen y cuadran con ObtenerTotalEsperadoPagado.
      - Pagos históricos de planes retirados SÍ cuentan en todos los ingresos históricos.
   6) Ventas de productos (migración 016) en dbo.vw_Ingresos: suman el día de la venta y una
      cancelación resta el día en que se cancela; cuadra con la suma directa.
 - Elimina la base temporal al finalizar.
================================================================================
*/

:on error exit

SET NOCOUNT ON;
GO

USE master;
GO

PRINT N'========================================================================';
PRINT N' [Issue #3] Iniciando verificación reproducible de ingresos y reportes';
PRINT N'========================================================================';
GO

IF DB_ID(N'SistemaGimnasio_TestIngresos') IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio_TestIngresos] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [SistemaGimnasio_TestIngresos];
END;
GO

CREATE DATABASE [SistemaGimnasio_TestIngresos];
GO

USE [SistemaGimnasio_TestIngresos];
GO

/*==============================================================================
  ESQUEMA BASE (idéntico a database/SistemaGimnasio.sql tras #20)
==============================================================================*/
CREATE TABLE dbo.Membresias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    duracion INT NOT NULL,
    precio DECIMAL(10,2) NOT NULL,
    unidadDuracion NVARCHAR(20) NOT NULL,
    activa BIT NOT NULL CONSTRAINT DF_Membresias_Activa DEFAULT (1),
    fechaRetiro DATETIME NULL,
    CONSTRAINT CK_Membresias_Activa_FechaRetiro
        CHECK (activa = 0 OR fechaRetiro IS NULL)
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
ON DELETE NO ACTION;
GO

/*==============================================================================
  ESCENARIO 1: Base completamente vacía devuelve 0.00 en todos los reportes
==============================================================================*/
PRINT N'--- Escenario 1: Base vacía ---';

DECLARE @FechaInicioDia DATETIME = '2026-01-01T00:00:00';
DECLARE @FinExclusivoDia DATETIME = '2026-01-02T00:00:00';
DECLARE @Lunes DATETIME = '2025-12-29T00:00:00';
DECLARE @FinExclusivoSemana DATETIME = '2026-01-05T00:00:00';
DECLARE @InicioMes DATETIME = '2026-01-01T00:00:00';
DECLARE @FinExclusivoMes DATETIME = '2026-02-01T00:00:00';

DECLARE @TotalGeneral DECIMAL(18,2);
DECLARE @TotalDia DECIMAL(18,2);
DECLARE @TotalSemana DECIMAL(18,2);
DECLARE @TotalMes DECIMAL(18,2);
DECLARE @TotalEsperado DECIMAL(18,2);
DECLARE @FilasActivos INT;
DECLARE @SumaGraficoSemana DECIMAL(18,2);
DECLARE @SumaGraficoSemanasMes DECIMAL(18,2);
DECLARE @SumaMensualAnual DECIMAL(18,2);
DECLARE @SumaDetallePagos DECIMAL(18,2);
DECLARE @SumaDetalleVisitas DECIMAL(18,2);
DECLARE @TotalIdsVisitas INT;

SELECT @TotalGeneral =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @TotalDia =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= @FechaInicioDia AND Fecha < @FinExclusivoDia), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= @FechaInicioDia AND Fecha < @FinExclusivoDia), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @TotalSemana =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= @Lunes AND Fecha < @FinExclusivoSemana), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= @Lunes AND Fecha < @FinExclusivoSemana), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @TotalMes =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= @InicioMes AND Fecha < @FinExclusivoMes), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= @InicioMes AND Fecha < @FinExclusivoMes), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @TotalEsperado = CAST(ISNULL(SUM(TotalEsperado), 0) AS DECIMAL(18, 2))
FROM (
    SELECT m.Precio * COUNT(DISTINCT u.Id) AS TotalEsperado
    FROM dbo.Membresias m
    LEFT JOIN dbo.Miembros u ON m.Id = u.IdMembresia AND u.Estado = 'Activo'
    GROUP BY m.Id, m.Precio, m.activa
    HAVING m.activa = 1 OR COUNT(DISTINCT u.Id) > 0
) AS Totales;

SELECT @FilasActivos = COUNT(*)
FROM (
    SELECT m.Id
    FROM dbo.Membresias m
    LEFT JOIN dbo.Miembros u ON m.Id = u.IdMembresia AND u.Estado = 'Activo'
    GROUP BY m.Id, m.Nombre, m.Precio, m.activa
    HAVING m.activa = 1 OR COUNT(DISTINCT u.Id) > 0
) AS Reporte;

WITH MovSem AS (
    SELECT CONVERT(date, Fecha) AS FechaDia, Monto AS Importe
    FROM dbo.Pagos WHERE Fecha >= @Lunes AND Fecha < @FinExclusivoSemana
    UNION ALL
    SELECT CONVERT(date, Fecha) AS FechaDia, Precio AS Importe
    FROM dbo.Visitas WHERE Fecha >= @Lunes AND Fecha < @FinExclusivoSemana
)
SELECT @SumaGraficoSemana = ISNULL(SUM(Importe), 0) FROM MovSem;

WITH MovMes AS (
    SELECT
        DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
        Monto AS Importe
    FROM dbo.Pagos WHERE Fecha >= @InicioMes AND Fecha < @FinExclusivoMes
    UNION ALL
    SELECT
        DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
        Precio AS Importe
    FROM dbo.Visitas WHERE Fecha >= @InicioMes AND Fecha < @FinExclusivoMes
)
SELECT @SumaGraficoSemanasMes = ISNULL(SUM(Importe), 0) FROM MovMes;

WITH MovAnio AS (
    SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Monto AS Importe FROM dbo.Pagos
    UNION ALL
    SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Precio AS Importe FROM dbo.Visitas
)
SELECT @SumaMensualAnual = ISNULL(SUM(Importe), 0) FROM MovAnio;

SELECT @SumaDetallePagos = ISNULL(SUM(p.Monto), 0)
FROM dbo.Pagos p
LEFT JOIN dbo.Membresias m ON p.IdMembresia = m.Id
WHERE p.Fecha >= @Lunes AND p.Fecha < @FinExclusivoSemana;

SELECT @SumaDetalleVisitas = ISNULL(SUM(v.Precio), 0), @TotalIdsVisitas = COUNT(*)
FROM dbo.Visitas v
WHERE v.Fecha >= @Lunes AND v.Fecha < @FinExclusivoSemana;

IF @TotalGeneral <> 0.00 OR @TotalDia <> 0.00 OR @TotalSemana <> 0.00 OR @TotalMes <> 0.00
   OR @TotalEsperado <> 0.00 OR @FilasActivos <> 0
   OR @SumaGraficoSemana <> 0.00 OR @SumaGraficoSemanasMes <> 0.00 OR @SumaMensualAnual <> 0.00
   OR @SumaDetallePagos <> 0.00 OR @SumaDetalleVisitas <> 0.00 OR @TotalIdsVisitas <> 0
BEGIN
    THROW 51001, N'FALLO Escenario 1: Una base vacía debe devolver 0.00 en todos los acumulados y reportes.', 1;
END;

PRINT N'[PASS] Escenario 1: Base vacía devuelve 0.00 en todos los totales y reportes.';
GO

/*==============================================================================
  ESCENARIO 2: Solo Pagos (Visitas vacía) - el acumulado refleja los pagos
==============================================================================*/
PRINT N'--- Escenario 2: Solo Pagos (Visitas vacía) ---';

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion, activa, fechaRetiro)
VALUES (N'Plan Mensual Sintético', 1, 500.00, N'Meses', 1, NULL);

DECLARE @IdPlanMensual BIGINT = SCOPE_IDENTITY();

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto)
VALUES
    (@IdPlanMensual, '2026-01-02T10:15:00', 500.00),
    (@IdPlanMensual, '2026-01-03T18:30:00', 250.00);

DECLARE @TotalSoloPagos DECIMAL(18,2);
DECLARE @SemanaSoloPagos DECIMAL(18,2);
DECLARE @MesSoloPagos DECIMAL(18,2);
DECLARE @GraficoSemanasMesSoloPagos DECIMAL(18,2);
DECLARE @MensualAnualSoloPagos DECIMAL(18,2);

SELECT @TotalSoloPagos =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @SemanaSoloPagos =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @MesSoloPagos =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

WITH MovMes AS (
    SELECT
        DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
        Monto AS Importe
    FROM dbo.Pagos WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'
    UNION ALL
    SELECT
        DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
        Precio AS Importe
    FROM dbo.Visitas WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'
)
SELECT @GraficoSemanasMesSoloPagos = ISNULL(SUM(Importe), 0) FROM MovMes;

WITH MovAnio AS (
    SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Monto AS Importe FROM dbo.Pagos
    UNION ALL
    SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Precio AS Importe FROM dbo.Visitas
)
SELECT @MensualAnualSoloPagos = ISNULL(SUM(Importe), 0) FROM MovAnio;

IF @TotalSoloPagos <> 750.00 OR @SemanaSoloPagos <> 750.00 OR @MesSoloPagos <> 750.00
   OR @GraficoSemanasMesSoloPagos <> 750.00 OR @MensualAnualSoloPagos <> 750.00
BEGIN
    THROW 51002, N'FALLO Escenario 2: Con solo Pagos y Visitas vacía el acumulado debe ser 750.00.', 1;
END;

PRINT N'[PASS] Escenario 2: Solo Pagos devuelve 750.00 de forma consistente.';
GO

/*==============================================================================
  ESCENARIO 3: Solo Visitas (Pagos vacía) con centavos significativos (45.57 y 0.01)
  - Verifica que el segundo decimal NO se pierda al sumar Pagos + Visitas
    (garantiza precisión y escala explícita DECIMAL(18, 2) en todas las tarjetas,
     gráficos y detalle).
==============================================================================*/
PRINT N'--- Escenario 3: Solo Visitas (Pagos vacía) con centavos 45.57 y 0.01 ---';

DELETE FROM dbo.Pagos;

INSERT INTO dbo.Visitas (nombre, fecha, precio)
VALUES
    (N'Visita Sintética Centavos 1', '2026-01-02T09:00:00', 45.57);

DECLARE @TotalSoloVisita4557 DECIMAL(18,2);
DECLARE @DiaSoloVisita4557 DECIMAL(18,2);
DECLARE @SemanaSoloVisita4557 DECIMAL(18,2);
DECLARE @MesSoloVisita4557 DECIMAL(18,2);
DECLARE @EscalaTotal INT;
DECLARE @GraficoSemana4557 DECIMAL(18,2);
DECLARE @DetalleVisitas4557 DECIMAL(18,2);

SELECT
    @TotalSoloVisita4557 = TotalExpr,
    @EscalaTotal = CAST(SQL_VARIANT_PROPERTY(TotalExpr, 'Scale') AS INT)
FROM (
    SELECT
        CAST(
            CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0) AS DECIMAL(18, 2)) +
            CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas), 0) AS DECIMAL(18, 2))
        AS DECIMAL(18, 2)) AS TotalExpr
) AS Calc;

SELECT @DiaSoloVisita4557 =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2026-01-02T00:00:00' AND Fecha < '2026-01-03T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2026-01-02T00:00:00' AND Fecha < '2026-01-03T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @SemanaSoloVisita4557 =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @MesSoloVisita4557 =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

WITH MovSem4557 AS (
    SELECT CONVERT(date, Fecha) AS FechaDia, Monto AS Importe
    FROM dbo.Pagos WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'
    UNION ALL
    SELECT CONVERT(date, Fecha) AS FechaDia, Precio AS Importe
    FROM dbo.Visitas WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'
)
SELECT @GraficoSemana4557 = ISNULL(SUM(Importe), 0) FROM MovSem4557;

SELECT @DetalleVisitas4557 = ISNULL(SUM(v.Precio), 0)
FROM dbo.Visitas v
WHERE v.Fecha >= '2025-12-29T00:00:00' AND v.Fecha < '2026-01-05T00:00:00';

IF @EscalaTotal <> 2
   OR @TotalSoloVisita4557 <> 45.57
   OR @DiaSoloVisita4557 <> 45.57
   OR @SemanaSoloVisita4557 <> 45.57
   OR @MesSoloVisita4557 <> 45.57
   OR @GraficoSemana4557 <> 45.57
   OR @DetalleVisitas4557 <> 45.57
BEGIN
    THROW 51003, N'FALLO Escenario 3a: Visita única de 45.57 con Pagos vacía debe conservar exactamente 45.57 y escala 2 en todas las tarjetas y gráficos.', 1;
END;

INSERT INTO dbo.Visitas (nombre, fecha, precio)
VALUES
    (N'Visita Sintética Centavos 2', '2026-01-04T23:59:59.997', 0.01);

DECLARE @DiaSoloVisita001 DECIMAL(18,2);
DECLARE @TotalSoloVisitas DECIMAL(18,2);
DECLARE @SemanaSoloVisitas DECIMAL(18,2);
DECLARE @MesSoloVisitas DECIMAL(18,2);
DECLARE @GraficoSemanaSoloVisitas DECIMAL(18,2);
DECLARE @GraficoSemanasMesSoloVisitas DECIMAL(18,2);
DECLARE @MensualAnualSoloVisitas DECIMAL(18,2);
DECLARE @DetalleVisitas DECIMAL(18,2);
DECLARE @DetalleVisitasCount INT;

SELECT @DiaSoloVisita001 =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2026-01-04T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2026-01-04T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @TotalSoloVisitas =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @SemanaSoloVisitas =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @MesSoloVisitas =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

WITH MovSem AS (
    SELECT CONVERT(date, Fecha) AS FechaDia, Monto AS Importe
    FROM dbo.Pagos WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'
    UNION ALL
    SELECT CONVERT(date, Fecha) AS FechaDia, Precio AS Importe
    FROM dbo.Visitas WHERE Fecha >= '2025-12-29T00:00:00' AND Fecha < '2026-01-05T00:00:00'
)
SELECT @GraficoSemanaSoloVisitas = ISNULL(SUM(Importe), 0) FROM MovSem;

WITH MovMes AS (
    SELECT
        DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
        Monto AS Importe
    FROM dbo.Pagos WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'
    UNION ALL
    SELECT
        DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
        Precio AS Importe
    FROM dbo.Visitas WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-02-01T00:00:00'
)
SELECT @GraficoSemanasMesSoloVisitas = ISNULL(SUM(Importe), 0) FROM MovMes;

WITH MovAnio AS (
    SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Monto AS Importe FROM dbo.Pagos
    UNION ALL
    SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Precio AS Importe FROM dbo.Visitas
)
SELECT @MensualAnualSoloVisitas = ISNULL(SUM(Importe), 0) FROM MovAnio;

SELECT @DetalleVisitas = ISNULL(SUM(v.Precio), 0), @DetalleVisitasCount = COUNT(*)
FROM dbo.Visitas v
WHERE v.Fecha >= '2025-12-29T00:00:00' AND v.Fecha < '2026-01-05T00:00:00';

IF @DiaSoloVisita001 <> 0.01
   OR @TotalSoloVisitas <> 45.58 OR @SemanaSoloVisitas <> 45.58 OR @MesSoloVisitas <> 45.58
   OR @GraficoSemanaSoloVisitas <> 45.58 OR @GraficoSemanasMesSoloVisitas <> 45.58
   OR @MensualAnualSoloVisitas <> 45.58 OR @DetalleVisitas <> 45.58 OR @DetalleVisitasCount <> 2
BEGIN
    THROW 51003, N'FALLO Escenario 3b: Con visitas 45.57 + 0.01 y Pagos vacía el día 04/01 debe ser 0.01 y todos los totales/gráficos 45.58.', 1;
END;

PRINT N'[PASS] Escenario 3: Solo Visitas preserva el segundo decimal (45.57, 0.01 y acumulado 45.58 con escala 2) en tarjetas, gráficos y detalle.';
GO

/*==============================================================================
  ESCENARIO 4: Cruce de año, fin de día (23:59:59.997) e independencia de DATEFIRST
  Semana evaluada: Lunes 2025-12-29 a Domingo 2026-01-04
  Rango semiabierto: [2025-12-29 00:00:00.000, 2026-01-05 00:00:00.000)
==============================================================================*/
PRINT N'--- Escenario 4: Cruce de año, fin de día y DATEFIRST 7 vs 1 ---';

DELETE FROM dbo.Pagos;
DELETE FROM dbo.Visitas;

DECLARE @IdPlan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias ORDER BY id);

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto)
VALUES
    -- Fuera de semana (domingo previo a las 23:59:59.997)
    (@IdPlan, '2025-12-28T23:59:59.997', 999.00),
    -- Inicio exacto de semana (lunes 00:00:00.000)
    (@IdPlan, '2025-12-29T00:00:00.000', 400.00),
    -- Fin de año / fin de día (miércoles 23:59:59.997)
    (@IdPlan, '2025-12-31T23:59:59.997', 350.00),
    -- Inicio de año nuevo (jueves 00:00:00.000)
    (@IdPlan, '2026-01-01T00:00:00.000', 250.00),
    -- Fuera de semana (lunes siguiente 00:00:00.000, sí pertenece a enero 2026)
    (@IdPlan, '2026-01-05T00:00:00.000', 888.00);

INSERT INTO dbo.Visitas (nombre, fecha, precio)
VALUES
    -- Fuera de semana (domingo previo 23:59:59.997)
    (N'Visita Previa', '2025-12-28T23:59:59.997', 111.00),
    -- Fin de año / fin de día
    (N'Visita Fin Año', '2025-12-31T23:59:59.997', 60.00),
    -- Inicio de año nuevo
    (N'Visita Año Nuevo', '2026-01-01T00:00:00.000', 50.00),
    -- Fin exacto de semana (domingo 23:59:59.997)
    (N'Visita Domingo Cierre', '2026-01-04T23:59:59.997', 70.00),
    -- Fuera de semana (lunes siguiente 00:00:00.000, sí pertenece a enero 2026)
    (N'Visita Lunes Siguiente', '2026-01-05T00:00:00.000', 222.00);

-- Probar la misma conciliación bajo DATEFIRST 7 (Domingo) y DATEFIRST 1 (Lunes)
DECLARE @DateFirstPrueba INT = 7;
WHILE @DateFirstPrueba IN (7, 1)
BEGIN
    IF @DateFirstPrueba = 7 SET DATEFIRST 7;
    ELSE SET DATEFIRST 1;

    DECLARE @LunesCruce DATETIME = '2025-12-29T00:00:00';
    DECLARE @FinExclSemanaCruce DATETIME = '2026-01-05T00:00:00';
    DECLARE @InicioEne DATETIME = '2026-01-01T00:00:00';
    DECLARE @FinExclEne DATETIME = '2026-02-01T00:00:00';

    DECLARE @TarjetaSemana DECIMAL(18,2);
    DECLARE @GraficoSemana DECIMAL(18,2);
    DECLARE @DetallePagosSemana DECIMAL(18,2);
    DECLARE @DetalleVisitasSemana DECIMAL(18,2);
    DECLARE @TarjetaDia31Dic DECIMAL(18,2);
    DECLARE @TarjetaDia01Ene DECIMAL(18,2);
    DECLARE @TarjetaMesEne DECIMAL(18,2);
    DECLARE @GraficoSemanasEne DECIMAL(18,2);
    DECLARE @Sem1Ene DECIMAL(18,2);
    DECLARE @Sem2Ene DECIMAL(18,2);
    DECLARE @TotalAcumulado DECIMAL(18,2);
    DECLARE @SumaMensualPorAnio DECIMAL(18,2);

    SELECT @TarjetaSemana =
        CAST(
            CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= @LunesCruce AND Fecha < @FinExclSemanaCruce), 0) AS DECIMAL(18, 2)) +
            CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= @LunesCruce AND Fecha < @FinExclSemanaCruce), 0) AS DECIMAL(18, 2))
        AS DECIMAL(18, 2));

    WITH MovSem AS (
        SELECT CONVERT(date, Fecha) AS FechaDia, Monto AS Importe
        FROM dbo.Pagos WHERE Fecha >= @LunesCruce AND Fecha < @FinExclSemanaCruce
        UNION ALL
        SELECT CONVERT(date, Fecha) AS FechaDia, Precio AS Importe
        FROM dbo.Visitas WHERE Fecha >= @LunesCruce AND Fecha < @FinExclSemanaCruce
    )
    SELECT @GraficoSemana = ISNULL(SUM(TotalDia), 0)
    FROM (
        SELECT FechaDia, SUM(Importe) AS TotalDia
        FROM MovSem
        GROUP BY FechaDia
    ) AS PorDia;

    SELECT @DetallePagosSemana = ISNULL(SUM(p.Monto), 0)
    FROM dbo.Pagos p
    LEFT JOIN dbo.Membresias m ON p.IdMembresia = m.Id
    WHERE p.Fecha >= @LunesCruce AND p.Fecha < @FinExclSemanaCruce;

    SELECT @DetalleVisitasSemana = ISNULL(SUM(v.Precio), 0)
    FROM dbo.Visitas v
    WHERE v.Fecha >= @LunesCruce AND v.Fecha < @FinExclSemanaCruce;

    SELECT @TarjetaDia31Dic =
        CAST(
            CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2025-12-31T00:00:00' AND Fecha < '2026-01-01T00:00:00'), 0) AS DECIMAL(18, 2)) +
            CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2025-12-31T00:00:00' AND Fecha < '2026-01-01T00:00:00'), 0) AS DECIMAL(18, 2))
        AS DECIMAL(18, 2));

    SELECT @TarjetaDia01Ene =
        CAST(
            CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-01-02T00:00:00'), 0) AS DECIMAL(18, 2)) +
            CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= '2026-01-01T00:00:00' AND Fecha < '2026-01-02T00:00:00'), 0) AS DECIMAL(18, 2))
        AS DECIMAL(18, 2));

    SELECT @TarjetaMesEne =
        CAST(
            CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= @InicioEne AND Fecha < @FinExclEne), 0) AS DECIMAL(18, 2)) +
            CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas WHERE Fecha >= @InicioEne AND Fecha < @FinExclEne), 0) AS DECIMAL(18, 2))
        AS DECIMAL(18, 2));

    WITH MovEne AS (
        SELECT
            DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
            Monto AS Importe
        FROM dbo.Pagos WHERE Fecha >= @InicioEne AND Fecha < @FinExclEne
        UNION ALL
        SELECT
            DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, Fecha)) % 7 + 7) % 7), CONVERT(date, Fecha)) AS LunesSemana,
            Precio AS Importe
        FROM dbo.Visitas WHERE Fecha >= @InicioEne AND Fecha < @FinExclEne
    ),
    SemEne AS (
        SELECT LunesSemana, SUM(Importe) AS TotalMonto
        FROM MovEne
        GROUP BY LunesSemana
    )
    SELECT
        @GraficoSemanasEne = ISNULL(SUM(TotalMonto), 0),
        @Sem1Ene = ISNULL(SUM(CASE WHEN LunesSemana = '2025-12-29' THEN TotalMonto ELSE 0 END), 0),
        @Sem2Ene = ISNULL(SUM(CASE WHEN LunesSemana = '2026-01-05' THEN TotalMonto ELSE 0 END), 0)
    FROM SemEne;

    SELECT @TotalAcumulado =
        CAST(
            CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0) AS DECIMAL(18, 2)) +
            CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas), 0) AS DECIMAL(18, 2))
        AS DECIMAL(18, 2));

    WITH MovAnio AS (
        SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Monto AS Importe FROM dbo.Pagos
        UNION ALL
        SELECT YEAR(Fecha) AS Anio, MONTH(Fecha) AS Mes, Precio AS Importe FROM dbo.Visitas
    )
    SELECT @SumaMensualPorAnio = ISNULL(SUM(TotalGeneral), 0)
    FROM (
        SELECT Anio, Mes, SUM(Importe) AS TotalGeneral
        FROM MovAnio
        GROUP BY Anio, Mes
    ) AS PorMes;

    IF @TarjetaSemana <> 1180.00
       OR @GraficoSemana <> 1180.00
       OR (@DetallePagosSemana + @DetalleVisitasSemana) <> 1180.00
       OR @TarjetaDia31Dic <> 410.00
       OR @TarjetaDia01Ene <> 300.00
       OR @TarjetaMesEne <> 1480.00
       OR @GraficoSemanasEne <> 1480.00
       OR @Sem1Ene <> 370.00
       OR @Sem2Ene <> 1110.00
       OR @TotalAcumulado <> 3400.00
       OR @SumaMensualPorAnio <> 3400.00
    BEGIN
        THROW 51004, N'FALLO Escenario 4: Descuadre en cruce de año, fin de día o cambio de DATEFIRST.', 1;
    END;

    IF @DateFirstPrueba = 7 SET @DateFirstPrueba = 1;
    ELSE SET @DateFirstPrueba = 0;
END;

PRINT N'[PASS] Escenario 4: Cruce de año (1180.00), bordes 23:59:59.997 / 00:00:00.000, mes (1480.00) y total (3400.00) cuadran bajo DATEFIRST 7 y 1.';
GO

/*==============================================================================
  ESCENARIO 5: Criterio contable para planes retirados (menor de #20)
  - Plan activo con socios -> aparece con conteo y esperado real
  - Plan activo sin socios -> aparece con 0 / 0.00 (plan vigente)
  - Plan retirado con socio activo -> aparece (conserva esperado vigente)
  - Plan retirado sin socios activos -> NO aparece en activos (no ensucia),
    pero sus pagos históricos SÍ cuentan en ingresos históricos y pagos recientes.
==============================================================================*/
PRINT N'--- Escenario 5: Planes retirados (criterio contable) ---';

DELETE FROM dbo.Pagos;
DELETE FROM dbo.Visitas;
DELETE FROM dbo.Miembros;
DELETE FROM dbo.Membresias;

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion, activa, fechaRetiro)
VALUES
    (N'Plan Activo Con Socios', 1, 500.00, N'Meses', 1, NULL),
    (N'Plan Activo Sin Socios', 1, 300.00, N'Meses', 1, NULL),
    (N'Plan Retirado Con Socio Activo', 1, 450.00, N'Meses', 0, '2026-01-10T12:00:00'),
    (N'Plan Retirado Sin Socios Activos', 1, 600.00, N'Meses', 0, '2026-01-05T12:00:00');

DECLARE @IdActivoCon BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Activo Con Socios');
DECLARE @IdRetiradoCon BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Retirado Con Socio Activo');
DECLARE @IdRetiradoSin BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Retirado Sin Socios Activos');

INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia)
VALUES
    (N'Socio Sintético 1', N'Activo', '2026-01-01', '2026-01-01', '2026-02-01', @IdActivoCon),
    (N'Socio Sintético 2', N'Activo', '2026-01-02', '2026-01-02', '2026-02-02', @IdActivoCon),
    (N'Socio Sintético 3', N'Inactivo', '2025-11-01', '2025-11-01', '2025-12-01', @IdActivoCon),
    (N'Socio Sintético 4', N'Activo', '2026-01-03', '2026-01-03', '2026-02-03', @IdRetiradoCon),
    (N'Socio Sintético 5', N'Inactivo', '2025-10-01', '2025-10-01', '2025-11-01', @IdRetiradoSin);

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto)
VALUES
    (@IdActivoCon, '2026-01-02T10:00:00', 500.00),
    (@IdRetiradoCon, '2026-01-03T11:00:00', 450.00),
    (@IdRetiradoSin, '2026-01-04T12:00:00', 600.00);

DECLARE @CantidadFilasReporte INT;
DECLARE @ApareceRetiradoSinSocios INT;
DECLARE @SumaReporteActivos DECIMAL(18,2);
DECLARE @TotalEsperadoQuery DECIMAL(18,2);
DECLARE @TotalPagosHistoricosRange DECIMAL(18,2);
DECLARE @TotalGlobalConRetirados DECIMAL(18,2);
DECLARE @RecientesConRetiradoSin INT;

SELECT
    @CantidadFilasReporte = COUNT(*),
    @ApareceRetiradoSinSocios = SUM(CASE WHEN NombreMembresia = N'Plan Retirado Sin Socios Activos' THEN 1 ELSE 0 END),
    @SumaReporteActivos = ISNULL(SUM(TotalEsperado), 0)
FROM (
    SELECT
        m.Id AS IdMembresia,
        m.Nombre AS NombreMembresia,
        m.Precio,
        COUNT(DISTINCT u.Id) AS TotalUsuarios,
        (m.Precio * COUNT(DISTINCT u.Id)) AS TotalEsperado
    FROM dbo.Membresias m
    LEFT JOIN dbo.Miembros u ON m.Id = u.IdMembresia AND u.Estado = 'Activo'
    GROUP BY m.Id, m.Nombre, m.Precio, m.activa
    HAVING m.activa = 1 OR COUNT(DISTINCT u.Id) > 0
) AS Reporte;

SELECT @TotalEsperadoQuery = ISNULL(SUM(TotalEsperado), 0)
FROM (
    SELECT
        m.Precio * COUNT(DISTINCT u.Id) AS TotalEsperado
    FROM dbo.Membresias m
    LEFT JOIN dbo.Miembros u ON m.Id = u.IdMembresia AND u.Estado = 'Activo'
    GROUP BY m.Id, m.Precio, m.activa
    HAVING m.activa = 1 OR COUNT(DISTINCT u.Id) > 0
) AS Totales;

SELECT @TotalPagosHistoricosRange = ISNULL(SUM(TotalMonto), 0)
FROM (
    SELECT
        p.IdMembresia,
        ISNULL(m.Nombre, 'Sin Membresía') AS NombreMembresia,
        ISNULL(SUM(p.Monto), 0) AS TotalMonto
    FROM dbo.Pagos p
    LEFT JOIN dbo.Membresias m ON p.IdMembresia = m.Id
    WHERE p.Fecha >= '2026-01-01T00:00:00' AND p.Fecha < '2026-02-01T00:00:00'
    GROUP BY p.IdMembresia, m.Nombre
) AS PagosRange;

SELECT @TotalGlobalConRetirados =
    CAST(
        CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0) AS DECIMAL(18, 2)) +
        CAST(ISNULL((SELECT SUM(Precio) FROM dbo.Visitas), 0) AS DECIMAL(18, 2))
    AS DECIMAL(18, 2));

SELECT @RecientesConRetiradoSin = COUNT(*)
FROM (
    SELECT TOP 10
        ISNULL(me.nombre, 'Sin Membresía') AS NombreMembresia,
        p.Monto,
        p.Fecha
    FROM dbo.Pagos p
    LEFT JOIN dbo.Membresias me ON p.IdMembresia = me.id
    ORDER BY p.Fecha DESC, p.id DESC
) AS Recientes
WHERE NombreMembresia = N'Plan Retirado Sin Socios Activos';

IF @CantidadFilasReporte <> 3
   OR @ApareceRetiradoSinSocios <> 0
   OR @SumaReporteActivos <> 1450.00
   OR @TotalEsperadoQuery <> 1450.00
   OR @TotalPagosHistoricosRange <> 1550.00
   OR @TotalGlobalConRetirados <> 1550.00
   OR @RecientesConRetiradoSin <> 1
BEGIN
    THROW 51005, N'FALLO Escenario 5: Criterio contable de planes retirados no se cumple.', 1;
END;

PRINT N'[PASS] Escenario 5: Planes retirados sin socios activos se excluyen del reporte de activos (3 filas, esperado 1450.00), y sus pagos históricos se conservan (1550.00).';
GO

/*==============================================================================
  ESCENARIO 6: Ventas de productos (migración 016) en la fuente única dbo.vw_Ingresos
  - Las ventas suman el día en que se hacen; una cancelación resta su total el día en que se cancela, no el de la venta.
  - La suma por la vista coincide con la suma directa de Pagos + Visitas + Ventas - canceladas y conserva los centavos.
  - Tablas reducidas a las columnas que lee la vista; la vista es la de database/SistemaGimnasio.sql.
==============================================================================*/
PRINT N'--- Escenario 6: Ventas de productos y cancelaciones ---';

CREATE TABLE dbo.Ventas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    FechaHora DATETIME NOT NULL,
    Total DECIMAL(10,2) NOT NULL
);

CREATE TABLE dbo.VentasCanceladas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    VentaId BIGINT NOT NULL REFERENCES dbo.Ventas (id),
    FechaHora DATETIME NOT NULL
);
GO

CREATE OR ALTER VIEW dbo.vw_Ingresos
AS
    SELECT N'MEMBRESIA' AS Origen, p.id AS OrigenId, p.Fecha AS Fecha, p.Monto AS Importe
    FROM dbo.Pagos AS p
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

-- Martes 3 y miércoles 4 de marzo de 2026: una venta del martes se cancela el miércoles; otra del miércoles, el mismo día.
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) SELECT MIN(id), '2026-03-03T10:00:00', 450.00 FROM dbo.Membresias;
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita marzo', '2026-03-04T09:00:00', 60.00);
INSERT INTO dbo.Ventas (FechaHora, Total) VALUES ('2026-03-03T23:59:59.997', 85.57), ('2026-03-04T08:00:00', 20.01), ('2026-03-04T12:00:00', 30.00);
INSERT INTO dbo.VentasCanceladas (VentaId, FechaHora) VALUES (1, '2026-03-04T10:00:00'), (3, '2026-03-04T12:30:00');

DECLARE @Martes DECIMAL(18,2), @Miercoles DECIMAL(18,2), @Semana DECIMAL(18,2), @General DECIMAL(18,2), @Directa DECIMAL(18,2), @Escala INT;

SELECT @Martes = CAST(ISNULL(SUM(CAST(i.Importe AS DECIMAL(18, 2))), 0) AS DECIMAL(18, 2)) FROM dbo.vw_Ingresos AS i WHERE i.Fecha >= '2026-03-03' AND i.Fecha < '2026-03-04';
SELECT @Miercoles = CAST(ISNULL(SUM(CAST(i.Importe AS DECIMAL(18, 2))), 0) AS DECIMAL(18, 2)) FROM dbo.vw_Ingresos AS i WHERE i.Fecha >= '2026-03-04' AND i.Fecha < '2026-03-05';
SELECT @Semana = CAST(ISNULL(SUM(CAST(i.Importe AS DECIMAL(18, 2))), 0) AS DECIMAL(18, 2)) FROM dbo.vw_Ingresos AS i WHERE i.Fecha >= '2026-03-02' AND i.Fecha < '2026-03-09';
SELECT @General = CAST(ISNULL(SUM(CAST(i.Importe AS DECIMAL(18, 2))), 0) AS DECIMAL(18, 2)) FROM dbo.vw_Ingresos AS i;
SELECT @Directa = CAST(
    ISNULL((SELECT SUM(Monto) FROM dbo.Pagos), 0) + ISNULL((SELECT SUM(precio) FROM dbo.Visitas), 0) + ISNULL((SELECT SUM(Total) FROM dbo.Ventas), 0)
    - ISNULL((SELECT SUM(s.Total) FROM dbo.VentasCanceladas AS c INNER JOIN dbo.Ventas AS s ON s.id = c.VentaId), 0) AS DECIMAL(18, 2));
SELECT @Escala = CAST(SQL_VARIANT_PROPERTY(CAST(@Martes AS SQL_VARIANT), 'Scale') AS INT);

-- Martes: 450.00 + 85.57 (la venta, aunque luego se cancele). Miércoles: 60.00 + 20.01 + 30.00 - 85.57 - 30.00 = -5.56.
IF @Martes <> 535.57 OR @Miercoles <> -5.56 OR @Semana <> 530.01 OR @General <> @Directa OR @Escala <> 2
BEGIN
    THROW 51006, N'FALLO Escenario 6: Las ventas de productos o sus cancelaciones no cuadran en dbo.vw_Ingresos.', 1;
END;

PRINT N'[PASS] Escenario 6: Ventas en el día de la venta (martes 535.57) y cancelaciones en el día en que se cancelan (miércoles -5.56); la vista cuadra con la suma directa (' + CAST(@General AS NVARCHAR(30)) + N').';
GO

/*==============================================================================
  LIMPIEZA FINAL DE BASE TEMPORAL
==============================================================================*/
USE master;
GO

IF DB_ID(N'SistemaGimnasio_TestIngresos') IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio_TestIngresos] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [SistemaGimnasio_TestIngresos];
END;
GO

PRINT N'========================================================================';
PRINT N' [Issue #3] VERIFICACIÓN SQL SERVER COMPLETADA: 6/6 ESCENARIOS PASS';
PRINT N'========================================================================';
GO
