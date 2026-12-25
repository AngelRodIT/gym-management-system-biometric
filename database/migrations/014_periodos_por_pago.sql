/*
================================================================================
 Gym System - Migración 014: Varios periodos de un plan en un solo pago (#60)
 Archivo: database/migrations/014_periodos_por_pago.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 013):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/014_periodos_por_pago.sql

 PROPÓSITO:
 - dbo.Pagos.Periodos: periodos del plan cobrados en el pago. Los pagos existentes y los que inserte una aplicación
   anterior, que no conoce la columna, quedan con 1 (DF_Pagos_Periodos).
 - CK_Pagos_Periodos_Rango: de 1 a 12. La aplicación ofrece 1, 2, 3 o 6.
 - CK_Pagos_Periodos_Coherente: con más de un periodo, el importe es exactamente PrecioPlanHistorico × Periodos y el pago
   lleva referencia y la vigencia completa que otorgó. Los pagos de un periodo no cambian de reglas.
 - No modifica importes, fechas, folios ni vigencias. No requiere permisos nuevos: el rol de la aplicación ya tiene
   SELECT e INSERT sobre dbo.Pagos y sigue sin UPDATE ni DELETE.
 - Idempotente y atómica. Reactiva una restricción que se hubiera deshabilitado.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF COL_LENGTH(N'dbo.Pagos', N'PrecioPlanHistorico') IS NULL
    OR COL_LENGTH(N'dbo.Pagos', N'VigenciaFinHistorico') IS NULL
    OR COL_LENGTH(N'dbo.Pagos', N'AplicaVigencia') IS NULL
BEGIN
    RAISERROR(N'ERROR: La tabla dbo.Pagos de [%s] no tiene las columnas de las migraciones 003, 005 y 006. Aplica antes las migraciones 001 a 013.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    DECLARE @PagosAntes BIGINT, @TotalAntes DECIMAL(18,2), @PagosDespues BIGINT, @TotalDespues DECIMAL(18,2);

    -- Bloqueo de tabla hasta el COMMIT: ningún puesto cobra mientras se añade la columna.
    SELECT @PagosAntes = COUNT_BIG(*), @TotalAntes = ISNULL(SUM(Monto), 0) FROM dbo.Pagos WITH (TABLOCKX, HOLDLOCK);

    IF COL_LENGTH(N'dbo.Pagos', N'Periodos') IS NULL
        EXEC sp_executesql N'ALTER TABLE dbo.Pagos ADD Periodos INT NOT NULL CONSTRAINT DF_Pagos_Periodos DEFAULT (1);';

    IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Periodos_Rango' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos WITH CHECK ADD CONSTRAINT CK_Pagos_Periodos_Rango
                CHECK (Periodos BETWEEN 1 AND 12);';
    ELSE IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Periodos_Rango' AND parent_object_id = OBJECT_ID(N'dbo.Pagos') AND is_disabled = 1)
        EXEC sp_executesql N'ALTER TABLE dbo.Pagos WITH CHECK CHECK CONSTRAINT CK_Pagos_Periodos_Rango;';

    -- Los IS NOT NULL son necesarios: un CHECK que evalúa a desconocido se da por cumplido.
    IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Periodos_Coherente' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
        EXEC sp_executesql N'
            ALTER TABLE dbo.Pagos WITH CHECK ADD CONSTRAINT CK_Pagos_Periodos_Coherente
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
                );';
    ELSE IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Periodos_Coherente' AND parent_object_id = OBJECT_ID(N'dbo.Pagos') AND is_disabled = 1)
        EXEC sp_executesql N'ALTER TABLE dbo.Pagos WITH CHECK CHECK CONSTRAINT CK_Pagos_Periodos_Coherente;';

    SELECT @PagosDespues = COUNT_BIG(*), @TotalDespues = ISNULL(SUM(Monto), 0) FROM dbo.Pagos;
    IF @PagosAntes <> @PagosDespues OR @TotalAntes <> @TotalDespues
        THROW 50140, N'La migración 014 cambió el número o el importe de los pagos; se revierte.', 1;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 014 aplicada correctamente en [' + @DbName + N'] (periodos por pago).';
    PRINT N'     Pagos=' + CAST(@PagosDespues AS NVARCHAR(20)) + N', TotalPagos=' + CAST(@TotalDespues AS NVARCHAR(30));
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
