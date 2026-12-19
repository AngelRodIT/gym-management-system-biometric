/*
================================================================================
 Gym System - Migración 009: Índice de rechazos de acceso por huella (#59)
 Archivo: database/migrations/009_auditoria_rechazo_huella.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 002):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/009_auditoria_rechazo_huella.sql

 PROPÓSITO:
 - El rechazo por huella de un socio identificado (Vencido, SinPlan, PendienteInicio) se guarda en
   dbo.AuditoriaOperaciones con operacion = N'ACCESO_RECHAZO_HUELLA' y se deduplica por socio (entidadId) y motivo en una
   ventana de 60 s con INSERT ... WHERE NOT EXISTS (UPDLOCK, HOLDLOCK).
 - Este índice FILTRADO deja esa comprobación en el rango del socio y del motivo (poco volumen) y evita que el bloqueo
   de rango recaiga sobre la cola caliente de IX_AuditoriaOperaciones_FechaUtc, donde insertan cobros, sesiones y demás.
 - Solo añade un índice: no modifica filas, columnas ni permisos (el rol de la aplicación ya tiene SELECT, INSERT).
 - Idempotente: puede ejecutarse varias veces.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene dbo.AuditoriaOperaciones. Aplica antes la migración 002.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @FilasAntes BIGINT;
SELECT @FilasAntes = COUNT_BIG(*) FROM dbo.AuditoriaOperaciones;

BEGIN TRY
    BEGIN TRANSACTION;

    IF NOT EXISTS
    (
        SELECT 1
        FROM sys.indexes
        WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones')
          AND name = N'IX_AuditoriaOperaciones_RechazoHuella'
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE NONCLUSTERED INDEX IX_AuditoriaOperaciones_RechazoHuella
                ON dbo.AuditoriaOperaciones (entidadId, motivo, fechaUtc DESC)
                INCLUDE (categoria)
                WHERE operacion = N''ACCESO_RECHAZO_HUELLA'';
        ';
    END;

    DECLARE @FilasDespues BIGINT;
    SELECT @FilasDespues = COUNT_BIG(*) FROM dbo.AuditoriaOperaciones;

    IF @FilasAntes <> @FilasDespues
    BEGIN
        THROW 50109, N'ERROR: Inconsistencia detectada en el conteo de auditoría tras la migración 009. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 009 aplicada correctamente en [' + @DbName + N'] (índice de rechazos por huella listo).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
