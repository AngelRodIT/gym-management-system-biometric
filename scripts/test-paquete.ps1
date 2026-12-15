<#
.SYNOPSIS
    Suite de pruebas del paquete versionado, instalación, actualización y reversión (Issue #14).
.DESCRIPTION
    Sección 1 (estática): sintaxis y codificación de los scripts, plantillas de entorno sin secretos, documentación,
                         CI y funciones del módulo común (arquitectura PE, fusión de configuración, integridad).
    Sección 2 (paquete):  construye (o recibe) el .zip con scripts/Build-Package.ps1 y valida nombre versionado,
                         SHA-256, manifiesto, arquitectura, dependencias y exclusión del SDK del fabricante.
    Sección 3 (SQL):      ensayo aislado sobre SQL Server LocalDB:
                           - migraciones 001..003 desde la base inicial histórica (v1, con datos) y desde
                             database/SistemaGimnasio.sql, re-ejecución idempotente y convergencia de esquema;
                           - instalación del paquete en carpeta temporal, casos de falla cerrada, reinstalación,
                             arranque de humo, actualización simulada (migración y binarios nuevos), actualización
                             fallida con restauración automática y reversión de aplicación y base al estado previo.
    Cualquier excepción no controlada cuenta como fallo (exit 1). Con -RequireSql la fase SQL nunca se omite.
.PARAMETER PackagePath
    Paquete .zip ya generado (p. ej. por el paso de CI). Si se omite se construye desde -BinDirectory.
.PARAMETER BinDirectory
    Salida Release (por defecto Sistema_Gimnasio\bin\Release).
.PARAMETER SqlServerInstance
    Instancia LocalDB para el ensayo, p. ej. "(localdb)\MSSQLLocalDB". Solo se admite LocalDB (entorno aislado).
.PARAMETER RequireSql
    Falla si no hay instancia, paquete o sqlcmd en lugar de omitir las secciones 2 y 3.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-paquete.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [string]$PackagePath = "",
    [string]$BinDirectory = "",
    [string]$SqlServerInstance = "",
    [string]$SqlcmdPath = "",
    [switch]$RequireSql,
    [switch]$KeepWorkDirectory
)

$ErrorActionPreference = "Stop"
$script:totalChecks = 0
$script:passedChecks = 0
$script:failedChecks = 0
$script:skipped = New-Object System.Collections.Generic.List[string]

function Assert-Check {
    param([string]$Name, [bool]$Success, [string]$Message = "")
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

function Write-Section([string]$Title) { Write-Host "`n--- $Title ---" -ForegroundColor Yellow }

function Invoke-ChildScript {
    <# Ejecuta un script en un proceso powershell.exe independiente y devuelve código de salida y salida. #>
    param([string]$ScriptPath, [string[]]$Arguments)
    $psArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $ScriptPath) + $Arguments
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & powershell.exe @psArgs 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    $text = (@($out) | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } }) -join [Environment]::NewLine
    return [PSCustomObject]@{ ExitCode = $code; Output = $text }
}

function Show-ChildOutput($Result, [string]$Label) {
    Write-Host "      ---- salida de $Label (código $($Result.ExitCode)) ----" -ForegroundColor DarkGray
    foreach ($l in ($Result.Output -split "`r?`n")) { Write-Host "      | $l" -ForegroundColor DarkGray }
}

function New-SqlConnection([string]$Instance, [string]$Database) {
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b["Data Source"] = $Instance
    $b["Initial Catalog"] = $Database
    $b["Integrated Security"] = $true
    $b["Pooling"] = $false
    $b["Connect Timeout"] = 30
    $c = New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    $c.Open()
    return $c
}

function Invoke-SqlNonQuery([string]$Instance, [string]$Database, [string]$Sql) {
    $c = New-SqlConnection $Instance $Database
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 120; $cmd.CommandText = $Sql
        [void]$cmd.ExecuteNonQuery()
    } finally { $c.Dispose() }
}

function Invoke-SqlScalar([string]$Instance, [string]$Database, [string]$Sql) {
    $c = New-SqlConnection $Instance $Database
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 120; $cmd.CommandText = $Sql
        return $cmd.ExecuteScalar()
    } finally { $c.Dispose() }
}

function Get-SqlRows([string]$Instance, [string]$Database, [string]$Sql) {
    $c = New-SqlConnection $Instance $Database
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 120; $cmd.CommandText = $Sql
        $r = $cmd.ExecuteReader()
        $rows = New-Object System.Collections.Generic.List[string]
        try {
            while ($r.Read()) {
                $vals = @()
                for ($i = 0; $i -lt $r.FieldCount; $i++) { $vals += [string]$r.GetValue($i) }
                $rows.Add(($vals -join "|"))
            }
        } finally { $r.Close() }
        return ,$rows
    } finally { $c.Dispose() }
}

function Get-SchemaLines([string]$Instance, [string]$Database) {
    # Consultas separadas y columnas sueltas (unidas en PowerShell): evita conflictos de collation entre
    # el catálogo del sistema y la collation por defecto de la base al concatenar en T-SQL.
    $queries = @(
        "SELECT 'COL', t.name, c.name, ty.name, c.max_length, c.precision, c.scale, c.is_nullable, c.is_identity FROM sys.tables t JOIN sys.columns c ON c.object_id = t.object_id JOIN sys.types ty ON ty.user_type_id = c.user_type_id WHERE t.is_ms_shipped = 0;",
        "SELECT 'FK', fk.name, OBJECT_NAME(fk.parent_object_id), OBJECT_NAME(fk.referenced_object_id), fk.delete_referential_action_desc FROM sys.foreign_keys fk;",
        "SELECT 'IX', OBJECT_NAME(i.object_id), i.name, i.is_unique, ISNULL(i.filter_definition, N'') FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id WHERE i.name IS NOT NULL AND i.is_primary_key = 0 AND t.is_ms_shipped = 0;",
        "SELECT 'CK', OBJECT_NAME(ck.parent_object_id), ck.name FROM sys.check_constraints ck;",
        "SELECT 'DF', OBJECT_NAME(dc.parent_object_id), COL_NAME(dc.parent_object_id, dc.parent_column_id), dc.definition FROM sys.default_constraints dc;",
        "SELECT 'OBJ', o.type, SCHEMA_NAME(o.schema_id), o.name FROM sys.objects o WHERE o.is_ms_shipped = 0 AND o.type IN ('U', 'V', 'P', 'FN', 'IF', 'TF', 'TR');"
    )
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($q in $queries) { foreach ($row in (Get-SqlRows $Instance $Database $q)) { $all.Add($row) } }
    return ,(@($all) | Sort-Object)
}

function Get-DataLines([string]$Instance, [string]$Database) {
    $tables = Get-SqlRows $Instance $Database "SELECT QUOTENAME(SCHEMA_NAME(schema_id)) + '.' + QUOTENAME(name) FROM sys.tables WHERE is_ms_shipped = 0 ORDER BY 1;"
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($t in $tables) {
        $v = Get-SqlRows $Instance $Database "SELECT COUNT_BIG(*), ISNULL(CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS VARCHAR(20)), 'null') FROM $t;"
        $lines.Add("$t|$($v[0])")
    }
    return ,$lines
}

function Get-DbFingerprint([string]$Instance, [string]$Database) {
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($l in (Get-SchemaLines $Instance $Database)) { $all.Add([string]$l) }
    foreach ($l in (Get-DataLines $Instance $Database)) { $all.Add([string]$l) }
    $text = ($all.ToArray() -join "`n")
    Write-Host ("      huella [{0}]: {1} líneas, {2}" -f $Database, $all.Count, (Get-TextSha256 $text)) -ForegroundColor DarkGray
    return $text
}

function Get-TextSha256([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').Substring(0, 16) } finally { $sha.Dispose() }
}

function Compare-Lines($Expected, $Actual) {
    $diff = @(Compare-Object -ReferenceObject @($Expected) -DifferenceObject @($Actual))
    return ($diff | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join "; "
}

function Get-DirFingerprint([string]$Dir) {
    # La raíz se obtiene enumerando su carpeta padre para que su FullName use la misma forma (nombres largos
    # frente a 8.3, p. ej. RUNNER~1) que los archivos enumerados; si no, las rutas relativas quedarían desplazadas.
    $leaf = Split-Path -Leaf $Dir
    $rootItem = Get-ChildItem -LiteralPath (Split-Path -Parent $Dir) -Directory | Where-Object { $_.Name -eq $leaf } | Select-Object -First 1
    if ($null -eq $rootItem) { return "" }
    $root = $rootItem.FullName.TrimEnd('\')
    $lines = foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -File | Sort-Object FullName)) {
        $rel = $f.FullName.Substring($root.Length).TrimStart('\')
        if ($rel -match '\.config$') { continue }
        "$rel=" + (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    return (@($lines) -join "`n")
}

function Remove-DatabaseIfExists([string]$Instance, [string]$Name) {
    Invoke-SqlNonQuery $Instance "master" "IF DB_ID(N'$Name') IS NOT NULL BEGIN ALTER DATABASE [$Name] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Name]; END;"
}

function Get-IsolatedSchemaScript([string]$SchemaText, [string]$DbName) {
    $s = [regex]::Replace($SchemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
    $s = [regex]::Replace($s, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
    $s = [regex]::Replace($s, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$DbName];")
    return $s
}

function Write-Utf8File([string]$Path, [string]$Content, [bool]$Bom = $false) {
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($Bom)))
}

$workRoot = $null
$sqlInstanceUsable = $false
$createdDatabases = New-Object System.Collections.Generic.List[string]
$createdLogin = $null

try {
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
    $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
    Import-Module (Join-Path $RepoRoot "scripts\GymPackage.Common.psm1") -Force
    if ([string]::IsNullOrWhiteSpace($BinDirectory)) { $BinDirectory = Join-Path $RepoRoot "Sistema_Gimnasio\bin\Release" }

    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host " Pruebas: paquete versionado, instalación y reversión (Issue #14)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan

    $buildScript = Join-Path $RepoRoot "scripts\Build-Package.ps1"
    $installScript = Join-Path $RepoRoot "scripts\Install-Gym.ps1"
    $modulePath = Join-Path $RepoRoot "scripts\GymPackage.Common.psm1"

    # =================================================================
    Write-Section "Sección 1: Scripts, plantillas, documentación y CI"
    # =================================================================
    foreach ($s in @($buildScript, $installScript, $modulePath, (Join-Path $RepoRoot "scripts\test-paquete.ps1"))) {
        $name = Split-Path -Leaf $s
        $exists = Test-Path -LiteralPath $s -PathType Leaf
        Assert-Check "Existe scripts/$name" $exists
        if (-not $exists) { continue }
        $tokens = $null; $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($s, [ref]$tokens, [ref]$parseErrors)
        Assert-Check "Sintaxis PowerShell 5.1 válida (scripts/$name)" (@($parseErrors).Count -eq 0) ((@($parseErrors) | ForEach-Object { $_.Message }) -join "; ")
        $bytes = [System.IO.File]::ReadAllBytes($s)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        Assert-Check "UTF-8 con BOM para PowerShell 5.1 (scripts/$name)" $hasBom "Evita que Windows PowerShell 5.1 lea los acentos como ANSI"
    }

    $installText = Get-Content -LiteralPath $installScript -Raw -Encoding UTF8
    Assert-Check "Install-Gym invoca Backup-Database.ps1 sin modificarlo" (
        ($installText -match 'Backup-Database\.ps1') -and ($installText -match 'BACKUP_VERIFIED=OK') -and
        -not ($installText -match '(Set-Content|Out-File|WriteAllText)[^\r\n]*Backup-Database')
    ) "El respaldo previo a la migración usa el script existente y sus marcadores BACKUP_FILE/BACKUP_VERIFIED"
    Assert-Check "Install-Gym soporta -Rollback, -DiagnoseOnly, -InitializeDatabase, -AppSqlUser y -VendorSdkPath" (
        ($installText -match '\[switch\]\$Rollback') -and ($installText -match '\[switch\]\$DiagnoseOnly') -and
        ($installText -match '\[switch\]\$InitializeDatabase') -and ($installText -match '\$AppSqlUser') -and ($installText -match '\$VendorSdkPath')
    )
    Assert-Check "Install-Gym aplica Configure-SqlLeastPrivilege.sql (rl_GymAppRuntime)" ($installText -match 'Configure-SqlLeastPrivilege\.sql')

    $templates = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "deploy\entornos") -Filter "*.psd1" -File)
    Assert-Check "Plantillas de configuración por entorno" ($templates.Count -ge 3) (($templates | ForEach-Object { $_.Name }) -join ", ")
    foreach ($t in $templates) {
        $data = Import-PowerShellDataFile -LiteralPath $t.FullName
        $secretKeys = @($data.Keys | Where-Object { $_ -match '(?i)pass|pwd|secret|token' })
        $rawText = Get-Content -LiteralPath $t.FullName -Raw
        $secretValues = [regex]::IsMatch($rawText, '(?i)(password|pwd)\s*=\s*[^;''"\s<]')
        Assert-Check "Plantilla sin secretos ($($t.Name))" (($secretKeys.Count -eq 0) -and -not $secretValues) "Claves: $(@($data.Keys) -join ', ')"
        Assert-Check "Plantilla con claves de despliegue ($($t.Name))" (($data.ContainsKey("ServerInstance")) -and ($data.ContainsKey("InstallRoot")) -and ($data.ContainsKey("BackupDirectory")))
    }

    $leeme = Join-Path $RepoRoot "deploy\vendor-sdk-LEEME.txt"
    $leemeText = if (Test-Path -LiteralPath $leeme) { Get-Content -LiteralPath $leeme -Raw -Encoding UTF8 } else { "" }
    Assert-Check "LEEME del SDK: procedencia, derechos y cómo obtenerlo" (
        ($leemeText -match 'HID Global') -and ($leemeText -match '(?i)redistribu') -and ($leemeText -match 'VendorSdkPath') -and ($leemeText -match 'DPUruNet\.dll')
    )

    $fixture = Join-Path $RepoRoot "scripts\fixtures\SistemaGimnasio_v1_inicial.sql"
    Assert-Check "Fixture de base inicial histórica (v1) presente" (Test-Path -LiteralPath $fixture) "scripts/fixtures/SistemaGimnasio_v1_inicial.sql (esquema previo a las migraciones 001..003)"

    $deployText = Get-Content -LiteralPath (Join-Path $RepoRoot "Docs\DEPLOYMENT.md") -Raw -Encoding UTF8
    $troubleText = Get-Content -LiteralPath (Join-Path $RepoRoot "Docs\TROUBLESHOOTING.md") -Raw -Encoding UTF8
    Assert-Check "DEPLOYMENT.md documenta paquete, instalación, actualización y reversión" (
        ($deployText -match 'Build-Package\.ps1') -and ($deployText -match 'Install-Gym\.ps1') -and ($deployText -match '-Rollback') -and ($deployText -match 'manifest\.json')
    )
    Assert-Check "DEPLOYMENT.md documenta configuración por entorno, permisos SQL y verificación inicial" (
        ($deployText -match 'entorno-monopuesto\.psd1') -and ($deployText -match 'rl_GymAppRuntime') -and ($deployText -match '(?i)verificaci[oó]n inicial') -and ($deployText -match '-DiagnoseOnly')
    )
    Assert-Check "DEPLOYMENT.md documenta procedencia y derechos de redistribución del SDK" (
        ($deployText -match '(?i)derechos de redistribuci[oó]n') -and ($deployText -match 'vendor-sdk')
    )
    Assert-Check "DEPLOYMENT.md deja pendiente y plantilla de evidencia del puesto Windows limpio" (
        ($deployText -match '(?i)pendiente') -and ($deployText -match '(?i)puesto Windows limpio') -and ($deployText -match '(?i)plantilla de registro')
    )
    Assert-Check "TROUBLESHOOTING.md cubre diagnóstico de instalación y reversión" (
        ($troubleText -match 'Install-Gym\.ps1') -and ($troubleText -match '-DiagnoseOnly') -and ($troubleText -match '-Rollback') -and ($troubleText -match 'registro-puesto')
    )

    $ciText = Get-Content -LiteralPath (Join-Path $RepoRoot ".github\workflows\ci.yml") -Raw -Encoding UTF8
    Assert-Check "CI genera el paquete, lo publica como artefacto y ejecuta test-paquete.ps1" (
        ($ciText -match 'Build-Package\.ps1') -and ($ciText -match 'actions/upload-artifact') -and ($ciText -match 'test-paquete\.ps1[^\r\n]*-RequireSql')
    )

    # --- Funciones del módulo común ---
    $xmlAsm = [System.Xml.XmlDocument].Assembly.Location
    $archXml = Get-GymPeArchitecture -Path $xmlAsm
    Assert-Check "Arquitectura PE: ensamblado MSIL del framework = AnyCPU" ($archXml -eq "AnyCPU") "System.Xml.dll -> $archXml"
    $psExe = (Get-Process -Id $PID).Path
    $archPs = Get-GymPeArchitecture -Path $psExe
    $expectedPs = if ([Environment]::Is64BitProcess) { "Nativo-x64" } else { "Nativo-x86" }
    Assert-Check "Arquitectura PE: ejecutable nativo detectado" ($archPs -eq $expectedPs) "powershell.exe -> $archPs"
    Assert-Check "Bitness: AnyCPU-32BitPreferred = proceso de 32 bits" ((Get-GymProcessBitnessForArchitecture -Architecture "AnyCPU-32BitPreferred" -Is64BitOs $true) -eq 32)
    Assert-Check "Bitness: AnyCPU en SO x64 = proceso de 64 bits" ((Get-GymProcessBitnessForArchitecture -Architecture "AnyCPU" -Is64BitOs $true) -eq 64)
    $redacted = Get-GymRedactedConnectionString ("Data Source=x;User ID=u;" + "Pass" + "word=abc123;Encrypt=False")
    Assert-Check "Diagnóstico oculta contraseñas de la cadena de conexión" (($redacted -notmatch 'abc123') -and ($redacted -match '\*\*\*'))

    $unitDir = Join-Path $env:TEMP ("GymPkgUnit_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $unitDir -Force | Out-Null
    try {
        $cfg = Join-Path $unitDir "App.exe.config"
        Write-Utf8File $cfg "<?xml version=`"1.0`" encoding=`"utf-8`"?>`r`n<configuration>`r`n  <connectionStrings>`r`n    <add name=`"GymDbConnection`" connectionString=`"Data Source=.\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True`" providerName=`"System.Data.SqlClient`" />`r`n  </connectionStrings>`r`n  <startup><supportedRuntime version=`"v4.0`" sku=`".NETFramework,Version=v4.8`"/></startup>`r`n</configuration>"
        Set-GymConnectionStrings -ConfigPath $cfg -ConnectionStrings @{ GymDbConnection = @{ connectionString = "Data Source=SRV;Initial Catalog=SistemaGimnasio;Integrated Security=True;Application Name=Recepcion"; providerName = "System.Data.SqlClient" } }
        $after = Get-GymConnectionStrings -ConfigPath $cfg
        $cfgText = Get-Content -LiteralPath $cfg -Raw
        Assert-Check "Fusión de configuración conserva el resto del archivo" (
            ($after["GymDbConnection"].connectionString -match 'Application Name=Recepcion') -and ($cfgText -match 'supportedRuntime') -and (@($after.Keys).Count -eq 1)
        )

        $pkg = Join-Path $unitDir "pkg"
        New-Item -ItemType Directory -Path (Join-Path $pkg "app") -Force | Out-Null
        Write-Utf8File (Join-Path $pkg "app\a.txt") "uno"
        $fakeManifest = [PSCustomObject]@{ formatoManifiesto = 1; archivos = @([PSCustomObject]@{ ruta = "app/a.txt"; sha256 = (Get-GymFileSha256 -Path (Join-Path $pkg "app\a.txt")); bytes = 3 }) }
        Assert-Check "Integridad: paquete íntegro sin problemas" ((Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $fakeManifest).Count -eq 0)
        Write-Utf8File (Join-Path $pkg "app\a.txt") "dos"
        $p1 = Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $fakeManifest
        Assert-Check "Integridad: detecta archivo alterado" (@($p1 | Where-Object { $_ -match 'SHA-256' }).Count -eq 1) ($p1 -join "; ")
        Write-Utf8File (Join-Path $pkg "app\a.txt") "uno"
        Write-Utf8File (Join-Path $pkg "app\extra.dll") "x"
        $p2 = Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $fakeManifest
        Assert-Check "Integridad: detecta archivo no declarado" (@($p2 | Where-Object { $_ -match 'no declarado' }).Count -eq 1) ($p2 -join "; ")
        $traversal = [PSCustomObject]@{ formatoManifiesto = 1; archivos = @([PSCustomObject]@{ ruta = "../fuera.txt"; sha256 = "00"; bytes = 0 }) }
        $p3 = Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $traversal
        Assert-Check "Integridad: rechaza rutas con '..'" (@($p3 | Where-Object { $_ -match 'no permitida' }).Count -eq 1)
    } finally {
        Remove-Item -LiteralPath $unitDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # =================================================================
    Write-Section "Sección 2: Paquete versionado (Build-Package.ps1)"
    # =================================================================
    $workRoot = Join-Path $env:TEMP ("GymPkgEnsayo_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $workRoot -Force | Out-Null
    $zipV1 = $null
    if (-not [string]::IsNullOrWhiteSpace($PackagePath)) {
        $zipV1 = (Resolve-Path -LiteralPath $PackagePath).Path
        Write-Host "  Usando paquete existente: $zipV1"
    } elseif (Test-Path -LiteralPath (Join-Path $BinDirectory "Sistema_Gimnasio.exe")) {
        $r = Invoke-ChildScript -ScriptPath $buildScript -Arguments @("-RepoRoot", $RepoRoot, "-BinDirectory", $BinDirectory, "-OutputDirectory", (Join-Path $workRoot "artefactos"))
        Assert-Check "Build-Package.ps1 termina con código 0" ($r.ExitCode -eq 0)
        if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Build-Package.ps1" }
        $zipV1 = @(Get-ChildItem -LiteralPath (Join-Path $workRoot "artefactos") -Filter "*.zip" -File) | Select-Object -First 1 -ExpandProperty FullName
    }

    if (-not $zipV1) {
        if ($RequireSql) {
            Assert-Check "Paquete disponible para el ensayo" $false "No se indicó -PackagePath y no existe $BinDirectory\Sistema_Gimnasio.exe (compile Release primero)."
        } else {
            $script:skipped.Add("Secciones 2 y 3: sin paquete ni build Release (use -PackagePath o compile Release).")
            Write-Host "[SKIP] Secciones 2 y 3 omitidas: no hay paquete ni build Release." -ForegroundColor DarkYellow
        }
    } else {
        $zipName = [System.IO.Path]::GetFileName($zipV1)
        Assert-Check "Nombre versionado del paquete" ($zipName -match '^SistemaGimnasio-\d+(\.\d+){1,3}[0-9A-Za-z.\-]*-[0-9a-f]{7}-(AnyCPU|AnyCPU-32BitPreferred|x86|x64)\.zip$') $zipName
        $shaFile = "$zipV1.sha256"
        $shaOk = (Test-Path -LiteralPath $shaFile) -and ((Get-Content -LiteralPath $shaFile -Raw).Split(' ')[0].Trim() -eq (Get-GymFileSha256 -Path $zipV1))
        Assert-Check "Hash SHA-256 publicado junto al paquete" $shaOk

        $extractV1 = Expand-GymPackage -PackagePath $zipV1 -StagingRoot (Join-Path $workRoot "extraido")
        $manifestV1 = Read-GymManifest -PackageRoot $extractV1
        $integrity = Test-GymPackageIntegrity -PackageRoot $extractV1 -Manifest $manifestV1
        Assert-Check "Manifiesto: SHA-256 y tamaño de cada archivo coinciden" ($integrity.Count -eq 0) ("$(@($manifestV1.archivos).Count) archivos; " + ($integrity -join "; "))
        Assert-Check "Manifiesto: versión y commit" (([string]$manifestV1.version -match '^\d+(\.\d+){1,3}[0-9A-Za-z.\-]*\+[0-9a-f]{7}$') -and ([string]$manifestV1.commit -match '^[0-9a-f]{7,40}$')) "version=$($manifestV1.version) origen=$($manifestV1.origenVersion)"
        $archMain = [string]$manifestV1.arquitectura.ensambladoPrincipal
        $archActual = Get-GymPeArchitecture -Path (Join-Path $extractV1 "app\Sistema_Gimnasio.exe")
        Assert-Check "Manifiesto: arquitectura coincide con la cabecera PE del ejecutable" (($archMain -eq $archActual) -and ($archMain -match '^(AnyCPU|AnyCPU-32BitPreferred|x86|x64)$')) "$archMain"
        Assert-Check "Manifiesto: dependencias (.NET 4.8, SQL Server, NuGet, runtime del fabricante)" (
            ([string]$manifestV1.dependencias.netFramework -match '4\.8') -and ([string]$manifestV1.dependencias.sqlServer -match 'SQL Server') -and
            (@($manifestV1.dependencias.paquetesNuGet).Count -ge 1) -and ([string]$manifestV1.dependencias.runtimeFabricante -match 'DigitalPersona')
        ) "$(@($manifestV1.dependencias.paquetesNuGet).Count) paquetes NuGet"
        $vendorInApp = @(Get-GymVendorSdkFileNames | Where-Object { Test-Path -LiteralPath (Join-Path $extractV1 "app\$_") })
        $required = @($manifestV1.sdkFabricante.archivosRequeridos)
        Assert-Check "SDK del fabricante excluido del paquete y registrado en el manifiesto" (
            ($vendorInApp.Count -eq 0) -and ($manifestV1.sdkFabricante.incluido -eq $false) -and ($required.Count -eq 4) -and
            (@($required | Where-Object { $_.sha256 -match '^[0-9a-f]{64}$' -and $_.versionEnsamblado }).Count -eq 4)
        ) (($required | ForEach-Object { "$($_.nombre) $($_.versionEnsamblado)" }) -join ", ")
        $libsMatch = $true
        foreach ($rq in $required) {
            $lib = Join-Path $RepoRoot ("libs\" + $rq.nombre)
            if (-not (Test-Path -LiteralPath $lib) -or (Get-GymFileSha256 -Path $lib) -ne $rq.sha256) { $libsMatch = $false }
        }
        Assert-Check "SHA-256 del SDK requerido coincide con libs/ usado al compilar" $libsMatch
        Assert-Check "Paquete incluye LEEME del SDK, plantillas, docs y scripts de instalación" (
            (Test-Path -LiteralPath (Join-Path $extractV1 "vendor-sdk\LEEME.txt")) -and
            (@(Get-ChildItem -LiteralPath (Join-Path $extractV1 "config") -Filter "*.psd1").Count -ge 3) -and
            (Test-Path -LiteralPath (Join-Path $extractV1 "docs\DEPLOYMENT.md")) -and (Test-Path -LiteralPath (Join-Path $extractV1 "docs\TROUBLESHOOTING.md")) -and
            (Test-Path -LiteralPath (Join-Path $extractV1 "scripts\Install-Gym.ps1")) -and (Test-Path -LiteralPath (Join-Path $extractV1 "scripts\Backup-Database.ps1"))
        )
        $repoMigrations = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Sort-Object Name | ForEach-Object { $_.Name })
        Assert-Check "Paquete incluye esquema inicial y migraciones en orden" (
            (Test-Path -LiteralPath (Join-Path $extractV1 "database\SistemaGimnasio.sql")) -and ((@($manifestV1.migraciones) -join ",") -eq ($repoMigrations -join ","))
        ) (@($manifestV1.migraciones) -join ", ")
        $forbidden = @(Get-ChildItem -LiteralPath $extractV1 -Recurse -File | Where-Object { $_.Extension -in @(".pdb", ".bak", ".mdf", ".ldf", ".user") })
        Assert-Check "Paquete sin símbolos de depuración, respaldos ni bases" ($forbidden.Count -eq 0) (($forbidden | ForEach-Object { $_.Name }) -join ", ")

        # =================================================================
        Write-Section "Sección 3: Ensayo aislado en SQL Server LocalDB"
        # =================================================================
        $sqlcmdExe = Find-GymSqlcmd -SqlcmdPath $SqlcmdPath
        if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
            if ($RequireSql) { Assert-Check "Instancia SQL para el ensayo" $false "Se indicó -RequireSql sin -SqlServerInstance." }
            else {
                $script:skipped.Add("Sección 3: sin -SqlServerInstance.")
                Write-Host "[SKIP] Sección 3 omitida (sin -SqlServerInstance). Ejecute con -SqlServerInstance '(localdb)\MSSQLLocalDB' -RequireSql." -ForegroundColor DarkYellow
            }
        } elseif ($SqlServerInstance -notmatch '^\(localdb\)\\') {
            Assert-Check "Guardrail: el ensayo solo se ejecuta en LocalDB" $false "Instancia '$SqlServerInstance' rechazada: el ensayo crea y elimina [SistemaGimnasio]."
        } elseif (-not $sqlcmdExe) {
            Assert-Check "sqlcmd disponible para Install-Gym y Backup-Database" $false "No se encontró sqlcmd.exe (requerido por la instalación y el respaldo)."
        } else {
            Assert-Check "sqlcmd disponible para Install-Gym y Backup-Database" $true $sqlcmdExe
            $sqlInstanceUsable = $true
            $sfx = [Guid]::NewGuid().ToString("N").Substring(0, 8)

            # ---------- 3a. Migraciones desde la base inicial ----------
            $histDb = "GymPkg_Historica_$sfx"
            $curDb = "GymPkg_Actual_$sfx"
            foreach ($db in @($histDb, $curDb)) { Invoke-SqlNonQuery $SqlServerInstance "master" "CREATE DATABASE [$db];"; $createdDatabases.Add($db) }
            $sqlDir = Join-Path $workRoot "sql"
            New-Item -ItemType Directory -Path $sqlDir -Force | Out-Null
            $histScript = Join-Path $sqlDir "historica.sql"
            Write-Utf8File $histScript (Get-IsolatedSchemaScript (Get-Content -LiteralPath $fixture -Raw -Encoding UTF8) $histDb) $true
            $curScript = Join-Path $sqlDir "actual.sql"
            Write-Utf8File $curScript (Get-IsolatedSchemaScript (Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8) $curDb) $true
            [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $SqlServerInstance -Database $histDb -InputFile $histScript -Description "Base inicial histórica v1")
            [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $SqlServerInstance -Database $curDb -InputFile $curScript -Description "database/SistemaGimnasio.sql")
            Assert-Check "Base inicial histórica v1 creada (sin columnas de 001..003)" (
                [int](Invoke-SqlScalar $SqlServerInstance $histDb "SELECT CASE WHEN COL_LENGTH(N'dbo.Membresias', N'activa') IS NULL AND OBJECT_ID(N'dbo.Operadores') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NULL THEN 1 ELSE 0 END;") -eq 1
            )
            Invoke-SqlNonQuery $SqlServerInstance $histDb @"
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual Ensayo', 1, 350.00, N'Meses'), (N'Anual Ensayo', 12, 3200.00, N'Meses');
INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES (N'Socio Sintético', N'0000000000', N'Activo', '2026-01-01', '2026-01-01', '2026-02-01', 1);
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (1, '2026-01-01', 350.00), (2, '2026-01-02', 3200.00);
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita Sintética', '2026-01-03', 50.00);
"@
            $migrationFiles = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Sort-Object Name)
            $histFirst = $null; $curFirst = $null
            foreach ($pass in 1..2) {
                foreach ($db in @($histDb, $curDb)) {
                    $okAll = $true; $err = ""
                    foreach ($mf in $migrationFiles) {
                        try { [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $SqlServerInstance -Database $db -InputFile $mf.FullName -Description $mf.Name) }
                        catch { $okAll = $false; $err = $_.Exception.Message; break }
                    }
                    $label = if ($db -eq $histDb) { "base inicial histórica v1" } else { "database/SistemaGimnasio.sql" }
                    $passLabel = if ($pass -eq 1) { "primera aplicación" } else { "re-ejecución idempotente" }
                    Assert-Check "Migraciones $(($migrationFiles | ForEach-Object { $_.Name.Substring(0,3) }) -join ',') sobre $label ($passLabel)" $okAll $err
                    $fp = Get-DbFingerprint $SqlServerInstance $db
                    if ($pass -eq 1) { if ($db -eq $histDb) { $histFirst = $fp } else { $curFirst = $fp } }
                    else {
                        $first = if ($db -eq $histDb) { $histFirst } else { $curFirst }
                        Assert-Check "Re-ejecución sin cambios de esquema ni datos ($label)" ($fp -eq $first) $(if ($fp -ne $first) { Compare-Lines ($first -split "`n") ($fp -split "`n") } else { "huella idéntica" })
                    }
                }
            }
            $histSchema = Get-SchemaLines $SqlServerInstance $histDb
            $curSchema = Get-SchemaLines $SqlServerInstance $curDb
            $schemaDiff = Compare-Lines $curSchema $histSchema
            Assert-Check "Convergencia: base inicial v1 + migraciones = SistemaGimnasio.sql + migraciones" ([string]::IsNullOrEmpty($schemaDiff)) $(if ($schemaDiff) { "Diferencias (<= solo en SistemaGimnasio.sql, => solo en v1 migrada): $schemaDiff" } else { "$($curSchema.Count) elementos de esquema idénticos" })
            $dataKept = Get-SqlRows $SqlServerInstance $histDb "SELECT CAST((SELECT COUNT(*) FROM dbo.Membresias) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Miembros) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Pagos) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Visitas) AS VARCHAR(10)) + '|' + CAST((SELECT SUM(Monto) FROM dbo.Pagos) AS VARCHAR(20));"
            Assert-Check "Migraciones conservan los datos de la base inicial" ($dataKept[0] -eq "2|1|2|1|3550.00") "Membresias|Miembros|Pagos|Visitas|SumaPagos = $($dataKept[0])"

            # ---------- 3b. Instalación del paquete ----------
            $installRoot = Join-Path $workRoot "instalacion"
            $backupDir = Join-Path $workRoot "respaldos"
            $sdkDir = Join-Path $workRoot "sdk-fabricante"
            New-Item -ItemType Directory -Path $backupDir, $sdkDir -Force | Out-Null
            foreach ($n in (Get-GymVendorSdkFileNames)) { Copy-Item -LiteralPath (Join-Path $RepoRoot "libs\$n") -Destination $sdkDir }
            $appDir = Join-Path $installRoot "app"
            $stateFile = Join-Path $installRoot "estado\instalacion.json"
            $baseArgs = @("-InstallRoot", $installRoot, "-ServerInstance", $SqlServerInstance, "-SqlcmdPath", $sqlcmdExe)

            $dbName = Get-GymDatabaseName
            Remove-DatabaseIfExists $SqlServerInstance $dbName
            $createdDatabases.Add($dbName)
            $runtimeLogin = "GymPkgRt_$sfx"
            $pwKey = "PASS" + "WORD"
            Invoke-SqlNonQuery $SqlServerInstance "master" ("CREATE LOGIN [$runtimeLogin] WITH $pwKey = N'Ens#" + [Guid]::NewGuid().ToString("N") + "', CHECK_POLICY = OFF;")
            $createdLogin = $runtimeLogin

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir))
            $dbExistsAfter = [int](Invoke-SqlScalar $SqlServerInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;")
            Assert-Check "Falla cerrada: base inexistente sin -InitializeDatabase" (($r.ExitCode -eq 1) -and -not (Test-Path -LiteralPath $appDir) -and ($dbExistsAfter -eq 0)) "código $($r.ExitCode); sin app ni base creadas"

            $tampered = Join-Path $workRoot "paquete-alterado"
            Copy-Item -LiteralPath $extractV1 -Destination $tampered -Recurse
            Add-Content -LiteralPath (Join-Path $tampered "app\Sistema_Gimnasio.exe.config") -Value "<!-- alterado -->"
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $tampered, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: paquete alterado (SHA-256)" (($r.ExitCode -eq 1) -and ($r.Output -match 'SHA-256 no coincide') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: falta el SDK del fabricante sin -AllowMissingVendorSdk" (($r.ExitCode -eq 1) -and ($r.Output -match 'DPUruNet\.dll') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase", "-AppSqlUser", $runtimeLogin))
            Assert-Check "Instalación nueva del paquete v1 (código 0)" ($r.ExitCode -eq 0) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym (instalación)" }
            $state = if (Test-Path -LiteralPath $stateFile) { Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
            Assert-Check "Estado registra versión, commit y arquitectura instaladas" (
                ($null -ne $state) -and ([string]$state.actual.version -eq [string]$manifestV1.version) -and ([string]$state.actual.arquitectura -eq $archMain) -and ([string]$state.actual.commit -eq [string]$manifestV1.commit) -and ([bool]$state.actual.baseCreada)
            ) $(if ($state) { "$($state.actual.version) $($state.actual.arquitectura)" } else { "sin estado" })
            $sdkOk = $true
            foreach ($n in (Get-GymVendorSdkFileNames)) {
                $p = Join-Path $appDir $n
                if (-not (Test-Path -LiteralPath $p) -or (Get-GymFileSha256 -Path $p) -ne (Get-GymFileSha256 -Path (Join-Path $sdkDir $n))) { $sdkOk = $false }
            }
            Assert-Check "SDK del fabricante incorporado desde -VendorSdkPath" $sdkOk
            $conn = Get-GymConnectionStrings -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            $expectedConn = "Data Source=$SqlServerInstance;Initial Catalog=$dbName;Integrated Security=True"
            Assert-Check "Configuración GymDbConnection escrita para el entorno" ($conn.ContainsKey("GymDbConnection") -and $conn["GymDbConnection"].connectionString -eq $expectedConn) $(if ($conn.ContainsKey("GymDbConnection")) { $conn["GymDbConnection"].connectionString } else { "sin cadena" })
            $bioCfg = Join-Path $appDir "BiometricApp.exe.config"
            if (Test-Path -LiteralPath $bioCfg) {
                $bioConn = Get-GymConnectionStrings -ConfigPath $bioCfg
                Assert-Check "Paridad de configuración en BiometricApp.exe.config" ($bioConn["GymDbConnection"].connectionString -eq $expectedConn)
            }
            $records = @(Get-ChildItem -LiteralPath (Join-Path $installRoot "estado") -Filter "registro-puesto-*.json" -ErrorAction SilentlyContinue)
            $record = if ($records.Count -gt 0) { Get-Content -LiteralPath ($records | Sort-Object Name | Select-Object -Last 1).FullName -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
            Assert-Check "Registro del puesto: versión, arquitectura, lector/driver y compatibilidad" (
                ($null -ne $record) -and ([string]$record.versionPaquete -eq [string]$manifestV1.version) -and ([string]$record.arquitecturaEnsamblado -eq $archMain) -and
                ($record.PSObject.Properties.Name -contains "lector") -and ($record.PSObject.Properties.Name -contains "compatibilidadLector") -and ([int]$record.bitsProcesoAplicacion -in @(32, 64)) -and ([int]$record.errores -eq 0)
            ) $(if ($record) { "errores=$($record.errores) avisos=$($record.avisos) bits=$($record.bitsProcesoAplicacion) lectores=$(@($record.lector.lectoresDetectados).Count)" } else { "sin registro" })
            $dbChecks = [int](Invoke-SqlScalar $SqlServerInstance $dbName @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Membresias', N'activa') IS NOT NULL AND OBJECT_ID(N'dbo.Operadores') IS NOT NULL AND COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NOT NULL
 AND DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL AND IS_ROLEMEMBER(N'rl_GymAppRuntime', N'$runtimeLogin') = 1
 AND ISNULL(IS_ROLEMEMBER(N'db_datawriter', N'$runtimeLogin'), 0) = 0 AND ISNULL(IS_ROLEMEMBER(N'db_owner', N'$runtimeLogin'), 0) = 0 THEN 1 ELSE 0 END;
"@)
            Assert-Check "Base creada, migrada y con rl_GymAppRuntime para la cuenta de operación" ($dbChecks -eq 1) "Login $runtimeLogin solo en rl_GymAppRuntime"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir))
            Assert-Check "Misma versión sin -Force: no hace cambios" (($r.ExitCode -eq 0) -and ($r.Output -match 'ya est. activa')) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-Force"))
            Assert-Check "Reinstalación sobre base existente: respaldo con Backup-Database.ps1 y migraciones re-ejecutadas" (($r.ExitCode -eq 0) -and ($r.Output -match 'BACKUP_VERIFIED=OK')) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym (reinstalación)" }

            # Arranque de humo: la aplicación instalada abre su ventana de acceso y permanece viva.
            $exe = Join-Path $appDir "Sistema_Gimnasio.exe"
            $proc = $null
            try {
                $proc = Start-Process -FilePath $exe -WorkingDirectory $appDir -PassThru
                Start-Sleep -Seconds 10
                $alive = -not $proc.HasExited
                $detail = if ($alive) { "proceso vivo tras 10 s (ventana de acceso abierta)" } else { "terminó con código $($proc.ExitCode)" }
                Assert-Check "Arranque de humo de la aplicación instalada" $alive $detail
            } finally {
                if ($null -ne $proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 }
            }

            # ---------- 3c. Actualización simulada ----------
            Invoke-SqlNonQuery $SqlServerInstance $dbName "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Ensayo Reversion', 1, 100.00, N'Meses');"
            $custom = @{ GymDbConnection = @{ connectionString = "$expectedConn;Application Name=EnsayoGym"; providerName = "System.Data.SqlClient" } }
            foreach ($cfgName in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
                $p = Join-Path $appDir $cfgName
                if (Test-Path -LiteralPath $p) { Set-GymConnectionStrings -ConfigPath $p -ConnectionStrings $custom }
            }
            $appFingerprintV1 = Get-DirFingerprint $appDir
            $dbFingerprintV1 = Get-DbFingerprint $SqlServerInstance $dbName

            $bin2 = Join-Path $workRoot "bin-v2"
            Copy-Item -LiteralPath (Join-Path $extractV1 "app") -Destination $bin2 -Recurse
            foreach ($n in (Get-GymVendorSdkFileNames)) { Copy-Item -LiteralPath (Join-Path $sdkDir $n) -Destination $bin2 }
            Write-Utf8File (Join-Path $bin2 "ENSAYO_V2.txt") "Binario nuevo del ensayo de actualización"
            $mig2 = Join-Path $workRoot "migraciones-v2"
            Copy-Item -LiteralPath (Join-Path $RepoRoot "database\migrations") -Destination $mig2 -Recurse
            Write-Utf8File (Join-Path $mig2 "900_ensayo_actualizacion.sql") @"
SET NOCOUNT ON;
IF OBJECT_ID(N'dbo.EnsayoActualizacion') IS NULL
    CREATE TABLE dbo.EnsayoActualizacion (id INT IDENTITY(1,1) PRIMARY KEY, nota NVARCHAR(100) NOT NULL);
GO
IF COL_LENGTH(N'dbo.Membresias', N'notaEnsayo') IS NULL
    ALTER TABLE dbo.Membresias ADD notaEnsayo NVARCHAR(50) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM dbo.EnsayoActualizacion)
BEGIN
    INSERT INTO dbo.EnsayoActualizacion (nota) VALUES (N'v2');
    UPDATE dbo.Membresias SET precio = precio + 1 WHERE nombre = N'Plan Ensayo Reversion';
END;
GO
"@ $true
            $v2Version = ([string]$manifestV1.versionBase) + "-ensayo2"
            $r = Invoke-ChildScript $buildScript @("-RepoRoot", $RepoRoot, "-BinDirectory", $bin2, "-MigrationsDirectory", $mig2, "-OutputDirectory", (Join-Path $workRoot "artefactos-v2"), "-Version", $v2Version, "-Commit", [string]$manifestV1.commit)
            $zipV2 = @(Get-ChildItem -LiteralPath (Join-Path $workRoot "artefactos-v2") -Filter "*.zip" -File -ErrorAction SilentlyContinue) | Select-Object -First 1 -ExpandProperty FullName
            Assert-Check "Paquete v2 de ensayo generado (binario y migración nuevos)" (($r.ExitCode -eq 0) -and $zipV2) $(if ($zipV2) { [System.IO.Path]::GetFileName($zipV2) } else { "sin paquete" })
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Build-Package.ps1 v2" }

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir))
            Assert-Check "Actualización v1 -> v2 (código 0)" ($r.ExitCode -eq 0) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym (actualización)" }
            $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $v2Full = "$v2Version+" + ([string]$manifestV1.commit).Substring(0, 7)
            Assert-Check "Estado tras actualizar: activa v2, previa v1 conservada" (
                ([string]$state.actual.version -eq $v2Full) -and ([string]$state.anterior.version -eq [string]$manifestV1.version) -and (Test-Path -LiteralPath (Join-Path $installRoot "app.anterior\Sistema_Gimnasio.exe"))
            ) "actual=$($state.actual.version) anterior=$($state.anterior.version)"
            $prevFp = Get-DirFingerprint (Join-Path $installRoot "app.anterior")
            Assert-Check "Versión previa conservada intacta en app.anterior" ($prevFp -eq $appFingerprintV1) $(if ($prevFp -ne $appFingerprintV1) { Compare-Lines ($appFingerprintV1 -split "`n") ($prevFp -split "`n") } else { "huella idéntica a la v1" })
            Assert-Check "Binarios nuevos activos y SDK del fabricante reutilizado" ((Test-Path -LiteralPath (Join-Path $appDir "ENSAYO_V2.txt")) -and (Test-Path -LiteralPath (Join-Path $appDir "DPUruNet.dll")))
            $connV2 = Get-GymConnectionStrings -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            Assert-Check "Actualización conserva la configuración del puesto" ($connV2["GymDbConnection"].connectionString -match 'Application Name=EnsayoGym')
            $backupRec = $state.respaldoPrevioMigracion
            Assert-Check "Respaldo previo a la migración registrado y verificado" (
                ($null -ne $backupRec) -and ([string]$backupRec.paraVersion -eq $v2Full) -and (Test-Path -LiteralPath ([string]$backupRec.archivo)) -and ((Get-GymFileSha256 -Path ([string]$backupRec.archivo)) -eq [string]$backupRec.sha256)
            ) $(if ($backupRec) { [string]$backupRec.archivo } else { "sin registro" })
            $v2Db = [int](Invoke-SqlScalar $SqlServerInstance $dbName "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoActualizacion') IS NOT NULL AND COL_LENGTH(N'dbo.Membresias', N'notaEnsayo') IS NOT NULL AND (SELECT precio FROM dbo.Membresias WHERE nombre = N'Plan Ensayo Reversion') = 101.00 THEN 1 ELSE 0 END;")
            Assert-Check "Migración de la v2 aplicada (esquema y datos cambiados)" ($v2Db -eq 1)

            # ---------- 3d. Actualización fallida: restauración automática ----------
            $appFingerprintV2 = Get-DirFingerprint $appDir
            $dbFingerprintV2 = Get-DbFingerprint $SqlServerInstance $dbName
            $mig3 = Join-Path $workRoot "migraciones-v3"
            Copy-Item -LiteralPath $mig2 -Destination $mig3 -Recurse
            Write-Utf8File (Join-Path $mig3 "901_ensayo_falla.sql") @"
SET NOCOUNT ON;
CREATE TABLE dbo.EnsayoFallaParcial (id INT NOT NULL);
GO
RAISERROR(N'Falla simulada de migración (ensayo de restauración automática).', 16, 1);
GO
"@ $true
            $bin3 = Join-Path $workRoot "bin-v3"
            Copy-Item -LiteralPath $bin2 -Destination $bin3 -Recurse
            Write-Utf8File (Join-Path $bin3 "ENSAYO_V3.txt") "v3"
            $r = Invoke-ChildScript $buildScript @("-RepoRoot", $RepoRoot, "-BinDirectory", $bin3, "-MigrationsDirectory", $mig3, "-OutputDirectory", (Join-Path $workRoot "artefactos-v3"), "-Version", (([string]$manifestV1.versionBase) + "-ensayo3"), "-Commit", [string]$manifestV1.commit)
            $zipV3 = @(Get-ChildItem -LiteralPath (Join-Path $workRoot "artefactos-v3") -Filter "*.zip" -File -ErrorAction SilentlyContinue) | Select-Object -First 1 -ExpandProperty FullName
            Assert-Check "Paquete v3 de ensayo generado (migración que falla)" (($r.ExitCode -eq 0) -and $zipV3) $(if ($zipV3) { [System.IO.Path]::GetFileName($zipV3) } else { "sin paquete" })
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Build-Package.ps1 v3" }
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV3, "-BackupDirectory", $backupDir))
            $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $dbAfterFail = Get-DbFingerprint $SqlServerInstance $dbName
            Assert-Check "Actualización con migración fallida termina con error" (($r.ExitCode -eq 1) -and ($r.Output -match 'Migraci.n fallida')) "código $($r.ExitCode)"
            if (($r.ExitCode -ne 1) -or ($r.Output -notmatch 'Migraci.n fallida')) { Show-ChildOutput $r "Install-Gym (actualización fallida)" }
            Assert-Check "Tras la falla: sin restos de la migración fallida" ([int](Invoke-SqlScalar $SqlServerInstance $dbName "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoFallaParcial') IS NULL AND OBJECT_ID(N'dbo.EnsayoActualizacion') IS NOT NULL THEN 1 ELSE 0 END;") -eq 1)
            Assert-Check "Tras la falla: base restaurada al estado previo" ($dbAfterFail -eq $dbFingerprintV2) $(if ($dbAfterFail -ne $dbFingerprintV2) { Compare-Lines ($dbFingerprintV2 -split "`n") ($dbAfterFail -split "`n") } else { "huella idéntica a la v2" })
            $appAfterFail = Get-DirFingerprint $appDir
            if ($appAfterFail -ne $appFingerprintV2) { Write-Host "      Diferencias app: $(Compare-Lines ($appFingerprintV2 -split "`n") ($appAfterFail -split "`n"))" }
            Write-Host "      Estado: actual=$($state.actual.version) respaldo.paraVersion=$($state.respaldoPrevioMigracion.paraVersion)"
            Assert-Check "Tras la falla: aplicación activa y respaldo de reversión intactos" (
                ($appAfterFail -eq $appFingerprintV2) -and ([string]$state.actual.version -eq $v2Full) -and ([string]$state.respaldoPrevioMigracion.paraVersion -eq $v2Full) -and -not (Test-Path -LiteralPath (Join-Path $installRoot "app.nueva"))
            )

            # ---------- 3e. Reversión ----------
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            Assert-Check "Reversión v2 -> v1 (código 0)" ($r.ExitCode -eq 0) "código $($r.ExitCode)"
            if (($r.ExitCode -ne 0) -or ($r.Output -notmatch 'RESTORE_DONE|restaurada')) { Show-ChildOutput $r "Install-Gym -Rollback" }
            $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-Check "Estado tras revertir: activa v1, sin previa" (([string]$state.actual.version -eq [string]$manifestV1.version) -and ($null -eq $state.anterior)) "actual=$($state.actual.version)"
            $appAfter = Get-DirFingerprint $appDir
            Assert-Check "Aplicación vuelve exactamente a los binarios de la v1" (($appAfter -eq $appFingerprintV1) -and -not (Test-Path -LiteralPath (Join-Path $appDir "ENSAYO_V2.txt")))
            $connRb = Get-GymConnectionStrings -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            Assert-Check "Reversión conserva la configuración del puesto" ($connRb["GymDbConnection"].connectionString -match 'Application Name=EnsayoGym')
            $dbAfter = Get-DbFingerprint $SqlServerInstance $dbName
            Assert-Check "Base vuelve exactamente al estado previo a la actualización (esquema y datos)" ($dbAfter -eq $dbFingerprintV1) $(if ($dbAfter -ne $dbFingerprintV1) { Compare-Lines ($dbFingerprintV1 -split "`n") ($dbAfter -split "`n") } else { "huella idéntica a la previa" })
            Assert-Check "Tras revertir: sin objetos ni datos de la v2" ([int](Invoke-SqlScalar $SqlServerInstance $dbName "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoActualizacion') IS NULL AND COL_LENGTH(N'dbo.Membresias', N'notaEnsayo') IS NULL AND (SELECT precio FROM dbo.Membresias WHERE nombre = N'Plan Ensayo Reversion') = 100.00 THEN 1 ELSE 0 END;") -eq 1)
            $safety = $state.ultimoRespaldoSeguridadReversion
            if ($null -eq $safety -or -not (Test-Path -LiteralPath ([string]$safety.archivo))) { Write-Host "      instalacion.json: $(Get-Content -LiteralPath $stateFile -Raw)" }
            Assert-Check "Respaldo de seguridad del estado v2 tomado antes de restaurar" (($null -ne $safety) -and (Test-Path -LiteralPath ([string]$safety.archivo)))
            Assert-Check "Rol rl_GymAppRuntime sigue asignado tras restaurar" ([int](Invoke-SqlScalar $SqlServerInstance $dbName "SELECT ISNULL(IS_ROLEMEMBER(N'rl_GymAppRuntime', N'$runtimeLogin'), 0);") -eq 1)

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            Assert-Check "Falla cerrada: segunda reversión sin versión previa" (($r.ExitCode -eq 1) -and ($r.Output -match 'No hay versi.n previa')) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-DiagnoseOnly")
            Assert-Check "Diagnóstico (-DiagnoseOnly) del puesto revertido sin errores" ($r.ExitCode -eq 0) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym -DiagnoseOnly" }
            $history = @($state.historial | ForEach-Object { "$($_.accion):$($_.resultado)" })
            Assert-Check "Historial registra instalación, actualización, fallo y reversión" (
                ($history -contains "instalacion:OK") -and ($history -contains "actualizacion:OK") -and ($history -contains "actualizacion:FALLO") -and ($history -contains "reversion:OK")
            ) ($history -join ", ")
        }
    }
} catch {
    $script:failedChecks++
    $script:totalChecks++
    Write-Host "[FAIL] Excepción no controlada: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkRed
} finally {
    if ($sqlInstanceUsable) {
        foreach ($db in $createdDatabases) {
            try { Remove-DatabaseIfExists $SqlServerInstance $db } catch { Write-Warning "No se pudo eliminar la base de ensayo [$db]: $($_.Exception.Message)" }
        }
        if ($createdLogin) {
            try { Invoke-SqlNonQuery $SqlServerInstance "master" "IF SUSER_ID(N'$createdLogin') IS NOT NULL DROP LOGIN [$createdLogin];" } catch { Write-Warning "No se pudo eliminar el login de ensayo: $($_.Exception.Message)" }
        }
    }
    if ($workRoot -and (Test-Path -LiteralPath $workRoot) -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " Checks: $($script:totalChecks) | PASS: $($script:passedChecks) | FAIL: $($script:failedChecks) | SKIP: $($script:skipped.Count)" -ForegroundColor Cyan
foreach ($s in $script:skipped) { Write-Host "   SKIP: $s" -ForegroundColor DarkYellow }
if ($RequireSql -and $script:skipped.Count -gt 0) {
    Write-Host " -RequireSql: no se permiten secciones omitidas." -ForegroundColor Red
    exit 1
}
if ($script:failedChecks -gt 0) {
    Write-Host " Resultado: $($script:failedChecks) CHECK(S) FALLIDOS" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
Write-Host " Resultado: TODOS LOS CHECKS PASARON" -ForegroundColor Green
Write-Host "=================================================================" -ForegroundColor Cyan
exit 0
