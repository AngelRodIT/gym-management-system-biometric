/*
================================================================================
 Gym System - Script Seguro de Respaldo de Base de Datos
 Archivo: scripts/backup-database.sql
 Motor: Microsoft SQL Server 2019+ / SQL Server Express
 Base de Datos: SistemaGimnasio

 USO VÍA SQLCMD (Windows PowerShell; siempre con -b para devolver código de salida != 0 ante error):
   $env:BackupFolder = "<Ruta_Directorio_Backups>"
   sqlcmd -S .\SQLEXPRESS01 -E -b -C -f 65001 -i "scripts/backup-database.sql"

 SEGURIDAD Y REGLAS OPERATIVAS:
 - ESTE SCRIPT NO SE EJECUTA POR DEFECTO NI TIENE RUTAS HARDCODEADAS.
 - Requiere explícitamente la variable $(BackupFolder) vía sqlcmd (p. ej. $env:BackupFolder en PowerShell
   para evitar el fallo de rutas con ':' en -v; ver notas de compatibilidad de -C y -f 65001 en Docs/OPERATIONS.md §2.1).
 - Si no se especifica $(BackupFolder), el script falla cerrado inmediatamente sin realizar ninguna acción.
 - Emplea NOFORMAT, NOINIT con nombres únicos basados en fecha/hora/GUID para evitar cualquier riesgo de sobreescritura accidental de medios existentes.
 - Ejecuta RESTORE VERIFYONLY WITH CHECKSUM inmediatamente después del respaldo dentro de TRY/CATCH y propaga cualquier error con THROW para que sqlcmd -b aborte con error.
 - Emite los marcadores BACKUP_FILE y BACKUP_VERIFIED=OK únicamente tras superar BACKUP DATABASE y RESTORE VERIFYONLY.
 - Permisos mínimos reales: rol 'db_backupoperator' en [SistemaGimnasio] más permiso 'CREATE DATABASE' en master (requerido por SQL Server para RESTORE VERIFYONLY), o 'sysadmin'. Ver Docs/OPERATIONS.md.
 - No ejecuta operaciones destructivas.
================================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

-- 1. Validar existencia y disponibilidad en línea de la base de datos
IF DB_ID(N'SistemaGimnasio') IS NULL
BEGIN
    RAISERROR(N'ERROR CRÍTICO: La base de datos [SistemaGimnasio] no existe en esta instancia.', 16, 1);
    RETURN;
END;

IF CAST(DATABASEPROPERTYEX(N'SistemaGimnasio', 'Status') AS NVARCHAR(128)) <> N'ONLINE'
BEGIN
    RAISERROR(N'ERROR CRÍTICO: La base de datos [SistemaGimnasio] no se encuentra en estado ONLINE.', 16, 1);
    RETURN;
END;

-- 2. Validar parámetro obligatorio de directorio de destino (falla cerrado, sin fallbacks hardcodeados)
--    La comparación usa concatenación para evitar que sqlcmd sustituya el marcador centinela al evaluar.
DECLARE @DestDir NVARCHAR(4000) = N'$(BackupFolder)';
SET @DestDir = LTRIM(RTRIM(@DestDir));

IF @DestDir IS NULL OR @DestDir = N'' OR @DestDir = (N'$' + N'(BackupFolder)')
BEGIN
    RAISERROR(N'ERROR CRÍTICO: Debe especificar la variable obligatoria BackupFolder (-v BackupFolder="...") con la ruta de destino. El script no se ejecuta por defecto sin una carpeta explícita definida por el operador.', 16, 1);
    RETURN;
END;

-- Asegurar barra diagonal final
IF RIGHT(@DestDir, 1) <> N'\'
    SET @DestDir = @DestDir + N'\';

-- 3. Generar nombre de archivo único con marca de tiempo ISO (YYYYMMDD_HHMMSS) y sufijo único
DECLARE @NowLocal DATETIME = GETDATE();
DECLARE @Timestamp NVARCHAR(30) = CONVERT(NVARCHAR(8), @NowLocal, 112) + N'_' +
                                  REPLACE(CONVERT(NVARCHAR(8), @NowLocal, 108), N':', N'') + N'_' +
                                  RIGHT(REPLACE(CAST(NEWID() AS NVARCHAR(36)), N'-', N''), 8);
DECLARE @BackupFile NVARCHAR(4000) = @DestDir + N'SistemaGimnasio_Full_' + @Timestamp + N'.bak';
DECLARE @BackupName NVARCHAR(255)  = N'SistemaGimnasio-Copia Completa-' + @Timestamp;
DECLARE @StartUtc DATETIME2(3)     = SYSUTCDATETIME();
DECLARE @ElapsedMs BIGINT;

PRINT N'========================================================================';
PRINT N'Iniciando Respaldo Completo de [SistemaGimnasio]';
PRINT N'Archivo destino: ' + @BackupFile;
PRINT N'Fecha y hora:    ' + CONVERT(NVARCHAR(30), @NowLocal, 120);
PRINT N'========================================================================';

BEGIN TRY
    -- 4. Ejecutar el respaldo de forma segura con NOFORMAT, NOINIT y CHECKSUM
    BACKUP DATABASE [SistemaGimnasio]
    TO DISK = @BackupFile
    WITH
        NOFORMAT,               -- Preserva cabeceras existentes del medio; no formatea
        NOINIT,                 -- Previene sobreescritura accidental; no trunca el archivo
        CHECKSUM,               -- Valida checksums de página durante la lectura y escritura
        STATS = 10,             -- Reporta progreso cada 10%
        NAME = @BackupName,
        DESCRIPTION = N'Copia de seguridad completa segura y parametrizada de SistemaGimnasio';

    -- 5. Verificar inmediatamente la integridad física del archivo generado
    PRINT N'Verificando integridad física del archivo de respaldo recién creado...';
    RESTORE VERIFYONLY
    FROM DISK = @BackupFile
    WITH CHECKSUM;

    SET @ElapsedMs = DATEDIFF(MILLISECOND, @StartUtc, SYSUTCDATETIME());

    PRINT N'========================================================================';
    PRINT N'[ÉXITO] Respaldo completado y verificado correctamente.';
    PRINT N'Archivo: ' + @BackupFile;
    PRINT N'Tiempo transcurrido (ms): ' + CAST(@ElapsedMs AS NVARCHAR(20));
    PRINT N'BACKUP_FILE=' + @BackupFile;
    PRINT N'BACKUP_VERIFIED=OK';
    PRINT N'BACKUP_ELAPSED_MS=' + CAST(@ElapsedMs AS NVARCHAR(20));
    PRINT N'========================================================================';
END TRY
BEGIN CATCH
    DECLARE @ErrNum INT = ERROR_NUMBER();
    DECLARE @ErrSev INT = ERROR_SEVERITY();
    DECLARE @ErrState INT = ERROR_STATE();
    DECLARE @ErrMsg NVARCHAR(2048) = ERROR_MESSAGE();

    PRINT N'========================================================================';
    PRINT N'[FALLO] El respaldo o su verificación con RESTORE VERIFYONLY falló.';
    PRINT N'Error ' + CAST(@ErrNum AS NVARCHAR(20)) + N' (Severidad ' + CAST(@ErrSev AS NVARCHAR(10)) + N', Estado ' + CAST(@ErrState AS NVARCHAR(10)) + N'): ' + @ErrMsg;
    PRINT N'No se emitirá confirmación de respaldo verificado; deben conservarse todas las copias anteriores.';
    PRINT N'========================================================================';

    THROW;
END CATCH;
GO
