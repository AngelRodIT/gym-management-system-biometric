/*
================================================================================
 Gym System - Migración 020: Devoluciones de membresías y ventas
 Archivo: database/migrations/020_devoluciones_membresias_ventas.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 018; 019 reservada para #135):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/020_devoluciones_membresias_ventas.sql

 PROPÓSITO (#139, reglas decididas en #16 y Docs/CIERRE_CAJA.md):
 - dbo.PagosDevoluciones (folio DEV-000001): registra la devolución completa de un cobro de membresía por el mismo medio
   de pago. El cobro original en dbo.Pagos se conserva intacto; UQ_PagosDevoluciones_Pago impide devolverlo dos veces y
   UQ_PagosDevoluciones_Referencia garantiza idempotencia ante reintentos.
 - dbo.VentasCanceladas: añade MedioPago, Importe y ReferenciaOperacion (opcionales para filas anteriores).
 - dbo.vw_Ingresos: incluye MEMBRESIA_DEVUELTA en negativo el día en que se registra la devolución, junto con
   PRODUCTO_CANCELADO, de modo que Inicio y Pagos descuenten lo devuelto.
 - dbo.usp_Pago_Devolver (solo administración, con token de sesión y LOCK_TIMEOUT de 10 s):
     * Exige motivo obligatorio (mínimo 3 caracteres) y referencia de operación.
     * Reintentar con la misma referencia sobre el mismo pago devuelve el registro existente (YA_DEVUELTO), incluso pasado el
       plazo, sin duplicar filas ni auditoría ni volver a tocar la vigencia.
     * Un segundo intento con otra referencia se rechaza (50182).
     * Exige medio de pago en el cobro original (50183) y plazo máximo de 7 días naturales (50184).
     * Si el socio tiene un cobro posterior vigente con efecto en vigencia, se rechaza indicando cuál (50185).
     * Si el cobro dio la vigencia actual y tiene vigencia previa guardada (018), la restaura y recalcula Activo/Inactivo.
     * Si no consta la vigencia previa (cobros anteriores a la 018 o vigencia cambiada fuera de la aplicación), exige
       confirmación expresa (@ConfirmarSinRestaurarVigencia = 1; sin ella rechaza con 50186) y no modifica dbo.Miembros.
     * Orden canónico de bloqueos: Operadores -> SesionesOperador -> Miembros -> Pagos -> PagosDevoluciones.
     * Audita PAGO_DEVOLVER en dbo.AuditoriaOperaciones dentro de la misma transacción.
 - dbo.usp_Venta_Cancelar (reutiliza la cancelación de ventas, sin duplicarla): añade plazo máximo de 7 días naturales
   (50162), soporte de @ReferenciaOperacion para reintento idempotente / rechazo de doble devolución (50163/50164) y
   @ExigirMotivo opcional (0 por defecto para compatibilidad con Ventas -> Historial; 1 desde Configuración -> Devoluciones).
 - El rol de la aplicación solo lee dbo.PagosDevoluciones (DENY INSERT, UPDATE, DELETE) y ejecuta los procedimientos.
 - Idempotente y atómica: reejecutarla conserva todas las filas existentes.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Ventas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.VentasCanceladas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.fn_DiaGimnasio', N'FN') IS NULL
    OR OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    OR COL_LENGTH(N'dbo.Pagos', N'VigenciaPreviaGuardada') IS NULL
    OR COL_LENGTH(N'dbo.Miembros', N'VigenciaPagoId') IS NULL
BEGIN
    RAISERROR(N'ERROR: A la base de datos [%s] le faltan migraciones anteriores. Aplica antes las migraciones 001 a 018.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dbo.PagosDevoluciones', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.PagosDevoluciones
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_PagosDevoluciones PRIMARY KEY,

    PagoId BIGINT NOT NULL
        CONSTRAINT FK_PagosDevoluciones_Pago REFERENCES dbo.Pagos (id),

    Folio AS (
        CONVERT(
            NVARCHAR(32),
            N''DEV-'' + CASE
                WHEN id < 1000000 THEN RIGHT(N''000000'' + CAST(id AS NVARCHAR(20)), 6)
                ELSE CAST(id AS NVARCHAR(20))
            END
        )
    ) PERSISTED,

    Importe DECIMAL(10,2) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    Motivo NVARCHAR(250) NOT NULL,

    -- Hora local del gimnasio puesta por el servidor; con ella cuentan Inicio y Pagos.
    FechaHora DATETIME NOT NULL,

    DiaRegistro DATE NOT NULL,

    RegistradoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_PagosDevoluciones_RegistradoUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_PagosDevoluciones_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    OperadorNombreHistorico NVARCHAR(120) NOT NULL,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    VigenciaRestaurada BIT NOT NULL,

    EstadoMiembroAnterior NVARCHAR(20) NULL,

    EstadoMiembroNuevo NVARCHAR(20) NULL,

    VigenciaDetalle NVARCHAR(200) NULL,

    CONSTRAINT UQ_PagosDevoluciones_Pago UNIQUE (PagoId),

    CONSTRAINT UQ_PagosDevoluciones_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_PagosDevoluciones_Importe_NoNegativo
        CHECK (Importe >= 0),

    CONSTRAINT CK_PagosDevoluciones_MedioPago_NoVacio
        CHECK (LEN(LTRIM(RTRIM(MedioPago))) > 0),

    CONSTRAINT CK_PagosDevoluciones_Motivo_NoVacio
        CHECK (LEN(LTRIM(RTRIM(Motivo))) >= 3),

    CONSTRAINT CK_PagosDevoluciones_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.PagosDevoluciones') AND name = N'UX_PagosDevoluciones_Folio')
        EXEC sp_executesql N'CREATE UNIQUE NONCLUSTERED INDEX UX_PagosDevoluciones_Folio ON dbo.PagosDevoluciones (Folio);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.PagosDevoluciones') AND name = N'IX_PagosDevoluciones_FechaHora')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_PagosDevoluciones_FechaHora ON dbo.PagosDevoluciones (FechaHora) INCLUDE (PagoId, Importe);';

    IF COL_LENGTH(N'dbo.VentasCanceladas', N'MedioPago') IS NULL
        EXEC sp_executesql N'ALTER TABLE dbo.VentasCanceladas ADD
    MedioPago NVARCHAR(40) NULL,
    Importe DECIMAL(10,2) NULL,
    ReferenciaOperacion NVARCHAR(64) NULL;';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.VentasCanceladas') AND name = N'UX_VentasCanceladas_ReferenciaOperacion')
        EXEC sp_executesql N'CREATE UNIQUE NONCLUSTERED INDEX UX_VentasCanceladas_ReferenciaOperacion
    ON dbo.VentasCanceladas (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;';

    EXEC sp_executesql N'CREATE OR ALTER VIEW dbo.vw_Ingresos
AS
    -- Única fuente de los ingresos de Inicio y Pagos: membresías, visitas, productos y, en negativo, las devoluciones de
    -- membresías y las ventas canceladas el día en que se hacen (no cambia lo ya reportado de días anteriores).
    SELECT N''MEMBRESIA'' AS Origen, p.id AS OrigenId, p.Fecha AS Fecha, p.Monto AS Importe
    FROM dbo.Pagos AS p
    UNION ALL
    SELECT N''MEMBRESIA_DEVUELTA'', d.PagoId, d.FechaHora, -d.Importe
    FROM dbo.PagosDevoluciones AS d
    UNION ALL
    SELECT N''VISITA'', v.id, v.fecha, v.precio
    FROM dbo.Visitas AS v
    UNION ALL
    SELECT N''PRODUCTO'', s.id, s.FechaHora, s.Total
    FROM dbo.Ventas AS s
    UNION ALL
    SELECT N''PRODUCTO_CANCELADO'', c.VentaId, c.FechaHora, -s.Total
    FROM dbo.VentasCanceladas AS c
    INNER JOIN dbo.Ventas AS s ON s.id = c.VentaId;';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Pago_Devolver
    @TokenSesion VARBINARY(32),
    @PagoId BIGINT,
    @Motivo NVARCHAR(250),
    @ReferenciaOperacion NVARCHAR(64),
    @ConfirmarSinRestaurarVigencia BIT = 0,
    @DevolucionId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT,
    @VigenciaRestaurada BIT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Devuelve un cobro de membresía completo por el mismo medio de pago. Solo administración.
    -- El cobro original en dbo.Pagos se conserva intacto; la devolución queda en dbo.PagosDevoluciones y auditada.
    -- Reglas: plazo máximo 7 días naturales; sin cobros posteriores vigentes del socio; restaura la vigencia previa si consta
    -- (migración 018) o exige confirmación expresa sin tocar la vigencia si no consta.
    -- Idempotente por @ReferenciaOperacion sobre el mismo @PagoId (YA_DEVUELTO); un segundo intento con otra referencia se rechaza (50182).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación. Vale para cada bloqueo, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @DevolucionId = NULL;
    SET @Estado = NULL;
    SET @VigenciaRestaurada = NULL;

    DECLARE @Ref NVARCHAR(64) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@ReferenciaOperacion, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' ''))), N'''');
    DECLARE @MotivoLimpio NVARCHAR(250) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' ''))), N'''');
    DECLARE @Confirmar BIT = ISNULL(@ConfirmarSinRestaurarVigencia, 0);

    IF @PagoId IS NULL OR @PagoId <= 0
        THROW 50180, N''Selecciona un cobro de membresía válido para devolver.'', 1;

    IF @Ref IS NULL
        THROW 50180, N''La referencia de operación es obligatoria.'', 1;

    IF @MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 3
        THROW 50180, N''Escribe el motivo de la devolución (al menos 3 caracteres).'', 1;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @IdMiembroInicial BIGINT, @IdMiembro BIGINT, @IdMembresia BIGINT;
    DECLARE @FechaPago DATETIME, @DiaRegistro DATE, @Monto DECIMAL(10,2), @MedioPago NVARCHAR(40), @FolioPago NVARCHAR(32);
    DECLARE @AplicaVigencia BIT, @VigenciaPreviaGuardada BIT;
    DECLARE @VigenciaInicioPrevia DATETIME, @VigenciaFinPrevia DATETIME, @IdMembresiaPrevia BIGINT, @VigenciaPagoIdPrevio BIGINT;
    DECLARE @MiembroExiste BIT = 0, @MiembroEstadoAnterior NVARCHAR(20) = NULL, @MiembroEstadoNuevo NVARCHAR(20) = NULL;
    DECLARE @MiembroVigenciaPagoId BIGINT = NULL;
    DECLARE @DevIdExistente BIGINT, @DevRefExistente NVARCHAR(64), @DevVigExistente BIT, @DevFolioExistente NVARCHAR(32), @DevUsuarioExistente NVARCHAR(50), @DevFechaExistente DATETIME;
    DECLARE @PosteriorId BIGINT, @PosteriorFolio NVARCHAR(32), @PosteriorFecha DATETIME;
    DECLARE @AhoraUtc DATETIME2(3), @AhoraLocal DATETIME, @Hoy DATE, @DiaBase DATE, @Zona NVARCHAR(128);
    DECLARE @VigenciaPagoIdRestaurar BIGINT, @VigenciaDetalle NVARCHAR(200), @NombreOperador NVARCHAR(120), @FolioDevolucion NVARCHAR(32);
    DECLARE @Mensaje NVARCHAR(400);
    DECLARE @Insertada TABLE (id BIGINT NOT NULL);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- 1. Primero la sesión (Operadores -> SesionesOperador), antes de bloquear tablas de negocio.
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede devolver cobros de membresía.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        -- 2. Orden canónico de bloqueos: Miembros antes que Pagos (igual que RegistrarPago y LimpiezaSocios).
        SELECT @IdMiembroInicial = IdMiembro FROM dbo.Pagos WHERE id = @PagoId;
        IF @IdMiembroInicial IS NOT NULL
        BEGIN
            SELECT @MiembroExiste = 1,
                   @MiembroEstadoAnterior = estado,
                   @MiembroVigenciaPagoId = VigenciaPagoId
            FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK)
            WHERE id = @IdMiembroInicial;
        END;

        SELECT @IdMiembro = IdMiembro,
               @IdMembresia = IdMembresia,
               @FechaPago = Fecha,
               @DiaRegistro = DiaRegistro,
               @Monto = Monto,
               @MedioPago = MedioPago,
               @FolioPago = FolioComprobante,
               @AplicaVigencia = AplicaVigencia,
               @VigenciaPreviaGuardada = VigenciaPreviaGuardada,
               @VigenciaInicioPrevia = VigenciaInicioPrevia,
               @VigenciaFinPrevia = VigenciaFinPrevia,
               @IdMembresiaPrevia = IdMembresiaPrevia,
               @VigenciaPagoIdPrevio = VigenciaPagoIdPrevio
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @PagoId;

        IF @FechaPago IS NULL
            THROW 50181, N''El cobro de membresía no existe.'', 1;

        IF @IdMiembro IS NULL
        BEGIN
            SET @MiembroExiste = 0;
            SET @MiembroEstadoAnterior = NULL;
            SET @MiembroVigenciaPagoId = NULL;
        END
        ELSE IF @IdMiembro <> ISNULL(@IdMiembroInicial, -1)
        BEGIN
            SET @MiembroExiste = 0;
            SELECT @MiembroExiste = 1,
                   @MiembroEstadoAnterior = estado,
                   @MiembroVigenciaPagoId = VigenciaPagoId
            FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK)
            WHERE id = @IdMiembro;
        END;

        -- 3. Idempotencia y protección contra doble devolución (antes del plazo: un reintento tras medianoche conserva su resultado).
        SELECT @DevIdExistente = id,
               @DevRefExistente = ReferenciaOperacion,
               @DevVigExistente = VigenciaRestaurada,
               @DevFolioExistente = Folio,
               @DevUsuarioExistente = OperadorUsuario,
               @DevFechaExistente = FechaHora
        FROM dbo.PagosDevoluciones WITH (UPDLOCK, HOLDLOCK)
        WHERE PagoId = @PagoId;

        IF @DevIdExistente IS NOT NULL
        BEGIN
            IF @DevRefExistente COLLATE Latin1_General_100_BIN2 = @Ref
            BEGIN
                SET @DevolucionId = @DevIdExistente;
                SET @Estado = N''YA_DEVUELTO'';
                SET @VigenciaRestaurada = @DevVigExistente;
                COMMIT TRANSACTION;
                RETURN;
            END;

            SET @Mensaje = N''Este cobro ya fue devuelto ('' + @DevFolioExistente + N'', el '' + CONVERT(NCHAR(10), @DevFechaExistente, 103) +
                N'' por '' + @DevUsuarioExistente + N''). No se registró ninguna segunda devolución.'';
            THROW 50182, @Mensaje, 1;
        END;

        IF EXISTS (SELECT 1 FROM dbo.PagosDevoluciones WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
            THROW 50182, N''La referencia de operación ya se usó en la devolución de otro cobro. No se registró nada.'', 1;

        -- 4. Mismo medio de pago obligatorio.
        SET @MedioPago = NULLIF(LTRIM(RTRIM(@MedioPago)), N'''');
        IF @MedioPago IS NULL
            THROW 50183, N''Este cobro no tiene medio de pago registrado y no puede devolverse.'', 1;

        -- 5. Plazo máximo de 7 días naturales en la hora del gimnasio (incluido el séptimo día).
        SET @AhoraUtc = SYSUTCDATETIME();
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        SET @Hoy = CONVERT(DATE, @AhoraLocal);
        SET @DiaBase = COALESCE(@DiaRegistro, CONVERT(DATE, @FechaPago));
        IF DATEDIFF(DAY, @DiaBase, @Hoy) > 7
            THROW 50184, N''El cobro supera el plazo máximo de 7 días naturales para devolución. No se devolvió nada.'', 1;

        -- 6. Efecto sobre la vigencia del socio.
        SET @MiembroEstadoNuevo = @MiembroEstadoAnterior;
        IF ISNULL(@AplicaVigencia, 1) = 0
        BEGIN
            SET @VigenciaRestaurada = 0;
            SET @VigenciaDetalle = N''Pago sin efecto en vigencia'';
        END
        ELSE IF @IdMiembro IS NULL OR @MiembroExiste = 0
        BEGIN
            SET @VigenciaRestaurada = 0;
            SET @VigenciaDetalle = N''Socio eliminado; solo se devolvió el importe'';
        END
        ELSE
        BEGIN
            -- Cobro posterior vigente del mismo socio: siempre bloquea, incluso con confirmación expresa.
            SELECT TOP (1)
                   @PosteriorId = p2.id,
                   @PosteriorFolio = p2.FolioComprobante,
                   @PosteriorFecha = p2.Fecha
            FROM dbo.Pagos AS p2 WITH (READCOMMITTEDLOCK)
            WHERE p2.IdMiembro = @IdMiembro
              AND p2.id > @PagoId
              AND ISNULL(p2.AplicaVigencia, 1) = 1
              AND NOT EXISTS (SELECT 1 FROM dbo.PagosDevoluciones AS d2 WHERE d2.PagoId = p2.id)
            ORDER BY p2.id DESC;

            IF @PosteriorId IS NOT NULL
            BEGIN
                SET @Mensaje = N''No se puede devolver este cobro porque el socio tiene un cobro posterior vigente ('' +
                    COALESCE(@PosteriorFolio, N''#'' + CAST(@PosteriorId AS NVARCHAR(20))) + N'' del '' +
                    CONVERT(NCHAR(10), @PosteriorFecha, 103) + N''). Devuelve primero el cobro más reciente.'';
                THROW 50185, @Mensaje, 1;
            END;

            IF @VigenciaPreviaGuardada = 1 AND @MiembroVigenciaPagoId = @PagoId
            BEGIN
                SET @VigenciaPagoIdRestaurar = @VigenciaPagoIdPrevio;
                IF @VigenciaPagoIdRestaurar IS NOT NULL
                    AND EXISTS (SELECT 1 FROM dbo.PagosDevoluciones WHERE PagoId = @VigenciaPagoIdRestaurar)
                    SET @VigenciaPagoIdRestaurar = NULL;

                IF @IdMembresiaPrevia IS NOT NULL
                    AND @VigenciaFinPrevia IS NOT NULL
                    AND (@VigenciaInicioPrevia IS NULL OR CONVERT(DATE, @VigenciaInicioPrevia) <= @Hoy)
                    AND CONVERT(DATE, @VigenciaFinPrevia) >= @Hoy
                    SET @MiembroEstadoNuevo = N''Activo'';
                ELSE
                    SET @MiembroEstadoNuevo = N''Inactivo'';

                UPDATE dbo.Miembros
                SET fechaInicio = @VigenciaInicioPrevia,
                    fechaFin = @VigenciaFinPrevia,
                    idMembresia = @IdMembresiaPrevia,
                    VigenciaPagoId = @VigenciaPagoIdRestaurar,
                    estado = @MiembroEstadoNuevo
                WHERE id = @IdMiembro;

                SET @VigenciaRestaurada = 1;
                SET @VigenciaDetalle = CASE
                    WHEN @VigenciaFinPrevia IS NOT NULL THEN N''Restaurada hasta '' + CONVERT(NCHAR(10), @VigenciaFinPrevia, 103) + N'' ('' + @MiembroEstadoNuevo + N'')''
                    ELSE N''Sin vigencia previa (Inactivo)''
                END;
            END
            ELSE
            BEGIN
                IF @Confirmar = 0
                BEGIN
                    IF @VigenciaPreviaGuardada = 0
                        THROW 50186, N''Este cobro no tiene vigencia previa registrada (anterior a la migración 018 o cobrado con una versión anterior). Requiere confirmación expresa para devolver el importe sin modificar la vigencia del socio.'', 1;
                    ELSE
                        THROW 50186, N''La vigencia actual del socio ya no corresponde a este cobro (fue modificada fuera de la aplicación). Requiere confirmación expresa para devolver el importe sin modificar la vigencia del socio.'', 1;
                END;

                SET @VigenciaRestaurada = 0;
                SET @VigenciaDetalle = CASE
                    WHEN @VigenciaPreviaGuardada = 0 THEN N''No modificada (cobro sin vigencia previa registrada)''
                    ELSE N''No modificada (vigencia cambiada fuera de la aplicación)''
                END;
            END;
        END;

        SELECT @NombreOperador = nombreCompleto FROM dbo.Operadores WHERE id = @OperadorId;

        INSERT INTO dbo.PagosDevoluciones
            (PagoId, Importe, MedioPago, Motivo, FechaHora, DiaRegistro, RegistradoUtc, OperadorId, OperadorUsuario,
             OperadorNombreHistorico, ReferenciaOperacion, VigenciaRestaurada, EstadoMiembroAnterior, EstadoMiembroNuevo, VigenciaDetalle)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES
            (@PagoId, @Monto, @MedioPago, @MotivoLimpio, @AhoraLocal, @Hoy, @AhoraUtc, @OperadorId, @Usuario,
             ISNULL(NULLIF(LTRIM(RTRIM(@NombreOperador)), N''''), @Usuario), @Ref, @VigenciaRestaurada,
             @MiembroEstadoAnterior, @MiembroEstadoNuevo, @VigenciaDetalle);

        SELECT @DevolucionId = id FROM @Insertada;
        SELECT @FolioDevolucion = Folio FROM dbo.PagosDevoluciones WHERE id = @DevolucionId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''COBRO'', N''PAGO_DEVOLVER'', N''Pago'', @PagoId, @MotivoLimpio,
             LEFT(N''FolioDev='' + @FolioDevolucion + N''; FolioPago='' + ISNULL(@FolioPago, N''#'' + CAST(@PagoId AS NVARCHAR(20))) +
                  N''; Monto='' + CONVERT(NVARCHAR(20), @Monto) + N'' MXN; MedioPago='' + @MedioPago +
                  N''; VigenciaRestaurada='' + CAST(@VigenciaRestaurada AS NCHAR(1)) +
                  CASE WHEN @Confirmar = 1 AND @VigenciaRestaurada = 0 THEN N''; ConfirmadaSinRestaurar=1'' ELSE N'''' END +
                  N''; Ref='' + @Ref, 500),
             N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N''DEVUELTO'';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @DevolucionId = NULL;
        SET @Estado = NULL;
        SET @VigenciaRestaurada = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupados los datos del cobro y el servidor dejó de esperar. Verifica si se devolvió antes de repetir.'', 1;
        IF ERROR_NUMBER() IN (2601, 2627)
            THROW 50182, N''Este cobro o esta referencia de devolución ya se registró en otra operación. Verifica su estado antes de repetir.'', 1;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Venta_Cancelar
    @TokenSesion VARBINARY(32),
    @VentaId BIGINT,
    @Motivo NVARCHAR(250) = NULL,
    @Estado NVARCHAR(30) = NULL OUTPUT,
    @ReferenciaOperacion NVARCHAR(64) = NULL,
    @ExigirMotivo BIT = 0
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Cancela/devuelve una venta completa por el mismo medio de pago hasta 7 días naturales después. La venta se conserva. Solo administración.
    -- Sin @ReferenciaOperacion (Ventas -> Historial): repetirla devuelve YA_CANCELADA y el motivo es opcional (salvo @ExigirMotivo = 1).
    -- Con @ReferenciaOperacion (Configuración -> Devoluciones): repetir con la misma referencia es idempotente (YA_CANCELADA);
    -- intentar devolver de nuevo con otra referencia se rechaza (50164), y reutilizar una referencia en otra venta se rechaza (50163).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @Estado = NULL;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Folio NVARCHAR(32), @Total DECIMAL(10,2), @MedioPago NVARCHAR(40), @FechaVenta DATETIME, @NombreOperador NVARCHAR(120), @Zona NVARCHAR(128);
    DECLARE @AhoraUtc DATETIME2(3), @AhoraLocal DATETIME;
    DECLARE @CancelacionExistenteId BIGINT, @RefExistente NVARCHAR(64);
    DECLARE @MotivoLimpio NVARCHAR(250) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' ''))), N'''');
    DECLARE @Ref NVARCHAR(64) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@ReferenciaOperacion, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' ''))), N'''');

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede cancelar ventas.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        SELECT @Folio = Folio, @Total = Total, @MedioPago = MedioPago, @FechaVenta = FechaHora
        FROM dbo.Ventas WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @VentaId;

        IF @Folio IS NULL
            THROW 50151, N''La venta no existe.'', 1;

        SELECT @CancelacionExistenteId = id, @RefExistente = ReferenciaOperacion
        FROM dbo.VentasCanceladas WITH (UPDLOCK, HOLDLOCK)
        WHERE VentaId = @VentaId;

        IF @CancelacionExistenteId IS NOT NULL
        BEGIN
            IF @Ref IS NULL OR (@RefExistente IS NOT NULL AND @RefExistente COLLATE Latin1_General_100_BIN2 = @Ref)
            BEGIN
                SET @Estado = N''YA_CANCELADA'';
                COMMIT TRANSACTION;
                RETURN;
            END;

            THROW 50164, N''Esta venta ya fue cancelada o devuelta anteriormente. No se registró ninguna segunda devolución.'', 1;
        END;

        IF @Ref IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.VentasCanceladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
            THROW 50163, N''La referencia de operación ya se usó en la devolución de otra venta. No se registró nada.'', 1;

        IF ISNULL(@ExigirMotivo, 0) = 1 AND (@MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 3)
            THROW 50150, N''Escribe el motivo de la devolución (al menos 3 caracteres).'', 1;

        SET @AhoraUtc = SYSUTCDATETIME();
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        IF DATEDIFF(DAY, CONVERT(DATE, @FechaVenta), CONVERT(DATE, @AhoraLocal)) > 7
            THROW 50162, N''La venta supera el plazo máximo de 7 días naturales para devolución o cancelación.'', 1;

        SELECT @NombreOperador = nombreCompleto FROM dbo.Operadores WHERE id = @OperadorId;

        INSERT INTO dbo.VentasCanceladas
            (VentaId, Motivo, FechaHora, RegistradoUtc, OperadorId, OperadorUsuario, OperadorNombreHistorico, MedioPago, Importe, ReferenciaOperacion)
        VALUES
            (@VentaId, @MotivoLimpio, @AhoraLocal, @AhoraUtc, @OperadorId, @Usuario,
             ISNULL(NULLIF(LTRIM(RTRIM(@NombreOperador)), N''''), @Usuario), @MedioPago, @Total, @Ref);

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''VENTA'', N''VENTA_CANCELAR'', N''Venta'', @VentaId, @MotivoLimpio,
             LEFT(N''Folio='' + @Folio + N''; Total='' + CONVERT(NVARCHAR(20), @Total) + N'' MXN; MedioPago='' + @MedioPago +
                  CASE WHEN @Ref IS NOT NULL THEN N''; Ref='' + @Ref ELSE N'''' END, 500), N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N''CANCELADA'';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupada la venta y el servidor dejó de esperar. No se canceló: vuelve a intentarlo.'', 1;
        IF ERROR_NUMBER() IN (2601, 2627) AND @Ref IS NOT NULL
            THROW 50163, N''Esta venta o esta referencia de devolución ya se registró en otra operación. Verifica su estado antes de repetir.'', 1;
        THROW;
    END CATCH;
END';

    -- Permisos del rol de mínimos privilegios, si ya fue configurado: lectura directa y escritura solo por procedimiento.
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.PagosDevoluciones TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.PagosDevoluciones TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.vw_Ingresos TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Pago_Devolver TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_Cancelar TO [rl_GymAppRuntime];
        ';
    END;

    -- Verificación final: tabla, columnas nuevas, vista y procedimientos con token de sesión.
    IF OBJECT_ID(N'dbo.PagosDevoluciones', N'U') IS NULL
        OR COL_LENGTH(N'dbo.VentasCanceladas', N'ReferenciaOperacion') IS NULL
        OR OBJECT_ID(N'dbo.vw_Ingresos', N'V') IS NULL
        OR OBJECT_ID(N'dbo.usp_Pago_Devolver', N'P') IS NULL
        OR NOT EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Pago_Devolver', N'P') AND name = N'@TokenSesion')
        OR NOT EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Venta_Cancelar', N'P') AND name = N'@ReferenciaOperacion')
    BEGIN
        THROW 50180, N'ERROR: La migración 020 no dejó completas las devoluciones de membresías y ventas. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 020 aplicada correctamente en [' + @DbName + N'] (devoluciones de membresías y ventas).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
