/*
================================================================================
 Gym System - Migración 011: Versión de las huellas registradas (#81)
 Archivo: database/migrations/011_version_huellas.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/011_version_huellas.sql

 PROPÓSITO:
 - Cada puesto identifica con una copia en memoria de las huellas. dbo.VersionHuellas (una sola fila) cambia cada vez que se
   registra, reemplaza o elimina una huella; el lector compara su versión en cada lectura y recarga si es distinta, así que
   una huella retirada en un puesto deja de servir en los demás.
 - Al registrar una huella, Core confirma en la misma transacción que nadie cambió otra desde que se comprobó que no estaba
   repetida.
 - La mantiene el trigger TR_Miembros_VersionHuellas: ningún script ni versión de la aplicación puede olvidarla.
 - El rol de la aplicación solo lee la tabla.
 - No modifica filas de dbo.Miembros. Idempotente y atómica: reejecutarla conserva la versión actual.

 NOTA: con un trigger en dbo.Miembros, INSERT/UPDATE/DELETE ... OUTPUT debe usar OUTPUT ... INTO (error 334).
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF COL_LENGTH(N'dbo.Miembros', N'huella') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene dbo.Miembros con la columna huella.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dbo.VersionHuellas', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'CREATE TABLE dbo.VersionHuellas
(
    id TINYINT NOT NULL
        CONSTRAINT PK_VersionHuellas PRIMARY KEY
        CONSTRAINT CK_VersionHuellas_Unica CHECK (id = 1),
    Version BIGINT NOT NULL
);';
    END;

    EXEC sp_executesql N'INSERT INTO dbo.VersionHuellas (id, Version) SELECT 1, 1 WHERE NOT EXISTS (SELECT 1 FROM dbo.VersionHuellas WHERE id = 1);';

    EXEC sp_executesql N'CREATE OR ALTER TRIGGER dbo.TR_Miembros_VersionHuellas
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
            THROW 50111, N''Falta la fila de dbo.VersionHuellas: vuelve a aplicar la migración 011 antes de cambiar huellas.'', 1;
        END;
    END;
END';
    EXEC sp_executesql N'ENABLE TRIGGER dbo.TR_Miembros_VersionHuellas ON dbo.Miembros;';

    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.VersionHuellas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VersionHuellas TO [rl_GymAppRuntime];
        ';
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 011 aplicada correctamente en [' + @DbName + N'] (versión de huellas registradas).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
