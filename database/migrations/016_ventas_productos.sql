/*
================================================================================
 Gym System - Migración 016: Ventas de productos
 Archivo: database/migrations/016_ventas_productos.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 015):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/016_ventas_productos.sql

 PROPÓSITO:
 - Ventas de productos del gimnasio, aparte de las membresías y las visitas: dbo.CategoriasProducto, dbo.Productos,
   dbo.Ventas (folio VTA-000001), dbo.VentasDetalle y dbo.VentasCanceladas.
 - Catálogo (solo administración): dbo.usp_CategoriaProducto_Guardar, dbo.usp_CategoriaProducto_CambiarEstado,
   dbo.usp_Producto_Guardar y dbo.usp_Producto_CambiarEstado. Las categorías y los productos se retiran, no se borran; una
   categoría con productos activos no se puede retirar.
 - dbo.usp_Venta_Registrar (recepción y administración): el servidor calcula el total con los precios vigentes y rechaza
   (50152) si un precio cambió o un producto se retiró desde que se mostró. Cada renglón guarda nombre, categoría y precio del
   momento. Reintentar con la misma referencia devuelve la venta original; con otro contenido se rechaza (50153).
 - dbo.usp_Venta_AnularReferencia (recepción y administración): anula un intento de venta de resultado desconocido antes de
   abandonarlo. Comparte el bloqueo de la referencia con el registro: una referencia anulada no se registra después (50156), y si
   la venta ya estaba registrada no se anula nada y se devuelve.
 - dbo.usp_Venta_Cancelar (solo administración): cancela la venta completa, con motivo opcional. La venta se conserva.
 - dbo.vw_Ingresos: única fuente de los ingresos de Inicio y Pagos. Una cancelación resta el día en que se hace.
 - Todos los procedimientos exigen el token de la sesión y la validan con dbo.usp_SesionOperador_ValidarEnTransaccion. El rol
   de la aplicación solo lee estas tablas (DENY INSERT, UPDATE, DELETE): ventas y cancelaciones solo se añaden.
 - No inventa categorías ni productos: se capturan desde la pantalla Ventas.
 - Idempotente y atómica: reejecutarla conserva el catálogo y las ventas. No modifica pagos, visitas ni socios.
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
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene las sesiones de operador. Aplica antes las migraciones 001 a 015.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dbo.CategoriasProducto', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.CategoriasProducto
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_CategoriasProducto PRIMARY KEY,

    Nombre NVARCHAR(60) NOT NULL,

    Activa BIT NOT NULL
        CONSTRAINT DF_CategoriasProducto_Activa DEFAULT (1),

    CreadaUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_CategoriasProducto_CreadaUtc DEFAULT (SYSUTCDATETIME()),

    CONSTRAINT CK_CategoriasProducto_Nombre
        CHECK (LEN(LTRIM(RTRIM(Nombre))) >= 2)
);';

    -- Dos categorías activas no pueden llamarse igual; una retirada no impide reutilizar su nombre.
    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.CategoriasProducto') AND name = N'UX_CategoriasProducto_Nombre_Activa')
        EXEC sp_executesql N'CREATE UNIQUE NONCLUSTERED INDEX UX_CategoriasProducto_Nombre_Activa ON dbo.CategoriasProducto (Nombre) WHERE Activa = 1;';

    IF OBJECT_ID(N'dbo.Productos', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.Productos
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_Productos PRIMARY KEY,

    CategoriaId BIGINT NOT NULL
        CONSTRAINT FK_Productos_Categoria REFERENCES dbo.CategoriasProducto (id),

    Nombre NVARCHAR(100) NOT NULL,

    Precio DECIMAL(10,2) NOT NULL,

    Activo BIT NOT NULL
        CONSTRAINT DF_Productos_Activo DEFAULT (1),

    CreadoUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_Productos_CreadoUtc DEFAULT (SYSUTCDATETIME()),

    ActualizadoUtc DATETIME2(0) NULL,

    CONSTRAINT CK_Productos_Nombre
        CHECK (LEN(LTRIM(RTRIM(Nombre))) >= 2),

    CONSTRAINT CK_Productos_Precio_NoNegativo
        CHECK (Precio >= 0)
);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Productos') AND name = N'UX_Productos_Nombre_Activo')
        EXEC sp_executesql N'CREATE UNIQUE NONCLUSTERED INDEX UX_Productos_Nombre_Activo ON dbo.Productos (Nombre) WHERE Activo = 1;';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Productos') AND name = N'IX_Productos_CategoriaId')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_Productos_CategoriaId ON dbo.Productos (CategoriaId, Activo);';

    IF OBJECT_ID(N'dbo.Ventas', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.Ventas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_Ventas PRIMARY KEY,

    Folio AS (
        CONVERT(
            NVARCHAR(32),
            N''VTA-'' + CASE
                WHEN id < 1000000 THEN RIGHT(N''000000'' + CAST(id AS NVARCHAR(20)), 6)
                ELSE CAST(id AS NVARCHAR(20))
            END
        )
    ) PERSISTED,

    -- Hora local del gimnasio puesta por el servidor; con ella cuentan Inicio y Pagos.
    FechaHora DATETIME NOT NULL,

    RegistradoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Ventas_RegistradoUtc DEFAULT (SYSUTCDATETIME()),

    Total DECIMAL(10,2) NOT NULL,

    MedioPago NVARCHAR(40) NOT NULL,

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_Ventas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    OperadorNombreHistorico NVARCHAR(120) NOT NULL,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    CONSTRAINT CK_Ventas_Total_NoNegativo
        CHECK (Total >= 0),

    CONSTRAINT CK_Ventas_MedioPago_NoVacio
        CHECK (LEN(LTRIM(RTRIM(MedioPago))) > 0),

    CONSTRAINT CK_Ventas_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Ventas') AND name = N'UX_Ventas_ReferenciaOperacion')
        EXEC sp_executesql N'CREATE UNIQUE NONCLUSTERED INDEX UX_Ventas_ReferenciaOperacion ON dbo.Ventas (ReferenciaOperacion);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Ventas') AND name = N'UX_Ventas_Folio')
        EXEC sp_executesql N'CREATE UNIQUE NONCLUSTERED INDEX UX_Ventas_Folio ON dbo.Ventas (Folio);';

    -- Totales por periodo de Inicio y Pagos
    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Ventas') AND name = N'IX_Ventas_FechaHora')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_Ventas_FechaHora ON dbo.Ventas (FechaHora) INCLUDE (Total);';

    -- Cada renglón guarda el nombre, la categoría y el precio del momento: editar el catálogo no cambia ventas anteriores.
    IF OBJECT_ID(N'dbo.VentasDetalle', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.VentasDetalle
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasDetalle PRIMARY KEY,

    VentaId BIGINT NOT NULL
        CONSTRAINT FK_VentasDetalle_Venta REFERENCES dbo.Ventas (id),

    Renglon INT NOT NULL,

    ProductoId BIGINT NOT NULL
        CONSTRAINT FK_VentasDetalle_Producto REFERENCES dbo.Productos (id),

    NombreHistorico NVARCHAR(100) NOT NULL,

    CategoriaHistorica NVARCHAR(60) NOT NULL,

    PrecioUnitario DECIMAL(10,2) NOT NULL,

    Cantidad INT NOT NULL,

    Importe DECIMAL(10,2) NOT NULL,

    CONSTRAINT UQ_VentasDetalle_Renglon UNIQUE (VentaId, Renglon),

    CONSTRAINT UQ_VentasDetalle_Producto UNIQUE (VentaId, ProductoId),

    CONSTRAINT CK_VentasDetalle_Cantidad
        CHECK (Cantidad BETWEEN 1 AND 999),

    CONSTRAINT CK_VentasDetalle_Precio_NoNegativo
        CHECK (PrecioUnitario >= 0),

    CONSTRAINT CK_VentasDetalle_Importe
        CHECK (Importe = PrecioUnitario * Cantidad)
);';

    -- Cancelación completa de una venta. La venta se conserva; Inicio y Pagos restan su total el día de la cancelación.
    IF OBJECT_ID(N'dbo.VentasCanceladas', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.VentasCanceladas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasCanceladas PRIMARY KEY,

    VentaId BIGINT NOT NULL
        CONSTRAINT FK_VentasCanceladas_Venta REFERENCES dbo.Ventas (id),

    Motivo NVARCHAR(250) NULL,

    FechaHora DATETIME NOT NULL,

    RegistradoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VentasCanceladas_RegistradoUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VentasCanceladas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    OperadorNombreHistorico NVARCHAR(120) NOT NULL,

    CONSTRAINT UQ_VentasCanceladas_Venta UNIQUE (VentaId)
);';

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.VentasCanceladas') AND name = N'IX_VentasCanceladas_FechaHora')
        EXEC sp_executesql N'CREATE NONCLUSTERED INDEX IX_VentasCanceladas_FechaHora ON dbo.VentasCanceladas (FechaHora) INCLUDE (VentaId);';

    -- Intentos de venta abandonados sin saber si llegaron a registrarse: su referencia ya no puede registrar ninguna venta.
    IF OBJECT_ID(N'dbo.VentasReferenciasAnuladas', N'U') IS NULL
        EXEC sp_executesql N'CREATE TABLE dbo.VentasReferenciasAnuladas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_VentasReferenciasAnuladas PRIMARY KEY,

    ReferenciaOperacion NVARCHAR(64) NOT NULL,

    AnuladaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_VentasReferenciasAnuladas_AnuladaUtc DEFAULT (SYSUTCDATETIME()),

    OperadorId BIGINT NOT NULL
        CONSTRAINT FK_VentasReferenciasAnuladas_Operador REFERENCES dbo.Operadores (id),

    OperadorUsuario NVARCHAR(50) NOT NULL,

    CONSTRAINT UQ_VentasReferenciasAnuladas_Referencia UNIQUE (ReferenciaOperacion),

    CONSTRAINT CK_VentasReferenciasAnuladas_Referencia_NoVacia
        CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0)
);';

    EXEC sp_executesql N'CREATE OR ALTER VIEW dbo.vw_Ingresos
AS
    -- Única fuente de los ingresos de Inicio y Pagos: membresías, visitas, productos y, en negativo, las ventas canceladas
    -- el día en que se cancelan (no cambia lo ya reportado de días anteriores).
    SELECT N''MEMBRESIA'' AS Origen, p.id AS OrigenId, p.Fecha AS Fecha, p.Monto AS Importe
    FROM dbo.Pagos AS p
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

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_CategoriaProducto_Guardar
    @TokenSesion VARBINARY(32),
    @Id BIGINT = NULL,
    @Nombre NVARCHAR(60),
    @IdResultado BIGINT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Alta (@Id NULL) o cambio de nombre de una categoría de productos. Solo administración.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Limpio NVARCHAR(60) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Nombre, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' '')));
    DECLARE @Anterior NVARCHAR(60), @Activa BIT, @Detalle NVARCHAR(500);
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();
    SET @IdResultado = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede cambiar el catálogo de productos.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF LEN(@Limpio) < 2
            THROW 50150, N''El nombre de la categoría debe tener al menos 2 caracteres.'', 1;

        IF @Id IS NOT NULL
        BEGIN
            SELECT @Anterior = Nombre, @Activa = Activa
            FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
            WHERE id = @Id;

            IF @Anterior IS NULL
                THROW 50151, N''La categoría ya no existe.'', 1;
        END;

        IF EXISTS (SELECT 1 FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
                   WHERE Activa = 1 AND Nombre = @Limpio AND (@Id IS NULL OR id <> @Id))
            THROW 50155, N''Ya hay una categoría activa con ese nombre.'', 1;

        IF @Id IS NULL
        BEGIN
            INSERT INTO dbo.CategoriasProducto (Nombre) VALUES (@Limpio);
            SET @IdResultado = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @Detalle = N''Nombre='' + @Limpio;
        END
        ELSE
        BEGIN
            SET @IdResultado = @Id;
            IF @Anterior COLLATE Latin1_General_100_BIN2 = @Limpio
            BEGIN
                COMMIT TRANSACTION;
                RETURN;
            END;

            UPDATE dbo.CategoriasProducto SET Nombre = @Limpio WHERE id = @Id;
            SET @Detalle = N''Nombre: '' + @Anterior + N'' -> '' + @Limpio;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N''VENTA'', CASE WHEN @Id IS NULL THEN N''CATEGORIA_CREAR'' ELSE N''CATEGORIA_EDITAR'' END,
             N''CategoriaProducto'', @IdResultado, NULL, LEFT(@Detalle, 500), N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @IdResultado = NULL;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_CategoriaProducto_CambiarEstado
    @TokenSesion VARBINARY(32),
    @Id BIGINT,
    @Activa BIT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Retira o reactiva una categoría; nunca se borra. No se retira mientras tenga productos activos. Solo administración.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Nombre NVARCHAR(60), @Actual BIT, @ConProductos INT;
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede cambiar el catálogo de productos.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Activa IS NULL
            THROW 50150, N''Indica si la categoría queda activa o retirada.'', 1;

        SELECT @Nombre = Nombre, @Actual = Activa
        FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Id;

        IF @Nombre IS NULL
            THROW 50151, N''La categoría ya no existe.'', 1;

        IF @Actual = @Activa
        BEGIN
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @Activa = 0
        BEGIN
            SELECT @ConProductos = COUNT(*) FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK) WHERE CategoriaId = @Id AND Activo = 1;
            IF @ConProductos > 0
            BEGIN
                DECLARE @Mensaje NVARCHAR(300) = N''No se puede retirar la categoría: tiene '' + CAST(@ConProductos AS NVARCHAR(10)) +
                    N'' producto(s) activo(s). Retíralos o pásalos a otra categoría antes.'';
                THROW 50154, @Mensaje, 1;
            END;
        END
        ELSE IF EXISTS (SELECT 1 FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK) WHERE Activa = 1 AND Nombre = @Nombre AND id <> @Id)
            THROW 50155, N''Ya hay una categoría activa con ese nombre.'', 1;

        UPDATE dbo.CategoriasProducto SET Activa = @Activa WHERE id = @Id;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N''VENTA'', CASE WHEN @Activa = 1 THEN N''CATEGORIA_REACTIVAR'' ELSE N''CATEGORIA_RETIRAR'' END,
             N''CategoriaProducto'', @Id, NULL, LEFT(N''Nombre='' + @Nombre, 500), N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Producto_Guardar
    @TokenSesion VARBINARY(32),
    @Id BIGINT = NULL,
    @CategoriaId BIGINT,
    @Nombre NVARCHAR(100),
    @Precio DECIMAL(10,2),
    @IdResultado BIGINT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Alta (@Id NULL) o edición de un producto: nombre, categoría y precio. Solo administración.
    -- Las ventas ya registradas conservan el nombre, la categoría y el precio que tenían.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Limpio NVARCHAR(100) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Nombre, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' '')));
    DECLARE @Categoria NVARCHAR(60), @CategoriaActiva BIT;
    DECLARE @NombreAnt NVARCHAR(100), @CategoriaAnt BIGINT, @PrecioAnt DECIMAL(10,2), @Activo BIT, @CategoriaAntNombre NVARCHAR(60);
    DECLARE @Detalle NVARCHAR(500);
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();
    SET @IdResultado = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede cambiar el catálogo de productos.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF LEN(@Limpio) < 2
            THROW 50150, N''El nombre del producto debe tener al menos 2 caracteres.'', 1;

        IF @Precio IS NULL OR @Precio < 0
            THROW 50150, N''El precio del producto no puede ser negativo.'', 1;

        -- Orden de bloqueo: categoría y después producto, el mismo que al retirar una categoría.
        SELECT @Categoria = Nombre, @CategoriaActiva = Activa
        FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @CategoriaId;

        IF @Categoria IS NULL
            THROW 50151, N''La categoría ya no existe.'', 1;

        IF @Id IS NOT NULL
        BEGIN
            SELECT @NombreAnt = p.Nombre, @CategoriaAnt = p.CategoriaId, @PrecioAnt = p.Precio, @Activo = p.Activo, @CategoriaAntNombre = c.Nombre
            FROM dbo.Productos AS p WITH (UPDLOCK, HOLDLOCK)
            INNER JOIN dbo.CategoriasProducto AS c ON c.id = p.CategoriaId
            WHERE p.id = @Id;

            IF @NombreAnt IS NULL
                THROW 50151, N''El producto ya no existe.'', 1;
        END;

        IF @CategoriaActiva = 0 AND (@Id IS NULL OR @Activo = 1)
            THROW 50150, N''La categoría está retirada: elige una categoría activa.'', 1;

        IF (@Id IS NULL OR @Activo = 1)
            AND EXISTS (SELECT 1 FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK) WHERE Activo = 1 AND Nombre = @Limpio AND (@Id IS NULL OR id <> @Id))
            THROW 50155, N''Ya hay un producto activo con ese nombre.'', 1;

        IF @Id IS NULL
        BEGIN
            INSERT INTO dbo.Productos (CategoriaId, Nombre, Precio) VALUES (@CategoriaId, @Limpio, @Precio);
            SET @IdResultado = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @Detalle = N''Nombre='' + @Limpio + N''; Categoria='' + @Categoria + N''; Precio='' + CONVERT(NVARCHAR(20), @Precio);
        END
        ELSE
        BEGIN
            SET @IdResultado = @Id;
            IF @NombreAnt COLLATE Latin1_General_100_BIN2 = @Limpio AND @CategoriaAnt = @CategoriaId AND @PrecioAnt = @Precio
            BEGIN
                COMMIT TRANSACTION;
                RETURN;
            END;

            UPDATE dbo.Productos
            SET Nombre = @Limpio, CategoriaId = @CategoriaId, Precio = @Precio, ActualizadoUtc = @AhoraUtc
            WHERE id = @Id;

            SET @Detalle = N''Producto='' + @Limpio
                + CASE WHEN @PrecioAnt <> @Precio THEN N''; Precio: '' + CONVERT(NVARCHAR(20), @PrecioAnt) + N'' -> '' + CONVERT(NVARCHAR(20), @Precio) ELSE N'''' END
                + CASE WHEN @NombreAnt COLLATE Latin1_General_100_BIN2 <> @Limpio THEN N''; Nombre: '' + @NombreAnt + N'' -> '' + @Limpio ELSE N'''' END
                + CASE WHEN @CategoriaAnt <> @CategoriaId THEN N''; Categoria: '' + @CategoriaAntNombre + N'' -> '' + @Categoria ELSE N'''' END;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N''VENTA'', CASE WHEN @Id IS NULL THEN N''PRODUCTO_CREAR'' ELSE N''PRODUCTO_EDITAR'' END,
             N''Producto'', @IdResultado, NULL, LEFT(@Detalle, 500), N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @IdResultado = NULL;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Producto_CambiarEstado
    @TokenSesion VARBINARY(32),
    @Id BIGINT,
    @Activo BIT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Retira o reactiva un producto; nunca se borra y sigue visible en las ventas anteriores. Solo administración.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @CategoriaId BIGINT, @CategoriaActiva BIT, @Nombre NVARCHAR(100), @Actual BIT;
    DECLARE @AhoraUtc DATETIME2(0) = SYSUTCDATETIME();

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador con sesión vigente puede cambiar el catálogo de productos.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @ClaveHash OUTPUT;

        IF @Activo IS NULL
            THROW 50150, N''Indica si el producto queda activo o retirado.'', 1;

        -- Orden de bloqueo: categoría y después producto.
        SELECT @CategoriaId = CategoriaId FROM dbo.Productos WHERE id = @Id;
        SELECT @CategoriaActiva = Activa FROM dbo.CategoriasProducto WITH (UPDLOCK, HOLDLOCK) WHERE id = @CategoriaId;

        SELECT @Nombre = Nombre, @Actual = Activo, @CategoriaId = CategoriaId
        FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Id;

        IF @Nombre IS NULL
            THROW 50151, N''El producto ya no existe.'', 1;

        IF @Actual = @Activo
        BEGIN
            COMMIT TRANSACTION;
            RETURN;
        END;

        IF @Activo = 1
        BEGIN
            IF ISNULL(@CategoriaActiva, 0) = 0 OR NOT EXISTS (SELECT 1 FROM dbo.CategoriasProducto WHERE id = @CategoriaId AND Activa = 1)
                THROW 50150, N''Su categoría está retirada: reactívala o pasa el producto a otra categoría antes.'', 1;

            IF EXISTS (SELECT 1 FROM dbo.Productos WITH (UPDLOCK, HOLDLOCK) WHERE Activo = 1 AND Nombre = @Nombre AND id <> @Id)
                THROW 50155, N''Ya hay un producto activo con ese nombre.'', 1;
        END;

        UPDATE dbo.Productos SET Activo = @Activo, ActualizadoUtc = @AhoraUtc WHERE id = @Id;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @Usuario, @Rol, N''VENTA'', CASE WHEN @Activo = 1 THEN N''PRODUCTO_REACTIVAR'' ELSE N''PRODUCTO_RETIRAR'' END,
             N''Producto'', @Id, NULL, LEFT(N''Nombre='' + @Nombre, 500), N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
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
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @VentaId = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    DECLARE @Medio NVARCHAR(40) = LTRIM(RTRIM(@MedioPago));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @ClaveHash NVARCHAR(256);
    DECLARE @Existente BIGINT, @ExistenteOperador BIGINT, @ExistenteMedio NVARCHAR(40);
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
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Venta_AnularReferencia
    @TokenSesion VARBINARY(32),
    @ReferenciaOperacion NVARCHAR(64),
    @VentaId BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Anula un intento de venta cuyo resultado se desconoce, antes de abandonarlo. Recepción y administración.
    -- Con el mismo bloqueo por referencia que dbo.usp_Venta_Registrar: o la venta ya está registrada (YA_REGISTRADA, con su
    -- @VentaId, y no se anula nada) o la referencia queda anulada y un intento que siga en curso se rechazará (50156).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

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
        THROW;
    END CATCH;
END';

    -- Permisos del rol de mínimos privilegios, si ya fue configurado: lectura directa y escritura solo por procedimiento.
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.CategoriasProducto TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.CategoriasProducto TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.Productos TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.Productos TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.Ventas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.Ventas TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.VentasDetalle TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasDetalle TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.VentasCanceladas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasCanceladas TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.VentasReferenciasAnuladas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasReferenciasAnuladas TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.vw_Ingresos TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_CategoriaProducto_Guardar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_CategoriaProducto_CambiarEstado TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Producto_Guardar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Producto_CambiarEstado TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_Registrar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_Cancelar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_AnularReferencia TO [rl_GymAppRuntime];
        ';
    END;

    -- Verificación final: tablas, vista y los siete procedimientos con el token de la sesión.
    IF OBJECT_ID(N'dbo.CategoriasProducto', N'U') IS NULL OR OBJECT_ID(N'dbo.Productos', N'U') IS NULL
        OR OBJECT_ID(N'dbo.Ventas', N'U') IS NULL OR OBJECT_ID(N'dbo.VentasDetalle', N'U') IS NULL
        OR OBJECT_ID(N'dbo.VentasCanceladas', N'U') IS NULL OR OBJECT_ID(N'dbo.VentasReferenciasAnuladas', N'U') IS NULL OR OBJECT_ID(N'dbo.vw_Ingresos', N'V') IS NULL
        OR (SELECT COUNT(*) FROM sys.parameters
            WHERE name = N'@TokenSesion'
              AND object_id IN (OBJECT_ID(N'dbo.usp_CategoriaProducto_Guardar', N'P'), OBJECT_ID(N'dbo.usp_CategoriaProducto_CambiarEstado', N'P'),
                                OBJECT_ID(N'dbo.usp_Producto_Guardar', N'P'), OBJECT_ID(N'dbo.usp_Producto_CambiarEstado', N'P'),
                                OBJECT_ID(N'dbo.usp_Venta_Registrar', N'P'), OBJECT_ID(N'dbo.usp_Venta_Cancelar', N'P'),
                                OBJECT_ID(N'dbo.usp_Venta_AnularReferencia', N'P'))) <> 7
    BEGIN
        THROW 50150, N'ERROR: La migración 016 no dejó completas las ventas de productos. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 016 aplicada correctamente en [' + @DbName + N'] (ventas de productos).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
