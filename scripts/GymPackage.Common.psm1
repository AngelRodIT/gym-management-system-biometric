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

function Test-GymPackageIntegrity {
    <#
    .SYNOPSIS
        Verifica que cada archivo del manifiesto exista con el SHA-256 y tamaño declarados y que no haya archivos extra.
        Devuelve una lista de problemas (vacía si el paquete es íntegro).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PackageRoot,
        [Parameter(Mandatory = $true)]$Manifest
    )
    $problems = New-Object System.Collections.Generic.List[string]
    $declared = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($Manifest.archivos)) {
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
        $actualSize = (Get-Item -LiteralPath $full).Length
        if ([long]$entry.bytes -ne $actualSize) {
            $problems.Add("Tamaño no coincide: $rel")
        }
    }
    $allFiles = Get-ChildItem -LiteralPath $PackageRoot -Recurse -File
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
    <# Extrae un paquete .zip a un directorio nuevo y devuelve la ruta. Si recibe un directorio, lo devuelve tal cual. #>
    param(
        [Parameter(Mandatory = $true)][string]$PackagePath,
        [Parameter(Mandatory = $true)][string]$StagingRoot
    )
    $resolved = (Resolve-Path -LiteralPath $PackagePath).Path
    if (Test-Path -LiteralPath $resolved -PathType Container) { return $resolved }
    if ([System.IO.Path]::GetExtension($resolved) -ne ".zip") {
        throw "El paquete debe ser un archivo .zip o un directorio extraído: '$resolved'."
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (-not (Test-Path -LiteralPath $StagingRoot)) {
        New-Item -ItemType Directory -Path $StagingRoot -Force | Out-Null
    }
    $target = Join-Path $StagingRoot ("paquete-" + [Guid]::NewGuid().ToString("N").Substring(0, 12))
    [System.IO.Compression.ZipFile]::ExtractToDirectory($resolved, $target)
    return $target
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

function Get-GymRedactedConnectionString {
    param([string]$ConnectionString)
    if ([string]::IsNullOrWhiteSpace($ConnectionString)) { return "" }
    return [regex]::Replace($ConnectionString, '(?i)((?:password|pwd)\s*=)[^;]*', '$1***')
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
        [switch]$SkipDatabase
    )
    $checks = New-Object System.Collections.Generic.List[object]
    function Add-Diag([string]$Name, [string]$Status, [string]$Detail) {
        $checks.Add([ordered]@{ comprobacion = $Name; estado = $Status; detalle = $Detail })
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
    foreach ($dll in $script:GymVendorSdkFiles) {
        $p = Join-Path $AppDirectory $dll
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $missingSdk += $dll; continue }
        $hash = Get-GymFileSha256 -Path $p
        $ver = Get-GymAssemblyVersion -Path $p
        $expected = $null
        if ($null -ne $Manifest -and $null -ne $Manifest.sdkFabricante) {
            $expected = @($Manifest.sdkFabricante.archivosRequeridos) | Where-Object { $_.nombre -ieq $dll } | Select-Object -First 1
        }
        if ($null -ne $expected -and $expected.versionEnsamblado -and $ver -and $ver -ne $expected.versionEnsamblado) {
            Add-Diag "SDK fabricante $dll" "ERROR" "Versión de ensamblado $ver distinta de la compilada ($($expected.versionEnsamblado))."
        } elseif ($null -ne $expected -and $hash -ne $expected.sha256) {
            Add-Diag "SDK fabricante $dll" "AVISO" "Misma versión de ensamblado ($ver) pero SHA-256 distinto del usado en la compilación; confirme procedencia."
        }
        $sdkDetail += "$dll $ver"
    }
    if ($missingSdk.Count -gt 0) {
        Add-Diag "SDK DigitalPersona en la aplicación" "ERROR" "Faltan: $($missingSdk -join ', '). Obténgalos del SDK/RTE oficial (ver vendor-sdk/LEEME.txt) e instale con -VendorSdkPath."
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
    $compatible = (@($reader.lectoresDetectados).Count -gt 0) -and ($nativeFound.Count -gt 0) -and ($missingSdk.Count -eq 0)
    $compatStatus = if ($compatible) { "OK" } else { "AVISO" }
    Add-Diag "Compatibilidad lector/arquitectura" $compatStatus ("Proceso de $bitness bits requiere bibliotecas nativas de $bitness bits; encontradas: " + $(if ($nativeFound.Count -gt 0) { $nativeFound -join ", " } else { "ninguna" }))

    # Configuración y base de datos usando la misma cadena que usará la aplicación
    $connections = Get-GymConnectionStrings -ConfigPath $configPath
    $connectionString = ""
    if ($connections.ContainsKey("GymDbConnection")) {
        $connectionString = [string]$connections["GymDbConnection"].connectionString
        Add-Diag "Configuración GymDbConnection" "OK" (Get-GymRedactedConnectionString $connectionString)
    } else {
        Add-Diag "Configuración GymDbConnection" "ERROR" "No existe la cadena GymDbConnection en $configPath"
    }

    $biometricConfig = Join-Path $AppDirectory "BiometricApp.exe.config"
    if (Test-Path -LiteralPath $biometricConfig -PathType Leaf) {
        $bio = Get-GymConnectionStrings -ConfigPath $biometricConfig
        $same = $bio.ContainsKey("GymDbConnection") -and ([string]$bio["GymDbConnection"].connectionString -eq $connectionString)
        Add-Diag "Paridad BiometricApp.exe.config" $(if ($same) { "OK" } else { "ERROR" }) $(if ($same) { "Cadenas idénticas" } else { "La cadena de BiometricApp.exe.config difiere de Sistema_Gimnasio.exe.config" })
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
            Add-Diag "Migraciones detectadas" $(if ($migrations.Count -eq 3) { "OK" } else { "ERROR" }) ("Presentes: " + $(if ($migrations.Count -gt 0) { $migrations -join ", " } else { "ninguna" }))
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
