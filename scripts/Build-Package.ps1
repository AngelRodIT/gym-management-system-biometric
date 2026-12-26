<#
.SYNOPSIS
    Genera el paquete versionado (.zip) de Sistema Gimnasio a partir del build Release (Issue #14).
.DESCRIPTION
    Toma la salida de Sistema_Gimnasio\bin\Release y produce:
      - artifacts\SistemaGimnasio-<version>-<commit>-<arquitectura>.zip
      - artifacts\SistemaGimnasio-<version>-<commit>-<arquitectura>.zip.sha256
    El .zip contiene:
      app\        binarios Release (sin .pdb ni documentación XML) SIN el SDK del fabricante.
      database\   esquema inicial y migraciones idempotentes en orden.
      scripts\    Install-Gym.ps1, módulo común, respaldo, simulacro de restauración y privilegios mínimos.
      config\     plantillas de configuración por entorno (sin secretos).
      docs\       manuales de despliegue, diagnóstico y operación.
      vendor-sdk\ LEEME.txt: procedencia, derechos y cómo obtener el SDK/RTE DigitalPersona.
      manifest.json  versión, commit, arquitectura, dependencias, SDK requerido y SHA-256 de cada archivo.

    Las DLL DigitalPersona (DPUruNet.dll, DPCtlUruNet.dll, DPXUru.dll, DPCtlXUru.dll) NO se incluyen porque
    no consta un permiso de redistribución del fabricante. El manifiesto registra su versión de ensamblado y SHA-256
    para que Install-Gym.ps1 verifique las copias obtenidas por el canal oficial (-VendorSdkPath).
.PARAMETER RepoRoot
    Raíz del repositorio (por defecto, el directorio padre de este script).
.PARAMETER BinDirectory
    Salida Release a empaquetar (por defecto Sistema_Gimnasio\bin\Release).
.PARAMETER MigrationsDirectory
    Directorio de migraciones *.sql (por defecto database\migrations).
.PARAMETER OutputDirectory
    Directorio de salida del paquete (por defecto artifacts\ en la raíz del repositorio).
.PARAMETER Version
    Versión explícita. Si se omite: etiqueta vX.Y.Z del commit actual o, en su defecto, AssemblyFileVersion del ejecutable.
.PARAMETER Commit
    SHA del commit. Si se omite se obtiene con git (o GITHUB_SHA).
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Build-Package.ps1
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [string]$BinDirectory = "",
    [string]$MigrationsDirectory = "",
    [string]$OutputDirectory = "",
    [string]$Version = "",
    [string]$Commit = ""
)

$ErrorActionPreference = "Stop"
trap {
    Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.InvocationInfo.PositionMessage -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkRed
    exit 1
}

if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
Import-Module (Join-Path $PSScriptRoot "GymPackage.Common.psm1") -Force

if ([string]::IsNullOrWhiteSpace($BinDirectory)) { $BinDirectory = Join-Path $RepoRoot "Sistema_Gimnasio\bin\Release" }
if ([string]::IsNullOrWhiteSpace($MigrationsDirectory)) { $MigrationsDirectory = Join-Path $RepoRoot "database\migrations" }
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) { $OutputDirectory = Join-Path $RepoRoot "artifacts" }

if (-not (Test-Path -LiteralPath $BinDirectory -PathType Container)) {
    throw "No existe la salida Release '$BinDirectory'. Compile antes con: msbuild Sistema_Gimnasio.sln /t:Build /p:Configuration=Release '/p:Platform=Any CPU'"
}
$BinDirectory = (Resolve-Path -LiteralPath $BinDirectory).Path
$MigrationsDirectory = (Resolve-Path -LiteralPath $MigrationsDirectory).Path

$requiredBinaries = @("Sistema_Gimnasio.exe", "Sistema_Gimnasio.exe.config", "Gym_System.Core.dll")
foreach ($b in $requiredBinaries) {
    if (-not (Test-Path -LiteralPath (Join-Path $BinDirectory $b) -PathType Leaf)) {
        throw "Falta '$b' en '$BinDirectory'. El build Release está incompleto."
    }
}
if (-not ((Test-Path -LiteralPath (Join-Path $BinDirectory "BiometricApp.exe")) -or (Test-Path -LiteralPath (Join-Path $BinDirectory "BiometricApp.dll")))) {
    throw "Falta BiometricApp (exe/dll) en '$BinDirectory'."
}

$exePath = Join-Path $BinDirectory "Sistema_Gimnasio.exe"
$fileVersion = (Get-Item -LiteralPath $exePath).VersionInfo.FileVersion

# --- Versión y commit ---
$assemblyInfoPath = Join-Path $RepoRoot "Sistema_Gimnasio\Properties\AssemblyInfo.cs"
$assemblyInfoVersion = ""
if (Test-Path -LiteralPath $assemblyInfoPath) {
    $m = [regex]::Match((Get-Content -LiteralPath $assemblyInfoPath -Raw), '(?m)^\s*\[assembly:\s*AssemblyFileVersion\("([^"]+)"\)\]')
    if ($m.Success) { $assemblyInfoVersion = $m.Groups[1].Value }
}

if ([string]::IsNullOrWhiteSpace($Commit)) {
    $Commit = ""
    try {
        $gitSha = & git -C $RepoRoot rev-parse HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $gitSha) { $Commit = ([string]$gitSha).Trim() }
    } catch { $Commit = "" }
    if ([string]::IsNullOrWhiteSpace($Commit) -and $env:GITHUB_SHA) { $Commit = $env:GITHUB_SHA }
    if ([string]::IsNullOrWhiteSpace($Commit)) { $Commit = "sincommit" }
}
$shortCommit = if ($Commit.Length -ge 7) { $Commit.Substring(0, 7) } else { $Commit }

$versionSource = "parametro"
if ([string]::IsNullOrWhiteSpace($Version)) {
    $tag = ""
    try {
        $tagOut = & git -C $RepoRoot describe --tags --exact-match HEAD 2>$null
        if ($LASTEXITCODE -eq 0 -and $tagOut) { $tag = ([string]$tagOut).Trim() }
    } catch { $tag = "" }
    if ($tag -match '^v?(\d+\.\d+\.\d+(\.\d+)?)$') {
        $Version = $Matches[1]
        $versionSource = "etiqueta $tag"
    } else {
        if (-not [string]::IsNullOrWhiteSpace($assemblyInfoVersion) -and $assemblyInfoVersion -ne $fileVersion) {
            throw "AssemblyFileVersion de AssemblyInfo.cs ($assemblyInfoVersion) no coincide con el ejecutable compilado ($fileVersion). Recompile antes de empaquetar."
        }
        $Version = $fileVersion
        $versionSource = "AssemblyFileVersion"
    }
}
if ($Version -notmatch '^[0-9A-Za-z][0-9A-Za-z.\-]*$') { throw "Versión inválida para nombre de paquete: '$Version'." }

# --- Arquitectura ---
$architecture = Get-GymPeArchitecture -Path $exePath
$fullVersion = "$Version+$shortCommit"
$packageBaseName = "SistemaGimnasio-$Version-$shortCommit-$architecture"

Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host " Empaquetado de Sistema Gimnasio" -ForegroundColor Cyan
Write-Host "   Versión:       $fullVersion ($versionSource)" -ForegroundColor Cyan
Write-Host "   Arquitectura:  $architecture" -ForegroundColor Cyan
Write-Host "   Origen:        $BinDirectory" -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan

if (-not (Test-Path -LiteralPath $OutputDirectory)) { New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null }
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
$staging = Join-Path $OutputDirectory ("staging-" + [Guid]::NewGuid().ToString("N").Substring(0, 12))
New-Item -ItemType Directory -Path $staging -Force | Out-Null

try {
    $vendorNames = Get-GymVendorSdkFileNames
    $vendorFiles = New-Object System.Collections.Generic.List[object]

    # --- app\ ---
    $appDir = Join-Path $staging "app"
    New-Item -ItemType Directory -Path $appDir -Force | Out-Null
    $excludedPatterns = @('\.pdb$', '\.xml$', '\.vshost\.', '(^|[\\/])app\.publish([\\/]|$)', '\.application$')
    foreach ($f in (Get-ChildItem -LiteralPath $BinDirectory -Recurse -File -Force)) {
        $rel = Get-GymRelativePath -Root $BinDirectory -FullPath $f.FullName
        $skip = $false
        foreach ($p in $excludedPatterns) { if ($rel -match $p) { $skip = $true; break } }
        if ($skip) { continue }
        if ($f.Extension -ieq ".config") {
            $credCheck = Test-GymConfigHasCredentials -ConfigPath $f.FullName
            if ($credCheck.HasCredentials) {
                throw "El archivo '$rel' no puede empaquetarse porque $($credCheck.Reasons -join '; '). El paquete debe incluir únicamente plantillas de configuración sin credenciales."
            }
        }
        if ($vendorNames -contains $f.Name) {
            $vendorFiles.Add([ordered]@{
                nombre = $f.Name
                versionEnsamblado = Get-GymAssemblyVersion -Path $f.FullName
                versionArchivo = [string]$f.VersionInfo.FileVersion
                sha256 = Get-GymFileSha256 -Path $f.FullName
                bytes = $f.Length
            })
            continue
        }
        $dest = Join-Path $appDir ($rel.Replace('/', '\'))
        $destParent = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $destParent)) { New-Item -ItemType Directory -Path $destParent -Force | Out-Null }
        Copy-Item -LiteralPath $f.FullName -Destination $dest
    }
    foreach ($name in $vendorNames) {
        if (-not ($vendorFiles | Where-Object { $_.nombre -ieq $name })) {
            $libCopy = Join-Path $RepoRoot ("libs\" + $name)
            if (Test-Path -LiteralPath $libCopy) {
                $li = Get-Item -LiteralPath $libCopy
                $vendorFiles.Add([ordered]@{ nombre = $name; versionEnsamblado = Get-GymAssemblyVersion -Path $libCopy; versionArchivo = [string]$li.VersionInfo.FileVersion; sha256 = Get-GymFileSha256 -Path $libCopy; bytes = $li.Length })
            }
        }
    }

    # --- database\ ---
    $dbDir = Join-Path $staging "database"
    $migDir = Join-Path $dbDir "migrations"
    New-Item -ItemType Directory -Path $migDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Destination $dbDir
    $migrations = @(Get-ChildItem -LiteralPath $MigrationsDirectory -Filter "*.sql" -File | Sort-Object Name)
    if ($migrations.Count -eq 0) { throw "No se encontraron migraciones en '$MigrationsDirectory'." }
    foreach ($mg in $migrations) {
        if ($mg.Name -notmatch '^\d{3}_[A-Za-z0-9_\-]+\.sql$') { throw "Nombre de migración no válido (se espera NNN_nombre.sql): $($mg.Name)" }
        Copy-Item -LiteralPath $mg.FullName -Destination $migDir
    }

    # --- scripts\ ---
    $scriptsDir = Join-Path $staging "scripts"
    New-Item -ItemType Directory -Path $scriptsDir -Force | Out-Null
    foreach ($s in @("Install-Gym.ps1", "GymPackage.Common.psm1", "Backup-Database.ps1", "backup-database.sql", "restore-drill.sql", "Configure-SqlLeastPrivilege.sql", "Reparar-ProcedimientosSesion.sql", "Initialize-FirstAdmin.ps1")) {
        $src = Join-Path $RepoRoot ("scripts\" + $s)
        if (-not (Test-Path -LiteralPath $src)) { throw "Falta el script requerido para el paquete: scripts\$s" }
        Copy-Item -LiteralPath $src -Destination $scriptsDir
    }

    # --- config\, docs\, vendor-sdk\ ---
    $configDir = Join-Path $staging "config"
    New-Item -ItemType Directory -Path $configDir -Force | Out-Null
    foreach ($t in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot "deploy\entornos") -Filter "*.psd1" -File)) {
        $tData = Import-PowerShellDataFile -LiteralPath $t.FullName
        foreach ($tk in @($tData.Keys)) {
            if ($tk -match '(?i)pass|pwd|secret|token') { throw "La plantilla de entorno '$($t.Name)' no debe contener secretos (clave '$tk')." }
            $tVal = $tData[$tk]
            if ($tVal -is [string] -and $tVal.IndexOf('=') -ge 0) {
                $tCred = Get-GymConnectionStringCredentialKeys -ConnectionString $tVal
                if (-not $tCred.Parsed -or @($tCred.Kinds).Count -gt 0) {
                    throw "La plantilla de entorno '$($t.Name)' contiene credenciales o una cadena no analizable en la clave '$tk'."
                }
            }
        }
        Copy-Item -LiteralPath $t.FullName -Destination $configDir
    }
    $docsDir = Join-Path $staging "docs"
    New-Item -ItemType Directory -Path $docsDir -Force | Out-Null
    foreach ($d in @("DEPLOYMENT.md", "TROUBLESHOOTING.md", "OPERATIONS.md", "OPERADORES_SEGURIDAD.md")) {
        $src = Join-Path $RepoRoot ("Docs\" + $d)
        if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination $docsDir }
    }
    $vendorDir = Join-Path $staging "vendor-sdk"
    New-Item -ItemType Directory -Path $vendorDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot "deploy\vendor-sdk-LEEME.txt") -Destination (Join-Path $vendorDir "LEEME.txt")
    if (Test-Path -LiteralPath (Join-Path $RepoRoot "LICENSE")) { Copy-Item -LiteralPath (Join-Path $RepoRoot "LICENSE") -Destination $staging }

    # --- Arquitectura de cada ensamblado y dependencias ---
    $assemblies = @()
    foreach ($bin in (Get-ChildItem -LiteralPath $appDir -Recurse -File | Where-Object { $_.Extension -in @(".exe", ".dll") })) {
        $assemblies += [ordered]@{ ruta = (Get-GymRelativePath -Root $staging -FullPath $bin.FullName); arquitectura = (Get-GymPeArchitecture -Path $bin.FullName) }
    }
    $nugetPackages = @()
    $packagesConfig = Join-Path $RepoRoot "Sistema_Gimnasio\packages.config"
    if (Test-Path -LiteralPath $packagesConfig) {
        [xml]$pc = Get-Content -LiteralPath $packagesConfig -Raw
        foreach ($p in $pc.packages.package) { $nugetPackages += [ordered]@{ id = $p.id; version = $p.version } }
    }

    # --- Manifiesto ---
    $fileEntries = @()
    foreach ($f in (Get-ChildItem -LiteralPath $staging -Recurse -File -Force | Sort-Object FullName)) {
        $fileEntries += [ordered]@{
            ruta = (Get-GymRelativePath -Root $staging -FullPath $f.FullName)
            sha256 = (Get-GymFileSha256 -Path $f.FullName)
            bytes = $f.Length
        }
    }
    $migrationNames = New-Object System.Collections.Generic.List[string]
    foreach ($mg in $migrations) { $migrationNames.Add([string]$mg.Name) }
    $vendorArray = $vendorFiles.ToArray()
    $nugetArray = [object[]]$nugetPackages
    $assemblyArray = [object[]]$assemblies
    $fileArray = [object[]]$fileEntries

    $arquitectura = [ordered]@{}
    $arquitectura["ensambladoPrincipal"] = $architecture
    $arquitectura["plataformaCompilacion"] = "Any CPU"
    $arquitectura["nota"] = "AnyCPU se ejecuta como proceso de 64 bits en Windows x64 y usa las bibliotecas nativas de 64 bits; AnyCPU-32BitPreferred y x86 usan las de 32 bits. En Windows x64, el RTE x64 del fabricante instala ambas."
    $arquitectura["ensamblados"] = $assemblyArray

    $dependencias = [ordered]@{}
    $dependencias["netFramework"] = ".NET Framework 4.8 (Release >= 528040)"
    $dependencias["sqlServer"] = "SQL Server 2019+ / SQL Server Express 2019+ (sqlcmd requerido para instalar y migrar)"
    $dependencias["windows"] = "Windows 10 1809+ / Windows 11"
    $dependencias["paquetesNuGet"] = $nugetArray
    $dependencias["runtimeFabricante"] = "DigitalPersona U.are.U RTE (HID Global), instalado por el operador desde el canal oficial"

    $sdk = [ordered]@{}
    $sdk["incluido"] = $false
    $sdk["fabricante"] = "HID Global / DigitalPersona (Crossmatch)"
    $sdk["producto"] = "DigitalPersona U.are.U SDK para Windows (envoltorios .NET) y U.are.U RTE"
    $sdk["motivo"] = "No consta en el repositorio una licencia o permiso de redistribución del fabricante para estas DLL; se excluyen del paquete y se obtienen por el canal oficial."
    $sdk["comoObtener"] = "vendor-sdk/LEEME.txt"
    $sdk["archivosRequeridos"] = $vendorArray

    $manifest = [ordered]@{}
    $manifest["formatoManifiesto"] = 1
    $manifest["producto"] = "Sistema Gimnasio"
    $manifest["version"] = $fullVersion
    $manifest["versionBase"] = $Version
    $manifest["versionArchivoEjecutable"] = $fileVersion
    $manifest["origenVersion"] = $versionSource
    $manifest["commit"] = $Commit
    $manifest["configuracion"] = "Release"
    $manifest["fechaEmpaquetadoUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $manifest["arquitectura"] = $arquitectura
    $manifest["dependencias"] = $dependencias
    $manifest["sdkFabricante"] = $sdk
    $manifest["migraciones"] = $migrationNames.ToArray()
    $manifest["archivos"] = $fileArray
    $manifestJson = $manifest | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText((Join-Path $staging "manifest.json"), $manifestJson, (New-Object System.Text.UTF8Encoding($false)))

    # --- Zip + hash ---
    $zipPath = Join-Path $OutputDirectory ($packageBaseName + ".zip")
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory($staging, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    $zipHash = Get-GymFileSha256 -Path $zipPath
    [System.IO.File]::WriteAllText($zipPath + ".sha256", "$zipHash  $([System.IO.Path]::GetFileName($zipPath))`n", (New-Object System.Text.UTF8Encoding($false)))

    Write-Host "[OK] Paquete generado: $zipPath" -ForegroundColor Green
    Write-Host "[OK] SHA-256: $zipHash" -ForegroundColor Green
    Write-Host "[OK] Archivos en manifiesto: $($fileEntries.Count); SDK del fabricante excluido: $(@($vendorFiles | ForEach-Object { $_.nombre }) -join ', ')" -ForegroundColor Green

    [PSCustomObject]@{
        ZipPath = $zipPath
        Sha256 = $zipHash
        Version = $fullVersion
        Architecture = $architecture
        FileCount = $fileEntries.Count
    }
} finally {
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
}
