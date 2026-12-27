/*
================================================================================
 Gym System - Migración 012: Importes no negativos en planes, cobros y visitas (#78)
 Archivo: database/migrations/012_importes_no_negativos.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 010; no depende de la 011 y puede aplicarse antes o después de ella):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/012_importes_no_negativos.sql

 PROPÓSITO:
 - Rechaza en el servidor (error 547) cualquier alta o cambio con importe negativo en dbo.Membresias.precio,
   dbo.Pagos.Monto, dbo.Pagos.PrecioPlanHistorico y dbo.Visitas.precio. El valor 0 se admite: es una cortesía.
 - No modifica ni borra filas. Si una columna ya tiene importes negativos, su restricción se crea WITH NOCHECK: esas
   filas se conservan y se avisa de cuántas son, pero todo importe nuevo se valida. Sin negativos se crea WITH CHECK.
 - Un plan anterior con precio negativo puede retirarse o corregirse; no puede cobrarse.
 - Idempotente y atómica. Reactiva una restricción que se hubiera deshabilitado.
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF COL_LENGTH(N'dbo.Membresias', N'precio') IS NULL
    OR COL_LENGTH(N'dbo.Pagos', N'Monto') IS NULL
    OR COL_LENGTH(N'dbo.Pagos', N'PrecioPlanHistorico') IS NULL
    OR COL_LENGTH(N'dbo.Visitas', N'precio') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las columnas de importe requeridas. Aplica antes las migraciones 001 a 010.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    DECLARE @Reglas TABLE (Orden INT NOT NULL PRIMARY KEY, Tabla SYSNAME NOT NULL, Columna SYSNAME NOT NULL, Restriccion SYSNAME NOT NULL);
    INSERT INTO @Reglas (Orden, Tabla, Columna, Restriccion) VALUES
        (1, N'Membresias', N'precio', N'CK_Membresias_Precio_NoNegativo'),
        (2, N'Pagos', N'Monto', N'CK_Pagos_Monto_NoNegativo'),
        (3, N'Pagos', N'PrecioPlanHistorico', N'CK_Pagos_PrecioPlanHistorico_NoNegativo'),
        (4, N'Visitas', N'precio', N'CK_Visitas_Precio_NoNegativo');

    DECLARE @Orden INT = 1, @Tabla SYSNAME, @Columna SYSNAME, @Restriccion SYSNAME;
    DECLARE @Sql NVARCHAR(MAX), @Negativos BIGINT, @Deshabilitada BIT;

    WHILE @Orden <= 4
    BEGIN
        SELECT @Tabla = Tabla, @Columna = Columna, @Restriccion = Restriccion FROM @Reglas WHERE Orden = @Orden;

        -- Bloqueo de tabla hasta el COMMIT: ningún puesto inserta un negativo entre el recuento y la restricción.
        SET @Sql = N'SELECT @n = COUNT_BIG(*) FROM dbo.' + QUOTENAME(@Tabla) + N' WITH (TABLOCKX, HOLDLOCK) WHERE ' + QUOTENAME(@Columna) + N' < 0;';
        EXEC sp_executesql @Sql, N'@n BIGINT OUTPUT', @n = @Negativos OUTPUT;

        SET @Deshabilitada = NULL;
        SELECT @Deshabilitada = is_disabled
        FROM sys.check_constraints
        WHERE name = @Restriccion AND parent_object_id = OBJECT_ID(N'dbo.' + QUOTENAME(@Tabla));

        SET @Sql = N'ALTER TABLE dbo.' + QUOTENAME(@Tabla) + CASE WHEN @Negativos = 0 THEN N' WITH CHECK' ELSE N' WITH NOCHECK' END;
        IF @Deshabilitada IS NULL
        BEGIN
            SET @Sql += N' ADD CONSTRAINT ' + QUOTENAME(@Restriccion) + N' CHECK (' + QUOTENAME(@Columna) + N' >= 0);';
            EXEC sp_executesql @Sql;
        END
        ELSE IF @Deshabilitada = 1
        BEGIN
            SET @Sql += N' CHECK CONSTRAINT ' + QUOTENAME(@Restriccion) + N';';
            EXEC sp_executesql @Sql;
        END;

        IF @Negativos > 0
            PRINT N'AVISO: dbo.' + @Tabla + N'.' + @Columna + N' conserva ' + CAST(@Negativos AS NVARCHAR(20)) + N' importe(s) negativo(s) anteriores; revísalos. Los nuevos se rechazan.';

        SET @Orden += 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 012 aplicada correctamente en [' + @DbName + N'] (importes no negativos).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
