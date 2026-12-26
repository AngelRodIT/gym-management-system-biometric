<#
.SYNOPSIS
    Prepara una PC con Windows desde cero para Sistema Gimnasio, sin Internet, usando el kit de instalación.
.DESCRIPTION
    Se puede repetir: cada paso comprueba primero si ya está hecho y sigue por donde falta. No borra ni sobrescribe una base existente.
      1. Requisitos: Windows de 64 bits, administrador, espacio, .NET Framework 4.8 y tamaño de sector del disco.
      2. SQL Server Express (instancia SQLEXPRESS01) y sqlcmd 15.
      3. Cuenta de Windows para recepción, sin privilegios de administrador.
      4. Aplicación y base de datos, con Install-Gym.ps1 del paquete.
      5. Primer administrador del sistema.
      6. Respaldo diario, con un primer respaldo de prueba.
      7. Accesos directos y comprobación del lector de huellas.
    Contenido esperado del kit (junto a este script): 1-Paquete, 2-SQLServer, 3-Herramientas, 4-Lector, 5-Scripts.
    Códigos de salida: 0 correcto, 1 error, 2 instalado con avisos, 3010 hay que reiniciar y volver a ejecutar.
.PARAMETER CuentaOperacion
    Cuenta local de Windows con la que se usará la aplicación en recepción. Se crea si no existe.
.PARAMETER CarpetaRespaldos
    Carpeta del respaldo diario. Mejor en otro disco si lo hay.
.PARAMETER Desatendido
    No pregunta nada (ensayo automatizado). Implica aceptar la licencia de SQL Server; exige -ClaveOperacion si hay que crear la cuenta.
.PARAMETER ClaveOperacion
    Clave de la cuenta de recepción, solo con -Desatendido.
.PARAMETER OmitirAdministrador
    No crea el primer administrador del sistema.
#>
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9_\-]{1,20}$')]
    [string]$CuentaOperacion = "Recepcion",
    [string]$CarpetaRespaldos = "C:\GymRespaldos",
    [switch]$Desatendido,
    [System.Security.SecureString]$ClaveOperacion,
    [switch]$OmitirAdministrador
)

$ErrorActionPreference = "Stop"
$Kit = $PSScriptRoot
$NombreInstancia = "SQLEXPRESS01"
$Instancia = ".\$NombreInstancia"
$Base = "SistemaGimnasio"
$CarpetaInstalador = Join-Path $env:ProgramFiles "SistemaGimnasio-instalador"
$RaizApp = Join-Path $env:ProgramFiles "SistemaGimnasio"
$PowerShellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
$Avisos = New-Object System.Collections.Generic.List[string]

function Paso([string]$Texto) { Write-Host "`n==> $Texto" -ForegroundColor Cyan }
function Bien([string]$Texto) { Write-Host "  [OK] $Texto" -ForegroundColor Green }
function Aviso([string]$Texto) { Write-Host "  [AVISO] $Texto" -ForegroundColor Yellow; $Avisos.Add($Texto) }

function Confirmar([string]$Pregunta) {
    if ($Desatendido) { return $true }
    return ((Read-Host "$Pregunta (S/N)").Trim() -match '^(s|si|sí)$')
}

function Buscar-EnKit([string]$Carpeta, [string]$Filtro) {
    $dir = Join-Path $Kit $Carpeta
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $dir -Filter $Filtro -File)
}

function Exigir-FirmaMicrosoft([string]$Ruta) {
    $firma = Get-AuthenticodeSignature -LiteralPath $Ruta
    if ($firma.Status -ne "Valid" -or $firma.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "'$Ruta' no tiene una firma válida de Microsoft ($($firma.Status)). No se ejecuta: vuelva a copiar el kit."
    }
}

function Invocar-Sql([string]$Consulta, [string]$BaseDatos = "master", [hashtable]$Parametros = @{}) {
    $cs = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $cs["Data Source"] = $Instancia
    $cs["Initial Catalog"] = $BaseDatos
    $cs["Integrated Security"] = $true
    $cs["Connect Timeout"] = 30
    $cs["Pooling"] = $false
    $conexion = New-Object System.Data.SqlClient.SqlConnection($cs.ConnectionString)
    try {
        $conexion.Open()
        $cmd = $conexion.CreateCommand()
        $cmd.CommandText = $Consulta
        foreach ($k in $Parametros.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Parametros[$k]) }
        return $cmd.ExecuteScalar()
    } finally { $conexion.Dispose() }
}

function Ejecutar-Script([string]$Archivo, [string[]]$Argumentos) {
    # Comparte esta consola: con la salida canalizada no se verían las preguntas de Initialize-FirstAdmin.ps1.
    $lista = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $Archivo) + $Argumentos | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
    return (Start-Process -FilePath $PowerShellExe -ArgumentList $lista -NoNewWindow -Wait -PassThru).ExitCode
}

function Obtener-Instancia {
    $clave = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL" -ErrorAction SilentlyContinue
    if ($null -eq $clave) { return $null }
    $propiedad = $clave.PSObject.Properties[$NombreInstancia]
    if ($null -eq $propiedad) { return $null }
    return $propiedad.Value
}

function Proteger-Kit {
    # Se ejecuta elevado y puede repetirse meses después: recepción no debe poder cambiar lo que un administrador autorizará.
    # En C:\ las carpetas nuevas permiten escribir a cualquier usuario.
    $raiz = [System.IO.Path]::GetPathRoot($Kit)
    $unidad = if ($raiz -match '^[A-Za-z]:') { New-Object System.IO.DriveInfo($raiz) } else { $null }
    if ($null -eq $unidad -or $unidad.DriveType -ne "Fixed" -or $unidad.DriveFormat -ne "NTFS" -or $Kit.TrimEnd('\') -eq $raiz.TrimEnd('\')) {
        throw "Copie la carpeta KIT-GYM completa a C:\ y ejecútelo desde ahí, no desde una USB ni desde la red."
    }
    # La raíz recibe de una sola vez propietario y permisos completos: en ningún momento vuelve a heredar los de C:\.
    # Control total para SYSTEM y administradores; los usuarios solo leen y ejecutan.
    $permisos = New-Object System.Security.AccessControl.DirectorySecurity
    $permisos.SetSecurityDescriptorSddlForm("O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)")
    [System.IO.Directory]::SetAccessControl($Kit, $permisos)
    & icacls.exe (Join-Path $Kit "*") /setowner "*S-1-5-32-544" /T /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "No se pudo fijar el propietario del contenido de $Kit (icacls $LASTEXITCODE)." }
    & icacls.exe (Join-Path $Kit "*") /reset /T /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "No se pudo proteger el contenido de $Kit (icacls $LASTEXITCODE)." }
}

function Exigir-PaqueteIntegro([string]$Zip) {
    $esperado = ((Get-Content -LiteralPath "$Zip.sha256" -Raw) -split '\s+')[0]
    if ((Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash -ine $esperado) { throw "El paquete está dañado: su SHA-256 no coincide. Vuelva a copiar el kit." }
}

function Comprobar-Kit {
    $faltan = @(
        "2-SQLServer\SETUP.EXE",
        "4-Lector\SDK-NET\DPUruNet.dll", "4-Lector\SDK-NET\DPCtlUruNet.dll", "4-Lector\SDK-NET\DPXUru.dll", "4-Lector\SDK-NET\DPCtlXUru.dll",
        "5-Scripts\Register-BackupTask.ps1", "5-Scripts\Set-BackupDirectoryAcl.ps1", "5-Scripts\Send-BackupAlert.ps1",
        "5-Scripts\Copiar-Respaldo.ps1", "5-Scripts\COPIAR-RESPALDO.cmd") | Where-Object { -not (Test-Path -LiteralPath (Join-Path $Kit $_) -PathType Leaf) }
    $zip = @(Buscar-EnKit "1-Paquete" "SistemaGimnasio-*.zip")
    if ($zip.Count -ne 1) { $faltan = @($faltan) + "1-Paquete\SistemaGimnasio-*.zip (debe haber uno)" }
    elseif (-not (Test-Path -LiteralPath "$($zip[0].FullName).sha256" -PathType Leaf)) { $faltan = @($faltan) + "1-Paquete\$($zip[0].Name).sha256" }
    if (@(Buscar-EnKit "3-Herramientas" "MsSqlCmdLnUtils*.msi").Count -ne 1) { $faltan = @($faltan) + "3-Herramientas\MsSqlCmdLnUtils.msi (debe haber uno)" }
    if (@($faltan).Count -gt 0) { throw "El kit está incompleto. Vuelva a copiarlo. Falta: $($faltan -join '; ')" }
    Exigir-PaqueteIntegro $zip[0].FullName
    Bien "Kit completo"
    if (-not (Test-Path -LiteralPath (Join-Path $Kit "4-Lector\RTE\setup.exe")) -and -not (Test-Path -LiteralPath (Join-Path $env:SystemRoot "SysWOW64\dpfpdd.dll"))) {
        Aviso "El kit no trae el instalador del lector (4-Lector\RTE\setup.exe). Puede seguir, pero no habrá huella hasta conseguirlo."
    }
}

function Comprobar-Requisitos {
    Paso "1/7 Requisitos de la PC"
    Proteger-Kit
    Comprobar-Kit
    # Antes de instalar nada: si esta PC ya trabaja con otra base, no se toca.
    if ((Obtener-EstadoInstalacion) -eq "completa") { Exigir-MismaBase }
    if (-not [Environment]::Is64BitOperatingSystem) { throw "Windows es de 32 bits. SQL Server necesita Windows 10 u 11 de 64 bits." }
    if (-not [Environment]::Is64BitProcess) { throw "Abra la consola de PowerShell normal, no la de 32 bits (x86)." }
    $so = Get-CimInstance Win32_OperatingSystem
    if ([int]$so.BuildNumber -lt 17763) { throw "$($so.Caption) es demasiado antiguo. Se necesita Windows 10 (1809 o posterior) o Windows 11." }
    if ($env:PROCESSOR_ARCHITECTURE -ne "AMD64") { throw "El procesador es $env:PROCESSOR_ARCHITECTURE. Se necesita Intel o AMD de 64 bits." }
    Bien "$($so.Caption) (compilación $($so.BuildNumber))"

    $gbRam = [math]::Round($so.TotalVisibleMemorySize / 1MB, 1)
    if ($gbRam -lt 3.5) { Aviso "La PC tiene $gbRam GB de memoria; se recomiendan 8 GB." } else { Bien "Memoria: $gbRam GB" }
    $unidad = $env:SystemDrive
    $gbLibres = [math]::Round((Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$unidad'").FreeSpace / 1GB, 1)
    if ($gbLibres -lt 10) { throw "Quedan $gbLibres GB libres en $unidad. Libere espacio hasta tener al menos 10 GB." }
    Bien "Espacio libre en ${unidad}: $gbLibres GB"

    $net = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full" -Name Release -ErrorAction SilentlyContinue
    if ($null -eq $net -or [int]$net.Release -lt 528040) {
        throw "Falta .NET Framework 4.8. Ejecute Windows Update (o el instalador sin conexión de Microsoft), reinicie y vuelva a empezar."
    }
    Bien ".NET Framework 4.8"
    Bien "Fecha y zona horaria: $((Get-Date).ToString('dd/MM/yyyy HH:mm')) · $([TimeZoneInfo]::Local.DisplayName)"
    if (-not (Confirmar "  ¿La fecha, la hora y la zona horaria son correctas?")) {
        throw "Corríjalas en Configuración > Hora e idioma y vuelva a ejecutar. De ellas dependen los vencimientos y los cobros."
    }
}

function Comprobar-SectorDisco {
    # SQL Server no arranca en discos NVMe que declaran sectores de más de 4 KB (frecuente con Windows 11).
    # https://learn.microsoft.com/troubleshoot/sql/database-engine/database-file-operations/troubleshoot-os-4kb-disk-sector-size
    $mayor = 0
    foreach ($linea in @(& fsutil.exe fsinfo sectorinfo $env:SystemDrive)) {
        if ($linea -match '^\s*PhysicalBytesPerSectorFor(Atomicity|Performance)\s*:\s*(\d+)') { $mayor = [math]::Max($mayor, [int]$Matches[2]) }
    }
    if ($mayor -le 4096) { Bien "Tamaño de sector del disco compatible ($mayor bytes)"; return }
    Aviso "El disco declara sectores de $mayor bytes y SQL Server no arrancaría."
    if (-not (Confirmar "  ¿Aplicar el ajuste oficial de Microsoft? Después habrá que reiniciar")) { throw "Sin ese ajuste no se puede instalar SQL Server en este disco." }
    $ruta = "HKLM:\SYSTEM\CurrentControlSet\Services\stornvme\Parameters\Device"
    if (-not (Test-Path $ruta)) { New-Item -Path $ruta -Force | Out-Null }
    New-ItemProperty -Path $ruta -Name "ForcedPhysicalSectorSizeInBytes" -PropertyType MultiString -Value @("* 4095") -Force | Out-Null
    Write-Host "`nREINICIE la PC y vuelva a ejecutar INSTALAR.cmd: continuará desde aquí." -ForegroundColor Yellow
    exit 3010
}

function Instalar-SqlServer {
    Paso "2/7 SQL Server Express ($Instancia)"
    if ($null -eq (Obtener-Instancia)) {
        Comprobar-SectorDisco
        $setup = Join-Path $Kit "2-SQLServer\SETUP.EXE"
        Exigir-FirmaMicrosoft $setup
        if (-not (Confirmar "  ¿Acepta los términos de licencia de Microsoft SQL Server Express?")) { throw "Sin aceptar la licencia no se puede instalar SQL Server." }
        $yo = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        Write-Host "  Instalando. Tarda entre 5 y 15 minutos; no cierre esta ventana..."
        $argumentos = @(
            "/Q", "/ACTION=Install", "/FEATURES=SQLENGINE", "/INSTANCENAME=$NombreInstancia",
            "/IACCEPTSQLSERVERLICENSETERMS", "/SUPPRESSPRIVACYSTATEMENTNOTICE", "/UPDATEENABLED=False",
            "/SQLSVCACCOUNT=`"NT Service\MSSQL`$$NombreInstancia`"", "/SQLSVCSTARTUPTYPE=Automatic",
            "/SQLSYSADMINACCOUNTS=`"$yo`"", "/SQLCOLLATION=SQL_Latin1_General_CP1_CI_AS", "/TCPENABLED=0", "/NPENABLED=0"
        )
        $proceso = Start-Process -FilePath $setup -ArgumentList $argumentos -Wait -PassThru -WindowStyle Hidden
        if ($proceso.ExitCode -notin @(0, 3010)) {
            throw "SQL Server no se instaló (código $($proceso.ExitCode)). Vea Summary.txt en 'C:\Program Files\Microsoft SQL Server\170\Setup Bootstrap\Log'."
        }
        if ($proceso.ExitCode -eq 3010) {
            Write-Host "`nSQL Server pide reiniciar. REINICIE la PC y vuelva a ejecutar INSTALAR.cmd." -ForegroundColor Yellow
            exit 3010
        }
    } else { Bien "La instancia ya existe; no se reinstala" }

    $servicio = "MSSQL`$$NombreInstancia"
    if ((Get-Service $servicio).Status -ne "Running") { Start-Service $servicio }
    if ([int](Invocar-Sql "SELECT CAST(IS_SRVROLEMEMBER(N'sysadmin') AS INT)") -ne 1) {
        throw "Su cuenta de Windows no administra $Instancia. Ejecute esto con la cuenta que instaló SQL Server."
    }
    Bien "SQL Server $(Invocar-Sql "SELECT CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(64))") en marcha"
}

function Instalar-Sqlcmd {
    # La versión 15 (ODBC 17): desde la 18, sqlcmd exige un certificado que una instancia local recién instalada no tiene.
    $exe = Join-Path $env:ProgramFiles "Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe"
    if (-not (Test-Path -LiteralPath $exe)) {
        if (-not (Test-Path "HKLM:\SOFTWARE\ODBC\ODBCINST.INI\ODBC Driver 17 for SQL Server")) {
            $odbc = @(Get-ChildItem -LiteralPath (Join-Path $Kit "2-SQLServer") -Recurse -Filter "msodbcsql.msi" -File | Where-Object { $_.FullName -match '\\170\\x64\\' })
            if ($odbc.Count -eq 0) { throw "El kit no trae el controlador ODBC 17 (2-SQLServer\...\odbc\170\x64\msodbcsql.msi). Vuelva a copiarlo." }
            Exigir-FirmaMicrosoft $odbc[0].FullName
            $proceso = Start-Process msiexec.exe -ArgumentList @("/i", "`"$($odbc[0].FullName)`"", "/qn", "/norestart", "IACCEPTMSODBCSQLLICENSETERMS=YES") -Wait -PassThru
            if ($proceso.ExitCode -notin @(0, 3010)) { throw "No se instaló el controlador ODBC 17 (código $($proceso.ExitCode))." }
            Bien "Controlador ODBC 17"
        }
        $msi = @(Buscar-EnKit "3-Herramientas" "MsSqlCmdLnUtils*.msi")
        Exigir-FirmaMicrosoft $msi[0].FullName
        $proceso = Start-Process msiexec.exe -ArgumentList @("/i", "`"$($msi[0].FullName)`"", "/qn", "/norestart", "IACCEPTMSSQLCMDLNUTILSLICENSETERMS=YES") -Wait -PassThru
        if ($proceso.ExitCode -notin @(0, 3010) -or -not (Test-Path -LiteralPath $exe)) { throw "No se instaló sqlcmd (código $($proceso.ExitCode))." }
    }
    Bien "sqlcmd 15"
    return $exe
}

function Preparar-CuentaOperacion {
    Paso "3/7 Cuenta de Windows para recepción"
    $cuenta = Get-LocalUser -Name $CuentaOperacion -ErrorAction SilentlyContinue
    if ($null -eq $cuenta) {
        $clave = $ClaveOperacion
        if ($null -eq $clave) {
            if ($Desatendido) { throw "Con -Desatendido hay que indicar -ClaveOperacion para crear la cuenta." }
            Write-Host "  Se creará la cuenta '$CuentaOperacion', sin permisos de administrador. Es la que usará recepción."
            while ($true) {
                $clave = Read-Host "  Contraseña de Windows para '$CuentaOperacion' (mínimo 8 caracteres)" -AsSecureString
                $repetida = Read-Host "  Repita la contraseña" -AsSecureString
                $a = (New-Object System.Net.NetworkCredential("", $clave)).Password
                $b = (New-Object System.Net.NetworkCredential("", $repetida)).Password
                if ($a.Length -ge 8 -and $a -ceq $b) { break }
                Write-Host "  No coinciden o tiene menos de 8 caracteres. Inténtelo de nuevo." -ForegroundColor Yellow
            }
        }
        $cuenta = New-LocalUser -Name $CuentaOperacion -Password $clave -FullName "Recepción" -Description "Uso diario de Sistema Gimnasio" -PasswordNeverExpires
        Bien "Cuenta '$CuentaOperacion' creada"
    } else { Bien "La cuenta '$CuentaOperacion' ya existe" }

    # Por SID: los nombres de los grupos cambian con el idioma de Windows.
    $administradores = Get-LocalGroup -SID "S-1-5-32-544"
    if (@(Get-LocalGroupMember -Group $administradores -ErrorAction SilentlyContinue | Where-Object { $_.SID -eq $cuenta.SID }).Count -gt 0) {
        throw "'$CuentaOperacion' es administradora de Windows. Use otra con -CuentaOperacion: recepción no debe tener ese permiso."
    }
    $usuarios = Get-LocalGroup -SID "S-1-5-32-545"
    if (@(Get-LocalGroupMember -Group $usuarios -ErrorAction SilentlyContinue | Where-Object { $_.SID -eq $cuenta.SID }).Count -eq 0) {
        Add-LocalGroupMember -Group $usuarios -Member $cuenta
    }

    $login = "$env:COMPUTERNAME\$CuentaOperacion"
    [void](Invocar-Sql -Parametros @{ "@login" = $login } -Consulta @"
IF SUSER_ID(@login) IS NULL
BEGIN
    DECLARE @sql NVARCHAR(400) = N'CREATE LOGIN ' + QUOTENAME(@login) + N' FROM WINDOWS;';
    EXEC sys.sp_executesql @sql;
END;
"@)
    Bien "Acceso limitado a SQL Server para $login"
    return $login
}

function Obtener-EstadoInstalacion {
    $ruta = Join-Path $RaizApp "estado\instalacion.json"
    if (-not (Test-Path -LiteralPath $ruta)) { return "ninguna" }
    $estado = Get-Content -LiteralPath $ruta -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -ne $estado.operacionEnCurso) { return "interrumpida" }
    if ($null -ne $estado.actual -and (Test-Path -LiteralPath (Join-Path $RaizApp "app\Sistema_Gimnasio.exe"))) { return "completa" }
    return "ninguna"
}

function Exigir-MismaBase {
    # Si la aplicación ya instalada usa otra base, el respaldo que se configura después no protegería sus datos.
    $xml = [xml](Get-Content -LiteralPath (Join-Path $RaizApp "app\Sistema_Gimnasio.exe.config") -Raw)
    $nodo = $xml.SelectSingleNode("/configuration/connectionStrings/add[@name='GymDbConnection']")
    if ($null -eq $nodo) { throw "No se puede leer a qué base se conecta la aplicación instalada. Pida ayuda a soporte." }
    $actual = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($nodo.GetAttribute("connectionString"))
    $servidor = $actual["Data Source"] -replace '^(\(local\)|localhost|127\.0\.0\.1)(?=\\)', '.' -replace ('^' + [regex]::Escape($env:COMPUTERNAME) + '(?=\\)'), '.'
    if ($servidor -ine $Instancia -or $actual["Initial Catalog"] -ine $Base) {
        throw "La aplicación ya instalada usa otra base ($($actual['Data Source']) / $($actual['Initial Catalog'])). Este asistente es para una PC nueva y no continúa. Pida ayuda a soporte."
    }
}

function Asegurar-RolAplicacion([string]$Login, [string]$Sqlcmd) {
    # Install-Gym.ps1 solo da el permiso a la cuenta con la que se instaló; la de ahora puede ser otra.
    $consulta = @"
SELECT COUNT(*) FROM sys.database_role_members m
JOIN sys.database_principals r ON r.principal_id = m.role_principal_id AND r.name = N'rl_GymAppRuntime'
JOIN sys.database_principals u ON u.principal_id = m.member_principal_id AND u.sid = SUSER_SID(@login)
"@
    if ([int](Invocar-Sql $consulta $Base @{ "@login" = $Login }) -gt 0) { return }
    & $Sqlcmd -S $Instancia -E -d $Base -b -f 65001 -v "AppSqlUser=$Login" -i (Join-Path $CarpetaInstalador "scripts\Configure-SqlLeastPrivilege.sql") | Out-Null
    if ($LASTEXITCODE -ne 0 -or [int](Invocar-Sql $consulta $Base @{ "@login" = $Login }) -eq 0) { throw "No se pudo dar a $Login acceso a la aplicación (código $LASTEXITCODE)." }
    Bien "Acceso a la aplicación para $Login"
}

function Instalar-Aplicacion([string]$Login, [string]$Sqlcmd) {
    Paso "4/7 Aplicación y base de datos"
    $zip = @(Buscar-EnKit "1-Paquete" "SistemaGimnasio-*.zip")
    Exigir-PaqueteIntegro $zip[0].FullName

    # En Archivos de programa solo escriben los administradores: nadie más puede cambiar lo que se ejecuta elevado.
    if (Test-Path -LiteralPath $CarpetaInstalador) { Remove-Item -LiteralPath $CarpetaInstalador -Recurse -Force }
    Expand-Archive -LiteralPath $zip[0].FullName -DestinationPath $CarpetaInstalador
    foreach ($s in (Get-ChildItem -LiteralPath (Join-Path $Kit "5-Scripts") -File)) { Copy-Item -LiteralPath $s.FullName -Destination (Join-Path $CarpetaInstalador "scripts") -Force }

    [System.IO.File]::WriteAllText((Join-Path $CarpetaInstalador "scripts\carpeta-respaldos.txt"), $CarpetaRespaldos)

    if ((Obtener-EstadoInstalacion) -eq "interrumpida") {
        Write-Host "  La instalación anterior se interrumpió. Recuperándola..."
        $codigo = Ejecutar-Script (Join-Path $CarpetaInstalador "scripts\Install-Gym.ps1") @("-RecoverOnly", "-InstallRoot", $RaizApp, "-ServerInstance", $Instancia, "-SqlcmdPath", $Sqlcmd)
        if ($codigo -notin 0, 2 -or (Obtener-EstadoInstalacion) -eq "interrumpida") { throw "No se pudo recuperar la instalación interrumpida (código $codigo). El motivo está arriba. Pida ayuda a soporte." }
    }
    if ((Obtener-EstadoInstalacion) -eq "completa") {
        Exigir-MismaBase
        Bien "La aplicación ya está instalada; no se reinstala"
        Asegurar-RolAplicacion -Login $Login -Sqlcmd $Sqlcmd
        return
    }
    $codigo = Ejecutar-Script (Join-Path $CarpetaInstalador "scripts\Install-Gym.ps1") @(
        "-PackagePath", $zip[0].FullName, "-InstallRoot", $RaizApp, "-ServerInstance", $Instancia, "-InitializeDatabase",
        "-AppSqlUser", $Login, "-VendorSdkPath", (Join-Path $Kit "4-Lector\SDK-NET"), "-SqlcmdPath", $Sqlcmd)
    if ($codigo -eq 2) { Aviso "La aplicación se instaló, pero el diagnóstico encontró errores (arriba, en rojo)." }
    elseif ($codigo -ne 0) { throw "Install-Gym.ps1 terminó con código $codigo. El motivo está arriba." }
}

function Crear-PrimerAdministrador {
    Paso "5/7 Primer administrador del sistema"
    if ([int](Invocar-Sql "SELECT COUNT(*) FROM dbo.Operadores WHERE rol = N'admin' AND activo = 1" $Base) -gt 0) { Bien "Ya hay un administrador"; return }
    if ($OmitirAdministrador -or $Desatendido) { Aviso "No se creó el administrador: sin él no se puede iniciar sesión."; return }
    Write-Host "  Con esta cuenta se entra a la aplicación. No es la de Windows. Anótela en un lugar seguro."
    for ($intento = 1; $intento -le 5; $intento++) {
        if ((Ejecutar-Script (Join-Path $CarpetaInstalador "scripts\Initialize-FirstAdmin.ps1") @("-ServerInstance", $Instancia)) -eq 0) { Bien "Administrador creado"; return }
        Write-Host "  No se creó. Inténtelo de nuevo." -ForegroundColor Yellow
    }
    throw "No se pudo crear el administrador. Vuelva a ejecutar INSTALAR.cmd: retomará este paso."
}

function Configurar-Respaldo([string]$Sqlcmd) {
    Paso "6/7 Respaldo diario"
    # Permiso mínimo para respaldar y verificar como SYSTEM (Docs/OPERATIONS.md, sección 1.5).
    [void](Invocar-Sql @"
DECLARE @sys SYSNAME = SUSER_SNAME(0x010100000000000512000000), @sql NVARCHAR(MAX);
IF SUSER_ID(@sys) IS NULL BEGIN SET @sql = N'CREATE LOGIN ' + QUOTENAME(@sys) + N' FROM WINDOWS;'; EXEC sys.sp_executesql @sql; END;
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE sid = 0x010100000000000512000000)
BEGIN SET @sql = N'CREATE USER ' + QUOTENAME(@sys) + N' FOR LOGIN ' + QUOTENAME(@sys) + N';'; EXEC sys.sp_executesql @sql; END;
SELECT @sql = N'GRANT CREATE DATABASE TO ' + QUOTENAME(name) + N';' FROM sys.database_principals WHERE sid = 0x010100000000000512000000;
EXEC sys.sp_executesql @sql;
"@)
    [void](Invocar-Sql @"
DECLARE @sys SYSNAME = SUSER_SNAME(0x010100000000000512000000), @sql NVARCHAR(MAX);
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE sid = 0x010100000000000512000000)
BEGIN SET @sql = N'CREATE USER ' + QUOTENAME(@sys) + N' FOR LOGIN ' + QUOTENAME(@sys) + N';'; EXEC sys.sp_executesql @sql; END;
SELECT @sql = N'ALTER ROLE [db_backupoperator] ADD MEMBER ' + QUOTENAME(name) + N';' FROM sys.database_principals WHERE sid = 0x010100000000000512000000;
EXEC sys.sp_executesql @sql;
"@ $Base)

    $codigo = Ejecutar-Script (Join-Path $CarpetaInstalador "scripts\Register-BackupTask.ps1") @("-BackupDirectory", $CarpetaRespaldos, "-ServerInstance", $Instancia, "-SqlcmdPath", $Sqlcmd)
    if ($codigo -ne 0) { throw "No se registró el respaldo diario (código $codigo). El motivo está arriba." }

    $inicio = Get-Date
    Start-ScheduledTask -TaskPath "\GymSystem\" -TaskName "GymSystem-RespaldoDiario"
    $limite = $inicio.AddMinutes(5)
    do {
        Start-Sleep -Seconds 2
        $tarea = Get-ScheduledTask -TaskPath "\GymSystem\" -TaskName "GymSystem-RespaldoDiario"
        $info = $tarea | Get-ScheduledTaskInfo
    } while (((Get-Date) -lt $limite) -and ($tarea.State -eq "Running" -or $info.LastRunTime -lt $inicio.AddSeconds(-2)))
    $archivo = Get-ChildItem -LiteralPath $CarpetaRespaldos -Filter "*.bak" -File | Where-Object { $_.LastWriteTime -ge $inicio.AddSeconds(-2) } | Select-Object -First 1
    if ($info.LastTaskResult -ne 0 -or $null -eq $archivo) {
        Aviso "El primer respaldo no terminó bien (código $($info.LastTaskResult)). Revise $CarpetaRespaldos\_estado\gym-backup.log."
        return
    }
    Bien "Respaldo diario a las 23:15 en $CarpetaRespaldos; el primero ya está hecho y verificado"
}

function Finalizar-Puesto {
    Paso "7/7 Accesos directos y lector de huellas"
    $shell = New-Object -ComObject WScript.Shell
    $escritorio = [Environment]::GetFolderPath("CommonDesktopDirectory")
    foreach ($par in @(
        @("Sistema Gimnasio.lnk", (Join-Path $RaizApp "app\Sistema_Gimnasio.exe")),
        @("Copiar respaldo a USB.lnk", (Join-Path $CarpetaInstalador "scripts\COPIAR-RESPALDO.cmd")))) {
        $acceso = $shell.CreateShortcut((Join-Path $escritorio $par[0]))
        $acceso.TargetPath = $par[1]
        $acceso.WorkingDirectory = Split-Path -Parent $par[1]
        $acceso.Save()
    }
    Bien "Accesos directos «Sistema Gimnasio» y «Copiar respaldo a USB» en el escritorio de todos los usuarios"

    # La aplicación corre en 32 bits: necesita las bibliotecas del fabricante en SysWOW64, no en System32.
    if (Test-Path -LiteralPath (Join-Path $env:SystemRoot "SysWOW64\dpfpdd.dll")) { Bien "Software del lector (32 bits) instalado" }
    else { Aviso "Falta el software del lector (DigitalPersona U.are.U RTE). La aplicación funciona, pero sin huella. Vea el paso 5 de la guía de instalación." }
    $lector = @(Get-CimInstance Win32_PnPEntity | Where-Object { $_.PNPDeviceID -like "USB\VID_05BA&PID_000A*" })
    if ($lector.Count -gt 0) { Bien "Lector conectado: $($lector[0].Name)" } else { Aviso "No se detecta el lector de huellas conectado." }
}

$identidad = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $identidad.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Ejecute INSTALAR.cmd y acepte el aviso de administrador." -ForegroundColor Red
    exit 1
}

$registro = Join-Path $env:ProgramData ("GymInstalacion-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
Start-Transcript -LiteralPath $registro | Out-Null
$salida = 0
try {
    Comprobar-Requisitos
    Instalar-SqlServer
    $sqlcmd = Instalar-Sqlcmd
    $login = Preparar-CuentaOperacion
    Instalar-Aplicacion -Login $login -Sqlcmd $sqlcmd
    Crear-PrimerAdministrador
    Configurar-Respaldo -Sqlcmd $sqlcmd
    Finalizar-Puesto

    if ($Avisos.Count -gt 0) {
        $salida = 2
        Write-Host "`nINSTALADO, con avisos por atender:" -ForegroundColor Yellow
        foreach ($a in $Avisos) { Write-Host "  - $a" -ForegroundColor Yellow }
    } else { Write-Host "`nINSTALACIÓN COMPLETA." -ForegroundColor Green }
    Write-Host "`nSiguiente paso: cierre sesión de Windows, entre como '$CuentaOperacion' y abra «Sistema Gimnasio»."
} catch {
    $salida = 1
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Corrija la causa y vuelva a ejecutar INSTALAR.cmd: lo ya hecho no se repite." -ForegroundColor Red
    Write-Host "Registro: $registro"
} finally {
    Stop-Transcript | Out-Null
}
exit $salida
