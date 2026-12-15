<#
.SYNOPSIS
    Pruebas automatizadas para scripts de respaldo, simulacro y alineacion CI (sin requerir SQL Server).
.DESCRIPTION
    Valida de forma reproducible y sin depender de una instancia activa de SQL Server:
    1. Expansion de variables sqlcmd en scripts/backup-database.sql y scripts/restore-drill.sql:
       - Con ruta valida, la validacion no se autosustituye ni aborta y alcanza BACKUP / RESTORE.
       - Con ruta vacia, espacios o sin sustitucion (modo no-sqlcmd), aborta de forma cerrada con RAISERROR y RETURN.
    2. Resolucion unica de rutas relativas en scripts/Backup-Database.ps1:
       - Con [Environment]::CurrentDirectory distinto de $PWD.Path, una ruta relativa se resuelve una vez
         contra $PWD.Path y se usa la misma ruta absoluta en sqlcmd, ACL y retencion (sin tocar CurrentDirectory).
       - Con -WhatIf y ruta relativa inexistente, no crea carpetas en ninguna ubicacion.
    3. Comportamiento fail-closed de -RequireRestrictedAcl cuando Get-Acl falla o devuelve ACL invalida/amplia:
       - Si Get-Acl lanza error o devuelve $null con -RequireRestrictedAcl, aborta antes de sqlcmd y nunca imprime [ACL OK].
       - Si Get-Acl falla sin -RequireRestrictedAcl, advierte y nunca imprime [ACL OK].
       - Si la ACL contiene permisos Allow amplios (Everyone), aborta antes de sqlcmd y conserva copias anteriores.
    4. Exactitud de alertas y salida ante fallo durante retencion parcial vs fallo previo a retencion:
       - Si la retencion borra una copia antigua y encuentra otra bloqueada, informa exactamente que se borro,
         cual fallo y que copias quedaron en disco (sin afirmar que todas quedaron intactas).
       - Si sqlcmd falla antes de retencion, conserva todas las copias antiguas e informa que no se aplico retencion.
    5. Alineacion documental:
       - Docs/OPERATIONS.md y scripts/backup-database.sql documentan el permiso real CREATE DATABASE para RESTORE VERIFYONLY y su riesgo.
       - Docs/CI.md incluye todos los scripts PowerShell ejecutados por .github/workflows/ci.yml (incluidos test-socios.ps1 y test-backup.ps1).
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

$ErrorActionPreference = "Continue"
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
    if ($Success) {
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
        $script:failedChecks++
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
    $afterGuard = $expanded.Substring($guardMatch.Index + $guardMatch.Length)
    $hasNextStep = ($afterGuard -match $NextExpectedStatementRegex)

    return [PSCustomObject]@{
        Parsed           = $true
        AssignedValue    = $assignedTrimmed
        SentinelValue    = $sentinelValue
        GuardAborts      = $aborts
        ReachesNextStep  = (-not $aborts) -and $hasNextStep
        RaiserrorMessage = $raiserrorMsg
        Diagnostic       = "Asignado='$assignedTrimmed', Centinela='$sentinelValue', Aborta=$aborts"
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
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdOut   = if ($null -eq $stdOut) { "" } else { $stdOut }
            StdErr   = if ($null -eq $stdErr) { "" } else { $stdErr }
            Combined = (if ($null -eq $stdOut) { "" } else { $stdOut }) + "`n" + (if ($null -eq $stdErr) { "" } else { $stdErr })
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
    # Test 1: Expansion de variables sqlcmd (Bloqueante 1)
    # =========================================================
    Write-Host "`n--- Test 1: Expansion sqlcmd en backup-database.sql y restore-drill.sql ---" -ForegroundColor Yellow

    $backupSqlText = Get-Content -LiteralPath $backupSqlPath -Raw
    $drillSqlText  = Get-Content -LiteralPath $drillSqlPath -Raw

    $noBackupSelfCompare = -not ($backupSqlText -match "(?:OR|AND|IF)\s+@DestDir\s*=\s*N'\$\(BackupFolder\)'")
    Assert-Check "backup-database.sql avoids self-substituting comparison" $noBackupSelfCompare `
        $(if ($noBackupSelfCompare) { "No compara @DestDir contra N'`$(BackupFolder)' literal sustituible por sqlcmd" } else { "Se detecto comparacion autosustituida contra N'`$(BackupFolder)'" })

    $noDrillSelfCompare = -not ($drillSqlText -match "(?:OR|AND|IF)\s+@BackupFilePath\s*=\s*N'\$\(BackupFile\)'")
    Assert-Check "restore-drill.sql avoids self-substituting comparison" $noDrillSelfCompare `
        $(if ($noDrillSelfCompare) { "No compara @BackupFilePath contra N'`$(BackupFile)' literal sustituible por sqlcmd" } else { "Se detecto comparacion autosustituida contra N'`$(BackupFile)'" })

    $bValid = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{ BackupFolder = "D:\Backups\Gym" } -NextExpectedStatementRegex "BACKUP\s+DATABASE\s+\[SistemaGimnasio\]"
    Assert-Check "backup-database.sql valid BackupFolder reaches BACKUP DATABASE" ($bValid.Parsed -and (-not $bValid.GuardAborts) -and $bValid.ReachesNextStep) `
        $(if ($bValid.Parsed -and (-not $bValid.GuardAborts) -and $bValid.ReachesNextStep) { "Con BackupFolder='D:\Backups\Gym' supera la validacion y llega a BACKUP DATABASE ($($bValid.Diagnostic))" } else { "Fallo con ruta valida: $($bValid.Diagnostic)" })

    $bEmpty = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{ BackupFolder = "" } -NextExpectedStatementRegex "BACKUP\s+DATABASE\s+\[SistemaGimnasio\]"
    $bEmptyMsgClean = $bEmpty.RaiserrorMessage -match "BackupFolder" -and -not ($bEmpty.RaiserrorMessage -match "obligatoria\s{2,}con")
    Assert-Check "backup-database.sql empty BackupFolder aborts closed" ($bEmpty.Parsed -and $bEmpty.GuardAborts -and $bEmptyMsgClean) `
        $(if ($bEmpty.Parsed -and $bEmpty.GuardAborts -and $bEmptyMsgClean) { "Con BackupFolder='' aborta antes de BACKUP DATABASE con mensaje claro" } else { "Fallo con ruta vacia: $($bEmpty.Diagnostic), msg='$($bEmpty.RaiserrorMessage)'" })

    $bSpaces = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{ BackupFolder = "   " } -NextExpectedStatementRegex "BACKUP\s+DATABASE\s+\[SistemaGimnasio\]"
    Assert-Check "backup-database.sql whitespace BackupFolder aborts closed" ($bSpaces.Parsed -and $bSpaces.GuardAborts) `
        $(if ($bSpaces.Parsed -and $bSpaces.GuardAborts) { "Con BackupFolder='   ' aborta antes de BACKUP DATABASE" } else { "Fallo con espacios: $($bSpaces.Diagnostic)" })

    $bUnexpanded = Test-SqlVariableGuard -SqlContent $backupSqlText -SqlVariableName "@DestDir" -SqlcmdVarName "BackupFolder" `
        -Variables @{} -NextExpectedStatementRegex "BACKUP\s+DATABASE\s+\[SistemaGimnasio\]"
    Assert-Check "backup-database.sql unexpanded token aborts closed" ($bUnexpanded.Parsed -and $bUnexpanded.GuardAborts) `
        $(if ($bUnexpanded.Parsed -and $bUnexpanded.GuardAborts) { "Sin sustitucion sqlcmd detecta centinela '`$(BackupFolder)' y aborta" } else { "No detecto variable sin expandir: $($bUnexpanded.Diagnostic)" })

    $dValid = Test-SqlVariableGuard -SqlContent $drillSqlText -SqlVariableName "@BackupFilePath" -SqlcmdVarName "BackupFile" `
        -Variables @{ BackupFile = "D:\Backups\Gym\SistemaGimnasio_Full_20261214_120000_abcd1234.bak"; ConfirmOverwriteExistingDrillDb = "NO" } `
        -NextExpectedStatementRegex "RESTORE\s+VERIFYONLY"
    Assert-Check "restore-drill.sql valid BackupFile reaches RESTORE VERIFYONLY" ($dValid.Parsed -and (-not $dValid.GuardAborts) -and $dValid.ReachesNextStep) `
        $(if ($dValid.Parsed -and (-not $dValid.GuardAborts) -and $dValid.ReachesNextStep) { "Con BackupFile valido supera validacion y llega a RESTORE VERIFYONLY ($($dValid.Diagnostic))" } else { "Fallo en restore-drill con ruta valida: $($dValid.Diagnostic)" })

    $dEmpty = Test-SqlVariableGuard -SqlContent $drillSqlText -SqlVariableName "@BackupFilePath" -SqlcmdVarName "BackupFile" `
        -Variables @{ BackupFile = ""; ConfirmOverwriteExistingDrillDb = "NO" } -NextExpectedStatementRegex "RESTORE\s+VERIFYONLY"
    $dEmptyMsgClean = $dEmpty.RaiserrorMessage -match "BackupFile" -and -not ($dEmpty.RaiserrorMessage -match "requerido\s+\.")
    Assert-Check "restore-drill.sql empty BackupFile aborts closed" ($dEmpty.Parsed -and $dEmpty.GuardAborts -and $dEmptyMsgClean) `
        $(if ($dEmpty.Parsed -and $dEmpty.GuardAborts -and $dEmptyMsgClean) { "Con BackupFile='' aborta antes de RESTORE VERIFYONLY con mensaje claro" } else { "Fallo en restore-drill con ruta vacia: $($dEmpty.Diagnostic), msg='$($dEmpty.RaiserrorMessage)'" })

    $dUnexpanded = Test-SqlVariableGuard -SqlContent $drillSqlText -SqlVariableName "@BackupFilePath" -SqlcmdVarName "BackupFile" `
        -Variables @{} -NextExpectedStatementRegex "RESTORE\s+VERIFYONLY"
    Assert-Check "restore-drill.sql unexpanded token aborts closed" ($dUnexpanded.Parsed -and $dUnexpanded.GuardAborts) `
        $(if ($dUnexpanded.Parsed -and $dUnexpanded.GuardAborts) { "Sin sustitucion sqlcmd detecta centinela '`$(BackupFile)' y aborta" } else { "No detecto variable sin expandir en restore-drill: $($dUnexpanded.Diagnostic)" })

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
        # Test 2: Resolucion unica de rutas relativas con $PWD.Path (Bloqueante 2)
        # =========================================================
        Write-Host "`n--- Test 2: Resolucion de rutas relativas con `$PWD.Path vs CurrentDirectory ---" -ForegroundColor Yellow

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
        # Test 4: Alerta exacta ante fallo en retencion parcial y fallo previo (Menor 1)
        # =========================================================
        Write-Host "`n--- Test 4: Reporte exacto de retencion parcial (copia bloqueada) y fallo previo ---" -ForegroundColor Yellow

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

        # 4b. Fallo previo a retencion (sqlcmd falla con codigo 1) conserva todas las copias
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
    # Test 5: Documentacion de permisos (Bloqueante 4) y alineacion CI.md (Menor #19)
    # =========================================================
    Write-Host "`n--- Test 5: Permisos RESTORE VERIFYONLY y alineacion Docs/CI.md vs ci.yml ---" -ForegroundColor Yellow

    $opsText = Get-Content -LiteralPath $operationsMd -Raw
    $docsVerifyOnlyPerms = ($opsText -match 'db_backupoperator') -and
                           ($opsText -match 'RESTORE VERIFYONLY') -and
                           ($opsText -match 'CREATE DATABASE') -and
                           ($opsText -match '(?i)riesgo')
    Assert-Check "Docs/OPERATIONS.md documents CREATE DATABASE minimum and risk for RESTORE VERIFYONLY" $docsVerifyOnlyPerms `
        $(if ($docsVerifyOnlyPerms) { "Documenta que db_backupoperator no basta para RESTORE VERIFYONLY, precisa CREATE DATABASE y explica su riesgo y mitigaciones" } else { "Falta documentacion completa de CREATE DATABASE y su riesgo en Docs/OPERATIONS.md" })

    $sqlHeaderPerms = ($backupSqlText -match 'db_backupoperator') -and ($backupSqlText -match 'CREATE DATABASE')
    Assert-Check "scripts/backup-database.sql header aligns with CREATE DATABASE requirement" $sqlHeaderPerms `
        $(if ($sqlHeaderPerms) { "Cabecera de backup-database.sql indica db_backupoperator + CREATE DATABASE para RESTORE VERIFYONLY" } else { "Cabecera de backup-database.sql no refleja el requisito de CREATE DATABASE" })

    $ciYmlText = Get-Content -LiteralPath $ciYmlPath -Raw
    $ciMdText  = Get-Content -LiteralPath $ciMdPath -Raw
    $workflowScripts = [regex]::Matches($ciYmlText, '-File\s+(scripts/[A-Za-z0-9_\-\.]+\.ps1)') |
        ForEach-Object { $_.Groups[1].Value } |
        Select-Object -Unique

    $missingInCiDoc = @()
    foreach ($ws in $workflowScripts) {
        if (-not $ciMdText.Contains($ws)) {
            $missingInCiDoc += $ws
        }
    }
    $ciAligned = ($workflowScripts.Count -ge 5) -and ($missingInCiDoc.Count -eq 0) -and $ciMdText.Contains("scripts/test-socios.ps1")
    Assert-Check "Docs/CI.md lists every PowerShell test script run by .github/workflows/ci.yml" $ciAligned `
        $(if ($ciAligned) { "Docs/CI.md esta alineado con los $($workflowScripts.Count) scripts de .github/workflows/ci.yml ($($workflowScripts -join ', '))" } else { "Scripts presentes en ci.yml pero ausentes en Docs/CI.md: $($missingInCiDoc -join ', ')" })
} finally {
    if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "`n====================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Backup Audit Tests Result: ALL CHECKS PASSED ($failedChecks failures)" -ForegroundColor Green
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Backup Audit Tests Result: $failedChecks CHECK(S) FAILED" -ForegroundColor Red
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 1
}
