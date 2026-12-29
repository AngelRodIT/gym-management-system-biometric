<#
.SYNOPSIS
    Funciones comunes del paquete versionado de Sistema Gimnasio (Issue #14).
.DESCRIPTION
    Módulo compartido por scripts/Build-Package.ps1, scripts/Install-Gym.ps1 y scripts/test-paquete.ps1.
    Compatible con Windows PowerShell 5.1 (.NET Framework 4.8). No contiene secretos ni rutas de producción.

    Contenido:
      - Hash SHA-256 de archivos y verificación de integridad del manifiesto del paquete.
      - Detección de arquitectura de ensamblados .NET leyendo la cabecera PE/CLI (AnyCPU, AnyCPU 32 bits preferido, x86, x64).
      - Localización e invocación de sqlcmd con -b (falla cerrada).
      - Fusión de cadenas de conexión entre archivos .exe.config (conservar configuración en actualización y reversión).
      - Diagnóstico del puesto: .NET Framework, arquitectura, lector DigitalPersona, RTE/driver, SDK del fabricante y SQL.
#>



$script:GymDatabaseName = "SistemaGimnasio"
$script:GymVendorSdkFiles = @("DPUruNet.dll", "DPCtlUruNet.dll", "DPXUru.dll", "DPCtlXUru.dll")
$script:GymReaderHardwareId = "USB\VID_05BA&PID_000A"
$script:GymMinNetFrameworkRelease = 528040   # .NET Framework 4.8

function Get-GymDatabaseName { return $script:GymDatabaseName }
function Get-GymVendorSdkFileNames { return ,@($script:GymVendorSdkFiles) }

function Get-GymFileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-GymRelativePath {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$FullPath
    )
    $rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $full = [System.IO.Path]::GetFullPath($FullPath)
    if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "La ruta '$full' no está dentro de '$rootFull'."
    }
    return $full.Substring($rootFull.Length).Replace('\', '/')
}

function Get-GymPeArchitecture {
    <#
    .SYNOPSIS
        Devuelve la arquitectura efectiva de un ensamblado .NET leyendo la cabecera PE y los flags CLI.
        Valores: AnyCPU, AnyCPU-32BitPreferred, x86, x64, ARM64, Nativo-x86, Nativo-x64, Desconocida.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 0x40 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) { return "Desconocida" }
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($peOffset -le 0 -or ($peOffset + 24) -gt $bytes.Length) { return "Desconocida" }
    if ([BitConverter]::ToUInt32($bytes, $peOffset) -ne 0x00004550) { return "Desconocida" }

    $machine = [BitConverter]::ToUInt16($bytes, $peOffset + 4)
    $numberOfSections = [BitConverter]::ToUInt16($bytes, $peOffset + 6)
    $sizeOfOptionalHeader = [BitConverter]::ToUInt16($bytes, $peOffset + 20)
    $optionalHeader = $peOffset + 24
    $magic = [BitConverter]::ToUInt16($bytes, $optionalHeader)
    $dataDirectoryStart = if ($magic -eq 0x20B) { $optionalHeader + 112 } else { $optionalHeader + 96 }
    $clrDirectory = $dataDirectoryStart + (14 * 8)
    $clrRva = [BitConverter]::ToUInt32($bytes, $clrDirectory)
    $clrSize = [BitConverter]::ToUInt32($bytes, $clrDirectory + 4)

    if ($clrRva -eq 0 -or $clrSize -eq 0) {
        switch ($machine) {
            0x014C { return "Nativo-x86" }
            0x8664 { return "Nativo-x64" }
            default { return "Desconocida" }
        }
    }

    $sectionTable = $optionalHeader + $sizeOfOptionalHeader
    $clrOffset = -1
    for ($i = 0; $i -lt $numberOfSections; $i++) {
        $s = $sectionTable + ($i * 40)
        $virtualSize = [BitConverter]::ToUInt32($bytes, $s + 8)
        $virtualAddress = [BitConverter]::ToUInt32($bytes, $s + 12)
        $sizeOfRawData = [BitConverter]::ToUInt32($bytes, $s + 16)
        $pointerToRawData = [BitConverter]::ToUInt32($bytes, $s + 20)
        $span = [Math]::Max($virtualSize, $sizeOfRawData)
        if ($clrRva -ge $virtualAddress -and $clrRva -lt ($virtualAddress + $span)) {
            $clrOffset = [int]($clrRva - $virtualAddress + $pointerToRawData)
            break
        }
    }
    if ($clrOffset -lt 0 -or ($clrOffset + 20) -gt $bytes.Length) { return "Desconocida" }

    $flags = [BitConverter]::ToUInt32($bytes, $clrOffset + 16)
    $ilOnly = ($flags -band 0x1) -ne 0
    $requires32 = ($flags -band 0x2) -ne 0
    $prefers32 = ($flags -band 0x20000) -ne 0

    if ($machine -eq 0x8664) { return "x64" }
    if ($machine -eq 0xAA64) { return "ARM64" }
    if ($machine -eq 0x014C) {
        if ($requires32 -and $prefers32) { return "AnyCPU-32BitPreferred" }
        if ($requires32 -or -not $ilOnly) { return "x86" }
        return "AnyCPU"
    }
    return "Desconocida"
}

function Get-GymProcessBitnessForArchitecture {
    <# Bitness con la que se ejecutará el proceso de la aplicación en este sistema operativo. #>
    param([string]$Architecture, [bool]$Is64BitOs = [Environment]::Is64BitOperatingSystem)
    switch ($Architecture) {
        "x64" { return 64 }
        "x86" { return 32 }
        "AnyCPU-32BitPreferred" { return 32 }
        "AnyCPU" { if ($Is64BitOs) { return 64 } else { return 32 } }
        default { return 0 }
    }
}

function Read-GymManifest {
    param([Parameter(Mandatory = $true)][string]$PackageRoot)
    $manifestPath = Join-Path $PackageRoot "manifest.json"
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "El paquete no contiene manifest.json en '$PackageRoot'."
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $manifest.formatoManifiesto -or [int]$manifest.formatoManifiesto -ne 1) {
        throw "Formato de manifiesto no soportado en '$manifestPath'."
    }
    return $manifest
}

function Get-GymStreamSha256 {
    <# Calcula el SHA-256 leyendo directamente desde un stream abierto (sin reabrir por ruta). #>
    param([Parameter(Mandatory = $true)][System.IO.Stream]$Stream)
    if ($Stream.CanSeek) { $Stream.Position = 0 }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Stream)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
        if ($Stream.CanSeek) { $Stream.Position = 0 }
    }
}

function Open-GymZipStream {
    <#
    .SYNOPSIS
        Abre un paquete .zip una sola vez con FileShare.Read (sin Write ni Delete) para impedir
        que otro proceso lo modifique o reemplace entre el cálculo del SHA-256, la verificación
        del manifiesto y la extracción (cierre de ventana TOCTOU).
    #>
    param([Parameter(Mandatory = $true)][string]$ZipPath)
    $resolved = (Resolve-Path -LiteralPath $ZipPath).Path
    if ([System.IO.Path]::GetExtension($resolved) -ne ".zip") {
        throw "El paquete debe ser un archivo .zip o un directorio extraído: '$resolved'."
    }
    return (New-Object System.IO.FileStream($resolved, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read))
}

function Confirm-GymZipSha256 {
    <#
    .SYNOPSIS
        Verifica el archivo .sha256 publicado junto a un paquete .zip antes de extraerlo.
        Si se pasa -Stream, calcula el SHA-256 directamente sobre ese mismo stream abierto.
        Falla cerrada si falta el archivo .sha256, su formato es inválido o el hash no coincide.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [System.IO.Stream]$Stream = $null
    )
    $resolved = (Resolve-Path -LiteralPath $ZipPath).Path
    $shaPath = "$resolved.sha256"
    if (-not (Test-Path -LiteralPath $shaPath -PathType Leaf)) {
        throw "Falta el archivo de verificación SHA-256 publicado junto al paquete: '$shaPath'. Instalación cancelada sin cambios."
    }
    $lines = @(Get-Content -LiteralPath $shaPath -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -eq 0) {
        throw "El archivo '$shaPath' está vacío; no se puede verificar el paquete."
    }
    $m = [regex]::Match($lines[0], '^\s*([0-9a-fA-F]{64})(?:\s+\*?(.+?))?\s*$')
    if (-not $m.Success) {
        throw "El archivo '$shaPath' no tiene un formato SHA-256 válido."
    }
    $expectedHash = $m.Groups[1].Value.ToLowerInvariant()
    $declaredName = $m.Groups[2].Value.Trim()
    $actualName = [System.IO.Path]::GetFileName($resolved)
    if (-not [string]::IsNullOrWhiteSpace($declaredName) -and -not $declaredName.Equals($actualName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "El archivo '$shaPath' declara '$declaredName' pero el paquete es '$actualName'. Instalación cancelada sin cambios."
    }
    if ($null -ne $Stream) {
        $actualHash = Get-GymStreamSha256 -Stream $Stream
    } else {
        $localStream = Open-GymZipStream -ZipPath $resolved
        try {
            $actualHash = Get-GymStreamSha256 -Stream $localStream
        } finally {
            $localStream.Dispose()
        }
    }
    if ($actualHash -ne $expectedHash) {
        throw "El SHA-256 del paquete '$actualName' no coincide con '$shaPath' (esperado: $expectedHash; real: $actualHash). Instalación cancelada sin cambios."
    }
    return $actualHash
}

function Test-GymPackageIntegrity {
    <#
    .SYNOPSIS
        Verifica que cada archivo del manifiesto exista con el SHA-256 y tamaño declarados y que no haya archivos extra
        (incluidos archivos ocultos o en carpetas ocultas mediante -Force).
        Devuelve una lista de problemas (vacía si el paquete es íntegro).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PackageRoot,
        [Parameter(Mandatory = $true)]$Manifest
    )
    $problems = New-Object System.Collections.Generic.List[string]
    $declared = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $entries = @($Manifest.archivos)
    if ($entries.Count -eq 0) {
        $problems.Add("El manifiesto no declara archivos.")
        return ,$problems
    }
    foreach ($entry in $entries) {
        $rel = [string]$entry.ruta
        if ($rel -match '(^|[\\/])\.\.([\\/]|$)' -or [System.IO.Path]::IsPathRooted($rel)) {
            $problems.Add("Ruta no permitida en manifiesto: $rel")
            continue
        }
        [void]$declared.Add($rel)
        $full = Join-Path $PackageRoot ($rel.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            $problems.Add("Falta archivo declarado: $rel")
            continue
        }
        $actualHash = Get-GymFileSha256 -Path $full
        if ($actualHash -ne ([string]$entry.sha256).ToLowerInvariant()) {
            $problems.Add("SHA-256 no coincide: $rel")
        }
        $actualSize = (Get-Item -LiteralPath $full -Force).Length
        if ([long]$entry.bytes -ne $actualSize) {
            $problems.Add("Tamaño no coincide: $rel")
        }
    }
    $allFiles = @(Get-ChildItem -LiteralPath $PackageRoot -Recurse -File -Force)
    foreach ($f in $allFiles) {
        $rel = Get-GymRelativePath -Root $PackageRoot -FullPath $f.FullName
        if ($rel -ieq "manifest.json") { continue }
        if (-not $declared.Contains($rel)) {
            $problems.Add("Archivo no declarado en manifiesto: $rel")
        }
    }
    return ,$problems
}

function Test-GymZipPackage {
    <#
    .SYNOPSIS
        Verifica un paquete .zip SIN extraerlo ni escribir nada en disco, leyendo el SHA-256 publicado y
        el manifiesto/entradas desde UN ÚNICO FileStream abierto con FileShare.Read (sin ventana TOCTOU):
        comprueba que manifest.json declare exactamente las entradas del archivo con el SHA-256 y tamaño
        registrados (sin rutas con '..', absolutas, duplicadas ni entradas no declaradas).
        Devuelve Sha256 del .zip, Manifest, ManifestSha256 (hash de manifest.json dentro del .zip) y Problems.
        Lanza excepción si falta el .sha256, si no coincide o si no hay manifest.json legible.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [System.IO.Stream]$Stream = $null,
        [scriptblock]$OnAfterHashCheck = $null
    )
    $resolved = (Resolve-Path -LiteralPath $ZipPath).Path
    if ([System.IO.Path]::GetExtension($resolved) -ne ".zip") {
        throw "El paquete debe ser un archivo .zip o un directorio extraído: '$resolved'."
    }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $ownedStream = $null
    if ($null -eq $Stream) {
        $ownedStream = Open-GymZipStream -ZipPath $resolved
        $useStream = $ownedStream
    } else {
        $useStream = $Stream
    }
    $problems = New-Object System.Collections.Generic.List[string]
    $manifest = $null
    $manifestSha = ""
    $zipHash = ""
    try {
        $zipHash = Confirm-GymZipSha256 -ZipPath $resolved -Stream $useStream
        if ($null -ne $OnAfterHashCheck) {
            $null = & $OnAfterHashCheck $resolved
        }
        if ($useStream.CanSeek) { $useStream.Position = 0 }
        $archive = New-Object System.IO.Compression.ZipArchive($useStream, [System.IO.Compression.ZipArchiveMode]::Read, $true)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $entries = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($e in $archive.Entries) {
                $rel = $e.FullName.Replace('\', '/')
                if ($rel -match '(^|/)\.\.(/|$)' -or $rel.StartsWith('/') -or $rel -match '^[A-Za-z]:') {
                    $problems.Add("Entrada no permitida en el .zip: '$($e.FullName)'")
                    continue
                }
                if ($rel.EndsWith('/')) { continue }
                if ($entries.ContainsKey($rel)) {
                    $problems.Add("Entrada duplicada en el .zip: '$($e.FullName)'")
                    continue
                }
                $entries[$rel] = $e
            }
            if (-not $entries.ContainsKey("manifest.json")) {
                throw "El paquete '$resolved' no contiene manifest.json."
            }
            $mEntry = $entries["manifest.json"]
            $mBytes = New-Object System.IO.MemoryStream
            try {
                $mStream = $mEntry.Open()
                try { $mStream.CopyTo($mBytes) } finally { $mStream.Dispose() }
                $rawManifestBytes = $mBytes.ToArray()
            } finally { $mBytes.Dispose() }
            $manifestSha = ([BitConverter]::ToString($sha.ComputeHash($rawManifestBytes)) -replace '-', '').ToLowerInvariant()
            $mText = (New-Object System.Text.UTF8Encoding($false)).GetString($rawManifestBytes).TrimStart([char]0xFEFF)
            $manifest = $mText | ConvertFrom-Json
            if ($null -eq $manifest.formatoManifiesto -or [int]$manifest.formatoManifiesto -ne 1) {
                throw "Formato de manifiesto no soportado en el paquete '$resolved'."
            }
            $declared = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            $declaredEntries = @($manifest.archivos)
            if ($declaredEntries.Count -eq 0) { $problems.Add("El manifiesto no declara archivos.") }
            foreach ($d in $declaredEntries) {
                $rel = ([string]$d.ruta).Replace('\', '/')
                if ($rel -match '(^|/)\.\.(/|$)' -or [System.IO.Path]::IsPathRooted($rel)) {
                    $problems.Add("Ruta no permitida en manifiesto: $rel")
                    continue
                }
                [void]$declared.Add($rel)
                if (-not $entries.ContainsKey($rel)) {
                    $problems.Add("Falta archivo declarado: $rel")
                    continue
                }
                $entry = $entries[$rel]
                if ([long]$d.bytes -ne [long]$entry.Length) { $problems.Add("Tamaño no coincide: $rel") }
                $s = $entry.Open()
                try { $h = ([BitConverter]::ToString($sha.ComputeHash($s)) -replace '-', '').ToLowerInvariant() } finally { $s.Dispose() }
                if ($h -ne ([string]$d.sha256).ToLowerInvariant()) { $problems.Add("SHA-256 no coincide: $rel") }
            }
            foreach ($k in $entries.Keys) {
                if ($k -ieq "manifest.json") { continue }
                if (-not $declared.Contains($k)) { $problems.Add("Archivo no declarado en manifiesto: $k") }
            }
        } finally {
            $sha.Dispose()
            $archive.Dispose()
            if ($useStream.CanSeek) { $useStream.Position = 0 }
        }
    } finally {
        if ($null -ne $ownedStream) { $ownedStream.Dispose() }
    }
    return [PSCustomObject]@{
        Sha256         = $zipHash
        Manifest       = $manifest
        ManifestSha256 = $manifestSha
        Problems       = @($problems)
    }
}

function Test-GymAppDirMatchesManifest {
    <#
    .SYNOPSIS
        Indica si la carpeta de aplicación contiene exactamente los binarios de la entrada app/ del manifiesto
        (mismo conjunto de archivos y SHA-256). Excluye los .config (el instalador conserva connectionStrings) y las DLL
        del SDK del fabricante (se añaden desde -VendorSdkPath). Sirve para saber qué versión hay realmente en 'app'.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$AppDir,
        $Manifest
    )
    if ($null -eq $Manifest -or -not (Test-Path -LiteralPath $AppDir -PathType Container)) { return $false }
    $expected = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in @($Manifest.archivos)) {
        $rel = ([string]$d.ruta).Replace('\', '/')
        if (-not $rel.StartsWith("app/", [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $sub = $rel.Substring(4)
        if ($sub -match '(?i)\.config$') { continue }
        $expected[$sub] = ([string]$d.sha256).ToLowerInvariant()
    }
    if ($expected.Count -eq 0) { return $false }
    $vendor = @($script:GymVendorSdkFiles | ForEach-Object { $_.ToLowerInvariant() })
    $seen = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $AppDir -Recurse -File -Force)) {
        $rel = Get-GymRelativePath -Root $AppDir -FullPath $f.FullName
        if ($rel -match '(?i)\.config$') { continue }
        if ($vendor -contains $f.Name.ToLowerInvariant() -and -not $expected.ContainsKey($rel)) { continue }
        if (-not $expected.ContainsKey($rel)) { return $false }
        if ((Get-GymFileSha256 -Path $f.FullName) -ne $expected[$rel]) { return $false }
        $seen++
    }
    return ($seen -eq $expected.Count)
}

function Expand-GymPackage {
    <#
    .SYNOPSIS
        Extrae un paquete .zip a un directorio nuevo leyendo desde UN ÚNICO FileStream abierto con FileShare.Read
        (o desde -Stream si el llamador ya lo mantiene abierto), verificando su .sha256 publicado antes de extraer.
        Si recibe un directorio, lo devuelve tal cual.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PackagePath,
        [Parameter(Mandatory = $true)][string]$StagingRoot,
        [switch]$SkipZipSha256,
        [System.IO.Stream]$Stream = $null
    )
    $resolved = (Resolve-Path -LiteralPath $PackagePath).Path
    if ($null -eq $Stream -and (Test-Path -LiteralPath $resolved -PathType Container)) { return $resolved }
    if ([System.IO.Path]::GetExtension($resolved) -ne ".zip") {
        throw "El paquete debe ser un archivo .zip o un directorio extraído: '$resolved'."
    }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $ownedStream = $null
    if ($null -eq $Stream) {
        $ownedStream = Open-GymZipStream -ZipPath $resolved
        $useStream = $ownedStream
    } else {
        $useStream = $Stream
    }
    $target = ""
    $createdTarget = $false
    try {
        if (-not $SkipZipSha256) {
            [void](Confirm-GymZipSha256 -ZipPath $resolved -Stream $useStream)
        }
        if (-not (Test-Path -LiteralPath $StagingRoot)) {
            New-Item -ItemType Directory -Path $StagingRoot -Force | Out-Null
        }
        $target = Join-Path $StagingRoot ("paquete-" + [Guid]::NewGuid().ToString("N").Substring(0, 12))
        $targetFull = [System.IO.Path]::GetFullPath($target).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        if ($useStream.CanSeek) { $useStream.Position = 0 }
        $archive = New-Object System.IO.Compression.ZipArchive($useStream, [System.IO.Compression.ZipArchiveMode]::Read, $true)
        try {
            foreach ($entry in $archive.Entries) {
                $entryRel = $entry.FullName.Replace('/', '\')
                if ($entryRel -match '(^|\\)\.\.(\\|$)' -or [System.IO.Path]::IsPathRooted($entryRel)) {
                    throw "Entrada no permitida en el archivo .zip: '$($entry.FullName)'."
                }
                $destCheck = [System.IO.Path]::GetFullPath((Join-Path $target $entryRel))
                if (-not $destCheck.StartsWith($targetFull, [System.StringComparison]::OrdinalIgnoreCase) -and ($destCheck.TrimEnd('\') -ine $targetFull.TrimEnd('\'))) {
                    throw "Entrada fuera del directorio de extracción en el .zip: '$($entry.FullName)'."
                }
            }
            New-Item -ItemType Directory -Path $target -Force | Out-Null
            $createdTarget = $true
            foreach ($entry in $archive.Entries) {
                $entryRel = $entry.FullName.Replace('/', '\')
                $destPath = [System.IO.Path]::GetFullPath((Join-Path $target $entryRel))
                if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\') -or [string]::IsNullOrEmpty($entry.Name)) {
                    if (-not (Test-Path -LiteralPath $destPath)) { New-Item -ItemType Directory -Path $destPath -Force | Out-Null }
                    continue
                }
                $destParent = Split-Path -Parent $destPath
                if (-not (Test-Path -LiteralPath $destParent)) { New-Item -ItemType Directory -Path $destParent -Force | Out-Null }
                $inStream = $entry.Open()
                try {
                    $outStream = New-Object System.IO.FileStream($destPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                    try { $inStream.CopyTo($outStream) } finally { $outStream.Dispose() }
                } finally { $inStream.Dispose() }
            }
        } finally {
            $archive.Dispose()
            if ($useStream.CanSeek) { $useStream.Position = 0 }
        }
    } catch {
        if ($createdTarget -and -not [string]::IsNullOrWhiteSpace($target) -and (Test-Path -LiteralPath $target)) {
            Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    } finally {
        if ($null -ne $ownedStream) { $ownedStream.Dispose() }
    }
    return $target
}

function Test-GymVendorSdkIntegrity {
    <#
    .SYNOPSIS
        Valida que las DLL del SDK DigitalPersona presentes en AppDirectory coincidan exactamente en versión
        de ensamblado y SHA-256 con las declaradas en el manifiesto del paquete.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$AppDirectory,
        [Parameter(Mandatory = $true)]$Manifest,
        [switch]$AllowMissing
    )
    $problems = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Manifest -or $null -eq $Manifest.sdkFabricante -or @($Manifest.sdkFabricante.archivosRequeridos).Count -eq 0) {
        $problems.Add("El manifiesto del paquete no declara metadatos del SDK del fabricante (sdkFabricante.archivosRequeridos).")
        return ,$problems
    }
    $expectedByName = @{}
    foreach ($req in @($Manifest.sdkFabricante.archivosRequeridos)) {
        $expectedByName[([string]$req.nombre).ToLowerInvariant()] = $req
    }
    foreach ($dll in $script:GymVendorSdkFiles) {
        $key = $dll.ToLowerInvariant()
        if (-not $expectedByName.ContainsKey($key)) {
            $problems.Add("El manifiesto no declara la DLL requerida '$dll'.")
            continue
        }
        $expected = $expectedByName[$key]
        $expVer = [string]$expected.versionEnsamblado
        $expSha = ([string]$expected.sha256).ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($expVer) -or $expSha -notmatch '^[0-9a-f]{64}$') {
            $problems.Add("El manifiesto tiene versión o SHA-256 inválido para '$dll'.")
            continue
        }
        $p = Join-Path $AppDirectory $dll
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
            if (-not $AllowMissing) {
                $problems.Add("Falta DLL del SDK DigitalPersona: $dll")
            }
            continue
        }
        $actualVer = Get-GymAssemblyVersion -Path $p
        if ([string]::IsNullOrWhiteSpace($actualVer) -or $actualVer -ne $expVer) {
            $problems.Add("Versión de ensamblado de '$dll' no coincide con el manifiesto (esperada: $expVer; encontrada: $(if ($actualVer) { $actualVer } else { 'ilegible' })).")
        }
        $actualSha = Get-GymFileSha256 -Path $p
        if ($actualSha -ne $expSha) {
            $problems.Add("SHA-256 de '$dll' no coincide con el manifiesto (esperado: $expSha; encontrado: $actualSha).")
        }
    }
    return ,$problems
}

function Find-GymSqlcmd {
    param([string]$SqlcmdPath = "")
    if (-not [string]::IsNullOrWhiteSpace($SqlcmdPath)) {
        if (Test-Path -LiteralPath $SqlcmdPath -PathType Leaf) { return (Resolve-Path -LiteralPath $SqlcmdPath).Path }
        throw "No existe sqlcmd en la ruta indicada: '$SqlcmdPath'."
    }
    $cmd = Get-Command "sqlcmd.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\180\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles(x86)}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\SqlCmd\sqlcmd.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Invoke-GymSqlcmd {
    <#
    .SYNOPSIS
        Ejecuta sqlcmd con -E -b (autenticación integrada, aborta ante error) y devuelve las líneas de salida.
        Lanza excepción si el código de salida es distinto de 0.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SqlcmdExe,
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [string]$Database = "master",
        [string]$InputFile = "",
        [string]$Query = "",
        [string[]]$Variables = @(),
        [string]$Description = "sqlcmd"
    )
    $sqlArgs = New-Object System.Collections.Generic.List[string]
    foreach ($a in @("-S", $ServerInstance, "-E", "-b", "-d", $Database, "-h", "-1", "-W", "-I")) { $sqlArgs.Add($a) }
    if (-not [string]::IsNullOrWhiteSpace($InputFile)) {
        $sqlArgs.Add("-i"); $sqlArgs.Add($InputFile)
    } elseif (-not [string]::IsNullOrWhiteSpace($Query)) {
        $sqlArgs.Add("-Q"); $sqlArgs.Add($Query)
    } else {
        throw "Invoke-GymSqlcmd requiere -InputFile o -Query."
    }
    foreach ($v in $Variables) { $sqlArgs.Add("-v"); $sqlArgs.Add($v) }

    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $SqlcmdExe @($sqlArgs.ToArray()) 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Management.Automation.ErrorRecord]) { $lines.Add($item.Exception.Message) } else { $lines.Add($item.ToString()) }
    }
    if ($exitCode -ne 0) {
        $tail = ($lines | Select-Object -Last 15) -join [Environment]::NewLine
        throw "$Description falló (sqlcmd código $exitCode):$([Environment]::NewLine)$tail"
    }
    return ,$lines
}

function Get-GymSqlScalar {
    param(
        [Parameter(Mandatory = $true)][string]$SqlcmdExe,
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$Query,
        [string]$Database = "master"
    )
    $lines = Invoke-GymSqlcmd -SqlcmdExe $SqlcmdExe -ServerInstance $ServerInstance -Database $Database -Query ("SET NOCOUNT ON; " + $Query) -Description "Consulta escalar"
    $value = $lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
    if ($null -eq $value) { return "" }
    return $value.Trim()
}

function Get-GymConnectionStrings {
    <# Devuelve un hashtable nombre -> @{ connectionString; providerName } leído de un .exe.config. #>
    param([Parameter(Mandatory = $true)][string]$ConfigPath)
    $result = @{}
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return $result }
    [xml]$xml = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8
    $nodes = $xml.SelectNodes("/configuration/connectionStrings/add")
    foreach ($n in $nodes) {
        $result[$n.GetAttribute("name")] = @{
            connectionString = $n.GetAttribute("connectionString")
            providerName = $n.GetAttribute("providerName")
        }
    }
    return $result
}

function Set-GymConnectionStrings {
    <# Reemplaza o agrega las cadenas indicadas en un .exe.config conservando el resto del archivo. #>
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)][hashtable]$ConnectionStrings
    )
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($ConfigPath)
    $configuration = $doc.SelectSingleNode("/configuration")
    if ($null -eq $configuration) { throw "Archivo de configuración inválido (sin <configuration>): '$ConfigPath'." }
    $section = $doc.SelectSingleNode("/configuration/connectionStrings")
    if ($null -eq $section) {
        $section = $doc.CreateElement("connectionStrings")
        [void]$configuration.PrependChild($section)
    }
    foreach ($name in $ConnectionStrings.Keys) {
        $value = $ConnectionStrings[$name]
        $node = $null
        foreach ($candidate in $section.SelectNodes("add")) {
            if ($candidate.GetAttribute("name") -eq $name) { $node = $candidate; break }
        }
        if ($null -eq $node) {
            $node = $doc.CreateElement("add")
            $node.SetAttribute("name", $name)
            [void]$section.AppendChild($node)
        }
        $node.SetAttribute("connectionString", [string]$value.connectionString)
        if (-not [string]::IsNullOrWhiteSpace([string]$value.providerName)) {
            $node.SetAttribute("providerName", [string]$value.providerName)
        }
    }
    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Encoding = New-Object System.Text.UTF8Encoding($false)
    $settings.Indent = $false
    $writer = [System.Xml.XmlWriter]::Create($ConfigPath, $settings)
    try { $doc.Save($writer) } finally { $writer.Close() }
}

function Get-GymConnectionStringsSection {
    <#
    .SYNOPSIS
        Inspecciona la sección <connectionStrings> de un .exe.config, detectando si está cifrada
        (configProtectionProvider o <EncryptedData>) y conservando su XML exacto.
    #>
    param([Parameter(Mandatory = $true)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return [PSCustomObject]@{
            Exists             = $false
            IsEncrypted        = $false
            ProtectionProvider = ""
            RawOuterXml        = ""
            ConnectionStrings  = @{}
        }
    }
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($ConfigPath)
    $section = $doc.SelectSingleNode("/configuration/connectionStrings")
    if ($null -eq $section) {
        return [PSCustomObject]@{
            Exists             = $false
            IsEncrypted        = $false
            ProtectionProvider = ""
            RawOuterXml        = ""
            ConnectionStrings  = @{}
        }
    }
    $provider = $section.GetAttribute("configProtectionProvider")
    $hasEncryptedNode = ($section.SelectNodes(".//*[local-name()='EncryptedData']").Count -gt 0)
    $isEncrypted = (-not [string]::IsNullOrWhiteSpace($provider)) -or $hasEncryptedNode
    $conns = @{}
    if (-not $isEncrypted) {
        foreach ($n in $section.SelectNodes("add")) {
            $conns[$n.GetAttribute("name")] = @{
                connectionString = $n.GetAttribute("connectionString")
                providerName     = $n.GetAttribute("providerName")
            }
        }
    }
    return [PSCustomObject]@{
        Exists             = $true
        IsEncrypted        = $isEncrypted
        ProtectionProvider = $(if ($provider) { $provider } else { "" })
        RawOuterXml        = $section.OuterXml
        ConnectionStrings  = $conns
    }
}

function Set-GymConnectionStringsSection {
    <#
    .SYNOPSIS
        Aplica una sección <connectionStrings> (cifrada verbatim o en texto plano) a un .exe.config.
        Si la sección origen está cifrada, la conserva tal cual y nunca la reemplaza por texto plano.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)]$SectionInfo
    )
    if ($SectionInfo.IsEncrypted) {
        if ([string]::IsNullOrWhiteSpace([string]$SectionInfo.RawOuterXml)) {
            throw "Sección connectionStrings cifrada sin XML origen válido."
        }
        $doc = New-Object System.Xml.XmlDocument
        $doc.PreserveWhitespace = $true
        $doc.Load($ConfigPath)
        $configuration = $doc.SelectSingleNode("/configuration")
        if ($null -eq $configuration) { throw "Archivo de configuración inválido (sin <configuration>): '$ConfigPath'." }
        $srcDoc = New-Object System.Xml.XmlDocument
        $srcDoc.PreserveWhitespace = $true
        $srcDoc.LoadXml([string]$SectionInfo.RawOuterXml)
        $imported = $doc.ImportNode($srcDoc.DocumentElement, $true)
        $existing = $doc.SelectSingleNode("/configuration/connectionStrings")
        if ($null -ne $existing) {
            [void]$configuration.ReplaceChild($imported, $existing)
        } else {
            [void]$configuration.PrependChild($imported)
        }
        $settings = New-Object System.Xml.XmlWriterSettings
        $settings.Encoding = New-Object System.Text.UTF8Encoding($false)
        $settings.Indent = $false
        $writer = [System.Xml.XmlWriter]::Create($ConfigPath, $settings)
        try { $doc.Save($writer) } finally { $writer.Close() }
        return
    }
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($ConfigPath)
    $existing = $doc.SelectSingleNode("/configuration/connectionStrings")
    if ($null -ne $existing -and ((-not [string]::IsNullOrWhiteSpace($existing.GetAttribute("configProtectionProvider"))) -or ($existing.SelectNodes(".//*[local-name()='EncryptedData']").Count -gt 0))) {
        $existing.RemoveAttribute("configProtectionProvider")
        $existing.RemoveAll()
        $settings = New-Object System.Xml.XmlWriterSettings
        $settings.Encoding = New-Object System.Text.UTF8Encoding($false)
        $settings.Indent = $false
        $writer = [System.Xml.XmlWriter]::Create($ConfigPath, $settings)
        try { $doc.Save($writer) } finally { $writer.Close() }
    }
    Set-GymConnectionStrings -ConfigPath $ConfigPath -ConnectionStrings $SectionInfo.ConnectionStrings
}

function Get-GymEffectiveConnectionString {
    <#
    .SYNOPSIS
        Obtiene la cadena GymDbConnection usable desde un .exe.config (en texto plano o descifrada vía
        System.Configuration.ConfigurationManager cuando tiene configProtectionProvider).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$Name = "GymDbConnection"
    )
    $sec = Get-GymConnectionStringsSection -ConfigPath $ConfigPath
    if (-not $sec.Exists) {
        return [PSCustomObject]@{
            Exists              = $false
            IsEncrypted         = $false
            ProtectionProvider  = ""
            ConnectionString    = ""
            ProviderName        = ""
            DecryptionSucceeded = $false
            ErrorMessage        = "No existe la sección <connectionStrings> en '$ConfigPath'."
        }
    }
    if (-not $sec.IsEncrypted) {
        if ($sec.ConnectionStrings.ContainsKey($Name)) {
            return [PSCustomObject]@{
                Exists              = $true
                IsEncrypted         = $false
                ProtectionProvider  = ""
                ConnectionString    = [string]$sec.ConnectionStrings[$Name].connectionString
                ProviderName        = [string]$sec.ConnectionStrings[$Name].providerName
                DecryptionSucceeded = $true
                ErrorMessage        = ""
            }
        }
        return [PSCustomObject]@{
            Exists              = $false
            IsEncrypted         = $false
            ProtectionProvider  = ""
            ConnectionString    = ""
            ProviderName        = ""
            DecryptionSucceeded = $false
            ErrorMessage        = "No existe la cadena '$Name' en '$ConfigPath'."
        }
    }
    try {
        Add-Type -AssemblyName System.Configuration
        $map = New-Object System.Configuration.ExeConfigurationFileMap
        $map.ExeConfigFilename = (Resolve-Path -LiteralPath $ConfigPath).Path
        $cfg = [System.Configuration.ConfigurationManager]::OpenMappedExeConfiguration($map, [System.Configuration.ConfigurationUserLevel]::None)
        $csEntry = $cfg.ConnectionStrings.ConnectionStrings[$Name]
        if ($null -eq $csEntry -or [string]::IsNullOrWhiteSpace($csEntry.ConnectionString)) {
            return [PSCustomObject]@{
                Exists              = $false
                IsEncrypted         = $true
                ProtectionProvider  = $sec.ProtectionProvider
                ConnectionString    = ""
                ProviderName        = ""
                DecryptionSucceeded = $true
                ErrorMessage        = "La sección cifrada no contiene la cadena '$Name'."
            }
        }
        return [PSCustomObject]@{
            Exists              = $true
            IsEncrypted         = $true
            ProtectionProvider  = $sec.ProtectionProvider
            ConnectionString    = [string]$csEntry.ConnectionString
            ProviderName        = [string]$csEntry.ProviderName
            DecryptionSucceeded = $true
            ErrorMessage        = ""
        }
    } catch {
        return [PSCustomObject]@{
            Exists              = $true
            IsEncrypted         = $true
            ProtectionProvider  = $sec.ProtectionProvider
            ConnectionString    = ""
            ProviderName        = ""
            DecryptionSucceeded = $false
            ErrorMessage        = $_.Exception.Message
        }
    }
}

function Get-GymConnectionStringCredentialKeys {
    <#
    .SYNOPSIS
        Analiza una cadena de conexión con System.Data.SqlClient.SqlConnectionStringBuilder (el mismo analizador y
        tabla de sinónimos que usa SqlClient: User ID/Uid/User y Password/Pwd) Y con DbConnectionStringBuilder (para
        cadenas con claves que SqlClient no admite, p. ej. UserName) y devuelve la UNIÓN de los tipos de credencial
        encontrados: "Password" y/o "UserId". Ambos respetan valores entre comillas con ';' dentro; nunca usa regex.
        Devuelve Parsed=$false solo si ninguno de los dos analizadores acepta la cadena.
    #>
    param([string]$ConnectionString)
    $found = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($ConnectionString)) {
        return [PSCustomObject]@{ Parsed = $true; Kinds = @(); Error = "" }
    }
    $errors = New-Object System.Collections.Generic.List[string]
    $anyParsed = $false
    $sqlBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    try {
        $sqlBuilder.set_ConnectionString($ConnectionString)
        $anyParsed = $true
        if (-not [string]::IsNullOrEmpty([string]$sqlBuilder["Password"])) { $found.Add("Password") }
        if (-not [string]::IsNullOrEmpty([string]$sqlBuilder["User ID"])) { $found.Add("UserId") }
    } catch {
        $errors.Add("SqlClient: " + $_.Exception.Message)
    }
    $genericBuilder = New-Object System.Data.Common.DbConnectionStringBuilder
    try {
        $genericBuilder.set_ConnectionString($ConnectionString)
        $anyParsed = $true
        foreach ($key in @($genericBuilder.Keys)) {
            $norm = ([string]$key).Replace(" ", "").ToLowerInvariant()
            $value = [string]$genericBuilder[$key]
            if ([string]::IsNullOrEmpty($value)) { continue }
            if ($norm -eq "password" -or $norm -eq "pwd") {
                if (-not $found.Contains("Password")) { $found.Add("Password") }
            } elseif ($norm -eq "userid" -or $norm -eq "uid" -or $norm -eq "user" -or $norm -eq "username") {
                if (-not $found.Contains("UserId")) { $found.Add("UserId") }
            }
        }
    } catch {
        $errors.Add("DbConnectionStringBuilder: " + $_.Exception.Message)
    }
    if (-not $anyParsed) {
        return [PSCustomObject]@{ Parsed = $false; Kinds = @(); Error = ($errors -join " | ") }
    }
    return [PSCustomObject]@{ Parsed = $true; Kinds = @($found); Error = "" }
}

function Test-GymConfigHasCredentials {
    <#
    .SYNOPSIS
        Comprueba si un archivo .config contiene credenciales (Password/Pwd/User ID/Uid) o una sección cifrada.
        Se usa en Build-Package.ps1 para impedir que el paquete incluya secretos.
    .DESCRIPTION
        Lee el XML con XmlDocument (que resuelve comillas simples o dobles del atributo y las entidades &quot;/&apos;)
        y analiza cada cadena candidata con DbConnectionStringBuilder, nunca con expresiones regulares:
          - el atributo connectionString de cada <add> de <connectionStrings> (si no se puede analizar, falla cerrada);
          - cualquier otro atributo o texto con '=' que el analizador reconozca como cadena de conexión con credenciales.
        Un archivo que no sea XML válido se trata como sospechoso (falla cerrada).
    #>
    param([Parameter(Mandatory = $true)][string]$ConfigPath)
    $reasons = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return [PSCustomObject]@{ HasCredentials = $false; Reasons = @() }
    }
    $addReason = {
        param([string]$Text)
        if (-not $reasons.Contains($Text)) { $reasons.Add($Text) }
    }
    $doc = New-Object System.Xml.XmlDocument
    $doc.XmlResolver = $null
    try {
        $doc.Load($ConfigPath)
    } catch {
        & $addReason "no es XML válido y no se puede comprobar que carezca de credenciales ($($_.Exception.Message))"
        return [PSCustomObject]@{ HasCredentials = $true; Reasons = @($reasons) }
    }
    if ($doc.SelectNodes("//*[@configProtectionProvider]").Count -gt 0 -or $doc.SelectNodes("//*[local-name()='EncryptedData']").Count -gt 0) {
        & $addReason "contiene sección cifrada (configProtectionProvider / EncryptedData)"
    }
    $applyKinds = {
        param($Result)
        if ($Result.Kinds -contains "Password") { & $addReason "contiene parámetro Password/Pwd en cadena de conexión" }
        if ($Result.Kinds -contains "UserId") { & $addReason "contiene parámetro User ID/Uid en cadena de conexión" }
    }
    $connAttrs = New-Object 'System.Collections.Generic.HashSet[System.Xml.XmlNode]'
    foreach ($add in @($doc.SelectNodes("//*[local-name()='connectionStrings']/*[local-name()='add']"))) {
        $attr = $add.Attributes.GetNamedItem("connectionString")
        if ($null -eq $attr) { continue }
        [void]$connAttrs.Add($attr)
        $res = Get-GymConnectionStringCredentialKeys -ConnectionString $attr.Value
        if (-not $res.Parsed) {
            & $addReason "contiene una cadena de conexión que no se puede analizar ($($res.Error)); se rechaza por seguridad"
            continue
        }
        & $applyKinds $res
    }
    foreach ($attr in @($doc.SelectNodes("//@*"))) {
        if ($connAttrs.Contains($attr)) { continue }
        $value = [string]$attr.Value
        if ($value.IndexOf('=') -lt 0) { continue }
        $res = Get-GymConnectionStringCredentialKeys -ConnectionString $value
        if ($res.Parsed) { & $applyKinds $res }
    }
    foreach ($textNode in @($doc.SelectNodes("//text()"))) {
        $value = [string]$textNode.Value
        if ($value.IndexOf('=') -lt 0) { continue }
        $res = Get-GymConnectionStringCredentialKeys -ConnectionString $value.Trim()
        if ($res.Parsed) { & $applyKinds $res }
    }
    return [PSCustomObject]@{
        HasCredentials = ($reasons.Count -gt 0)
        Reasons        = @($reasons)
    }
}

function Get-GymRedactedConnectionString {
    <#
    .SYNOPSIS
        Devuelve la cadena de conexión con Password/Pwd y User ID/Uid sustituidos por *** usando
        System.Data.SqlClient.SqlConnectionStringBuilder (mismo analizador y sinónimos que SqlClient;
        respeta valores entrecomillados con ';' dentro). Si la cadena no es analizable no devuelve nada de ella.
    #>
    param([string]$ConnectionString)
    if ([string]::IsNullOrWhiteSpace($ConnectionString)) { return "" }
    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    try {
        $builder.set_ConnectionString($ConnectionString)
    } catch {
        return "[cadena de conexión no analizable; se oculta completa]"
    }
    # Indexador con las palabras clave canónicas de SqlClient (Password/Pwd -> "Password"; User ID/Uid/User -> "User ID"):
    # en PowerShell, asignar $builder.UserID iría al indexador con la clave no admitida "UserID".
    if (-not [string]::IsNullOrEmpty([string]$builder["Password"])) { $builder["Password"] = "***" }
    if (-not [string]::IsNullOrEmpty([string]$builder["User ID"])) { $builder["User ID"] = "***" }
    return $builder.ConnectionString
}

function Test-GymUncPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    return ($Path.Trim() -match '^\\\\[^\\/:*?"<>|]+\\[^\\/:*?"<>|]+')
}

function Test-GymIsRemoteSqlInstance {
    <#
    .SYNOPSIS
        Indica si una instancia SQL apunta a un servidor remoto (modo red) frente al equipo local.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [string]$ServerMachineName = ""
    )
    if (-not [string]::IsNullOrWhiteSpace($ServerMachineName)) {
        if (-not $ServerMachineName.Trim().Equals($env:COMPUTERNAME, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    $s = $ServerInstance.Trim()
    if ($s -match '^(?i)\(localdb\)\\') { return $false }
    if ($s -match '^(?i)(?:np:|tcp:|lpc:)?(?:\.|\(local\)|localhost|127\.0\.0\.1|\[?::1\]?)(?:\\|,|$)') { return $false }
    $clean = $s -replace '^(?i)(?:tcp:|np:|lpc:)', ''
    $hostPart = ($clean -split '[\\,]')[0].Trim()
    if ([string]::IsNullOrWhiteSpace($hostPart)) { return $false }
    if ($hostPart.Equals($env:COMPUTERNAME, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    try {
        $dnsHost = [System.Net.Dns]::GetHostName()
        if ($hostPart.Equals($dnsHost, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        $fqdn = [System.Net.Dns]::GetHostEntry($dnsHost).HostName
        if (-not [string]::IsNullOrWhiteSpace($fqdn) -and $hostPart.Equals($fqdn, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    } catch {
        # Sin resolución DNS no se puede probar que el host sea este equipo: se trata como remoto (más restrictivo).
        Write-Verbose "No se pudo resolver el nombre DNS local ($($_.Exception.Message)); '$hostPart' se considera remoto."
    }
    return $true
}

# Lectores privados de identidad (no exportados: Export-ModuleMember solo publica *-Gym*). Devuelven family_guid y
# database_guid en minúsculas, o cadenas vacías si sys.database_recovery_status da NULL o no hay fila.
function Read-RecoveryIdentityRow {
    param([Parameter(Mandatory = $true)][System.Data.SqlClient.SqlCommand]$Command)
    $familyGuid = ""; $databaseGuid = ""
    $r = $Command.ExecuteReader()
    try {
        if ($r.Read()) {
            if (-not $r.IsDBNull(0)) { $familyGuid = ([string]$r["FamilyGuid"]).ToLowerInvariant() }
            if (-not $r.IsDBNull(1)) { $databaseGuid = ([string]$r["DatabaseGuid"]).ToLowerInvariant() }
        }
    } finally { $r.Close() }
    return [PSCustomObject]@{ FamilyGuid = $familyGuid; DatabaseGuid = $databaseGuid }
}

function Read-RecoveryIdentityFromMaster {
    # Lectura desde master, sin abrir la base: da NULL si la base está cerrada por AUTO_CLOSE.
    param(
        [Parameter(Mandatory = $true)][System.Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory = $true)][string]$Database
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandTimeout = 30
    $cmd.CommandText = "SELECT CAST(rs.family_guid AS NVARCHAR(64)) AS FamilyGuid, CAST(rs.database_guid AS NVARCHAR(64)) AS DatabaseGuid FROM sys.database_recovery_status rs WHERE rs.database_id = DB_ID(@DbName);"
    [void]$cmd.Parameters.Add("@DbName", [System.Data.SqlDbType]::NVarChar, 128)
    $cmd.Parameters["@DbName"].Value = $Database
    return Read-RecoveryIdentityRow -Command $cmd
}

function Read-RecoveryIdentityInDatabase {
    # Lectura de respaldo DENTRO del contexto de la base ([db].sys.sp_executesql con DB_ID()), lo que la abre si estaba cerrada.
    param(
        [Parameter(Mandatory = $true)][System.Data.SqlClient.SqlConnection]$Connection,
        [Parameter(Mandatory = $true)][string]$Database
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandTimeout = 30
    $cmd.CommandText = @"
DECLARE @proc NVARCHAR(400) = QUOTENAME(@DbName) + N'.sys.sp_executesql';
EXEC @proc N'SELECT CAST(rs.family_guid AS NVARCHAR(64)) AS FamilyGuid, CAST(rs.database_guid AS NVARCHAR(64)) AS DatabaseGuid FROM sys.database_recovery_status rs WHERE rs.database_id = DB_ID();';
"@
    [void]$cmd.Parameters.Add("@DbName", [System.Data.SqlDbType]::NVarChar, 128)
    $cmd.Parameters["@DbName"].Value = $Database
    return Read-RecoveryIdentityRow -Command $cmd
}

function Get-GymPackageMigrationNumber {
    <#
    .SYNOPSIS
        Número de la migración más alta de una carpeta database\migrations (NNN_nombre.sql). 0 si no hay ninguna.
    #>
    param([Parameter(Mandatory = $true)][string]$MigrationsDirectory)
    $max = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $MigrationsDirectory -Filter "*.sql" -File)) {
        if ($f.Name -match '^(\d{3})_') { $max = [Math]::Max($max, [int]$Matches[1]) }
    }
    return $max
}

function Get-GymDatabaseMigrationNumber {
    <#
    .SYNOPSIS
        Número de la migración más alta que consta aplicada en la base (0 si no consta ninguna).
    .DESCRIPTION
        Usa la propiedad extendida GymMigracionAplicada, que registra el instalador al terminar de migrar. Una base migrada
        a mano no la tiene: la 010 se reconoce además por sus objetos (procedimientos de referencias de cobro con @TokenSesion),
        porque una 007 anterior los reemplazaría por los que aceptan un operador declarado (#69).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SqlcmdExe,
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$Database
    )
    $query = "DECLARE @n INT = ISNULL((SELECT TRY_CAST(CAST(value AS NVARCHAR(20)) AS INT) FROM sys.extended_properties WHERE class = 0 AND name = N'GymMigracionAplicada'), 0); " +
        "IF @n < 10 AND EXISTS (SELECT 1 FROM sys.parameters WHERE name = N'@TokenSesion' AND object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P'))) SET @n = 10; " +
        "SELECT N'GYM_MIGRACION=' + CAST(@n AS NVARCHAR(10));"
    $value = Get-GymSqlScalar -SqlcmdExe $SqlcmdExe -ServerInstance $ServerInstance -Database $Database -Query $query
    if ($value -notmatch '^GYM_MIGRACION=(\d+)$') { throw "No se pudo determinar la última migración aplicada en [$Database] (respuesta: '$value')." }
    return [int]$Matches[1]
}

function Set-GymDatabaseMigrationNumber {
    param(
        [Parameter(Mandatory = $true)][string]$SqlcmdExe,
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$Database,
        [Parameter(Mandatory = $true)][int]$Number,
        [System.Data.SqlClient.SqlConnection]$LockConnection = $null
    )
    $query = "SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'GymMigracionAplicada') " +
        "EXEC sys.sp_updateextendedproperty @name = N'GymMigracionAplicada', @value = N'$Number'; " +
        "ELSE EXEC sys.sp_addextendedproperty @name = N'GymMigracionAplicada', @value = N'$Number';"
    if ($null -ne $LockConnection) {
        [void](Invoke-GymLockedScript -Connection $LockConnection -Database $Database -Query $query -Description "Registro de la última migración aplicada")
    } else {
        [void](Invoke-GymSqlcmd -SqlcmdExe $SqlcmdExe -ServerInstance $ServerInstance -Database $Database -Query $query -Description "Registro de la última migración aplicada")
    }
}

function Enter-GymMigrationLock {
    <#
    .SYNOPSIS
        Toma el bloqueo exclusivo de migración de una base y devuelve la conexión que lo mantiene (se libera al cerrarla).
    .DESCRIPTION
        El mutex del puesto no ve a otros equipos. sp_getapplock sí es común a todos los que usan la instancia. Se toma en
        master, con el nombre de la base en el recurso, porque la base puede no existir aún (-InitializeDatabase) y porque una
        compensación la pone en SINGLE_USER WITH ROLLBACK IMMEDIATE, que cortaría una conexión abierta en ella.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$Database,
        [int]$TimeoutSeconds = 30
    )
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b["Data Source"] = $ServerInstance
    $b["Initial Catalog"] = "master"
    $b["Integrated Security"] = $true
    $b["Pooling"] = $false
    $b["Connect Timeout"] = 15
    $b["ConnectRetryCount"] = 0 # una reconexión automática seguiría trabajando sin el bloqueo
    $conn = New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandTimeout = $TimeoutSeconds + 15
        $cmd.CommandText = "DECLARE @r INT; EXEC @r = sys.sp_getapplock @Resource = @Recurso, @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = @Espera; SELECT @r;"
        [void]$cmd.Parameters.AddWithValue("@Recurso", (Get-GymMigrationLockName -Database $Database))
        [void]$cmd.Parameters.AddWithValue("@Espera", $TimeoutSeconds * 1000)
        $result = [int]$cmd.ExecuteScalar()
        if ($result -lt 0) {
            throw "Otro puesto está instalando, actualizando o revirtiendo la base [$Database] en '$ServerInstance' (esperado: $TimeoutSeconds s; sp_getapplock=$result). Espere a que termine y vuelva a intentarlo. Operación cancelada sin cambios."
        }
        return $conn
    } catch {
        $conn.Dispose()
        throw
    }
}

function Get-GymMigrationLockName {
    param([Parameter(Mandatory = $true)][string]$Database)
    return "GymMigracion:" + $Database.ToLowerInvariant()
}

function Test-GymMigrationLock {
    param($Connection, [Parameter(Mandatory = $true)][string]$Database)
    if ($null -eq $Connection -or $Connection.State -ne [System.Data.ConnectionState]::Open) { return $false }
    try {
        $cmd = $Connection.CreateCommand()
        $cmd.CommandTimeout = 15
        $cmd.CommandText = "SELECT APPLOCK_MODE('public', @Recurso, 'Session');"
        [void]$cmd.Parameters.AddWithValue("@Recurso", (Get-GymMigrationLockName -Database $Database))
        return ([string]$cmd.ExecuteScalar() -eq "Exclusive")
    } catch { return $false }
}

function Invoke-GymLockedScript {
    <#
    .SYNOPSIS
        Ejecuta un script .sql (con separadores GO) en la MISMA conexión que mantiene el bloqueo de migración (#83).
    .DESCRIPTION
        El bloqueo es de la sesión. Con sqlcmd los scripts iban en otras conexiones y seguían aplicándose aunque el bloqueo se
        hubiera perdido y otro puesto ya estuviera migrando. Aquí, si la conexión cae, SQL Server suelta el bloqueo y aborta el
        lote a la vez, y los siguientes no llegan a ejecutarse: esta función nunca abre otra conexión.
        Se detiene en el primer lote con error (como sqlcmd -b) y devuelve los mensajes (PRINT). Admite $(Variable), pero no los
        comandos propios de sqlcmd (:r, :setvar).
    #>
    param(
        $Connection,
        [string]$Database = "master",
        [string]$InputFile = "",
        [string]$Query = "",
        [hashtable]$Variables = @{},
        [string]$Description = "script SQL"
    )
    if ($null -eq $Connection -or $Connection.State -ne [System.Data.ConnectionState]::Open) {
        throw "$Description no se ejecutó: se perdió el bloqueo de migración (conexión con SQL Server interrumpida)."
    }
    $text = if (-not [string]::IsNullOrWhiteSpace($InputFile)) { [System.IO.File]::ReadAllText($InputFile) } else { $Query }
    if ([string]::IsNullOrWhiteSpace($text)) { throw "Invoke-GymLockedScript requiere -InputFile o -Query con contenido." }
    foreach ($k in $Variables.Keys) { $text = $text.Replace('$(' + $k + ')', [string]$Variables[$k]) }
    # Cada script empieza con las opciones de una sesión nueva: las que fija el anterior no deben heredarse.
    $batches = @("SET XACT_ABORT OFF; SET NOCOUNT OFF; SET LOCK_TIMEOUT -1;") + [regex]::Split($text, '(?im)^[ \t]*GO[ \t]*\r?$')
    $lines = New-Object System.Collections.Generic.List[string]
    $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler]({
        param($EventSource, $EventData)
        foreach ($l in ($EventData.Message -split "`r?`n")) { $lines.Add($l) }
    }.GetNewClosure())
    $Connection.add_InfoMessage($handler)
    try {
        $Connection.ChangeDatabase($Database)
        foreach ($batch in $batches) {
            if ([string]::IsNullOrWhiteSpace($batch)) { continue }
            $cmd = $Connection.CreateCommand()
            $cmd.CommandTimeout = 0
            $cmd.CommandText = $batch
            [void]$cmd.ExecuteNonQuery()
        }
    } catch {
        $sqlEx = $_.Exception
        while ($null -ne $sqlEx -and $sqlEx -isnot [System.Data.SqlClient.SqlException]) { $sqlEx = $sqlEx.InnerException }
        $detail = if ($null -eq $sqlEx) { $_.Exception.Message } else {
            (@($sqlEx.Errors) | ForEach-Object { "Msg $($_.Number), Level $($_.Class), State $($_.State), Line $($_.LineNumber): $($_.Message)" }) -join [Environment]::NewLine
        }
        # sqlcmd cerraba su sesión al fallar; esta sigue viva y no debe conservar una transacción a medias.
        $alive = $false
        if ($Connection.State -eq [System.Data.ConnectionState]::Open) {
            try {
                $undo = $Connection.CreateCommand()
                $undo.CommandText = "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;"
                [void]$undo.ExecuteNonQuery()
                $alive = $true
            } catch { $detail += " | $($_.Exception.Message)" }
        }
        if (-not $alive) { $detail += " | Se perdió el bloqueo de migración (conexión con SQL Server interrumpida)." }
        throw "$Description falló:$([Environment]::NewLine)$detail"
    } finally {
        $Connection.remove_InfoMessage($handler)
        if ($Connection.State -eq [System.Data.ConnectionState]::Open) {
            # Fuera de la base: una sesión abierta en ella estorba a SINGLE_USER, y APPLOCK_MODE se consulta desde master.
            try { $Connection.ChangeDatabase("master") } catch { Write-Warning "No se pudo volver a master tras '$Description': $($_.Exception.Message)" }
        }
    }
    return ,$lines
}

# Tablas que no son datos del gimnasio: las rellenan los propios scripts (una fila fija cada una).
$script:GymSeedTables = @("dbo.SecretosServidor", "dbo.VersionHuellas")
# Las que cambian solo por tener la aplicación abierta. Lo que se hace en ella consta en dbo.AuditoriaOperaciones.
$script:GymVolatileTables = @("dbo.SesionesOperador", "dbo.IntentosLoginFallidos")

function Get-GymDatabaseSnapshotSql {
    <#
    .SYNOPSIS
        T-SQL que deja en @foto el contenido de la base (#83):
        «nivel=N;fork=G|esquema.tabla=filas:última identidad:huella;...»
    .DESCRIPTION
        Se ejecuta dentro de la base. La huella resume todas las columnas de todas las filas: suma de los SHA-256 de cada fila en
        JSON, así que no depende del orden y una edición la cambia. La última identidad delata altas aunque después se borraran.
        fork (recovery_fork_guid) cambia con cada RESTORE. Si otra sesión tiene bloqueada una tabla más de un minuto, o una tabla
        no se puede resumir, falla: no se da por bueno lo que no se pudo leer.
    #>
    return @'
SET NOCOUNT ON;
SET LOCK_TIMEOUT 60000;
DECLARE @foto NVARCHAR(MAX) = N'nivel=' + ISNULL((SELECT CAST(value AS NVARCHAR(20)) FROM sys.extended_properties WHERE class = 0 AND name = N'GymMigracionAplicada'), N'')
    + N';fork=' + ISNULL((SELECT CAST(recovery_fork_guid AS NVARCHAR(40)) FROM sys.database_recovery_status WHERE database_id = DB_ID()), N'') + N'|';
DECLARE @fotoSql NVARCHAR(MAX) = N'';
SELECT @fotoSql = @fotoSql + N'SELECT @f += N''' + REPLACE(s.name + N'.' + t.name, N'''', N'''''') + N'='' + CAST(COUNT_BIG(*) AS NVARCHAR(20)) + N'':'
    + ISNULL(CONVERT(NVARCHAR(40), ic.last_value), N'') + N':'' + CONVERT(NVARCHAR(16), SUBSTRING(HASHBYTES(''SHA2_256'', CONCAT(SUM(x.a), N''|'', SUM(x.b))), 1, 8), 2) + N'';'' FROM (
SELECT CAST(CAST(SUBSTRING(h.v, 1, 8) AS BIGINT) AS DECIMAL(38, 0)) AS a, CAST(CAST(SUBSTRING(h.v, 9, 8) AS BIGINT) AS DECIMAL(38, 0)) AS b
FROM ' + QUOTENAME(s.name) + N'.' + QUOTENAME(t.name) + N' AS t CROSS APPLY (SELECT HASHBYTES(''SHA2_256'', (SELECT t.* FOR JSON PATH, INCLUDE_NULL_VALUES, WITHOUT_ARRAY_WRAPPER)) AS v) AS h) AS x;
'
FROM sys.tables AS t INNER JOIN sys.schemas AS s ON s.schema_id = t.schema_id
LEFT JOIN sys.identity_columns AS ic ON ic.object_id = t.object_id
WHERE t.is_ms_shipped = 0
ORDER BY s.name, t.name;
EXEC sys.sp_executesql @fotoSql, N'@f NVARCHAR(MAX) OUTPUT', @f = @foto OUTPUT;
IF @foto IS NULL THROW 51022, N'No se pudo resumir el contenido de la base.', 1;
'@
}

function Get-GymDatabaseMarkSql {
    <#
    .SYNOPSIS
        T-SQL que anota en la base (propiedad extendida GymOperacionInstalador) qué operación la va a cambiar y qué contenía (#83).
    .DESCRIPTION
        La evidencia viaja en la propia base y no depende del historial de msdb, que se puede depurar: si otro instalador la
        actualiza, cambia la marca; si alguien la restaura de otro respaldo, desaparece; si se registra algo, cambia el contenido.
    #>
    param([Parameter(Mandatory = $true)][Guid]$Marker)
    return (Get-GymDatabaseSnapshotSql) + @"

DECLARE @marca NVARCHAR(MAX) = N'$($Marker.ToString("D"))|' + @foto;
IF LEN(@marca) > 3700 THROW 51020, N'El resumen del contenido de la base no cabe en su marca; no se modifica la base.', 1;
DECLARE @valor NVARCHAR(3700) = @marca;
IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'GymOperacionInstalador')
    EXEC sys.sp_updateextendedproperty @name = N'GymOperacionInstalador', @value = @valor;
ELSE
    EXEC sys.sp_addextendedproperty @name = N'GymOperacionInstalador', @value = @valor;
"@
}

function Set-GymDatabaseUpdateMark {
    <#
    .SYNOPSIS
        Conserva la marca de una actualización ya migrada como referencia para -Rollback (propiedad GymActualizacionInstalador).
    #>
    param([Parameter(Mandatory = $true)]$Connection, [Parameter(Mandatory = $true)][string]$Database)
    $sql = @'
DECLARE @valor NVARCHAR(3700) = (SELECT CAST(value AS NVARCHAR(3700)) FROM sys.extended_properties WHERE class = 0 AND name = N'GymOperacionInstalador');
IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N'GymActualizacionInstalador')
    EXEC sys.sp_updateextendedproperty @name = N'GymActualizacionInstalador', @value = @valor;
ELSE
    EXEC sys.sp_addextendedproperty @name = N'GymActualizacionInstalador', @value = @valor;
'@
    [void](Invoke-GymLockedScript -Connection $Connection -Database $Database -Query $sql -Description "Registro de la actualización en la base")
}

function Get-GymDatabaseChanges {
    <#
    .SYNOPSIS
        Compara la base con la marca que dejó en ella una operación (#83). Devuelve los cambios encontrados; vacío si ninguno.
    .DESCRIPTION
        Comprueba que la marca es de la operación, que la base no se restauró después, que el nivel de migraciones es el de la marca
        o el que deja la operación (-Level) y que ninguna tabla tiene altas, bajas ni filas modificadas. Las tablas nuevas las crean
        las migraciones.
          -RowsOnly     no compara el contenido de las filas: solo para una base que siguió cerrada a la aplicación mientras la propia
                        operación la migraba (sus migraciones pueden modificar filas).
          -NewDatabase  base creada por la operación: no puede haber filas en ninguna tabla, salvo las que rellenan los scripts.
          -Photo        devuelve el contenido leído, para volver a compararlo más tarde.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connection,
        [Parameter(Mandatory = $true)][string]$Database,
        [string]$Marker = "",
        [string]$Level = "",
        [ValidateSet("GymOperacionInstalador", "GymActualizacionInstalador")][string]$Property = "GymOperacionInstalador",
        [switch]$NewDatabase,
        [switch]$RowsOnly,
        $Photo = $null # [ref]
    )
    $changes = New-Object System.Collections.Generic.List[string]
    $sql = (Get-GymDatabaseSnapshotSql) + @"

DECLARE @marca NVARCHAR(3700) = (SELECT CAST(value AS NVARCHAR(3700)) FROM sys.extended_properties WHERE class = 0 AND name = N'$Property');
PRINT N'GYM_MARCA=' + ISNULL(@marca, N'');
IF LEN(@foto) > 3900 THROW 51021, N'El resumen del contenido de la base es demasiado largo para compararlo.', 1;
PRINT N'GYM_FOTO=' + @foto;
"@
    $out = Invoke-GymLockedScript -Connection $Connection -Database $Database -Query $sql -Description "Comprobación del contenido de [$Database]"
    $markLine = @($out | Where-Object { $_.StartsWith("GYM_MARCA=") }) | Select-Object -Last 1
    $photoLine = @($out | Where-Object { $_.StartsWith("GYM_FOTO=") }) | Select-Object -Last 1
    if ($null -eq $markLine -or $null -eq $photoLine) { throw "No se pudo leer el contenido de la base [$Database]." }
    $photoText = $photoLine.Substring("GYM_FOTO=".Length)
    if ($null -ne $Photo) { $Photo.Value = $photoText }
    $now = ConvertFrom-GymDatabaseSnapshot $photoText
    $markText = $markLine.Substring("GYM_MARCA=".Length)
    $before = $null
    if ([string]::IsNullOrWhiteSpace($Marker)) {
        $changes.Add("la operación la registró una versión anterior del instalador, que no anotaba en la base qué contenía")
    } elseif (-not $markText.StartsWith($Marker + "|", [System.StringComparison]::OrdinalIgnoreCase)) {
        $changes.Add("la base ya no lleva la marca de esta operación: otro puesto la actualizó o se restauró de otro respaldo")
    } else {
        $before = ConvertFrom-GymDatabaseSnapshot $markText.Substring($Marker.Length + 1)
        # Un respaldo tomado después de marcar trae la marca de vuelta al restaurarse. La referencia de -Rollback no lo mira: las
        # compensaciones del propio instalador también restauran, y si el contenido es el mismo no se pierde nada.
        if ($Property -eq "GymOperacionInstalador" -and $before.Fork -and $now.Fork -and $before.Fork -ne $now.Fork) { $changes.Add("la base se restauró de un respaldo después de empezar esta operación") }
    }
    $expectedLevels = @($Level); if ($null -ne $before) { $expectedLevels += $before.Level }
    if (($null -ne $before -or $NewDatabase) -and $expectedLevels -notcontains $now.Level) {
        $changes.Add("su última migración es '$($now.Level)' y no la que dejó esta operación ('$Level')")
    }
    if ($NewDatabase) {
        foreach ($t in $now.Tables.Keys) {
            if ($script:GymSeedTables -notcontains $t -and $now.Tables[$t].Rows -ne "0") { $changes.Add("$t tiene $($now.Tables[$t].Rows) fila(s)") }
        }
    } elseif ($null -ne $before) {
        foreach ($c in (Compare-GymDatabaseSnapshot -Before $before -Now $now -RowsOnly:$RowsOnly)) { $changes.Add($c) }
    }
    return ,$changes
}

function Compare-GymDatabaseSnapshot {
    param([Parameter(Mandatory = $true)]$Before, [Parameter(Mandatory = $true)]$Now, [switch]$RowsOnly)
    foreach ($t in $Before.Tables.Keys) {
        if ($script:GymVolatileTables -contains $t) { continue }
        $old = $Before.Tables[$t]
        if (-not $Now.Tables.Contains($t)) { "falta la tabla $t"; continue }
        $new = $Now.Tables[$t]
        if ($old.Rows -ne $new.Rows) { "$t pasó de $($old.Rows) a $($new.Rows) filas" }
        elseif ($old.Last -ne $new.Last) { "$t tuvo altas que ya no están" }
        elseif (-not $RowsOnly -and $old.Hash -ne $new.Hash) { "$t tiene filas modificadas" }
    }
}

function ConvertFrom-GymDatabaseSnapshot([string]$Text) {
    $m = [regex]::Match($Text, '^nivel=([^|;]*);fork=([^|]*)\|(.*)$')
    if (-not $m.Success) { throw "El resumen del contenido de la base no tiene el formato esperado." }
    $tables = [ordered]@{}
    foreach ($e in [regex]::Matches($m.Groups[3].Value, '([^;]+)=(\d+):([^:;]*):([0-9A-F]*);')) {
        $tables[$e.Groups[1].Value] = [PSCustomObject]@{ Rows = $e.Groups[2].Value; Last = $e.Groups[3].Value; Hash = $e.Groups[4].Value }
    }
    return [PSCustomObject]@{ Level = $m.Groups[1].Value; Fork = $m.Groups[2].Value; Tables = $tables }
}

function Get-GymDatabaseSnapshotCode {
    <#
    .SYNOPSIS
        Código corto del contenido de la base: identifica lo que se mostró al operador antes de confirmar una pérdida (#83).
        -Scope lo ata además a la operación, el respaldo y el puesto: sin eso, el obtenido en un puesto autorizaría en otro la
        restauración de un respaldo distinto (#111).
    #>
    param([Parameter(Mandatory = $true)][string]$Photo, [Parameter(Mandatory = $true)][AllowEmptyString()][string[]]$Scope)
    $p = ConvertFrom-GymDatabaseSnapshot $Photo
    $text = (@($Scope | ForEach-Object { $_.Trim().ToLowerInvariant() }) -join "`n") + "`nnivel=" + $p.Level + "`n" + (@($p.Tables.Keys | Where-Object { $script:GymVolatileTables -notcontains $_ } | ForEach-Object { "$_=$($p.Tables[$_].Rows):$($p.Tables[$_].Last):$($p.Tables[$_].Hash)" }) -join "`n")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text))) -replace '-', '').Substring(0, 12) } finally { $sha.Dispose() }
}

function Get-GymLaterDatabaseActivity {
    <#
    .SYNOPSIS
        Busca en el historial de la instancia (msdb) señales de que otro puesto actualizó o restauró la base después de una
        operación (#83). Devuelve el motivo para no restaurar ni eliminar la base, o "" si no hay ninguno.
    .DESCRIPTION
        Todos los instaladores, también los de paquetes antiguos, respaldan la base antes de migrarla o revertirla, y SQL Server
        anota cada respaldo y restauración en msdb. Un respaldo programado o de la aplicación cuenta igual: no se distingue de
        uno del instalador, y en la duda no se restaura. Se ignoran las instantáneas (VSS), que ningún instalador hace.
        El historial se puede depurar: encontrar algo obliga a detenerse, pero NO encontrar nada no prueba nada. La prueba la da la
        propia base (Get-GymDatabaseChanges).
          - Con -BackupSetGuid: respaldos o restauraciones posteriores a ese respaldo (se excluyen los de -OwnBackupSetGuid).
          - Con -FamilyGuid (base creada por la operación, sin respaldo propio): cualquier respaldo de esa base.
    #>
    param(
        [Parameter(Mandatory = $true)]$Connection,
        [Parameter(Mandatory = $true)][string]$Database,
        [string]$BackupSetGuid = "",
        [string[]]$OwnBackupSetGuid = @(),
        [string]$FamilyGuid = ""
    )
    $reference = if (-not [string]::IsNullOrWhiteSpace($FamilyGuid)) { $FamilyGuid } else { $BackupSetGuid }
    $parsed = [Guid]::Empty
    if (-not [Guid]::TryParse($reference, [ref]$parsed)) { return "La operación no registra la identidad de su respaldo o de su base, y no se puede comprobar si otro puesto la cambió" }
    $cmd = $Connection.CreateCommand()
    $cmd.CommandTimeout = 60
    if (-not [string]::IsNullOrWhiteSpace($FamilyGuid)) {
        $cmd.CommandText = @"
SELECT TOP (1) N'La base se respaldó (' + CONVERT(NVARCHAR(19), backup_finish_date, 120) + N') después de que esta operación la creara'
FROM msdb.dbo.backupset WHERE family_guid = @Ref AND is_snapshot = 0 ORDER BY backup_set_id DESC;
"@
    } else {
        $own = @(@($OwnBackupSetGuid) + $BackupSetGuid | Where-Object { [Guid]::TryParse([string]$_, [ref]([Guid]::Empty)) } | ForEach-Object { "'" + ([Guid]$_).ToString("D") + "'" }) -join ", "
        $cmd.CommandText = @"
DECLARE @Id INT, @Fin DATETIME;
SELECT TOP (1) @Id = backup_set_id, @Fin = backup_finish_date FROM msdb.dbo.backupset WHERE backup_set_uuid = @Ref ORDER BY backup_set_id;
IF @Id IS NULL
    SELECT N'El historial de la instancia (msdb) no contiene el respaldo de esta operación, y no se puede comprobar si otro puesto cambió la base';
ELSE
    SELECT TOP (1) Motivo FROM (
        SELECT backup_finish_date AS Fecha, N'La base se volvió a respaldar (' + CONVERT(NVARCHAR(19), backup_finish_date, 120) + N') después del respaldo de esta operación' AS Motivo
        FROM msdb.dbo.backupset
        WHERE database_name = @Db AND type = 'D' AND is_snapshot = 0 AND backup_set_id > @Id AND backup_set_uuid NOT IN ($own)
        UNION ALL
        SELECT rh.restore_date, N'La base se restauró desde otro respaldo (' + CONVERT(NVARCHAR(19), rh.restore_date, 120) + N') después del respaldo de esta operación'
        FROM msdb.dbo.restorehistory AS rh LEFT JOIN msdb.dbo.backupset AS bs ON bs.backup_set_id = rh.backup_set_id
        WHERE rh.destination_database_name = @Db AND rh.restore_date >= @Fin AND (bs.backup_set_uuid IS NULL OR bs.backup_set_uuid NOT IN ($own))
    ) AS x ORDER BY Fecha DESC;
"@
    }
    [void]$cmd.Parameters.Add("@Ref", [System.Data.SqlDbType]::UniqueIdentifier)
    $cmd.Parameters["@Ref"].Value = $parsed
    [void]$cmd.Parameters.Add("@Db", [System.Data.SqlDbType]::NVarChar, 128)
    $cmd.Parameters["@Db"].Value = $Database
    return [string]$cmd.ExecuteScalar()
}

function Get-GymSqlInstanceInfo {
    <#
    .SYNOPSIS
        Obtiene identidad de la instancia SQL (@@SERVERNAME, MachineName, InstanceName, cuenta de servicio)
        y estado/identidad de la base objetivo (Status, UserAccess, family_guid, database_guid).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [string]$Database = "SistemaGimnasio"
    )
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b["Data Source"] = $ServerInstance
    $b["Initial Catalog"] = "master"
    $b["Integrated Security"] = $true
    $b["Pooling"] = $false
    $b["Connect Timeout"] = 15
    $conn = New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandTimeout = 30
        $cmd.CommandText = @"
SELECT CAST(@@SERVERNAME AS NVARCHAR(256)) AS ServerName,
       CAST(SERVERPROPERTY('MachineName') AS NVARCHAR(256)) AS MachineName,
       CAST(ISNULL(SERVERPROPERTY('InstanceName'), N'') AS NVARCHAR(256)) AS InstanceName,
       CASE WHEN DB_ID(@DbName) IS NULL THEN 0 ELSE 1 END AS DatabaseExists,
       CAST(ISNULL(DATABASEPROPERTYEX(@DbName, 'Status'), N'') AS NVARCHAR(64)) AS DatabaseStatus,
       CAST(ISNULL(DATABASEPROPERTYEX(@DbName, 'UserAccess'), N'') AS NVARCHAR(64)) AS UserAccess;
"@
        [void]$cmd.Parameters.Add("@DbName", [System.Data.SqlDbType]::NVarChar, 128)
        $cmd.Parameters["@DbName"].Value = $Database
        $serverName = ""; $machineName = ""; $instanceName = ""; $dbExists = $false; $dbStatus = ""; $userAccess = ""
        $r = $cmd.ExecuteReader()
        try {
            if ($r.Read()) {
                $serverName = [string]$r["ServerName"]
                $machineName = [string]$r["MachineName"]
                $instanceName = [string]$r["InstanceName"]
                $dbExists = ([int]$r["DatabaseExists"] -eq 1)
                $dbStatus = [string]$r["DatabaseStatus"]
                $userAccess = [string]$r["UserAccess"]
            }
        } finally { $r.Close() }

        $familyGuid = ""; $databaseGuid = ""; $identityError = ""; $serviceError = ""
        if ($dbExists) {
            try {
                $id = Read-RecoveryIdentityFromMaster -Connection $conn -Database $Database
                $familyGuid = $id.FamilyGuid; $databaseGuid = $id.DatabaseGuid
            } catch {
                $identityError = $_.Exception.Message
            }
            if ([string]::IsNullOrWhiteSpace($familyGuid) -and $dbStatus.Equals("ONLINE", [System.StringComparison]::OrdinalIgnoreCase)) {
                # Una base ONLINE con AUTO_CLOSE (predeterminado en LocalDB/Express) que está cerrada devuelve NULL en
                # sys.database_recovery_status consultada desde master. Se relee DENTRO del contexto de la base (lo que la
                # abre) para no tomar una base sana por «identidad desconocida». Si no se puede entrar (SINGLE_USER ocupada,
                # permisos), se conserva el resultado anterior y el error queda en IdentityError.
                try {
                    $id = Read-RecoveryIdentityInDatabase -Connection $conn -Database $Database
                    if (-not [string]::IsNullOrWhiteSpace($id.FamilyGuid)) { $familyGuid = $id.FamilyGuid }
                    if (-not [string]::IsNullOrWhiteSpace($id.DatabaseGuid)) { $databaseGuid = $id.DatabaseGuid }
                } catch {
                    $identityError = (@($identityError, $_.Exception.Message) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join " | "
                }
            }
        }

        $serviceAccount = ""
        try {
            $cmd3 = $conn.CreateCommand()
            $cmd3.CommandTimeout = 15
            $cmd3.CommandText = "SELECT TOP 1 service_account FROM sys.dm_server_services WHERE servicename LIKE N'SQL Server (%' OR servicename = N'SQL Server';"
            $svcObj = $cmd3.ExecuteScalar()
            if ($null -ne $svcObj -and $svcObj -ne [DBNull]::Value) { $serviceAccount = ([string]$svcObj).Trim() }
        } catch {
            $serviceError = $_.Exception.Message
        }

        return [PSCustomObject]@{
            ServerInstance = $ServerInstance
            ServerName     = $serverName
            MachineName    = $machineName
            InstanceName   = $instanceName
            DatabaseName   = $Database
            DatabaseExists = $dbExists
            DatabaseStatus = $dbStatus
            UserAccess     = $userAccess
            FamilyGuid     = $familyGuid
            DatabaseGuid   = $databaseGuid
            ServiceAccount = $serviceAccount
            IdentityError  = $identityError
            ServiceError   = $serviceError
        }
    } finally { $conn.Dispose() }
}

function Get-GymSqlTargetFromConnectionString {
    <#
    .SYNOPSIS
        Se conecta con la cadena de conexión de la aplicación y obtiene @@SERVERNAME, MachineName,
        InstanceName, DB_NAME() y (si tiene permiso) family_guid.
        Con -ConnectToMaster sustituye Initial Catalog por 'master' (para comparar la instancia
        cuando la base de la aplicación aún no existe y se va a crear con -InitializeDatabase).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ConnectionString,
        [switch]$ConnectToMaster
    )
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($ConnectionString)
    $originalCatalog = [string]$b.InitialCatalog
    if ($ConnectToMaster) {
        $b["Initial Catalog"] = "master"
    }
    $b["Pooling"] = $false
    $b["Connect Timeout"] = 15
    $conn = New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandTimeout = 30
        $cmd.CommandText = @"
SELECT CAST(@@SERVERNAME AS NVARCHAR(256)) AS ServerName,
       CAST(SERVERPROPERTY('MachineName') AS NVARCHAR(256)) AS MachineName,
       CAST(ISNULL(SERVERPROPERTY('InstanceName'), N'') AS NVARCHAR(256)) AS InstanceName,
       CAST(DB_NAME() AS NVARCHAR(128)) AS DatabaseName;
"@
        $serverName = ""; $machineName = ""; $instanceName = ""; $dbName = ""
        $r = $cmd.ExecuteReader()
        try {
            if ($r.Read()) {
                $serverName = [string]$r["ServerName"]
                $machineName = [string]$r["MachineName"]
                $instanceName = [string]$r["InstanceName"]
                $dbName = [string]$r["DatabaseName"]
            }
        } finally { $r.Close() }

        $familyGuid = ""; $identityError = ""
        if (-not $ConnectToMaster) {
            try {
                $cmd2 = $conn.CreateCommand()
                $cmd2.CommandTimeout = 15
                $cmd2.CommandText = "SELECT CAST(rs.family_guid AS NVARCHAR(64)) FROM sys.database_recovery_status rs WHERE rs.database_id = DB_ID();"
                $fgObj = $cmd2.ExecuteScalar()
                if ($null -ne $fgObj -and $fgObj -ne [DBNull]::Value) { $familyGuid = ([string]$fgObj).ToLowerInvariant() }
            } catch {
                # El login de la aplicación puede no tener permiso para leer sys.database_recovery_status.
                $identityError = $_.Exception.Message
            }
        }

        return [PSCustomObject]@{
            DataSource        = [string]$b.DataSource
            InitialCatalog    = $originalCatalog
            ConnectedToMaster = [bool]$ConnectToMaster
            ServerName        = $serverName
            MachineName       = $machineName
            InstanceName      = $instanceName
            DatabaseName      = $dbName
            FamilyGuid        = $familyGuid
            IdentityError     = $identityError
        }
    } finally { $conn.Dispose() }
}

function Get-GymBackupHeader {
    <#
    .SYNOPSIS
        Ejecuta RESTORE HEADERONLY FROM DISK sobre el archivo .bak y devuelve ServerName, DatabaseName,
        BindingID, FamilyGUID y BackupSetGUID leídos por nombre de columna.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$BackupFile,
        [int]$CommandTimeout = 60
    )
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b["Data Source"] = $ServerInstance
    $b["Initial Catalog"] = "master"
    $b["Integrated Security"] = $true
    $b["Pooling"] = $false
    $b["Connect Timeout"] = 15
    $conn = New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandTimeout = $CommandTimeout
        $cmd.CommandText = "RESTORE HEADERONLY FROM DISK = @Archivo;"
        [void]$cmd.Parameters.Add("@Archivo", [System.Data.SqlDbType]::NVarChar, 4000)
        $cmd.Parameters["@Archivo"].Value = $BackupFile
        $r = $cmd.ExecuteReader()
        try {
            if (-not $r.Read()) {
                throw "RESTORE HEADERONLY no devolvió cabeceras para '$BackupFile'."
            }
            $rowMap = @{}
            for ($i = 0; $i -lt $r.FieldCount; $i++) {
                $colKey = $r.GetName($i).ToLowerInvariant()
                $rowMap[$colKey] = if ($r.IsDBNull($i)) { "" } else { ([string]$r.GetValue($i)).Trim() }
            }
            $getCol = {
                param([string]$Key)
                $k = $Key.ToLowerInvariant()
                if ($rowMap.ContainsKey($k)) { return [string]$rowMap[$k] }
                return ""
            }
            return [PSCustomObject]@{
                ServerName       = (& $getCol "ServerName")
                DatabaseName     = (& $getCol "DatabaseName")
                BindingID        = (& $getCol "BindingID").ToLowerInvariant()
                FamilyGUID       = (& $getCol "FamilyGUID").ToLowerInvariant()
                BackupSetGUID    = (& $getCol "BackupSetGUID").ToLowerInvariant()
                BackupStartDate  = (& $getCol "BackupStartDate")
                BackupFinishDate = (& $getCol "BackupFinishDate")
            }
        } finally { $r.Close() }
    } finally { $conn.Dispose() }
}

function Test-GymSqlExceptionIsBackupFileNotFound {
    <#
    .SYNOPSIS
        Devuelve $true ÚNICAMENTE si la excepción indica que SQL Server no encontró el archivo de respaldo
        (SqlError 3201 con error del sistema operativo 2 o 3). Devuelve $false ante timeouts (SqlError -2),
        fallos de conexión, acceso denegado (OS error 5) u otras excepciones para no confundirlos con el
        borrado confirmado de la sonda.
    #>
    param([Parameter(Mandatory = $true)][System.Exception]$Exception)
    $cur = $Exception
    $sqlEx = $null
    while ($null -ne $cur) {
        if ($cur -is [System.Data.SqlClient.SqlException]) { $sqlEx = $cur; break }
        $cur = $cur.InnerException
    }
    if ($null -eq $sqlEx) { return $false }
    $has3201 = $false
    $hasFileNotFoundOsErr = $false
    foreach ($err in $sqlEx.Errors) {
        if ($err.Number -eq -2) { return $false }
        if ($err.Number -eq 3201) {
            $has3201 = $true
            if ($err.Message -match '(?i)(?:operating system error|error del sistema operativo)\s*(?:2|3)\s*\(') {
                $hasFileNotFoundOsErr = $true
            }
        }
    }
    return ($has3201 -and $hasFileNotFoundOsErr)
}

$script:GymSharedDirConfirmed = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

function New-GymMasterConnection {
    param([Parameter(Mandatory = $true)][string]$ServerInstance)
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b["Data Source"] = $ServerInstance
    $b["Initial Catalog"] = "master"
    $b["Integrated Security"] = $true
    $b["Pooling"] = $false
    $b["Connect Timeout"] = 15
    $conn = New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    $conn.Open()
    return $conn
}

function Confirm-GymSharedBackupDirectory {
    <#
    .SYNOPSIS
        Comprueba que la CUENTA DEL SERVICIO SQL Server puede escribir en el directorio de respaldos y que el servicio y
        este puesto ven exactamente el mismo directorio.
    .DESCRIPTION
        1. SQL Server escribe una sonda con un BACKUP real: BACKUP DATABASE [model] TO DISK = '<dir>\gym-shared-probe-<guid>.bak'
           WITH COPY_ONLY, CHECKSUM (COPY_ONLY no altera la cadena de respaldos). BACKUP y RESTORE acceden al disco con la
           cuenta del servicio SQL Server, no con el login que conecta, así que no dependen de delegación Kerberos.
        2. SQL Server lee la sonda (RESTORE HEADERONLY, también con la cuenta del servicio) y confirma DatabaseName = model.
        3. Este puesto debe ver ese archivo de nombre aleatorio en la misma ruta (prueba de que es el mismo directorio).
        4. Este puesto borra la sonda y SQL Server deja de verla (RESTORE HEADERONLY debe fallar).
        No se usa OPENROWSET(BULK), que lee con la identidad del login y puede fallar sin delegación aunque el servicio tenga permiso.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$BackupDirectory
    )
    if ($BackupDirectory -match "'") {
        throw "La ruta de respaldo '$BackupDirectory' no puede contener comillas simples."
    }
    $dirFull = [System.IO.Path]::GetFullPath($BackupDirectory).TrimEnd('\')
    $probePath = Join-Path $dirFull ("gym-shared-probe-" + [Guid]::NewGuid().ToString("N") + ".bak")
    if (Test-Path -LiteralPath $probePath) { throw "Ya existe el archivo sonda '$probePath'." }
    $conn = New-GymMasterConnection -ServerInstance $ServerInstance
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandTimeout = 300
        $cmd.CommandText = "BACKUP DATABASE [model] TO DISK = @Archivo WITH COPY_ONLY, INIT, FORMAT, CHECKSUM, NAME = N'GymSharedProbe';"
        [void]$cmd.Parameters.Add("@Archivo", [System.Data.SqlDbType]::NVarChar, 4000)
        $cmd.Parameters["@Archivo"].Value = $probePath
        try {
            [void]$cmd.ExecuteNonQuery()
        } catch {
            throw "La cuenta del servicio SQL Server no pudo escribir la sonda de respaldo en '$dirFull' (BACKUP ... COPY_ONLY): $($_.Exception.Message). Conceda escritura a la cuenta del servicio en la carpeta (y en el recurso compartido en modo red)."
        }
    } finally { $conn.Dispose() }

    $probeRemoved = $false
    try {
        $header = Get-GymBackupHeader -ServerInstance $ServerInstance -BackupFile $probePath
        if (-not $header.DatabaseName.Equals("model", [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "La sonda '$probePath' leída por SQL Server declara la base '$($header.DatabaseName)' y no 'model'."
        }
        if (-not (Test-Path -LiteralPath $probePath -PathType Leaf)) {
            throw "SQL Server escribió la sonda '$probePath', pero este puesto no la ve: el servicio SQL Server y el puesto no ven el mismo directorio de respaldos. Retire la sonda manualmente en el servidor."
        }
        if ((Get-Item -LiteralPath $probePath -Force).Length -le 0) {
            throw "La sonda '$probePath' está vacía vista desde este puesto."
        }
        Remove-Item -LiteralPath $probePath -Force -ErrorAction Stop
        $probeRemoved = $true
    } finally {
        if (-not $probeRemoved -and (Test-Path -LiteralPath $probePath -PathType Leaf)) {
            Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
        }
    }
    $probeConfirmedGone = $false
    $probeCheckErr = ""
    try {
        [void](Get-GymBackupHeader -ServerInstance $ServerInstance -BackupFile $probePath)
    } catch {
        if (Test-GymSqlExceptionIsBackupFileNotFound -Exception $_.Exception) {
            $probeConfirmedGone = $true
        } else {
            $probeCheckErr = $_.Exception.Message
        }
    }
    if (-not $probeConfirmedGone) {
        if (-not [string]::IsNullOrWhiteSpace($probeCheckErr)) {
            throw "No se pudo confirmar que SQL Server dejó de ver la sonda borrada '$probePath' (el error de RESTORE HEADERONLY no corresponde a archivo inexistente, p. ej. timeout o fallo de conexión): $probeCheckErr"
        }
        throw "Este puesto borró la sonda '$probePath', pero SQL Server la sigue leyendo: no ven el mismo directorio de respaldos."
    }
    [void]$script:GymSharedDirConfirmed.Add("$ServerInstance|$dirFull")
}

function Confirm-GymSharedBackupFile {
    <#
    .SYNOPSIS
        Verifica un .bak desde ambos lados antes de usarlo:
          - el directorio que lo contiene está confirmado como compartido (Confirm-GymSharedBackupDirectory, una vez por ejecución);
          - este puesto calcula el SHA-256 del archivo completo y, si se indica, lo compara con -ExpectedSha256;
          - SQL Server, con la cuenta de su servicio, lee su copia completa con RESTORE VERIFYONLY ... WITH CHECKSUM
            (verifica las sumas de comprobación de cada página y del conjunto) y RESTORE HEADERONLY; si se indica,
            el BackupSetGUID debe coincidir con -ExpectedBackupSetGuid.
        Devuelve Sha256 y la cabecera.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$BackupFile,
        [string]$ExpectedSha256 = "",
        [string]$ExpectedBackupSetGuid = ""
    )
    if (-not (Test-Path -LiteralPath $BackupFile -PathType Leaf)) {
        throw "No existe el archivo de respaldo '$BackupFile' desde este puesto."
    }
    if ($BackupFile -match "'") {
        throw "La ruta del archivo de respaldo '$BackupFile' no puede contener comillas simples."
    }
    $full = (Get-Item -LiteralPath $BackupFile -Force).FullName
    $dirFull = [System.IO.Path]::GetDirectoryName($full).TrimEnd('\')
    if (-not $script:GymSharedDirConfirmed.Contains("$ServerInstance|$dirFull")) {
        Confirm-GymSharedBackupDirectory -ServerInstance $ServerInstance -BackupDirectory $dirFull
    }
    $localSha = Get-GymFileSha256 -Path $full
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and $localSha -ne $ExpectedSha256.Trim().ToLowerInvariant()) {
        throw "El SHA-256 completo de '$full' visto por este puesto ($localSha) no coincide con el registrado ($($ExpectedSha256.Trim().ToLowerInvariant()))."
    }
    $conn = New-GymMasterConnection -ServerInstance $ServerInstance
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandTimeout = 0
        $cmd.CommandText = "RESTORE VERIFYONLY FROM DISK = @Archivo WITH CHECKSUM;"
        [void]$cmd.Parameters.Add("@Archivo", [System.Data.SqlDbType]::NVarChar, 4000)
        $cmd.Parameters["@Archivo"].Value = $full
        try {
            [void]$cmd.ExecuteNonQuery()
        } catch {
            throw "SQL Server no pudo verificar su copia de '$full' (RESTORE VERIFYONLY WITH CHECKSUM): $($_.Exception.Message)"
        }
    } finally { $conn.Dispose() }
    $header = Get-GymBackupHeader -ServerInstance $ServerInstance -BackupFile $full
    if (-not [string]::IsNullOrWhiteSpace($ExpectedBackupSetGuid) -and $header.BackupSetGUID -ne $ExpectedBackupSetGuid.Trim().ToLowerInvariant()) {
        throw "RESTORE HEADERONLY de '$full' indica BackupSetGUID '$($header.BackupSetGUID)', distinto del registrado '$($ExpectedBackupSetGuid.Trim().ToLowerInvariant())'."
    }
    return [PSCustomObject]@{ Sha256 = $localSha; Header = $header }
}

function Assert-GymBackupMatchesTarget {
    <#
    .SYNOPSIS
        Antes de restaurar, comprueba que el respaldo registrado existe, conserva su SHA-256, pertenece a la base y a la
        instancia destino (RESTORE HEADERONLY: ServerName, DatabaseName, FamilyGUID, BindingID, BackupSetGUID) y que la base
        destino es la misma (FamilyGUID). La comparación de identidad con la base destino SOLO se omite si la base existe y
        NO está ONLINE (p. ej. RESTORING tras un corte) y se pasó -AllowNonOnlineTarget; si está ONLINE con otra identidad
        se rechaza siempre. Sin -AllowNonOnlineTarget una base existente que no esté ONLINE también se rechaza.
    #>
    param(
        $Backup,
        [Parameter(Mandatory = $true)]$SqlInfo,
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$DatabaseName,
        [switch]$AllowNonOnlineTarget
    )
    if ($null -eq $Backup) { throw "No hay registro de respaldo para restaurar." }
    $file = [string]$Backup.archivo
    if ([string]::IsNullOrWhiteSpace($file) -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "No existe el archivo de respaldo requerido: '$file'."
    }
    $recordedSha = ([string]$Backup.sha256).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($recordedSha)) {
        throw "El registro del respaldo '$file' no contiene SHA-256; restauración cancelada."
    }
    $actualSha = Get-GymFileSha256 -Path $file
    if ($actualSha -ne $recordedSha) {
        throw "El SHA-256 del respaldo '$file' no coincide con el registrado (esperado: $recordedSha; real: $actualSha); restauración cancelada."
    }
    $recServer = [string]$Backup.serverName
    $recDb = [string]$Backup.databaseName
    $recFamily = ([string]$Backup.familyGuid).ToLowerInvariant()
    $recBinding = ([string]$Backup.bindingId).ToLowerInvariant()
    $recSet = ([string]$Backup.backupSetGuid).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($recServer) -or [string]::IsNullOrWhiteSpace($recDb) -or ([string]::IsNullOrWhiteSpace($recFamily) -and [string]::IsNullOrWhiteSpace($recBinding))) {
        throw "El registro del respaldo '$file' no vincula instancia/base/identidad (serverName, databaseName, familyGuid/bindingId); restauración rechazada."
    }
    if (-not $recDb.Equals($DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "El respaldo registrado pertenece a la base '$recDb' y no a '$DatabaseName'; restauración rechazada."
    }
    if (-not ([string]$SqlInfo.ServerName).Equals($recServer, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "La instancia destino '$($SqlInfo.ServerName)' no coincide con la instancia registrada del respaldo ('$recServer'); restauración rechazada."
    }
    if ($SqlInfo.DatabaseExists) {
        $isOnline = ([string]$SqlInfo.DatabaseStatus).Equals("ONLINE", [System.StringComparison]::OrdinalIgnoreCase)
        if ($isOnline) {
            if ([string]::IsNullOrWhiteSpace([string]$SqlInfo.FamilyGuid) -or [string]::IsNullOrWhiteSpace($recFamily)) {
                throw "No se pudo comparar la identidad (FamilyGUID) de la base destino [$DatabaseName] ONLINE con la del respaldo '$file'; restauración rechazada."
            }
            if (([string]$SqlInfo.FamilyGuid).ToLowerInvariant() -ne $recFamily) {
                throw "La base destino [$DatabaseName] en '$($SqlInfo.ServerName)' está ONLINE con FamilyGUID '$($SqlInfo.FamilyGuid)', distinto del respaldo '$recFamily' (es otra base); restauración rechazada."
            }
        } elseif (-not $AllowNonOnlineTarget) {
            throw "La base destino [$DatabaseName] está en estado '$($SqlInfo.DatabaseStatus)' (no ONLINE); solo la recuperación (-RecoverOnly) puede restaurar sobre ella."
        }
    }
    $shared = Confirm-GymSharedBackupFile -ServerInstance $ServerInstance -BackupFile $file -ExpectedSha256 $recordedSha -ExpectedBackupSetGuid $recSet
    $header = $shared.Header
    if (-not $header.DatabaseName.Equals($DatabaseName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "RESTORE HEADERONLY indica base '$($header.DatabaseName)' (se esperaba '$recDb'); restauración rechazada."
    }
    if (-not $header.ServerName.Equals($recServer, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "RESTORE HEADERONLY indica instancia '$($header.ServerName)', distinta de '$($SqlInfo.ServerName)'; restauración rechazada."
    }
    if (-not [string]::IsNullOrWhiteSpace($recFamily) -and $header.FamilyGUID -ne $recFamily) {
        throw "RESTORE HEADERONLY indica FamilyGUID '$($header.FamilyGUID)' distinto del registrado '$recFamily'; restauración rechazada."
    }
    if (-not [string]::IsNullOrWhiteSpace($recBinding) -and $header.BindingID -ne $recBinding) {
        throw "RESTORE HEADERONLY indica BindingID '$($header.BindingID)' distinto del registrado '$recBinding'; restauración rechazada."
    }
}

function ConvertTo-GymSid {
    param([Parameter(Mandatory = $true)][string]$Account)
    $a = $Account.Trim()
    if ($a.StartsWith("*")) { $a = $a.Substring(1) }
    if ($a -match '^S-1-[0-9\-]+$') {
        return (New-Object System.Security.Principal.SecurityIdentifier($a)).Value
    }
    try {
        return (New-Object System.Security.Principal.NTAccount($a)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    } catch {
        throw "No se pudo resolver la cuenta '$Account' a un SID de Windows: $($_.Exception.Message)"
    }
}

function Set-GymOwnerAdministrators {
    <#
    .SYNOPSIS
        Fija BUILTIN\Administradores (S-1-5-32-544) como propietario de la ruta (y, con -Recurse, de todo su contenido)
        sin modificar la DACL. Un operador propietario podría reescribir la DACL aunque no tenga permisos de escritura.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$Recurse
    )
    $admins = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
    $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $items = New-Object System.Collections.Generic.List[object]
    $items.Add($root)
    if ($Recurse -and $root.PSIsContainer) {
        foreach ($child in @(Get-ChildItem -LiteralPath $root.FullName -Recurse -Force -ErrorAction Stop)) { $items.Add($child) }
    }
    foreach ($it in $items) {
        if ($it.PSIsContainer) {
            $sec = New-Object System.Security.AccessControl.DirectorySecurity
            $sec.SetOwner($admins)
            [System.IO.Directory]::SetAccessControl($it.FullName, $sec)
        } else {
            $sec = New-Object System.Security.AccessControl.FileSecurity
            $sec.SetOwner($admins)
            [System.IO.File]::SetAccessControl($it.FullName, $sec)
        }
    }
}

function Test-GymInstallRootAcl {
    <#
    .SYNOPSIS
        Verifica que InstallRoot y TODO su contenido tengan ACL restringida: propietario SYSTEM o Administradores,
        herencia deshabilitada en la raíz, solo SYSTEM y Administradores pueden escribir, y BUILTIN\Users solo
        lectura/ejecución (en staging solo SYSTEM y Administradores).
    #>
    param([Parameter(Mandatory = $true)][string]$InstallRoot)
    $sidSystem = "S-1-5-18"
    $sidAdmins = "S-1-5-32-544"
    $sidUsers = "S-1-5-32-545"
    $writeDangerMask = [int](
        [System.Security.AccessControl.FileSystemRights]::WriteData -bor
        [System.Security.AccessControl.FileSystemRights]::AppendData -bor
        [System.Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [System.Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [System.Security.AccessControl.FileSystemRights]::Delete -bor
        [System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [System.Security.AccessControl.FileSystemRights]::TakeOwnership
    ) -bor 0x40000000 -bor 0x10000000

    $violations = New-Object System.Collections.Generic.List[string]
    $fullRoot = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $stagingFull = (Join-Path $fullRoot "staging").TrimEnd('\')
    $counter = @{ n = 0 }

    $inspect = {
        param([string]$TargetPath, [bool]$RequireProtected, [bool]$AllowUsersReadOnly)
        $counter.n++
        try {
            $acl = Get-Acl -LiteralPath $TargetPath -ErrorAction Stop
        } catch {
            $violations.Add("$TargetPath [Get-Acl falló: $($_.Exception.Message)]")
            return
        }
        if ($null -eq $acl -or $null -eq $acl.Access) {
            $violations.Add("$TargetPath [ACL vacía o ilegible]")
            return
        }
        $ownerSid = ""
        try {
            $ownerRef = $acl.GetOwner([System.Security.Principal.SecurityIdentifier])
            if ($null -ne $ownerRef) { $ownerSid = $ownerRef.Value }
        } catch {
            $violations.Add("$TargetPath [propietario no resoluble: $($_.Exception.Message)]")
        }
        if ($ownerSid -ne $sidSystem -and $ownerSid -ne $sidAdmins) {
            $violations.Add("$TargetPath [propietario no autorizado: $(if ($ownerSid) { $ownerSid } else { 'desconocido' }) (solo SYSTEM o Administradores)]")
        }
        if ($RequireProtected -and -not [bool]$acl.AreAccessRulesProtected) {
            $violations.Add("$TargetPath [herencia de permisos habilitada]")
        }
        $hasSystem = $false; $hasAdmins = $false
        foreach ($rule in $acl.Access) {
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
            $sidVal = ""
            try {
                $sidVal = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
            } catch {
                $violations.Add("$TargetPath [$($rule.IdentityReference.Value): SID no resoluble]")
                continue
            }
            if ($sidVal -eq $sidSystem) { $hasSystem = $true; continue }
            if ($sidVal -eq $sidAdmins) { $hasAdmins = $true; continue }
            if ($AllowUsersReadOnly -and $sidVal -eq $sidUsers) {
                $rightsInt = [int]$rule.FileSystemRights
                if (($rightsInt -band $writeDangerMask) -ne 0) {
                    $violations.Add("$TargetPath [BUILTIN\Users tiene permisos de escritura/control: $($rule.FileSystemRights)]")
                }
                continue
            }
            $violations.Add("$TargetPath [principal no autorizado: $($rule.IdentityReference.Value) ($sidVal) [$($rule.FileSystemRights)]]")
        }
        if ($RequireProtected) {
            if (-not $hasSystem) { $violations.Add("$TargetPath [falta ACE Allow para SYSTEM]") }
            if (-not $hasAdmins) { $violations.Add("$TargetPath [falta ACE Allow para Administradores]") }
        }
    }

    & $inspect $fullRoot $true $true
    $topItems = @()
    try {
        $topItems = @(Get-ChildItem -LiteralPath $fullRoot -Force -ErrorAction Stop)
    } catch {
        $violations.Add("$fullRoot [no se pudo enumerar el contenido: $($_.Exception.Message)]")
    }
    foreach ($top in $topItems) {
        $isStaging = $top.PSIsContainer -and ($top.FullName.TrimEnd('\') -ieq $stagingFull)
        & $inspect $top.FullName $isStaging (-not $isStaging)
        if ($top.PSIsContainer) {
            $children = @()
            try {
                $children = @(Get-ChildItem -LiteralPath $top.FullName -Recurse -Force -ErrorAction Stop)
            } catch {
                $violations.Add("$($top.FullName) [no se pudo enumerar el subárbol: $($_.Exception.Message)]")
            }
            foreach ($child in $children) {
                & $inspect $child.FullName $false (-not $isStaging)
            }
        }
    }
    return [PSCustomObject]@{
        Path         = $fullRoot
        Compliant    = ($violations.Count -eq 0)
        Violations   = @($violations)
        ItemsChecked = $counter.n
    }
}

function Set-GymInstallRootAcl {
    <#
    .SYNOPSIS
        Aplica y verifica la ACL NTFS restringida en InstallRoot (propietario Administradores en la raíz y en todo su
        contenido; SYSTEM y Administradores: Control total; BUILTIN\Users: Lectura y ejecución; staging: solo SYSTEM y
        Administradores; herencia deshabilitada en la raíz). Falla cerrada si no se puede asegurar.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$InstallRoot,
        [string]$ResetSubPathOnly = ""
    )
    $sidSystem = "S-1-5-18"
    $sidAdmins = "S-1-5-32-544"
    $sidUsers = "S-1-5-32-545"
    $inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $fullRoot = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $icacls = Join-Path $env:SystemRoot "System32\icacls.exe"

    if (-not [string]::IsNullOrWhiteSpace($ResetSubPathOnly)) {
        if (Test-Path -LiteralPath $ResetSubPathOnly) {
            Set-GymOwnerAdministrators -Path $ResetSubPathOnly -Recurse
            $resetOut = & $icacls $ResetSubPathOnly /reset /T /C /Q 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "No se pudo restablecer la ACL en '$ResetSubPathOnly' (icacls código $LASTEXITCODE): $($resetOut -join ' ')"
            }
        }
    } else {
        $sec = New-Object System.Security.AccessControl.DirectorySecurity
        $sec.SetOwner((New-Object System.Security.Principal.SecurityIdentifier($sidAdmins)))
        $sec.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($sidSystem, $sidAdmins)) {
            $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
        }
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sidUsers)),
            [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inherit, $prop, $allow)))
        [System.IO.Directory]::SetAccessControl($fullRoot, $sec)

        # Propietario Administradores en todo el contenido (antes de restablecer DACL: un propietario operador podría reescribirla)
        Set-GymOwnerAdministrators -Path $fullRoot -Recurse

        foreach ($item in @(Get-ChildItem -LiteralPath $fullRoot -Force -ErrorAction Stop)) {
            if ($item.PSIsContainer -and $item.Name -ieq "staging") { continue }
            $resetArgs = @($item.FullName, "/reset", "/C", "/Q")
            if ($item.PSIsContainer) { $resetArgs += "/T" }
            $resetOut = & $icacls @resetArgs 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "No se pudo restablecer la ACL en '$($item.FullName)' (icacls código $LASTEXITCODE): $($resetOut -join ' ')"
            }
        }

        $stagingDir = Join-Path $fullRoot "staging"
        if (Test-Path -LiteralPath $stagingDir -PathType Container) {
            $stgSec = New-Object System.Security.AccessControl.DirectorySecurity
            $stgSec.SetOwner((New-Object System.Security.Principal.SecurityIdentifier($sidAdmins)))
            $stgSec.SetAccessRuleProtection($true, $false)
            foreach ($sid in @($sidSystem, $sidAdmins)) {
                $stgSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                    [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
            }
            [System.IO.Directory]::SetAccessControl($stagingDir, $stgSec)
            foreach ($sItem in @(Get-ChildItem -LiteralPath $stagingDir -Force -ErrorAction Stop)) {
                $rArgs = @($sItem.FullName, "/reset", "/C", "/Q")
                if ($sItem.PSIsContainer) { $rArgs += "/T" }
                $rOut = & $icacls @rArgs 2>&1
                if ($LASTEXITCODE -ne 0) {
                    throw "No se pudo restablecer la ACL en '$($sItem.FullName)' (icacls código $LASTEXITCODE): $($rOut -join ' ')"
                }
            }
        }
    }

    $verify = Test-GymInstallRootAcl -InstallRoot $fullRoot
    if (-not $verify.Compliant) {
        throw ("No se pudo asegurar la ACL restringida en '$fullRoot': " + ($verify.Violations -join "; "))
    }
    return $verify
}

function Set-GymBackupDirectoryAcl {
    <#
    .SYNOPSIS
        Aplica ACL NTFS restringida a un directorio de respaldos recién creado (SYSTEM y Administradores:
        Control total; cuentas de servicio en AllowedPrincipals: Modificar; herencia deshabilitada).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$BackupDirectory,
        [string[]]$AllowedPrincipals = @()
    )
    $sidSystem = "S-1-5-18"
    $sidAdmins = "S-1-5-32-544"
    $inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $fullPath = [System.IO.Path]::GetFullPath($BackupDirectory).TrimEnd('\')

    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetOwner((New-Object System.Security.Principal.SecurityIdentifier($sidAdmins)))
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($sidSystem, $sidAdmins)) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sid)),
            [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
    }
    $added = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $AllowedPrincipals) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        foreach ($part in ($entry -split ';')) {
            if ([string]::IsNullOrWhiteSpace($part)) { continue }
            $sidVal = ConvertTo-GymSid -Account $part
            if ($sidVal -ne $sidSystem -and $sidVal -ne $sidAdmins -and -not $added.Contains($sidVal)) {
                $added.Add($sidVal)
                $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier($sidVal)),
                    [System.Security.AccessControl.FileSystemRights]::Modify, $inherit, $prop, $allow)))
            }
        }
    }
    [System.IO.Directory]::SetAccessControl($fullPath, $sec)
}

function Get-GymNetFrameworkRelease {
    try {
        $key = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full" -Name Release -ErrorAction Stop
        return [int]$key.Release
    } catch {
        return 0
    }
}

function Get-GymSystemDirectories {
    <# Rutas reales de System32 (64 bits) y SysWOW64 (32 bits) aunque PowerShell corra en 32 bits. #>
    $windir = $env:windir
    if ([Environment]::Is64BitOperatingSystem) {
        $sys64 = if ([Environment]::Is64BitProcess) { Join-Path $windir "System32" } else { Join-Path $windir "Sysnative" }
        return @{ Bits64 = $sys64; Bits32 = (Join-Path $windir "SysWOW64") }
    }
    return @{ Bits64 = $null; Bits32 = (Join-Path $windir "System32") }
}

function Get-GymReaderInventory {
    <# Inventario del lector DigitalPersona, su driver y el RTE/SDK instalado. Nunca lanza excepción. #>
    # Construcción clave a clave: PowerShell 5.1 falla ("Argument types do not match") con literales [ordered] anidados.
    $nativas = [ordered]@{}
    $inventory = [ordered]@{}
    $inventory["lectoresDetectados"] = @()
    $inventory["drivers"] = @()
    $inventory["rteInstalado"] = @()
    $inventory["bibliotecasNativas"] = $nativas
    try {
        $devices = @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.PNPDeviceID -like ($script:GymReaderHardwareId + "*") })
        foreach ($d in $devices) {
            $inventory.lectoresDetectados += [ordered]@{ nombre = $d.Name; idHardware = $d.PNPDeviceID; estado = $d.Status; codigoError = $d.ConfigManagerErrorCode }
        }
        if ($devices.Count -gt 0) {
            $drivers = @(Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction Stop | Where-Object { $_.DeviceID -like ($script:GymReaderHardwareId + "*") })
            foreach ($drv in $drivers) {
                $inventory.drivers += [ordered]@{ dispositivo = $drv.DeviceName; proveedor = $drv.DriverProviderName; version = $drv.DriverVersion; fecha = [string]$drv.DriverDate; firmado = $drv.IsSigned }
            }
        }
    } catch {
        $inventory["errorInventarioPnP"] = $_.Exception.Message
    }
    try {
        $uninstallRoots = @(
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
            "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
        )
        foreach ($root in $uninstallRoots) {
            $entries = @(Get-ItemProperty -Path $root -ErrorAction SilentlyContinue | Where-Object {
                ($_.PSObject.Properties.Name -contains "DisplayName") -and ([string]$_.DisplayName -match 'DigitalPersona|U\.are\.U|HID Authentication|Crossmatch')
            })
            foreach ($e in $entries) {
                $version = if ($e.PSObject.Properties.Name -contains "DisplayVersion") { [string]$e.DisplayVersion } else { "" }
                $publisher = if ($e.PSObject.Properties.Name -contains "Publisher") { [string]$e.Publisher } else { "" }
                $inventory.rteInstalado += [ordered]@{ nombre = [string]$e.DisplayName; version = $version; fabricante = $publisher }
            }
        }
    } catch {
        $inventory["errorInventarioRte"] = $_.Exception.Message
    }
    $dirs = Get-GymSystemDirectories
    foreach ($bits in @("Bits64", "Bits32")) {
        $dir = $dirs[$bits]
        $found = @()
        if ($dir -and (Test-Path -LiteralPath $dir)) {
            foreach ($dll in @("dpfpdd.dll", "dpfj.dll", "dpfpapi.dll")) {
                if (Test-Path -LiteralPath (Join-Path $dir $dll)) { $found += $dll }
            }
        }
        $inventory.bibliotecasNativas[$bits] = $found
    }
    return $inventory
}

function Get-GymAssemblyVersion {
    param([string]$Path)
    try { return [System.Reflection.AssemblyName]::GetAssemblyName($Path).Version.ToString() } catch { return "" }
}

function Invoke-GymDiagnostics {
    <#
    .SYNOPSIS
        Verificación inicial y diagnóstico del puesto. Devuelve un objeto con el registro del puesto
        (versión, arquitectura, driver/lector, compatibilidad) y la lista de comprobaciones OK/AVISO/ERROR.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$AppDirectory,
        $Manifest = $null,
        [switch]$SkipDatabase,
        $InstallState = $null,
        [string]$InstallRootForAclCheck = ""
    )
    $checks = New-Object System.Collections.Generic.List[object]
    function Add-Diag([string]$Name, [string]$Status, [string]$Detail) {
        $checks.Add([ordered]@{ comprobacion = $Name; estado = $Status; detalle = $Detail })
    }

    if ($null -ne $InstallState -and $null -ne $InstallState.operacionEnCurso) {
        $op = $InstallState.operacionEnCurso
        Add-Diag "Operación pendiente de recuperación" "ERROR" "Existe una operación interrumpida (tipo: $($op.tipo), fase: $($op.fase), iniciada: $($op.iniciadaUtc)). Ejecute Install-Gym.ps1 -RecoverOnly o repita la operación para recuperar."
    }

    if (-not [string]::IsNullOrWhiteSpace($InstallRootForAclCheck) -and (Test-Path -LiteralPath $InstallRootForAclCheck -PathType Container)) {
        $aclCheck = Test-GymInstallRootAcl -InstallRoot $InstallRootForAclCheck
        if ($aclCheck.Compliant) {
            Add-Diag "ACL restringida de InstallRoot" "OK" "Solo SYSTEM y Administradores escriben; usuarios lectura/ejecución ($($aclCheck.ItemsChecked) elementos)."
        } else {
            Add-Diag "ACL restringida de InstallRoot" "ERROR" ($aclCheck.Violations -join "; ")
        }
    }

    $exePath = Join-Path $AppDirectory "Sistema_Gimnasio.exe"
    $configPath = Join-Path $AppDirectory "Sistema_Gimnasio.exe.config"
    $architecture = "Desconocida"
    $fileVersion = ""
    if (Test-Path -LiteralPath $exePath -PathType Leaf) {
        $architecture = Get-GymPeArchitecture -Path $exePath
        $fileVersion = (Get-Item -LiteralPath $exePath).VersionInfo.FileVersion
        Add-Diag "Ejecutable principal" "OK" "Sistema_Gimnasio.exe $fileVersion ($architecture)"
    } else {
        Add-Diag "Ejecutable principal" "ERROR" "No existe $exePath"
    }

    $netRelease = Get-GymNetFrameworkRelease
    if ($netRelease -ge $script:GymMinNetFrameworkRelease) {
        Add-Diag ".NET Framework 4.8" "OK" "Release $netRelease"
    } else {
        Add-Diag ".NET Framework 4.8" "ERROR" "Release detectado $netRelease (< $($script:GymMinNetFrameworkRelease)); instale .NET Framework 4.8."
    }

    $bitness = Get-GymProcessBitnessForArchitecture -Architecture $architecture
    $osBits = if ([Environment]::Is64BitOperatingSystem) { 64 } else { 32 }
    Add-Diag "Arquitectura del proceso" "OK" "SO de $osBits bits; la aplicación ($architecture) se ejecutará como proceso de $bitness bits."

    # SDK administrado del fabricante (no se redistribuye en el paquete)
    $missingSdk = @()
    $sdkDetail = @()
    $sdkMismatch = $false
    foreach ($dll in $script:GymVendorSdkFiles) {
        $p = Join-Path $AppDirectory $dll
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $missingSdk += $dll; continue }
        $hash = Get-GymFileSha256 -Path $p
        $ver = Get-GymAssemblyVersion -Path $p
        $expected = $null
        if ($null -ne $Manifest -and $null -ne $Manifest.sdkFabricante) {
            $expected = @($Manifest.sdkFabricante.archivosRequeridos) | Where-Object { $_.nombre -ieq $dll } | Select-Object -First 1
        }
        if ($null -ne $expected -and $expected.versionEnsamblado -and ([string]::IsNullOrWhiteSpace($ver) -or $ver -ne $expected.versionEnsamblado)) {
            $sdkMismatch = $true
            Add-Diag "SDK fabricante $dll" "ERROR" "Versión de ensamblado '$(if ($ver) { $ver } else { 'ilegible' })' distinta de la compilada ($($expected.versionEnsamblado))."
        }
        if ($null -ne $expected -and $expected.sha256 -and $hash -ne ([string]$expected.sha256).ToLowerInvariant()) {
            $sdkMismatch = $true
            Add-Diag "SDK fabricante $dll" "ERROR" "SHA-256 ($hash) distinto del declarado en el manifiesto ($($expected.sha256))."
        }
        $sdkDetail += "$dll $ver"
    }
    if ($missingSdk.Count -gt 0) {
        Add-Diag "SDK DigitalPersona en la aplicación" "ERROR" "Faltan: $($missingSdk -join ', '). Obténgalos del SDK/RTE oficial (ver vendor-sdk/LEEME.txt) e instale con -VendorSdkPath."
    } elseif ($sdkMismatch) {
        Add-Diag "SDK DigitalPersona en la aplicación" "ERROR" "Discrepancia de versión o SHA-256 frente al manifiesto ($($sdkDetail -join '; '))."
    } else {
        Add-Diag "SDK DigitalPersona en la aplicación" "OK" ($sdkDetail -join "; ")
    }

    $reader = Get-GymReaderInventory
    $nativeKey = if ($bitness -eq 32) { "Bits32" } else { "Bits64" }
    $nativeFound = @($reader.bibliotecasNativas[$nativeKey])
    if (@($reader.lectoresDetectados).Count -gt 0) {
        $okReaders = @($reader.lectoresDetectados | Where-Object { $_.codigoError -eq 0 })
        $st = if ($okReaders.Count -gt 0) { "OK" } else { "AVISO" }
        Add-Diag "Lector U.are.U 4500 ($($script:GymReaderHardwareId))" $st (($reader.lectoresDetectados | ForEach-Object { "$($_.nombre) [$($_.estado)]" }) -join "; ")
    } else {
        Add-Diag "Lector U.are.U 4500 ($($script:GymReaderHardwareId))" "AVISO" "No se detectó el lector conectado."
    }
    if (@($reader.rteInstalado).Count -gt 0) {
        Add-Diag "RTE/driver DigitalPersona" "OK" (($reader.rteInstalado | ForEach-Object { "$($_.nombre) $($_.version)" }) -join "; ")
    } else {
        Add-Diag "RTE/driver DigitalPersona" "AVISO" "No se encontró el RTE del fabricante en el registro de programas instalados."
    }
    $compatible = (@($reader.lectoresDetectados).Count -gt 0) -and ($nativeFound.Count -gt 0) -and ($missingSdk.Count -eq 0) -and (-not $sdkMismatch)
    $compatStatus = if ($compatible) { "OK" } else { "AVISO" }
    Add-Diag "Compatibilidad lector/arquitectura" $compatStatus ("Proceso de $bitness bits requiere bibliotecas nativas de $bitness bits; encontradas: " + $(if ($nativeFound.Count -gt 0) { $nativeFound -join ", " } else { "ninguna" }))

    # Configuración y base de datos usando la misma cadena que usará la aplicación (soporta sección cifrada)
    $mainSec = Get-GymConnectionStringsSection -ConfigPath $configPath
    $mainEff = Get-GymEffectiveConnectionString -ConfigPath $configPath
    $connectionString = ""
    if ($mainSec.IsEncrypted) {
        if ($mainEff.DecryptionSucceeded -and $mainEff.Exists) {
            $connectionString = $mainEff.ConnectionString
            Add-Diag "Configuración GymDbConnection" "OK" ("Sección cifrada ($($mainSec.ProtectionProvider)): " + (Get-GymRedactedConnectionString $connectionString))
        } elseif ($mainEff.DecryptionSucceeded -and -not $mainEff.Exists) {
            Add-Diag "Configuración GymDbConnection" "ERROR" $mainEff.ErrorMessage
        } else {
            Add-Diag "Configuración GymDbConnection" "OK" "Sección cifrada conservada ($($mainSec.ProtectionProvider)); no descifrable en el contexto actual ($($mainEff.ErrorMessage))."
        }
    } elseif ($mainEff.Exists) {
        $connectionString = $mainEff.ConnectionString
        Add-Diag "Configuración GymDbConnection" "OK" (Get-GymRedactedConnectionString $connectionString)
    } else {
        Add-Diag "Configuración GymDbConnection" "ERROR" "No existe la cadena GymDbConnection en $configPath"
    }

    $biometricConfig = Join-Path $AppDirectory "BiometricApp.exe.config"
    if (Test-Path -LiteralPath $biometricConfig -PathType Leaf) {
        $bioSec = Get-GymConnectionStringsSection -ConfigPath $biometricConfig
        if ($mainSec.IsEncrypted -or $bioSec.IsEncrypted) {
            if ($mainSec.IsEncrypted -and $bioSec.IsEncrypted) {
                $bioEff = Get-GymEffectiveConnectionString -ConfigPath $biometricConfig
                if ($mainEff.DecryptionSucceeded -and $bioEff.DecryptionSucceeded) {
                    $same = ($bioEff.Exists -and ($bioEff.ConnectionString -eq $connectionString))
                    Add-Diag "Paridad BiometricApp.exe.config" $(if ($same) { "OK" } else { "ERROR" }) $(if ($same) { "Secciones cifradas con cadenas idénticas" } else { "La cadena cifrada de BiometricApp.exe.config difiere de Sistema_Gimnasio.exe.config" })
                } else {
                    Add-Diag "Paridad BiometricApp.exe.config" "OK" "Ambos archivos tienen connectionStrings cifrada ($($bioSec.ProtectionProvider))."
                }
            } else {
                Add-Diag "Paridad BiometricApp.exe.config" "ERROR" "Desalineación de cifrado entre Sistema_Gimnasio.exe.config y BiometricApp.exe.config."
            }
        } else {
            $bio = $bioSec.ConnectionStrings
            $same = $bio.ContainsKey("GymDbConnection") -and ([string]$bio["GymDbConnection"].connectionString -eq $connectionString)
            Add-Diag "Paridad BiometricApp.exe.config" $(if ($same) { "OK" } else { "ERROR" }) $(if ($same) { "Cadenas idénticas" } else { "La cadena de BiometricApp.exe.config difiere de Sistema_Gimnasio.exe.config" })
        }
    }

    $schema = [ordered]@{}
    if (-not $SkipDatabase -and -not [string]::IsNullOrWhiteSpace($connectionString)) {
        $conn = $null
        try {
            $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($connectionString)
            $builder["Connect Timeout"] = 10
            $conn = New-Object System.Data.SqlClient.SqlConnection($builder.ConnectionString)
            $conn.Open()
            $cmd = $conn.CreateCommand()
            $cmd.CommandText = @"
SELECT DB_NAME() AS baseDatos,
       CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(64)) AS versionMotor,
       CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128)) AS edicion,
       CASE WHEN OBJECT_ID(N'dbo.Membresias') IS NOT NULL AND OBJECT_ID(N'dbo.Miembros') IS NOT NULL AND OBJECT_ID(N'dbo.Pagos') IS NOT NULL AND OBJECT_ID(N'dbo.Visitas') IS NOT NULL THEN 1 ELSE 0 END AS tablasBase,
       CASE WHEN COL_LENGTH(N'dbo.Membresias', N'activa') IS NOT NULL THEN 1 ELSE 0 END AS migracion001,
       CASE WHEN (OBJECT_ID(N'dbo.Operadores') IS NOT NULL OR OBJECT_ID(N'dbo.usp_SesionOperador_Abrir', N'P') IS NOT NULL) AND OBJECT_ID(N'dbo.AuditoriaOperaciones') IS NOT NULL THEN 1 ELSE 0 END AS migracion002,
       CASE WHEN COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NOT NULL THEN 1 ELSE 0 END AS migracion003,
       CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NOT NULL THEN 1 ELSE 0 END AS migracion004,
       CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NOT NULL AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL THEN 1 ELSE 0 END AS migracion005,
       CASE WHEN EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P') AND name = N'@TokenSesion')
             AND EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P') AND name = N'@TokenSesion') THEN 1 ELSE 0 END AS migracion010,
       CASE WHEN OBJECT_ID(N'dbo.VersionHuellas', N'U') IS NOT NULL THEN 1 ELSE 0 END AS migracion011,
       CASE WHEN OBJECT_ID(N'dbo.usp_Configuracion_FijarMesesLimpieza', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Limpieza_Respaldar', N'P') IS NOT NULL THEN 1 ELSE 0 END AS migracion013,
       CASE WHEN COL_LENGTH(N'dbo.Pagos', N'Periodos') IS NOT NULL
             AND (SELECT COUNT(*) FROM sys.check_constraints WHERE parent_object_id = OBJECT_ID(N'dbo.Pagos', N'U') AND name IN (N'CK_Pagos_Periodos_Rango', N'CK_Pagos_Periodos_Coherente') AND is_disabled = 0 AND is_not_trusted = 0) = 2 THEN 1 ELSE 0 END AS migracion014,
       CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.SesionesOperador', N'U') AND name = N'IX_SesionesOperador_OperadorId') THEN 1 ELSE 0 END AS migracion015,
       CASE WHEN OBJECT_ID(N'dbo.Ventas', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.vw_Ingresos', N'V') IS NOT NULL
             AND OBJECT_ID(N'dbo.usp_Venta_Registrar', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Venta_Cancelar', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Venta_AnularReferencia', N'P') IS NOT NULL
             AND OBJECT_ID(N'dbo.usp_Producto_Guardar', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_CategoriaProducto_Guardar', N'P') IS NOT NULL THEN 1 ELSE 0 END AS migracion016,
       CASE WHEN OBJECT_ID(N'dbo.VentasReferenciasEmitidas', N'U') IS NOT NULL
             AND (SELECT COUNT(*) FROM sys.parameters WHERE name = N'@PuestoId' AND object_id IN (OBJECT_ID(N'dbo.usp_Venta_EmitirReferencia', N'P'), OBJECT_ID(N'dbo.usp_Venta_AnularReferencia', N'P'))) = 2 THEN 1 ELSE 0 END AS migracion017,
       CASE WHEN COL_LENGTH(N'dbo.Pagos', N'VigenciaPreviaGuardada') IS NOT NULL AND COL_LENGTH(N'dbo.Miembros', N'VigenciaPagoId') IS NOT NULL AND COL_LENGTH(N'dbo.Visitas', N'MedioPago') IS NOT NULL
             AND OBJECT_ID(N'dbo.VisitasReferencias', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Visita_EmitirReferencia', N'P') IS NOT NULL
             AND OBJECT_ID(N'dbo.usp_Visita_Registrar', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Visita_AnularReferencia', N'P') IS NOT NULL THEN 1 ELSE 0 END AS migracion018,
       CASE WHEN EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Visita_Registrar', N'P') AND name = N'@FechaGuardada') THEN 1 ELSE 0 END AS migracion019,
       CASE WHEN OBJECT_ID(N'dbo.PagosDevoluciones', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Pago_Devolver', N'P') IS NOT NULL
             AND COL_LENGTH(N'dbo.VentasCanceladas', N'ReferenciaOperacion') IS NOT NULL
             AND EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Venta_Cancelar', N'P') AND name = N'@ReferenciaOperacion') THEN 1 ELSE 0 END AS migracion020,
       CASE WHEN OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NOT NULL THEN 1 ELSE 0 END AS sesionesVisible,
       CASE WHEN EXISTS (SELECT 1 FROM sys.triggers WHERE name = N'TR_Miembros_VersionHuellas' AND parent_id = OBJECT_ID(N'dbo.Miembros') AND is_disabled = 0) THEN 1 ELSE 0 END AS triggerHuellas,
       CASE WHEN DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL THEN 1 ELSE 0 END AS rolRuntime,
       CAST(IS_SRVROLEMEMBER(N'sysadmin') AS INT) AS esSysadmin,
       CAST(IS_ROLEMEMBER(N'db_owner') AS INT) AS esDbOwner;
"@
            $reader2 = $cmd.ExecuteReader()
            try {
                [void]$reader2.Read()
                for ($i = 0; $i -lt $reader2.FieldCount; $i++) { $schema[$reader2.GetName($i)] = $reader2.GetValue($i) }
            } finally { $reader2.Close() }
            Add-Diag "Conexión SQL con la cadena de la aplicación" "OK" "Base $($schema.baseDatos) en SQL Server $($schema.versionMotor) ($($schema.edicion))"
            Add-Diag "Esquema base" $(if ([int]$schema.tablasBase -eq 1) { "OK" } else { "ERROR" }) "Membresias, Miembros, Pagos, Visitas"
            $migrations = @()
            if ([int]$schema.migracion001 -eq 1) { $migrations += "001" }
            if ([int]$schema.migracion002 -eq 1) { $migrations += "002" }
            if ([int]$schema.migracion003 -eq 1) { $migrations += "003" }
            if ([int]$schema.migracion004 -eq 1) { $migrations += "004" }
            if ([int]$schema.migracion005 -eq 1) { $migrations += "005" }
            if ([int]$schema.migracion010 -eq 1) { $migrations += "010" }
            if ([int]$schema.migracion011 -eq 1) { $migrations += "011" }
            if ([int]$schema.migracion013 -eq 1) { $migrations += "013" }
            if ([int]$schema.migracion014 -eq 1) { $migrations += "014" }
            if ([int]$schema.migracion016 -eq 1) { $migrations += "016" }
            if ([int]$schema.migracion017 -eq 1) { $migrations += "017" }
            if ([int]$schema.migracion018 -eq 1) { $migrations += "018" }
            if ([int]$schema.migracion019 -eq 1) { $migrations += "019" }
            if ([int]$schema.migracion020 -eq 1) { $migrations += "020" }
            # La 015 es opcional: no decide si la base se acepta. La cuenta de la aplicación no ve los índices de esa tabla.
            $opcional015 = if ([int]$schema.migracion015 -eq 1) { "presente" } elseif ([int]$schema.sesionesVisible -eq 1) { "falta" } else { "no comprobable (la cuenta no ve dbo.SesionesOperador o la tabla no existe)" }
            Add-Diag "Migraciones detectadas" $(if ($migrations.Count -eq 14) { "OK" } else { "ERROR" }) ("Presentes: " + $(if ($migrations.Count -gt 0) { $migrations -join ", " } else { "ninguna" }) + ". Opcional 015: $opcional015")
            if ($opcional015 -eq "falta") {
                Add-Diag "Índice de sesiones por operador (015, opcional)" "AVISO" "Todo funciona sin él, pero dos cambios de contraseña o bajas de cuenta a la vez pueden fallar y hay que repetir uno. Aplique database/migrations/015_indice_sesiones_operador.sql"
            }
            # Con el trigger ausente o deshabilitado la versión no cambia y los demás puestos seguirían aceptando huellas retiradas.
            if ([int]$schema.migracion011 -eq 1) {
                Add-Diag "Aviso de cambios de huella entre puestos" $(if ([int]$schema.triggerHuellas -eq 1) { "OK" } else { "ERROR" }) $(if ([int]$schema.triggerHuellas -eq 1) { "Trigger TR_Miembros_VersionHuellas activo" } else { "El trigger TR_Miembros_VersionHuellas falta o está deshabilitado: otros puestos seguirían aceptando huellas retiradas. Reaplique database/migrations/011_version_huellas.sql y reinicie la aplicación en todos los puestos." })
            }
            Add-Diag "Rol rl_GymAppRuntime" $(if ([int]$schema.rolRuntime -eq 1) { "OK" } else { "AVISO" }) $(if ([int]$schema.rolRuntime -eq 1) { "Rol de privilegios mínimos presente" } else { "Aplique scripts/Configure-SqlLeastPrivilege.sql (-AppSqlUser)" })
            $privileged = ([int]$schema.esSysadmin -eq 1) -or ([int]$schema.esDbOwner -eq 1)
            Add-Diag "Privilegios de la cuenta que ejecuta el diagnóstico" $(if ($privileged) { "AVISO" } else { "OK" }) $(if ($privileged) { "La cuenta actual es sysadmin/db_owner: correcto para instalar, NUNCA para operar la recepción." } else { "Cuenta sin sysadmin/db_owner" })
        } catch {
            Add-Diag "Conexión SQL con la cadena de la aplicación" "ERROR" $_.Exception.Message
        } finally {
            if ($null -ne $conn) { $conn.Dispose() }
        }
    }

    $errors = @($checks | Where-Object { $_.estado -eq "ERROR" }).Count
    $warnings = @($checks | Where-Object { $_.estado -eq "AVISO" }).Count
    return [ordered]@{
        fechaUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        equipo = $env:COMPUTERNAME
        sistemaOperativo = [Environment]::OSVersion.VersionString
        sistemaOperativo64Bits = [Environment]::Is64BitOperatingSystem
        versionPaquete = $(if ($null -ne $Manifest) { [string]$Manifest.version } else { "" })
        versionArchivo = $fileVersion
        arquitecturaEnsamblado = $architecture
        bitsProcesoAplicacion = $bitness
        netFrameworkRelease = $netRelease
        lector = $reader
        compatibilidadLector = $compatible
        baseDatos = $schema
        comprobaciones = $checks
        errores = $errors
        avisos = $warnings
    }
}

function Write-GymDiagnosticsSummary {
    param([Parameter(Mandatory = $true)]$Diagnostics)
    foreach ($c in $Diagnostics.comprobaciones) {
        $color = switch ($c.estado) { "OK" { "Green" } "AVISO" { "Yellow" } default { "Red" } }
        Write-Host ("  [{0}] {1}: {2}" -f $c.estado, $c.comprobacion, $c.detalle) -ForegroundColor $color
    }
    Write-Host ("  Resultado del diagnóstico: {0} error(es), {1} aviso(s)." -f $Diagnostics.errores, $Diagnostics.avisos)
}

function Test-GymConnectionStringTls {
    <#
    .SYNOPSIS
        Aplica a una cadena de conexión el MISMO criterio que la aplicación (Gym_System.Core.ValidadorConexionSql.
        ExigirCifradoSiEsRed), cargado del Gym_System.Core.dll del paquete sin bloquear el archivo.
        Devuelve $null si la app la aceptará o el mensaje de rechazo (red sin Encrypt=True/TrustServerCertificate=False).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ConnectionString,
        [Parameter(Mandatory = $true)][string]$CoreAssemblyPath
    )
    $asm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($CoreAssemblyPath))
    $tipo = $asm.GetType('Gym_System.Core.ValidadorConexionSql', $true)
    try {
        [void]$tipo.GetMethod('ExigirCifradoSiEsRed').Invoke($null, @($ConnectionString))
        return $null
    } catch {
        $e = $_.Exception
        while ($null -ne $e.InnerException) { $e = $e.InnerException }
        return [string]$e.Message
    }
}

function Add-GymConnectionStringTls {
    <# Devuelve la cadena con Encrypt=True y TrustServerCertificate=False (TLS con validación del certificado). #>
    param([Parameter(Mandatory = $true)][string]$ConnectionString)
    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($ConnectionString)
    $builder.Encrypt = $true
    $builder.TrustServerCertificate = $false
    return $builder.ConnectionString
}

Export-ModuleMember -Function *-Gym*
