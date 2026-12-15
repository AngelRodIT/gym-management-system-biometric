[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance,
    [string]$SqlUser,
    [string]$SqlPassword
)

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    if ($PSScriptRoot) {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
    }
    if ([string]::IsNullOrWhiteSpace($RepoRoot) -or -not (Test-Path -LiteralPath $RepoRoot)) {
        $RepoRoot = (Get-Location).Path
    }
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

$ErrorActionPreference = "Continue"
$failedChecks = 0

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Running Issue #2 Checks: Retiro de Planes sin Perdida" -ForegroundColor Cyan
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

# ---------------------------------------------------------
# Test 1: SQL Schema & Migration Integrity (UTF-8, NO ACTION, soft-retire)
# ---------------------------------------------------------
Write-Host "`n--- Test 1: Esquema SQL y Migracion 001 ---" -ForegroundColor Yellow

$schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
$migrationPath = Join-Path $RepoRoot "database\migrations\001_retiro_planes.sql"

foreach ($fileInfo in @(
    @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
    @{ Label = "database/migrations/001_retiro_planes.sql"; Path = $migrationPath }
)) {
    $exists = Test-Path -LiteralPath $fileInfo.Path
    Assert-Check "Exists ($($fileInfo.Label))" $exists $(if ($exists) { "Archivo encontrado" } else { "Archivo faltante" })
    if ($exists) {
        $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
        $hasNul = $bytes -contains 0
        Assert-Check "No NUL bytes ($($fileInfo.Label))" (-not $hasNul) $(if (-not $hasNul) { "Sin bytes NUL" } else { "Contiene bytes NUL" })
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        $utf8Ok = $true
        try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
        Assert-Check "Strict UTF-8 ($($fileInfo.Label))" $utf8Ok $(if ($utf8Ok) { "UTF-8 valido" } else { "Secuencias UTF-8 invalidas" })
    }
}

$schemaText = Get-Content -LiteralPath $schemaPath -Raw
$migrationText = Get-Content -LiteralPath $migrationPath -Raw

Assert-Check "No ON DELETE CASCADE in SistemaGimnasio.sql" (-not ($schemaText -match 'ON\s+DELETE\s+CASCADE')) `
    "FK_Pago_Membresia no usa ON DELETE CASCADE"

Assert-Check "FK_Pago_Membresia uses ON DELETE NO ACTION" ($schemaText -match 'FK_Pago_Membresia[\s\S]*?ON\s+DELETE\s+NO\s+ACTION') `
    "FK_Pago_Membresia declara ON DELETE NO ACTION"

Assert-Check "Membresias defines activa & fechaRetiro" (($schemaText -match '\bactiva\s+BIT\s+NOT\s+NULL') -and ($schemaText -match '\bfechaRetiro\s+DATETIME\s+NULL')) `
    "Columnas activa y fechaRetiro definidas en dbo.Membresias"

Assert-Check "Migration 001 is transactional with XACT_ABORT and ROLLBACK" (($migrationText -match 'SET\s+XACT_ABORT\s+ON') -and ($migrationText -match 'BEGIN\s+TRANSACTION') -and ($migrationText -match 'ROLLBACK\s+TRANSACTION')) `
    "Migracion 001 envuelta en transaccion atomica con XACT_ABORT y ROLLBACK"

# ---------------------------------------------------------
# Test 2: Core Data Layer (No physical delete, active filtering)
# ---------------------------------------------------------
Write-Host "`n--- Test 2: Capa Gym_System.Core ---" -ForegroundColor Yellow

$membresiasConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Membresias_conexion.cs"
$membresiasAgregarPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Membresias_agregar.cs"
$miembrosConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"

$membresiasConexionText = Get-Content -LiteralPath $membresiasConexionPath -Raw
$miembrosConexionText = Get-Content -LiteralPath $miembrosConexionPath -Raw

Assert-Check "No DELETE FROM Membresias in Membresias_conexion" (-not ($membresiasConexionText -match 'DELETE\s+FROM\s+(dbo\.)?Membresias')) `
    "Sin borrado fisico de membresias en Membresias_conexion.cs"

Assert-Check "No member disassociation in Membresias_conexion" (-not ($membresiasConexionText -match 'UPDATE\s+(dbo\.)?Miembros\s+SET\s+idMembresia\s*=\s*NULL')) `
    "Membresias_conexion.cs ya no desasocia socios al retirar un plan"

Assert-Check "RetirarMembresia is transactional with UPDLOCK" (($membresiasConexionText -match 'public\s+bool\s+RetirarMembresia\s*\(\s*long') -and ($membresiasConexionText -match 'BeginTransaction') -and ($membresiasConexionText -match 'UPDLOCK,\s*ROWLOCK') -and ($membresiasConexionText -match 'SET\s+activa\s*=\s*0')) `
    "RetirarMembresia actualiza activa=0 dentro de transaccion con UPDLOCK, ROWLOCK"

Assert-Check "ObtenerMembresiasActivas filters activa = 1" ($membresiasConexionText -match 'ObtenerMembresiasActivas[\s\S]*?WHERE\s+activa\s*=\s*1') `
    "ObtenerMembresiasActivas filtra exclusivamente planes activos"

Assert-Check "RegistrarPago rejects retired plans" ($miembrosConexionText -match 'FROM\s+Membresias[\s\S]*?WHERE\s+Id\s*=\s*@IdMembresia\s+AND\s+activa\s*=\s*1') `
    "RegistrarPago valida activa = 1 en la membresia dentro de la transaccion"

Assert-Check "No MessageBox or WinForms in Membresias_conexion" ((-not ($membresiasConexionText -match '\bMessageBox\b')) -and (-not ($membresiasConexionText -match 'System\.Windows\.Forms'))) `
    "Membresias_conexion permanece desacoplado de UI"

$hasAltaValidationCall = $membresiasConexionText -match 'InsertarMembresia\s*\(\s*Membresias_agregar\s+membresia\s*\)\s*\{[\s\S]*?ValidarMembresiaParaAlta\s*\(\s*membresia\s*\)\s*;[\s\S]*?new\s+SqlConnection'
$hasAltaValidationRules = ($membresiasConexionText -match 'NombreLongitudMaxima\s*=\s*100') -and
                          ($membresiasConexionText -match 'PrecioMinimo\s*=\s*-99999999\.99m') -and
                          ($membresiasConexionText -match 'PrecioMaximo\s*=\s*99999999\.99m') -and
                          ($membresiasConexionText -match 'decimal\.Round\s*\(\s*membresia\.Precio\s*,\s*2\s*\)\s*!=\s*membresia\.Precio') -and
                          ($membresiasConexionText -match 'UnidadDuracionLongitudMaxima\s*=\s*20')
Assert-Check "InsertarMembresia validates before SQL (no silent truncation/rounding)" ($hasAltaValidationCall -and $hasAltaValidationRules) `
    "InsertarMembresia invoca ValidarMembresiaParaAlta antes de abrir SQL y rechaza >100 chars, >2 decimales y fuera de DECIMAL(10,2) en ambos signos"

# ---------------------------------------------------------
# Test 3: UI Views (Explicit retire action + active billing filter)
# ---------------------------------------------------------
Write-Host "`n--- Test 3: Vistas MembresiasWindow y PagoButWindow ---" -ForegroundColor Yellow

$membresiasXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\MembresiasWindow.xaml"
$membresiasCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\MembresiasWindow.xaml.cs"
$pagoButCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs"

$membresiasXaml = Get-Content -LiteralPath $membresiasXamlPath -Raw
$membresiasCs = Get-Content -LiteralPath $membresiasCsPath -Raw
$pagoButCs = Get-Content -LiteralPath $pagoButCsPath -Raw

Assert-Check "MembresiasWindow replaces TrashCan with explicit Retirar action" ((-not ($membresiasXaml -match 'TrashCanOutline')) -and ($membresiasXaml -match 'Text="Retirar"') -and ($membresiasXaml -match 'Header="Estado"')) `
    "MembresiasWindow presenta accion explicita Retirar y columna Estado"

Assert-Check "MembresiasWindow informs about active members before retiring" (($membresiasCs -match 'ContarSociosVigentesPorMembresia') -and ($membresiasCs -match 'ConstruirMensajeConfirmacionRetiro') -and ($membresiasCs -match 'RetirarMembresia')) `
    "MembresiasWindow consulta socios vigentes e informa antes de retirar"

Assert-Check "PagoButWindow loads active plans only" ($pagoButCs -match 'ObtenerMembresiasActivas\s*\(') `
    "PagoButWindow usa ObtenerMembresiasActivas() para nuevos cobros"

# ---------------------------------------------------------
# Test 4: Seam Unit Tests via Roslyn csc.exe (when available on Windows)
# ---------------------------------------------------------
Write-Host "`n--- Test 4: Seam de pruebas unitarias (Mensaje de retiro, DTO y validacion de alta) ---" -ForegroundColor Yellow

$cscExe = $null
if (-not [string]::IsNullOrWhiteSpace($env:ROSLYN_CSC_PATH) -and (Test-Path -LiteralPath $env:ROSLYN_CSC_PATH)) {
    $cscExe = $env:ROSLYN_CSC_PATH
}
if (-not $cscExe) {
    $vswhereExe = Join-Path "${env:ProgramFiles(x86)}" "Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vswhereExe) {
        $vswhereMatches = & $vswhereExe -latest -products * -requires Microsoft.Component.MSBuild -find "MSBuild\Current\Bin\Roslyn\csc.exe" 2>$null
        $cscExe = $vswhereMatches | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    }
}
if (-not $cscExe) {
    $cscCandidates = @(
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe"
    )
    $cscExe = $cscCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}

function Test-ThrowsArgumentException {
    param(
        [scriptblock]$Action
    )
    try {
        & $Action | Out-Null
        return @{ Threw = $false; Type = ""; Message = "" }
    } catch {
        $ex = $_.Exception
        while ($null -ne $ex.InnerException -and (
            $ex -is [System.Reflection.TargetInvocationException] -or
            $ex -is [System.Management.Automation.MethodInvocationException]
        )) {
            $ex = $ex.InnerException
        }
        return @{
            Threw = ($ex -is [System.ArgumentException])
            Type = $ex.GetType().FullName
            Message = $ex.Message
        }
    }
}

if ($cscExe) {
    $tempDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "Membresias_SeamTest_$([System.Guid]::NewGuid().ToString('N'))")
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $tempDll = Join-Path $tempDir "Membresias_SeamTest.dll"
    $helperPath = Join-Path $tempDir "RetiroPlanesAuthHelper.cs"
    $helperCode = @'
using System;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public static class RetiroPlanesAuthHelper
    {
        public static IDisposable IniciarAdminSintetico()
        {
            DateTime ahora = DateTime.UtcNow;
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                id,
                "admin.seam",
                "Admin Seam",
                RolOperador.Admin,
                true,
                false,
                ahora));
            OperadorAutenticado op = new OperadorAutenticado(1L, "admin.seam", "Admin Seam", RolOperador.Admin, ahora);
            IDisposable scope = SesionOperador.UsarContextoTemporal(op, ahora);
            return new Restablecedor(scope);
        }

        private sealed class Restablecedor : IDisposable
        {
            private readonly IDisposable _scope;
            public Restablecedor(IDisposable scope) { _scope = scope; }
            public void Dispose()
            {
                try { _scope.Dispose(); }
                finally { Autorizacion.RestablecerValidadorPorDefecto(); }
            }
        }
    }
}
'@
    try {
        [System.IO.File]::WriteAllText($helperPath, $helperCode, (New-Object System.Text.UTF8Encoding($false)))
        $seguridadDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad"
        $segFiles = @()
        if (Test-Path -LiteralPath $seguridadDir) {
            $segFiles = Get-ChildItem -LiteralPath $seguridadDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }
        }
        $cscArgs = @("/nologo", "/target:library", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll", "/out:$tempDll", "$membresiasAgregarPath", "$membresiasConexionPath", "$helperPath") + $segFiles
        $compileOut = & $cscExe @cscArgs 2>&1
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            $asm = [System.Reflection.Assembly]::Load($bytes)

            $dtoType = $asm.GetType("Gym_System.Core.Membresias_agregar")
            $dtoActivo = [Activator]::CreateInstance($dtoType, @([long]1, "Mensual", 1, [decimal]500, "Meses"))
            $dtoRetirado = [Activator]::CreateInstance($dtoType, @([long]2, "Promo", 1, [decimal]300, "Meses", $false, [Nullable[DateTime]]::new([DateTime]::new(2026, 6, 1))))
            $dtoOk = ($dtoActivo.Activa -eq $true -and $dtoActivo.Estado -eq "Activa" -and $dtoRetirado.Activa -eq $false -and $dtoRetirado.Estado -eq "Retirada")
            Assert-Check "Membresias_agregar DTO Activa/Retirada state" $dtoOk "Estado DTO calculado correctamente"

            $connType = $asm.GetType("Gym_System.Data.Membresias_conexion")
            $msgMethod = $connType.GetMethod("ConstruirMensajeConfirmacionRetiro")
            $msgConSocios = $msgMethod.Invoke($null, @("Plan Mensual", 5))
            $msgSinSocios = $msgMethod.Invoke($null, @("Plan Basico", 0))

            $msgOk = ($msgConSocios -match 'Plan Mensual') -and ($msgConSocios -match '5') -and ($msgConSocios -match 'cobros nuevos') -and ($msgConSocios -match 'pagos') -and
                     ($msgSinSocios -match 'Plan Basico') -and ($msgSinSocios -match 'No hay socios vigentes')
            Assert-Check "ConstruirMensajeConfirmacionRetiro seam test" $msgOk "Mensaje de confirmacion informa cobros nuevos, pagos y socios vigentes"

            # Validacion de alta de plan sin perdida silenciosa (Sol bloqueante en #2)
            # Establecer sesion admin sintetica + validador en memoria para probar validacion de InsertarMembresia antes de SQL
            $authHelperType = $asm.GetType("Gym_System.Tests.RetiroPlanesAuthHelper")
            $scopeAdmin = $authHelperType.GetMethod("IniciarAdminSintetico").Invoke($null, $null)

            $invCulture = [System.Globalization.CultureInfo]::InvariantCulture
            $validarMethod = $connType.GetMethod("ValidarMembresiaParaAlta")
            $insertarMethod = $connType.GetMethod("InsertarMembresia")
            $connNoSql = [Activator]::CreateInstance($connType, @("Server=127.0.0.1,1;Database=NoDebeConectarse;Integrated Security=True;Connection Timeout=1;"))

            # Caso 1: Precios 499.995 y -499.995 (> 2 decimales en ambos signos) rechazados antes de tocar SQL
            $precio499995 = [decimal]::Parse("499.995", $invCulture)
            $dtoPrecio3Dec = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Mensual Sintetico", 1, $precio499995, "Meses"))
            $resValPrecio3Dec = Test-ThrowsArgumentException { $validarMethod.Invoke($null, [object[]]@($dtoPrecio3Dec)) }
            $resInsPrecio3Dec = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoPrecio3Dec)) }
            $precioNeg3Dec = [decimal]::Parse("-499.995", $invCulture)
            $dtoPrecioNeg3Dec = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Ajuste 3 Decimales", 1, $precioNeg3Dec, "Meses"))
            $resInsPrecioNeg3Dec = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoPrecioNeg3Dec)) }
            $okPrecio499995 = $resValPrecio3Dec.Threw -and $resInsPrecio3Dec.Threw -and $resInsPrecioNeg3Dec.Threw -and
                              ($resInsPrecio3Dec.Message -match '2 decimales') -and ($resInsPrecioNeg3Dec.Message -match '2 decimales')
            Assert-Check "InsertarMembresia rejects prices 499.995 and -499.995 before SQL" $okPrecio499995 `
                $(if ($okPrecio499995) { "499.995 y -499.995 rechazados con ArgumentException antes de tocar SQL ($($resInsPrecio3Dec.Message))" } else { "Fallo validacion 3 decimales: val=$($resValPrecio3Dec.Type), pos=$($resInsPrecio3Dec.Type), neg=$($resInsPrecioNeg3Dec.Type)" })

            # Caso 2: Nombre de 101 caracteres (y variante con espacio inicial) rechazado antes de tocar SQL
            $nombre101 = "P" * 101
            $dtoNombre101 = [Activator]::CreateInstance($dtoType, @([long]0, $nombre101, 1, [decimal]::Parse("499.99", $invCulture), "Meses"))
            $resValNombre101 = Test-ThrowsArgumentException { $validarMethod.Invoke($null, [object[]]@($dtoNombre101)) }
            $resInsNombre101 = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoNombre101)) }
            $nombre101Espacio = " " + ("P" * 100)
            $dtoNombre101Espacio = [Activator]::CreateInstance($dtoType, @([long]0, $nombre101Espacio, 1, [decimal]::Parse("499.99", $invCulture), "Meses"))
            $resInsNombre101Espacio = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoNombre101Espacio)) }
            $okNombre101 = $resValNombre101.Threw -and $resInsNombre101.Threw -and $resInsNombre101Espacio.Threw -and ($resInsNombre101.Message -match '100')
            Assert-Check "InsertarMembresia rejects 101-char name before SQL" $okNombre101 `
                $(if ($okNombre101) { "Nombre de 101 caracteres (con y sin espacio inicial) rechazado antes de tocar SQL ($($resInsNombre101.Message))" } else { "Fallo validacion nombre 101: val=$($resValNombre101.Type), ins=$($resInsNombre101.Type), esp=$($resInsNombre101Espacio.Type)" })

            # Caso 3: Precios fuera de DECIMAL(10,2) en ambos signos rechazados antes de tocar SQL
            $dtoPrecioAlto = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Limite Alto", 1, [decimal]::Parse("100000000.00", $invCulture), "Meses"))
            $resInsPrecioAlto = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoPrecioAlto)) }
            $dtoPrecioBajo = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Limite Bajo", 1, [decimal]::Parse("-100000000.00", $invCulture), "Meses"))
            $resInsPrecioBajo = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoPrecioBajo)) }
            $okPrecioRango = $resInsPrecioAlto.Threw -and $resInsPrecioBajo.Threw -and ($resInsPrecioAlto.Message -match 'DECIMAL\(10,2\)') -and ($resInsPrecioBajo.Message -match 'DECIMAL\(10,2\)')
            Assert-Check "InsertarMembresia rejects out-of-range DECIMAL(10,2) prices (both signs) before SQL" $okPrecioRango `
                $(if ($okPrecioRango) { "100000000.00 y -100000000.00 rechazados con ArgumentException antes de tocar SQL" } else { "Fallo validacion rango precio: alto=$($resInsPrecioAlto.Type), bajo=$($resInsPrecioBajo.Type)" })

            # Caso 4: Nombre vacio y UnidadDuracion > 20 caracteres / vacia rechazados antes de tocar SQL
            $dtoNombreVacio = [Activator]::CreateInstance($dtoType, @([long]0, "   ", 1, [decimal]::Parse("100.00", $invCulture), "Meses"))
            $resInsNombreVacio = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoNombreVacio)) }
            $dtoUnidad21 = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Valido", 1, [decimal]::Parse("100.00", $invCulture), ("U" * 21)))
            $resInsUnidad21 = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoUnidad21)) }
            $dtoUnidadVacia = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Valido", 1, [decimal]::Parse("100.00", $invCulture), ""))
            $resInsUnidadVacia = Test-ThrowsArgumentException { $insertarMethod.Invoke($connNoSql, [object[]]@($dtoUnidadVacia)) }
            $okCamposObligatorios = $resInsNombreVacio.Threw -and $resInsUnidad21.Threw -and $resInsUnidadVacia.Threw
            Assert-Check "InsertarMembresia rejects empty name and invalid UnidadDuracion before SQL" $okCamposObligatorios `
                $(if ($okCamposObligatorios) { "Nombre vacio y UnidadDuracion vacia o >20 caracteres rechazados antes de tocar SQL" } else { "Fallo validacion campos obligatorios: nom=$($resInsNombreVacio.Type), u21=$($resInsUnidad21.Type), uv=$($resInsUnidadVacia.Type)" })

            # Caso 5: Casos limite validos (incluyendo negativos dentro de DECIMAL(10,2)) aceptados sin modificar los datos ingresados
            $validBoundaryOk = $true
            $validBoundaryError = ""
            try {
                $nombre100 = "M" * 100
                $precio49999 = [decimal]::Parse("499.99", $invCulture)
                $unidad20 = "U" * 20
                $dtoLimite100 = [Activator]::CreateInstance($dtoType, @([long]0, $nombre100, 30, $precio49999, $unidad20))
                $validarMethod.Invoke($null, [object[]]@($dtoLimite100)) | Out-Null

                $dtoMaxDecimal = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Maximo", 12, [decimal]::Parse("99999999.99", $invCulture), "Meses"))
                $validarMethod.Invoke($null, [object[]]@($dtoMaxDecimal)) | Out-Null

                $dtoMinDecimal = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Minimo", 12, [decimal]::Parse("-99999999.99", $invCulture), "Meses"))
                $validarMethod.Invoke($null, [object[]]@($dtoMinDecimal)) | Out-Null

                $dtoAjusteNeg = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Ajuste", 1, [decimal]::Parse("-0.01", $invCulture), "Meses"))
                $validarMethod.Invoke($null, [object[]]@($dtoAjusteNeg)) | Out-Null

                $dtoCero = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Cortesia", 7, [decimal]::Parse("0.00", $invCulture), "Dias"))
                $validarMethod.Invoke($null, [object[]]@($dtoCero)) | Out-Null

                $dtoCeroFinal = [Activator]::CreateInstance($dtoType, @([long]0, "Plan Exacto", 1, [decimal]::Parse("500.000", $invCulture), "Meses"))
                $validarMethod.Invoke($null, [object[]]@($dtoCeroFinal)) | Out-Null

                if ($dtoLimite100.Nombre -ne $nombre100 -or $dtoLimite100.Precio -ne $precio49999 -or $dtoLimite100.UnidadDuracion -ne $unidad20) {
                    $validBoundaryOk = $false
                    $validBoundaryError = "ValidarMembresiaParaAlta altero las propiedades del DTO"
                }
            } catch {
                $validBoundaryOk = $false
                $validBoundaryError = $_.Exception.Message
            }
            Assert-Check "ValidarMembresiaParaAlta accepts valid boundaries (both signs) without mutating input" $validBoundaryOk `
                $(if ($validBoundaryOk) { "Limites validos (100 chars, 499.99, 99999999.99, -99999999.99, -0.01, 0.00, 500.000, unidad 20 chars) aceptados sin alteracion" } else { "Fallo en limites validos: $validBoundaryError" })
            if ($null -ne $scopeAdmin) { $scopeAdmin.Dispose() }
        } else {
            Assert-Check "Roslyn compilation of Membresias seam" $false "Error compilando: $($compileOut -join '; ')"
        }
    } catch {
        Assert-Check "Roslyn seam test execution" $false $_.Exception.Message
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "[SKIP] Roslyn csc.exe no encontrado en esta maquina; omitiendo compilacion de seam C#." -ForegroundColor Yellow
}

# ---------------------------------------------------------
# Test 5: Optional live SQL Server verification via sqlcmd
# ---------------------------------------------------------
if (-not [string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    Write-Host "`n--- Test 5: Ejecucion SQL Server aislada via sqlcmd ---" -ForegroundColor Yellow
    $sqlcmd = Get-Command sqlcmd -ErrorAction SilentlyContinue
    if ($null -eq $sqlcmd) {
        Assert-Check "sqlcmd available for SQL Server verification" $false "sqlcmd no encontrado en PATH"
    } else {
        $verifySql = Join-Path $RepoRoot "scripts\verify-retiro-planes.sql"
        Push-Location $RepoRoot
        try {
            $argsList = @("-S", $SqlServerInstance, "-b", "-i", $verifySql)
            if (-not [string]::IsNullOrWhiteSpace($SqlUser)) {
                $argsList += @("-U", $SqlUser, "-P", $SqlPassword, "-C")
            } else {
                $argsList += @("-E")
            }
            $sqlOutput = & $sqlcmd.Source @argsList 2>&1
            $sqlExit = $LASTEXITCODE
            $sqlOutput | ForEach-Object { Write-Host $_ }
            Assert-Check "SQL Server live verification (verify-retiro-planes.sql)" ($sqlExit -eq 0) $(if ($sqlExit -eq 0) { "Todos los escenarios SQL Server pasaron" } else { "sqlcmd salio con codigo $sqlExit" })
        } finally {
            Pop-Location
        }
    }
}

Write-Host "`n====================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Issue #2 Validation: ALL CHECKS PASSED (0 failures)" -ForegroundColor Green
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Issue #2 Validation: $failedChecks CHECK(S) FAILED" -ForegroundColor Red
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 1
}
