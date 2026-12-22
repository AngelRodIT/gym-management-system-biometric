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
 - La comparación del socio en la auditoría de un pago huérfano distingue mayúsculas, igual que Core.
 - Única migración que crea estos dos procedimientos: reejecutar la 007 no devuelve la versión anterior.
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

    -- 1. Emisión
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

    -- 2. Anulación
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

    -- 3. Permisos del rol de mínimos privilegios, si ya fue configurado
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Emitir TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Anular TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.usp_SesionOperador_ValidarEnTransaccion TO [rl_GymAppRuntime];
        ';
    END;

    -- 4. Verificación final: ambos exigen el token y ninguno acepta un operador declarado
    IF (SELECT COUNT(*) FROM sys.parameters
        WHERE object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P'))
          AND name = N'@TokenSesion') <> 2
        OR EXISTS (SELECT 1 FROM sys.parameters
        WHERE object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P'))
          AND name IN (N'@OperadorId', N'@OperadorUsuario'))
    BEGIN
        THROW 50070, N'ERROR: La migración 010 no dejó los procedimientos de referencias de cobro con token de sesión. Se revierte la transacción.', 1;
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
