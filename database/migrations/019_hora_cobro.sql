/*
================================================================================
 Gym System - Migración 019: Hora real en cobros de visitas (pase de día)
 Archivo: database/migrations/019_hora_cobro.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 018):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/019_hora_cobro.sql

 PROPÓSITO (#135):
 - Actualiza dbo.usp_Visita_Registrar para guardar la hora real del gimnasio (ZonaHorariaGimnasio o hora local del servidor,
   igual que dbo.usp_Venta_Registrar) cuando la fecha elegida es hoy y viene sin hora (00:00:00).
 - Para fechas distintas de hoy (p. ej. cobro retroactivo de administración o reintento pasada la medianoche) conserva la fecha
   en 00:00:00 sin inventar hora.
 - Añade el parámetro de salida opcional @FechaGuardada DATETIME = NULL OUTPUT para devolver la fecha/hora exacta registrada
   (compatible con versiones anteriores de la aplicación que no lo envían).
 - Idempotente y atómica. No modifica ninguna visita ni pago existente.

 DESPLIEGUE: no hace falta actualizar los puestos a la vez. Una versión anterior de la aplicación sigue llamando a
 dbo.usp_Visita_Registrar sin @FechaGuardada y sus visitas de hoy ya guardan la hora real. La versión actual sin esta
 migración cobra igual (las visitas quedan a las 00:00) y avisa de que falta.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Visitas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.VisitasReferencias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NULL
    OR OBJECT_ID(N'dbo.usp_Visita_Registrar', N'P') IS NULL
    OR OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
BEGIN
    RAISERROR(N'ERROR: A la base de datos [%s] le faltan migraciones anteriores. Aplica antes las migraciones 001 a 018.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Visita_Registrar
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @InstalacionId UNIQUEIDENTIFIER,
    @VisitaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT,
    @FechaGuardada DATETIME = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Registra la visita emitida con dbo.usp_Visita_EmitirReferencia y su auditoría en una sola transacción. Recepción y administración.
    -- Los datos salen de la referencia: también la fecha autorizada y el operador que la emitió, aunque la complete otro u otro día. La
    -- auditoría guarda a quien la ejecuta. Si la visita ya existe la devuelve (YA_REGISTRADA), sin límite de tiempo y sin cobrar otra vez.
    -- Si no, rechaza una referencia sin emitir (50172), anulada o de hace más de 12 horas (50173), o de otra instalación durante sus
    -- primeros 5 minutos (50177): puede estar cobrándola.
    -- Hora real (#135): si la fecha autorizada es hoy y no trae hora (00:00:00), guarda la hora actual del gimnasio (ZonaHorariaGimnasio
    -- o la del servidor, igual que Ventas); para otra fecha conserva 00:00:00 sin inventar hora.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VisitaId = NULL;
    SET @Estado = NULL;
    SET @FechaGuardada = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Nombre NVARCHAR(100), @Fecha DATETIME, @Precio DECIMAL(10,2), @Medio NVARCHAR(40), @CobroId BIGINT, @CobroUsuario NVARCHAR(50);
    DECLARE @Instalacion UNIQUEIDENTIFIER, @EmitidaUtc DATETIME2(3), @AnuladaUtc DATETIME2(3), @AhoraUtc DATETIME2(3);
    DECLARE @Zona NVARCHAR(128), @AhoraLocal DATETIME, @FechaGuardar DATETIME;
    DECLARE @Insertada TABLE (id BIGINT NOT NULL);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la visita.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N''admin'', N''recepcion'')
            THROW 50178, N''El rol del operador no permite cobrar visitas.'', 1;

        -- La fila de la referencia ordena los reintentos y la anulación: quien espera aquí ve después lo que hizo el otro.
        SELECT @Nombre = Nombre, @Fecha = Fecha, @Precio = Precio, @Medio = MedioPago, @CobroId = OperadorId, @CobroUsuario = OperadorUsuario,
               @Instalacion = InstalacionId, @EmitidaUtc = EmitidaUtc, @AnuladaUtc = AnuladaUtc
        FROM dbo.VisitasReferencias WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Nombre IS NULL
            THROW 50172, N''Esta visita no se preparó antes de cobrarla. No se cobró nada: vuelve a capturarla.'', 1;

        SELECT @VisitaId = id, @FechaGuardada = fecha FROM dbo.Visitas WHERE ReferenciaOperacion = @Ref;
        IF @VisitaId IS NOT NULL
        BEGIN
            SET @Estado = N''YA_REGISTRADA'';
            COMMIT TRANSACTION;
            RETURN;
        END;

        SET @AhoraUtc = SYSUTCDATETIME();
        IF @AnuladaUtc IS NOT NULL
            THROW 50173, N''Este intento se anuló y ya no puede registrarse. No se cobró nada: vuelve a capturar la visita.'', 1;

        IF @EmitidaUtc <= DATEADD(HOUR, -12, @AhoraUtc)
            THROW 50173, N''Este intento se empezó hace más de 12 horas y ya no puede registrarse. No se cobró nada: vuelve a capturar la visita.'', 1;

        IF @EmitidaUtc > DATEADD(MINUTE, -5, @AhoraUtc) AND (@InstalacionId IS NULL OR @InstalacionId <> @Instalacion)
            THROW 50177, N''Otro puesto empezó esta visita hace menos de 5 minutos y puede estar cobrándola. Espera e inténtalo de nuevo.'', 1;

        -- Hora local del gimnasio: con ZonaHorariaGimnasio o, sin ella, la del servidor SQL.
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        -- Si coincide con las 00:00:00 exactas se adelanta 1 s para distinguir un cobro real de medianoche de un registro sin hora.
        IF @Fecha = CONVERT(DATETIME, CONVERT(DATE, @Fecha)) AND CONVERT(DATE, @Fecha) = CONVERT(DATE, @AhoraLocal)
            SET @FechaGuardar = CASE WHEN @AhoraLocal = CONVERT(DATETIME, CONVERT(DATE, @AhoraLocal)) THEN DATEADD(SECOND, 1, @AhoraLocal) ELSE @AhoraLocal END;
        ELSE
            SET @FechaGuardar = @Fecha;

        INSERT INTO dbo.Visitas (nombre, fecha, precio, RegistradoUtc, DiaRegistro, MedioPago, OperadorId, OperadorUsuario, ReferenciaOperacion)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES (@Nombre, @FechaGuardar, @Precio, @AhoraUtc, CONVERT(DATE, @AhoraLocal), @Medio, @CobroId, @CobroUsuario, @Ref);

        SELECT @VisitaId = id FROM @Insertada;
        SET @FechaGuardada = @FechaGuardar;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''COBRO'', N''COBRO_VISITA'', N''Visita'', @VisitaId, NULL,
             LEFT(N''Monto='' + CONVERT(NVARCHAR(20), @Precio) + N'' MXN; Fecha='' + CONVERT(NCHAR(10), @FechaGuardar, 23) + N''; MedioPago='' + @Medio +
                  N''; Cobro='' + @CobroUsuario + N''; Ref='' + @Ref, 500),
             N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N''REGISTRADA'';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VisitaId = NULL;
        SET @Estado = NULL;
        SET @FechaGuardada = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupados los datos de la visita y el servidor dejó de esperar. Verifica su estado antes de cobrar otra.'', 1;
        THROW;
    END CATCH;
END';

    -- Permisos del rol de mínimos privilegios, si ya fue configurado.
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT EXECUTE ON dbo.usp_Visita_Registrar TO [rl_GymAppRuntime];
        ';
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 019 aplicada correctamente en [' + @DbName + N'] (hora real en cobros de visitas).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
