/*
================================================================================
 Gym System - Migración 017: Referencias de venta emitidas en el servidor
 Archivo: database/migrations/017_ventas_referencias_emitidas.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 016):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/017_ventas_referencias_emitidas.sql

 PROPÓSITO (#129):
 - dbo.VentasReferenciasEmitidas y dbo.usp_Venta_EmitirReferencia (recepción y administración): cada venta queda anunciada en
   el servidor antes de cobrarla, con operador, hora, puesto y productos. Si la aplicación se cierra con un intento aún en
   curso, al volver a abrirla se reconoce y hay que verificarlo o anularlo antes de repetir la venta. Las ventas iguales
   se emiten de una en una: si aparece otra después de lo que vio el operador, la nueva se rechaza (50159) y se le vuelve a preguntar.
 - dbo.usp_Venta_Registrar exige una referencia emitida (50158) hace menos de 12 horas y no anulada (50156).
 - dbo.usp_Venta_AnularReferencia no anula la que otro puesto emitió hace menos de 5 minutos (50161).
 - FK_Ventas_ReferenciaEmitida exige la emisión también en la tabla: aunque se vuelva a ejecutar la 016, que instala el
   procedimiento anterior, ninguna venta nueva se guarda sin emisión. Las ventas anteriores quedan exentas (WITH NOCHECK).
 - usp_Venta_EmitirReferencia, usp_Venta_Registrar, usp_Venta_AnularReferencia y usp_Venta_Cancelar esperan cada bloqueo un
   máximo de 10 s. Si se agota, revierten y lo dicen (50160): la aplicación deja la venta pendiente de verificar.
 - El rol de la aplicación solo lee la tabla nueva (DENY INSERT, UPDATE, DELETE).
 - Idempotente y atómica. No modifica ventas, pagos, visitas ni socios. Las migraciones se repiten en orden y completas: ejecutar
   la 016 sin esta después devuelve los procedimientos anteriores. La aplicación y el diagnóstico avisan entonces de la 017.

 DESPLIEGUE: actualiza la base y la aplicación de todos los puestos a la vez, con la aplicación cerrada. Una versión anterior
 de la aplicación no puede vender productos contra una base con la 017: avisa y no cobra nada. Lo demás no cambia.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Ventas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.VentasReferenciasAnuladas', N'U') IS NULL
    OR OBJECT_ID(N'dbo.usp_Venta_AnularReferencia', N'P') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene las ventas de productos. Aplica antes las migraciones 001 a 016.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dbo.VentasReferenciasEmitidas', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.VentasReferenciasEmitidas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasReferenciasEmitidas PRIMARY KEY,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    EmitidaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VentasReferenciasEmitidas_EmitidaUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VentasReferenciasEmitidas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    -- Instalación de la aplicación que la emitió. El nombre del equipo (HOST_NAME) solo se muestra: puede repetirse o cambiar.
    PuestoId UNIQUEIDENTIFIER NOT NULL,

    Puesto NVARCHAR(128) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    -- <r n="1" p="ProductoId" c="Cantidad" precio="Precio que vio el operador"/> por producto
    Renglones XML NOT NULL,

    -- Productos y cantidades, sin orden ni precios: dos ventas iguales tienen el mismo
    ContenidoHash BINARY(32) NOT NULL,

    CONSTRAINT UQ_VentasReferenciasEmitidas_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_VentasReferenciasEmitidas_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);';

    -- Intentos recientes sin resolver, al abrir Ventas y antes de cobrar
    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.VentasReferenciasEmitidas') AND name = N'IX_VentasReferenciasEmitidas_EmitidaUtc')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_VentasReferenciasEmitidas_EmitidaUtc ON dbo.VentasReferenciasEmitidas (EmitidaUtc);';

    -- Ventas iguales: al emitir y al revisar
    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.VentasReferenciasEmitidas') AND name = N'IX_VentasReferenciasEmitidas_ContenidoHash')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_VentasReferenciasEmitidas_ContenidoHash ON dbo.VentasReferenciasEmitidas (ContenidoHash);';

    IF OBJECT_ID(N'dbo.FK_Ventas_ReferenciaEmitida', N'F') IS NULL
        EXEC sp_executesql N'ALTER TABLE dbo.Ventas WITH NOCHECK ADD CONSTRAINT FK_Ventas_ReferenciaEmitida FOREIGN KEY (ReferenciaOperacion) REFERENCES dbo.VentasReferenciasEmitidas (ReferenciaOperacion);';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Venta_EmitirReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @MedioPago NVARCHAR(40),
    @Renglones XML,
    @PuestoId UNIQUEIDENTIFIER,
    @UltimaEmisionVista BIGINT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Deja constancia de una venta antes de cobrarla: quién, cuándo, en qué puesto y qué productos. Recepción y administración.
    -- No cobra nada. Si la aplicación se cierra sin saber el resultado, una referencia emitida sin venta ni anulación permite
    -- reconocer el intento al volver a abrirla. Repetirla con el mismo contenido no hace nada más; con otro se rechaza (50153).
    -- @UltimaEmisionVista: MAX(id) entre las ventas iguales al consultar lo que se mostró al operador (0 sin ninguna). Si después apareció otra venta igual,
    -- registrada o en curso, se rechaza (50159) para que la vea antes de cobrar.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @Medio NVARCHAR(40) = LTRIM(RTRIM(@MedioPago));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @EmitidoMedio NVARCHAR(40), @Emitidos XML, @Contenido XML, @ContenidoHash BINARY(32), @Recurso NVARCHAR(255), @Bloqueo INT;
    DECLARE @Pedido TABLE (Renglon INT NOT NULL PRIMARY KEY, ProductoId BIGINT NULL, Cantidad INT NULL, PrecioVisto DECIMAL(10,2) NULL);

    IF @Ref IS NULL OR LEN(@Ref) = 0
        THROW 50150, N''La referencia de operación es obligatoria.'', 1;

    IF @Medio IS NULL OR LEN(@Medio) = 0
        THROW 50150, N''Elige el medio de pago.'', 1;

    INSERT INTO @Pedido (Renglon, ProductoId, Cantidad, PrecioVisto)
    SELECT r.value(''@n'', ''INT''), r.value(''@p'', ''BIGINT''), r.value(''@c'', ''INT''), r.value(''@precio'', ''DECIMAL(10,2)'')
    FROM @Renglones.nodes(''/r'') AS x(r);

    IF (SELECT COUNT(*) FROM @Pedido) NOT BETWEEN 1 AND 50
        THROW 50150, N''La venta debe tener entre 1 y 50 productos distintos.'', 1;

    IF EXISTS (SELECT 1 FROM @Pedido WHERE ProductoId IS NULL OR ProductoId <= 0 OR Cantidad IS NULL OR Cantidad NOT BETWEEN 1 AND 999)
        THROW 50150, N''Cada producto de la venta debe tener una cantidad de 1 a 999.'', 1;

    IF (SELECT COUNT(DISTINCT ProductoId) FROM @Pedido) <> (SELECT COUNT(*) FROM @Pedido)
        THROW 50150, N''Un producto aparece dos veces en la venta: junta sus cantidades en un solo renglón.'', 1;

    IF @PuestoId IS NULL OR @UltimaEmisionVista IS NULL
        THROW 50150, N''Falta el puesto o lo que se mostró al operador antes de confirmar la venta.'', 1;

    SELECT @ContenidoHash = HASHBYTES(''SHA2_256'', STRING_AGG(CONCAT(ProductoId, N'':'', Cantidad), N'','') WITHIN GROUP (ORDER BY ProductoId)) FROM @Pedido;
    SET @Contenido = (SELECT Renglon AS [@n], ProductoId AS [@p], Cantidad AS [@c], PrecioVisto AS [@precio]
                      FROM @Pedido ORDER BY Renglon FOR XML PATH(''r''), TYPE);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la venta.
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
            THROW 50157, N''El rol del operador no permite vender productos.'', 1;

        -- Las ventas iguales, de una en una: sus id se confirman en orden y @UltimaEmisionVista separa las que el operador vio de las
        -- posteriores. Solo espera quien vende lo mismo; por eso las lecturas de abajo tampoco tocan filas de otras ventas.
        SET @Recurso = N''Venta:'' + CONVERT(NVARCHAR(64), @ContenidoHash, 2);
        EXEC @Bloqueo = sp_getapplock @Resource = @Recurso, @LockMode = N''Exclusive'', @LockOwner = N''Transaction'', @LockTimeout = 10000;
        IF @Bloqueo < 0
            THROW 50160, N''Otra venta igual se está preparando y el servidor dejó de esperar. La venta no se envió a cobrar: vuelve a intentarlo.'', 1;

        SELECT @EmitidoMedio = MedioPago, @Emitidos = Renglones
        FROM dbo.VentasReferenciasEmitidas
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoMedio IS NULL
        BEGIN
            IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasEmitidas AS e WITH (FORCESEEK (IX_VentasReferenciasEmitidas_ContenidoHash (ContenidoHash)))
                       WHERE e.id > @UltimaEmisionVista AND e.ContenidoHash = @ContenidoHash
                         AND NOT EXISTS (SELECT 1 FROM dbo.VentasReferenciasAnuladas AS a WITH (FORCESEEK) WHERE a.ReferenciaOperacion = e.ReferenciaOperacion))
                THROW 50159, N''Mientras se confirmaba esta venta se empezó otra igual. No se cobró nada: revísala antes de cobrar.'', 1;

            INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, EmitidaUtc, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones, ContenidoHash)
            VALUES (@Ref, SYSUTCDATETIME(), @OperadorId, @Usuario, @PuestoId, ISNULL(HOST_NAME(), N''''), @Medio, @Contenido, @ContenidoHash);
        END
        ELSE IF @EmitidoMedio COLLATE Latin1_General_100_BIN2 <> @Medio
            OR CONVERT(NVARCHAR(MAX), @Emitidos) COLLATE Latin1_General_100_BIN2 <> CONVERT(NVARCHAR(MAX), @Contenido)
            THROW 50153, N''La referencia de operación ya se emitió para otra venta con distinto contenido. No se cobró nada.'', 1;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupados los datos de la sesión o una venta igual y el servidor dejó de esperar. La venta no se envió a cobrar: vuelve a intentarlo.'', 1;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Venta_Registrar
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @MedioPago NVARCHAR(40),
    @Renglones XML,
    @TotalEsperado DECIMAL(10,2),
    @VentaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Registra una venta de productos: cabecera, renglones y auditoría en una sola transacción. Recepción y administración.
    -- @Renglones: <r n="1" p="ProductoId" c="Cantidad" precio="Precio que vio el operador"/> por producto.
    -- El total lo calcula el servidor con los precios vigentes. Si un precio cambió o un producto ya no se vende desde que se
    -- mostró, se rechaza (50152) sin cobrar nada. La hora la pone el servidor.
    -- Reintentar con la misma referencia devuelve la venta original (YA_REGISTRADA); con otro contenido se rechaza (50153).
    -- La referencia tiene que haberse emitido antes con dbo.usp_Venta_EmitirReferencia (50158), hace menos de 12 horas,
    -- y no estar anulada (50156).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VentaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @Medio NVARCHAR(40) = LTRIM(RTRIM(@MedioPago));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Existente BIGINT, @ExistenteOperador BIGINT, @ExistenteMedio NVARCHAR(40);
    DECLARE @EmitidoMedio NVARCHAR(40), @Emitidos XML, @EmitidaUtc DATETIME2(3);
    DECLARE @Total DECIMAL(18,2), @NombreOperador NVARCHAR(120), @Zona NVARCHAR(128), @Folio NVARCHAR(32);
    DECLARE @AhoraUtc DATETIME2(3), @AhoraLocal DATETIME;
    DECLARE @Pedido TABLE (Renglon INT NOT NULL PRIMARY KEY, ProductoId BIGINT NULL, Cantidad INT NULL, PrecioVisto DECIMAL(10,2) NULL);
    DECLARE @Vigente TABLE (ProductoId BIGINT NOT NULL PRIMARY KEY, Nombre NVARCHAR(100) NOT NULL, Categoria NVARCHAR(60) NOT NULL,
                            Precio DECIMAL(10,2) NOT NULL, Disponible BIT NOT NULL);
    DECLARE @Insertada TABLE (id BIGINT NOT NULL);

    IF @Ref IS NULL OR LEN(@Ref) = 0
        THROW 50150, N''La referencia de operación es obligatoria.'', 1;

    IF @Medio IS NULL OR LEN(@Medio) = 0
        THROW 50150, N''Elige el medio de pago.'', 1;

    INSERT INTO @Pedido (Renglon, ProductoId, Cantidad, PrecioVisto)
    SELECT r.value(''@n'', ''INT''), r.value(''@p'', ''BIGINT''), r.value(''@c'', ''INT''), r.value(''@precio'', ''DECIMAL(10,2)'')
    FROM @Renglones.nodes(''/r'') AS x(r);

    IF (SELECT COUNT(*) FROM @Pedido) NOT BETWEEN 1 AND 50
        THROW 50150, N''La venta debe tener entre 1 y 50 productos distintos.'', 1;

    IF EXISTS (SELECT 1 FROM @Pedido WHERE ProductoId IS NULL OR ProductoId <= 0 OR Cantidad IS NULL OR Cantidad NOT BETWEEN 1 AND 999)
        THROW 50150, N''Cada producto de la venta debe tener una cantidad de 1 a 999.'', 1;

    IF (SELECT COUNT(DISTINCT ProductoId) FROM @Pedido) <> (SELECT COUNT(*) FROM @Pedido)
        THROW 50150, N''Un producto aparece dos veces en la venta: junta sus cantidades en un solo renglón.'', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Primero la sesión (Operadores -> SesionesOperador), antes de leer o bloquear nada de la venta.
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
            THROW 50157, N''El rol del operador no permite vender productos.'', 1;

        -- Reintento de la misma venta: se devuelve la original sin cobrar otra vez.
        -- FORCESEEK: siempre el bloqueo del índice de la referencia, el mismo que toma dbo.usp_Venta_AnularReferencia. Si el
        -- plan recorriera la tabla, los bloqueos podrían no coincidir.
        SELECT @Existente = id, @ExistenteOperador = OperadorId, @ExistenteMedio = MedioPago
        FROM dbo.Ventas WITH (FORCESEEK (UX_Ventas_ReferenciaOperacion (ReferenciaOperacion)), UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @Existente IS NOT NULL
        BEGIN
            IF @ExistenteOperador <> @OperadorId
                OR @ExistenteMedio COLLATE Latin1_General_100_BIN2 <> @Medio
                OR EXISTS (SELECT ProductoId, Cantidad FROM @Pedido
                           EXCEPT SELECT ProductoId, Cantidad FROM dbo.VentasDetalle WHERE VentaId = @Existente)
                OR EXISTS (SELECT ProductoId, Cantidad FROM dbo.VentasDetalle WHERE VentaId = @Existente
                           EXCEPT SELECT ProductoId, Cantidad FROM @Pedido)
                THROW 50153, N''La referencia de operación ya se usó en otra venta con distinto contenido. No se cobró nada.'', 1;

            SET @VentaId = @Existente;
            SET @Estado = N''YA_REGISTRADA'';
            COMMIT TRANSACTION;
            RETURN;
        END;

        -- El operador abandonó este intento sin saber su resultado: ya no puede registrarse.
        IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
            THROW 50156, N''Este intento de venta se anuló y ya no puede registrarse. Revisa la venta y vuelve a cobrar.'', 1;

        -- Sin emisión, un cierre inesperado no dejaría rastro de este intento en el servidor: no se cobra.
        SELECT @EmitidoMedio = MedioPago, @Emitidos = Renglones, @EmitidaUtc = EmitidaUtc
        FROM dbo.VentasReferenciasEmitidas
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoMedio IS NULL
            THROW 50158, N''La aplicación de este puesto es de una versión anterior a la base de datos y no puede vender productos sin riesgo de cobrarlos dos veces. Actualízala.'', 1;

        IF @EmitidoMedio COLLATE Latin1_General_100_BIN2 <> @Medio
            OR EXISTS (SELECT ProductoId, Cantidad FROM @Pedido
                       EXCEPT SELECT r.value(''@p'', ''BIGINT''), r.value(''@c'', ''INT'') FROM @Emitidos.nodes(''/r'') AS x(r))
            OR EXISTS (SELECT r.value(''@p'', ''BIGINT''), r.value(''@c'', ''INT'') FROM @Emitidos.nodes(''/r'') AS x(r)
                       EXCEPT SELECT ProductoId, Cantidad FROM @Pedido)
            THROW 50153, N''La referencia de operación se emitió para otra venta con distinto contenido. No se cobró nada.'', 1;

        -- Precios y disponibilidad vigentes. El bloqueo hace esperar a quien edite estos productos hasta el COMMIT.
        INSERT INTO @Vigente (ProductoId, Nombre, Categoria, Precio, Disponible)
        SELECT p.id, p.Nombre, c.Nombre, p.Precio, CASE WHEN p.Activo = 1 AND c.Activa = 1 THEN 1 ELSE 0 END
        FROM dbo.Productos AS p WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN dbo.CategoriasProducto AS c ON c.id = p.CategoriaId
        WHERE p.id IN (SELECT ProductoId FROM @Pedido);

        SELECT @Total = SUM(CAST(v.Precio AS DECIMAL(18,2)) * pe.Cantidad)
        FROM @Pedido AS pe
        INNER JOIN @Vigente AS v ON v.ProductoId = pe.ProductoId;

        IF EXISTS (SELECT 1 FROM @Pedido AS pe LEFT JOIN @Vigente AS v ON v.ProductoId = pe.ProductoId
                   WHERE v.ProductoId IS NULL OR v.Disponible = 0 OR pe.PrecioVisto IS NULL OR pe.PrecioVisto <> v.Precio)
            OR @TotalEsperado IS NULL OR @Total IS NULL OR @TotalEsperado <> @Total
            THROW 50152, N''El catálogo cambió desde que se mostró la venta: un precio es distinto o un producto ya no está a la venta. Revisa el total y confirma de nuevo. No se cobró nada.'', 1;

        IF @Total > 99999999.99
            THROW 50150, N''El total de la venta es demasiado alto.'', 1;

        SELECT @NombreOperador = nombreCompleto FROM dbo.Operadores WHERE id = @OperadorId;

        -- Hora local del gimnasio: con la zona configurada en el servidor (ZonaHorariaGimnasio) o, sin ella, la del servidor SQL.
        SET @AhoraUtc = SYSUTCDATETIME();
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        -- A las 12 horas la aplicación deja de mostrar el intento como sin resolver: desde entonces tampoco puede registrarse. Se
        -- comprueba aquí, después de esperar los bloqueos.
        IF @EmitidaUtc <= DATEADD(HOUR, -12, SYSUTCDATETIME())
            THROW 50156, N''Este intento de venta se empezó hace más de 12 horas y ya no puede registrarse. Revisa la venta y vuelve a cobrar.'', 1;

        INSERT INTO dbo.Ventas
            (FechaHora, RegistradoUtc, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion)
        OUTPUT INSERTED.id INTO @Insertada (id)
        VALUES
            (@AhoraLocal, @AhoraUtc, @Total, @Medio, @OperadorId, @Usuario, ISNULL(NULLIF(LTRIM(RTRIM(@NombreOperador)), N''''), @Usuario), @Ref);

        SELECT @VentaId = id FROM @Insertada;

        INSERT INTO dbo.VentasDetalle (VentaId, Renglon, ProductoId, NombreHistorico, CategoriaHistorica, PrecioUnitario, Cantidad, Importe)
        SELECT @VentaId, ROW_NUMBER() OVER (ORDER BY pe.Renglon), pe.ProductoId, v.Nombre, v.Categoria, v.Precio, pe.Cantidad, v.Precio * pe.Cantidad
        FROM @Pedido AS pe
        INNER JOIN @Vigente AS v ON v.ProductoId = pe.ProductoId;

        SELECT @Folio = Folio FROM dbo.Ventas WHERE id = @VentaId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''VENTA'', N''VENTA_REGISTRAR'', N''Venta'', @VentaId, NULL,
             LEFT(N''Folio='' + @Folio + N''; Total='' + CONVERT(NVARCHAR(20), CAST(@Total AS DECIMAL(10,2))) + N'' MXN; Medio='' + @Medio +
                  N''; Productos='' + CAST((SELECT COUNT(*) FROM @Pedido) AS NVARCHAR(10)) + N''; Ref='' + @Ref, 500),
             N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N''REGISTRADA'';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VentaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupados los datos de la venta y el servidor dejó de esperar. Verifica su estado antes de cobrar otra.'', 1;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Venta_AnularReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @PuestoId UNIQUEIDENTIFIER = NULL,
    @VentaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Anula un intento de venta cuyo resultado se desconoce, antes de abandonarlo. Recepción y administración.
    -- Con el mismo bloqueo por referencia que dbo.usp_Venta_Registrar: o la venta ya está registrada (YA_REGISTRADA, con su
    -- @VentaId, y no se anula nada) o la referencia queda anulada y un intento que siga en curso se rechazará (50156).
    -- La emitida por otro puesto (@PuestoId) hace menos de 5 minutos no se anula (50161): puede estar cobrándola ahora.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @VentaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @AnulacionId BIGINT, @AhoraUtc DATETIME2(3);

    IF @Ref IS NULL OR LEN(@Ref) = 0
        THROW 50150, N''La referencia de operación es obligatoria.'', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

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
            THROW 50157, N''El rol del operador no permite vender productos.'', 1;

        SELECT @VentaId = id
        FROM dbo.Ventas WITH (FORCESEEK (UX_Ventas_ReferenciaOperacion (ReferenciaOperacion)), UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @VentaId IS NOT NULL
        BEGIN
            SET @Estado = N''YA_REGISTRADA'';
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref)
        BEGIN
            SET @Estado = N''YA_ANULADA'';
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF EXISTS (SELECT 1 FROM dbo.VentasReferenciasEmitidas
                   WHERE ReferenciaOperacion = @Ref AND EmitidaUtc > DATEADD(MINUTE, -5, SYSUTCDATETIME())
                     AND (@PuestoId IS NULL OR PuestoId <> @PuestoId))
            THROW 50161, N''Otro puesto empezó esta venta hace menos de 5 minutos y puede estar cobrándola. No se anuló: espera e inténtalo de nuevo.'', 1;

        SET @AhoraUtc = SYSUTCDATETIME();
        INSERT INTO dbo.VentasReferenciasAnuladas (ReferenciaOperacion, AnuladaUtc, OperadorId, OperadorUsuario)
        VALUES (@Ref, @AhoraUtc, @OperadorId, @Usuario);
        SET @AnulacionId = CAST(SCOPE_IDENTITY() AS BIGINT);

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''VENTA'', N''VENTA_ANULAR_REFERENCIA'', N''ReferenciaVenta'', @AnulacionId, NULL,
             LEFT(N''Ref='' + @Ref, 500), N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N''ANULADA'';
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @VentaId = NULL;
        SET @Estado = NULL;
        IF ERROR_NUMBER() = 1222
            THROW 50160, N''Otra operación tiene ocupado este intento de venta y el servidor dejó de esperar. No se anuló: vuelve a intentarlo.'', 1;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Venta_Cancelar
    @TokenSesion VARBINARY(32),
    @VentaId BIGINT,
    @Motivo NVARCHAR(250) = NULL,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Cancela una venta completa. La venta se conserva; el motivo es opcional. Solo administración.
    -- Cancelar dos veces la misma venta no hace nada más (YA_CANCELADA).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- Muy por debajo de los 30 s que espera la aplicación: un intento cuya conexión se cortó no queda esperando sin límite.
    -- Vale para cada bloqueo de este procedimiento, incluidos los de la validación de la sesión.
    SET LOCK_TIMEOUT 10000;

    SET @Estado = NULL;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Folio NVARCHAR(32), @Total DECIMAL(10,2), @NombreOperador NVARCHAR(120), @Zona NVARCHAR(128);
    DECLARE @AhoraUtc DATETIME2(3), @AhoraLocal DATETIME;
    DECLARE @MotivoLimpio NVARCHAR(250) = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' ''))), N'''');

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

        SELECT @Folio = Folio, @Total = Total
        FROM dbo.Ventas WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @VentaId;

        IF @Folio IS NULL
            THROW 50151, N''La venta no existe.'', 1;

        IF EXISTS (SELECT 1 FROM dbo.VentasCanceladas WITH (UPDLOCK, HOLDLOCK) WHERE VentaId = @VentaId)
        BEGIN
            SET @Estado = N''YA_CANCELADA'';
            COMMIT TRANSACTION;
            RETURN;
        END;

        SELECT @NombreOperador = nombreCompleto FROM dbo.Operadores WHERE id = @OperadorId;

        SET @AhoraUtc = SYSUTCDATETIME();
        SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'';
        IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
            SET @AhoraLocal = CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(@AhoraUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
        ELSE
            SET @AhoraLocal = CONVERT(DATETIME, SYSDATETIME());

        INSERT INTO dbo.VentasCanceladas (VentaId, Motivo, FechaHora, RegistradoUtc, OperadorId, OperadorUsuario, OperadorNombreHistorico)
        VALUES (@VentaId, @MotivoLimpio, @AhoraLocal, @AhoraUtc, @OperadorId, @Usuario, ISNULL(NULLIF(LTRIM(RTRIM(@NombreOperador)), N''''), @Usuario));

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraUtc AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''VENTA'', N''VENTA_CANCELAR'', N''Venta'', @VentaId, @MotivoLimpio,
             LEFT(N''Folio='' + @Folio + N''; Total='' + CONVERT(NVARCHAR(20), @Total) + N'' MXN'', 500), N''EXITOSO'',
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
        THROW;
    END CATCH;
END';

    -- Permisos del rol de mínimos privilegios, si ya fue configurado: lectura directa y escritura solo por procedimiento.
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.VentasReferenciasEmitidas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasReferenciasEmitidas TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_EmitirReferencia TO [rl_GymAppRuntime];
        ';
    END;

    -- Verificación final
    IF OBJECT_ID(N'dbo.VentasReferenciasEmitidas', N'U') IS NULL OR OBJECT_ID(N'dbo.FK_Ventas_ReferenciaEmitida', N'F') IS NULL
        OR NOT EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Venta_EmitirReferencia', N'P') AND name = N'@PuestoId')
    BEGIN
        THROW 50150, N'ERROR: La migración 017 no dejó completas las referencias de venta. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 017 aplicada correctamente en [' + @DbName + N'] (referencias de venta emitidas en el servidor).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
