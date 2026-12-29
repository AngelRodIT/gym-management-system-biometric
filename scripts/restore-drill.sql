/*
================================================================================
 Gym System - Simulación Segura de Restauración Aislada (Restore Drill)
 Archivo: scripts/restore-drill.sql
 Motor: Microsoft SQL Server 2019+ / SQL Server Express
 Objetivo: Validar la restaurabilidad, integridad estructural y métricas de
           recuperación (RTO/RPO) de un respaldo SIN tocar producción.

 REGLAS DE ORO DE SEGURIDAD OPERATIVA:
 - NUNCA restaurar sobre la base activa de producción 'SistemaGimnasio' durante un simulacro.
 - Este script restaura exclusivamente en la base aislada [SistemaGimnasio_Drill].
 - Falla cerrado si la base objetivo ya existe, a menos que se confirme explícitamente
   mediante el parámetro $(ConfirmOverwriteExistingDrillDb)="YES".
 - Mueve los archivos físicos (.mdf / .ldf) dinámicamente para evitar colisiones de disco.
 - No contiene rutas fijas ni hardcodeadas.
 - Ejecutar siempre con sqlcmd -b para que cualquier error devuelva código de salida != 0.

 USO VÍA SQLCMD (Windows PowerShell):
   # Caso 1: Primera ejecución o base drill no existente (con -b exige definir ambas variables):
   $env:BackupFile = "C:\GymRespaldos\<archivo>.bak"
   $env:ConfirmOverwriteExistingDrillDb = "NO"
   sqlcmd -S .\SQLEXPRESS01 -E -b -C -f 65001 -i "scripts/restore-drill.sql"

   # Caso 2: Re-ejecución con confirmación explícita para sobreescribir drill anterior:
   $env:BackupFile = "C:\GymRespaldos\<archivo>.bak"
   $env:ConfirmOverwriteExistingDrillDb = "YES"
   sqlcmd -S .\SQLEXPRESS01 -E -b -C -f 65001 -i "scripts/restore-drill.sql"
   $env:ConfirmOverwriteExistingDrillDb = "NO"  # retira la confirmación para la siguiente ejecución

 NOTAS DE COMPATIBILIDAD (ver Docs/OPERATIONS.md, sección 2.1):
 - Se usan variables de entorno ($env:...) porque en Windows PowerShell 5.1 pasar rutas con
   ':' mediante -v produce "Invalid argument".
 - -C (TrustServerCertificate) es necesario en instancias locales con ODBC Driver 18 y
   certificado autofirmado; no lo use en conexiones por red. Omítalo si un sqlcmd antiguo
   no reconoce -C.
 - -f 65001 aplica a sqlcmd (ODBC) para fijar la lectura en UTF-8; sqlcmd (Go) no
   admite -f (omítalo en esa variante).
================================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

-- 1. Guardrail absoluto: Definición de la base objetivo y prohibición estricta de producción
DECLARE @TargetDatabase NVARCHAR(128) = N'SistemaGimnasio_Drill';

IF LOWER(@TargetDatabase) = N'sistemagimnasio' OR LOWER(@TargetDatabase) = N'[sistemagimnasio]'
BEGIN
    RAISERROR(N'VIOLACIÓN CRÍTICA DE SEGURIDAD: Este script de simulacro NUNCA puede ejecutarse sobre la base de datos de producción [SistemaGimnasio]. Operación cancelada.', 16, 1);
    RETURN;
END;

-- 2. Validar parámetro obligatorio del archivo de respaldo (falla cerrado)
--    La comparación usa concatenación para evitar que sqlcmd sustituya el marcador centinela al evaluar.
DECLARE @BackupFilePath NVARCHAR(4000) = LTRIM(RTRIM(N'$(BackupFile)'));

IF @BackupFilePath IS NULL OR @BackupFilePath = N'' OR @BackupFilePath = (N'$' + N'(BackupFile)')
BEGIN
    PRINT N'ERROR: Debe especificar la ruta absoluta del archivo de respaldo a evaluar.';
    PRINT N'Ejemplo de invocación:';
    PRINT N'  sqlcmd -S .\SQLEXPRESS01 -E -b -v BackupFile="<Ruta_Al_Archivo_Respaldo.bak>" -v ConfirmOverwriteExistingDrillDb="NO" -i scripts/restore-drill.sql';
    RAISERROR(N'Falta el parámetro requerido BackupFile (-v BackupFile="..."). Abortando simulacro.', 16, 1);
    RETURN;
END;

-- 3. Validar existencia de base de datos previa y requerir confirmación explícita
DECLARE @ConfirmOverwrite NVARCHAR(50) = LTRIM(RTRIM(N'$(ConfirmOverwriteExistingDrillDb)'));
DECLARE @DrillDbExisted BIT = 0;

IF DB_ID(@TargetDatabase) IS NOT NULL
BEGIN
    SET @DrillDbExisted = 1;
    IF @ConfirmOverwrite <> N'YES' AND @ConfirmOverwrite <> N'CONFIRMAR_SOBREESCRITURA'
    BEGIN
        PRINT N'========================================================================';
        PRINT N'ERROR DE SEGURIDAD OPERATIVA: La base de datos objetivo [' + @TargetDatabase + N'] ya existe en la instancia.';
        PRINT N'El simulacro FALLA CERRADO para prevenir la eliminación accidental de bases de datos existentes.';
        PRINT N'Para autorizar la recreación de la base de simulacro previa, debe proporcionar la variable explícita:';
        PRINT N'  -v ConfirmOverwriteExistingDrillDb="YES"';
        PRINT N'========================================================================';
        RAISERROR(N'Fallo cerrado: La base de datos de prueba ya existe y no se proporcionó confirmación explícita ConfirmOverwriteExistingDrillDb=YES.', 16, 1);
        RETURN;
    END;
END;

DECLARE @DrillStartUtc   DATETIME2(3) = SYSUTCDATETIME();
DECLARE @VerifyEndUtc    DATETIME2(3);
DECLARE @RestoreEndUtc   DATETIME2(3);
DECLARE @CheckDbEndUtc   DATETIME2(3);
DECLARE @DrillEndUtc     DATETIME2(3);

PRINT N'========================================================================';
PRINT N'Iniciando Simulacro de Restauración Aislado (Restore Drill)';
PRINT N'Instancia destino:         ' + CAST(@@SERVERNAME AS NVARCHAR(256));
PRINT N'Archivo evaluado:          ' + @BackupFilePath;
PRINT N'Base de destino de prueba: [' + @TargetDatabase + N']';
PRINT N'Inicio (UTC):              ' + CONVERT(NVARCHAR(30), @DrillStartUtc, 126) + N'Z';
PRINT N'========================================================================';

BEGIN TRY
    -- 4. Fase 1: Verificación de cabeceras y suma de comprobación del medio (antes de alterar cualquier DB drill previa)
    PRINT N'Paso 1: Verificando integridad del medio de respaldo (RESTORE VERIFYONLY)...';
    RESTORE VERIFYONLY
    FROM DISK = @BackupFilePath
    WITH CHECKSUM;

    SET @VerifyEndUtc = SYSUTCDATETIME();
    PRINT N'-> Cabecera y checksums del archivo de respaldo: VÁLIDOS (' + CAST(DATEDIFF(MILLISECOND, @DrillStartUtc, @VerifyEndUtc) AS NVARCHAR(20)) + N' ms).';

    -- Limpiar base de simulacro previa únicamente después de confirmar que el .bak es legible y con confirmación explícita
    IF @DrillDbExisted = 1
    BEGIN
        PRINT N'Paso previo: Confirmación explícita recibida. Limpiando base de simulacro previa [' + @TargetDatabase + N']...';
        ALTER DATABASE [SistemaGimnasio_Drill] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
        DROP DATABASE [SistemaGimnasio_Drill];
    END;

    -- 5. Fase 2: Inspeccionar y capturar nombres lógicos reales del respaldo (RESTORE FILELISTONLY)
    PRINT N'Paso 2: Inspeccionando estructura interna del respaldo (RESTORE FILELISTONLY)...';

    IF OBJECT_ID('tempdb..#BackupFiles') IS NOT NULL
        DROP TABLE #BackupFiles;

    CREATE TABLE #BackupFiles (
        LogicalName          NVARCHAR(128),
        PhysicalName         NVARCHAR(260),
        Type                 CHAR(1),
        FileGroupName        NVARCHAR(128),
        Size                 NUMERIC(20,0),
        MaxSize              NUMERIC(20,0),
        FileId               BIGINT,
        CreateLSN            NUMERIC(25,0),
        DropLSN              NUMERIC(25,0),
        UniqueId             UNIQUEIDENTIFIER,
        ReadOnlyLSN          NUMERIC(25,0),
        ReadWriteLSN         NUMERIC(25,0),
        BackupSizeInBytes    BIGINT,
        SourceBlockSize      INT,
        FileGroupId          INT,
        LogGroupGUID         UNIQUEIDENTIFIER,
        DifferentialBaseLSN  NUMERIC(25,0),
        DifferentialBaseGUID UNIQUEIDENTIFIER,
        IsReadOnly           BIT,
        IsPresent            BIT,
        TDEThumbprint        VARBINARY(32),
        SnapshotURL          NVARCHAR(360)
    );

    DECLARE @SqlFileListCmd NVARCHAR(MAX) = N'RESTORE FILELISTONLY FROM DISK = N''' + REPLACE(@BackupFilePath, N'''', N'''''''') + N''';';
    INSERT INTO #BackupFiles
    EXEC (@SqlFileListCmd);

    IF NOT EXISTS (SELECT 1 FROM #BackupFiles)
    BEGIN
        RAISERROR(N'ERROR CRÍTICO: No se pudieron extraer archivos lógicos del respaldo. Operación cancelada.', 16, 1);
    END;

    -- 6. Fase 3: Determinar rutas físicas de datos y logs de forma dinámica
    DECLARE @DefaultDataDir NVARCHAR(4000);
    DECLARE @DefaultLogDir  NVARCHAR(4000);

    SET @DefaultDataDir = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS NVARCHAR(4000));
    SET @DefaultLogDir  = CAST(SERVERPROPERTY('InstanceDefaultLogPath') AS NVARCHAR(4000));

    IF @DefaultDataDir IS NULL OR @DefaultDataDir = N''
    BEGIN
        SELECT TOP 1 @DefaultDataDir = LEFT(physical_name, LEN(physical_name) - CHARINDEX('\', REVERSE(physical_name)) + 1)
        FROM master.sys.master_files
        WHERE database_id = 1 AND type = 0;
    END;

    IF @DefaultLogDir IS NULL OR @DefaultLogDir = N''
    BEGIN
        SELECT TOP 1 @DefaultLogDir = LEFT(physical_name, LEN(physical_name) - CHARINDEX('\', REVERSE(physical_name)) + 1)
        FROM master.sys.master_files
        WHERE database_id = 1 AND type = 1;
    END;

    IF @DefaultDataDir IS NULL OR @DefaultDataDir = N''
    BEGIN
        RAISERROR(N'ERROR CRÍTICO: No se pudo determinar el directorio de datos de la instancia para ubicar los archivos del simulacro.', 16, 1);
    END;

    IF @DefaultLogDir IS NULL OR @DefaultLogDir = N''
        SET @DefaultLogDir = @DefaultDataDir;

    IF RIGHT(RTRIM(@DefaultDataDir), 1) <> N'\' SET @DefaultDataDir = RTRIM(@DefaultDataDir) + N'\';
    IF RIGHT(RTRIM(@DefaultLogDir), 1) <> N'\'  SET @DefaultLogDir = RTRIM(@DefaultLogDir) + N'\';

    -- 7. Fase 4: Construir y ejecutar restauración aislada con WITH MOVE dinámico
    PRINT N'Paso 3: Construyendo reubicación física de archivos (WITH MOVE dinámico)...';

    DECLARE @MoveClauses NVARCHAR(MAX) = N'';
    DECLARE @LogName NVARCHAR(128);
    DECLARE @FileType CHAR(1);
    DECLARE @FileId BIGINT;
    DECLARE @TargetPhysical NVARCHAR(4000);
    DECLARE @DataCount INT = 0;
    DECLARE @LogCount INT = 0;

    DECLARE curFiles CURSOR LOCAL FAST_FORWARD FOR
    SELECT LogicalName, Type, FileId
    FROM #BackupFiles
    ORDER BY Type, FileId;

    OPEN curFiles;
    FETCH NEXT FROM curFiles INTO @LogName, @FileType, @FileId;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @FileType = 'D'
        BEGIN
            SET @DataCount = @DataCount + 1;
            IF @DataCount = 1
                SET @TargetPhysical = @DefaultDataDir + @TargetDatabase + N'.mdf';
            ELSE
                SET @TargetPhysical = @DefaultDataDir + @TargetDatabase + N'_data_' + CAST(@DataCount AS NVARCHAR(10)) + N'.ndf';
        END
        ELSE IF @FileType = 'L'
        BEGIN
            SET @LogCount = @LogCount + 1;
            IF @LogCount = 1
                SET @TargetPhysical = @DefaultLogDir + @TargetDatabase + N'_log.ldf';
            ELSE
                SET @TargetPhysical = @DefaultLogDir + @TargetDatabase + N'_log_' + CAST(@LogCount AS NVARCHAR(10)) + N'.ldf';
        END
        ELSE
        BEGIN
            SET @TargetPhysical = @DefaultDataDir + @TargetDatabase + N'_file_' + CAST(@FileId AS NVARCHAR(10)) + N'.dat';
        END;

        PRINT N'  Mapeo lógico [' + @LogName + N'] (' + @FileType + N') -> ' + @TargetPhysical;

        SET @MoveClauses = @MoveClauses + N'
        MOVE N''' + REPLACE(@LogName, N'''', N'''''''') + N''' TO N''' + REPLACE(@TargetPhysical, N'''', N'''''''') + N''',';

        FETCH NEXT FROM curFiles INTO @LogName, @FileType, @FileId;
    END;

    CLOSE curFiles;
    DEALLOCATE curFiles;

    -- Construir y ejecutar la sentencia de restauración con WITH MOVE y CHECKSUM
    DECLARE @SqlRestore NVARCHAR(MAX);
    SET @SqlRestore = N'RESTORE DATABASE [' + REPLACE(@TargetDatabase, N']', N']]') + N']
    FROM DISK = N''' + REPLACE(@BackupFilePath, N'''', N'''''''') + N'''
    WITH' + @MoveClauses + N'
        REPLACE,
        RECOVERY,
        CHECKSUM,
        STATS = 20;';

    PRINT N'Ejecutando restauración en base aislada [' + @TargetDatabase + N']...';
    EXEC (@SqlRestore);

    SET @RestoreEndUtc = SYSUTCDATETIME();
    PRINT N'-> Restauración completada (' + CAST(DATEDIFF(MILLISECOND, @VerifyEndUtc, @RestoreEndUtc) AS NVARCHAR(20)) + N' ms).';

    -- 8. Fase 5: Comprobación de integridad estructural (DBCC CHECKDB)
    PRINT N'Paso 4: Ejecutando comprobación de integridad estructural (DBCC CHECKDB)...';
    DBCC CHECKDB (N'SistemaGimnasio_Drill') WITH NO_INFOMSGS;

    SET @CheckDbEndUtc = SYSUTCDATETIME();
    PRINT N'-> DBCC CHECKDB sin errores (' + CAST(DATEDIFF(MILLISECOND, @RestoreEndUtc, @CheckDbEndUtc) AS NVARCHAR(20)) + N' ms).';

    -- 9. Fase 6: Validación agregada de tablas y marcas de tiempo (sin exponer datos personales ni biométricos)
    PRINT N'Paso 5: Validando consistencia agregada de tablas principales en [' + @TargetDatabase + N']...';

    DECLARE @CountMembresias INT;
    DECLARE @CountMiembros   INT;
    DECLARE @CountPagos      INT;
    DECLARE @CountVisitas    INT;
    DECLARE @TotalPagos      DECIMAL(18,2);
    DECLARE @TotalVisitas    DECIMAL(18,2);
    DECLARE @UltMiembro      DATETIME;
    DECLARE @UltPago         DATETIME;
    DECLARE @UltVisita       DATETIME;
    DECLARE @BackupFinish    DATETIME = NULL;

    DECLARE @SqlValidate NVARCHAR(MAX) = N'
    SELECT @pCountMembresias = COUNT(*) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.Membresias;
    SELECT @pCountMiembros   = COUNT(*), @pUltMiembro = MAX(fechaRegistro) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.Miembros;
    SELECT @pCountPagos      = COUNT(*), @pTotalPagos = ISNULL(SUM(Monto), 0), @pUltPago = MAX(Fecha) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.Pagos;
    SELECT @pCountVisitas    = COUNT(*), @pTotalVisitas = ISNULL(SUM(precio), 0), @pUltVisita = MAX(fecha) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.Visitas;';

    EXEC sp_executesql
        @SqlValidate,
        N'@pCountMembresias INT OUTPUT, @pCountMiembros INT OUTPUT, @pCountPagos INT OUTPUT, @pCountVisitas INT OUTPUT, @pTotalPagos DECIMAL(18,2) OUTPUT, @pTotalVisitas DECIMAL(18,2) OUTPUT, @pUltMiembro DATETIME OUTPUT, @pUltPago DATETIME OUTPUT, @pUltVisita DATETIME OUTPUT',
        @pCountMembresias = @CountMembresias OUTPUT,
        @pCountMiembros   = @CountMiembros OUTPUT,
        @pCountPagos      = @CountPagos OUTPUT,
        @pCountVisitas    = @CountVisitas OUTPUT,
        @pTotalPagos      = @TotalPagos OUTPUT,
        @pTotalVisitas    = @TotalVisitas OUTPUT,
        @pUltMiembro      = @UltMiembro OUTPUT,
        @pUltPago         = @UltPago OUTPUT,
        @pUltVisita       = @UltVisita OUTPUT;

    -- Intentos de visita (migración 018): solo si el respaldo ya los tiene.
    DECLARE @CountReferenciasVisita INT = NULL;
    DECLARE @SqlReferenciasVisita NVARCHAR(MAX) = N'
    IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.VisitasReferencias'', N''U'') IS NOT NULL
        SELECT @pCount = COUNT(*) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.VisitasReferencias;';
    EXEC sp_executesql @SqlReferenciasVisita, N'@pCount INT OUTPUT', @pCount = @CountReferenciasVisita OUTPUT;

    -- Devoluciones de membresías (migración 020): solo si el respaldo ya las tiene.
    DECLARE @CountDevolucionesPago INT = NULL, @TotalDevolucionesPago DECIMAL(18,2) = NULL;
    DECLARE @SqlDevolucionesPago NVARCHAR(MAX) = N'
    IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.PagosDevoluciones'', N''U'') IS NOT NULL
        SELECT @pCount = COUNT(*), @pTotal = ISNULL(SUM(Importe), 0) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.PagosDevoluciones;';
    EXEC sp_executesql @SqlDevolucionesPago, N'@pCount INT OUTPUT, @pTotal DECIMAL(18,2) OUTPUT', @pCount = @CountDevolucionesPago OUTPUT, @pTotal = @TotalDevolucionesPago OUTPUT;

    -- Ventas de productos (migración 016): solo si el respaldo ya las tiene; uno anterior se sigue validando igual.
    DECLARE @CountCategorias    INT = NULL,
            @CountProductos     INT = NULL,
            @CountVentas        INT = NULL,
            @CountVentasDetalle INT = NULL,
            @CountCanceladas    INT = NULL,
            @CountAnuladas      INT = NULL,
            @CountEmitidas      INT = NULL,
            @TotalVentas        DECIMAL(18,2) = NULL,
            @TotalCanceladas    DECIMAL(18,2) = NULL,
            @UltVenta           DATETIME = NULL,
            @UltCancelada       DATETIME = NULL;
    DECLARE @SqlVentas NVARCHAR(MAX) = N'
    IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.Ventas'', N''U'') IS NOT NULL
    BEGIN
        IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.CategoriasProducto'', N''U'') IS NOT NULL
            SELECT @pCountCategorias = COUNT(*) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.CategoriasProducto;
        IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.Productos'', N''U'') IS NOT NULL
            SELECT @pCountProductos = COUNT(*) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.Productos;
        SELECT @pCountVentas = COUNT(*), @pTotalVentas = ISNULL(SUM(Total), 0), @pUltVenta = MAX(FechaHora) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.Ventas;
        IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.VentasDetalle'', N''U'') IS NOT NULL
            SELECT @pCountVentasDetalle = COUNT(*) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.VentasDetalle;
        IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.VentasCanceladas'', N''U'') IS NOT NULL
            SELECT @pCountCanceladas = COUNT(*), @pTotalCanceladas = ISNULL(SUM(v.Total), 0), @pUltCancelada = MAX(vc.FechaHora)
            FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.VentasCanceladas AS vc
            LEFT JOIN ' + QUOTENAME(@TargetDatabase) + N'.dbo.Ventas AS v ON v.id = vc.VentaId;
        IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.VentasReferenciasAnuladas'', N''U'') IS NOT NULL
            SELECT @pCountAnuladas = COUNT(*) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.VentasReferenciasAnuladas;
        IF OBJECT_ID(N''' + REPLACE(QUOTENAME(@TargetDatabase), N'''', N'''''') + N'.dbo.VentasReferenciasEmitidas'', N''U'') IS NOT NULL
            SELECT @pCountEmitidas = COUNT(*) FROM ' + QUOTENAME(@TargetDatabase) + N'.dbo.VentasReferenciasEmitidas;
    END;';

    EXEC sp_executesql
        @SqlVentas,
        N'@pCountCategorias INT OUTPUT, @pCountProductos INT OUTPUT, @pCountVentas INT OUTPUT, @pCountVentasDetalle INT OUTPUT, @pCountCanceladas INT OUTPUT, @pCountAnuladas INT OUTPUT, @pCountEmitidas INT OUTPUT, @pTotalVentas DECIMAL(18,2) OUTPUT, @pTotalCanceladas DECIMAL(18,2) OUTPUT, @pUltVenta DATETIME OUTPUT, @pUltCancelada DATETIME OUTPUT',
        @pCountCategorias    = @CountCategorias OUTPUT,
        @pCountProductos     = @CountProductos OUTPUT,
        @pCountVentas        = @CountVentas OUTPUT,
        @pCountVentasDetalle = @CountVentasDetalle OUTPUT,
        @pCountCanceladas    = @CountCanceladas OUTPUT,
        @pCountAnuladas      = @CountAnuladas OUTPUT,
        @pCountEmitidas      = @CountEmitidas OUTPUT,
        @pTotalVentas        = @TotalVentas OUTPUT,
        @pTotalCanceladas    = @TotalCanceladas OUTPUT,
        @pUltVenta           = @UltVenta OUTPUT,
        @pUltCancelada       = @UltCancelada OUTPUT;

    -- Consultar fecha de finalización del respaldo en msdb (mejor esfuerzo si hay permisos)
    BEGIN TRY
        SELECT TOP 1 @BackupFinish = bs.backup_finish_date
        FROM msdb.dbo.restorehistory AS rh
        INNER JOIN msdb.dbo.backupset AS bs ON rh.backup_set_id = bs.backup_set_id
        WHERE rh.destination_database_name = @TargetDatabase
        ORDER BY rh.restore_history_id DESC;
    END TRY
    BEGIN CATCH
        SET @BackupFinish = NULL;
    END CATCH;

    SET @DrillEndUtc = SYSUTCDATETIME();
    DECLARE @TotalElapsedMs BIGINT = DATEDIFF(MILLISECOND, @DrillStartUtc, @DrillEndUtc);
    DECLARE @TotalElapsedSec DECIMAL(12,2) = CAST(@TotalElapsedMs AS DECIMAL(12,2)) / 1000.0;

    PRINT N'------------------------------------------------------------------------';
    PRINT N'Resultados agregados en la base restaurada (sin datos personales):';
    PRINT N'  - Registros en Membresias: ' + CAST(@CountMembresias AS NVARCHAR(20));
    PRINT N'  - Registros en Miembros:   ' + CAST(@CountMiembros AS NVARCHAR(20)) + N' (Último registro: ' + ISNULL(CONVERT(NVARCHAR(30), @UltMiembro, 120), N'N/A') + N')';
    PRINT N'  - Registros en Pagos:      ' + CAST(@CountPagos AS NVARCHAR(20)) + N' (Suma Monto: ' + CAST(@TotalPagos AS NVARCHAR(30)) + N', Último pago: ' + ISNULL(CONVERT(NVARCHAR(30), @UltPago, 120), N'N/A') + N', Devoluciones: ' + CASE WHEN @CountDevolucionesPago IS NULL THEN N'sin la migración 020' ELSE CAST(@CountDevolucionesPago AS NVARCHAR(20)) + N' / ' + CAST(@TotalDevolucionesPago AS NVARCHAR(30)) END + N')';
    PRINT N'  - Registros en Visitas:    ' + CAST(@CountVisitas AS NVARCHAR(20)) + N' (Suma Precio: ' + CAST(@TotalVisitas AS NVARCHAR(30)) + N', Última visita: ' + ISNULL(CONVERT(NVARCHAR(30), @UltVisita, 120), N'N/A') + N', Intentos emitidos: ' + ISNULL(CAST(@CountReferenciasVisita AS NVARCHAR(20)), N'sin la migración 018') + N')';
    IF @CountVentas IS NULL
        PRINT N'  - Ventas de productos:     sin la migración 016 en este respaldo';
    ELSE
    BEGIN
        PRINT N'  - Registros en CategoriasProducto: ' + ISNULL(CAST(@CountCategorias AS NVARCHAR(20)), N'N/A');
        PRINT N'  - Registros en Productos:          ' + ISNULL(CAST(@CountProductos AS NVARCHAR(20)), N'N/A');
        PRINT N'  - Registros en Ventas:             ' + CAST(@CountVentas AS NVARCHAR(20)) + N' (Suma Total: ' + CAST(@TotalVentas AS NVARCHAR(30)) + N', Renglones: ' + ISNULL(CAST(@CountVentasDetalle AS NVARCHAR(20)), N'N/A') + N', Intentos anulados: ' + ISNULL(CAST(@CountAnuladas AS NVARCHAR(20)), N'N/A') + N', Referencias emitidas: ' + ISNULL(CAST(@CountEmitidas AS NVARCHAR(20)), N'sin la migración 017') + N', Última venta: ' + ISNULL(CONVERT(NVARCHAR(30), @UltVenta, 120), N'N/A') + N')';
        PRINT N'  - Registros en VentasCanceladas:   ' + ISNULL(CAST(@CountCanceladas AS NVARCHAR(20)), N'N/A') + N' (Suma Total cancelado: ' + ISNULL(CAST(@TotalCanceladas AS NVARCHAR(30)), N'N/A') + N', Última cancelación: ' + ISNULL(CONVERT(NVARCHAR(30), @UltCancelada, 120), N'N/A') + N')';
    END;
    PRINT N'Métricas para evaluación RTO / RPO:';
    PRINT N'  - Fin del respaldo restaurado (msdb): ' + ISNULL(CONVERT(NVARCHAR(30), @BackupFinish, 120), N'No disponible');
    PRINT N'  - Tiempo total de simulacro (RTO):    ' + CAST(@TotalElapsedSec AS NVARCHAR(20)) + N' s (' + CAST(@TotalElapsedMs AS NVARCHAR(20)) + N' ms)';
    PRINT N'DRILL_STATUS=OK';
    PRINT N'DRILL_ELAPSED_MS=' + CAST(@TotalElapsedMs AS NVARCHAR(20));
    PRINT N'DRILL_ELAPSED_SEC=' + CAST(@TotalElapsedSec AS NVARCHAR(20));
    PRINT N'------------------------------------------------------------------------';

    PRINT N'========================================================================';
    PRINT N'[ÉXITO] Simulacro de restauración completado satisfactoriamente.';
    PRINT N'El respaldo es 100% restaurable e íntegro sin haber afectado producción.';
    PRINT N'NOTA OPERATIVA: Puede eliminar la base de prueba cuando concluya su auditoría ejecutando:';
    PRINT N'  DROP DATABASE [SistemaGimnasio_Drill];';
    PRINT N'========================================================================';
END TRY
BEGIN CATCH
    IF CURSOR_STATUS('local', 'curFiles') >= -1
    BEGIN
        IF CURSOR_STATUS('local', 'curFiles') >= 0
            CLOSE curFiles;
        DEALLOCATE curFiles;
    END;

    DECLARE @ErrNum INT = ERROR_NUMBER();
    DECLARE @ErrSev INT = ERROR_SEVERITY();
    DECLARE @ErrState INT = ERROR_STATE();
    DECLARE @ErrMsg NVARCHAR(2048) = ERROR_MESSAGE();

    PRINT N'========================================================================';
    PRINT N'[FALLO] El simulacro de restauración aislada falló.';
    PRINT N'Error ' + CAST(@ErrNum AS NVARCHAR(20)) + N' (Severidad ' + CAST(@ErrSev AS NVARCHAR(10)) + N', Estado ' + CAST(@ErrState AS NVARCHAR(10)) + N'): ' + @ErrMsg;
    PRINT N'DRILL_STATUS=FAILED';
    PRINT N'NO utilice este archivo de respaldo en producción hasta investigar la causa.';
    PRINT N'========================================================================';

    THROW;
END CATCH;
GO
