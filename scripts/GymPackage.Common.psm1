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

function Confirm-GymZipSha256 {
    <#
    .SYNOPSIS
        Verifica el archivo .sha256 publicado junto a un paquete .zip antes de extraerlo.
        Falla cerrada si falta el archivo .sha256, su formato es inválido o el hash no coincide.
    #>
    param([Parameter(Mandatory = $true)][string]$ZipPath)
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
    $actualHash = Get-GymFileSha256 -Path $resolved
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

function Expand-GymPackage {
    <# Extrae un paquete .zip (verificando su .sha256 publicado antes de extraer) a un directorio nuevo y devuelve la ruta. Si recibe un directorio, lo devuelve tal cual. #>
    param(
        [Parameter(Mandatory = $true)][string]$PackagePath,
        [Parameter(Mandatory = $true)][string]$StagingRoot,
        [switch]$SkipZipSha256
    )
    $resolved = (Resolve-Path -LiteralPath $PackagePath).Path
    if (Test-Path -LiteralPath $resolved -PathType Container) { return $resolved }
    if ([System.IO.Path]::GetExtension($resolved) -ne ".zip") {
        throw "El paquete debe ser un archivo .zip o un directorio extraído: '$resolved'."
    }
    if (-not $SkipZipSha256) {
        [void](Confirm-GymZipSha256 -ZipPath $resolved)
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (-not (Test-Path -LiteralPath $StagingRoot)) {
        New-Item -ItemType Directory -Path $StagingRoot -Force | Out-Null
    }
    $target = Join-Path $StagingRoot ("paquete-" + [Guid]::NewGuid().ToString("N").Substring(0, 12))
    $targetFull = [System.IO.Path]::GetFullPath($target).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $archive = [System.IO.Compression.ZipFile]::OpenRead($resolved)
    try {
        foreach ($entry in $archive.Entries) {
            $entryRel = $entry.FullName.Replace('/', '\')
            if ($entryRel -match '(^|\\)\.\.(\\|$)' -or [System.IO.Path]::IsPathRooted($entryRel)) {
                throw "Entrada no permitida en el archivo .zip: '$($entry.FullName)'."
            }
            $destCheck = [System.IO.Path]::GetFullPath((Join-Path $target $entryRel))
            if (-not $destCheck.StartsWith($targetFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Entrada fuera del directorio de extracción en el .zip: '$($entry.FullName)'."
            }
        }
    } finally {
        $archive.Dispose()
    }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($resolved, $target)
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

function Test-GymConfigHasCredentials {
    <#
    .SYNOPSIS
        Comprueba si un archivo .config contiene credenciales (Password/Pwd/User ID/Uid) o una sección cifrada.
        Se usa en Build-Package.ps1 para impedir que el paquete incluya secretos.
    #>
    param([Parameter(Mandatory = $true)][string]$ConfigPath)
    $reasons = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return [PSCustomObject]@{ HasCredentials = $false; Reasons = @() }
    }
    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8
    if ($raw -match '(?i)(?:^|[;\s"''<])(?:password|pwd)\s*=\s*[^;"''\s]+') {
        $reasons.Add("contiene parámetro Password/Pwd en cadena de conexión")
    }
    if ($raw -match '(?i)(?:^|[;\s"''<])(?:user\s*id|uid)\s*=\s*[^;"''\s]+') {
        $reasons.Add("contiene parámetro User ID/Uid en cadena de conexión")
    }
    if ($raw -match '(?i)configProtectionProvider' -or $raw -match '(?i)<(?:\w+:)?EncryptedData\b') {
        $reasons.Add("contiene sección cifrada (configProtectionProvider / EncryptedData)")
    }
    return [PSCustomObject]@{
        HasCredentials = ($reasons.Count -gt 0)
        Reasons        = @($reasons)
    }
}

function Get-GymRedactedConnectionString {
    param([string]$ConnectionString)
    if ([string]::IsNullOrWhiteSpace($ConnectionString)) { return "" }
    return [regex]::Replace($ConnectionString, '(?i)((?:password|pwd)\s*=)[^;]*', '$1***')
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
    } catch { }
    return $true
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

        $familyGuid = ""; $databaseGuid = ""
        if ($dbExists) {
            try {
                $cmd2 = $conn.CreateCommand()
                $cmd2.CommandTimeout = 30
                $cmd2.CommandText = "SELECT CAST(rs.family_guid AS NVARCHAR(64)) AS FamilyGuid, CAST(rs.database_guid AS NVARCHAR(64)) AS DatabaseGuid FROM sys.database_recovery_status rs WHERE rs.database_id = DB_ID(@DbName);"
                [void]$cmd2.Parameters.Add("@DbName", [System.Data.SqlDbType]::NVarChar, 128)
                $cmd2.Parameters["@DbName"].Value = $Database
                $r2 = $cmd2.ExecuteReader()
                try {
                    if ($r2.Read()) {
                        if (-not $r2.IsDBNull(0)) { $familyGuid = ([string]$r2["FamilyGuid"]).ToLowerInvariant() }
                        if (-not $r2.IsDBNull(1)) { $databaseGuid = ([string]$r2["DatabaseGuid"]).ToLowerInvariant() }
                    }
                } finally { $r2.Close() }
            } catch { }
        }

        $serviceAccount = ""
        try {
            $cmd3 = $conn.CreateCommand()
            $cmd3.CommandTimeout = 15
            $cmd3.CommandText = "SELECT TOP 1 service_account FROM sys.dm_server_services WHERE servicename LIKE N'SQL Server (%' OR servicename = N'SQL Server';"
            $svcObj = $cmd3.ExecuteScalar()
            if ($null -ne $svcObj -and $svcObj -ne [DBNull]::Value) { $serviceAccount = ([string]$svcObj).Trim() }
        } catch { }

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
        }
    } finally { $conn.Dispose() }
}

function Get-GymSqlTargetFromConnectionString {
    <#
    .SYNOPSIS
        Se conecta con la cadena de conexión de la aplicación y obtiene @@SERVERNAME, MachineName,
        InstanceName, DB_NAME() y (si tiene permiso) family_guid.
    #>
    param([Parameter(Mandatory = $true)][string]$ConnectionString)
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($ConnectionString)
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

        $familyGuid = ""
        try {
            $cmd2 = $conn.CreateCommand()
            $cmd2.CommandTimeout = 15
            $cmd2.CommandText = "SELECT CAST(rs.family_guid AS NVARCHAR(64)) FROM sys.database_recovery_status rs WHERE rs.database_id = DB_ID();"
            $fgObj = $cmd2.ExecuteScalar()
            if ($null -ne $fgObj -and $fgObj -ne [DBNull]::Value) { $familyGuid = ([string]$fgObj).ToLowerInvariant() }
        } catch { }

        return [PSCustomObject]@{
            DataSource   = [string]$b.DataSource
            InitialCatalog = [string]$b.InitialCatalog
            ServerName   = $serverName
            MachineName  = $machineName
            InstanceName = $instanceName
            DatabaseName = $dbName
            FamilyGuid   = $familyGuid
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
        [Parameter(Mandatory = $true)][string]$BackupFile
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
        $cmd.CommandTimeout = 60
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

function Get-GymEdgeBlockHashes {
    param([Parameter(Mandatory = $true)][string]$Path)
    $info = Get-Item -LiteralPath $Path -ErrorAction Stop
    $len = [long]$info.Length
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $headLen = [int][Math]::Min($len, 4096L)
        $headBuf = New-Object byte[] $headLen
        if ($headLen -gt 0) {
            $read = 0
            while ($read -lt $headLen) {
                $n = $fs.Read($headBuf, $read, $headLen - $read)
                if ($n -le 0) { break }
                $read += $n
            }
        }
        $headSha = ([BitConverter]::ToString($sha.ComputeHash($headBuf)) -replace '-', '').ToLowerInvariant()

        $tailStart = if ($len -gt 4096L) { $len - 4096L } else { 0L }
        $tailLen = [int]($len - $tailStart)
        $tailBuf = New-Object byte[] $tailLen
        if ($tailLen -gt 0) {
            [void]$fs.Seek($tailStart, [System.IO.SeekOrigin]::Begin)
            $read = 0
            while ($read -lt $tailLen) {
                $n = $fs.Read($tailBuf, $read, $tailLen - $read)
                if ($n -le 0) { break }
                $read += $n
            }
        }
        $tailSha = ([BitConverter]::ToString($sha.ComputeHash($tailBuf)) -replace '-', '').ToLowerInvariant()
        return [PSCustomObject]@{ Length = $len; HeadSha256 = $headSha; TailSha256 = $tailSha }
    } finally {
        $sha.Dispose()
        $fs.Dispose()
    }
}

function Confirm-GymSharedBackupDirectory {
    <#
    .SYNOPSIS
        Comprueba que el servicio SQL Server y este puesto ven exactamente el mismo directorio compartido
        escribiendo un archivo sonda de 64 bytes y verificando que SQL Server calcula el mismo SHA-256.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$BackupDirectory
    )
    if ($BackupDirectory -match "'") {
        throw "La ruta de respaldo '$BackupDirectory' no puede contener comillas simples."
    }
    $probePath = Join-Path $BackupDirectory ("gym-shared-probe-" + [Guid]::NewGuid().ToString("N").Substring(0, 12) + ".tmp")
    $bytes = New-Object byte[] 64
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    [System.IO.File]::WriteAllBytes($probePath, $bytes)
    try {
        $localSha = Get-GymFileSha256 -Path $probePath
        $escapedPath = $probePath.Replace("'", "''")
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
            $cmd.CommandText = "SELECT CAST(DATALENGTH(BulkColumn) AS BIGINT) AS BytesLen, LOWER(CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', BulkColumn), 2)) AS ShaHex FROM OPENROWSET(BULK N'$escapedPath', SINGLE_BLOB) AS f;"
            $r = $cmd.ExecuteReader()
            try {
                if (-not $r.Read()) { throw "SQL Server no pudo leer el archivo sonda en '$probePath'." }
                $sqlLen = [long]$r["BytesLen"]
                $sqlSha = ([string]$r["ShaHex"]).ToLowerInvariant()
            } finally { $r.Close() }
            if ($sqlLen -ne 64 -or $sqlSha -ne $localSha) {
                throw "El servicio SQL Server y este puesto no ven el mismo directorio de respaldos '$BackupDirectory' (sonda local: $localSha; SQL: $sqlSha)."
            }
        } finally { $conn.Dispose() }
    } finally {
        Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
    }
}

function Confirm-GymSharedBackupFile {
    <#
    .SYNOPSIS
        Verifica que el archivo .bak visto por este puesto y el visto por SQL Server son exactamente el mismo archivo
        (longitud en bytes y SHA-256 de bloques inicial y final de 4 KiB).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServerInstance,
        [Parameter(Mandatory = $true)][string]$BackupFile
    )
    if (-not (Test-Path -LiteralPath $BackupFile -PathType Leaf)) {
        throw "No existe el archivo de respaldo '$BackupFile' desde este puesto."
    }
    if ($BackupFile -match "'") {
        throw "La ruta del archivo de respaldo '$BackupFile' no puede contener comillas simples."
    }
    $local = Get-GymEdgeBlockHashes -Path $BackupFile
    $escapedPath = $BackupFile.Replace("'", "''")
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
        $cmd.CommandTimeout = 60
        $cmd.CommandText = @"
SELECT CAST(DATALENGTH(BulkColumn) AS BIGINT) AS BytesLen,
       LOWER(CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', SUBSTRING(BulkColumn, 1, 4096)), 2)) AS HeadSha,
       LOWER(CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', SUBSTRING(BulkColumn, CASE WHEN DATALENGTH(BulkColumn) > 4096 THEN DATALENGTH(BulkColumn) - 4095 ELSE 1 END, 4096)), 2)) AS TailSha
FROM OPENROWSET(BULK N'$escapedPath', SINGLE_BLOB) AS f;
"@
        $r = $cmd.ExecuteReader()
        try {
            if (-not $r.Read()) { throw "SQL Server no pudo leer '$BackupFile' mediante OPENROWSET(BULK)." }
            $sqlLen = [long]$r["BytesLen"]
            $sqlHead = ([string]$r["HeadSha"]).ToLowerInvariant()
            $sqlTail = ([string]$r["TailSha"]).ToLowerInvariant()
        } finally { $r.Close() }
        if ($sqlLen -ne $local.Length -or $sqlHead -ne $local.HeadSha256 -or $sqlTail -ne $local.TailSha256) {
            throw "El archivo '$BackupFile' visto por SQL Server difiere del visto por este puesto (local: $($local.Length) B [$($local.HeadSha256.Substring(0,12))..$($local.TailSha256.Substring(0,12))]; SQL: $sqlLen B [$($sqlHead.Substring(0,12))..$($sqlTail.Substring(0,12))])."
        }
    } finally { $conn.Dispose() }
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

function Test-GymInstallRootAcl {
    <#
    .SYNOPSIS
        Verifica que InstallRoot (y sus subcarpetas app, app.anterior, estado, logs, staging) tenga ACL restringida:
        herencia deshabilitada, solo SYSTEM y Administradores pueden escribir, y BUILTIN\Users solo lectura/ejecución
        (en staging solo SYSTEM y Administradores).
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
    $itemsChecked = 0
    $fullRoot = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $stagingFull = (Join-Path $fullRoot "staging").TrimEnd('\')

    function Inspect-AclPath([string]$TargetPath, [bool]$RequireProtected, [bool]$AllowUsersReadOnly) {
        $script:checkedCount++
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

    $script:checkedCount = 0
    Inspect-AclPath $fullRoot $true $true
    if (Test-Path -LiteralPath $stagingFull -PathType Container) {
        Inspect-AclPath $stagingFull $true $false
    }
    foreach ($sub in @("app", "app.anterior", "estado", "logs", "staging")) {
        $subPath = Join-Path $fullRoot $sub
        if (-not (Test-Path -LiteralPath $subPath -PathType Container)) { continue }
        $isStaging = ($sub -ieq "staging")
        if (-not $isStaging) {
            Inspect-AclPath $subPath $false $true
        }
        foreach ($child in @(Get-ChildItem -LiteralPath $subPath -Recurse -Force -ErrorAction SilentlyContinue)) {
            Inspect-AclPath $child.FullName $false (-not $isStaging)
        }
    }
    $itemsChecked = $script:checkedCount
    return [PSCustomObject]@{
        Path         = $fullRoot
        Compliant    = ($violations.Count -eq 0)
        Violations   = @($violations)
        ItemsChecked = $itemsChecked
    }
}

function Set-GymInstallRootAcl {
    <#
    .SYNOPSIS
        Aplica y verifica la ACL NTFS restringida en InstallRoot (SYSTEM y Administradores: Control total;
        BUILTIN\Users: Lectura y ejecución; staging: solo SYSTEM y Administradores; herencia deshabilitada).
        Falla cerrada si no se puede asegurar.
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
            $resetOut = & $icacls $ResetSubPathOnly /reset /T /C /Q 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "No se pudo restablecer la ACL en '$ResetSubPathOnly' (icacls código $LASTEXITCODE): $($resetOut -join ' ')"
            }
        }
    } else {
        $sec = New-Object System.Security.AccessControl.DirectorySecurity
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
       CASE WHEN OBJECT_ID(N'dbo.Operadores') IS NOT NULL AND OBJECT_ID(N'dbo.AuditoriaOperaciones') IS NOT NULL THEN 1 ELSE 0 END AS migracion002,
       CASE WHEN COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NOT NULL THEN 1 ELSE 0 END AS migracion003,
       CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NOT NULL THEN 1 ELSE 0 END AS migracion004,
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
            Add-Diag "Migraciones detectadas" $(if ($migrations.Count -eq 4) { "OK" } else { "ERROR" }) ("Presentes: " + $(if ($migrations.Count -gt 0) { $migrations -join ", " } else { "ninguna" }))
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

Export-ModuleMember -Function *-Gym*
