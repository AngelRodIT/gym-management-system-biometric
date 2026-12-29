/*
================================================================================
 Gym System - Migración 018: Datos de cobro para la caja
 Archivo: database/migrations/018_datos_cobro_caja.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 017):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i database/migrations/018_datos_cobro_caja.sql

 PROPÓSITO (#16, Docs/CIERRE_CAJA.md, 10.1):
 - dbo.Pagos y dbo.Visitas: RegistradoUtc y DiaRegistro, que pone el servidor (dbo.fn_DiaGimnasio, con ZonaHorariaGimnasio).
 - dbo.Pagos: la vigencia que encontró cada cobro. dbo.Miembros.VigenciaPagoId: el pago que dio la vigencia actual; el trigger
   TR_Miembros_VigenciaPago lo deja en NULL si la vigencia cambia por otra vía.
 - dbo.Visitas: medio de pago, operador y referencia. dbo.VisitasReferencias guarda cada intento antes de cobrarlo, y
   usp_Visita_EmitirReferencia, usp_Visita_Registrar y usp_Visita_AnularReferencia (recepción y administración, con el token de la
   sesión) evitan cobrar dos veces la misma visita. Errores 50170 a 50178; 50160 si se agotan los 10 s de espera de un bloqueo.
 - El rol de la aplicación solo lee dbo.VisitasReferencias (DENY INSERT, UPDATE, DELETE).
 - Idempotente y atómica. No completa ni cambia ninguna fila existente.

 DESPLIEGUE: no hace falta actualizar los puestos a la vez. Una versión anterior de la aplicación sigue cobrando igual: sus visitas
 quedan sin medio ni operador y sus membresías, sin la vigencia previa. La actual sin esta migración cobra las visitas como antes y
 avisa de que falta.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Visitas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.VentasReferenciasEmitidas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    OR COL_LENGTH(N'dbo.Pagos', N'AplicaVigencia') IS NULL
BEGIN
    RAISERROR(N'ERROR: A la base de datos [%s] le faltan migraciones anteriores. Aplica antes las migraciones 001 a 017.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dbo.fn_DiaGimnasio', N'FN') IS NULL
        EXEC sp_executesql N'CREATE FUNCTION dbo.fn_DiaGimnasio()
RETURNS DATE
AS
BEGIN
    -- Día del gimnasio ahora mismo: con ZonaHorariaGimnasio o, sin ella, el del servidor. La misma regla que las ventas y FechaCobro.
    -- No se puede alterar mientras la use un DEFAULT: por eso la migración solo la crea si falta.
    DECLARE @Zona NVARCHAR(128) = (SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'');
    IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
        RETURN CONVERT(DATE, CAST(SYSUTCDATETIME() AS DATETIMEOFFSET) AT TIME ZONE @Zona);
    RETURN CONVERT(DATE, SYSDATETIME());
END';

    IF OBJECT_ID(N'dbo.VisitasReferencias', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.VisitasReferencias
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
);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.VisitasReferencias') AND name = N'IX_VisitasReferencias_Instalacion')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_VisitasReferencias_Instalacion
    ON dbo.VisitasReferencias (InstalacionId, EmitidaUtc);';

    -- Lo que hará falta para deshacer un cobro. Los pagos existentes quedan sin hora ni día de registro y con VigenciaPreviaGuardada = 0
    -- («no se sabe»). Sin FK: es una copia y sobrevive a la limpieza del socio.
    IF COL_LENGTH(N'dbo.Pagos', N'RegistradoUtc') IS NULL
        EXEC sp_executesql N'ALTER TABLE dbo.Pagos ADD
    RegistradoUtc DATETIME2(3) NULL
        CONSTRAINT DF_Pagos_RegistradoUtc DEFAULT (SYSUTCDATETIME()),
    DiaRegistro DATE NULL
        CONSTRAINT DF_Pagos_DiaRegistro DEFAULT (dbo.fn_DiaGimnasio()),
    VigenciaInicioPrevia DATETIME NULL,
    VigenciaFinPrevia DATETIME NULL,
    IdMembresiaPrevia BIGINT NULL,
    VigenciaPagoIdPrevio BIGINT NULL,
    VigenciaPreviaGuardada BIT NOT NULL
        CONSTRAINT DF_Pagos_VigenciaPreviaGuardada DEFAULT (0);';

    -- Pago que dio la vigencia actual. NULL: no consta.
    IF COL_LENGTH(N'dbo.Miembros', N'VigenciaPagoId') IS NULL
        EXEC sp_executesql N'ALTER TABLE dbo.Miembros ADD VigenciaPagoId BIGINT NULL;';

    -- NULL en las visitas anteriores y en las que cobre una versión anterior de la aplicación.
    IF COL_LENGTH(N'dbo.Visitas', N'RegistradoUtc') IS NULL
        EXEC sp_executesql N'ALTER TABLE dbo.Visitas ADD
    RegistradoUtc DATETIME2(3) NULL
        CONSTRAINT DF_Visitas_RegistradoUtc DEFAULT (SYSUTCDATETIME()),
    DiaRegistro DATE NULL
        CONSTRAINT DF_Visitas_DiaRegistro DEFAULT (dbo.fn_DiaGimnasio()),
    MedioPago NVARCHAR(40) NULL,
    OperadorId BIGINT NULL
        CONSTRAINT FK_Visitas_Operador REFERENCES dbo.Operadores (id),
    OperadorUsuario NVARCHAR(50) NULL,
    ReferenciaOperacion NVARCHAR(64) NULL
        CONSTRAINT FK_Visitas_Referencia REFERENCES dbo.VisitasReferencias (ReferenciaOperacion);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Visitas') AND name = N'UX_Visitas_ReferenciaOperacion')
        EXEC sp_executesql N'CREATE UNIQUE NONCLUSTERED INDEX UX_Visitas_ReferenciaOperacion
    ON dbo.Visitas (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;';

    EXEC sp_executesql N'CREATE OR ALTER TRIGGER dbo.TR_Miembros_VigenciaPago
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
END';
    EXEC sp_executesql N'ENABLE TRIGGER dbo.TR_Miembros_VigenciaPago ON dbo.Miembros;';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Visita_EmitirReferencia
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
        THROW 50170, N''Falta la referencia, la instalación o lo que se mostró al operador antes de cobrar la visita.'', 1;

    IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) = 0 OR @Fecha IS NULL OR @Precio IS NULL OR @Precio < 0
        THROW 50170, N''La visita necesita un nombre, una fecha y un precio que no sea negativo.'', 1;

    IF @Medio IS NULL OR LEN(@Medio) = 0
        THROW 50170, N''Elige el medio de pago.'', 1;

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

        -- Dos ventanas de la misma instalación, de una en una: la segunda ve el intento de la primera.
        SET @Recurso = N''Visita:'' + CONVERT(NVARCHAR(36), @InstalacionId);
        EXEC @Bloqueo = sp_getapplock @Resource = @Recurso, @LockMode = N''Exclusive'', @LockOwner = N''Transaction'', @LockTimeout = 10000;
        IF @Bloqueo < 0
            THROW 50160, N''Otra ventana está preparando una visita y el servidor dejó de esperar. No se cobró nada: vuelve a intentarlo.'', 1;

        SELECT @EmitidoNombre = Nombre, @EmitidoPrecio = Precio, @EmitidaFecha = Fecha, @EmitidoMedio = MedioPago
        FROM dbo.VisitasReferencias
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoNombre IS NOT NULL
        BEGIN
            IF @EmitidoNombre COLLATE Latin1_General_100_BIN2 <> @NombreLimpio
                OR @EmitidoMedio COLLATE Latin1_General_100_BIN2 <> @Medio
                OR @EmitidoPrecio <> @Precio
                OR @EmitidaFecha <> @Fecha
                THROW 50171, N''La referencia de operación ya se emitió para otra visita. No se cobró nada.'', 1;

            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @Rol <> N''admin'' AND CONVERT(DATE, @Fecha) <> dbo.fn_DiaGimnasio()
            THROW 50176, N''Solo un administrador puede cobrar una visita con otra fecha. No se cobró nada.'', 1;

        IF EXISTS (SELECT 1 FROM dbo.VisitasReferencias AS r
                   WHERE r.InstalacionId = @InstalacionId
                     AND r.AnuladaUtc IS NULL
                     AND r.EmitidaUtc > DATEADD(HOUR, -12, SYSUTCDATETIME())
                     AND NOT EXISTS (SELECT 1 FROM dbo.Visitas AS v WHERE v.ReferenciaOperacion = r.ReferenciaOperacion))
            THROW 50174, N''En este puesto quedó otra visita sin resolver. No se cobró nada: resuélvela antes de cobrar otra.'', 1;

        -- READCOMMITTEDLOCK: también con READ_COMMITTED_SNAPSHOT espera a una visita igual que se esté registrando.
        IF EXISTS (SELECT 1 FROM dbo.Visitas AS v WITH (READCOMMITTEDLOCK)
                   WHERE v.id > @UltimaIgualVista
                     AND v.nombre = @NombreLimpio
                     AND v.precio = @Precio
                     AND v.RegistradoUtc > DATEADD(HOUR, -12, SYSUTCDATETIME()))
            THROW 50175, N''Mientras se confirmaba esta visita se registró otra igual. No se cobró nada: revísala antes de cobrar.'', 1;

        INSERT INTO dbo.VisitasReferencias (ReferenciaOperacion, Nombre, Fecha, Precio, MedioPago, OperadorId, OperadorUsuario, InstalacionId, Equipo)
        VALUES (@Ref, @NombreLimpio, @Fecha, @Precio, @Medio, @OperadorId, @Usuario, @InstalacionId, ISNULL(HOST_NAME(), N''''));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupados los datos de la visita y el servidor dejó de esperar. No se cobró nada: vuelve a intentarlo.'', 1;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Visita_Registrar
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

        SELECT @VisitaId = id FROM dbo.Visitas WHERE ReferenciaOperacion = @Ref;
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

        INSERT INTO dbo.Visitas (nombre, fecha, precio, MedioPago, OperadorId, OperadorUsuario, ReferenciaOperacion)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES (@Nombre, @Fecha, @Precio, @Medio, @CobroId, @CobroUsuario, @Ref);

        SELECT @VisitaId = id FROM @Insertada;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''COBRO'', N''COBRO_VISITA'', N''Visita'', @VisitaId, NULL,
             LEFT(N''Monto='' + CONVERT(NVARCHAR(20), @Precio) + N'' MXN; Fecha='' + CONVERT(NCHAR(10), @Fecha, 23) + N''; MedioPago='' + @Medio +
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
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupados los datos de la visita y el servidor dejó de esperar. Verifica su estado antes de cobrar otra.'', 1;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Visita_AnularReferencia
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
            @MensajeErrorSesion = N''La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Rol IS NULL OR @Rol NOT IN (N''admin'', N''recepcion'')
            THROW 50178, N''El rol del operador no permite cobrar visitas.'', 1;

        SELECT @Id = id, @Instalacion = InstalacionId, @EmitidaUtc = EmitidaUtc, @AnuladaUtc = AnuladaUtc
        FROM dbo.VisitasReferencias WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Id IS NULL
            THROW 50172, N''Ese intento de visita no existe. No se anuló nada.'', 1;

        SELECT @VisitaId = id FROM dbo.Visitas WHERE ReferenciaOperacion = @Ref;
        IF @VisitaId IS NOT NULL
        BEGIN
            SET @Estado = N''YA_REGISTRADA'';
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @AnuladaUtc IS NULL
        BEGIN
            SET @AhoraUtc = SYSUTCDATETIME();
            IF @EmitidaUtc > DATEADD(MINUTE, -5, @AhoraUtc) AND (@InstalacionId IS NULL OR @InstalacionId <> @Instalacion)
                THROW 50177, N''Otro puesto empezó esta visita hace menos de 5 minutos y puede estar cobrándola. No se anuló: espera e inténtalo de nuevo.'', 1;

            UPDATE dbo.VisitasReferencias SET AnuladaUtc = @AhoraUtc, AnuladaPorId = @OperadorId WHERE id = @Id;

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''COBRO'', N''VISITA_ANULAR_REFERENCIA'', N''ReferenciaVisita'', @Id, NULL,
                 LEFT(N''Ref='' + @Ref, 500), N''EXITOSO'',
                 CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));
        END;

        SET @Estado = N''ANULADA'';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VisitaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupado este intento de visita y el servidor dejó de esperar. No se anuló: vuelve a intentarlo.'', 1;
        THROW;
    END CATCH;
END';

    -- Permisos del rol de mínimos privilegios, si ya fue configurado. La función la ejecuta también el INSERT de una versión anterior.
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT EXECUTE ON dbo.fn_DiaGimnasio TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.VisitasReferencias TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VisitasReferencias TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Visita_EmitirReferencia TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Visita_Registrar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Visita_AnularReferencia TO [rl_GymAppRuntime];
        ';
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 018 aplicada correctamente en [' + @DbName + N'] (datos de cobro para la caja).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
