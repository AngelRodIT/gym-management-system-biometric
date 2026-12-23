/*
================================================================================
 Gym System - Migración 010: Emisión y anulación de referencias de cobro con sesión de operador (#69)
 Archivo: database/migrations/010_referencias_cobro_con_sesion.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 008):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/010_referencias_cobro_con_sesion.sql

 PROPÓSITO:
 - dbo.usp_ReferenciaCobro_Emitir y dbo.usp_ReferenciaCobro_Anular exigen @TokenSesion (la sesión que emite
   dbo.usp_SesionOperador_Abrir) y obtienen de él el operador que registran y auditan. Ya no existen los parámetros
   @OperadorId y @OperadorUsuario: con el login de la aplicación y sin una sesión vigente no se puede emitir ni anular a
   nombre de nadie.
 - La sesión se valida DENTRO de la transacción con dbo.usp_SesionOperador_ValidarEnTransaccion (migración 008), antes de
   leer o bloquear datos de cobro: 50097 si falta el token o la sesión está cerrada, caducada o es de una cuenta inactiva;
   50078 si hay un cambio de clave pendiente. Una sesión válida renueva su ventana deslizante.
 - dbo.usp_SesionOperador_ValidarEnTransaccion, dbo.usp_SesionOperador_VerificarVigente y dbo.usp_SesionOperador_Renovar
   comparan la caducidad con la hora leída DESPUÉS de bloquear operador y sesión. Se corrige aquí y no en la 008 porque
   esta ya puede estar aplicada: quien la tenga solo ejecuta la 010.
 - La comparación del socio en la auditoría de un pago huérfano distingue mayúsculas, igual que Core.
 - Única migración que crea estos dos procedimientos: reejecutar la 007 no devuelve la versión anterior.
 - Crea el trigger de base TR_GymReferenciasCobro_ExigirSesion, que rechaza (50110) cualquier versión de los dos que no exija
   la sesión. Protege también frente a la 007 histórica, que sí los creaba, sin depender de la versión del instalador.
 - Idempotente y atómica. No modifica filas.

 DESPLIEGUE: cambia la firma de los procedimientos. Actualiza la base y la aplicación de todos los puestos a la vez; una
 versión anterior de la aplicación no puede cobrar ni anular contra una base con la 010 (falla sin escribir nada).
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.fn_ReferenciaCobro_Canonica', N'FN') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene los objetos de la migración 007 (titularidad de referencias de cobro). Aplica antes las migraciones 001 a 008.', 16, 1, @DbName);
    RETURN;
END;

IF OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NULL
    OR OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene la validación de sesión de la migración 008. Aplica antes las migraciones 001 a 008.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Sesión: la hora se toma después de esperar los bloqueos. La 008 (y la 006 en Renovar) la leía antes, así que una
    --    sesión que caducaba durante la espera seguía autorizando. Reejecutar la 006 o la 008 después no la devuelve.
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_ValidarEnTransaccion
    @TokenSesion VARBINARY(32),
    @ExigirAdmin BIT,
    @PermitirCambioClavePendiente BIT,
    @NumeroErrorSesion INT,
    @MensajeErrorSesion NVARCHAR(400),
    @SesionId BIGINT OUTPUT,
    @OperadorId BIGINT OUTPUT,
    @Usuario NVARCHAR(50) OUTPUT,
    @Rol NVARCHAR(20) OUTPUT,
    @ClaveHash NVARCHAR(256) OUTPUT
AS
BEGIN
    -- Solo la invocan procedimientos WITH EXECUTE AS OWNER dentro de SU transacción (rl_GymAppRuntime: DENY EXECUTE).
    -- Orden de bloqueo: fila del operador y después fila de la sesión (UPDLOCK, HOLDLOCK), el mismo que siguen
    -- restablecer clave, editar perfil y cambiar la clave propia (operador -> sesiones). Así, un restablecimiento,
    -- una desactivación o un cierre confirmados antes ya se ven aquí, y los posteriores esperan al COMMIT de la operación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @SesionId = NULL;
    SET @OperadorId = NULL;
    SET @Usuario = NULL;
    SET @Rol = NULL;
    SET @ClaveHash = NULL;

    IF @@TRANCOUNT = 0
    BEGIN
        THROW 50077, N''La validación de la sesión de operador debe ejecutarse dentro de la transacción de la operación.'', 1;
    END;

    DECLARE @Ahora DATETIME2(3), @Expira DATETIME2(3), @Cerrada DATETIME2(3);
    DECLARE @TokenHash VARBINARY(32), @Candidato BIGINT, @Activo BIT, @ReqCambio BIT, @Absoluta DATETIME2(3);
    DECLARE @OpId BIGINT, @OpUsuario NVARCHAR(50), @OpRol NVARCHAR(20), @OpHash NVARCHAR(256), @Sid BIGINT;

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SET @TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion);
        SELECT @Candidato = OperadorId FROM dbo.SesionesOperador WHERE TokenHash = @TokenHash;
    END;

    IF @Candidato IS NOT NULL
    BEGIN
        SELECT
            @OpId = id,
            @OpUsuario = usuario,
            @OpRol = rol,
            @OpHash = claveHash,
            @Activo = activo,
            @ReqCambio = requiereCambioClave
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Candidato;

        SELECT @Sid = id, @Absoluta = ExpiracionAbsolutaUtc, @Expira = ExpiraUtc, @Cerrada = CerradaUtc
        FROM dbo.SesionesOperador WITH (UPDLOCK, HOLDLOCK)
        WHERE TokenHash = @TokenHash
          AND OperadorId = @Candidato;
    END;

    -- La hora se toma DESPUÉS de obtener los bloqueos (#69): una sesión que caduca mientras se espera ya no autoriza.
    SET @Ahora = SYSUTCDATETIME();

    IF @Sid IS NULL OR @Cerrada IS NOT NULL OR @Expira <= @Ahora OR @Absoluta <= @Ahora
        OR @OpId IS NULL OR ISNULL(@Activo, 0) = 0 OR (@ExigirAdmin = 1 AND ISNULL(@OpRol, N'''') <> N''admin'')
    BEGIN
        THROW @NumeroErrorSesion, @MensajeErrorSesion, 1;
    END;

    IF ISNULL(@PermitirCambioClavePendiente, 0) = 0 AND @ReqCambio = 1
    BEGIN
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @Sid;

    SET @SesionId = @Sid;
    SET @OperadorId = @OpId;
    SET @Usuario = @OpUsuario;
    SET @Rol = @OpRol;
    SET @ClaveHash = @OpHash;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_VerificarVigente
    @TokenSesion VARBINARY(32),
    @Renovar BIT = 0
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @@TRANCOUNT = 0
    BEGIN
        THROW 50077, N''La verificación de la sesión de operador debe ejecutarse dentro de la transacción de la operación.'', 1;
    END;

    DECLARE @Ahora DATETIME2(3), @Expira DATETIME2(3), @Cerrada DATETIME2(3);
    DECLARE @TokenHash VARBINARY(32), @Candidato BIGINT, @Activo BIT, @ReqCambio BIT, @Absoluta DATETIME2(3);
    DECLARE @OpId BIGINT, @Sid BIGINT;

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SET @TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion);
        SELECT @Candidato = OperadorId FROM dbo.SesionesOperador WHERE TokenHash = @TokenHash;
    END;

    IF @Candidato IS NOT NULL
    BEGIN
        SELECT
            @OpId = id,
            @Activo = activo,
            @ReqCambio = requiereCambioClave
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Candidato;

        SELECT @Sid = id, @Absoluta = ExpiracionAbsolutaUtc, @Expira = ExpiraUtc, @Cerrada = CerradaUtc
        FROM dbo.SesionesOperador WITH (UPDLOCK, HOLDLOCK)
        WHERE TokenHash = @TokenHash
          AND OperadorId = @Candidato;
    END;

    -- La hora se toma DESPUÉS de obtener los bloqueos (#69): una sesión que caduca mientras se espera ya no autoriza.
    SET @Ahora = SYSUTCDATETIME();

    IF @Sid IS NULL OR @Cerrada IS NOT NULL OR @Expira <= @Ahora OR @Absoluta <= @Ahora
        OR @OpId IS NULL OR ISNULL(@Activo, 0) = 0
    BEGIN
        THROW 50097, N''La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).'', 1;
    END;

    IF @ReqCambio = 1
    BEGIN
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    IF ISNULL(@Renovar, 0) = 1
    BEGIN
        UPDATE dbo.SesionesOperador
        SET UltimaActividadUtc = @Ahora,
            ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
        WHERE id = @Sid;
    END;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Renovar
    @TokenSesion VARBINARY(32),
    @Vigente BIT OUTPUT,
    @ExpiraUtc DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Vigente = 0;
    SET @ExpiraUtc = NULL;

    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;

    DECLARE @TokenHash VARBINARY(32) = HASHBYTES(''SHA2_256'', @TokenSesion);
    DECLARE @Candidato BIGINT, @Activo BIT, @SesionId BIGINT;
    DECLARE @Expira DATETIME2(3), @Absoluta DATETIME2(3), @Cerrada DATETIME2(3), @Ahora DATETIME2(3), @NuevaExpira DATETIME2(3);

    SELECT @Candidato = OperadorId FROM dbo.SesionesOperador WHERE TokenHash = @TokenHash;
    IF @Candidato IS NULL RETURN;

    -- Mismo orden de bloqueo que las demás operaciones (operador -> sesión), mantenido hasta escribir.
    BEGIN TRANSACTION;

    SELECT @Activo = activo
    FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
    WHERE id = @Candidato;

    SELECT @SesionId = id, @Expira = ExpiraUtc, @Absoluta = ExpiracionAbsolutaUtc, @Cerrada = CerradaUtc
    FROM dbo.SesionesOperador WITH (UPDLOCK, HOLDLOCK)
    WHERE TokenHash = @TokenHash AND OperadorId = @Candidato;

    -- La hora se toma DESPUÉS de obtener los bloqueos (#69): una sesión que caduca mientras se espera ya no autoriza.
    SET @Ahora = SYSUTCDATETIME();

    IF @SesionId IS NOT NULL AND @Activo = 1 AND @Cerrada IS NULL AND @Expira > @Ahora AND @Absoluta > @Ahora
    BEGIN
        SET @NuevaExpira = CASE
            WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora)
            ELSE @Absoluta
        END;

        UPDATE dbo.SesionesOperador
        SET UltimaActividadUtc = @Ahora,
            ExpiraUtc = @NuevaExpira
        WHERE id = @SesionId;

        SET @Vigente = 1;
        SET @ExpiraUtc = @NuevaExpira;
    END;

    COMMIT TRANSACTION;
END';

    -- 2. Emisión
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_ReferenciaCobro_Emitir
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @IdMiembro BIGINT,
    @ExigirSocioExistente BIT = 1,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    IF @Ref IS NULL OR LEN(@Ref) = 0
    BEGIN
        THROW 50072, N''La referencia de operación es obligatoria.'', 1;
    END;

    IF @IdMiembro IS NULL OR @IdMiembro <= 0
    BEGIN
        THROW 50072, N''El identificador del socio debe ser mayor a cero.'', 1;
    END;

    -- Identidad: solo la de la sesión emitida por el servidor (migración 010); no se acepta un operador declarado.
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @OpUsuario NVARCHAR(50), @OpRol NVARCHAR(20), @OpClaveHash NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_RefCobroEmitir;

    BEGIN TRY
        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada del negocio.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @OpUsuario OUTPUT,
            @Rol = @OpRol OUTPUT,
            @ClaveHash = @OpClaveHash OUTPUT;

        IF @OpRol IS NULL OR @OpRol NOT IN (N''admin'', N''recepcion'')
        BEGIN
            THROW 50073, N''El rol del operador no permite registrar referencias de cobro.'', 1;
        END;

        -- Orden consistente de bloqueos (Miembros -> Pagos -> ReferenciasCobroAnuladas -> ReferenciasCobroEmitidas)
        DECLARE @MiembroExiste BIT = 0;
        IF EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro)
            SET @MiembroExiste = 1;

        DECLARE @PagoId BIGINT = NULL;
        DECLARE @PagoMiembroId BIGINT = NULL;
        DECLARE @PagoRef NVARCHAR(64) = NULL;
        SELECT TOP (1) @PagoId = id, @PagoMiembroId = IdMiembro, @PagoRef = ReferenciaOperacion
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @PagoId IS NOT NULL
        BEGIN
            IF @PagoMiembroId IS NOT NULL
            BEGIN
                IF @PagoMiembroId <> @IdMiembro
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio.'', 1;
                END;
            END
            ELSE
            BEGIN
                IF @MiembroExiste = 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio.'', 1;
                END;

                DECLARE @PatronSocioPago NVARCHAR(60) = N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20)) + N'';%'';
                DECLARE @SegmentoRefPago NVARCHAR(140) = N''; Ref='' + dbo.fn_ReferenciaCobro_Canonica(@PagoRef) + N'';'';
                DECLARE @TotalAuditPago BIGINT = 0;
                DECLARE @CoincidenAuditPago BIGINT = 0;
                SELECT
                    @TotalAuditPago = COUNT_BIG(*),
                    @CoincidenAuditPago = ISNULL(SUM(CASE
                        WHEN resultado = N''EXITOSO''
                         AND detalle COLLATE Latin1_General_100_BIN2 LIKE @PatronSocioPago
                         AND CHARINDEX(@SegmentoRefPago COLLATE Latin1_General_100_BIN2, detalle + N'';'') > 0
                        THEN CAST(1 AS BIGINT)
                        ELSE CAST(0 AS BIGINT)
                    END), 0)
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N''COBRO_PLAN''
                  AND entidad = N''Pago''
                  AND entidadId = @PagoId;

                IF @TotalAuditPago <> 1 OR @CoincidenAuditPago <> 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio.'', 1;
                END;
            END;

            SET @Estado = N''YA_PAGADA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        DECLARE @AnulId BIGINT = NULL;
        DECLARE @AnulMiembroId BIGINT = NULL;
        SELECT TOP (1) @AnulId = id, @AnulMiembroId = IdMiembro
        FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @AnulId IS NOT NULL
        BEGIN
            IF @AnulMiembroId IS NULL OR @AnulMiembroId <> @IdMiembro
            BEGIN
                THROW 50076, N''La referencia de operación fue anulada para otro socio.'', 1;
            END;

            SET @Estado = N''YA_ANULADA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        DECLARE @EmitidoMiembroId BIGINT = NULL;
        SELECT TOP (1) @EmitidoMiembroId = IdMiembro
        FROM dbo.ReferenciasCobroEmitidas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoMiembroId IS NOT NULL
        BEGIN
            IF @EmitidoMiembroId <> @IdMiembro
            BEGIN
                THROW 50075, N''La referencia de operación pertenece a otro socio.'', 1;
            END;

            SET @Estado = N''YA_EMITIDA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        IF @MiembroExiste = 0
        BEGIN
            IF ISNULL(@ExigirSocioExistente, 1) = 1
            BEGIN
                THROW 50074, N''No se encontró el socio indicado para registrar la referencia de cobro.'', 1;
            END;

            SET @Estado = N''SOCIO_NO_EXISTE'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
        VALUES (@Ref, @IdMiembro, @OperadorId, @OpUsuario);

        SET @Estado = N''EMITIDA'';
        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_RefCobroEmitir;
        END;
        SET @Estado = NULL;
        THROW;
    END CATCH;
END';

    -- 3. Anulación
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_ReferenciaCobro_Anular
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @IdMiembro BIGINT,
    @Motivo NVARCHAR(250),
    @IdAnulacion BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @IdAnulacion = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    IF @Ref IS NULL OR LEN(@Ref) = 0
    BEGIN
        THROW 50072, N''La referencia de operación es obligatoria.'', 1;
    END;

    IF @IdMiembro IS NULL OR @IdMiembro <= 0
    BEGIN
        THROW 50072, N''El identificador del socio debe ser mayor a cero.'', 1;
    END;

    DECLARE @MotivoLimpio NVARCHAR(250) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' '')));
    IF LEN(@MotivoLimpio) < 3
    BEGIN
        THROW 50072, N''Indica el motivo de la anulación (mínimo 3 caracteres).'', 1;
    END;

    -- Identidad: solo la de la sesión emitida por el servidor (migración 010); no se acepta un operador declarado.
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @OpUsuario NVARCHAR(50), @OpRol NVARCHAR(20), @OpClaveHash NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_RefCobroAnular;

    BEGIN TRY
        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada del negocio.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''La sesión del operador ya no es válida en el servidor (cerrada, caducada o cuenta inactiva).'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @OpUsuario OUTPUT,
            @Rol = @OpRol OUTPUT,
            @ClaveHash = @OpClaveHash OUTPUT;

        IF @OpRol IS NULL OR @OpRol NOT IN (N''admin'', N''recepcion'')
        BEGIN
            THROW 50073, N''El rol del operador no permite anular referencias de cobro.'', 1;
        END;

        -- 1. Serializar con cualquier cobro del mismo socio
        DECLARE @MiembroExiste BIT = 0;
        IF EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro)
            SET @MiembroExiste = 1;

        -- 2. Nunca anular una referencia ya pagada (lectura bloqueante válida bajo RCSI)
        DECLARE @PagoId BIGINT = NULL;
        DECLARE @PagoMiembroId BIGINT = NULL;
        DECLARE @PagoRef NVARCHAR(64) = NULL;
        SELECT TOP (1) @PagoId = id, @PagoMiembroId = IdMiembro, @PagoRef = ReferenciaOperacion
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @PagoId IS NOT NULL
        BEGIN
            IF @PagoMiembroId IS NOT NULL
            BEGIN
                IF @PagoMiembroId <> @IdMiembro
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.'', 1;
                END;
            END
            ELSE
            BEGIN
                IF @MiembroExiste = 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.'', 1;
                END;

                DECLARE @PatronSocioPago NVARCHAR(60) = N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20)) + N'';%'';
                DECLARE @SegmentoRefPago NVARCHAR(140) = N''; Ref='' + dbo.fn_ReferenciaCobro_Canonica(@PagoRef) + N'';'';
                DECLARE @TotalAuditPago BIGINT = 0;
                DECLARE @CoincidenAuditPago BIGINT = 0;
                SELECT
                    @TotalAuditPago = COUNT_BIG(*),
                    @CoincidenAuditPago = ISNULL(SUM(CASE
                        WHEN resultado = N''EXITOSO''
                         AND detalle COLLATE Latin1_General_100_BIN2 LIKE @PatronSocioPago
                         AND CHARINDEX(@SegmentoRefPago COLLATE Latin1_General_100_BIN2, detalle + N'';'') > 0
                        THEN CAST(1 AS BIGINT)
                        ELSE CAST(0 AS BIGINT)
                    END), 0)
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N''COBRO_PLAN''
                  AND entidad = N''Pago''
                  AND entidadId = @PagoId;

                IF @TotalAuditPago <> 1 OR @CoincidenAuditPago <> 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.'', 1;
                END;
            END;

            SET @Estado = N''YA_REGISTRADO'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        -- 3. ¿Ya anulada? (idempotente solo para el mismo socio)
        DECLARE @IdAnulPrev BIGINT = NULL;
        DECLARE @SocioAnulPrev BIGINT = NULL;
        SELECT TOP (1) @IdAnulPrev = id, @SocioAnulPrev = IdMiembro
        FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @IdAnulPrev IS NOT NULL
        BEGIN
            IF @SocioAnulPrev IS NULL OR @SocioAnulPrev <> @IdMiembro
            BEGIN
                THROW 50076, N''La referencia de operación fue anulada para otro socio.'', 1;
            END;

            SET @IdAnulacion = @IdAnulPrev;
            SET @Estado = N''YA_ANULADA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        -- 4. Titularidad en servidor: exigir emisión previa vinculada exactamente a este socio
        DECLARE @SocioEmitido BIGINT = NULL;
        SELECT TOP (1) @SocioEmitido = IdMiembro
        FROM dbo.ReferenciasCobroEmitidas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @SocioEmitido IS NULL
        BEGIN
            THROW 50077, N''La referencia de operación no está vinculada a este socio en el servidor y no puede anularse.'', 1;
        END;

        IF @SocioEmitido <> @IdMiembro
        BEGIN
            THROW 50075, N''La referencia de operación pertenece a otro socio; no se anuló.'', 1;
        END;

        -- 5. Registrar anulación y auditoría COBRO_ANULAR_REFERENCIA en la misma transacción
        INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
        VALUES (@Ref, @IdMiembro, @MotivoLimpio, @OperadorId, @OpUsuario);

        SET @IdAnulacion = CAST(SCOPE_IDENTITY() AS BIGINT);

        DECLARE @AhoraUtc DATETIME2(0) = CAST(SYSUTCDATETIME() AS DATETIME2(0));
        DECLARE @Detalle NVARCHAR(500) = LEFT(N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20)) + N''; Ref='' + @Ref, 500);
        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @OpUsuario, @OpRol, N''COBRO'', N''COBRO_ANULAR_REFERENCIA'', N''ReferenciaCobro'', @IdAnulacion,
             @MotivoLimpio, @Detalle, N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N''ANULADA'';
        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_RefCobroAnular;
        END;
        SET @IdAnulacion = NULL;
        SET @Estado = NULL;
        THROW;
    END CATCH;
END';

    -- 4. Permisos del rol de mínimos privilegios, si ya fue configurado
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Emitir TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Anular TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.usp_SesionOperador_ValidarEnTransaccion TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_VerificarVigente TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Renovar TO [rl_GymAppRuntime];
        ';
    END;

    -- 5. Protección en el servidor: una 007 anterior (de un paquete antiguo, con su propio instalador, o ejecutada a mano)
    --    falla y se revierte en vez de reinstalar los procedimientos sin sesión.
    EXEC sp_executesql N'CREATE OR ALTER TRIGGER TR_GymReferenciasCobro_ExigirSesion
ON DATABASE
FOR CREATE_PROCEDURE, ALTER_PROCEDURE
AS
BEGIN
    -- La versión de estos procedimientos se reconoce por su firma: todas las que exigen la sesión tienen @TokenSesion y las
    -- anteriores a la 010 reciben el operador como parámetro. Se comprueba el resultado, venga del script que venga.
    SET NOCOUNT ON;

    IF EXISTS (
        SELECT 1
        FROM (VALUES (OBJECT_ID(N''dbo.usp_ReferenciaCobro_Emitir'', N''P'')), (OBJECT_ID(N''dbo.usp_ReferenciaCobro_Anular'', N''P''))) AS v(id)
        WHERE v.id IS NOT NULL
          AND (NOT EXISTS (SELECT 1 FROM sys.parameters AS p WHERE p.object_id = v.id AND p.name = N''@TokenSesion'')
               OR EXISTS (SELECT 1 FROM sys.parameters AS p WHERE p.object_id = v.id AND p.name IN (N''@OperadorId'', N''@OperadorUsuario'')))
    )
    BEGIN
        THROW 50110, N''Esta base ya tiene la migración 010: no se admite una versión de usp_ReferenciaCobro_Emitir o usp_ReferenciaCobro_Anular que no exija la sesión del operador. El paquete o el script es anterior a la base; usa uno igual o más reciente.'', 1;
    END;
END';
    EXEC sp_executesql N'ENABLE TRIGGER TR_GymReferenciasCobro_ExigirSesion ON DATABASE;';

    -- 6. Verificación final: ambos exigen el token y ninguno acepta un operador declarado
    IF (SELECT COUNT(*) FROM sys.parameters
        WHERE object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P'))
          AND name = N'@TokenSesion') <> 2
        OR EXISTS (SELECT 1 FROM sys.parameters
        WHERE object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P'))
          AND name IN (N'@OperadorId', N'@OperadorUsuario'))
        OR NOT EXISTS (SELECT 1 FROM sys.triggers WHERE name = N'TR_GymReferenciasCobro_ExigirSesion' AND parent_class = 0 AND is_disabled = 0)
    BEGIN
        THROW 50070, N'ERROR: La migración 010 no dejó los procedimientos de referencias de cobro con token de sesión y su protección. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 010 aplicada correctamente en [' + @DbName + N'] (emisión y anulación de referencias con sesión de operador).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
