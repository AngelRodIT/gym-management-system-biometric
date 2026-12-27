/*
================================================================================
 Gym System - Migración 015: Índice de sesiones por operador (#108)
 Archivo: database/migrations/015_indice_sesiones_operador.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 014):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/015_indice_sesiones_operador.sql

 PROPÓSITO:
 - Restablecer una clave, desactivar una cuenta y cambiar la clave propia cierran sesiones con
   UPDATE dbo.SesionesOperador ... WHERE OperadorId = ... AND CerradaUtc IS NULL. Sin índice, cada una recorre las sesiones de
   todos mientras retiene la suya: dos a la vez se esperan mutuamente y una se revierte (error 1205).
 - Con el índice, cada una lee y bloquea solo las sesiones de su operador.
 - INCLUDE (CerradaUtc) es necesario: con solo OperadorId el optimizador sigue prefiriendo recorrer la tabla (tendría que
   buscar además cada fila) y el interbloqueo persiste.
 - Queda un choque raro: cerrar una sesión en el mismo instante en que otro puesto la revoca. En las pruebas SQL Server
   revirtió siempre el cierre, no la revocación, y la sesión quedó cerrada; la aplicación reintenta además ese cierre.
 - Solo añade un índice: no modifica filas, procedimientos ni permisos. La aplicación funciona igual sin él.
 - Idempotente: puede ejecutarse varias veces.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene dbo.SesionesOperador. Aplica antes las migraciones 001 a 006.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.SesionesOperador') AND name = N'IX_SesionesOperador_OperadorId')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_SesionesOperador_OperadorId ON dbo.SesionesOperador (OperadorId) INCLUDE (CerradaUtc);';

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 015 aplicada correctamente en [' + @DbName + N'] (índice de sesiones por operador).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
