/*
================================================================================
 Gym System - Endurecimiento de privilegios mínimos SQL para el login de la app
 Archivo: scripts/Configure-SqlLeastPrivilege.sql
 NO SE EJECUTA POR DEFECTO — Requiere $(AppSqlUser) explícito y falla cerrado.

 USO VÍA SQLCMD (ejecutar como DBA tras crear el LOGIN SQL dedicado de la app):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -v AppSqlUser="GymAppRuntimeUser" -i scripts/Configure-SqlLeastPrivilege.sql

 PROPÓSITO:
 - Configura un rol de base de datos dedicado [rl_GymAppRuntime] con privilegios
   mínimos por tabla para el login SQL propio de la aplicación.
 - Impide UPDATE y DELETE sobre dbo.AuditoriaOperaciones y dbo.AuditoriaArchivoTrimestral
   (auditoría estrictamente append-only en SQL Server).
 - Impide DELETE sobre dbo.Operadores y dbo.Membresias (retiro lógico y cuentas).
 - Retira db_owner / db_datawriter genéricos si el usuario los tenía y deniega DDL.
 - La cuenta Windows del puesto de recepción NO debe recibir login directo a SQL
   en producción; solo la aplicación usa este login SQL dedicado (ver Docs/OPERADORES_SEGURIDAD.md).
================================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @AppSqlUser SYSNAME = N'$(AppSqlUser)';

IF @AppSqlUser IS NULL
    OR LTRIM(RTRIM(@AppSqlUser)) = N''
    OR @AppSqlUser = N'$' + N'(AppSqlUser)'
BEGIN
    RAISERROR(N'ERROR: Debes suministrar -v AppSqlUser="<NombreUsuarioSql>". Script abortado de forma cerrada.', 16, 1);
    RETURN;
END;

IF OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ExcepcionesAcceso', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: Aplica primero database/migrations/002_operadores_auditoria.sql antes de configurar privilegios mínimos.', 16, 1);
    RETURN;
END;

IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @AppSqlUser)
BEGIN
    RAISERROR(N'ERROR: El LOGIN [%s] no existe en el servidor SQL. Créalo primero en master con contraseña segura fuera de Git.', 16, 1, @AppSqlUser);
    RETURN;
END;

DECLARE @QuotedUser NVARCHAR(258) = QUOTENAME(@AppSqlUser);
DECLARE @Sql NVARCHAR(MAX);

BEGIN TRY
    BEGIN TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = @AppSqlUser)
    BEGIN
        SET @Sql = N'CREATE USER ' + @QuotedUser + N' FOR LOGIN ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
    BEGIN
        CREATE ROLE [rl_GymAppRuntime];
    END;

    -- Retirar membresías amplias si existieran
    IF IS_ROLEMEMBER(N'db_owner', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_owner] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_ddladmin', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_ddladmin] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_securityadmin', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_securityadmin] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_datawriter', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_datawriter] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_datareader', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_datareader] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;

    -- Permisos granulares por tabla para el rol de runtime de la app
    GRANT SELECT, INSERT, UPDATE, DELETE ON dbo.Miembros TO [rl_GymAppRuntime];
    GRANT SELECT, INSERT, UPDATE ON dbo.Membresias TO [rl_GymAppRuntime];
    DENY DELETE ON dbo.Membresias TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT ON dbo.Pagos TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.Pagos TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT ON dbo.Visitas TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.Visitas TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT ON dbo.ExcepcionesAcceso TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.ExcepcionesAcceso TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT, UPDATE ON dbo.Operadores TO [rl_GymAppRuntime];
    DENY DELETE ON dbo.Operadores TO [rl_GymAppRuntime];

    -- Auditoría estrictamente append-only: NUNCA UPDATE ni DELETE desde la app
    GRANT SELECT, INSERT ON dbo.AuditoriaOperaciones TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.AuditoriaOperaciones TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT ON dbo.AuditoriaArchivoTrimestral TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.AuditoriaArchivoTrimestral TO [rl_GymAppRuntime];

    -- Denegar permisos DDL y de control válidos a nivel de base de datos
    -- (Nota: DROP no es un permiso de BD válido en SQL Server; ALTER/CONTROL/CREATE cubren DDL y borrado de objetos)
    DENY ALTER,
         ALTER ANY SCHEMA,
         ALTER ANY USER,
         ALTER ANY ROLE,
         CREATE TABLE,
         CREATE VIEW,
         CREATE PROCEDURE,
         CREATE FUNCTION,
         CONTROL,
         TAKE OWNERSHIP
    TO [rl_GymAppRuntime];

    SET @Sql = N'ALTER ROLE [rl_GymAppRuntime] ADD MEMBER ' + @QuotedUser + N';';
    EXEC sp_executesql @Sql;

    COMMIT TRANSACTION;

    PRINT N'OK: Privilegios mínimos aplicados para [' + @AppSqlUser + N'] mediante rol [rl_GymAppRuntime].';
    PRINT N'     Auditoría protegida con DENY UPDATE, DELETE en dbo.AuditoriaOperaciones y dbo.AuditoriaArchivoTrimestral.';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
