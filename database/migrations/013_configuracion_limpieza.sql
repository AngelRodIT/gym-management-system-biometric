/*
================================================================================
 Gym System - Migración 013: Configuración, limpieza de socios e índices por fecha
 Archivo: database/migrations/013_configuracion_limpieza.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 012):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/013_configuracion_limpieza.sql

 PROPÓSITO:
 - Índices por fecha en dbo.Pagos y dbo.Visitas para que Inicio y Pagos no lean toda la historia.
 - dbo.usp_Configuracion_FijarMesesLimpieza: plazo de 3 a 12 meses para proponer la limpieza (12 si nunca se fijó).
 - dbo.usp_Limpieza_Respaldar: respaldo completo previo a borrar socios.
 - Ambos exigen el token de una sesión de administrador. No borra ni modifica socios, pagos ni visitas.
 - Idempotente y atómica: reejecutarla conserva el plazo configurado.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    OR OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene las sesiones de operador. Aplica antes las migraciones 001 a 008.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Pagos') AND name = N'IX_Pagos_Fecha')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_Pagos_Fecha ON dbo.Pagos (Fecha) INCLUDE (Monto);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Visitas') AND name = N'IX_Visitas_Fecha')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_Visitas_Fecha ON dbo.Visitas (fecha) INCLUDE (precio);';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Configuracion_FijarMesesLimpieza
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
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede cambiar la configuración.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Meses IS NULL OR @Meses NOT BETWEEN 3 AND 12
            THROW 50120, N''El plazo de limpieza debe estar entre 3 y 12 meses.'', 1;

        SELECT @Anterior = Valor FROM dbo.ConfiguracionGimnasio WITH (UPDLOCK, HOLDLOCK) WHERE Clave = N''LimpiezaMesesVencido'';

        IF @Anterior IS NULL
            INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N''LimpiezaMesesVencido'', CONVERT(NVARCHAR(10), @Meses));
        ELSE
            UPDATE dbo.ConfiguracionGimnasio
            SET Valor = CONVERT(NVARCHAR(10), @Meses), ActualizadoUtc = SYSUTCDATETIME()
            WHERE Clave = N''LimpiezaMesesVencido'';

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (SYSUTCDATETIME(), @OperadorId, @Usuario, @Rol, N''CONFIGURACION'', N''CONFIGURACION_EDITAR'', N''Configuracion'', NULL, NULL,
             N''LimpiezaMesesVencido: '' + ISNULL(@Anterior, N''12'') + N'' -> '' + CONVERT(NVARCHAR(10), @Meses), N''EXITOSO'',
             CONVERT(CHAR(4), YEAR(SYSUTCDATETIME())) + ''-Q'' + CONVERT(CHAR(1), DATEPART(QUARTER, SYSUTCDATETIME())));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Limpieza_Respaldar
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
        THROW 50121, N''El respaldo no puede ejecutarse dentro de una transacción.'', 1;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede respaldar antes de una limpieza.'',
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

    DECLARE @Carpeta NVARCHAR(260) = CONVERT(NVARCHAR(260), SERVERPROPERTY(''InstanceDefaultBackupPath''));
    IF @Carpeta IS NULL OR LEN(@Carpeta) = 0
        THROW 50121, N''La instancia no tiene una carpeta de respaldos configurada.'', 1;
    IF RIGHT(@Carpeta, 1) NOT IN (N''\'', N''/'')
        SET @Carpeta += N''\'';

    DECLARE @Base SYSNAME = DB_NAME();
    DECLARE @Ruta NVARCHAR(400) = @Carpeta + @Base + N''_antes_limpieza_'' + FORMAT(SYSDATETIME(), N''yyyyMMdd_HHmmss_fff'') + N''.bak'';

    BACKUP DATABASE @Base TO DISK = @Ruta WITH COPY_ONLY, CHECKSUM, STOP_ON_ERROR, INIT;
    SET @Archivo = @Ruta;
END';

    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_Configuracion_FijarMesesLimpieza TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Limpieza_Respaldar TO [rl_GymAppRuntime];';
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 013 aplicada correctamente en [' + @DbName + N'] (configuración, limpieza de socios e índices por fecha).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
