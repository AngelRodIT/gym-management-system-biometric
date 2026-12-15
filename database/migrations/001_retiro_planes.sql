/*
================================================================================
 Gym System - Migración 001: Retiro de planes sin perder pagos ni vigencias
 Archivo: database/migrations/001_retiro_planes.sql
 Motor: Microsoft SQL Server 2019+ / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/001_retiro_planes.sql

 PROPÓSITO:
 - Agrega columnas de retiro lógico a dbo.Membresias (activa, fechaRetiro)
   con restricción de consistencia CK_Membresias_Activa_FechaRetiro.
 - Reemplaza FK_Pago_Membresia (antes ON DELETE CASCADE) por ON DELETE NO ACTION
   para impedir la pérdida de historial de caja por borrado en cascada.
 - Operación idempotente y completamente transaccional: ante cualquier fallo
   intermedio (incluida violación de integridad o error de DDL), se revierte
   toda la actualización sin aplicar cambios parciales.
================================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Membresias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las tablas requeridas (dbo.Membresias, dbo.Miembros, dbo.Pagos).', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 0. Capturar conteos y totales base dentro de la transacción (HOLDLOCK) para
    --    garantizar consistencia ante actividad concurrente sin alterar el resultado en BD existentes.
    DECLARE @MembresiasAntes BIGINT;
    DECLARE @MiembrosAntes BIGINT;
    DECLARE @PagosAntes BIGINT;
    DECLARE @TotalPagosAntes DECIMAL(18,2);

    SELECT @MembresiasAntes = COUNT_BIG(*) FROM dbo.Membresias WITH (HOLDLOCK);
    SELECT @MiembrosAntes = COUNT_BIG(*) FROM dbo.Miembros WITH (HOLDLOCK);
    SELECT @PagosAntes = COUNT_BIG(*), @TotalPagosAntes = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos WITH (HOLDLOCK);

    -- 1. Agregar columna activa (BIT NOT NULL DEFAULT 1) si no existe
    IF COL_LENGTH(N'dbo.Membresias', N'activa') IS NULL
    BEGIN
        ALTER TABLE dbo.Membresias
        ADD activa BIT NOT NULL
            CONSTRAINT DF_Membresias_Activa
            DEFAULT (1);
    END;

    -- 2. Agregar columna fechaRetiro (DATETIME NULL) si no existe
    IF COL_LENGTH(N'dbo.Membresias', N'fechaRetiro') IS NULL
    BEGIN
        ALTER TABLE dbo.Membresias
        ADD fechaRetiro DATETIME NULL;
    END;

    -- 3. Agregar restricción de consistencia (un plan activo no puede tener fechaRetiro)
    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_Membresias_Activa_FechaRetiro'
          AND parent_object_id = OBJECT_ID(N'dbo.Membresias')
    )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Membresias
            WITH CHECK ADD CONSTRAINT CK_Membresias_Activa_FechaRetiro
            CHECK (activa = 0 OR fechaRetiro IS NULL);
        ';
    END;

    -- 4. Reemplazar FK_Pago_Membresia si tenía acción referencial destructiva (ON DELETE CASCADE)
    DECLARE @DeleteAction TINYINT = NULL;
    SELECT @DeleteAction = fk.delete_referential_action
    FROM sys.foreign_keys AS fk
    WHERE fk.name = N'FK_Pago_Membresia'
      AND fk.parent_object_id = OBJECT_ID(N'dbo.Pagos');

    IF @DeleteAction IS NOT NULL AND @DeleteAction <> 0
    BEGIN
        ALTER TABLE dbo.Pagos
        DROP CONSTRAINT FK_Pago_Membresia;

        ALTER TABLE dbo.Pagos
        WITH CHECK ADD CONSTRAINT FK_Pago_Membresia
        FOREIGN KEY (IdMembresia)
        REFERENCES dbo.Membresias(id)
        ON DELETE NO ACTION;
    END
    ELSE IF @DeleteAction IS NULL
    BEGIN
        ALTER TABLE dbo.Pagos
        WITH CHECK ADD CONSTRAINT FK_Pago_Membresia
        FOREIGN KEY (IdMembresia)
        REFERENCES dbo.Membresias(id)
        ON DELETE NO ACTION;
    END;

    -- 5. Verificar conservación exacta de conteos y totales antes de confirmar
    DECLARE @MembresiasDespues BIGINT;
    DECLARE @MiembrosDespues BIGINT;
    DECLARE @PagosDespues BIGINT;
    DECLARE @TotalPagosDespues DECIMAL(18,2);

    SELECT @MembresiasDespues = COUNT_BIG(*) FROM dbo.Membresias;
    SELECT @MiembrosDespues = COUNT_BIG(*) FROM dbo.Miembros;
    SELECT @PagosDespues = COUNT_BIG(*), @TotalPagosDespues = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;

    IF @MembresiasAntes <> @MembresiasDespues
        OR @MiembrosAntes <> @MiembrosDespues
        OR @PagosAntes <> @PagosDespues
        OR @TotalPagosAntes <> @TotalPagosDespues
    BEGIN
        THROW 50010, N'ERROR: Inconsistencia detectada en conteos o totales tras la migración. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 001 aplicada correctamente en [' + @DbName + N'].';
    PRINT N'     Membresias=' + CAST(@MembresiasDespues AS NVARCHAR(20))
        + N', Miembros=' + CAST(@MiembrosDespues AS NVARCHAR(20))
        + N', Pagos=' + CAST(@PagosDespues AS NVARCHAR(20))
        + N', TotalPagos=' + CAST(@TotalPagosDespues AS NVARCHAR(30));
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
