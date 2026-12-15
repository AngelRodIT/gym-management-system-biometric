<#
.SYNOPSIS
    Pruebas automatizadas para scripts de respaldo, simulacro y alineacion CI (sin requerir SQL Server).
.DESCRIPTION
    Valida de forma reproducible y sin depender de una instancia activa de SQL Server:
    1. Expansion de variables sqlcmd en scripts/backup-database.sql y scripts/restore-drill.sql:
       - Con ruta valida, la validacion no se autosustituye ni aborta y alcanza la sentencia real BACKUP / RESTORE (sin contar PRINT).
       - Con ruta vacia, espacios o sin sustitucion (modo no-sqlcmd), aborta de forma cerrada con RAISERROR y RETURN.
       - Autoprueba negativa: un script que solo contiene PRINT N'RESTORE VERIFYONLY' no pasa como sentencia real.
    2. Resolucion unica de rutas en scripts/Backup-Database.ps1:
       - Con [Environment]::CurrentDirectory distinto de $PWD.Path, una ruta relativa se resuelve una vez
         contra $PWD.Path y se usa la misma ruta absoluta en sqlcmd, ACL y retencion (sin tocar CurrentDirectory).
       - Con -WhatIf y ruta relativa inexistente, no crea carpetas en ninguna ubicacion.
       - Rutas con prefijo de proveedor (FileSystem:: y Microsoft.PowerShell.Core\FileSystem::) en -LogPath y -BackupDirectory
         se resuelven limpiamente al sistema de archivos; proveedores ajenos (p. ej. Env:\) se rechazan de forma cerrada.
    3. Comportamiento fail-closed de -RequireRestrictedAcl cuando Get-Acl falla o devuelve ACL invalida/amplia:
       - Si Get-Acl lanza error o devuelve $null con -RequireRestrictedAcl, aborta antes de sqlcmd y nunca imprime [ACL OK].
       - Si Get-Acl falla sin -RequireRestrictedAcl, advierte y nunca imprime [ACL OK].
       - Si la ACL contiene permisos Allow amplios (Everyone), aborta antes de sqlcmd y conserva copias anteriores.
    4. Exactitud de alertas y salida ante fallo durante retencion parcial vs fallo previo a retencion:
       - Si la retencion borra una copia antigua y encuentra otra bloqueada, informa exactamente que se borro,
         cual fallo y que copias quedaron en disco (sin afirmar que todas quedaron intactas).
       - Si el listado de inventario posterior tambien falla, informa "inventario no verificado" en vez de "(0)".
       - Si sqlcmd falla antes de retencion, conserva todas las copias antiguas e informa que no se aplico retencion.
    5. Alineacion documental:
       - Docs/OPERATIONS.md crea el usuario en master antes de GRANT CREATE DATABASE, remite a [rl_GymAppRuntime] y avisa deuda #30.
       - Docs/CI.md incluye todos los scripts PowerShell ejecutados por .github/workflows/ci.yml.
#>

[CmdletBinding()]
param(
    [string]$RepoRoot
)

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    if ($PSScriptRoot) {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
    }
    if ([string]::IsNullOrWhiteSpace($RepoRoot) -or -not (Test-Path -LiteralPath $RepoRoot)) {
        $RepoRoot = (Get-Location).Path
    }
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath

$ErrorActionPreference = "Stop"
$totalChecks = 0
$passedChecks = 0
$failedChecks = 0

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Running Backup & Audit Regression Tests" -ForegroundColor Cyan
Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan

function Assert-Check {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Message
    )
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

function Expand-SqlcmdVariables {
    param(
        [string]$SqlContent,
        [hashtable]$Variables
    )
    $expanded = $SqlContent
    foreach ($key in $Variables.Keys) {
        $token = '$(' + $key + ')'
        $expanded = $expanded.Replace($token, [string]$Variables[$key])
    }
    return $expanded
}

function Remove-TSqlCommentsAndPrints {
    param(
        [string]$SqlText
    )
    # Quita comentarios de bloque /* ... */, comentarios de linea -- ... y sentencias PRINT ...;
    $cleaned = [regex]::Replace($SqlText, '(?s)/\*.*?\*/', '')
    $cleaned = [regex]::Replace($cleaned, '(?m)--[^\r\n]*$', '')
    $cleaned = [regex]::Replace($cleaned, '(?im)^\s*PRINT\b[^\r\n]*$', '')
    return $cleaned
}

function Evaluate-TSqlStringExpr {
    param(
        [string]$Expression
    )
    $expr = $Expression.Trim()
    while ($expr.StartsWith('(') -and $expr.EndsWith(')')) {
        $expr = $expr.Substring(1, $expr.Length - 2).Trim()
    }

    # Soporta concatenacion de literales T-SQL N'...' + N'...'
    $parts = $expr -split '\s*\+\s*'
    $sb = New-Object System.Text.StringBuilder
    foreach ($part in $parts) {
        $p = $part.Trim()
        if ($p -match "^N?'(.*)'$") {
            $unescaped = $matches[1].Replace("''", "'")
            [void]$sb.Append($unescaped)
        } else {
            throw "Expresion literal T-SQL no soportada en evaluador de prueba: $Expression"
        }
    }
    return $sb.ToString()
}

function Test-SqlVariableGuard {
    param(
        [string]$SqlContent,
        [string]$SqlVariableName,
        [string]$SqlcmdVarName,
        [hashtable]$Variables,
        [string]$NextExpectedStatementRegex
    )

    $expanded = Expand-SqlcmdVariables -SqlContent $SqlContent -Variables $Variables

    # Extraer valor asignado a la variable SQL (con o sin LTRIM/RTRIM en linea)
    $assignPattern = "DECLARE\s+$([regex]::Escape($SqlVariableName))\s+NVARCHAR\(\d+\)\s*=\s*(?:LTRIM\(RTRIM\()?(N?'[^']*')\){0,2};"
    $assignMatch = [regex]::Match($expanded, $assignPattern)
    if (-not $assignMatch.Success) {
        return [PSCustomObject]@{
            Parsed             = $false
            AssignedValue      = $null
            GuardAborts        = $null
            ReachesNextStep    = $false
            RaiserrorMessage   = $null
            Diagnostic         = "No se encontro la declaracion de $SqlVariableName tras expandir variables."
        }
    }

    $assignedRaw = Evaluate-TSqlStringExpr -Expression $assignMatch.Groups[1].Value
    $assignedTrimmed = $assignedRaw.Trim()

    # Extraer la condicion IF ... BEGIN ... RAISERROR(...) ... RETURN; END;
    $guardPattern = "(?s)IF\s+$([regex]::Escape($SqlVariableName))\s+IS\s+NULL\s+OR\s+$([regex]::Escape($SqlVariableName))\s*=\s*N''\s+OR\s+$([regex]::Escape($SqlVariableName))\s*=\s*([^\r\n]+?)\s*\r?\n\s*BEGIN(.*?)RETURN;\s*\r?\n\s*END;"
    $guardMatch = [regex]::Match($expanded, $guardPattern)
    if (-not $guardMatch.Success) {
        return [PSCustomObject]@{
            Parsed             = $false
            AssignedValue      = $assignedTrimmed
            GuardAborts        = $null
            ReachesNextStep    = $false
            RaiserrorMessage   = $null
            Diagnostic         = "No se encontro el bloque IF de validacion para $SqlVariableName."
        }
    }

    $sentinelExpr = $guardMatch.Groups[1].Value.Trim()
    $sentinelValue = Evaluate-TSqlStringExpr -Expression $sentinelExpr
    $guardBody = $guardMatch.Groups[2].Value
    $raiserrorMatch = [regex]::Match($guardBody, "RAISERROR\(N'([^']*)'")
    $raiserrorMsg = if ($raiserrorMatch.Success) { $raiserrorMatch.Groups[1].Value } else { "" }

    $aborts = ($null -eq $assignedTrimmed) -or ($assignedTrimmed -eq "") -or ($assignedTrimmed -eq $sentinelValue)
    $afterGuardRaw = $expanded.Substring($guardMatch.Index + $guardMatch.Length)
    $afterGuardExecutable = Remove-TSqlCommentsAndPrints -SqlText $afterGuardRaw
    $hasNextStep = ($afterGuardExecutable -match $NextExpectedStatementRegex)

    return [PSCustomObject]@{
        Parsed           = $true
        AssignedValue    = $assignedTrimmed
        SentinelValue    = $sentinelValue
        GuardAborts      = $aborts
        ReachesNextStep  = (-not $aborts) -and $hasNextStep
        RaiserrorMessage = $raiserrorMsg
        Diagnostic       = "Asignado='$assignedTrimmed', Centinela='$sentinelValue', Aborta=$aborts, SiguienteSentenciaReal=$hasNextStep"
    }
}

function Invoke-IsolatedPsScript {
    param(
        [string]$ScriptFilePath,
        [string]$TempDir
    )
    $outFile = Join-Path $TempDir ("out_" + [Guid]::NewGuid().ToString("N") + ".log")
    $errFile = Join-Path $TempDir ("err_" + [Guid]::NewGuid().ToString("N") + ".log")
    try {
        $proc = Start-Process -FilePath "powershell.exe" `
            -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptFilePath`"" `
            -Wait -PassThru -NoNewWindow `
            -RedirectStandardOutput $outFile `
            -RedirectStandardError $errFile

        $stdOut = if (Test-Path -LiteralPath $outFile) { Get-Content -LiteralPath $outFile -Raw } else { "" }
        $stdErr = if (Test-Path -LiteralPath $errFile) { Get-Content -LiteralPath $errFile -Raw } else { "" }
        $outText = if ($null -eq $stdOut) { "" } else { [string]$stdOut }
        $errText = if ($null -eq $stdErr) { "" } else { [string]$stdErr }
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $outText
            StdErr   = $errText
            Combined = $outText + "`n" + $errText
        }
    } finally {
        if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $errFile) { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
    }
}

$backupSqlPath = Join-Path $RepoRoot "scripts\backup-database.sql"
$drillSqlPath  = Join-Path $RepoRoot "scripts\restore-drill.sql"
$backupPs1Path = Join-Path $RepoRoot "scripts\Backup-Database.ps1"
$operationsMd  = Join-Path $RepoRoot "Docs\OPERATIONS.md"
$ciMdPath      = Join-Path $RepoRoot "Docs\CI.md"
$ciYmlPath     = Join-Path $RepoRoot ".github\workflows\ci.yml"

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("GymBackupAuditTest_" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

try {
    # =========================================================
    # Test 1: Expansion de variables sqlcmd (Bloqueante 1 y Menor PRINT)
    # =========================================================
    Write-Host "`n--- Test 1: Expansion sqlcmd en backup-database.sql y restore-drill.sql ---" -ForegroundColor Yellow

    $backupSqlText = Get-Content -LiteralPath $backupSqlPath -Raw
    $drillSqlText  = Get-Content -LiteralPath $drillSqlPath -Raw

    $backupStmtRegex = '(?m)^\s*BACKUP\s+DATABASE\s+\[SistemaGimnasio\]\s*\r?\n\s*TO\s+DISK\s*=\s*@BackupFile\b'
    $drillStmtRegex  = '(?m)^\s*RESTORE\s+VERIFYONLY\s*\r?\n\s*FROM\s+DISK\s*=\s*@BackupFilePath\b'

    $noBackupSelfCompare = -not ($backupSqlText -match "(?:OR|AND|IF)\s+@DestDir\s*=\s*N'\$\(BackupFolder\)'")
    Assert-Check "backup-database.sql avoids self-substituting comparison" $noBackupSelfCompare `
        $(if ($noBackupSelfCompare) { "No compara @DestDir contra N'`$(BackupFolder)' literal sustituible por sqlcmd" } else { "Se detecto comparacion autosustituida contra N'`$(BackupFolder)'" })

    $noDrillSelfCompare = -not ($drillSqlText -match "(?:OR|AND|IF)\s+@BackupFilePath\s*=\s*N'\$\(BackupFile\)'")
    Assert-Check "restore-drill.sql avoids self-substituting comparison" $noDrillSelfCompare `
        $(if ($noDrillSelfCompare) { "No compara @BackupFilePath contra N'`$(BackupFile)' literal sustituible por sqlcmd" } else { "Se detecto comparacion autosustituida contra N'`$(BackupFile)'" })

    $bValid = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{ BackupFolder = "D:\Backups\Gym" } -NextExpectedStatementRegex $backupStmtRegex
    Assert-Check "backup-database.sql valid BackupFolder reaches real BACKUP DATABASE" ($bValid.Parsed -and (-not $bValid.GuardAborts) -and $bValid.ReachesNextStep) `
        $(if ($bValid.Parsed -and (-not $bValid.GuardAborts) -and $bValid.ReachesNextStep) { "Con BackupFolder='D:\Backups\Gym' supera la validacion y llega a la sentencia real BACKUP DATABASE ($($bValid.Diagnostic))" } else { "Fallo con ruta valida: $($bValid.Diagnostic)" })

    $bEmpty = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{ BackupFolder = "" } -NextExpectedStatementRegex $backupStmtRegex
    $bEmptyMsgClean = $bEmpty.RaiserrorMessage -match "BackupFolder" -and -not ($bEmpty.RaiserrorMessage -match "obligatoria\s{2,}con")
    Assert-Check "backup-database.sql empty BackupFolder aborts closed" ($bEmpty.Parsed -and $bEmpty.GuardAborts -and $bEmptyMsgClean) `
        $(if ($bEmpty.Parsed -and $bEmpty.GuardAborts -and $bEmptyMsgClean) { "Con BackupFolder='' aborta antes de BACKUP DATABASE con mensaje claro" } else { "Fallo con ruta vacia: $($bEmpty.Diagnostic), msg='$($bEmpty.RaiserrorMessage)'" })

    $bSpaces = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{ BackupFolder = "   " } -NextExpectedStatementRegex $backupStmtRegex
    Assert-Check "backup-database.sql whitespace BackupFolder aborts closed" ($bSpaces.Parsed -and $bSpaces.GuardAborts) `
        $(if ($bSpaces.Parsed -and $bSpaces.GuardAborts) { "Con BackupFolder='   ' aborta antes de BACKUP DATABASE" } else { "Fallo con espacios: $($bSpaces.Diagnostic)" })

    $bUnexpanded = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{} -NextExpectedStatementRegex $backupStmtRegex
    Assert-Check "backup-database.sql unexpanded token aborts closed" ($bUnexpanded.Parsed -and $bUnexpanded.GuardAborts) `
        $(if ($bUnexpanded.Parsed -and $bUnexpanded.GuardAborts) { "Sin sustitucion sqlcmd detecta centinela '`$(BackupFolder)' y aborta" } else { "No detecto variable sin expandir: $($bUnexpanded.Diagnostic)" })

    $dValid = Test-SqlVariableGuard -SqlContent $drillSqlText -SqlVariableName "@BackupFilePath" -SqlcmdVarName "BackupFile" `
        -Variables @{ BackupFile = "D:\Backups\Gym\SistemaGimnasio_Full_20261214_120000_abcd1234.bak"; ConfirmOverwriteExistingDrillDb = "NO" } `
        -NextExpectedStatementRegex $drillStmtRegex
    Assert-Check "restore-drill.sql valid BackupFile reaches real RESTORE VERIFYONLY" ($dValid.Parsed -and (-not $dValid.GuardAborts) -and $dValid.ReachesNextStep) `
        $(if ($dValid.Parsed -and (-not $dValid.GuardAborts) -and $dValid.ReachesNextStep) { "Con BackupFile valido supera validacion y llega a la sentencia real RESTORE VERIFYONLY ($($dValid.Diagnostic))" } else { "Fallo en restore-drill con ruta valida: $($dValid.Diagnostic)" })

    $dEmpty = Test-SqlVariableGuard -SqlContent $drillSqlText -SqlVariableName "@BackupFilePath" -SqlcmdVarName "BackupFile" `
        -Variables @{ BackupFile = ""; ConfirmOverwriteExistingDrillDb = "NO" } -NextExpectedStatementRegex $drillStmtRegex
    $dEmptyMsgClean = $dEmpty.RaiserrorMessage -match "BackupFile" -and -not ($dEmpty.RaiserrorMessage -match "requerido\s+\.")
    Assert-Check "restore-drill.sql empty BackupFile aborts closed" ($dEmpty.Parsed -and $dEmpty.GuardAborts -and $dEmptyMsgClean) `
        $(if ($dEmpty.Parsed -and $dEmpty.GuardAborts -and $dEmptyMsgClean) { "Con BackupFile='' aborta antes de RESTORE VERIFYONLY con mensaje claro" } else { "Fallo en restore-drill con ruta vacia: $($dEmpty.Diagnostic), msg='$($dEmpty.RaiserrorMessage)'" })

    $dUnexpanded = Test-SqlVariableGuard -SqlContent $drillSqlText -SqlVariableName "@BackupFilePath" -SqlcmdVarName "BackupFile" `
        -Variables @{} -NextExpectedStatementRegex $drillStmtRegex
    Assert-Check "restore-drill.sql unexpanded token aborts closed" ($dUnexpanded.Parsed -and $dUnexpanded.GuardAborts) `
        $(if ($dUnexpanded.Parsed -and $dUnexpanded.GuardAborts) { "Sin sustitucion sqlcmd detecta centinela '`$(BackupFile)' y aborta" } else { "No detecto variable sin expandir en restore-drill: $($dUnexpanded.Diagnostic)" })

    # Autoprueba negativa: PRINT N'RESTORE VERIFYONLY' no debe contar como sentencia real
    $printOnlySql = @"
DECLARE @BackupFilePath NVARCHAR(4000) = LTRIM(RTRIM(N'`$(BackupFile)'));
IF @BackupFilePath IS NULL OR @BackupFilePath = N'' OR @BackupFilePath = (N'`$' + N'(BackupFile)')
BEGIN
    RAISERROR(N'Falta BackupFile.', 16, 1);
    RETURN;
END;
PRINT N'Paso 1: RESTORE VERIFYONLY FROM DISK = @BackupFilePath';
"@
    $dPrintOnly = Test-SqlVariableGuard -SqlContent $printOnlySql -SqlVariableName "@BackupFilePath" -SqlcmdVarName "BackupFile" `
        -Variables @{ BackupFile = "D:\Backups\Gym\solo_print.bak" } -NextExpectedStatementRegex $drillStmtRegex
    Assert-Check "SQL guard check ignores RESTORE VERIFYONLY inside PRINT statements" ($dPrintOnly.Parsed -and (-not $dPrintOnly.GuardAborts) -and (-not $dPrintOnly.ReachesNextStep)) `
        $(if ($dPrintOnly.Parsed -and (-not $dPrintOnly.GuardAborts) -and (-not $dPrintOnly.ReachesNextStep)) { "Confirmado: texto dentro de PRINT no satisface la comprobacion de sentencia real" } else { "FALLO: PRINT satisfizo falsamente la comprobacion ($($dPrintOnly.Diagnostic))" })

    # =========================================================
    # Compilar simulador ligero fake-sqlcmd.exe en proceso aislado
    # =========================================================
    $fakeSqlcmdExe = Join-Path $tempRoot "fake-sqlcmd.exe"
    $compileScript = Join-Path $tempRoot "compile-fake-sqlcmd.ps1"
    $compileBody = @'
$src = @"
using System;
using System.IO;

public class FakeSqlcmd
{
    public static int Main(string[] args)
    {
        string logPath = Environment.GetEnvironmentVariable("FAKE_SQLCMD_LOG");
        string mode = Environment.GetEnvironmentVariable("FAKE_SQLCMD_MODE");
        if (string.IsNullOrEmpty(mode)) { mode = "ok"; }

        if (!string.IsNullOrEmpty(logPath))
        {
            File.WriteAllLines(logPath, args);
        }

        string backupFolder = null;
        for (int i = 0; i < args.Length; i++)
        {
            if (args[i].StartsWith("BackupFolder=", StringComparison.OrdinalIgnoreCase))
            {
                backupFolder = args[i].Substring("BackupFolder=".Length).Trim('"');
            }
        }

        if (string.Equals(mode, "fail", StringComparison.OrdinalIgnoreCase))
        {
            Console.WriteLine("[FALLO] Error simulado de sqlcmd -b.");
            return 1;
        }

        if (string.IsNullOrEmpty(backupFolder))
        {
            Console.WriteLine("ERROR: BackupFolder no recibido.");
            return 2;
        }

        string fileName = "SistemaGimnasio_Full_20991231_235959_test0001.bak";
        string fullFile = Path.Combine(backupFolder, fileName);
        File.WriteAllText(fullFile, "synthetic-verified-backup-payload");
        Console.WriteLine("BACKUP_FILE=" + fullFile);
        Console.WriteLine("BACKUP_VERIFIED=OK");
        return 0;
    }
}
"@
Add-Type -TypeDefinition $src -OutputAssembly "__OUT_EXE__" -OutputType ConsoleApplication -Language CSharp
'@
    Set-Content -LiteralPath $compileScript -Value $compileBody.Replace("__OUT_EXE__", $fakeSqlcmdExe) -Encoding UTF8
    $compileRes = Invoke-IsolatedPsScript -ScriptFilePath $compileScript -TempDir $tempRoot
    $fakeSqlcmdReady = ($compileRes.ExitCode -eq 0) -and (Test-Path -LiteralPath $fakeSqlcmdExe -PathType Leaf)
    Assert-Check "Compile lightweight fake-sqlcmd.exe test harness" $fakeSqlcmdReady `
        $(if ($fakeSqlcmdReady) { "Simulador fake-sqlcmd.exe compilado sin depender de SQL Server" } else { "No se pudo compilar fake-sqlcmd.exe: $($compileRes.Combined)" })

    if ($fakeSqlcmdReady) {
        # =========================================================
        # Test 2: Resolucion unica de rutas relativas y prefijos de proveedor (Bloqueantes 2 y 3/r2)
        # =========================================================
        Write-Host "`n--- Test 2: Resolucion de rutas relativas (`$PWD.Path) y prefijo FileSystem:: ---" -ForegroundColor Yellow

        $procBaseDir = Join-Path $tempRoot "proc_base"
        $psBaseDir   = Join-Path $tempRoot "ps_location_base"
        $procTarget  = Join-Path $procBaseDir "rel-backups"
        $psTarget    = Join-Path $psBaseDir "rel-backups"
        New-Item -ItemType Directory -Path $procTarget -Force | Out-Null
        New-Item -ItemType Directory -Path $psTarget -Force | Out-Null

        $procDecoyOld = Join-Path $procTarget "SistemaGimnasio_Full_20250101_000000_proc0001.bak"
        $psOldBackup  = Join-Path $psTarget "SistemaGimnasio_Full_20250101_000000_loc00001.bak"
        Set-Content -LiteralPath $procDecoyOld -Value "old-decoy-backup"
        Set-Content -LiteralPath $psOldBackup -Value "old-ps-backup"
        (Get-Item -LiteralPath $procDecoyOld).LastWriteTime = (Get-Date).AddDays(-30)
        (Get-Item -LiteralPath $psOldBackup).LastWriteTime  = (Get-Date).AddDays(-30)

        $relArgsLog = Join-Path $tempRoot "rel_sqlcmd_args.log"
        $relRunner  = Join-Path $tempRoot "run_relative_path_test.ps1"
        $relRunnerBody = @"
`$env:FAKE_SQLCMD_LOG = '$relArgsLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
[System.Environment]::CurrentDirectory = '$procBaseDir'
Set-Location -LiteralPath '$psBaseDir'
& '$backupPs1Path' -BackupDirectory '.\rel-backups' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $relRunner -Value $relRunnerBody -Encoding UTF8
        $relRes = Invoke-IsolatedPsScript -ScriptFilePath $relRunner -TempDir $tempRoot

        $recordedArgs = if (Test-Path -LiteralPath $relArgsLog) { @(Get-Content -LiteralPath $relArgsLog) } else { @() }
        $passedBackupFolderLine = $recordedArgs | Where-Object { $_ -like "BackupFolder=*" } | Select-Object -First 1
        $passedBackupFolder = if ($passedBackupFolderLine) { $passedBackupFolderLine.Substring("BackupFolder=".Length).Trim('"') } else { "" }
        $expectedResolvedPsTarget = (Resolve-Path -LiteralPath $psTarget).ProviderPath
        $passedDashB = ($recordedArgs -contains "-b")
        $newInPsTarget = Test-Path -LiteralPath (Join-Path $psTarget "SistemaGimnasio_Full_20991231_235959_test0001.bak")
        $newInProcTarget = Test-Path -LiteralPath (Join-Path $procTarget "SistemaGimnasio_Full_20991231_235959_test0001.bak")
        $psOldDeleted = -not (Test-Path -LiteralPath $psOldBackup)
        $procDecoyPreserved = Test-Path -LiteralPath $procDecoyOld

        $relPathAllOk = ($relRes.ExitCode -eq 0) -and
                        $passedDashB -and
                        $passedBackupFolder.Equals($expectedResolvedPsTarget, [System.StringComparison]::OrdinalIgnoreCase) -and
                        $newInPsTarget -and
                        (-not $newInProcTarget) -and
                        $psOldDeleted -and
                        $procDecoyPreserved

        Assert-Check "Backup-Database.ps1 resolves relative path once using `$PWD.Path for SQL and retention" $relPathAllOk `
            $(if ($relPathAllOk) { "BackupFolder enviado a sqlcmd='$passedBackupFolder' (coincide con `$PWD.Path), nuevo .bak creado y retencion aplicada en ps_location_base sin tocar proc_base" } else { "Fallo resolucion relativa: exit=$($relRes.ExitCode), BackupFolder='$passedBackupFolder', esperado='$expectedResolvedPsTarget', newInPs=$newInPsTarget, newInProc=$newInProcTarget, psOldDeleted=$psOldDeleted, procDecoyPreserved=$procDecoyPreserved, out=$($relRes.Combined)" })

        # WhatIf con ruta relativa inexistente y CurrentDirectory divergente
        $whatIfRunner = Join-Path $tempRoot "run_relative_whatif.ps1"
        $whatIfRunnerBody = @"
[System.Environment]::CurrentDirectory = '$procBaseDir'
Set-Location -LiteralPath '$psBaseDir'
& '$backupPs1Path' -BackupDirectory '.\no-existe-rel' -WhatIf
"@
        Set-Content -LiteralPath $whatIfRunner -Value $whatIfRunnerBody -Encoding UTF8
        $whatIfRes = Invoke-IsolatedPsScript -ScriptFilePath $whatIfRunner -TempDir $tempRoot
        $expectedNonExistent = Join-Path (Resolve-Path -LiteralPath $psBaseDir).ProviderPath "no-existe-rel"
        $whatIfRelOk = ($whatIfRes.ExitCode -eq 0) -and
                       (-not (Test-Path -LiteralPath (Join-Path $psBaseDir "no-existe-rel"))) -and
                       (-not (Test-Path -LiteralPath (Join-Path $procBaseDir "no-existe-rel"))) -and
                       ($whatIfRes.Combined.IndexOf($expectedNonExistent, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
        Assert-Check "Backup-Database.ps1 -WhatIf resolves nonexistent relative path against `$PWD.Path without creating dirs" $whatIfRelOk `
            $(if ($whatIfRelOk) { "Resolvio '$expectedNonExistent' en -WhatIf sin crear directorios en disco" } else { "Fallo en -WhatIf relativo: exit=$($whatIfRes.ExitCode), out=$($whatIfRes.Combined)" })

        # Prefijo de proveedor FileSystem:: y Microsoft.PowerShell.Core\FileSystem:: en -LogPath y -BackupDirectory
        $provBackupDir = Join-Path $tempRoot "provider_prefix_backups"
        New-Item -ItemType Directory -Path $provBackupDir -Force | Out-Null
        $provLogFile = Join-Path $tempRoot "provider_logs\gym-provider.log"
        $provArgsLog = Join-Path $tempRoot "provider_sqlcmd_args.log"
        $provRunner  = Join-Path $tempRoot "run_provider_prefix.ps1"
        $provRunnerBody = @"
`$env:FAKE_SQLCMD_LOG = '$provArgsLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
& '$backupPs1Path' -BackupDirectory 'Microsoft.PowerShell.Core\FileSystem::$provBackupDir' -LogPath 'FileSystem::$provLogFile' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $provRunner -Value $provRunnerBody -Encoding UTF8
        $provRes = Invoke-IsolatedPsScript -ScriptFilePath $provRunner -TempDir $tempRoot
        $provRecordedArgs = if (Test-Path -LiteralPath $provArgsLog) { @(Get-Content -LiteralPath $provArgsLog) } else { @() }
        $provFolderLine = $provRecordedArgs | Where-Object { $_ -like "BackupFolder=*" } | Select-Object -First 1
        $provPassedFolder = if ($provFolderLine) { $provFolderLine.Substring("BackupFolder=".Length).Trim('"') } else { "" }
        $expectedProvDir = (Resolve-Path -LiteralPath $provBackupDir).ProviderPath
        $provLogExists = Test-Path -LiteralPath $provLogFile -PathType Leaf
        $provLogContent = if ($provLogExists) { Get-Content -LiteralPath $provLogFile -Raw } else { "" }
        $provPrefixOk = ($provRes.ExitCode -eq 0) -and
                        $provPassedFolder.Equals($expectedProvDir, [System.StringComparison]::OrdinalIgnoreCase) -and
                        (-not ($provPassedFolder -match 'FileSystem::')) -and
                        $provLogExists -and
                        ($provLogContent -match '\[INFO\]')
        Assert-Check "Backup-Database.ps1 accepts FileSystem:: provider-prefixed -LogPath and -BackupDirectory" $provPrefixOk `
            $(if ($provPrefixOk) { "Acepto prefijos FileSystem:: en -BackupDirectory y -LogPath, paso '$provPassedFolder' limpio a sqlcmd y escribio bitacora" } else { "Fallo con prefijo FileSystem::: exit=$($provRes.ExitCode), folder='$provPassedFolder', expected='$expectedProvDir', logExists=$provLogExists, out=$($provRes.Combined)" })

        # Proveedor no-FileSystem (Env:\) rechazado de forma cerrada
        $nonFsRunner = Join-Path $tempRoot "run_non_fs_provider.ps1"
        $nonFsBody = @"
& '$backupPs1Path' -BackupDirectory '$provBackupDir' -LogPath 'Env:\TEMP' -WhatIf
"@
        Set-Content -LiteralPath $nonFsRunner -Value $nonFsBody -Encoding UTF8
        $nonFsRes = Invoke-IsolatedPsScript -ScriptFilePath $nonFsRunner -TempDir $tempRoot
        $nonFsRejected = ($nonFsRes.ExitCode -ne 0) -and ($nonFsRes.Combined -match 'FileSystem')
        Assert-Check "Backup-Database.ps1 rejects non-FileSystem provider path closed" $nonFsRejected `
            $(if ($nonFsRejected) { "Rechazo ruta con proveedor ajeno (Env:\) de forma cerrada" } else { "No rechazo proveedor Env:\: exit=$($nonFsRes.ExitCode), out=$($nonFsRes.Combined)" })

        # Issue #32: Rutas relativas sin proveedor desde proveedor no-FileSystem (HKLM:\SOFTWARE) se resuelven contra CurrentFileSystemLocation
        $hklmPsTarget   = Join-Path $psBaseDir "rel-backups-hklm"
        $hklmProcTarget = Join-Path $procBaseDir "rel-backups-hklm"
        New-Item -ItemType Directory -Path $hklmPsTarget -Force | Out-Null
        New-Item -ItemType Directory -Path $hklmProcTarget -Force | Out-Null
        $hklmPsOld   = Join-Path $hklmPsTarget "SistemaGimnasio_Full_20250101_000000_hklm0001.bak"
        $hklmProcOld = Join-Path $hklmProcTarget "SistemaGimnasio_Full_20250101_000000_hklm0002.bak"
        Set-Content -LiteralPath $hklmPsOld -Value "old-hklm-ps-backup"
        Set-Content -LiteralPath $hklmProcOld -Value "old-hklm-proc-decoy"
        (Get-Item -LiteralPath $hklmPsOld).LastWriteTime   = (Get-Date).AddDays(-30)
        (Get-Item -LiteralPath $hklmProcOld).LastWriteTime = (Get-Date).AddDays(-30)

        $hklmArgsLog = Join-Path $tempRoot "hklm_rel_sqlcmd_args.log"
        $hklmRunner  = Join-Path $tempRoot "run_hklm_relative_paths.ps1"
        $hklmRunnerBody = @"
`$env:FAKE_SQLCMD_LOG = '$hklmArgsLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
[System.Environment]::CurrentDirectory = '$procBaseDir'
Set-Location -LiteralPath '$psBaseDir'
Set-Location -LiteralPath 'HKLM:\SOFTWARE'
& '$backupPs1Path' -BackupDirectory '.\rel-backups-hklm' -LogPath '.\hklm-backup.log' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $hklmRunner -Value $hklmRunnerBody -Encoding UTF8
        $hklmRes = Invoke-IsolatedPsScript -ScriptFilePath $hklmRunner -TempDir $tempRoot

        $hklmRecordedArgs = if (Test-Path -LiteralPath $hklmArgsLog) { @(Get-Content -LiteralPath $hklmArgsLog) } else { @() }
        $hklmFolderLine = $hklmRecordedArgs | Where-Object { $_ -like "BackupFolder=*" } | Select-Object -First 1
        $hklmPassedFolder = if ($hklmFolderLine) { $hklmFolderLine.Substring("BackupFolder=".Length).Trim('"') } else { "" }
        $expectedHklmTarget = (Resolve-Path -LiteralPath $hklmPsTarget).ProviderPath
        $hklmPsLogPath = Join-Path $psBaseDir "hklm-backup.log"
        $hklmProcLogPath = Join-Path $procBaseDir "hklm-backup.log"
        $hklmPsLogContent = if (Test-Path -LiteralPath $hklmPsLogPath -PathType Leaf) { Get-Content -LiteralPath $hklmPsLogPath -Raw } else { "" }

        $hklmRelOk = ($hklmRes.ExitCode -eq 0) -and
                     $hklmPassedFolder.Equals($expectedHklmTarget, [System.StringComparison]::OrdinalIgnoreCase) -and
                     (Test-Path -LiteralPath (Join-Path $hklmPsTarget "SistemaGimnasio_Full_20991231_235959_test0001.bak")) -and
                     (-not (Test-Path -LiteralPath (Join-Path $hklmProcTarget "SistemaGimnasio_Full_20991231_235959_test0001.bak"))) -and
                     (-not (Test-Path -LiteralPath $hklmPsOld)) -and
                     (Test-Path -LiteralPath $hklmProcOld) -and
                     (Test-Path -LiteralPath $hklmPsLogPath -PathType Leaf) -and
                     (-not (Test-Path -LiteralPath $hklmProcLogPath)) -and
                     ($hklmPsLogContent -match '\[INFO\]')
        Assert-Check "Backup-Database.ps1 resolves relative paths against CurrentFileSystemLocation when session is in HKLM:" $hklmRelOk `
            $(if ($hklmRelOk) { "Desde HKLM:\SOFTWARE resolvio -BackupDirectory y -LogPath relativos contra CurrentFileSystemLocation ('$expectedHklmTarget') sin tocar CurrentDirectory" } else { "Fallo desde HKLM:\SOFTWARE: exit=$($hklmRes.ExitCode), folder='$hklmPassedFolder', esperado='$expectedHklmTarget', logExists=$(Test-Path -LiteralPath $hklmPsLogPath), out=$($hklmRes.Combined)" })

        # Issue #32: Prefijo FileSystem:: (relativo y absoluto) desde HKLM:\SOFTWARE se conserva funcionando
        $hklmFsPrefixTarget = Join-Path $psBaseDir "rel-fs-prefix-hklm"
        $hklmFsPrefixLog    = Join-Path $tempRoot "hklm_fs_prefix_logs\fs-prefix.log"
        $hklmFsPrefixArgs   = Join-Path $tempRoot "hklm_fs_prefix_sqlcmd_args.log"
        $hklmFsPrefixRunner = Join-Path $tempRoot "run_hklm_fs_prefix.ps1"
        $hklmFsPrefixBody = @"
`$env:FAKE_SQLCMD_LOG = '$hklmFsPrefixArgs'
`$env:FAKE_SQLCMD_MODE = 'ok'
[System.Environment]::CurrentDirectory = '$procBaseDir'
Set-Location -LiteralPath '$psBaseDir'
Set-Location -LiteralPath 'HKLM:\SOFTWARE'
& '$backupPs1Path' -BackupDirectory 'FileSystem::.\rel-fs-prefix-hklm' -LogPath 'Microsoft.PowerShell.Core\FileSystem::$hklmFsPrefixLog' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $hklmFsPrefixRunner -Value $hklmFsPrefixBody -Encoding UTF8
        $hklmFsPrefixRes = Invoke-IsolatedPsScript -ScriptFilePath $hklmFsPrefixRunner -TempDir $tempRoot

        $hklmFsRecordedArgs = if (Test-Path -LiteralPath $hklmFsPrefixArgs) { @(Get-Content -LiteralPath $hklmFsPrefixArgs) } else { @() }
        $hklmFsFolderLine = $hklmFsRecordedArgs | Where-Object { $_ -like "BackupFolder=*" } | Select-Object -First 1
        $hklmFsPassedFolder = if ($hklmFsFolderLine) { $hklmFsFolderLine.Substring("BackupFolder=".Length).Trim('"') } else { "" }
        $expectedHklmFsTarget = Join-Path (Resolve-Path -LiteralPath $psBaseDir).ProviderPath "rel-fs-prefix-hklm"
        $hklmFsLogContent = if (Test-Path -LiteralPath $hklmFsPrefixLog -PathType Leaf) { Get-Content -LiteralPath $hklmFsPrefixLog -Raw } else { "" }

        $hklmFsPrefixOk = ($hklmFsPrefixRes.ExitCode -eq 0) -and
                          $hklmFsPassedFolder.Equals($expectedHklmFsTarget, [System.StringComparison]::OrdinalIgnoreCase) -and
                          (-not ($hklmFsPassedFolder -match 'FileSystem::')) -and
                          (Test-Path -LiteralPath (Join-Path $hklmFsPrefixTarget "SistemaGimnasio_Full_20991231_235959_test0001.bak")) -and
                          (-not (Test-Path -LiteralPath (Join-Path $procBaseDir "rel-fs-prefix-hklm"))) -and
                          ($hklmFsLogContent -match '\[INFO\]')
        Assert-Check "Backup-Database.ps1 keeps FileSystem:: support (relative and absolute) when session is in HKLM:" $hklmFsPrefixOk `
            $(if ($hklmFsPrefixOk) { "Desde HKLM:\SOFTWARE acepto FileSystem::.\rel-fs-prefix-hklm y Microsoft.PowerShell.Core\FileSystem:: en -LogPath" } else { "Fallo FileSystem:: desde HKLM:: exit=$($hklmFsPrefixRes.ExitCode), folder='$hklmFsPassedFolder', esperado='$expectedHklmFsTarget', out=$($hklmFsPrefixRes.Combined)" })

        # Issue #32: Proveedores ajenos explicitos (HKLM:\ y Registry::) siguen rechazados incluso estando en HKLM:\SOFTWARE
        $hklmExplicitRunner = Join-Path $tempRoot "run_hklm_explicit_reject.ps1"
        $hklmExplicitBody = @"
Set-Location -LiteralPath 'HKLM:\SOFTWARE'
& '$backupPs1Path' -BackupDirectory 'HKLM:\SOFTWARE' -WhatIf
"@
        Set-Content -LiteralPath $hklmExplicitRunner -Value $hklmExplicitBody -Encoding UTF8
        $hklmExplicitRes = Invoke-IsolatedPsScript -ScriptFilePath $hklmExplicitRunner -TempDir $tempRoot

        $regProvRunner = Join-Path $tempRoot "run_registry_provider_reject.ps1"
        $regProvBody = @"
Set-Location -LiteralPath 'HKLM:\SOFTWARE'
& '$backupPs1Path' -BackupDirectory '$provBackupDir' -LogPath 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE' -WhatIf
"@
        Set-Content -LiteralPath $regProvRunner -Value $regProvBody -Encoding UTF8
        $regProvRes = Invoke-IsolatedPsScript -ScriptFilePath $regProvRunner -TempDir $tempRoot

        $explicitNonFsRejected = ($hklmExplicitRes.ExitCode -ne 0) -and ($hklmExplicitRes.Combined -match 'FileSystem') -and
                                 ($regProvRes.ExitCode -ne 0) -and ($regProvRes.Combined -match 'FileSystem')
        Assert-Check "Backup-Database.ps1 still rejects explicit non-FileSystem providers (HKLM:\, Registry::) from HKLM:" $explicitNonFsRejected `
            $(if ($explicitNonFsRejected) { "Rechazo de forma cerrada HKLM:\SOFTWARE y Registry::HKEY_LOCAL_MACHINE\SOFTWARE desde sesion en HKLM:" } else { "No rechazo proveedor explicito: hklmExit=$($hklmExplicitRes.ExitCode), regExit=$($regProvRes.ExitCode), hklmOut=$($hklmExplicitRes.Combined), regOut=$($regProvRes.Combined)" })

        # Issue #32 (Sol r1): PSDrive con raiz personalizada (Gym: -> GymDriveRoot) + '\Backups' resuelve contra la raiz del PSDrive
        $gymDriveRoot = Join-Path $tempRoot "GymDriveRoot"
        $gymOpsDir    = Join-Path $gymDriveRoot "Ops"
        $gymBackups   = Join-Path $gymDriveRoot "Backups"
        New-Item -ItemType Directory -Path $gymOpsDir -Force | Out-Null
        New-Item -ItemType Directory -Path $gymBackups -Force | Out-Null
        $gymOldBak = Join-Path $gymBackups "SistemaGimnasio_Full_20250101_000000_gym00001.bak"
        Set-Content -LiteralPath $gymOldBak -Value "old-gym-psdrive-backup"
        (Get-Item -LiteralPath $gymOldBak).LastWriteTime = (Get-Date).AddDays(-30)

        $gymArgsLog = Join-Path $tempRoot "gym_psdrive_sqlcmd_args.log"
        $gymRunner  = Join-Path $tempRoot "run_gym_psdrive_root_rel.ps1"
        $gymRunnerBody = @"
`$env:FAKE_SQLCMD_LOG = '$gymArgsLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
New-PSDrive -Name 'Gym' -PSProvider FileSystem -Root '$gymDriveRoot' | Out-Null
Set-Location -LiteralPath 'Gym:\Ops'
& '$backupPs1Path' -BackupDirectory '\Backups' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $gymRunner -Value $gymRunnerBody -Encoding UTF8
        $gymRes = Invoke-IsolatedPsScript -ScriptFilePath $gymRunner -TempDir $tempRoot

        $gymRecordedArgs = if (Test-Path -LiteralPath $gymArgsLog) { @(Get-Content -LiteralPath $gymArgsLog) } else { @() }
        $gymFolderLine = $gymRecordedArgs | Where-Object { $_ -like "BackupFolder=*" } | Select-Object -First 1
        $gymPassedFolder = if ($gymFolderLine) { $gymFolderLine.Substring("BackupFolder=".Length).Trim('"') } else { "" }
        $expectedGymBackups = (Resolve-Path -LiteralPath $gymBackups).ProviderPath

        $gymPsDriveOk = ($gymRes.ExitCode -eq 0) -and
                        $gymPassedFolder.Equals($expectedGymBackups, [System.StringComparison]::OrdinalIgnoreCase) -and
                        (Test-Path -LiteralPath (Join-Path $gymBackups "SistemaGimnasio_Full_20991231_235959_test0001.bak")) -and
                        (-not (Test-Path -LiteralPath $gymOldBak))
        Assert-Check "Backup-Database.ps1 resolves '\Backups' against custom PSDrive root (Gym:)" $gymPsDriveOk `
            $(if ($gymPsDriveOk) { "Desde Gym:\Ops resolvio '\Backups' a '$expectedGymBackups' y aplico retencion en la raiz del PSDrive" } else { "Fallo con PSDrive personalizado Gym:: exit=$($gymRes.ExitCode), folder='$gymPassedFolder', esperado='$expectedGymBackups', out=$($gymRes.Combined)" })

        # Issue #32 (Sol r1): Expansion de '~' en -BackupDirectory ('~\Backups') y -SqlcmdPath ('~\bin\sqlcmd.exe')
        $tildeFakeHome = Join-Path $tempRoot "TildeHome"
        $tildeBackups  = Join-Path $tildeFakeHome "Backups"
        $tildeBinDir   = Join-Path $tildeFakeHome "bin"
        $tildeOpsDir   = Join-Path $tempRoot "OpsWorkdir"
        New-Item -ItemType Directory -Path $tildeBackups -Force | Out-Null
        New-Item -ItemType Directory -Path $tildeBinDir -Force | Out-Null
        New-Item -ItemType Directory -Path $tildeOpsDir -Force | Out-Null
        Copy-Item -LiteralPath $fakeSqlcmdExe -Destination (Join-Path $tildeBinDir "sqlcmd.exe") -Force
        $tildeOldBak = Join-Path $tildeBackups "SistemaGimnasio_Full_20250101_000000_tild0001.bak"
        Set-Content -LiteralPath $tildeOldBak -Value "old-tilde-backup"
        (Get-Item -LiteralPath $tildeOldBak).LastWriteTime = (Get-Date).AddDays(-30)

        $tildeArgsLog = Join-Path $tempRoot "tilde_sqlcmd_args.log"
        $tildeRunner  = Join-Path $tempRoot "run_tilde_paths.ps1"
        $tildeRunnerBody = @"
`$env:FAKE_SQLCMD_LOG = '$tildeArgsLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
(Get-PSProvider -PSProvider FileSystem).Home = '$tildeFakeHome'
Set-Location -LiteralPath '$tildeOpsDir'
& '$backupPs1Path' -BackupDirectory '~\Backups' -RetentionDays 14 -SqlcmdPath '~\bin\sqlcmd.exe'
"@
        Set-Content -LiteralPath $tildeRunner -Value $tildeRunnerBody -Encoding UTF8
        $tildeRes = Invoke-IsolatedPsScript -ScriptFilePath $tildeRunner -TempDir $tempRoot

        $tildeRecordedArgs = if (Test-Path -LiteralPath $tildeArgsLog) { @(Get-Content -LiteralPath $tildeArgsLog) } else { @() }
        $tildeFolderLine = $tildeRecordedArgs | Where-Object { $_ -like "BackupFolder=*" } | Select-Object -First 1
        $tildePassedFolder = if ($tildeFolderLine) { $tildeFolderLine.Substring("BackupFolder=".Length).Trim('"') } else { "" }
        $expectedTildeBackups = (Resolve-Path -LiteralPath $tildeBackups).ProviderPath

        $tildeOk = ($tildeRes.ExitCode -eq 0) -and
                   $tildePassedFolder.Equals($expectedTildeBackups, [System.StringComparison]::OrdinalIgnoreCase) -and
                   (Test-Path -LiteralPath (Join-Path $tildeBackups "SistemaGimnasio_Full_20991231_235959_test0001.bak")) -and
                   (-not (Test-Path -LiteralPath $tildeOldBak)) -and
                   (-not (Test-Path -LiteralPath (Join-Path $tildeOpsDir "~")))
        Assert-Check "Backup-Database.ps1 expands '~' in -BackupDirectory ('~\Backups') and -SqlcmdPath ('~\bin\sqlcmd.exe')" $tildeOk `
            $(if ($tildeOk) { "Resolvio '~\Backups' a '$expectedTildeBackups' y ejecuto '~\bin\sqlcmd.exe' bajo el perfil sin crear directorio '~' literal" } else { "Fallo con rutas '~': exit=$($tildeRes.ExitCode), folder='$tildePassedFolder', esperado='$expectedTildeBackups', literalTildeExists=$(Test-Path -LiteralPath (Join-Path $tildeOpsDir '~')), out=$($tildeRes.Combined)" })

        # =========================================================
        # Test 3: -RequireRestrictedAcl falla cerrado si Get-Acl falla (Bloqueante 3)
        # =========================================================
        Write-Host "`n--- Test 3: Fallo cerrado en inspeccion ACL NTFS ---" -ForegroundColor Yellow

        $aclTestDir = Join-Path $tempRoot "acl_test_dir"
        New-Item -ItemType Directory -Path $aclTestDir -Force | Out-Null
        $aclOldBak = Join-Path $aclTestDir "SistemaGimnasio_Full_20250101_000000_acl00001.bak"
        Set-Content -LiteralPath $aclOldBak -Value "old-acl-backup"
        (Get-Item -LiteralPath $aclOldBak).LastWriteTime = (Get-Date).AddDays(-30)

        # 3a. Get-Acl lanza excepcion con -RequireRestrictedAcl
        $aclErrLog = Join-Path $tempRoot "acl_err_sqlcmd.log"
        $aclThrowRunner = Join-Path $tempRoot "run_acl_throw.ps1"
        $aclThrowBody = @"
`$env:FAKE_SQLCMD_LOG = '$aclErrLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
function Get-Acl { [CmdletBinding()] param([string]`$LiteralPath) throw 'Acceso denegado simulado al leer ACL NTFS' }
& '$backupPs1Path' -BackupDirectory '$aclTestDir' -RequireRestrictedAcl -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $aclThrowRunner -Value $aclThrowBody -Encoding UTF8
        $aclThrowRes = Invoke-IsolatedPsScript -ScriptFilePath $aclThrowRunner -TempDir $tempRoot
        $aclThrowOk = ($aclThrowRes.ExitCode -ne 0) -and
                      (-not ($aclThrowRes.Combined -match '\[ACL OK\]')) -and
                      ($aclThrowRes.Combined -match 'ERROR DE SEGURIDAD DE DESTINO') -and
                      (-not (Test-Path -LiteralPath $aclErrLog)) -and
                      (Test-Path -LiteralPath $aclOldBak)
        Assert-Check "RequireRestrictedAcl fails closed before backup when Get-Acl throws" $aclThrowOk `
            $(if ($aclThrowOk) { "Aborto antes de sqlcmd sin emitir [ACL OK] y conservo copias previas" } else { "Fallo: exit=$($aclThrowRes.ExitCode), sqlcmdRan=$(Test-Path -LiteralPath $aclErrLog), out=$($aclThrowRes.Combined)" })

        # 3b. Get-Acl devuelve $null con -RequireRestrictedAcl
        $aclNullLog = Join-Path $tempRoot "acl_null_sqlcmd.log"
        $aclNullRunner = Join-Path $tempRoot "run_acl_null.ps1"
        $aclNullBody = @"
`$env:FAKE_SQLCMD_LOG = '$aclNullLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
function Get-Acl { [CmdletBinding()] param([string]`$LiteralPath) return `$null }
& '$backupPs1Path' -BackupDirectory '$aclTestDir' -RequireRestrictedAcl -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $aclNullRunner -Value $aclNullBody -Encoding UTF8
        $aclNullRes = Invoke-IsolatedPsScript -ScriptFilePath $aclNullRunner -TempDir $tempRoot
        $aclNullOk = ($aclNullRes.ExitCode -ne 0) -and
                     (-not ($aclNullRes.Combined -match '\[ACL OK\]')) -and
                     (-not (Test-Path -LiteralPath $aclNullLog))
        Assert-Check "RequireRestrictedAcl fails closed before backup when Get-Acl returns null" $aclNullOk `
            $(if ($aclNullOk) { "Aborto antes de sqlcmd cuando Get-Acl devolvio null sin emitir [ACL OK]" } else { "Fallo con Get-Acl null: exit=$($aclNullRes.ExitCode), out=$($aclNullRes.Combined)" })

        # 3c. Get-Acl lanza excepcion sin -RequireRestrictedAcl (no debe imprimir [ACL OK])
        $aclWarnRunner = Join-Path $tempRoot "run_acl_warn.ps1"
        $aclWarnBody = @"
function Get-Acl { [CmdletBinding()] param([string]`$LiteralPath) throw 'Error simulado al leer ACL' }
& '$backupPs1Path' -BackupDirectory '$aclTestDir' -WhatIf
"@
        Set-Content -LiteralPath $aclWarnRunner -Value $aclWarnBody -Encoding UTF8
        $aclWarnRes = Invoke-IsolatedPsScript -ScriptFilePath $aclWarnRunner -TempDir $tempRoot
        $aclWarnOk = ($aclWarnRes.ExitCode -eq 0) -and
                     (-not ($aclWarnRes.Combined -match '\[ACL OK\]')) -and
                     ($aclWarnRes.Combined -match 'No se pudo inspeccionar la ACL NTFS')
        Assert-Check "Get-Acl failure without -RequireRestrictedAcl warns and never prints [ACL OK]" $aclWarnOk `
            $(if ($aclWarnOk) { "Emitio advertencia sin imprimir falso [ACL OK]" } else { "Fallo: exit=$($aclWarnRes.ExitCode), out=$($aclWarnRes.Combined)" })

        # 3d. ACL con permiso Allow amplio (Everyone) falla cerrado con -RequireRestrictedAcl
        $aclBroadLog = Join-Path $tempRoot "acl_broad_sqlcmd.log"
        $aclBroadRunner = Join-Path $tempRoot "run_acl_broad.ps1"
        $aclBroadBody = @"
`$env:FAKE_SQLCMD_LOG = '$aclBroadLog'
`$env:FAKE_SQLCMD_MODE = 'ok'
function Get-Acl {
    [CmdletBinding()]
    param([string]`$LiteralPath)
    `$rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        (New-Object System.Security.Principal.SecurityIdentifier('S-1-1-0')),
        [System.Security.AccessControl.FileSystemRights]::ReadAndExecute,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
    return [PSCustomObject]@{ Access = @(`$rule) }
}
& '$backupPs1Path' -BackupDirectory '$aclTestDir' -RequireRestrictedAcl -SqlcmdPath '$fakeSqlcmdExe'
"@
        Set-Content -LiteralPath $aclBroadRunner -Value $aclBroadBody -Encoding UTF8
        $aclBroadRes = Invoke-IsolatedPsScript -ScriptFilePath $aclBroadRunner -TempDir $tempRoot
        $aclBroadOk = ($aclBroadRes.ExitCode -ne 0) -and
                      (-not (Test-Path -LiteralPath $aclBroadLog)) -and
                      ($aclBroadRes.Combined -match 'Everyone \(S-1-1-0\)')
        Assert-Check "RequireRestrictedAcl aborts before backup when Everyone Allow ACE exists" $aclBroadOk `
            $(if ($aclBroadOk) { "Detecto Everyone (S-1-1-0) y aborto antes de ejecutar sqlcmd" } else { "Fallo con ACL amplia: exit=$($aclBroadRes.ExitCode), out=$($aclBroadRes.Combined)" })

        # =========================================================
        # Test 4: Alerta exacta ante fallo en retencion parcial, inventario fallido y fallo previo
        # =========================================================
        Write-Host "`n--- Test 4: Reporte exacto de retencion parcial (copia bloqueada), inventario fallido y fallo previo ---" -ForegroundColor Yellow

        $retDir = Join-Path $tempRoot "partial_retention_dir"
        New-Item -ItemType Directory -Path $retDir -Force | Out-Null
        $oldUnlocked = Join-Path $retDir "SistemaGimnasio_Full_20250101_000000_00000001.bak"
        $oldLocked   = Join-Path $retDir "SistemaGimnasio_Full_20250102_000000_00000002.bak"
        $recentKept  = Join-Path $retDir "SistemaGimnasio_Full_20990101_000000_00000003.bak"
        Set-Content -LiteralPath $oldUnlocked -Value "old-unlocked-backup"
        Set-Content -LiteralPath $oldLocked   -Value "old-locked-backup"
        Set-Content -LiteralPath $recentKept  -Value "recent-backup"
        (Get-Item -LiteralPath $oldUnlocked).LastWriteTime = (Get-Date).AddDays(-30)
        (Get-Item -LiteralPath $oldLocked).LastWriteTime   = (Get-Date).AddDays(-29)
        (Get-Item -LiteralPath $recentKept).LastWriteTime  = (Get-Date).AddDays(-1)

        $alertOutFile = Join-Path $tempRoot "captured_alert_partial.txt"
        $alertScript  = Join-Path $tempRoot "capture-alert.ps1"
        $alertScriptBody = @"
param(
    [string]`$Subject,
    [string]`$Message,
    [string]`$ServerInstance,
    [string]`$DatabaseName,
    [string]`$TimestampUtc
)
Set-Content -LiteralPath '$alertOutFile' -Value ("SUBJECT: " + `$Subject + "`r`n" + `$Message) -Encoding UTF8
"@
        Set-Content -LiteralPath $alertScript -Value $alertScriptBody -Encoding UTF8

        $partialLogFile = Join-Path $tempRoot "partial_backup.log"
        $partialRunner  = Join-Path $tempRoot "run_partial_retention.ps1"
        $partialRunnerBody = @"
`$env:FAKE_SQLCMD_LOG = '$(Join-Path $tempRoot "partial_sqlcmd.log")'
`$env:FAKE_SQLCMD_MODE = 'ok'
& '$backupPs1Path' -BackupDirectory '$retDir' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe' -AlertScriptPath '$alertScript' -LogPath '$partialLogFile'
"@
        Set-Content -LiteralPath $partialRunner -Value $partialRunnerBody -Encoding UTF8

        $lockStream = [System.IO.File]::Open($oldLocked, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $partialRes = Invoke-IsolatedPsScript -ScriptFilePath $partialRunner -TempDir $tempRoot
        } finally {
            $lockStream.Close()
            $lockStream.Dispose()
        }

        $alertText = if (Test-Path -LiteralPath $alertOutFile) { Get-Content -LiteralPath $alertOutFile -Raw } else { "" }
        $logText   = if (Test-Path -LiteralPath $partialLogFile) { Get-Content -LiteralPath $partialLogFile -Raw } else { "" }

        $unlockedDeleted  = -not (Test-Path -LiteralPath $oldUnlocked)
        $lockedPreserved  = Test-Path -LiteralPath $oldLocked
        $recentPreserved  = Test-Path -LiteralPath $recentKept
        $newBackupExists  = Test-Path -LiteralPath (Join-Path $retDir "SistemaGimnasio_Full_20991231_235959_test0001.bak")

        $noFalseIntactClaim = (-not ($partialRes.Combined -match 'se conservaron intactas|se conservaron sin cambios')) -and
                              (-not ($alertText -match 'se conservaron intactas|se conservaron sin cambios')) -and
                              (-not ($logText -match 'se conservaron intactas|se conservaron sin cambios'))

        $reportsExactDelta = ($alertText -match 'Retencion aplicada parcialmente') -and
                             ($alertText -match 'SistemaGimnasio_Full_20250101_000000_00000001\.bak') -and
                             ($alertText -match 'SistemaGimnasio_Full_20250102_000000_00000002\.bak') -and
                             ($alertText -match 'SistemaGimnasio_Full_20990101_000000_00000003\.bak') -and
                             ($alertText -match 'SistemaGimnasio_Full_20991231_235959_test0001\.bak') -and
                             ($partialRes.Combined -match 'Retencion aplicada parcialmente')

        $partialAllOk = ($partialRes.ExitCode -ne 0) -and $unlockedDeleted -and $lockedPreserved -and $recentPreserved -and $newBackupExists -and $noFalseIntactClaim -and $reportsExactDelta
        Assert-Check "Partial retention failure reports exact deleted, failed, and remaining backups" $partialAllOk `
            $(if ($partialAllOk) { "Informo retencion parcial con archivo borrado, archivo bloqueado y copias conservadas en disco sin afirmar falsamente que todas quedaron intactas" } else { "Fallo en retencion parcial: exit=$($partialRes.ExitCode), unlockedDel=$unlockedDeleted, lockedPres=$lockedPreserved, noFalse=$noFalseIntactClaim, exact=$reportsExactDelta, alert='$alertText'" })

        # 4b. Si el listado de inventario falla tras eliminacion parcial, informa "inventario no verificado" en vez de "(0)"
        $invFailDir = Join-Path $tempRoot "inventory_fail_dir"
        New-Item -ItemType Directory -Path $invFailDir -Force | Out-Null
        $invOldUnlocked = Join-Path $invFailDir "SistemaGimnasio_Full_20250101_000000_inv00001.bak"
        $invOldLocked   = Join-Path $invFailDir "SistemaGimnasio_Full_20250102_000000_inv00002.bak"
        Set-Content -LiteralPath $invOldUnlocked -Value "old-inv-unlocked"
        Set-Content -LiteralPath $invOldLocked   -Value "old-inv-locked"
        (Get-Item -LiteralPath $invOldUnlocked).LastWriteTime = (Get-Date).AddDays(-30)
        (Get-Item -LiteralPath $invOldLocked).LastWriteTime   = (Get-Date).AddDays(-29)

        $invAlertFile = Join-Path $tempRoot "captured_alert_invfail.txt"
        $invAlertScript = Join-Path $tempRoot "capture-alert-invfail.ps1"
        Set-Content -LiteralPath $invAlertScript -Value $alertScriptBody.Replace($alertOutFile, $invAlertFile) -Encoding UTF8

        $invFailRunner = Join-Path $tempRoot "run_inventory_fail.ps1"
        $invFailBody = @"
`$env:FAKE_SQLCMD_LOG = '$(Join-Path $tempRoot "invfail_sqlcmd.log")'
`$env:FAKE_SQLCMD_MODE = 'ok'
`$script:gciCallCount = 0
function Get-ChildItem {
    [CmdletBinding()]
    param(
        [string]`$LiteralPath,
        [string]`$Filter,
        [switch]`$File
    )
    `$script:gciCallCount++
    if (`$script:gciCallCount -ge 2) {
        throw 'Error simulado al listar inventario tras retencion parcial'
    }
    return Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath `$LiteralPath -Filter `$Filter -File:`$File
}
& '$backupPs1Path' -BackupDirectory '$invFailDir' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe' -AlertScriptPath '$invAlertScript'
"@
        Set-Content -LiteralPath $invFailRunner -Value $invFailBody -Encoding UTF8

        $invLockStream = [System.IO.File]::Open($invOldLocked, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $invFailRes = Invoke-IsolatedPsScript -ScriptFilePath $invFailRunner -TempDir $tempRoot
        } finally {
            $invLockStream.Close()
            $invLockStream.Dispose()
        }

        $invAlertText = if (Test-Path -LiteralPath $invAlertFile) { Get-Content -LiteralPath $invAlertFile -Raw } else { "" }
        $invFailOk = ($invFailRes.ExitCode -ne 0) -and
                     ($invAlertText -match 'inventario no verificado') -and
                     (-not ($invAlertText -match 'Copias conservadas en disco \(0\)')) -and
                     ($invFailRes.Combined -match 'inventario no verificado')
        Assert-Check "Inventory listing error after partial deletion reports 'inventario no verificado' instead of '(0)'" $invFailOk `
            $(if ($invFailOk) { "Informo 'inventario no verificado' al fallar el listado posterior en vez de reportar (0)" } else { "Fallo en inventario no verificado: exit=$($invFailRes.ExitCode), alert='$invAlertText'" })

        # 4c. Fallo previo a retencion (sqlcmd falla con codigo 1) conserva todas las copias
        $preFailDir = Join-Path $tempRoot "pre_retention_fail_dir"
        New-Item -ItemType Directory -Path $preFailDir -Force | Out-Null
        $preFailOld = Join-Path $preFailDir "SistemaGimnasio_Full_20250101_000000_prefail1.bak"
        Set-Content -LiteralPath $preFailOld -Value "old-pre-fail-backup"
        (Get-Item -LiteralPath $preFailOld).LastWriteTime = (Get-Date).AddDays(-30)

        $preAlertFile = Join-Path $tempRoot "captured_alert_prefail.txt"
        $preAlertScript = Join-Path $tempRoot "capture-alert-prefail.ps1"
        Set-Content -LiteralPath $preAlertScript -Value $alertScriptBody.Replace($alertOutFile, $preAlertFile) -Encoding UTF8

        $preFailRunner = Join-Path $tempRoot "run_prefail.ps1"
        $preFailRunnerBody = @"
`$env:FAKE_SQLCMD_LOG = '$(Join-Path $tempRoot "prefail_sqlcmd.log")'
`$env:FAKE_SQLCMD_MODE = 'fail'
& '$backupPs1Path' -BackupDirectory '$preFailDir' -RetentionDays 14 -SqlcmdPath '$fakeSqlcmdExe' -AlertScriptPath '$preAlertScript'
"@
        Set-Content -LiteralPath $preFailRunner -Value $preFailRunnerBody -Encoding UTF8
        $preFailRes = Invoke-IsolatedPsScript -ScriptFilePath $preFailRunner -TempDir $tempRoot
        $preAlertText = if (Test-Path -LiteralPath $preAlertFile) { Get-Content -LiteralPath $preAlertFile -Raw } else { "" }

        $preFailOk = ($preFailRes.ExitCode -ne 0) -and
                     (Test-Path -LiteralPath $preFailOld) -and
                     ($preAlertText -match 'No se aplico retencion; las copias anteriores se conservaron intactas')
        Assert-Check "Pre-retention sqlcmd failure preserves old backups and reports intact retention state" $preFailOk `
            $(if ($preFailOk) { "Fallo de sqlcmd conservo las copias antiguas y notifico que no se aplico retencion" } else { "Fallo en pre-retention: exit=$($preFailRes.ExitCode), preserved=$(Test-Path -LiteralPath $preFailOld), alert='$preAlertText'" })
    }

    # =========================================================
    # Test 5: Documentacion de permisos (Bloqueantes 2/4 r2) y alineacion CI.md
    # =========================================================
    Write-Host "`n--- Test 5: Permisos RESTORE VERIFYONLY, rl_GymAppRuntime y alineacion Docs/CI.md vs ci.yml ---" -ForegroundColor Yellow

    $opsText = Get-Content -LiteralPath $operationsMd -Raw
    $docsVerifyOnlyPerms = ($opsText -match 'db_backupoperator') -and
                           ($opsText -match 'RESTORE VERIFYONLY') -and
                           ($opsText -match 'CREATE DATABASE') -and
                           ($opsText -match '(?i)riesgo')
    Assert-Check "Docs/OPERATIONS.md documents CREATE DATABASE minimum and risk for RESTORE VERIFYONLY" $docsVerifyOnlyPerms `
        $(if ($docsVerifyOnlyPerms) { "Documenta que db_backupoperator no basta para RESTORE VERIFYONLY, precisa CREATE DATABASE y explica su riesgo y mitigaciones" } else { "Falta documentacion completa de CREATE DATABASE y su riesgo en Docs/OPERATIONS.md" })

    $masterUserBeforeGrant = ($opsText -match '(?s)USE\s+master;.*?CREATE\s+LOGIN\s+\[<DOMINIO_O_EQUIPO>\\<CuentaRespaldo>\]\s+FROM\s+WINDOWS;.*?CREATE\s+USER\s+\[<DOMINIO_O_EQUIPO>\\<CuentaRespaldo>\]\s+FOR\s+LOGIN\s+\[<DOMINIO_O_EQUIPO>\\<CuentaRespaldo>\];.*?GRANT\s+CREATE\s+DATABASE\s+TO\s+\[<DOMINIO_O_EQUIPO>\\<CuentaRespaldo>\];')
    Assert-Check "Docs/OPERATIONS.md creates user in master before GRANT CREATE DATABASE" $masterUserBeforeGrant `
        $(if ($masterUserBeforeGrant) { "Crea el usuario en master (CREATE USER ... FOR LOGIN) antes de GRANT CREATE DATABASE" } else { "Falta CREATE USER ... FOR LOGIN en master antes de GRANT CREATE DATABASE en Docs/OPERATIONS.md" })

    $referencesRuntimeRole = ($opsText -match 'rl_GymAppRuntime') -and
                             ($opsText -match 'Configure-SqlLeastPrivilege\.sql') -and
                             ($opsText -match '#30') -and
                             (-not ($opsText -match 'permanece en\s+`?db_datareader`?/?`?db_datawriter`?'))
    Assert-Check "Docs/OPERATIONS.md points reception to rl_GymAppRuntime and notes issue #30" $referencesRuntimeRole `
        $(if ($referencesRuntimeRole) { "Remite al rol granular rl_GymAppRuntime de DEPLOYMENT.md y advierte la deuda abierta en #30 para Configure-SqlLeastPrivilege.sql" } else { "Docs/OPERATIONS.md no remite correctamente a rl_GymAppRuntime o mantiene db_datareader/db_datawriter para recepcion" })

    $sqlHeaderPerms = ($backupSqlText -match 'db_backupoperator') -and ($backupSqlText -match 'CREATE DATABASE')
    Assert-Check "scripts/backup-database.sql header aligns with CREATE DATABASE requirement" $sqlHeaderPerms `
        $(if ($sqlHeaderPerms) { "Cabecera de backup-database.sql indica db_backupoperator + CREATE DATABASE para RESTORE VERIFYONLY" } else { "Cabecera de backup-database.sql no refleja el requisito de CREATE DATABASE" })

    $ciYmlText = Get-Content -LiteralPath $ciYmlPath -Raw
    $ciMdText  = Get-Content -LiteralPath $ciMdPath -Raw
    $workflowScripts = @([regex]::Matches($ciYmlText, '-File\s+(scripts/[A-Za-z0-9_\-\.]+\.ps1)') |
        ForEach-Object { $_.Groups[1].Value } |
        Select-Object -Unique)

    $expectedSuiteScripts = @(
        "scripts/verify-reproducibility.ps1",
        "scripts/test-phase2.ps1",
        "scripts/test-phase3.ps1",
        "scripts/test-phase4.ps1",
        "scripts/test-socios.ps1",
        "scripts/test-retiro-planes.ps1",
        "scripts/test-visitas.ps1",
        "scripts/test-ingresos-reportes.ps1",
        "scripts/test-operadores-auditoria.ps1",
        "scripts/test-backup.ps1"
    )
    $missingInWorkflow = @()
    foreach ($es in $expectedSuiteScripts) {
        if (-not ($workflowScripts -contains $es)) {
            $missingInWorkflow += $es
        }
    }

    $missingInCiDoc = @()
    foreach ($ws in $workflowScripts) {
        if (-not $ciMdText.Contains($ws)) {
            $missingInCiDoc += $ws
        }
    }
    $ciAligned = ($missingInWorkflow.Count -eq 0) -and ($missingInCiDoc.Count -eq 0)
    Assert-Check "Docs/CI.md lists every PowerShell test script run by .github/workflows/ci.yml" $ciAligned `
        $(if ($ciAligned) { "ci.yml y Docs/CI.md incluyen y alinean los $($workflowScripts.Count) scripts esperados ($($workflowScripts -join ', '))" } else { "Desalineacion CI: faltan en ci.yml=[$($missingInWorkflow -join ', ')], faltan en CI.md=[$($missingInCiDoc -join ', ')]" })
} catch {
    $errPos = if ($_.InvocationInfo) { $_.InvocationInfo.PositionMessage } else { "" }
    Assert-Check "Unhandled exception guard in test-backup.ps1" $false "Excepcion no controlada: $($_.Exception.Message) $errPos"
} finally {
    if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$minimumExpectedChecks = 32
if ($totalChecks -lt $minimumExpectedChecks) {
    Assert-Check "Minimum executed check count ($minimumExpectedChecks)" $false "Solo se ejecutaron $totalChecks comprobaciones (posible terminacion prematura)."
}

Write-Host "`n====================================================" -ForegroundColor Cyan
Write-Host " Backup Audit Tests Executed: $totalChecks (Passed: $passedChecks, Failed: $failedChecks)" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Backup Audit Tests Result: ALL CHECKS PASSED ($passedChecks/$totalChecks passed, 0 failures)" -ForegroundColor Green
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Backup Audit Tests Result: $failedChecks CHECK(S) FAILED ($passedChecks/$totalChecks passed, $failedChecks failures)" -ForegroundColor Red
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 1
}
