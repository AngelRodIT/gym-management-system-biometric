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
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

$ErrorActionPreference = "Continue"
$failedChecks = 0

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Running Phase 3 Automated Checks & Seam Tests" -ForegroundColor Cyan
Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan

Write-Host "`n[LIMITACION DOCUMENTADA] Las pruebas automatizadas biométricas emplean" -ForegroundColor DarkCyan
Write-Host "seams de software y datos simulados en memoria (mocks). NO se prueba ni" -ForegroundColor DarkCyan
Write-Host "se afirma probar hardware físico real (sensores ópticos USB o drivers de bajo" -ForegroundColor DarkCyan
Write-Host "nivel), cuya validación completa requiere interacción física con el lector." -ForegroundColor DarkCyan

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
# Test 1: Zero Long-Lived Shared SqlConnection in Biometric Controls
# ---------------------------------------------------------
Write-Host "`n--- Test 1: Zero Long-Lived SqlConnection in Biometric Controls ---" -ForegroundColor Yellow

$ucVerifyPath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\UCVerifyFingerprint.cs"
$frmEnrollPath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\frmDBEnrollment.cs"

$ucLines = Get-Content -LiteralPath $ucVerifyPath
$hasSharedConnUc = $false
foreach ($line in $ucLines) {
    $trimmed = $line.Trim()
    if ($trimmed.StartsWith("//") -or $trimmed.StartsWith("/*") -or $trimmed.StartsWith("*")) { continue }
    if ($trimmed -match 'SqlConnection\s+conn\s*=' -or $trimmed -match 'private\s+.*SqlConnection\s+conn') {
        $hasSharedConnUc = $true
        break
    }
}
Assert-Check "Zero shared SqlConnection in UCVerifyFingerprint" (-not $hasSharedConnUc) `
    $(if (-not $hasSharedConnUc) { "No shared long-lived SqlConnection field found in UCVerifyFingerprint.cs" } else { "Shared SqlConnection conn field still detected in UCVerifyFingerprint.cs" })

$enrollLines = Get-Content -LiteralPath $frmEnrollPath
$hasSharedConnEnroll = $false
foreach ($line in $enrollLines) {
    $trimmed = $line.Trim()
    if ($trimmed.StartsWith("//") -or $trimmed.StartsWith("/*") -or $trimmed.StartsWith("*")) { continue }
    if ($trimmed -match 'SqlConnection\s+conn\s*=' -or $trimmed -match 'private\s+.*SqlConnection\s+conn') {
        $hasSharedConnEnroll = $true
        break
    }
}
Assert-Check "Zero shared SqlConnection in frmDBEnrollment" (-not $hasSharedConnEnroll) `
    $(if (-not $hasSharedConnEnroll) { "No shared long-lived SqlConnection field found in frmDBEnrollment.cs" } else { "Shared SqlConnection conn field still detected in frmDBEnrollment.cs" })

$ucUnlockFinally = $ucLines -join "`n" -match 'try\s*\{[\s\S]*?Marshal\.Copy[\s\S]*?\}\s*finally\s*\{[\s\S]*?UnlockBits'
$enrollUnlockFinally = $enrollLines -join "`n" -match 'try\s*\{[\s\S]*?Marshal\.Copy[\s\S]*?\}\s*finally\s*\{[\s\S]*?UnlockBits'
Assert-Check "UCVerifyFingerprint ensures UnlockBits in finally block" $ucUnlockFinally `
    $(if ($ucUnlockFinally) { "bmp.UnlockBits is enclosed in finally block in UCVerifyFingerprint" } else { "Missing finally block for UnlockBits in UCVerifyFingerprint" })
Assert-Check "frmDBEnrollment ensures UnlockBits in finally block" $enrollUnlockFinally `
    $(if ($enrollUnlockFinally) { "bmp.UnlockBits is enclosed in finally block in frmDBEnrollment" } else { "Missing finally block for UnlockBits in frmDBEnrollment" })

$ucMostrarImagen = ($ucLines -join "`n") -match 'public\s+void\s+MostrarImagen\s*\(\s*Bitmap\s+bmp\s*\)' -and ($ucLines -join "`n") -match 'try\s*\{\s*bmp\s*\?\s*\.Dispose\(\)\s*;\s*\}\s*catch'
$enrollMostrarImagen = ($enrollLines -join "`n") -match 'public\s+void\s+MostrarImagen\s*\(\s*Bitmap\s+bmp\s*\)' -and ($enrollLines -join "`n") -match 'try\s*\{\s*bmp\s*\?\s*\.Dispose\(\)\s*;\s*\}\s*catch'
Assert-Check "UCVerifyFingerprint implements MostrarImagen with exception-safe Dispose" $ucMostrarImagen `
    $(if ($ucMostrarImagen) { "UCVerifyFingerprint guarantees bmp.Dispose() if BeginInvoke throws or control disposed" } else { "Missing MostrarImagen with safe Dispose in UCVerifyFingerprint" })
Assert-Check "frmDBEnrollment implements MostrarImagen with exception-safe Dispose" $enrollMostrarImagen `
    $(if ($enrollMostrarImagen) { "frmDBEnrollment guarantees bmp.Dispose() if BeginInvoke throws or control disposed" } else { "Missing MostrarImagen with safe Dispose in frmDBEnrollment" })

$ucNoDoubleDispose = ($ucLines -join "`n") -match 'entregadoAMostrar' -and ($ucLines -join "`n") -match 'if\s*\(\s*!entregadoAMostrar\s*&&\s*bmp\s*!=\s*null\s*\)'
$enrollNoDoubleDispose = ($enrollLines -join "`n") -match 'entregadoAMostrar' -and ($enrollLines -join "`n") -match 'if\s*\(\s*!entregadoAMostrar\s*&&\s*bmp\s*!=\s*null\s*\)'
Assert-Check "UCVerifyFingerprint prevents double-dispose via ownership tracking" $ucNoDoubleDispose `
    $(if ($ucNoDoubleDispose) { "UCVerifyFingerprint tracks ownership transfer to prevent double-dispose" } else { "Double-dispose guard missing in UCVerifyFingerprint" })
Assert-Check "frmDBEnrollment prevents double-dispose via ownership tracking" $enrollNoDoubleDispose `
    $(if ($enrollNoDoubleDispose) { "frmDBEnrollment tracks ownership transfer to prevent double-dispose" } else { "Double-dispose guard missing in frmDBEnrollment" })

$ucPendingTracking = ($ucLines -join "`n") -match '_bitmapsPendientes' -and ($ucLines -join "`n") -match 'DrenarBitmapsPendientes' -and ($ucLines -join "`n") -match '_bitmapsPendientes\.Remove'
$enrollPendingTracking = ($enrollLines -join "`n") -match '_bitmapsPendientes' -and ($enrollLines -join "`n") -match 'DrenarBitmapsPendientes' -and ($enrollLines -join "`n") -match '_bitmapsPendientes\.Remove'
Assert-Check "UCVerifyFingerprint tracks pending queued bitmaps and drains on dispose" $ucPendingTracking `
    $(if ($ucPendingTracking) { "UCVerifyFingerprint registers queued bitmaps, removes in delegate finally and drains on dispose" } else { "Pending bitmap ownership tracking missing in UCVerifyFingerprint" })
Assert-Check "frmDBEnrollment tracks pending queued bitmaps and drains on dispose" $enrollPendingTracking `
    $(if ($enrollPendingTracking) { "frmDBEnrollment registers queued bitmaps, removes in delegate finally and drains on dispose" } else { "Pending bitmap ownership tracking missing in frmDBEnrollment" })

$ucAtomicOwnership = ($ucLines -join "`n") -match 'lock\s*\(\s*_bitmapsPendientesLock\s*\)[\s\S]*?_bitmapsPendientes\.Remove\(bmp\)[\s\S]*?pbFingerprint\.Image\s*=\s*bmp'
$enrollAtomicOwnership = ($enrollLines -join "`n") -match 'lock\s*\(\s*_bitmapsPendientesLock\s*\)[\s\S]*?_bitmapsPendientes\.Remove\(bmp\)[\s\S]*?pbFingerprint\.Image\s*=\s*bmp'
Assert-Check "UCVerifyFingerprint atomic ownership: lock encloses Remove and PictureBox assignment" $ucAtomicOwnership `
    $(if ($ucAtomicOwnership) { "UCVerifyFingerprint maintains single critical section across Remove, disposed check, and pbFingerprint assignment" } else { "Race window detected: Remove and assignment not enclosed in shared lock in UCVerifyFingerprint" })
Assert-Check "frmDBEnrollment atomic ownership: lock encloses Remove and PictureBox assignment" $enrollAtomicOwnership `
    $(if ($enrollAtomicOwnership) { "frmDBEnrollment maintains single critical section across Remove, disposed check, and pbFingerprint assignment" } else { "Race window detected: Remove and assignment not enclosed in shared lock in frmDBEnrollment" })

$ucDisposeSharedLock = ($ucLines -join "`n") -match 'protected\s+override\s+void\s+Dispose[\s\S]*?lock\s*\(\s*_bitmapsPendientesLock\s*\)'
$enrollDisposeSharedLock = ($enrollLines -join "`n") -match 'protected\s+override\s+void\s+Dispose[\s\S]*?lock\s*\(\s*_bitmapsPendientesLock\s*\)'
Assert-Check "Biometric controls synchronize Dispose with shared pending bitmap lock" ($ucDisposeSharedLock -and $enrollDisposeSharedLock) `
    $(if ($ucDisposeSharedLock -and $enrollDisposeSharedLock) { "Dispose synchronizes with _bitmapsPendientesLock across Drenar and Image cleanup in UCVerifyFingerprint and frmDBEnrollment" } else { "Dispose missing shared lock synchronization in biometric controls" })



# ---------------------------------------------------------
# Test 2: Verification 1:N Optimization & In-Memory Cache Implementation
# ---------------------------------------------------------
Write-Host "`n--- Test 2: Verification 1:N Optimization & In-Memory Cache Usage ---" -ForegroundColor Yellow

$ucContent = Get-Content -LiteralPath $ucVerifyPath -Raw

$usesBiometricCache = $ucContent -match 'BiometricCache\.Identificar'
Assert-Check "UCVerifyFingerprint uses BiometricCache.Identificar" $usesBiometricCache `
    $(if ($usesBiometricCache) { "UCVerifyFingerprint delegates 1:N matching to BiometricCache" } else { "UCVerifyFingerprint does not call BiometricCache.Identificar" })

$noSqlInUcVerify = -not ($ucContent -match 'SqlDataAdapter' -or $ucContent -match 'new\s+DataTable' -or $ucContent -match 'SELECT\s+.*FROM\s+Miembros')
Assert-Check "No direct SQL query in UCVerifyFingerprint" $noSqlInUcVerify `
    $(if ($noSqlInUcVerify) { "UCVerifyFingerprint eliminates direct SQL queries on every scan" } else { "Direct SQL query pattern still detected in UCVerifyFingerprint.cs" })

$noXmlDeserializeInUc = -not ($ucContent -match 'Fmd\.DeserializeXml')
Assert-Check "No Fmd.DeserializeXml in UCVerifyFingerprint" $noXmlDeserializeInUc `
    $(if ($noXmlDeserializeInUc) { "UCVerifyFingerprint does not deserialize XML on every scan" } else { "Fmd.DeserializeXml still detected in UCVerifyFingerprint.cs" })

$biometricCachePath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\BiometricCache.cs"
$cacheExists = Test-Path -LiteralPath $biometricCachePath
Assert-Check "BiometricCache.cs exists" $cacheExists `
    $(if ($cacheExists) { "BiometricCache.cs is present in BiometricApp" } else { "BiometricCache.cs not found" })

if ($cacheExists) {
    $cacheContent = Get-Content -LiteralPath $biometricCachePath -Raw
    # Toda conexión nace en un using, directamente o con CrearConexionRapida, que solo devuelve una nueva. Se cuentan todas: una sola
    # fuera de un using, o guardada en un campo, propiedad o variable suelta, hace fallar la comprobación.
    $newConn = [regex]::Matches($cacheContent, 'new\s+SqlConnection\s*\(').Count
    $newConnInUsing = [regex]::Matches($cacheContent, 'using\s*\(\s*SqlConnection\s+\w+\s*=\s*new\s+SqlConnection\s*\(').Count
    $factoryDecl = [regex]::Matches($cacheContent, 'private\s+static\s+SqlConnection\s+CrearConexionRapida\s*\([^)]*\)\s*\{\s*return\s+new\s+SqlConnection\s*\([^;]*;\s*\}').Count
    $factoryMentions = [regex]::Matches($cacheContent, '\bCrearConexionRapida\b').Count
    $factoryInUsing = [regex]::Matches($cacheContent, 'using\s*\(\s*SqlConnection\s+\w+\s*=\s*CrearConexionRapida\s*\(').Count
    $storedConn = [regex]::IsMatch($cacheContent, '(?m)^\s*(?:(?:public|private|protected|internal|static|readonly|volatile)\s+)*SqlConnection\s+\w+\s*(?:=|;|\{)')
    $usesLocalConn = ($newConnInUsing + $factoryInUsing) -ge 1 -and
        $newConn -eq ($newConnInUsing + $factoryDecl) -and
        $factoryMentions -eq ($factoryInUsing + $factoryDecl) -and
        -not $storedConn
    Assert-Check "BiometricCache uses local scoped SqlConnection" $usesLocalConn `
        $(if ($usesLocalConn) { "BiometricCache uses local SqlConnection wrapped in using block" } else { "BiometricCache does not use local scoped SqlConnection" })
}


# ---------------------------------------------------------
# Test 3: Resource Lifecycle & Cleanup
# ---------------------------------------------------------
Write-Host "`n--- Test 3: Resource Lifecycle & Cleanup ---" -ForegroundColor Yellow

$sistemaAccesoPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.xaml.cs"
$accesoContent = Get-Content -LiteralPath $sistemaAccesoPath -Raw

$unsubscribesHuellaVerificada = $accesoContent -match 'verificador\.HuellaVerificada\s*-=\s*Verificador_HuellaVerificada'
Assert-Check "SistemaAcceso unsubscribes HuellaVerificada event" $unsubscribesHuellaVerificada `
    $(if ($unsubscribesHuellaVerificada) { "SistemaAcceso explicitly unsubscribes from HuellaVerificada" } else { "Missing HuellaVerificada unsubscription in SistemaAcceso" })

$disposesVerificador = $accesoContent -match 'verificador\.Dispose\(\)'
Assert-Check "SistemaAcceso disposes verificador" $disposesVerificador `
    $(if ($disposesVerificador) { "SistemaAcceso disposes verificador on close and re-init" } else { "Missing verificador.Dispose() in SistemaAcceso" })

$clearsWinFormsChild = $accesoContent -match 'winFormsHost\.Child\s*=\s*null'
Assert-Check "SistemaAcceso detaches winFormsHost.Child" $clearsWinFormsChild `
    $(if ($clearsWinFormsChild) { "SistemaAcceso sets winFormsHost.Child = null during cleanup" } else { "Missing winFormsHost.Child = null in SistemaAcceso" })

$managerPath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\FingerprintManager.cs"
$managerContent = Get-Content -LiteralPath $managerPath -Raw

$clearsEventsOnDispose = $managerContent -match 'HuellaParaVerificar\s*=\s*null' -and $managerContent -match 'ErrorLector\s*=\s*null'
Assert-Check "FingerprintManager clears event handlers on Dispose" $clearsEventsOnDispose `
    $(if ($clearsEventsOnDispose) { "FingerprintManager clears all event subscriptions on Dispose to prevent leaks" } else { "Missing event handler cleanup in FingerprintManager.Dispose" })

# Los tres cierres (Dispose, falla y cambio de turno) pasan por CerrarLector, que libera el Reader; los dos últimos, en segundo plano.
$disposesReader = $managerContent -match 'void\s+CerrarLector\(Reader\s+reader\)\s*[\s\S]{0,250}?else\s+reader\.Dispose\(\);' -and
    $managerContent -match 'public\s+void\s+Dispose\(\)[\s\S]{0,1400}?CerrarLector\(reader\);' -and
    $managerContent -match 'void\s+CerrarEnSegundoPlano\(Reader\s+reader\)\s*\{\s*_cierre\s*=\s*Task\.Run\([\s\S]{0,900}?CerrarLector\(reader\);' -and
    $managerContent -match 'void\s+CerrarPorFalla\([^)]*\)[\s\S]{0,900}?CerrarEnSegundoPlano\(_reader\);' -and
    $managerContent -match 'void\s+CambiarLectorDeTurno\(\)[\s\S]{0,1600}?CerrarEnSegundoPlano\(_reader\);'
Assert-Check "FingerprintManager disposes _reader" $disposesReader `
    $(if ($disposesReader) { "FingerprintManager disposes Reader hardware resource" } else { "Missing _reader.Dispose() in FingerprintManager" })


# ---------------------------------------------------------
# Test 4: Hardware Disconnection Tolerance & Callback Protection
# ---------------------------------------------------------
Write-Host "`n--- Test 4: Hardware Disconnection Tolerance & Callback Protection ---" -ForegroundColor Yellow

$handlesDeviceFailure = $managerContent -match 'DP_DEVICE_FAILURE' -and $managerContent -match 'DP_INVALID_DEVICE'
Assert-Check "FingerprintManager handles DP_DEVICE_FAILURE & DP_INVALID_DEVICE" $handlesDeviceFailure `
    $(if ($handlesDeviceFailure) { "FingerprintManager explicitly guards against hardware failure/disconnect codes" } else { "Missing hardware failure/disconnect handling in FingerprintManager" })

# Antes del try solo se admiten declaraciones con valores constantes (no pueden lanzar); el catch debe publicar el fallo.
$onCapturedTryCatch = $managerContent -match 'private\s+void\s+OnCaptured\s*\([^)]*\)\s*\{\s*(?:(?:int|long|Modo)\s+\w+\s*=\s*(?:0|Modo\.Ninguno);\s*)*try\s*\{[\s\S]*?\n            \}\s*catch\s*\(Exception\s+ex\)\s*\{\s*NotificarFallo\('
Assert-Check "OnCaptured is protected with try-catch" $onCapturedTryCatch `
    $(if ($onCapturedTryCatch) { "OnCaptured callback is fully protected against unhandled exceptions" } else { "OnCaptured lacks enclosing try-catch block" })

$guardsCapabilities = $managerContent -match '\breader\.Capabilities\.Resolutions' -and $managerContent -match '\breader\.Capabilities\s*=='
Assert-Check "FingerprintManager guards reader Capabilities" $guardsCapabilities `
    $(if ($guardsCapabilities) { "Capabilities and Resolutions are validated before CaptureAsync" } else { "Capabilities null-guard missing in FingerprintManager" })

# Check Item 4: ProcesarVerificacion has IniciarCaptura in finally and reports ErrorLector safely
$hasFinallyInProcesar = $managerContent -match 'ProcesarVerificacion[\s\S]*?finally\s*\{[\s\S]*?IniciarCaptura\s*\(\)\s*;'
$reportsErrorInProcesar = ($managerContent -match 'NotificarErrorLector') -or ($managerContent -match 'ErrorLector\s*\?\.Invoke')
$isolatesMulticastDefensive = ($managerContent -match 'NotificarHuellaParaVerificar') -and ($managerContent -match 'NotificarErrorLector') -and ($managerContent -match 'GetInvocationList')

Assert-Check "ProcesarVerificacion runs IniciarCaptura in finally block" $hasFinallyInProcesar `
    $(if ($hasFinallyInProcesar) { "FingerprintManager.ProcesarVerificacion executes IniciarCaptura() in finally block" } else { "IniciarCaptura() is not enclosed in a finally block in ProcesarVerificacion" })

Assert-Check "ProcesarVerificacion notifies ErrorLector on subscriber exception" $reportsErrorInProcesar `
    $(if ($reportsErrorInProcesar) { "FingerprintManager catches subscriber exceptions and notifies ErrorLector" } else { "ProcesarVerificacion does not notify ErrorLector on exception" })

Assert-Check "FingerprintManager isolates multicast subscribers defensively" $isolatesMulticastDefensive `
    $(if ($isolatesMulticastDefensive) { "FingerprintManager isolates subscribers using GetInvocationList with individual try/catch" } else { "Multicast delegation is not defensively isolated" })


# ---------------------------------------------------------
# Test 5: Clean Architecture Decoupling & UI/Adapter Invalidation
# ---------------------------------------------------------
Write-Host "`n--- Test 5: Clean Architecture Decoupling & Invalidation Integration ---" -ForegroundColor Yellow

$coreCsprojPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Gym_System.Core.csproj"
$coreCsprojContent = Get-Content -LiteralPath $coreCsprojPath -Raw
$coreHasBioRef = $coreCsprojContent -match 'ProjectReference.*BiometricApp'
Assert-Check "Gym_System.Core.csproj has zero BiometricApp ProjectReference" (-not $coreHasBioRef) `
    $(if (-not $coreHasBioRef) { "Gym_System.Core does not reference BiometricApp (clean architecture maintained)" } else { "Gym_System.Core still contains a ProjectReference to BiometricApp" })

$miembrosConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"
$miembrosConexionContent = Get-Content -LiteralPath $miembrosConexionPath -Raw

$coreCallsBiometric = $miembrosConexionContent -match 'BiometricApp|BiometricCache'
Assert-Check "Gym_System.Core has zero BiometricApp/BiometricCache references" (-not $coreCallsBiometric) `
    $(if (-not $coreCallsBiometric) { "Zero BiometricApp/BiometricCache references found in Miembros_Conexion.cs" } else { "Miembros_Conexion.cs still contains direct calls/references to BiometricApp/BiometricCache" })

$notifierPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\NotificadorCambioMiembro.cs"
$hasNotifier = Test-Path -LiteralPath $notifierPath
Assert-Check "NotificadorCambioMiembro neutral seam exists in Gym_System.Core" $hasNotifier `
    $(if ($hasNotifier) { "Found neutral contract NotificadorCambioMiembro in Core" } else { "NotificadorCambioMiembro missing in Core" })

$coreCallsNotifier = $miembrosConexionContent -match 'NotificadorCambioMiembro\.Notificar\(\)'
Assert-Check "Miembros_Conexion notifies member changes via neutral seam" $coreCallsNotifier `
    $(if ($coreCallsNotifier) { "Miembros_Conexion dispatches member changes via NotificadorCambioMiembro without inverse dependency" } else { "Miembros_Conexion does not call NotificadorCambioMiembro.Notificar()" })

$formAgregarPath = Join-Path $RepoRoot "Sistema_Gimnasio\FormAgregar.cs"
$formAgregarContent = Get-Content -LiteralPath $formAgregarPath -Raw
$invalAgregar = $formAgregarContent -match 'BiometricCache\.Invalidar\(\)'
Assert-Check "FormAgregar invalidates cache on member insert" $invalAgregar `
    $(if ($invalAgregar) { "FormAgregar calls BiometricCache.Invalidar() upon saving member" } else { "Missing cache invalidation in FormAgregar" })

$formEditarPath = Join-Path $RepoRoot "Sistema_Gimnasio\FormEditar.cs"
$formEditarContent = Get-Content -LiteralPath $formEditarPath -Raw
$invalEditar = $formEditarContent -match 'BiometricCache\.Invalidar\(\)'
Assert-Check "FormEditar invalidates cache on member update" $invalEditar `
    $(if ($invalEditar) { "FormEditar calls BiometricCache.Invalidar() upon updating member" } else { "Missing cache invalidation in FormEditar" })

$miembrosViewPath = Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml.cs"
$miembrosViewContent = Get-Content -LiteralPath $miembrosViewPath -Raw
$invalEliminar = $miembrosViewContent -match 'BiometricCache\.Invalidar\(\)'
Assert-Check "MiembrosView invalidates cache on member deletion" $invalEliminar `
    $(if ($invalEliminar) { "MiembrosView calls BiometricCache.Invalidar() upon deleting member" } else { "Missing cache invalidation in MiembrosView" })

$invalEstadosMasivo = ($miembrosViewContent -match 'ActualizarEstados_Automatico[\s\S]*?BiometricCache\.Invalidar') -and ($miembrosViewContent -match 'ActualizarEstados_Click[\s\S]*?BiometricCache\.Invalidar')
Assert-Check "MiembrosView invalidates cache on mass state updates" $invalEstadosMasivo `
    $(if ($invalEstadosMasivo) { "MiembrosView calls BiometricCache.Invalidar() in ActualizarEstados_Click and ActualizarEstados_Automatico" } else { "Missing cache invalidation in mass state update methods of MiembrosView" })

$pagoButPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs"
$pagoButContent = Get-Content -LiteralPath $pagoButPath -Raw
$invalPago = $pagoButContent -match 'BiometricCache\.Invalidar\(\)'
Assert-Check "PagoButWindow invalidates cache on payment register" $invalPago `
    $(if ($invalPago) { "PagoButWindow calls BiometricCache.Invalidar() upon registering payment" } else { "Missing cache invalidation in PagoButWindow" })

$appXamlCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\App.xaml.cs"
$appContent = Get-Content -LiteralPath $appXamlCsPath -Raw
$wiresNotifier = $appContent -match 'NotificadorCambioMiembro\.OnMiembroModificado\s*='
Assert-Check "App.xaml.cs wires neutral notifier to BiometricCache.Invalidar" $wiresNotifier `
    $(if ($wiresNotifier) { "App.xaml.cs registers BiometricCache.Invalidar to NotificadorCambioMiembro seam on startup" } else { "Missing wire-up of NotificadorCambioMiembro in App.xaml.cs" })


# ---------------------------------------------------------
# Test 6: In-Memory Cache Versioning & Backoff State Checks
# ---------------------------------------------------------
Write-Host "`n--- Test 6: BiometricCache Versioning & Backoff Static Analysis ---" -ForegroundColor Yellow

if ($cacheExists) {
    $hasVersioning = $cacheContent -match '_version\+\+' -and $cacheContent -match 'versionCapturada' -and $cacheContent -match 'Interlocked\.Read\(ref\s+_version\)'
    Assert-Check "BiometricCache implements versioned invalidation" $hasVersioning `
        $(if ($hasVersioning) { "BiometricCache tracks _version, captures version before reload and verifies match" } else { "Versioned invalidation pattern missing in BiometricCache" })

    $discardsStaleOnMismatch = $cacheContent -match '_version\s*==\s*versionCapturada' -and $cacheContent -match '_necesitaRecarga\s*=\s*true'
    Assert-Check "BiometricCache discards stale publish on version mismatch" $discardsStaleOnMismatch `
        $(if ($discardsStaleOnMismatch) { "Publishes only if version matches; leaves cache dirty and reloads on concurrent invalidation" } else { "BiometricCache does not conditionally discard stale load on version mismatch" })

    $serializesReload = $cacheContent -match 'lock\s*\(\s*_reloadLock\s*\)'
    Assert-Check "BiometricCache serializes concurrent reloads" $serializesReload `
        $(if ($serializesReload) { "BiometricCache serializes concurrent reload attempts using _reloadLock" } else { "BiometricCache lacks concurrent reload serialization lock" })

    $hasBackoffCooldown = $cacheContent -match 'EnCooldown' -and $cacheContent -match 'CooldownFalloSegundos' -and $cacheContent -match 'RegistrarFalloCarga'
    Assert-Check "BiometricCache implements error state and backoff cooldown" $hasBackoffCooldown `
        $(if ($hasBackoffCooldown) { "BiometricCache implements EnCooldown and backoff to prevent SQL query loop per scan" } else { "Error state / backoff cooldown missing in BiometricCache" })

    $hasExplicitEstaCargada = $cacheContent -match 'EstaCargada' -and $cacheContent -match '_estaCargada'
    Assert-Check "BiometricCache has explicit EstaCargada state" $hasExplicitEstaCargada `
        $(if ($hasExplicitEstaCargada) { "BiometricCache defines _estaCargada and EstaCargada property to distinguish loaded from empty snapshot" } else { "Missing EstaCargada state in BiometricCache" })

    $recordBlock = [regex]::Match($cacheContent, 'class\s+BiometricRecord[\s\S]*?\{([\s\S]*?)\n\s*public\s+BiometricRecord\(').Groups[1].Value
    $recordImmutableStatic = ($recordBlock -match 'IdMiembro\s*\{\s*get;\s*\}') -and (-not ($recordBlock -match 'set;'))
    Assert-Check "BiometricRecord has get-only properties (immutable)" $recordImmutableStatic `
        $(if ($recordImmutableStatic) { "BiometricRecord properties are get-only without public setters" } else { "BiometricRecord has mutable setters" })

    $templateFmdDeepIsolation = $cacheContent -match 'internal\s+Fmd\s+TemplateFmd\s*\{\s*get;\s*\}' -and $cacheContent -match 'public\s+static\s+IReadOnlyList<BiometricRecordMetadata>\s+SnapshotActual'
    Assert-Check "BiometricRecord.TemplateFmd is internal and SnapshotActual returns metadata DTO" $templateFmdDeepIsolation `
        $(if ($templateFmdDeepIsolation) { "TemplateFmd is internal and SnapshotActual returns BiometricRecordMetadata DTO without mutable Fmd" } else { "BiometricRecord exposes mutable Fmd in public snapshot" })
}


# ---------------------------------------------------------
# Test 7: Roslyn Dynamic Compilation & Seam Unit Tests (No DLL Fallback / Stale)
# ---------------------------------------------------------
Write-Host "`n--- Test 7: BiometricCache & Manager Seam Unit Tests (Fresh In-Memory Assembly) ---" -ForegroundColor Yellow

$cscExe = $null
if (-not [string]::IsNullOrWhiteSpace($env:ROSLYN_CSC_PATH) -and (Test-Path -LiteralPath $env:ROSLYN_CSC_PATH)) {
    $cscExe = $env:ROSLYN_CSC_PATH
}
if (-not $cscExe) {
    $vswhereExe = Join-Path "${env:ProgramFiles(x86)}" "Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vswhereExe) {
        $vswhereMatches = & $vswhereExe -latest -products * -requires Microsoft.Component.MSBuild -find "MSBuild\Current\Bin\Roslyn\csc.exe" 2>$null
        $cscExe = $vswhereMatches | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
        if (-not $cscExe) {
            $vswhereMatches = & $vswhereExe -latest -products * -requires Microsoft.Component.MSBuild -find "MSBuild\**\Bin\Roslyn\csc.exe" 2>$null
            $cscExe = $vswhereMatches | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
        }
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

if (-not $cscExe) {
    Assert-Check "Roslyn csc.exe compiler availability" $false "Roslyn csc.exe not found in standard VS paths. Stale DLL fallback disabled."
} else {
    $tempDll = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "BiometricTest_$([System.Guid]::NewGuid().ToString('N')).dll")
    $dpurunetDllPath = Join-Path $RepoRoot "libs\DPUruNet.dll"
    $sourceFiles = @(
        (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\BiometricCache.cs"),
        (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\FingerprintManager.cs"),
        (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\VigilanteLector.cs"),
        (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\UCVerifyFingerprint.cs"),
        (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\UCVerifyFingerprint.Designer.cs"),
        (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\frmDBEnrollment.cs"),
        (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\frmDBEnrollment.Designer.cs")
    )

    # Huellas entre puestos, huella repetida e intento de captura (#81): se compila junto a los controles para usar sus seams.
    $huellasHarnessCode = @'
using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using BiometricApp;
using DPUruNet;

namespace BiometricApp.Tests
{
    public static class HuellasPuestosTest
    {
        /// <summary>Devuelve nombre de la prueba -> null si pasó, o el motivo del fallo.</summary>
        public static List<KeyValuePair<string, string>> Ejecutar()
        {
            List<KeyValuePair<string, string>> resultados = new List<KeyValuePair<string, string>>();
            try
            {
                Probar(resultados, "un reemplazo hecho en otro puesto deja de admitir el dedo retirado sin invalidar la caché local", () =>
                {
                    long version = 7;
                    BiometricRecord[] registros = { Registro(1, 10) };
                    Preparar(() => version, () => registros);
                    Exigir(Id(10) == 1, "no identificó el dedo vigente");
                    long consultas = BiometricCache.TotalConsultasBd;
                    Exigir(Id(10) == 1 && BiometricCache.TotalConsultasBd == consultas, "sin cambios recargó las plantillas");

                    // Otro puesto reemplaza la huella: aquí solo cambia lo que responde la base.
                    registros = new[] { Registro(1, 20) };
                    version = 8;
                    Exigir(Id(10) == null, "siguió admitiendo el dedo retirado");
                    Exigir(Id(20) == 1, "no reconoció el dedo nuevo");
                });

                Probar(resultados, "si no se puede consultar la versión, no identifica con huellas que pueden estar retiradas", () =>
                {
                    bool caida = false;
                    Preparar(() => { if (caida) throw new InvalidOperationException("SQL caído"); return 1; }, () => new[] { Registro(1, 10) });
                    Exigir(Id(10) == 1, "no identificó");
                    caida = true;
                    BiometricMatchResult r = BiometricCache.Identificar(Dedo(10));
                    Exigir(!r.Exitoso && r.DatosNoDisponibles, "admitió sin poder comprobar la vigencia");
                });

                Probar(resultados, "una base sin versión (sin migración 011) recarga en cada lectura en vez de confiar en la caché", () =>
                {
                    BiometricRecord[] registros = { Registro(1, 10) };
                    Preparar(() => null, () => registros);
                    Exigir(Id(10) == 1, "no identificó");
                    registros = new BiometricRecord[0];
                    Exigir(Id(10) == null, "siguió admitiendo una huella eliminada");
                });

                Probar(resultados, "una huella nueva que ya es de otro socio se detecta con el comparador del lector; la propia no cuenta", () =>
                {
                    long version = 3;
                    BiometricRecord[] registros = { Registro(1, 10), Registro(2, 20) };
                    Preparar(() => version, () => registros);
                    Exigir(BiometricCache.ComprobarHuellaNueva(Dedo(10), 2).Duplicada, "no detectó que el dedo es del socio 1");
                    Exigir(BiometricCache.ComprobarHuellaNueva(Dedo(10), null).Duplicada, "no lo detectó en un alta");
                    Exigir(!BiometricCache.ComprobarHuellaNueva(Dedo(20), 2).Duplicada, "rechazó volver a registrar el propio dedo");
                    ComprobacionHuella libre = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(!libre.Duplicada && !libre.DatosNoDisponibles && libre.VersionHuellas == 3, "un dedo libre no quedó comprobado con la versión 3");

                    // Otro puesto registra ese dedo a un tercero: la siguiente comprobación ya lo ve.
                    registros = new[] { Registro(1, 10), Registro(2, 20), Registro(3, 30) };
                    version = 4;
                    Exigir(BiometricCache.ComprobarHuellaNueva(Dedo(30), 2).Duplicada, "comparó contra huellas anteriores");
                });

                Probar(resultados, "una lectura que espera a la precarga en curso no usa las huellas que otro puesto cambió después de leerlas", () =>
                {
                    long version = 1;
                    BiometricRecord[] registros = { Registro(1, 10) };
                    using (ManualResetEventSlim leidas = new ManualResetEventSlim())
                    using (ManualResetEventSlim publicar = new ManualResetEventSlim())
                    {
                        bool precarga = true;
                        Preparar(() => version, () =>
                        {
                            BiometricRecord[] datos = registros;
                            if (precarga) { precarga = false; leidas.Set(); publicar.Wait(10000); }
                            return datos;
                        });
                        Task carga = Task.Run(() => BiometricCache.CargarPlantillas());
                        Exigir(leidas.Wait(10000), "la precarga no empezó");
                        // La precarga ya leyó de la base y aún no publicó; otro puesto reemplaza la huella y alguien pone el dedo retirado.
                        registros = new[] { Registro(1, 20) };
                        version = 2;
                        long? identificado = -1;
                        Thread lectura = new Thread(() => identificado = Id(10));
                        lectura.Start();
                        Exigir(SpinWait.SpinUntil(() => lectura.ThreadState == ThreadState.WaitSleepJoin, 10000), "la lectura no esperó a la precarga");
                        publicar.Set();
                        Exigir(carga.Wait(10000) && lectura.Join(10000), "no terminaron");
                        Exigir(identificado == null, "admitió el dedo retirado con el resultado de la precarga");
                    }
                    Exigir(Id(20) == 1, "no reconoció el dedo nuevo");
                });

                Probar(resultados, "si una huella registrada no se puede leer o comparar, la nueva no se da por comprobada y se indica qué registro arreglar", () =>
                {
                    BiometricRecord ilegible = new BiometricRecord(7, "Socio 7", "Plan", DateTime.Today, null);
                    BiometricRecord[] registros = { Registro(1, 10), ilegible };
                    Preparar(() => 1, () => registros);
                    ComprobacionHuella r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.DatosNoDisponibles && !r.Duplicada && r.MensajeError.Contains("#7"), "dio por buena una huella sin comparar con la ilegible");
                    Exigir(BiometricCache.ComprobarHuellaNueva(Dedo(10), 2).Duplicada, "la ilegible ocultó un duplicado real");
                    ComprobacionHuella propia = BiometricCache.ComprobarHuellaNueva(Dedo(30), 7);
                    Exigir(!propia.DatosNoDisponibles && propia.VersionHuellas == 1, "no dejó reemplazar la huella ilegible desde su propio socio");

                    registros = new[] { Registro(1, 10), Registro(8, 80) };
                    Preparar(() => 1, () => registros);
                    BiometricCache.SeamComparador = (a, b) => new CompareResult(b.Bytes[0] == 80 ? Constants.ResultCode.DP_FAILURE : Constants.ResultCode.DP_SUCCESS, int.MaxValue);
                    r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.DatosNoDisponibles && r.MensajeError.Contains("#8") && !r.MensajeError.Contains("#1"), "ignoró un fallo del comparador");
                    BiometricCache.SeamComparador = (a, b) => new CompareResult(Constants.ResultCode.DP_FAILURE, 0);
                    r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.DatosNoDisponibles && !r.Duplicada && r.MensajeError.Contains("Repite la captura"), "trató el fallo de todas las comparaciones como resultado válido");
                });

                Probar(resultados, "si lo dañado son las huellas guardadas, el aviso señala esos registros y no manda repetir la captura (#85)", () =>
                {
                    Func<long, BiometricRecord> ilegible = id => new BiometricRecord(id, "Socio " + id, "Plan", DateTime.Today, null);
                    BiometricRecord[] registros = { ilegible(7), ilegible(8) };
                    Preparar(() => 1, () => registros);
                    ComprobacionHuella r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.DatosNoDisponibles && r.MensajeError.Contains("#7") && r.MensajeError.Contains("#8") && !r.MensajeError.Contains("Repite la captura"), "todas ilegibles: " + r.MensajeError);
                    // Reemplazar la del 7 se detiene en la del 8 y viceversa: mandar a la ficha no llevaría a ninguna parte.
                    Exigir(r.MensajeError.Contains("administración") && !r.MensajeError.Contains("ficha"), "varias ilegibles: " + r.MensajeError);
                    ComprobacionHuella reemplazo = BiometricCache.ComprobarHuellaNueva(Dedo(30), 7);
                    Exigir(reemplazo.DatosNoDisponibles && reemplazo.MensajeError.Contains("#8") && !reemplazo.MensajeError.Contains("#7"), "reemplazar una de dos ilegibles: " + reemplazo.MensajeError);

                    registros = new[] { Registro(1, 10), ilegible(7) };
                    Preparar(() => 1, () => registros);
                    r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.MensajeError.Contains("#7") && !r.MensajeError.Contains("#1") && r.MensajeError.Contains("ficha") && !r.MensajeError.Contains("Repite la captura"), "una ilegible: " + r.MensajeError);

                    // Una ilegible y una legible que falla al comparar: solo la primera está dañada.
                    registros = new[] { Registro(1, 10), Registro(8, 80), ilegible(7) };
                    Preparar(() => 1, () => registros);
                    Func<Fmd, Fmd, CompareResult> fallaCon8 = (a, b) => new CompareResult(b.Bytes[0] == 80 ? Constants.ResultCode.DP_FAILURE : Constants.ResultCode.DP_SUCCESS, int.MaxValue);
                    BiometricCache.SeamComparador = fallaCon8;
                    r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.MensajeError.Contains("#7") && !r.MensajeError.Contains("#8") && r.MensajeError.Contains("ficha"), "ilegible y fallo de comparación: " + r.MensajeError);

                    // Sin ilegibles, el fallo de comparación no señala un registro dañado ni manda reemplazarlo.
                    registros = new[] { Registro(1, 10), Registro(8, 80) };
                    Preparar(() => 1, () => registros);
                    BiometricCache.SeamComparador = fallaCon8;
                    r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.DatosNoDisponibles && r.MensajeError.Contains("#8") && !r.MensajeError.Contains("ficha"), "fallo de comparación: " + r.MensajeError);

                    // Si además falla con todas las legibles, sí es la recién capturada.
                    registros = new[] { Registro(1, 10), Registro(2, 20), ilegible(7) };
                    Preparar(() => 1, () => registros);
                    BiometricCache.SeamComparador = (a, b) => new CompareResult(Constants.ResultCode.DP_FAILURE, 0);
                    r = BiometricCache.ComprobarHuellaNueva(Dedo(30), null);
                    Exigir(r.MensajeError.Contains("Repite la captura"), "captura defectuosa: " + r.MensajeError);
                });

                Probar(resultados, "si no se pueden consultar las huellas vigentes, la comprobación no da la nueva por buena", () =>
                {
                    Preparar(() => 1, () => { throw new InvalidOperationException("SQL caído"); });
                    ComprobacionHuella r = BiometricCache.ComprobarHuellaNueva(Dedo(30), 2);
                    Exigir(r.DatosNoDisponibles && !r.VersionHuellas.HasValue, "dio la huella por comprobada");
                });

                Probar(resultados, "repetir la captura mientras se procesa la cuarta lectura descarta la plantilla anterior", () => RepetirDurante(m => m.IniciarEnrolamiento(), FingerprintManager.Modo.Enrolamiento));
                Probar(resultados, "detener la captura mientras se procesa la cuarta lectura no publica la plantilla", () => RepetirDurante(m => m.Detener(), FingerprintManager.Modo.Ninguno));

                Probar(resultados, "callback del SDK: una huella ya tomada para el intento anterior no cuenta tras repetir", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    sdk.Lector.IniciarEnrolamiento();
                    for (int i = 0; i < 3; i++) sdk.Tocar();
                    Exigir(sdk.Progreso == 3 && sdk.Pendientes == 1, "preparación: progreso " + sdk.Progreso + ", pendientes " + sdk.Pendientes);
                    // El dedo se puso justo antes de «Repetir»: el SDK entrega esa muestra, no la cancelación.
                    Action<CaptureResult> anterior = sdk.Retener();
                    sdk.Lector.IniciarEnrolamiento();
                    anterior(SdkSimulado.Toque());
                    sdk.EsperarLector();
                    Exigir(sdk.Cancelaciones == 1, "repetir no canceló la muestra pendiente");
                    Exigir(sdk.Progreso == 3 && sdk.Publicadas.Count == 0, "la muestra anterior contó en el intento nuevo");
                    sdk.CompletarIntento();
                });

                Probar(resultados, "callback del SDK: al avisar de la cancelación se pide otra muestra y el primer toque ya cuenta", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.Tocar();
                    Action<CaptureResult> anterior = sdk.Retener();
                    sdk.Lector.IniciarEnrolamiento();
                    anterior(SdkSimulado.Cancelada());
                    sdk.EsperarLector();
                    sdk.CompletarIntento();
                });

                Probar(resultados, "callback del SDK: repetir mientras se extraen las características descarta esa muestra", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    using (ManualResetEventSlim extrayendo = new ManualResetEventSlim())
                    using (ManualResetEventSlim continuar = new ManualResetEventSlim())
                    {
                        Func<Fid, Fmd> normal = sdk.Lector.SeamExtraerCaracteristicas;
                        sdk.Lector.SeamExtraerCaracteristicas = f => { extrayendo.Set(); continuar.Wait(10000); return normal(f); };
                        sdk.Lector.IniciarEnrolamiento();
                        Task callback = Task.Run(() => sdk.Tocar());
                        Exigir(extrayendo.Wait(10000), "el callback no llegó a extraer");
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.Lector.SeamExtraerCaracteristicas = normal;
                        continuar.Set();
                        Exigir(callback.Wait(10000), "el callback no terminó");
                    }
                    Exigir(sdk.Progreso == 0, "contó la muestra que se estaba procesando");
                    sdk.EsperarLector();
                    sdk.CompletarIntento();
                });

                Probar(resultados, "callback del SDK: una huella pendiente al detener no cuenta al volver a empezar", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    sdk.Lector.IniciarEnrolamiento();
                    Action<CaptureResult> anterior = sdk.Retener();
                    sdk.Lector.Detener();
                    sdk.Lector.IniciarEnrolamiento();
                    anterior(SdkSimulado.Toque());
                    sdk.EsperarLector();
                    Exigir(sdk.Progreso == 0, "contó la muestra pedida antes de detener");
                    sdk.CompletarIntento();
                });

                Probar(resultados, "callback del SDK en el lector de acceso: toda captura descartada avisa para invalidar la decisión pendiente", () =>
                {
                    CaptureResult incompleta = new CaptureResult(Constants.ResultCode.DP_FAILURE, Constants.CaptureQuality.DP_QUALITY_READER_FAILED, 0, null);
                    ExigirAviso("sin resultado", sdk => sdk.Responder(null));
                    ExigirAviso("incompleta", sdk => sdk.Responder(incompleta));
                    ExigirAviso("sin características", sdk => { sdk.Lector.SeamExtraerCaracteristicas = f => null; sdk.Tocar(); });
                    // Muestras de una petición anterior: la vista de acceso se detuvo y volvió a verificar (p. ej. al cerrar un alta).
                    Action<SdkSimulado> reanudar = sdk => { sdk.Lector.Detener(); sdk.Lector.IniciarVerificacion(); };
                    ExigirAviso("anterior con huella", sdk => { Action<CaptureResult> anterior = sdk.Retener(); reanudar(sdk); anterior(SdkSimulado.Toque()); });
                    ExigirAviso("anterior sin respuesta", reanudar);
                    ExigirAviso("detenida y reanudada al extraer", sdk => { sdk.Lector.SeamExtraerCaracteristicas = f => { reanudar(sdk); return Dedo(10); }; sdk.Tocar(); });
                    // Imagen recibida en el acceso; el alta se abre mientras se extraen las características y el SDK no saca ninguna (#85).
                    ExigirAviso("sin características con el alta ya abierta", sdk => { sdk.Lector.SeamExtraerCaracteristicas = f => { sdk.Lector.IniciarEnrolamiento(); return null; }; sdk.Tocar(); Exigir(sdk.Progreso == 0, "contó para el alta"); });
                    // Abrir el alta no convierte en cancelación una lectura a medias: ante la duda, se invalida (#85).
                    ExigirAviso("incompleta con el alta ya abierta", sdk => { Action<CaptureResult> anterior = sdk.Retener(); sdk.Lector.IniciarEnrolamiento(); anterior(incompleta); Exigir(sdk.Progreso == 0, "contó para el alta"); });
                    ExigirAviso("sin resultado con el alta ya abierta", sdk => { Action<CaptureResult> anterior = sdk.Retener(); sdk.Lector.IniciarEnrolamiento(); anterior(null); });
                    ExigirAviso("incompleta con el alta ya cerrada", sdk => { Action<CaptureResult> anterior = sdk.Retener(); sdk.Lector.IniciarEnrolamiento(); sdk.Lector.Detener(); anterior(incompleta); sdk.Lector.IniciarVerificacion(); });
                    // Una excepción al procesar un dedo ya puesto cuenta como error del lector, también con el turno de esa muestra.
                    ExigirAviso("excepción al extraer con el alta ya abierta", sdk => { sdk.Lector.SeamExtraerCaracteristicas = f => { sdk.Lector.Reservar(sdk); throw new InvalidOperationException("SDK"); }; sdk.Tocar(); sdk.Lector.Liberar(sdk); sdk.Lector.IniciarVerificacion(); });
                    ExigirAviso("huella que llega tarde, con el lector ya reabierto para el alta", sdk =>
                    {
                        Action<CaptureResult> tardio = sdk.Retener();
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.EsperarLector();
                        tardio(SdkSimulado.Toque());
                        Exigir(sdk.Progreso == 0, "contó para el alta");
                    });
                    // Reader.Dispose quita los suscriptores: lo que el SDK conteste después de cerrar no llega a nadie.
                    ExigirAviso("incompleta que se pierde al cerrar el lector", sdk =>
                    {
                        Func<CaptureResult, bool> tardio = sdk.Abandonar();
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.EsperarLector();
                        Exigir(!tardio(incompleta), "preparación: el SDK conservó los suscriptores tras cerrar");
                    });
                    ExigirAviso("sin características, detenida y reanudada al extraer", sdk => { sdk.Lector.SeamExtraerCaracteristicas = f => { reanudar(sdk); return null; }; sdk.Tocar(); });
                    // Pedida por el acceso y entregada con el alta ya abierta o tras «Repetir captura» en ella.
                    ExigirAviso("huella al abrir el alta", sdk => { Action<CaptureResult> anterior = sdk.Retener(); sdk.Lector.IniciarEnrolamiento(); anterior(SdkSimulado.Toque()); Exigir(sdk.Progreso == 0, "contó para el alta"); });
                    ExigirAviso("huella al repetir en el alta", sdk => { Action<CaptureResult> anterior = sdk.Retener(); sdk.Lector.IniciarEnrolamiento(); sdk.Lector.IniciarEnrolamiento(); anterior(SdkSimulado.Toque()); Exigir(sdk.Progreso == 0, "contó para el alta"); });
                });

                Probar(resultados, "abrir un alta sin que nadie toque el lector no borra la decisión de la persona anterior", () =>
                {
                    int avisos = 0;
                    SdkSimulado sdk = new SdkSimulado();
                    sdk.Lector.CapturaDescartada += (s, m) => avisos++;
                    sdk.Lector.IniciarVerificacion();
                    // El SDK contesta a la cancelación: consta que nadie tocó.
                    Action<CaptureResult> anterior = sdk.Retener();
                    sdk.Lector.SeamCancelarMuestra = () => { sdk.Olvidar(); anterior(SdkSimulado.Cancelada()); };
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    Exigir(avisos == 0, "avisó de una captura que nadie hizo");
                    sdk.CompletarIntento();
                });

                Probar(resultados, "si el SDK no avisa de la cancelación, el lector vuelve a pedir una muestra por sí solo", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    sdk.CompletarIntento();
                });

                Probar(resultados, "«Repetir captura»: un callback durante la cancelación no se bloquea ni impide cerrar el lector anterior (#85, #91)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    int cancelaciones = 0;
                    sdk.Lector.IniciarEnrolamiento();
                    Action<CaptureResult> anterior = sdk.Retener();
                    // El callback de la muestra anterior llega y termina justo antes de que el SDK aplique la cancelación.
                    sdk.Lector.SeamCancelarMuestra = () =>
                    {
                        Interlocked.Increment(ref cancelaciones);
                        Exigir(Task.Run(() => anterior(SdkSimulado.Toque())).Wait(10000), "la cancelación bloqueó el callback del lector");
                        sdk.Olvidar();
                    };
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    // La muestra buena sigue pedida.
                    Thread.Sleep(1500);
                    Exigir(cancelaciones == 1 && sdk.Reaperturas == 1 && sdk.Pendientes == 1 && sdk.Lector.EstaCapturando, "se canceló la muestra del intento vigente");
                    sdk.CompletarIntento();
                });

                Probar(resultados, "callback tardío: tras la espera, con otra petición ya aceptada, no la consume ni cuenta en el intento nuevo (#85)", () =>
                {
                    CaptureResult cancelada = SdkSimulado.Cancelada(), fallida = new CaptureResult(Constants.ResultCode.DP_INVALID_DEVICE, Constants.CaptureQuality.DP_QUALITY_CANCELED, 0, null);
                    foreach (CaptureResult respuesta in new[] { SdkSimulado.Toque(), cancelada, fallida, null })
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        sdk.Lector.IniciarEnrolamiento();
                        Action<CaptureResult> tardio = sdk.Retener();
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.EsperarLector();
                        Exigir(sdk.Reaperturas == 1, "pidió otra muestra sin reabrir el lector");
                        int peticiones = sdk.Peticiones;
                        tardio(respuesta);
                        Exigir(sdk.Progreso == 0, "la muestra descartada contó en el intento nuevo");
                        Exigir(sdk.Pendientes == 1 && sdk.Lector.EstaCapturando && sdk.Peticiones == peticiones && sdk.Lector.IsOpen, "el callback tardío consumió la petición nueva");
                        sdk.CompletarIntento();
                    }
                });

                Probar(resultados, "cada apertura usa su propio Reader del SDK: lo que llega por el anterior no cuenta (#85)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    sdk.Lector.IniciarEnrolamiento();
                    Action<CaptureResult> enVuelo = sdk.Retener();
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    Exigir(sdk.Abiertos.Count == 2 && !ReferenceEquals(sdk.Abiertos[0], sdk.Abiertos[1]) && !sdk.Abiertos.Contains(sdk.Detectado), "dos aperturas compartieron el objeto del SDK");
                    Exigir(sdk.Abiertos.All(r => ReferenceEquals(r.Description, sdk.Detectado.Description)), "se abrió otro dispositivo");
                    enVuelo(SdkSimulado.Toque());
                    Exigir(sdk.Progreso == 0 && sdk.Lector.EstaCapturando, "contó una lectura de la apertura anterior");
                    sdk.CompletarIntento();
                });

                Probar(resultados, "si no se puede reabrir el lector, avisa, deja de darlo por abierto y solo retiene el que pidió una muestra (#85, #88)", () =>
                {
                    int retenidos = SdkSimulado.Retenidos;
                    SdkSimulado sdk = new SdkSimulado();
                    Exigir(SdkSimulado.Retenidos == retenidos, "retuvo un lector abierto que no ha pedido ninguna muestra");
                    string aviso = null;
                    sdk.Lector.AvisoLector += (s, e) => aviso = e.Mensaje;
                    int intentos = sdk.FallarAlAbrir();
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.Lector.IniciarEnrolamiento();
                    Exigir(SpinWait.SpinUntil(() => Volatile.Read(ref aviso) != null, 10000), "no avisó");
                    Exigir(!sdk.Lector.IsOpen && !sdk.Lector.EstaCapturando && sdk.Pendientes == 0, "siguió dándolo por abierto");
                    Exigir(sdk.IntentosAbrir == intentos + 3 && SdkSimulado.Retenidos == retenidos + 1, "retuvo " + (SdkSimulado.Retenidos - retenidos) + " lectores (esperado 1)");
                });

                Probar(resultados, "recepción: tras fallar la reapertura, el vigilante la reintenta con espaciado y vuelve a verificar cuando el lector queda libre (#85)", () =>
                {
                    SdkSimulado sdk = PerderLector();
                    int errores = 0, recuperaciones = 0, avisos = 0;
                    sdk.Lector.ErrorLector += (s, m) => errores++;
                    sdk.Lector.CapturaDescartada += (s, m) => avisos++;
                    sdk.Lector.VerificacionIniciada += (s, e) => Interlocked.Increment(ref recuperaciones);
                    VigilanteLector vigilante = new VigilanteLector();
                    List<int> intentos = new List<int>();
                    int previos = sdk.IntentosAbrir;
                    for (int tic = 1; tic <= 62; tic++)
                    {
                        if (Tic(vigilante, sdk, true) != previos) { intentos.Add(tic); previos = sdk.IntentosAbrir; }
                    }
                    Exigir(string.Join(",", intentos) == "2,6,14,30,60", "reintentó en los tics " + string.Join(",", intentos));
                    Exigir(errores == 0 && avisos == 0, "los reintentos borraron la decisión sin que nadie tocara el lector");

                    sdk.PermitirAbrir();
                    for (int tic = 0; tic < 30 && !sdk.Lector.IsOpen; tic++) Tic(vigilante, sdk, true);
                    Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1 && recuperaciones == 1, 5000), "la recepción no volvió a leer");
                    Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Verificacion, "modo " + sdk.Lector.ModoActual);
                    int identificaciones = 0;
                    sdk.Lector.HuellaParaVerificar += (s, f) => identificaciones++;
                    sdk.Tocar();
                    Exigir(identificaciones == 1, "no identificó tras recuperarse");
                });

                Probar(resultados, "el vigilante no toca el lector durante un alta, con la recepción cerrada ni si nunca se abrió (#85)", () =>
                {
                    SdkSimulado sdk = PerderLector();
                    sdk.PermitirAbrir();
                    int intentos = sdk.IntentosAbrir;
                    VigilanteLector vigilante = new VigilanteLector();
                    object alta = new object();
                    sdk.Lector.Reservar(alta);
                    for (int tic = 0; tic < 10; tic++) Tic(vigilante, sdk, true);
                    sdk.Lector.Liberar(alta);
                    for (int tic = 0; tic < 10; tic++) Tic(vigilante, sdk, false);
                    vigilante.Detener();
                    for (int tic = 0; tic < 10; tic++) Tic(vigilante, sdk, true);
                    Exigir(sdk.IntentosAbrir == intentos && !sdk.Lector.IsOpen, "abrió el lector sin deber");

                    FingerprintManager.ResetearParaPruebas();
                    int busquedas = 0;
                    FingerprintManager.Instance.SeamDetectarLector = () => { busquedas++; return null; };
                    vigilante = new VigilanteLector();
                    for (int tic = 0; tic < 10; tic++) vigilante.Tic(true);
                    Thread.Sleep(200);
                    Exigir(busquedas == 0, "buscó un lector que nunca hubo");
                });

                Probar(resultados, "la reapertura que termina con un alta abierta, o ya cerrada, no pone el lector a verificar (#88)", () =>
                {
                    foreach (bool cerrarAntes in new[] { false, true })
                    {
                        SdkSimulado sdk = PerderLector();
                        sdk.PermitirAbrir();
                        VigilanteLector vigilante = new VigilanteLector();
                        object alta = new object();
                        using (AperturaLenta apertura = new AperturaLenta(sdk))
                        {
                            vigilante.Tic(true);
                            vigilante.Tic(true);
                            apertura.EsperarInicio();
                            // «Nuevo socio»: el operador escribe los datos personales y aún no hay captura.
                            sdk.Lector.Reservar(alta);
                            if (cerrarAntes) sdk.Lector.Liberar(alta);
                            apertura.Terminar();
                        }
                        Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Ninguno && sdk.Pendientes == 0, "verificó desde un turno anterior (alta cerrada: " + cerrarAntes + ")");
                        if (!cerrarAntes)
                        {
                            for (int tic = 0; tic < 40; tic++) vigilante.Tic(true);
                            Exigir(!sdk.Lector.IniciarVerificacion() && sdk.Lector.ModoActual == FingerprintManager.Modo.Ninguno, "la recepción le quitó el lector al alta");
                            Exigir(sdk.Lector.IniciarEnrolamiento(), "el alta no pudo capturar");
                            for (int tic = 0; tic < 40; tic++) vigilante.Tic(true);
                            sdk.CompletarIntento();
                            for (int tic = 0; tic < 40; tic++) vigilante.Tic(true);
                            Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Ninguno, "verificó con la huella capturada y el alta sin cerrar");
                            sdk.Lector.Liberar(alta);
                        }
                        for (int tic = 0; tic < 4; tic++) vigilante.Tic(true);
                        Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Verificacion, "al cerrar el alta, la recepción no volvió a leer");
                        sdk.EsperarLector();
                    }
                });

                Probar(resultados, "abrir un alta detiene la verificación: ningún toque identifica a nadie hasta que se cierra esa misma ventana (#88)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    int identificaciones = 0, avisos = 0;
                    sdk.Lector.HuellaParaVerificar += (s, f) => identificaciones++;
                    sdk.Lector.CapturaDescartada += (s, m) => avisos++;
                    sdk.Lector.IniciarVerificacion();
                    int turno = sdk.Lector.Turno;
                    object alta = new object();
                    Action<CaptureResult> anterior = sdk.Retener();
                    sdk.Lector.Reservar(alta);
                    Exigir(!sdk.Lector.SigueEnRecepcion(turno), "no detuvo la verificación");
                    anterior(SdkSimulado.Toque());
                    sdk.EsperarReapertura(1);
                    Exigir(identificaciones == 0 && avisos == 1 && sdk.Pendientes == 0, "identificaciones " + identificaciones + ", avisos " + avisos + ", pendientes " + sdk.Pendientes);

                    // Cerrar la recepción o una ventana que no lo tiene no afecta a la captura del alta.
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.Lector.DetenerVerificacion();
                    sdk.Lector.Liberar(new object());
                    Exigir(sdk.Lector.Reservado && sdk.Lector.ModoActual == FingerprintManager.Modo.Enrolamiento, "otra ventana le quitó el lector al alta");
                    sdk.CompletarIntento();

                    sdk.Lector.Liberar(alta);
                    Exigir(sdk.Lector.IniciarVerificacion() && !sdk.Lector.SigueEnRecepcion(turno), "no volvió a verificar");
                    sdk.EsperarLector();
                    sdk.Tocar();
                    Exigir(identificaciones == 1, "no identificó tras cerrar el alta");
                });

                Probar(resultados, "lo que llega tarde de un alta ya cerrada no invalida una entrada posterior de la recepción, y si nadie tocó el lector, tampoco una anterior (#88)", () =>
                {
                    CaptureResult perdido = new CaptureResult(Constants.ResultCode.DP_DEVICE_FAILURE, Constants.CaptureQuality.DP_QUALITY_READER_FAILED, 0, null);
                    Action<string, int, int, Action<SdkSimulado, Action<CaptureResult>>> probar = (caso, invalida, avisa, cancelar) =>
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        int invalidaciones = 0, avisos = 0, posteriores = 0, turnoManual = int.MaxValue;
                        EventHandler<AvisoLectorEventArgs> invalida1 = (s, e) =>
                        {
                            Interlocked.Increment(ref invalidaciones);
                            if (e.Turno >= turnoManual) Interlocked.Increment(ref posteriores);
                        };
                        sdk.Lector.Reservar(sdk);
                        sdk.Lector.IniciarEnrolamiento();
                        Action<CaptureResult> anterior = sdk.Retener();
                        // El cierre no empieza hasta que la recepción vuelve a verificar y se registra la entrada manual.
                        ManualResetEventSlim cerrar = new ManualResetEventSlim();
                        sdk.Lector.SeamCancelarMuestra = () => { cerrar.Wait(10000); sdk.Olvidar(); cancelar(sdk, anterior); };
                        sdk.Lector.Detener();
                        sdk.Lector.Liberar(sdk);
                        sdk.Lector.IniciarVerificacion();
                        turnoManual = sdk.Lector.Turno;
                        sdk.Lector.ErrorLector += invalida1;
                        sdk.Lector.CapturaDescartada += invalida1;
                        sdk.Lector.AvisoLector += (s, m) => Interlocked.Increment(ref avisos);
                        cerrar.Set();
                        Exigir(SpinWait.SpinUntil(() => Volatile.Read(ref avisos) >= avisa, 10000), caso + ": no avisó a quien usa ahora el lector");
                        if (avisa == 0) sdk.EsperarLector();
                        Exigir(invalidaciones == invalida && avisos == avisa, caso + ": invalidaciones " + invalidaciones + ", avisos " + avisos);
                        Exigir(posteriores == 0, caso + ": puede sustituir una entrada manual posterior");
                    };
                    probar("cancelada", 0, 0, (sdk, anterior) => anterior(SdkSimulado.Cancelada()));
                    probar("lector perdido y no reabre", 0, 1, (sdk, anterior) => { sdk.FallarAlAbrir(); anterior(perdido); });
                    probar("sin respuesta y reabre", 0, 0, (sdk, anterior) => { });
                    probar("sin respuesta y no reabre", 0, 1, (sdk, anterior) => sdk.FallarAlAbrir());
                    probar("dedo", 1, 0, (sdk, anterior) => anterior(SdkSimulado.Toque()));

                    // Con el alta abierta, un fallo de su propia captura tampoco es una lectura de la recepción.
                    SdkSimulado enAlta = new SdkSimulado();
                    int errores = 0, avisosAlta = 0;
                    enAlta.Lector.ErrorLector += (s, e) => errores++;
                    enAlta.Lector.CapturaDescartada += (s, e) => errores++;
                    enAlta.Lector.AvisoLector += (s, e) => avisosAlta++;
                    enAlta.Lector.Reservar(enAlta);
                    enAlta.Lector.IniciarEnrolamiento();
                    enAlta.Responder(perdido);
                    Exigir(errores == 0 && avisosAlta == 1, "fallo en la captura del alta: invalidaciones " + errores + ", avisos " + avisosAlta);
                });

                Probar(resultados, "«Repetir captura» mientras el SDK tramita un reintento que luego rechaza: se pide la muestra del intento nuevo (#85)", () =>
                {
                    foreach (Constants.ResultCode rechazo in new[] { Constants.ResultCode.DP_DEVICE_BUSY, Constants.ResultCode.DP_FAILURE })
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        Func<Reader, Constants.ResultCode> pedir = sdk.Lector.SeamPedirMuestra;
                        int llamadas = 0, errores = 0;
                        sdk.Lector.ErrorLector += (s, m) => errores++;
                        sdk.Lector.SeamPedirMuestra = lector =>
                        {
                            int llamada = Interlocked.Increment(ref llamadas);
                            if (llamada == 1) return Constants.ResultCode.DP_DEVICE_BUSY;
                            if (llamada > 2) return pedir(lector);
                            Exigir(Task.Run(() => sdk.Lector.IniciarEnrolamiento()).Wait(10000), "la interfaz quedó bloqueada");
                            return rechazo;
                        };
                        sdk.Lector.IniciarEnrolamiento();
                        Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1, 5000), rechazo + ": el lector quedó colgado en 0/4");
                        Exigir(errores == 0, rechazo + ": avisó de un rechazo que ya no importaba");
                        sdk.CompletarIntento();
                    }
                });

                Probar(resultados, "lector ocupado sin fin: el enrolamiento deja de reintentar, avisa una vez y «Repetir captura» vuelve a intentarlo (#85)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    Func<Reader, Constants.ResultCode> pedir = sdk.Lector.SeamPedirMuestra;
                    int peticiones = 0, avisos = 0, erroresLector = 0;
                    sdk.Lector.SeamPedirMuestra = callback => { Interlocked.Increment(ref peticiones); return Constants.ResultCode.DP_DEVICE_BUSY; };
                    sdk.Lector.EnrolamientoError += (s, m) => { if (m.Contains("ocupado")) Interlocked.Increment(ref avisos); };
                    sdk.Lector.ErrorLector += (s, m) => erroresLector++;
                    sdk.Lector.IniciarEnrolamiento();
                    Exigir(SpinWait.SpinUntil(() => Volatile.Read(ref avisos) > 0, 15000), "no avisó tras " + peticiones + " peticiones");
                    int alAvisar = peticiones;
                    Thread.Sleep(2500);
                    Exigir(peticiones == alAvisar && avisos == 1, "siguió reintentando: " + alAvisar + " -> " + peticiones + ", avisos " + avisos);
                    Exigir(erroresLector == 0, "borró la decisión de la vista de acceso sin que nadie tocara el lector");
                    sdk.Lector.SeamPedirMuestra = pedir;
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    sdk.CompletarIntento();
                });

                Probar(resultados, "captura continua: una sola petición aceptada entrega todos los toques y «ocupado» no es un error (#91)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    Func<Reader, Constants.ResultCode> pedir = sdk.Lector.SeamPedirMuestra;
                    int avisos = 0, identificadas = 0, aceptadas = 0;
                    sdk.Lector.EnrolamientoError += (s, m) => Interlocked.Increment(ref avisos);
                    sdk.Lector.HuellaParaVerificar += (s, h) => identificadas++;
                    sdk.Lector.SeamPedirMuestra = lector =>
                    {
                        Constants.ResultCode resultado = pedir(lector);
                        if (resultado == Constants.ResultCode.DP_SUCCESS) Interlocked.Increment(ref aceptadas);
                        return resultado;
                    };

                    sdk.Lector.IniciarEnrolamiento();
                    sdk.CompletarIntento();
                    Exigir(aceptadas == 1 && sdk.Cancelaciones == 0, "aceptadas " + aceptadas + ", canceladas " + sdk.Cancelaciones);

                    // Terminada el alta, la recepción y otra alta vuelven a leer.
                    sdk.Lector.IniciarVerificacion();
                    sdk.EsperarLector();
                    sdk.Tocar();
                    sdk.Tocar();
                    Exigir(identificadas == 2 && aceptadas == 2, "la recepción leyó " + identificadas + " de 2 toques con " + aceptadas + " peticiones aceptadas");
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    for (int i = 1; i <= 4; i++) sdk.Tocar();
                    Exigir(sdk.Publicadas.Count == 2, "la segunda alta no publicó su plantilla");
                    Exigir(avisos == 0, "avisó de lector ocupado");
                });

                Probar(resultados, "terminada un alta, detener o cerrar la ventana cierra la captura que el SDK mantiene activa (#91)", () =>
                {
                    foreach (Action<FingerprintManager> terminar in new Action<FingerprintManager>[] { m => m.Detener(), m => m.Liberar(m) })
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        sdk.Lector.Reservar(sdk.Lector);
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.CompletarIntento();
                        Exigir(sdk.Pendientes == 1 && sdk.Cancelaciones == 0, "preparación: el lector no seguía activo");
                        terminar(sdk.Lector);
                        sdk.EsperarReapertura(1);
                        // Nadie lo usa: tras reabrirlo no se pide otra muestra.
                        Exigir(sdk.Lector.IsOpen && sdk.Pendientes == 0 && !sdk.Lector.EstaCapturando && sdk.Cancelaciones == 1, "el lector siguió capturando sin dueño");
                    }
                });

                Probar(resultados, "un toque del turno anterior no identifica ni cuenta en el nuevo aunque cancelar falle, llegue cuando llegue (#91)", () =>
                {
                    foreach (bool enAlta in new[] { false, true })
                    foreach (bool altaCompleta in new[] { false, true })
                    foreach (string momento in new[] { "antes de cancelar", "al cancelar", "al abrir", "dentro de CaptureAsync" })
                    {
                        string caso = (enAlta ? "alta" : "recepción") + (altaCompleta ? " tras un alta completa, " : " tras un alta a medias, ") + momento + ": ";
                        SdkSimulado sdk = new SdkSimulado();
                        int identificadas = 0, progresos = 0, entregados = 0;
                        sdk.Lector.HuellaParaVerificar += (s, h) => Interlocked.Increment(ref identificadas);
                        sdk.Lector.IniciarEnrolamiento();
                        for (int i = 0; i < (altaCompleta ? 4 : 1); i++) sdk.Tocar();
                        sdk.Lector.EnrolamientoProgreso += (s, n) => Interlocked.Increment(ref progresos);
                        Action<CaptureResult> anterior = sdk.Retener();
                        Action<string> tocar = m =>
                        {
                            if (m != momento) return;
                            anterior(SdkSimulado.Toque());
                            Interlocked.Increment(ref entregados);
                        };
                        // La cancelación no surte efecto: la captura anterior sigue viva hasta que se cierra el lector.
                        sdk.Lector.SeamCancelarMuestra = () => tocar("al cancelar");
                        Func<Reader, Constants.ResultCode> abrir = sdk.Lector.SeamAbrirLector, pedir = sdk.Lector.SeamPedirMuestra;
                        sdk.Lector.SeamAbrirLector = lector => { tocar("al abrir"); return abrir(lector); };
                        int peticiones = 0;
                        sdk.Lector.SeamPedirMuestra = lector =>
                        {
                            if (Interlocked.Increment(ref peticiones) > 1) return pedir(lector);
                            tocar("dentro de CaptureAsync");
                            return Constants.ResultCode.DP_DEVICE_BUSY;
                        };
                        if (enAlta) sdk.Lector.IniciarEnrolamiento(); else sdk.Lector.IniciarVerificacion();
                        tocar("antes de cancelar");
                        Exigir(SpinWait.SpinUntil(() => Volatile.Read(ref entregados) == 1 && Volatile.Read(ref peticiones) >= 1, 10000), caso + "no se entregó el toque");
                        // La recepción no reintenta sola un lector ocupado: lo hace el vigilante.
                        if (!enAlta) Exigir(SpinWait.SpinUntil(() => { sdk.Lector.IniciarVerificacion(); return sdk.Lector.EstaCapturando; }, 5000), caso + "no volvió a leer");
                        sdk.EsperarLector();
                        Exigir(identificadas == 0 && progresos == 0, caso + "contó un toque pedido antes");
                        sdk.Tocar();
                        Exigir(enAlta ? progresos == 1 : identificadas == 1, caso + "el primer toque del turno nuevo no contó");
                    }
                });

                Probar(resultados, "cambiar de turno no espera al SDK aunque cancelar o cerrar se atasquen, y cierra una sola vez (#91)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    int avisos = 0;
                    sdk.Lector.AvisoLector += (s, e) => { if (e.Mensaje.Contains("cerrarse")) Interlocked.Increment(ref avisos); };
                    sdk.Lector.Reservar(sdk);
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.CompletarIntento();
                    using (ManualResetEventSlim cancelar = new ManualResetEventSlim())
                    using (ManualResetEventSlim cerrar = new ManualResetEventSlim())
                    {
                        Action cancelarMuestra = sdk.Lector.SeamCancelarMuestra;
                        Action<Reader> cerrarLector = sdk.Lector.SeamCerrarLector;
                        sdk.Lector.SeamCancelarMuestra = () => { cancelarMuestra(); cancelar.Wait(20000); };
                        sdk.Lector.SeamCerrarLector = lector => { cerrar.Wait(20000); cerrarLector(lector); };
                        int intentos = sdk.IntentosAbrir;
                        System.Diagnostics.Stopwatch reloj = System.Diagnostics.Stopwatch.StartNew();
                        sdk.Lector.Liberar(sdk);
                        Exigir(sdk.Lector.IniciarVerificacion(), "la recepción no empezó a verificar");
                        Exigir(reloj.ElapsedMilliseconds < 2000, "la interfaz esperó al SDK " + reloj.ElapsedMilliseconds + " ms");
                        cancelar.Set();
                        // El cierre sigue atascado: el lector deja de darse por abierto en vez de esperar para siempre.
                        Exigir(SpinWait.SpinUntil(() => !sdk.Lector.IsOpen && Volatile.Read(ref avisos) == 1, 15000), "la recepción se quedó esperando sin aviso");
                        Exigir(sdk.Cancelaciones == 1, "canceló " + sdk.Cancelaciones + " veces");
                        VigilanteLector vigilante = new VigilanteLector();
                        for (int tic = 0; tic < 2; tic++) Tic(vigilante, sdk, true);
                        Exigir(sdk.IntentosAbrir == intentos && !sdk.Lector.IsOpen, "abrió otro lector sin terminar de cerrar el anterior");

                        cerrar.Set();
                        for (int tic = 0; tic < 4; tic++) Tic(vigilante, sdk, true);
                        sdk.EsperarLector();
                        Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Verificacion, "la recepción no volvió a leer al liberarse el lector");
                    }
                });

                Probar(resultados, "si abrir el lector se atasca tras un cambio de turno, hay plazo, aviso y recuperación, y no se lanza otra apertura (#91)", () =>
                {
                    foreach (bool enAlta in new[] { false, true })
                    {
                        string caso = enAlta ? "alta: " : "recepción: ";
                        SdkSimulado sdk = new SdkSimulado();
                        int avisos = 0, llamadas = 0;
                        sdk.Lector.AvisoLector += (s, e) => { if (e.Mensaje.Contains("abrirse")) Interlocked.Increment(ref avisos); };
                        sdk.Lector.IniciarEnrolamiento();
                        for (int i = 0; i < 3; i++) sdk.Tocar();
                        using (ManualResetEventSlim abrir = new ManualResetEventSlim())
                        {
                            Func<Reader, Constants.ResultCode> normal = sdk.Lector.SeamAbrirLector;
                            sdk.Lector.SeamAbrirLector = lector => { Interlocked.Increment(ref llamadas); abrir.Wait(30000); return normal(lector); };
                            if (enAlta) sdk.Lector.IniciarEnrolamiento(); else sdk.Lector.IniciarVerificacion();
                            Exigir(SpinWait.SpinUntil(() => !sdk.Lector.IsOpen && Volatile.Read(ref avisos) == 1, 15000), caso + "se quedó esperando sin aviso");

                            // Mientras siga atascada, volver a intentarlo termina a tiempo y no llama otra vez al SDK.
                            VigilanteLector vigilante = new VigilanteLector();
                            if (enAlta) Exigir(sdk.Lector.AbrirAsync().Wait(10000), caso + "repetir se quedó esperando");
                            else for (int tic = 0; tic < 2; tic++) Tic(vigilante, sdk, true);
                            Exigir(llamadas == 1 && !sdk.Lector.IsOpen, caso + "lanzó " + llamadas + " aperturas");

                            abrir.Set();
                            Exigir(SpinWait.SpinUntil(() => sdk.Lector.IsOpen, 5000), caso + "no recuperó la apertura que terminó tarde");
                            // El alta pendiente continúa sola (#96).
                            if (!enAlta) for (int tic = 0; tic < 4; tic++) Tic(vigilante, sdk, true);
                            sdk.EsperarLector();
                        }
                        Exigir(llamadas == 1 && sdk.Lector.ModoActual == (enAlta ? FingerprintManager.Modo.Enrolamiento : FingerprintManager.Modo.Verificacion), caso + "no volvió a leer");
                        if (enAlta) sdk.CompletarIntento();
                    }
                });

                Probar(resultados, "si el alta que esperaba una apertura lenta se cancela, o el lector vuelve a la recepción, al abrirse no captura para ella; si la apertura falla, avisa (#96)", () =>
                {
                    foreach (string caso in new[] { "cancelada", "recepción", "falla" })
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        string aviso = null;
                        int identificadas = 0;
                        sdk.Lector.AvisoLector += (s, e) => Volatile.Write(ref aviso, e.Mensaje);
                        sdk.Lector.HuellaParaVerificar += (s, h) => identificadas++;
                        object alta = new object();
                        sdk.Lector.Reservar(alta);
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.Tocar();
                        using (ManualResetEventSlim abrir = new ManualResetEventSlim())
                        {
                            Func<Reader, Constants.ResultCode> normal = sdk.Lector.SeamAbrirLector;
                            sdk.Lector.SeamAbrirLector = lector => { abrir.Wait(30000); return normal(lector); };
                            sdk.Lector.IniciarEnrolamiento();
                            Exigir(SpinWait.SpinUntil(() => Volatile.Read(ref aviso) != null, 15000), caso + ": no avisó");
                            Exigir(aviso.Contains("empezará sola") && !sdk.Lector.IsOpen, caso + ": avisó «" + aviso + "»");
                            if (caso == "cancelada") sdk.Lector.Detener();
                            if (caso == "recepción") sdk.Lector.Liberar(alta);
                            if (caso == "falla") sdk.FallarAlAbrir();
                            Volatile.Write(ref aviso, null);
                            abrir.Set();
                            if (caso == "falla") Exigir(SpinWait.SpinUntil(() => (Volatile.Read(ref aviso) ?? "").StartsWith("Error al abrir lector"), 5000), "siguió prometiendo que empezaría sola");
                            else Exigir(SpinWait.SpinUntil(() => sdk.Lector.IsOpen, 5000), caso + ": preparación: no se abrió");
                            Thread.Sleep(300);
                        }
                        Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Ninguno && sdk.Pendientes == 0 && sdk.Peticiones == 2, caso + ": capturó sin que nadie lo pidiera");
                        if (caso != "recepción") continue;
                        VigilanteLector vigilante = new VigilanteLector();
                        for (int tic = 0; tic < 2; tic++) vigilante.Tic(true);
                        sdk.EsperarLector();
                        sdk.Tocar();
                        Exigir(identificadas == 1 && sdk.Progreso == 1, "el toque de la recepción no fue suyo: identificadas " + identificadas + ", progreso del alta " + sdk.Progreso);
                    }
                });

                Probar(resultados, "un toque de la apertura vigente entregado antes de que vuelva CaptureAsync no deja cerrar el lector con esa llamada dentro (#91)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    Func<Reader, Constants.ResultCode> pedir = sdk.Lector.SeamPedirMuestra;
                    Action cancelar = sdk.Lector.SeamCancelarMuestra;
                    Action<Reader> cerrar = sdk.Lector.SeamCerrarLector;
                    int llamadas = 0, dentro = 0, invasiones = 0;
                    sdk.Lector.SeamCancelarMuestra = () => { if (Volatile.Read(ref dentro) > 0) Interlocked.Increment(ref invasiones); cancelar(); };
                    sdk.Lector.SeamCerrarLector = lector => { if (Volatile.Read(ref dentro) > 0) Interlocked.Increment(ref invasiones); cerrar(lector); };
                    sdk.Lector.SeamPedirMuestra = lector =>
                    {
                        Interlocked.Increment(ref dentro);
                        try
                        {
                            Constants.ResultCode resultado = pedir(lector);
                            if (Interlocked.Increment(ref llamadas) == 1)
                            {
                                // El rearme pide otra muestra y vuelve antes que esta llamada; después se repite la captura.
                                sdk.Tocar();
                                Exigir(sdk.Progreso == 1 && sdk.Peticiones == 2 && sdk.Lector.EstaCapturando, "preparación: el toque no rearmó la captura");
                                Exigir(Task.Run(() => sdk.Lector.IniciarEnrolamiento()).Wait(2000), "la interfaz esperó a CaptureAsync");
                                Thread.Sleep(1000);
                            }
                            return resultado;
                        }
                        finally { Interlocked.Decrement(ref dentro); }
                    };
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    Exigir(invasiones == 0, "canceló o cerró el lector con una llamada de captura dentro del SDK");
                    Exigir(sdk.Cancelaciones == 1 && sdk.Reaperturas == 1, "no cerró el lector del turno anterior al volver la llamada");
                    sdk.CompletarIntento();
                });

                Probar(resultados, "«ocupado» sin captura propia activa se avisa aunque el lector ya hubiera leído (#91)", () =>
                {
                    foreach (bool cambioTurno in new[] { true, false })
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        Func<Reader, Constants.ResultCode> pedir = sdk.Lector.SeamPedirMuestra;
                        int avisos = 0;
                        sdk.Lector.EnrolamientoError += (s, m) => { if (m.Contains("ocupado")) Interlocked.Increment(ref avisos); };
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.Tocar();
                        sdk.Lector.SeamPedirMuestra = lector => Constants.ResultCode.DP_DEVICE_BUSY;
                        if (cambioTurno) sdk.Lector.IniciarEnrolamiento();
                        else sdk.Fallar(Constants.ResultCode.DP_FAILURE);
                        Exigir(SpinWait.SpinUntil(() => Volatile.Read(ref avisos) == 1, 20000), "no avisó del lector ocupado (cambio de turno: " + cambioTurno + ")");
                        Exigir(!sdk.Lector.EstaCapturando, "dio por capturando un lector ocupado (cambio de turno: " + cambioTurno + ")");
                        sdk.Lector.SeamPedirMuestra = pedir;
                        sdk.Lector.IniciarEnrolamiento();
                        sdk.EsperarLector();
                        sdk.CompletarIntento();
                    }
                });

                Probar(resultados, "si el lector se pierde sin petición pendiente, se cierra sin bloquear su callback y la recepción lo recupera (#91)", () =>
                {
                    foreach (string caso in new[] { "alta terminada", "leyendo", "procesando un toque" })
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        int avisos = 0, errores = 0;
                        sdk.Lector.AvisoLector += (s, e) => Interlocked.Increment(ref avisos);
                        sdk.Lector.ErrorLector += (s, e) => Interlocked.Increment(ref errores);
                        if (caso == "alta terminada")
                        {
                            sdk.Lector.IniciarEnrolamiento();
                            sdk.CompletarIntento();
                            sdk.Fallar(Constants.ResultCode.DP_DEVICE_FAILURE);
                        }
                        else
                        {
                            Func<Fid, Fmd> normal = sdk.Lector.SeamExtraerCaracteristicas;
                            sdk.Lector.IniciarVerificacion();
                            if (caso == "leyendo") sdk.Fallar(Constants.ResultCode.DP_DEVICE_FAILURE);
                            else
                            {
                                sdk.Lector.SeamExtraerCaracteristicas = f => { sdk.Fallar(Constants.ResultCode.DP_DEVICE_FAILURE); return normal(f); };
                                sdk.Tocar();
                                sdk.Lector.SeamExtraerCaracteristicas = normal;
                            }
                        }
                        Exigir(!sdk.Lector.IsOpen && !sdk.Lector.EstaCapturando, caso + ": siguió dándolo por abierto");
                        Exigir(avisos + errores == 1 && errores == (caso == "alta terminada" ? 0 : 1), caso + ": avisos " + avisos + ", errores " + errores);
                        VigilanteLector vigilante = new VigilanteLector();
                        for (int tic = 0; tic < 2; tic++) Tic(vigilante, sdk, true);
                        sdk.EsperarLector();
                        Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Verificacion, caso + ": la recepción no volvió a leer");
                        Exigir(sdk.CierresBloqueados == 0, caso + ": cerró el lector dentro de su propio callback");
                    }
                });

                Probar(resultados, "lector ocupado: tras detener o cerrar no se vuelve a llamar al SDK (#85)", () =>
                {
                    foreach (Action<FingerprintManager> terminar in new Action<FingerprintManager>[] { m => m.Detener(), m => m.Dispose() })
                    {
                        SdkSimulado sdk = new SdkSimulado();
                        int peticiones = 0;
                        sdk.Lector.SeamPedirMuestra = callback => { Interlocked.Increment(ref peticiones); return Constants.ResultCode.DP_DEVICE_BUSY; };
                        sdk.Lector.IniciarEnrolamiento();
                        Exigir(peticiones == 1, "preparación: " + peticiones);
                        terminar(sdk.Lector);
                        Thread.Sleep(1500);
                        Exigir(peticiones == 1, "volvió a pedir una muestra después de terminar");
                        sdk.Lector.IniciarVerificacion();
                        Thread.Sleep(200);
                        Exigir(peticiones == (sdk.Lector.IsOpen ? 2 : 1), "un lector cerrado admitió otra petición");
                    }
                });

                Probar(resultados, "detener mientras el SDK acepta la petición la cancela después de aceptada, no antes (#85)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    Func<Reader, Constants.ResultCode> pedir = sdk.Lector.SeamPedirMuestra;
                    int pendientesAlCancelar = -1;
                    sdk.Lector.SeamCancelarMuestra = () => pendientesAlCancelar = sdk.Pendientes;
                    sdk.Lector.SeamPedirMuestra = callback => { sdk.Lector.Detener(); return pedir(callback); };
                    sdk.Lector.IniciarEnrolamiento();
                    Exigir(SpinWait.SpinUntil(() => Volatile.Read(ref pendientesAlCancelar) == 1, 5000), "la petición quedó viva con la captura cerrada (pendientes al cancelar: " + pendientesAlCancelar + ")");
                    sdk.EsperarReapertura(1);
                    Exigir(!sdk.Lector.EstaCapturando && sdk.Peticiones == 1, "volvió a pedir con la captura cerrada");
                });

                Probar(resultados, "«Repetir captura»: si el lector sigue ocupado tras cancelar, se vuelve a pedir la muestra (#85)", () =>
                {
                    SdkSimulado sdk = new SdkSimulado();
                    Func<Reader, Constants.ResultCode> pedir = sdk.Lector.SeamPedirMuestra;
                    sdk.Lector.IniciarEnrolamiento();
                    int rechazos = 0;
                    sdk.Lector.SeamPedirMuestra = callback => Interlocked.Increment(ref rechazos) <= 2 ? Constants.ResultCode.DP_DEVICE_BUSY : pedir(callback);
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.EsperarLector();
                    Exigir(rechazos == 3, "preparación: el lector no estaba ocupado");
                    sdk.CompletarIntento();
                });
            }
            finally
            {
                BiometricCache.SeamVersionHuellas = null;
                BiometricCache.SeamCargadorDatos = null;
                BiometricCache.SeamComparador = null;
                BiometricCache.Limpiar();
                FingerprintManager.ResetearParaPruebas();
            }

            return resultados;
        }

        // Lector de recepción que se cerró porque el SDK no contestó y no se pudo reabrir.
        private static SdkSimulado PerderLector()
        {
            SdkSimulado sdk = new SdkSimulado();
            sdk.FallarAlAbrir();
            sdk.Lector.IniciarVerificacion();
            sdk.Lector.Detener();
            Exigir(SpinWait.SpinUntil(() => !sdk.Lector.IsOpen, 10000), "preparación: el lector siguió abierto");
            return sdk;
        }

        // Buscar el lector no termina hasta que se diga (o al salir del using).
        internal sealed class AperturaLenta : IDisposable
        {
            private readonly SdkSimulado _sdk;
            private readonly ManualResetEventSlim _iniciada = new ManualResetEventSlim(), _continuar = new ManualResetEventSlim();
            public int Busquedas;

            public AperturaLenta(SdkSimulado sdk)
            {
                _sdk = sdk;
                sdk.Lector.SeamDetectarLector = () => { Interlocked.Increment(ref Busquedas); _iniciada.Set(); _continuar.Wait(10000); return sdk.Detectado; };
            }

            public void EsperarInicio() { Exigir(_iniciada.Wait(10000), "no buscó el lector"); }

            // Con margen para que actúe, si va a hacerlo, quien esperaba la apertura.
            public void Terminar()
            {
                Task apertura = _sdk.Lector.AbrirAsync();
                _continuar.Set();
                Exigir(apertura.Wait(10000), "la apertura no terminó");
                CapturaRepetidaTest.AtenderInterfaz(500);
            }

            public void Dispose() { _continuar.Set(); }
        }

        // Un tic del reloj; espera a que termine la reapertura que haya lanzado y devuelve los intentos acumulados.
        private static int Tic(VigilanteLector vigilante, SdkSimulado sdk, bool permitido)
        {
            vigilante.Tic(permitido);
            Task apertura = (Task)typeof(FingerprintManager).GetField("_aperturaEnCurso", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(sdk.Lector);
            Exigir(apertura.Wait(10000), "la reapertura no terminó");
            return sdk.IntentosAbrir;
        }

        private static void ExigirAviso(string caso, Action<SdkSimulado> descartar)
        {
            SdkSimulado sdk = new SdkSimulado();
            int avisos = 0, identificaciones = 0, turno = 0;
            sdk.Lector.CapturaDescartada += (s, e) => { if (!string.IsNullOrWhiteSpace(e.Mensaje) && e.Turno == turno) avisos++; };
            sdk.Lector.ErrorLector += (s, e) => { if (e.Turno == turno) avisos++; };
            sdk.Lector.HuellaParaVerificar += (s, f) => identificaciones++;
            sdk.Lector.IniciarVerificacion();
            turno = sdk.Lector.Turno;
            descartar(sdk);
            Exigir(identificaciones == 0, caso + ": se usó para identificar");
            sdk.EsperarLector();
            Exigir(avisos == 1, caso + ": avisos " + avisos + " con el turno en que se pidió la muestra (esperado 1)");
        }

        // SDK mínimo con captura continua, como el lector real: aceptada una petición, cada toque sale por el evento On_Captured del Reader
        // que la aceptó y pedir otra devuelve DP_DEVICE_BUSY, hasta que se cancela, falla o se cierra. Cancelar no avisa: lo que llegue
        // tarde lo entrega la prueba con Retener. Reader.Dispose necesita el runtime nativo, que no está en el runner: aquí cerrar quita a
        // todos los suscriptores, como su ClearEvents, y espera a que terminen los callbacks de ese lector, como puede hacer el nativo.
        internal sealed class SdkSimulado
        {
            private static readonly FieldInfo Evento = typeof(Reader).GetField("On_Captured", BindingFlags.Instance | BindingFlags.NonPublic);
            private Reader _activo; // Capturando
            private readonly System.Collections.Concurrent.ConcurrentDictionary<Reader, int> _callbacks = new System.Collections.Concurrent.ConcurrentDictionary<Reader, int>();
            private volatile bool _fallarAlAbrir;
            public readonly FingerprintManager Lector;
            public readonly Reader Detectado = new Reader { Description = (Reader.ReaderDescription)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(typeof(Reader.ReaderDescription)) };
            public readonly List<Reader> Abiertos = new List<Reader>();
            public readonly List<Fmd> Publicadas = new List<Fmd>();
            public int Cancelaciones;
            public int CierresBloqueados;
            public int Peticiones;
            public int IntentosAbrir;
            public int Progreso;

            public SdkSimulado()
            {
                FingerprintManager.ResetearParaPruebas();
                Lector = FingerprintManager.Instance;
                Lector.SeamDetectarLector = () => Detectado;
                Lector.SeamAbrirLector = lector =>
                {
                    Interlocked.Increment(ref IntentosAbrir);
                    if (_fallarAlAbrir) return Constants.ResultCode.DP_DEVICE_BUSY;
                    Abiertos.Add(lector);
                    Olvidar();
                    return Constants.ResultCode.DP_SUCCESS;
                };
                Lector.SeamCerrarLector = lector =>
                {
                    Evento.SetValue(lector, null);
                    int enCurso;
                    if (!SpinWait.SpinUntil(() => !_callbacks.TryGetValue(lector, out enCurso) || enCurso == 0, 4000)) Interlocked.Increment(ref CierresBloqueados);
                    Interlocked.CompareExchange(ref _activo, null, lector);
                };
                Exigir(Lector.AbrirAsync().Result == null, "el lector simulado no abrió");
                Lector.SeamPedirMuestra = lector =>
                {
                    Interlocked.Increment(ref Peticiones);
                    return Interlocked.CompareExchange(ref _activo, lector, null) == null ? Constants.ResultCode.DP_SUCCESS : Constants.ResultCode.DP_DEVICE_BUSY;
                };
                Lector.SeamCancelarMuestra = () =>
                {
                    Interlocked.Increment(ref Cancelaciones);
                    Olvidar();
                };
                Lector.SeamExtraerCaracteristicas = f => Dedo(99);
                Lector.SeamCrearPlantilla = capturas => capturas.Count() == 4 ? Dedo(50) : null;
                Lector.EnrolamientoProgreso += (s, n) => Progreso = n;
                Lector.EnrolamientoCompleto += (s, p) => Publicadas.Add(p);
            }

            // El SDK está capturando.
            public int Pendientes { get { return Volatile.Read(ref _activo) != null ? 1 : 0; } }

            // Terminó de reabrirse tras un cambio de turno.
            public void EsperarReapertura(int reaperturas) { Exigir(SpinWait.SpinUntil(() => Reaperturas == reaperturas, 10000), "no reabrió el lector"); Thread.Sleep(100); }

            // El SDK está capturando para el turno vigente: el próximo toque cuenta.
            public void EsperarLector()
            {
                FieldInfo solicitado = typeof(FingerprintManager).GetField("_turnoSolicitado", BindingFlags.Instance | BindingFlags.NonPublic);
                Exigir(SpinWait.SpinUntil(() => Pendientes == 1 && Lector.EstaCapturando && (int)solicitado.GetValue(Lector) == Lector.Turno, 10000), "el lector no quedó leyendo para el turno vigente");
            }

            public int Reaperturas { get { return Abiertos.Count - 1; } }

            public static int Retenidos { get { return ((HashSet<Reader>)typeof(FingerprintManager).GetField("_lectoresConCallback", BindingFlags.Static | BindingFlags.NonPublic).GetValue(null)).Count; } }

            public int FallarAlAbrir() { _fallarAlAbrir = true; return IntentosAbrir; }

            public void PermitirAbrir() { _fallarAlAbrir = false; }

            public void Olvidar() { Volatile.Write(ref _activo, null); }

            // El callback ya está en vuelo (leyó los suscriptores) pero todavía no se ha entregado: se entrega después con lo que devuelve.
            public Action<CaptureResult> Retener()
            {
                Reader lector = Activo();
                Delegate suscriptores = (Delegate)Evento.GetValue(lector);
                return resultado => Entregar(lector, suscriptores, resultado);
            }

            // El SDK aún no ha contestado. Lo que devuelve contesta más tarde: false si ya no hay nadie suscrito.
            public Func<CaptureResult, bool> Abandonar()
            {
                Reader lector = Activo();
                return resultado =>
                {
                    Delegate suscriptores = (Delegate)Evento.GetValue(lector);
                    if (suscriptores == null) return false;
                    Entregar(lector, suscriptores, resultado);
                    return true;
                };
            }

            private Reader Activo()
            {
                Reader lector = Volatile.Read(ref _activo);
                Exigir(lector != null, "el lector no estaba capturando");
                return lector;
            }

            private void Entregar(Reader lector, Delegate suscriptores, CaptureResult resultado)
            {
                _callbacks.AddOrUpdate(lector, 1, (l, n) => n + 1);
                try { suscriptores.DynamicInvoke(resultado); }
                finally { _callbacks.AddOrUpdate(lector, 0, (l, n) => n - 1); }
            }

            public static CaptureResult Toque() { return new CaptureResult(Constants.ResultCode.DP_SUCCESS, Constants.CaptureQuality.DP_QUALITY_GOOD, 0, (Fid)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(typeof(Fid))); }

            public static CaptureResult Cancelada() { return new CaptureResult(Constants.ResultCode.DP_SUCCESS, Constants.CaptureQuality.DP_QUALITY_CANCELED, 0, null); }

            // Un toque no termina la captura: el lector sigue activo.
            public void Tocar() { Retener()(Toque()); }

            // El SDK avisa de un fallo mientras captura y deja de hacerlo.
            public void Fallar(Constants.ResultCode codigo) { Responder(new CaptureResult(codigo, Constants.CaptureQuality.DP_QUALITY_READER_FAILED, 0, null)); }

            // El intento vigente necesita exactamente cuatro toques.
            public void CompletarIntento()
            {
                for (int i = 1; i <= 4; i++)
                {
                    Exigir(Publicadas.Count == 0, "publicó la plantilla con " + (i - 1) + " toques");
                    Tocar();
                    Exigir(Progreso == i, "tras " + i + " toques el progreso es " + Progreso);
                }
                Exigir(Publicadas.Count == 1, "el intento nuevo no publicó su plantilla");
            }

            // Una respuesta que no es un toque termina la captura.
            public void Responder(CaptureResult resultado)
            {
                Action<CaptureResult> responder = Retener();
                Olvidar();
                responder(resultado);
            }
        }

        // La cuarta lectura queda procesándose en el hilo del lector mientras otro hilo (la interfaz) ejecuta la acción.
        private static void RepetirDurante(Action<FingerprintManager> accion, FingerprintManager.Modo modoEsperado)
        {
            FingerprintManager lector = LectorAbierto();
            List<Fmd> publicadas = new List<Fmd>();
            lector.EnrolamientoCompleto += (s, plantilla) => publicadas.Add(plantilla);
            Fmd vieja = Dedo(1), nueva = Dedo(2);
            using (ManualResetEventSlim procesando = new ManualResetEventSlim())
            using (ManualResetEventSlim continuar = new ManualResetEventSlim())
            {
                lector.SeamCrearPlantilla = capturas => { procesando.Set(); continuar.Wait(10000); return vieja; };
                lector.IniciarEnrolamiento();
                Task lecturas = Task.Run(() => Capturar(lector, 4));
                Exigir(procesando.Wait(10000), "no llegó a la cuarta lectura");
                Task repetir = Task.Run(() => accion(lector));
                Exigir(repetir.Wait(5000), "la interfaz quedó bloqueada mientras el lector procesaba");
                continuar.Set();
                Exigir(lecturas.Wait(10000), "la lectura no terminó");
            }

            Exigir(publicadas.Count == 0, "publicó la plantilla descartada");
            Exigir(lector.ModoActual == modoEsperado, "el lector quedó en modo " + lector.ModoActual);

            // El intento nuevo empieza de cero y termina con su propia plantilla.
            lector.SeamCrearPlantilla = capturas => capturas.Count() == 4 ? nueva : null;
            lector.IniciarEnrolamiento();
            Capturar(lector, 3);
            Exigir(publicadas.Count == 0, "contó lecturas del intento anterior");
            Capturar(lector, 1);
            Exigir(publicadas.Count == 1 && ReferenceEquals(publicadas[0], nueva), "el intento nuevo no publicó su plantilla");
        }

        internal static FingerprintManager LectorAbierto()
        {
            FingerprintManager.ResetearParaPruebas();
            FingerprintManager lector = FingerprintManager.Instance;
            typeof(FingerprintManager).GetField("_isOpen", BindingFlags.Instance | BindingFlags.NonPublic).SetValue(lector, true);
            return lector;
        }

        internal static void Capturar(FingerprintManager lector, int veces)
        {
            for (int i = 0; i < veces; i++) lector.SimularHuellaCapturada(Dedo(99));
        }

        // El comparador simulado da por iguales dos plantillas con el mismo primer byte.
        internal static void Preparar(Func<long?> version, Func<BiometricRecord[]> registros)
        {
            BiometricCache.Limpiar();
            BiometricCache.SeamVersionHuellas = version;
            BiometricCache.SeamCargadorDatos = () => registros();
            BiometricCache.SeamComparador = (a, b) => new CompareResult(Constants.ResultCode.DP_SUCCESS, a.Bytes[0] == b.Bytes[0] ? 0 : int.MaxValue);
        }

        private static long? Id(byte dedo)
        {
            BiometricMatchResult r = BiometricCache.Identificar(Dedo(dedo));
            return r != null && r.Exitoso ? r.IdMiembro : (long?)null;
        }

        internal static Fmd Dedo(byte dedo) { return BiometricCache.CrearFmdMock(new byte[] { dedo, 0, 0 }); }

        internal static BiometricRecord Registro(long id, byte dedo) { return new BiometricRecord(id, "Socio " + id, "Plan", DateTime.Today, Dedo(dedo)); }

        internal static void Exigir(bool condicion, string fallo) { if (!condicion) throw new Exception(fallo + "."); }

        internal static void Probar(List<KeyValuePair<string, string>> resultados, string nombre, Action prueba)
        {
            string fallo = null;
            try { prueba(); }
            catch (Exception ex) { fallo = ex.GetBaseException().GetType().Name + ": " + ex.GetBaseException().Message; }
            resultados.Add(new KeyValuePair<string, string>(nombre, fallo));
        }
    }

    // El control de captura real (sin ventana): lo que FormAgregar y FormHuella leen al guardar.
    public static class CapturaRepetidaTest
    {
        public static List<KeyValuePair<string, string>> Ejecutar()
        {
            List<KeyValuePair<string, string>> resultados = new List<KeyValuePair<string, string>>();
            HuellasPuestosTest.Probar(resultados, "«Repetir captura» durante la cuarta lectura no deja en el formulario la plantilla descartada", () =>
            {
                FingerprintManager lector = HuellasPuestosTest.LectorAbierto();
                using (frmDBEnrollment captura = new frmDBEnrollment())
                using (ManualResetEventSlim procesando = new ManualResetEventSlim())
                using (ManualResetEventSlim continuar = new ManualResetEventSlim())
                {
                    Fmd vieja = HuellasPuestosTest.Dedo(1), nueva = HuellasPuestosTest.Dedo(2);
                    lector.SeamCrearPlantilla = c => { procesando.Set(); continuar.Wait(10000); return vieja; };
                    typeof(frmDBEnrollment).GetMethod("frmDBEnrollment_Load", BindingFlags.Instance | BindingFlags.NonPublic).Invoke(captura, new object[] { captura, EventArgs.Empty });
                    Task lecturas = Task.Run(() => HuellasPuestosTest.Capturar(lector, 4));
                    HuellasPuestosTest.Exigir(procesando.Wait(10000), "no llegó a la cuarta lectura");
                    captura.ReiniciarEnrolamiento();
                    continuar.Set();
                    HuellasPuestosTest.Exigir(lecturas.Wait(10000), "la lectura no terminó");
                    HuellasPuestosTest.Exigir(captura.TemplateHuellaFinal == null, "quedó la plantilla descartada lista para guardar");

                    lector.SeamCrearPlantilla = c => nueva;
                    HuellasPuestosTest.Capturar(lector, 4);
                    HuellasPuestosTest.Exigir(ReferenceEquals(captura.TemplateHuellaFinal, nueva), "el intento nuevo no dejó su plantilla");
                    captura.ReiniciarEnrolamiento();
                    HuellasPuestosTest.Exigir(captura.TemplateHuellaFinal == null, "repetir tras completar conservó la plantilla");
                }
            });
            HuellasPuestosTest.Probar(resultados, "con el lector cerrado, la captura lo abre fuera del hilo de la interfaz y pide la primera lectura (#85)", () =>
            {
                FingerprintManager.ResetearParaPruebas();
                FingerprintManager lector = FingerprintManager.Instance;
                using (frmDBEnrollment captura = new frmDBEnrollment())
                using (ManualResetEventSlim continuar = new ManualResetEventSlim())
                {
                    int hiloInterfaz = Thread.CurrentThread.ManagedThreadId, hiloApertura = 0, abiertos = 0;
                    lector.SeamDetectarLector = () => { hiloApertura = Thread.CurrentThread.ManagedThreadId; continuar.Wait(3000); return new Reader(); };
                    lector.SeamAbrirLector = r => { Interlocked.Increment(ref abiertos); return Constants.ResultCode.DP_SUCCESS; };
                    lector.SeamPedirMuestra = r => Constants.ResultCode.DP_SUCCESS;
                    HuellasPuestosTest.Exigir(captura.Handle != IntPtr.Zero, "sin ventana");
                    captura.ReiniciarEnrolamiento();
                    HuellasPuestosTest.Exigir(abiertos == 0 && !lector.IsOpen, "la interfaz esperó a que se abriera el lector");
                    continuar.Set();
                    System.Diagnostics.Stopwatch espera = System.Diagnostics.Stopwatch.StartNew();
                    while (lector.ModoActual != FingerprintManager.Modo.Enrolamiento && espera.ElapsedMilliseconds < 10000)
                    {
                        System.Windows.Forms.Application.DoEvents();
                        Thread.Sleep(10);
                    }
                    HuellasPuestosTest.Exigir(lector.ModoActual == FingerprintManager.Modo.Enrolamiento && lector.EstaCapturando, "no pidió la primera lectura");
                    HuellasPuestosTest.Exigir(hiloApertura != hiloInterfaz && abiertos == 1, "abrió el lector en el hilo de la interfaz");
                }
            });
            HuellasPuestosTest.Probar(resultados, "el control de acceso convierte una muestra de una petición anterior en «lectura no identificada»", () =>
            {
                HuellasPuestosTest.SdkSimulado sdk = new HuellasPuestosTest.SdkSimulado();
                using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                {
                    List<string> lecturas = new List<string>();
                    acceso.LecturaNoIdentificada += (s, e) => lecturas.Add(e.Mensaje);
                    sdk.Lector.CapturaDescartada += (EventHandler<AvisoLectorEventArgs>)Delegate.CreateDelegate(typeof(EventHandler<AvisoLectorEventArgs>), acceso,
                        typeof(UCVerifyFingerprint).GetMethod("OnCapturaDescartada", BindingFlags.Instance | BindingFlags.NonPublic));
                    sdk.Lector.IniciarVerificacion();
                    Action<CaptureResult> anterior = sdk.Retener();
                    sdk.Lector.Detener();
                    sdk.Lector.IniciarVerificacion();
                    anterior(HuellasPuestosTest.SdkSimulado.Toque());
                    sdk.EsperarLector();
                    HuellasPuestosTest.Exigir(lecturas.Count == 1 && !string.IsNullOrWhiteSpace(lecturas[0]), "la vista de acceso no se enteró (avisos " + lecturas.Count + ")");
                }
            });
            HuellasPuestosTest.Probar(resultados, "«Repetir captura» varias veces con el lector cerrado comparte una sola apertura y captura una vez (#88)", () =>
            {
                HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                using (HuellasPuestosTest.AperturaLenta apertura = new HuellasPuestosTest.AperturaLenta(sdk))
                using (frmDBEnrollment captura = AbrirCaptura())
                {
                    int turno = sdk.Lector.Turno;
                    for (int i = 0; i < 5; i++) captura.ReiniciarEnrolamiento();
                    HuellasPuestosTest.Exigir(sdk.Lector.Turno == turno + 5, "preparación: las repeticiones no empezaron un turno nuevo");
                    apertura.EsperarInicio();
                    apertura.Terminar();
                    HuellasPuestosTest.Exigir(apertura.Busquedas == 1, "buscó el lector " + apertura.Busquedas + " veces");
                    HuellasPuestosTest.Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Enrolamiento && sdk.Peticiones == 1 && sdk.Lector.Turno == turno + 6, "empezó " + (sdk.Lector.Turno - turno - 5) + " capturas");
                    sdk.CompletarIntento();
                }
            });
            HuellasPuestosTest.Probar(resultados, "«Regresar» o cerrar el alta mientras se abre el lector: ni captura ni avisa a la recepción, abra o falle (#88)", () =>
            {
                foreach (bool falla in new[] { false, true })
                foreach (bool cerrar in new[] { false, true })
                {
                    string caso = (cerrar ? "cerrar" : "Regresar") + (falla ? ", falla: " : ", abre: ");
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    if (falla) sdk.FallarAlAbrir();
                    int errores = 0;
                    sdk.Lector.ErrorLector += (s, m) => errores++;
                    using (HuellasPuestosTest.AperturaLenta apertura = new HuellasPuestosTest.AperturaLenta(sdk))
                    using (frmDBEnrollment captura = AbrirCaptura())
                    {
                        apertura.EsperarInicio();
                        // «Regresar» en FormAgregar llama a Detener y oculta el panel.
                        if (cerrar) captura.Close(); else sdk.Lector.Detener();
                        string texto = cerrar ? null : Etiqueta(captura);
                        apertura.Terminar();
                        HuellasPuestosTest.Exigir(sdk.Lector.IsOpen != falla, caso + "preparación");
                        HuellasPuestosTest.Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Ninguno && sdk.Peticiones == 0, caso + "empezó a capturar");
                        HuellasPuestosTest.Exigir(errores == 0, caso + "avisó a la recepción, que borraría la decisión de otra persona");
                        HuellasPuestosTest.Exigir(cerrar || Etiqueta(captura) == texto, caso + "escribió «" + Etiqueta(captura) + "» en el paso abandonado");
                    }
                }
            });
            HuellasPuestosTest.Probar(resultados, "si no se puede abrir el lector, el motivo se muestra en la captura que lo pidió y en ninguna otra ventana (#88)", () =>
            {
                HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                sdk.FallarAlAbrir();
                int errores = 0;
                sdk.Lector.ErrorLector += (s, m) => errores++;
                using (HuellasPuestosTest.AperturaLenta apertura = new HuellasPuestosTest.AperturaLenta(sdk))
                using (frmDBEnrollment captura = AbrirCaptura())
                {
                    apertura.Terminar();
                    HuellasPuestosTest.Exigir(Etiqueta(captura).StartsWith("Error del lector: Error al abrir lector"), "mostró «" + Etiqueta(captura) + "»");
                    HuellasPuestosTest.Exigir(errores == 0, "avisó a la recepción");
                    sdk.PermitirAbrir();
                    captura.ReiniciarEnrolamiento();
                    apertura.Terminar();
                    HuellasPuestosTest.Exigir(Etiqueta(captura).StartsWith("Coloque su dedo (1/4)"), "tras repetir mostró «" + Etiqueta(captura) + "»");
                    sdk.CompletarIntento();
                }
            });
            HuellasPuestosTest.Probar(resultados, "abrir la recepción no espera al lector; si entretanto se cierra o empieza un alta no verifica, y un fallo no borra la decisión (#88)", () =>
            {
                foreach (string caso in new[] { "abre", "se cierra", "alta", "falla" })
                {
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    if (caso == "falla") sdk.FallarAlAbrir();
                    using (HuellasPuestosTest.AperturaLenta apertura = new HuellasPuestosTest.AperturaLenta(sdk))
                    using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                    {
                        int lecturas = 0;
                        acceso.LecturaNoIdentificada += (s, m) => lecturas++;
                        System.Diagnostics.Stopwatch espera = System.Diagnostics.Stopwatch.StartNew();
                        Cargar(acceso);
                        HuellasPuestosTest.Exigir(espera.ElapsedMilliseconds < 5000 && !sdk.Lector.IsOpen, caso + ": la interfaz esperó al lector");
                        apertura.EsperarInicio();
                        if (caso == "se cierra") acceso.DetenerLector();
                        if (caso == "alta") sdk.Lector.Reservar(acceso);
                        apertura.Terminar();
                        bool verifica = sdk.Lector.ModoActual == FingerprintManager.Modo.Verificacion && sdk.Pendientes == 1;
                        HuellasPuestosTest.Exigir(verifica == (caso == "abre"), caso + ": modo " + sdk.Lector.ModoActual + ", pendientes " + sdk.Pendientes);
                        HuellasPuestosTest.Exigir(lecturas == 0, caso + ": avisó de una lectura que nadie hizo");
                        const string listo = "Coloque su dedo en el lector.";
                        if (caso != "se cierra") HuellasPuestosTest.Exigir(Etiqueta(acceso) == (caso == "falla" ? "Lector no disponible." : caso == "alta" ? "Lector en pausa." : listo), caso + ": mostró «" + Etiqueta(acceso) + "»");
                        HuellasPuestosTest.Exigir(caso == "falla" ? (acceso.UltimoFallo ?? "").StartsWith("Error al abrir lector") : acceso.UltimoFallo == null, caso + ": último fallo «" + acceso.UltimoFallo + "»");
                        if (caso == "alta")
                        {
                            sdk.Lector.Liberar(acceso);
                            sdk.Lector.IniciarVerificacion();
                            AtenderInterfaz(50);
                            HuellasPuestosTest.Exigir(Etiqueta(acceso) == listo, "al cerrar el alta mostró «" + Etiqueta(acceso) + "»");
                        }
                    }
                }
            });
            HuellasPuestosTest.Probar(resultados, "una huella que se termina de identificar con un alta abierta, o ya cerrada, no da paso a nadie (#88)", () =>
            {
                foreach (string caso in new[] { "sin alta", "alta abierta", "alta cerrada", "alta cerrada antes de identificar" })
                {
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                    {
                        int identificados = 0, lecturas = 0, turno = 0;
                        Action altaCompleta = () => { sdk.Lector.Reservar(sdk); sdk.Lector.Liberar(sdk); sdk.Lector.IniciarVerificacion(); };
                        acceso.HuellaVerificada += (s, e) => { if (e.Turno == turno) identificados++; };
                        acceso.LecturaNoIdentificada += (s, e) => { if (e.Turno == turno) lecturas++; };
                        // Suscrito antes que el control: el turno cambia entre que el lector entrega la huella y el control la recibe.
                        if (caso == "alta cerrada antes de identificar") sdk.Lector.HuellaParaVerificar += (s, e) => altaCompleta();
                        Cargar(acceso);
                        HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1, 10000), "preparación: la recepción no lee");
                        turno = sdk.Lector.Turno;
                        // El alta se abre mientras se comparan las huellas.
                        Func<Fmd, Fmd, CompareResult> comparar = BiometricCache.SeamComparador;
                        BiometricCache.SeamComparador = (a, b) =>
                        {
                            if (caso == "alta abierta") sdk.Lector.Reservar(sdk);
                            if (caso == "alta cerrada") altaCompleta();
                            return comparar(a, b);
                        };
                        sdk.Tocar();
                        bool sinAlta = caso == "sin alta";
                        HuellasPuestosTest.Exigir(identificados == (sinAlta ? 1 : 0) && lecturas == (sinAlta ? 0 : 1), caso + ": con el turno de la muestra, identificados " + identificados + ", avisos " + lecturas);
                    }
                }
            });
            HuellasPuestosTest.Probar(resultados, "«Coloque su dedo» ya encolado no se pinta si antes se abre un alta (#88)", () =>
            {
                HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                {
                    Cargar(acceso);
                    // La interfaz no atiende la cola hasta después de abrir el alta.
                    HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1, 10000), "preparación: la recepción no lee");
                    sdk.Lector.Reservar(sdk);
                    sdk.EsperarReapertura(2);
                    AtenderInterfaz(200);
                    HuellasPuestosTest.Exigir(!Etiqueta(acceso).StartsWith("Coloque"), "pidió el dedo con el alta abierta");
                    sdk.Lector.Liberar(sdk);
                    sdk.Lector.IniciarVerificacion();
                    AtenderInterfaz(200);
                    HuellasPuestosTest.Exigir(Etiqueta(acceso).StartsWith("Coloque"), "al cerrar el alta mostró «" + Etiqueta(acceso) + "»");
                }
            });
            HuellasPuestosTest.Probar(resultados, "un descarte de antes de un alta que llega con la recepción ya leyendo se notifica, pero no tapa «Coloque su dedo» (#90)", () =>
            {
                foreach (bool alta in new[] { false, true })
                foreach (bool extrae in new[] { false, true })
                {
                    string caso = (alta ? "con un alta en medio" : "sin alta") + (extrae ? ", al identificar: " : ", al extraer: ");
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                    {
                        int lecturas = 0;
                        acceso.LecturaNoIdentificada += (s, m) => lecturas++;
                        Cargar(acceso);
                        HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1, 10000), "preparación: la recepción no lee");
                        AtenderInterfaz(100);
                        Action operar = () =>
                        {
                            if (alta) { sdk.Lector.Reservar(sdk); sdk.Lector.Liberar(sdk); sdk.Lector.IniciarVerificacion(); }
                        };
                        sdk.Lector.SeamExtraerCaracteristicas = f => { if (!extrae) operar(); return extrae ? HuellasPuestosTest.Dedo(99) : null; };
                        BiometricCache.SeamComparador = (a, b) => { operar(); return new CompareResult(Constants.ResultCode.DP_SUCCESS, 0); };
                        sdk.Tocar();
                        AtenderInterfaz(100);
                        bool descartada = alta || !extrae;
                        HuellasPuestosTest.Exigir(lecturas == (descartada ? 1 : 0), caso + "avisos " + lecturas);
                        // Sin alta, el motivo del descarte sigue a la vista.
                        bool aviso = !alta && descartada;
                        HuellasPuestosTest.Exigir(Etiqueta(acceso).StartsWith(aviso ? "Error: No se pudieron extraer" : "Coloque su dedo"), caso + "mostró «" + Etiqueta(acceso) + "»");
                        HuellasPuestosTest.Exigir((acceso.UltimoFallo != null) == aviso, caso + "último fallo «" + acceso.UltimoFallo + "»");
                    }
                }
            });
            HuellasPuestosTest.Probar(resultados, "si se pierde el lector al terminar un alta cancelada, la recepción lo muestra sin sustituir una entrada manual por «no identificado» (#88)", () =>
            {
                HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                {
                    int lecturas = 0;
                    acceso.LecturaNoIdentificada += (s, m) => Interlocked.Increment(ref lecturas);
                    Cargar(acceso);
                    HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1, 10000), "preparación: la recepción no lee");
                    sdk.Lector.Reservar(sdk);
                    sdk.EsperarReapertura(2);
                    lecturas = 0;
                    sdk.Lector.IniciarEnrolamiento();
                    sdk.FallarAlAbrir();
                    sdk.Lector.Detener();
                    sdk.Lector.Liberar(sdk);
                    sdk.Lector.IniciarVerificacion();
                    // Aquí se registra la entrada manual; el SDK no contesta a la cancelación y el lector no se puede reabrir.
                    HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => !sdk.Lector.IsOpen, 10000), "preparación: el lector siguió abierto");
                    AtenderInterfaz(500);
                    HuellasPuestosTest.Exigir(lecturas == 0, "invalidó la entrada manual");
                    HuellasPuestosTest.Exigir(Etiqueta(acceso).StartsWith("Error: Error al abrir lector"), "mostró «" + Etiqueta(acceso) + "»");
                    HuellasPuestosTest.Exigir((acceso.UltimoFallo ?? "").StartsWith("Error al abrir lector"), "no dejó el motivo para el indicador de la cabecera");
                }
            });
            HuellasPuestosTest.Probar(resultados, "«Repetir captura»: si el lector no se puede reabrir, la captura muestra el motivo aunque el fallo sea del intento anterior (#88)", () =>
            {
                HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                using (frmDBEnrollment captura = AbrirCaptura())
                {
                    AtenderInterfaz(500);
                    HuellasPuestosTest.Exigir(sdk.Pendientes == 1, "preparación: no pidió la primera lectura");
                    sdk.FallarAlAbrir();
                    captura.ReiniciarEnrolamiento();
                    HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => !sdk.Lector.IsOpen, 10000), "preparación: el lector siguió abierto");
                    AtenderInterfaz(500);
                    HuellasPuestosTest.Exigir(Etiqueta(captura).StartsWith("Error del lector: Error al abrir lector"), "mostró «" + Etiqueta(captura) + "»");
                }
            });
            HuellasPuestosTest.Probar(resultados, "si el lector tarda más de 5 s en abrirse, la captura lo dice y empieza sola al abrirse, salvo que se repita, se regrese o se cierre (#96)", () =>
            {
                foreach (string caso in new[] { "espera", "repite", "regresa", "cierra", "falla" })
                {
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    if (caso == "falla") sdk.FallarAlAbrir();
                    int errores = 0;
                    sdk.Lector.ErrorLector += (s, m) => errores++;
                    using (HuellasPuestosTest.AperturaLenta apertura = new HuellasPuestosTest.AperturaLenta(sdk))
                    using (frmDBEnrollment captura = AbrirCaptura())
                    {
                        HuellasPuestosTest.Exigir(Etiqueta(captura).StartsWith("Conectando"), caso + ": al empezar mostró «" + Etiqueta(captura) + "»");
                        AtenderInterfaz(5500);
                        HuellasPuestosTest.Exigir(Etiqueta(captura).Contains("empezará sola") && !sdk.Lector.IsOpen, caso + ": esperando mostró «" + Etiqueta(captura) + "»");
                        if (caso == "repite") captura.ReiniciarEnrolamiento();
                        if (caso == "regresa") sdk.Lector.Detener();
                        if (caso == "cierra") captura.Close();
                        apertura.Terminar();
                        // Si falla, Terminar puede haber lanzado otra búsqueda al preguntar por la apertura.
                        HuellasPuestosTest.Exigir((apertura.Busquedas == 1 || caso == "falla") && errores == 0, caso + ": buscó " + apertura.Busquedas + " veces, avisos a la recepción " + errores);
                        bool captura4 = caso == "espera" || caso == "repite";
                        HuellasPuestosTest.Exigir(sdk.Peticiones == (captura4 ? 1 : 0) && sdk.Lector.ModoActual == (captura4 ? FingerprintManager.Modo.Enrolamiento : FingerprintManager.Modo.Ninguno), caso + ": peticiones " + sdk.Peticiones + ", modo " + sdk.Lector.ModoActual);
                        if (caso == "falla") HuellasPuestosTest.Exigir(Etiqueta(captura).StartsWith("Error del lector: Error al abrir lector"), caso + ": mostró «" + Etiqueta(captura) + "»");
                        if (!captura4) continue;
                        HuellasPuestosTest.Exigir(Etiqueta(captura).StartsWith("Coloque su dedo (1/4)"), caso + ": al abrirse mostró «" + Etiqueta(captura) + "»");
                        sdk.CompletarIntento();
                    }
                }
            });
            HuellasPuestosTest.Probar(resultados, "si la apertura falla después del plazo y antes de que la interfaz lo atienda, la captura muestra el error del SDK, no el del plazo (#96)", () =>
            {
                HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                sdk.FallarAlAbrir();
                Func<string, Task<string>> tarea = campo => (Task<string>)typeof(FingerprintManager).GetField(campo, BindingFlags.Instance | BindingFlags.NonPublic).GetValue(sdk.Lector);
                using (HuellasPuestosTest.AperturaLenta apertura = new HuellasPuestosTest.AperturaLenta(sdk))
                using (frmDBEnrollment captura = AbrirCaptura())
                {
                    // La interfaz no atiende su cola hasta que vence el plazo y, después, el SDK contesta.
                    Task<string> plazo = tarea("_aperturaEnCurso");
                    HuellasPuestosTest.Exigir(plazo.Wait(15000) && plazo.Result.Contains("no terminó de abrirse"), "preparación: no venció el plazo");
                    Task<string> nativa = tarea("_aperturaNativa");
                    HuellasPuestosTest.Exigir(!nativa.IsCompleted, "preparación: el SDK contestó antes del plazo");
                    apertura.Dispose();
                    HuellasPuestosTest.Exigir(nativa.Wait(10000) && nativa.Result != null, "preparación: la apertura no falló");
                    AtenderInterfaz(500);
                    HuellasPuestosTest.Exigir(Etiqueta(captura) == "Error del lector: " + nativa.Result, "mostró «" + Etiqueta(captura) + "»");
                    HuellasPuestosTest.Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Ninguno, "dejó el alta esperando una apertura que ya falló");
                }
            });
            HuellasPuestosTest.Probar(resultados, "si el SDK no responde tras desconectar el lector, la recepción dice que hay que reiniciar, no borra ninguna decisión y vuelve a leer sola si responde (#96)", () =>
            {
                foreach (string caso in new[] { "cerrar", "abrir" })
                {
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                    using (ManualResetEventSlim responder = new ManualResetEventSlim())
                    {
                        // La tarjeta de la vista de acceso: solo cambia con estos tres eventos del control y con la entrada manual.
                        string tarjeta = "";
                        acceso.HuellaVerificada += (s, e) => tarjeta = "Socio " + e.IdMiembro;
                        acceso.LecturaNoIdentificada += (s, e) => tarjeta = "No identificado";
                        acceso.IdentificacionNoDisponible += (s, e) => tarjeta = "Sin datos";
                        Cargar(acceso);
                        HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1, 10000), "preparación: la recepción no lee");
                        sdk.Tocar();
                        HuellasPuestosTest.Exigir(tarjeta == "Socio 1", caso + ": preparación: la tarjeta muestra «" + tarjeta + "»");
                        Action<Reader> cerrar = sdk.Lector.SeamCerrarLector;
                        Func<Reader, Constants.ResultCode> abrir = sdk.Lector.SeamAbrirLector;
                        if (caso == "cerrar") sdk.Lector.SeamCerrarLector = r => { responder.Wait(30000); cerrar(r); };
                        else sdk.Lector.SeamAbrirLector = r => { responder.Wait(30000); return abrir(r); };
                        sdk.Fallar(Constants.ResultCode.DP_DEVICE_FAILURE);
                        AtenderInterfaz(100);
                        HuellasPuestosTest.Exigir(tarjeta == "No identificado", caso + ": preparación: perder el lector dejó «" + tarjeta + "»");
                        // Con el lector caído, la persona siguiente entra a mano: esa decisión es la que debe seguir a la vista.
                        tarjeta = "Entrada manual";
                        VigilanteLector vigilante = new VigilanteLector();
                        for (int tic = 0; tic < 2; tic++) vigilante.Tic(true);
                        AtenderInterfaz(6000);
                        HuellasPuestosTest.Exigir(Etiqueta(acceso).Contains("cierre la aplicación") && (acceso.UltimoFallo ?? "").Contains("cierre la aplicación"), caso + ": mostró «" + Etiqueta(acceso) + "»");
                        HuellasPuestosTest.Exigir(tarjeta == "Entrada manual", caso + ": el aviso cambió la decisión a «" + tarjeta + "»");

                        responder.Set();
                        AtenderInterfaz(500);
                        for (int tic = 0; tic < 4; tic++) vigilante.Tic(true);
                        sdk.EsperarLector();
                        AtenderInterfaz(200);
                        HuellasPuestosTest.Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Verificacion && Etiqueta(acceso) == "Coloque su dedo en el lector.", caso + ": al responder mostró «" + Etiqueta(acceso) + "»");
                        HuellasPuestosTest.Exigir(tarjeta == "Entrada manual", caso + ": al volver a leer cambió la decisión a «" + tarjeta + "»");
                    }
                }
            });
            HuellasPuestosTest.Probar(resultados, "el aviso de que el SDK no responde no tapa «Coloque su dedo» si la recepción ya volvió a leer al entregarse o al pintarse (#96)", () =>
            {
                foreach (string caso in new[] { "vigilante, sin pintar", "cambio de turno, sin entregar" })
                {
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    using (UCVerifyFingerprint acceso = new UCVerifyFingerprint())
                    using (ManualResetEventSlim responder = new ManualResetEventSlim())
                    using (ManualResetEventSlim avisando = new ManualResetEventSlim())
                    using (ManualResetEventSlim leyendo = new ManualResetEventSlim())
                    using (ManualResetEventSlim entregado = new ManualResetEventSlim())
                    {
                        // Suscrito antes que el control. El aviso del cambio de turno se detiene aquí, justo antes de que el control lo reciba,
                        // hasta que la recepción vuelve a leer. Con el del vigilante ese orden no puede darse: se entrega con el candado del
                        // turno, que volver a leer necesita. Eso es lo que se comprueba.
                        object candado = typeof(FingerprintManager).GetField("_enrollFmds", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(sdk.Lector);
                        bool ordenado = false;
                        sdk.Lector.AvisoLector += (s, e) =>
                        {
                            if (!e.Mensaje.Contains("cierre la aplicación")) return;
                            avisando.Set();
                            ordenado = caso.StartsWith("vigilante") ? Monitor.IsEntered(candado) : leyendo.Wait(10000);
                        };
                        Cargar(acceso);
                        sdk.Lector.AvisoLector += (s, e) => entregado.Set();
                        HuellasPuestosTest.Exigir(SpinWait.SpinUntil(() => sdk.Pendientes == 1, 10000), "preparación: la recepción no lee");
                        AtenderInterfaz(100);
                        Action<Reader> cerrar = sdk.Lector.SeamCerrarLector;
                        sdk.Lector.SeamCerrarLector = r => { responder.Wait(30000); cerrar(r); };
                        VigilanteLector vigilante = new VigilanteLector();
                        if (caso.StartsWith("vigilante"))
                        {
                            sdk.Fallar(Constants.ResultCode.DP_DEVICE_FAILURE);
                            for (int tic = 0; tic < 2; tic++) vigilante.Tic(true);
                        }
                        else
                        {
                            sdk.Lector.Reservar(sdk);
                            sdk.Lector.Liberar(sdk);
                        }
                        AtenderInterfaz(100);

                        // Desde aquí la interfaz no atiende su cola hasta que la recepción vuelve a leer.
                        HuellasPuestosTest.Exigir(avisando.Wait(15000), caso + ": no avisó");
                        if (caso == "vigilante, sin pintar") HuellasPuestosTest.Exigir(entregado.Wait(5000), caso + ": no entregó el aviso");
                        responder.Set();
                        HuellasPuestosTest.Exigir(sdk.Lector.AbrirAsync().Wait(10000) && sdk.Lector.IsOpen, caso + ": preparación: no se abrió");
                        HuellasPuestosTest.Exigir(sdk.Lector.IniciarVerificacion(), caso + ": preparación: no volvió a leer");
                        leyendo.Set();
                        HuellasPuestosTest.Exigir(entregado.Wait(5000), caso + ": no entregó el aviso");
                        HuellasPuestosTest.Exigir(ordenado, caso + (caso.StartsWith("vigilante") ? ": se entregó sin el candado del turno" : ": preparación: el aviso no esperó a que la recepción leyera"));
                        AtenderInterfaz(200);
                        sdk.EsperarLector();
                        HuellasPuestosTest.Exigir(Etiqueta(acceso) == "Coloque su dedo en el lector." && acceso.UltimoFallo == null, caso + ": leyendo mostró «" + Etiqueta(acceso) + "», último fallo «" + acceso.UltimoFallo + "»");
                    }
                }
            });
            HuellasPuestosTest.Probar(resultados, "desechar la captura sin cerrarla mientras el lector tarda en abrirse no deja una captura para nadie, ni detiene la de otra ventana (#96)", () =>
            {
                foreach (bool reapertura in new[] { false, true })
                {
                    string caso = reapertura ? "al repetir: " : "primera apertura: ";
                    HuellasPuestosTest.SdkSimulado sdk = LectorCerrado();
                    frmDBEnrollment captura = null;
                    if (reapertura)
                    {
                        captura = AbrirCaptura();
                        AtenderInterfaz(500);
                        HuellasPuestosTest.Exigir(sdk.Pendientes == 1, caso + "preparación: no pidió la primera lectura");
                    }
                    int peticiones = sdk.Peticiones;
                    using (HuellasPuestosTest.AperturaLenta apertura = new HuellasPuestosTest.AperturaLenta(sdk))
                    {
                        if (reapertura) captura.ReiniciarEnrolamiento(); else captura = AbrirCaptura();
                        AtenderInterfaz(6000);
                        HuellasPuestosTest.Exigir(Etiqueta(captura).Contains("empezará sola"), caso + "esperando mostró «" + Etiqueta(captura) + "»");
                        captura.Dispose();
                        apertura.Terminar();
                    }
                    HuellasPuestosTest.Exigir(sdk.Lector.IsOpen && sdk.Peticiones == peticiones && sdk.Lector.ModoActual == FingerprintManager.Modo.Ninguno, caso + "pidió " + (sdk.Peticiones - peticiones) + " muestras, modo " + sdk.Lector.ModoActual);

                    using (frmDBEnrollment anterior = AbrirCaptura())
                    using (frmDBEnrollment nueva = AbrirCaptura())
                    {
                        anterior.Dispose();
                        sdk.EsperarLector();
                        HuellasPuestosTest.Exigir(sdk.Lector.ModoActual == FingerprintManager.Modo.Enrolamiento, caso + "desechar una ventana detuvo la captura de otra");
                        sdk.CompletarIntento();
                    }
                }
            });
            BiometricCache.SeamVersionHuellas = null;
            BiometricCache.SeamCargadorDatos = null;
            BiometricCache.SeamComparador = null;
            BiometricCache.Limpiar();
            FingerprintManager.ResetearParaPruebas();
            return resultados;
        }

        // SDK simulado con el lector todavía sin abrir. La caché tiene un socio cuya huella es la que entrega Tocar().
        private static HuellasPuestosTest.SdkSimulado LectorCerrado()
        {
            HuellasPuestosTest.Preparar(() => 1, () => new[] { HuellasPuestosTest.Registro(1, 99) });
            HuellasPuestosTest.SdkSimulado sdk = new HuellasPuestosTest.SdkSimulado();
            typeof(FingerprintManager).GetField("_isOpen", BindingFlags.Instance | BindingFlags.NonPublic).SetValue(sdk.Lector, false);
            return sdk;
        }

        private static frmDBEnrollment AbrirCaptura()
        {
            frmDBEnrollment captura = new frmDBEnrollment();
            Cargar(captura);
            return captura;
        }

        // Crea la ventana sin mostrarla y ejecuta su Load.
        private static void Cargar(System.Windows.Forms.Control ventana)
        {
            HuellasPuestosTest.Exigir(ventana.Handle != IntPtr.Zero, "sin ventana");
            ventana.GetType().GetMethod(ventana.GetType().Name + "_Load", BindingFlags.Instance | BindingFlags.NonPublic).Invoke(ventana, new object[] { ventana, EventArgs.Empty });
        }

        private static string Etiqueta(System.Windows.Forms.Control ventana)
        {
            return ((System.Windows.Forms.Control)ventana.GetType().GetField("lblPlaceFinger", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(ventana)).Text;
        }

        internal static void AtenderInterfaz(int ms)
        {
            System.Diagnostics.Stopwatch reloj = System.Diagnostics.Stopwatch.StartNew();
            while (reloj.ElapsedMilliseconds < ms)
            {
                System.Windows.Forms.Application.DoEvents();
                Thread.Sleep(10);
            }
        }
    }
}
'@
    $huellasHarnessPath = [System.IO.Path]::ChangeExtension($tempDll, ".HuellasPuestosTest.cs")
    [System.IO.File]::WriteAllText($huellasHarnessPath, $huellasHarnessCode, (New-Object System.Text.UTF8Encoding($false)))

    $compileArgs = @(
        "/nologo",
        "/target:library",
        "/out:$tempDll",
        "/reference:$dpurunetDllPath",
        "/reference:System.dll",
        "/reference:System.Core.dll",
        "/reference:System.Data.dll",
        "/reference:System.Configuration.dll",
        "/reference:System.Drawing.dll",
        "/reference:System.Windows.Forms.dll"
    ) + $sourceFiles + @($huellasHarnessPath)

    $compileOutput = & $cscExe $compileArgs 2>&1
    Remove-Item -LiteralPath $huellasHarnessPath -Force -ErrorAction SilentlyContinue
    $compileSucceeded = (Test-Path -LiteralPath $tempDll)

    Assert-Check "Fresh Roslyn in-memory compilation (no stale DLL fallback)" $compileSucceeded `
        $(if ($compileSucceeded) { "Freshly compiled BiometricCache, Manager & Controls from current source without stale DLL fallback" } else { "Compilation failed: $($compileOutput -join '; ')" })

    if ($compileSucceeded) {
        try {
            $rawBytes = [System.IO.File]::ReadAllBytes($tempDll)
            Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue

            [System.Reflection.Assembly]::LoadFrom($dpurunetDllPath) | Out-Null
            $bioAsm = [System.Reflection.Assembly]::Load($rawBytes)

            $cacheType = $bioAsm.GetType('BiometricApp.BiometricCache')
            $recordType = $bioAsm.GetType('BiometricApp.BiometricRecord')
            $mgrType = $bioAsm.GetType('BiometricApp.FingerprintManager')
            $ucType = $bioAsm.GetType('BiometricApp.UCVerifyFingerprint')
            $frmType = $bioAsm.GetType('BiometricApp.frmDBEnrollment')

            $limpiarMethod = $cacheType.GetMethod('Limpiar', [System.Reflection.BindingFlags]'Public,Static')
            $configurarSeamMethod = $cacheType.GetMethod('ConfigurarSeamSimulado', [System.Reflection.BindingFlags]'Public,Static')
            $crearRegistroMethod = $cacheType.GetMethod('CrearRegistroMock', [System.Reflection.BindingFlags]'Public,Static')
            $crearFmdMethod = $cacheType.GetMethod('CrearFmdMock', [System.Reflection.BindingFlags]'Public,Static')
            $cfgCargadorMethod = $cacheType.GetMethod('ConfigurarCargadorSeam', [System.Reflection.BindingFlags]'Public,Static')
            $identificarMethod = $cacheType.GetMethod('Identificar', [System.Reflection.BindingFlags]'Public,Static')
            $invalidarMethod = $cacheType.GetMethod('Invalidar', [System.Reflection.BindingFlags]'Public,Static')
            $updateMethod = $cacheType.GetMethod('ActualizarMiembroEnCache', [System.Reflection.BindingFlags]'Public,Static')
            $removeMethod = $cacheType.GetMethod('EliminarMiembroDeCache', [System.Reflection.BindingFlags]'Public,Static')
            $simularFalloMethod = $cacheType.GetMethod('SimularFalloCarga', [System.Reflection.BindingFlags]'Public,Static')

            $totalBdProp = $cacheType.GetProperty('TotalConsultasBd', [System.Reflection.BindingFlags]'Public,Static')
            $totalVerifProp = $cacheType.GetProperty('TotalVerificaciones', [System.Reflection.BindingFlags]'Public,Static')
            $necesitaRecargaProp = $cacheType.GetProperty('NecesitaRecarga', [System.Reflection.BindingFlags]'Public,Static')
            $enCooldownProp = $cacheType.GetProperty('EnCooldown', [System.Reflection.BindingFlags]'Public,Static')
            $ultimoErrorProp = $cacheType.GetProperty('UltimoErrorCarga', [System.Reflection.BindingFlags]'Public,Static')
            $seamTiempoProp = $cacheType.GetProperty('SeamTiempoActual', [System.Reflection.BindingFlags]'Public,Static')
            $seamDuranteCargaProp = $cacheType.GetProperty('SeamDuranteCarga', [System.Reflection.BindingFlags]'Public,Static')
            $totalRecargasObsoletasProp = $cacheType.GetProperty('TotalRecargasPorVersionObsoleta', [System.Reflection.BindingFlags]'Public,Static')

            $threshold = [int](0x7fffffff / 100000)

            # --- Test 7.1: 1:N Identification & Cache Hit Efficiency ---
            $limpiarMethod.Invoke($null, @())
            $configurarSeamMethod.Invoke($null, @(50))

            $rec1 = $crearRegistroMethod.Invoke($null, @([long]101, 'Carlos Gomez', 'Mensual', [DateTime]::Today.AddDays(15), [byte[]]@(1, 2, 3)))
            $rec2 = $crearRegistroMethod.Invoke($null, @([long]102, 'Ana Perez', 'Anual', [DateTime]::Today.AddMonths(6), [byte[]]@(10, 20, 30)))
            $rec3 = $crearRegistroMethod.Invoke($null, @([long]103, 'Juan Lopez', 'Sin membresía', [DateTime]::MinValue, [byte[]]@(100, 200)))

            $pTarget = [object[]]::new(1)
            $pTarget[0] = [byte[]]@(10, 99)
            $targetFmd = $crearFmdMethod.Invoke($null, $pTarget)

            $arrayRecs = [Array]::CreateInstance($recordType, 3)
            $arrayRecs.SetValue($rec1, 0)
            $arrayRecs.SetValue($rec2, 1)
            $arrayRecs.SetValue($rec3, 2)
            $pCargador = [object[]]::new(1)
            $pCargador[0] = $arrayRecs
            $cfgCargadorMethod.Invoke($null, $pCargador)

            $allMatchesOk = $true
            for ($i = 0; $i -lt 10; $i++) {
                $match = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
                if (-not $match.Exitoso -or $match.IdMiembro -ne 102 -or $match.Nombre -ne "Ana Perez") {
                    $allMatchesOk = $false
                    break
                }
            }
            Assert-Check "1:N Seam Identification accuracy" $allMatchesOk `
                $(if ($allMatchesOk) { "Identified member 102 (Ana Perez) accurately across all test iterations" } else { "Identification failed or returned incorrect member" })

            $queriesCount = $totalBdProp.GetValue($null)
            $verifCount = $totalVerifProp.GetValue($null)
            $cacheHitOptimized = ($queriesCount -eq 1 -and $verifCount -eq 10)
            Assert-Check "Cache efficiency: 1 DB load for 10 scans" $cacheHitOptimized `
                $(if ($cacheHitOptimized) { "Verified: exactly 1 data load for 10 scans (TotalConsultasBd=$queriesCount, TotalVerificaciones=$verifCount)" } else { "Unexpected counts: TotalConsultasBd=$queriesCount, TotalVerificaciones=$verifCount" })

            # --- Test 7.2: Invalidation & Demand Reload ---
            $invalidarMethod.Invoke($null, @())
            $isDirty = $necesitaRecargaProp.GetValue($null)
            Assert-Check "Invalidar marks cache dirty" $isDirty `
                $(if ($isDirty) { "BiometricCache.NecesitaRecarga is true after calling Invalidar()" } else { "Cache not marked dirty after Invalidar()" })

            $matchPostInval = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
            $queriesCountAfter = $totalBdProp.GetValue($null)
            $reloadedOnDemand = ($queriesCountAfter -eq 2 -and $matchPostInval.Exitoso)
            Assert-Check "Selective reload on demand after invalidation" $reloadedOnDemand `
                $(if ($reloadedOnDemand) { "Verified: cache reloaded on next verification after invalidation (TotalConsultasBd=$queriesCountAfter)" } else { "Did not reload: TotalConsultasBd=$queriesCountAfter" })

            # --- Test 7.3: In-Memory Copy-on-Write Update & Elimination ---
            $updateMethod.Invoke($null, @([long]102, "Ana Perez Actualizada", "VIP Platino", [DateTime]::Today.AddYears(1), $targetFmd))
            $matchUpdated = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
            $updateSuccess = ($matchUpdated.Nombre -eq "Ana Perez Actualizada" -and $matchUpdated.Membresia -eq "VIP Platino")
            Assert-Check "In-memory member update without DB query" $updateSuccess `
                $(if ($updateSuccess) { "Verified: member record updated in-memory (Nombre='Ana Perez Actualizada', Membresia='VIP Platino')" } else { "In-memory update failed" })

            $queriesCountAfterUpdate = $totalBdProp.GetValue($null)
            $zeroExtraQueries = ($queriesCountAfterUpdate -eq 2)
            Assert-Check "In-memory update performs zero SQL queries" $zeroExtraQueries `
                $(if ($zeroExtraQueries) { "Verified: in-memory update did not re-query the data layer (TotalConsultasBd=$queriesCountAfterUpdate)" } else { "Unexpected data query during in-memory update" })

            $removeMethod.Invoke($null, @([long]102))
            $matchRemoved = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
            $removeSuccess = (-not $matchRemoved.Exitoso)
            Assert-Check "In-memory member deletion" $removeSuccess `
                $(if ($removeSuccess) { "Verified: member 102 removed from cache; subsequent identification returns Exitoso=false" } else { "Member still matched after removal" })

            # --- Test 7.3b: Explicit State & Empty Snapshot Optimization (Finding 1) ---
            $limpiarMethod.Invoke($null, @())
            $estaCargadaProp = $cacheType.GetProperty('EstaCargada', [System.Reflection.BindingFlags]'Public,Static')
            $emptyCargador = [object[]]::new(1)
            $emptyCargador[0] = [Array]::CreateInstance($recordType, 0)
            $cfgCargadorMethod.Invoke($null, $emptyCargador)

            $estaCargadaBefore = $estaCargadaProp.GetValue($null)
            $matchEmpty1 = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
            $estaCargadaAfter1 = $estaCargadaProp.GetValue($null)
            $queriesCountAfter1 = $totalBdProp.GetValue($null)

            $matchEmpty2 = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
            $estaCargadaAfter2 = $estaCargadaProp.GetValue($null)
            $queriesCountAfter2 = $totalBdProp.GetValue($null)

            $emptySnapshotOptimized = (-not $estaCargadaBefore -and $estaCargadaAfter1 -and $estaCargadaAfter2 -and $queriesCountAfter1 -eq 1 -and $queriesCountAfter2 -eq 1 -and -not $matchEmpty1.Exitoso -and -not $matchEmpty2.Exitoso)
            Assert-Check "Empty snapshot explicitly marked loaded: 2 Identificar scans trigger exactly 1 DB query" $emptySnapshotOptimized `
                $(if ($emptySnapshotOptimized) { "Verified: Empty collection loaded successfully, marked EstaCargada=true, and subsequent scan executed without DB query (TotalConsultasBd=1)" } else { "Failed: queries1=$queriesCountAfter1, queries2=$queriesCountAfter2, cargada1=$estaCargadaAfter1, cargada2=$estaCargadaAfter2" })

            # --- Test 7.4: Deterministic Version Invalidation Race Test (Item 1) ---
            $limpiarMethod.Invoke($null, @())
            $configurarSeamMethod.Invoke($null, @(50))

            $arrayRecsInitial = [Array]::CreateInstance($recordType, 1)
            $arrayRecsInitial.SetValue($rec1, 0)
            $pInit = [object[]]::new(1)
            $pInit[0] = $arrayRecsInitial
            $cfgCargadorMethod.Invoke($null, $pInit)

            # Set up concurrent invalidation during loading
            $arrayRecsUpdated = [Array]::CreateInstance($recordType, 2)
            $arrayRecsUpdated.SetValue($rec1, 0)
            $arrayRecsUpdated.SetValue($rec2, 1)

            $invokedConcurrent = $false
            $seamAction = [System.Action]{
                if (-not $script:invokedConcurrent) {
                    $script:invokedConcurrent = $true
                    $pUpd = [object[]]::new(1)
                    $pUpd[0] = $arrayRecsUpdated
                    $cfgCargadorMethod.Invoke($null, $pUpd)
                    $invalidarMethod.Invoke($null, @())
                }
            }
            $seamDuranteCargaProp.SetValue($null, $seamAction)

            $cargarMethod = $cacheType.GetMethod('CargarPlantillas', [System.Reflection.BindingFlags]'Public,Static')
            $cargarMethod.Invoke($null, @($true))

            $obsoleteReloads = $totalRecargasObsoletasProp.GetValue($null)
            $cantidadFinal = $cacheType.GetProperty('CantidadPlantillas').GetValue($null)
            $isDirtyFinal = $necesitaRecargaProp.GetValue($null)

            $raceHandledCorrectly = ($obsoleteReloads -ge 1 -and $cantidadFinal -eq 2 -and -not $isDirtyFinal)
            Assert-Check "Deterministic version invalidation race handled safely" $raceHandledCorrectly `
                $(if ($raceHandledCorrectly) { "Concurrent invalidation during load was detected; stale data discarded, auto-reloaded and published versioned snapshot (CantidadPlantillas=2, Retries=$obsoleteReloads)" } else { "Race failed: Cantidad=$cantidadFinal, Retries=$obsoleteReloads, Dirty=$isDirtyFinal" })

            $seamDuranteCargaProp.SetValue($null, $null)

            # --- Test 7.5: Deterministic Load Failure & Backoff/Cooldown Test (Item 3) ---
            $limpiarMethod.Invoke($null, @())
            $baseTime = [DateTime]::UtcNow
            $seamTiempoProp.SetValue($null, [System.Func[DateTime]]{ $script:baseTime })

            # Simulate database connection failure
            $simularFalloMethod.Invoke($null, @("Conexión rechazada por SQL Server"))
            $isEnCooldown = $enCooldownProp.GetValue($null)
            $ultimoError = $ultimoErrorProp.GetValue($null)

            $failureRecorded = ($isEnCooldown -and ($ultimoError -like "*Conexión rechazada*"))
            Assert-Check "Failure enters deterministic cooldown state" $failureRecorded `
                $(if ($failureRecorded) { "BiometricCache entered cooldown and recorded error message ('$ultimoError')" } else { "Failed to enter cooldown state" })

            # Perform 5 scans during cooldown: TotalConsultasBd must NOT increase
            $queriesBeforeScans = $totalBdProp.GetValue($null)
            $allCooldownErrorsReported = $true
            for ($k = 0; $k -lt 5; $k++) {
                $scanMatch = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
                if ($scanMatch.Exitoso -or [string]::IsNullOrEmpty($scanMatch.MensajeError)) {
                    $allCooldownErrorsReported = $false
                    break
                }
            }
            $queriesAfterScans = $totalBdProp.GetValue($null)
            $zeroQueriesInCooldown = ($queriesAfterScans -eq $queriesBeforeScans -and $allCooldownErrorsReported)
            Assert-Check "Zero DB queries per scan during failure cooldown (no query loop)" $zeroQueriesInCooldown `
                $(if ($zeroQueriesInCooldown) { "Verified: 5 scans during cooldown triggered 0 DB queries (TotalConsultasBd=$queriesAfterScans, Error safely reported)" } else { "Queries increased during cooldown: before=$queriesBeforeScans, after=$queriesAfterScans" })

            # Advance deterministic time beyond cooldown (10 seconds later)
            $baseTime = $baseTime.AddSeconds(10)
            $isCooldownExpired = (-not $enCooldownProp.GetValue($null))
            Assert-Check "Cooldown expires after configured interval" $isCooldownExpired `
                $(if ($isCooldownExpired) { "Cooldown successfully expired after time elapsed" } else { "Cooldown did not expire" })

            # Setup successful loader and verify recovery
            $pRecovery = [object[]]::new(1)
            $pRecovery[0] = $arrayRecsUpdated
            $cfgCargadorMethod.Invoke($null, $pRecovery)
            $recoveryMatch = $identificarMethod.Invoke($null, @($targetFmd, $threshold))
            $recoveryOk = ($recoveryMatch.Exitoso -and $totalBdProp.GetValue($null) -eq ($queriesAfterScans + 1))
            Assert-Check "Cache resumes normal operation after cooldown expiration" $recoveryOk `
                $(if ($recoveryOk) { "Cache successfully reloaded from data source after cooldown cleared" } else { "Failed to recover after cooldown" })

            $seamTiempoProp.SetValue($null, $null)

            # --- Test 7.6: FingerprintManager.ProcesarVerificacion finally & ErrorLector Seam Test (Item 4) ---
            $resetMgrMethod = $mgrType.GetMethod('ResetearParaPruebas', [System.Reflection.BindingFlags]'Public,Static')
            $resetMgrMethod.Invoke($null, @())

            $mgrInstance = $mgrType.GetProperty('Instance').GetValue($null)
            $seamCapturaProp = $mgrType.GetProperty('SeamAlIniciarCaptura', [System.Reflection.BindingFlags]'Public,Static')

            $script:iniciarCapturaInvokedCount = 0
            $seamCapturaAction = [System.Action]{
                $script:iniciarCapturaInvokedCount++
            }
            $seamCapturaProp.SetValue($null, $seamCapturaAction)

            # Add failing subscriber to HuellaParaVerificar
            # Los argumentos de los eventos son tipos del ensamblado recién compilado: el delegado se convierte con su tipo exacto.
            $huellaHandlerType = $mgrType.GetEvent('HuellaParaVerificar').EventHandlerType
            $avisoHandlerType = $mgrType.GetEvent('ErrorLector').EventHandlerType
            $huellaEvent = $mgrType.GetEvent('HuellaParaVerificar')
            $failingHandler = {
                param($sender, $fmdArg)
                throw [System.InvalidOperationException]::new("Excepción forzada en suscriptor de prueba")
            } -as $huellaHandlerType
            $huellaEvent.AddEventHandler($mgrInstance, $failingHandler)

            # Add listener to ErrorLector
            $errorEvent = $mgrType.GetEvent('ErrorLector')
            $script:errorLectorReportedMsg = $null
            $errorListener = {
                param($sender, $msgArg)
                $script:errorLectorReportedMsg = $msgArg.Mensaje
            } -as $avisoHandlerType
            $errorEvent.AddEventHandler($mgrInstance, $errorListener)

            # Invoke ProcesarVerificacion with mock Fmd
            $pMockFmd = [object[]]::new(1)
            $pMockFmd[0] = [byte[]]@(1, 2, 3)
            $dummyFmd = $crearFmdMethod.Invoke($null, $pMockFmd)
            $procesarVerifMethod = $mgrType.GetMethod('ProcesarVerificacion', [System.Reflection.BindingFlags]'NonPublic,Public,Instance')

            $noUnhandledCrash = $true
            try {
                $pArgsVerif = [object[]]::new(3)
                $pArgsVerif[0] = $dummyFmd
                $pArgsVerif[1] = [int]$mgrType.GetProperty('Turno').GetValue($mgrInstance)
                $pArgsVerif[2] = [System.Diagnostics.Stopwatch]::GetTimestamp()
                $procesarVerifMethod.Invoke($mgrInstance, $pArgsVerif)
            } catch {
                $noUnhandledCrash = $false
            }

            $finallyExecuted = ($script:iniciarCapturaInvokedCount -ge 1)
            $errorReportedSafely = ($null -ne $script:errorLectorReportedMsg -and $script:errorLectorReportedMsg -match 'suscriptor de verificaci')

            Assert-Check "ProcesarVerificacion handles subscriber exception without crash" $noUnhandledCrash `
                $(if ($noUnhandledCrash) { "ProcesarVerificacion absorbed subscriber exception safely" } else { "Unhandled exception escaped ProcesarVerificacion" })

            Assert-Check "ProcesarVerificacion notifies ErrorLector on exception" $errorReportedSafely `
                $(if ($errorReportedSafely) { "ErrorLector was safely notified with subscriber error message" } else { "Error was swallowed silently without notifying ErrorLector" })

            Assert-Check "ProcesarVerificacion guarantees IniciarCaptura execution in finally" $finallyExecuted `
                $(if ($finallyExecuted) { "Verified: IniciarCaptura() executed in finally block despite subscriber exception" } else { "IniciarCaptura() was not executed in finally block" })

            # Reset manager
            $resetMgrMethod.Invoke($null, @())

            # --- Test 7.7: Multicast Event Isolation in FingerprintManager (Finding 2) ---
            $mgrInstance = $mgrType.GetProperty('Instance').GetValue($null)
            $seamCapturaProp.SetValue($null, $seamCapturaAction)

            $script:iniciarCapturaInvokedCount = 0
            $script:suscriptorARan = $false
            $script:suscriptorBRecibio = $false
            $script:errorSuscriptorARan = $false
            $script:errorSuscriptorBRecibio = $false

            # Suscriptor A de HuellaParaVerificar lanza excepción
            $handlerA = {
                param($sender, $fmdArg)
                $script:suscriptorARan = $true
                throw [System.InvalidOperationException]::new("Excepción forzada en Suscriptor A de HuellaParaVerificar")
            } -as $huellaHandlerType
            # Suscriptor B de HuellaParaVerificar recibe normalmente
            $handlerB = {
                param($sender, $fmdArg)
                $script:suscriptorBRecibio = ($null -ne $fmdArg.Huella)
            } -as $huellaHandlerType

            # Suscriptor A de ErrorLector lanza excepción
            $errorHandlerA = {
                param($sender, $msgArg)
                $script:errorSuscriptorARan = $true
                throw [System.InvalidOperationException]::new("Excepción forzada en Suscriptor A de ErrorLector")
            } -as $avisoHandlerType
            # Suscriptor B de ErrorLector recibe normalmente
            $errorHandlerB = {
                param($sender, $msgArg)
                $script:errorSuscriptorBRecibio = ($null -ne $msgArg -and $msgArg.Mensaje -like "*Suscriptor A*")
            } -as $avisoHandlerType

            $huellaEvent.AddEventHandler($mgrInstance, $handlerA)
            $huellaEvent.AddEventHandler($mgrInstance, $handlerB)
            $errorEvent.AddEventHandler($mgrInstance, $errorHandlerA)
            $errorEvent.AddEventHandler($mgrInstance, $errorHandlerB)

            $pArgsVerif = [object[]]::new(3)
            $pArgsVerif[0] = $dummyFmd
            $pArgsVerif[1] = [int]$mgrType.GetProperty('Turno').GetValue($mgrInstance)
            $pArgsVerif[2] = [System.Diagnostics.Stopwatch]::GetTimestamp()
            $procesarVerifMethod.Invoke($mgrInstance, $pArgsVerif)

            $multicastHuellaIsolated = ($script:suscriptorARan -and $script:suscriptorBRecibio)
            $multicastErrorIsolated = ($script:errorSuscriptorARan -and $script:errorSuscriptorBRecibio)
            $finallyRanAfterMulticast = ($script:iniciarCapturaInvokedCount -ge 1)

            Assert-Check "Multicast HuellaParaVerificar isolates throwing subscriber A and delivers to B" $multicastHuellaIsolated `
                $(if ($multicastHuellaIsolated) { "Verified: Subscriber A threw exception, but Subscriber B still received Fmd" } else { "Subscriber B was not invoked after Subscriber A threw" })

            Assert-Check "Multicast ErrorLector isolates throwing error-subscriber A and delivers to B" $multicastErrorIsolated `
                $(if ($multicastErrorIsolated) { "Verified: Error subscriber A threw exception, but Error subscriber B still received error notification" } else { "Error subscriber B was not invoked after Error subscriber A threw" })

            Assert-Check "Multicast isolation still executes IniciarCaptura in finally" $finallyRanAfterMulticast `
                $(if ($finallyRanAfterMulticast) { "Verified: IniciarCaptura() executed in finally block despite subscriber exceptions" } else { "IniciarCaptura() was not executed" })

            # Reset manager
            $resetMgrMethod.Invoke($null, @())

            # --- Test 7.8: BiometricRecord Immutability & Copy-on-Write (Finding 3) ---
            $props = $recordType.GetProperties()
            $writableProps = $props | Where-Object { $_.CanWrite -and ($null -ne $_.GetSetMethod($false)) }
            $isImmutable = ($writableProps.Count -eq 0 -and $props.Count -ge 5)
            Assert-Check "BiometricRecord is immutable with get-only properties" $isImmutable `
                $(if ($isImmutable) { "Verified: BiometricRecord has zero public setters (all $($props.Count) properties are get-only)" } else { "Found writable properties on BiometricRecord: $($writableProps.Name -join ', ')" })

            # --- Test 7.9: Deep Isolation & Snapshot Immutability Regression Test (Luna Blocker 1) ---
            $cacheType.GetMethod('ResetearCooldown', [System.Reflection.BindingFlags]'Public,Static').Invoke($null, @())
            $publicProps = $recordType.GetProperties([System.Reflection.BindingFlags]'Public,Instance')
            $hasPublicFmd = ($publicProps | Where-Object { $_.Name -eq 'TemplateFmd' -or $_.PropertyType.Name -eq 'Fmd' }).Count -gt 0
            Assert-Check "BiometricRecord does not expose TemplateFmd in public API" (-not $hasPublicFmd) `
                $(if (-not $hasPublicFmd) { "Verified: BiometricRecord has no public TemplateFmd or Fmd property (deep isolation)" } else { "BiometricRecord still exposes TemplateFmd publicly" })

            $snapshotProp = $cacheType.GetProperty('SnapshotActual', [System.Reflection.BindingFlags]'Public,Static')
            $snapshotVal = $snapshotProp.GetValue($null, $null)
            $snapshotItemType = $snapshotProp.PropertyType.GetGenericArguments()[0]
            $isMetadataDto = ($snapshotItemType.Name -eq 'BiometricRecordMetadata')
            Assert-Check "SnapshotActual returns IReadOnlyList of BiometricRecordMetadata DTO" $isMetadataDto `
                $(if ($isMetadataDto) { "Verified: SnapshotActual returns IReadOnlyList<BiometricRecordMetadata> without Fmd references" } else { "SnapshotActual does not return metadata DTO" })

            $metaProps = $snapshotItemType.GetProperties([System.Reflection.BindingFlags]'Public,Instance')
            $metaWritable = $metaProps | Where-Object { $_.CanWrite -and ($null -ne $_.GetSetMethod($false)) }
            $metaHasFmd = ($metaProps | Where-Object { $_.PropertyType.Name -eq 'Fmd' -or $_.PropertyType.Name -eq 'Byte[]' }).Count -gt 0
            $metaSafe = ($metaWritable.Count -eq 0 -and (-not $metaHasFmd) -and $metaProps.Count -ge 5)
            Assert-Check "BiometricRecordMetadata DTO is immutable without Fmd or Byte[] exposure" $metaSafe `
                $(if ($metaSafe) { "Verified: BiometricRecordMetadata has zero setters and zero Fmd/Byte[] properties" } else { "BiometricRecordMetadata exposes writable properties or Fmd" })

            $pRegMock = [object[]]::new(5)
            $pRegMock[0] = [long]201
            $pRegMock[1] = "Carlos Ruiz"
            $pRegMock[2] = "Estudiante"
            $pRegMock[3] = [DateTime]::Today.AddDays(30)
            $pRegMock[4] = [byte[]]@(77, 88, 99)
            $regMock1 = $crearRegistroMethod.Invoke($null, $pRegMock)

            $regArr = [System.Array]::CreateInstance($recordType, 1)
            $regArr.SetValue($regMock1, 0)
            $pCargador2 = [object[]]::new(1)
            $pCargador2[0] = $regArr
            $cfgCargadorMethod.Invoke($null, $pCargador2)
            $invalidarMethod.Invoke($null, @())

            $pProbe = [object[]]::new(1)
            $pProbe[0] = [byte[]]@(77, 0, 0)
            $fmdProbe = $crearFmdMethod.Invoke($null, $pProbe)

            $pIdent = [object[]]::new(2)
            $pIdent[0] = $fmdProbe
            $pIdent[1] = $threshold
            $matchBefore = $identificarMethod.Invoke($null, $pIdent)
            $matchBeforeExitoso = ($null -ne $matchBefore -and $matchBefore.Exitoso)

            $snapshotLive = $snapshotProp.GetValue($null, $null)
            $snapshotCountMatches = ($snapshotLive.Count -ge 1)
            $firstItem = $snapshotLive[0]
            $firstItemNombre = $firstItem.Nombre
            $firstItemTienePlantilla = $firstItem.TienePlantilla

            $matchAfter = $identificarMethod.Invoke($null, $pIdent)
            $snapshotTamperSafe = ($matchBeforeExitoso -and $null -ne $matchAfter -and $matchAfter.Exitoso -and $snapshotCountMatches -and $firstItemTienePlantilla)
            Assert-Check "Public snapshot regression: snapshot cannot mutate cached template or break matching" $snapshotTamperSafe `
                $(if ($snapshotTamperSafe) { "Verified: Public snapshot cannot mutate cached FMD; member 201 matches before and after snapshot acquisition" } else { "Snapshot mutation test failed" })

            # --- Test 7.10: Queued Bitmap Ownership & Early Dispose Draining (Deterministic Seams - Luna Blocker 2) ---
            # Scenario 1: UCVerifyFingerprint - Control disposed BEFORE delegate executes
            $ucInst = [System.Activator]::CreateInstance($ucType)
            $bmpMock1 = New-Object System.Drawing.Bitmap 10, 10
            $script:capturedActionUc = $null
            $seamDelegateUc = [System.Action[System.Action]]{
                param($action)
                $script:capturedActionUc = $action
            }
            $ucType.GetProperty('SeamEncolarDelegado').SetValue($ucInst, $seamDelegateUc, $null)

            $mostrarImagenUcMethod = $ucType.GetMethod('MostrarImagen', [Type[]]@([System.Drawing.Bitmap]))
            $pBmp1 = [object[]]::new(1)
            $pBmp1[0] = $bmpMock1.PSObject.BaseObject
            $mostrarImagenUcMethod.Invoke($ucInst, $pBmp1)

            $pendingBeforeDisposeUc = [int]$ucType.GetProperty('CantidadBitmapsPendientes').GetValue($ucInst, $null)

            $ucDisposeMethod = $ucType.GetMethod('Dispose', [System.Reflection.BindingFlags]'NonPublic,Public,Instance', $null, @([bool]), $null)
            $pDisp = [object[]]::new(1)
            $pDisp[0] = $true
            $ucDisposeMethod.Invoke($ucInst, $pDisp)

            $pendingAfterDisposeUc = [int]$ucType.GetProperty('CantidadBitmapsPendientes').GetValue($ucInst, $null)

            $bmp1Disposed = $false
            try {
                $bmpMock1.GetHbitmap() | Out-Null
            } catch {
                $bmp1Disposed = $true
            }

            $lateExecutionSafeUc = $true
            try {
                if ($script:capturedActionUc) {
                    $script:capturedActionUc.Invoke()
                }
            } catch {
                $lateExecutionSafeUc = $false
            }

            $ucEarlyDisposePassed = ($pendingBeforeDisposeUc -eq 1 -and $pendingAfterDisposeUc -eq 0 -and $bmp1Disposed -and $lateExecutionSafeUc)
            Assert-Check "UCVerifyFingerprint drains pending bitmap on early Dispose without leak or double-dispose" $ucEarlyDisposePassed `
                $(if ($ucEarlyDisposePassed) { "Verified: Pending bitmap (1) was drained on early Dispose (0), disposed, and late delegate execution was safe" } else { "UCVerifyFingerprint early dispose failed: pendingBefore=$pendingBeforeDisposeUc, pendingAfter=$pendingAfterDisposeUc, disposed=$bmp1Disposed, safe=$lateExecutionSafeUc" })

            # Scenario 2: frmDBEnrollment - Delegate executes normally in finally
            $frmInst = [System.Activator]::CreateInstance($frmType)
            $bmpMock2 = New-Object System.Drawing.Bitmap 12, 12
            $script:capturedActionFrm = $null
            $seamDelegateFrm = [System.Action[System.Action]]{
                param($action)
                $script:capturedActionFrm = $action
            }
            $frmType.GetProperty('SeamEncolarDelegado').SetValue($frmInst, $seamDelegateFrm, $null)

            $mostrarImagenFrmMethod = $frmType.GetMethod('MostrarImagen', [Type[]]@([System.Drawing.Bitmap]))
            $pBmp2 = [object[]]::new(1)
            $pBmp2[0] = $bmpMock2.PSObject.BaseObject
            $mostrarImagenFrmMethod.Invoke($frmInst, $pBmp2)

            $pendingBeforeExecFrm = [int]$frmType.GetProperty('CantidadBitmapsPendientes').GetValue($frmInst, $null)
            if ($script:capturedActionFrm) {
                $script:capturedActionFrm.Invoke()
            }
            $pendingAfterExecFrm = [int]$frmType.GetProperty('CantidadBitmapsPendientes').GetValue($frmInst, $null)

            $frmDisposeMethod = $frmType.GetMethod('Dispose', [System.Reflection.BindingFlags]'NonPublic,Public,Instance', $null, @([bool]), $null)
            $frmDisposeMethod.Invoke($frmInst, $pDisp)

            $frmNormalLifecyclePassed = ($pendingBeforeExecFrm -eq 1 -and $pendingAfterExecFrm -eq 0)
            Assert-Check "frmDBEnrollment delegate removes pending bitmap in finally with safe lifecycle" $frmNormalLifecyclePassed `
                $(if ($frmNormalLifecyclePassed) { "Verified: frmDBEnrollment enqueued bitmap (1), delegate removed it in finally (0), and form disposed cleanly" } else { "frmDBEnrollment normal lifecycle test failed" })

            # Scenario 3: Interleaving / Concurrency Race Regression Seam
            # Verify that between Remove(bmp) and PictureBox assignment, Drenar cannot interleave
            # because the critical section actively holds BitmapsPendientesLock.
            $ucInst3 = [System.Activator]::CreateInstance($ucType)
            $bmpMock3 = New-Object System.Drawing.Bitmap 14, 14
            $script:capturedActionRace = $null
            $seamDelegateRace = [System.Action[System.Action]]{
                param($action)
                $script:capturedActionRace = $action
            }
            $ucType.GetProperty('SeamEncolarDelegado').SetValue($ucInst3, $seamDelegateRace, $null)

            $script:seamRan = $false
            $script:lockHeldInSeam = $false
            $script:drenarBlockedDuringSeam = $false
            $syncLock = $ucType.GetProperty('BitmapsPendientesLock').GetValue($ucInst3, $null)

            $seamAntesDeAsignar = [System.Action]{
                $script:seamRan = $true
                # 1. Assert lock is actively held by the delegate thread
                $script:lockHeldInSeam = [System.Threading.Monitor]::IsEntered($syncLock)

                # 2. Assert concurrent thread attempting Drenar cannot acquire lock and cannot interleave
                $script:drenarBlockedDuringSeam = [bool]$ucType.GetMethod('ProbarExclusionConcurrenteDrenar').Invoke($ucInst3, @())
            }
            $ucType.GetProperty('SeamAntesDeAsignar').SetValue($ucInst3, $seamAntesDeAsignar, $null)

            $pBmp3 = [object[]]::new(1)
            $pBmp3[0] = $bmpMock3.PSObject.BaseObject
            $mostrarImagenUcMethod.Invoke($ucInst3, $pBmp3)

            if ($script:capturedActionRace) {
                $script:capturedActionRace.Invoke()
            }

            $ucDisposeMethod.Invoke($ucInst3, $pDisp)

            $raceSeamPassed = ($script:seamRan -and $script:lockHeldInSeam -and $script:drenarBlockedDuringSeam)
            Assert-Check "Shared critical section prevents Drenar intercalation between Remove and assignment" $raceSeamPassed `
                $(if ($raceSeamPassed) { "Verified: Seam confirmed shared lock is held between Remove and assignment; concurrent thread cannot interleave Drenar" } else { "Interleaving regression failed: seamRan=$script:seamRan, lockHeld=$script:lockHeldInSeam, blocked=$script:drenarBlockedDuringSeam" })

            # Scenario 4: Disposed check within critical section disposes bitmap without assignment
            $frmInst4 = [System.Activator]::CreateInstance($frmType)
            $bmpMock4 = New-Object System.Drawing.Bitmap 16, 16
            $script:capturedActionRaceFrm = $null
            $seamDelegateRaceFrm = [System.Action[System.Action]]{
                param($action)
                $script:capturedActionRaceFrm = $action
            }
            $frmType.GetProperty('SeamEncolarDelegado').SetValue($frmInst4, $seamDelegateRaceFrm, $null)

            $script:disposedInSeam = $false
            $seamAntesDeAsignarFrm = [System.Action]{
                # Simulate control being disposed while in critical section before assignment
                $frmDisposeMethod.Invoke($frmInst4, $pDisp)
                $script:disposedInSeam = $true
            }
            $frmType.GetProperty('SeamAntesDeAsignar').SetValue($frmInst4, $seamAntesDeAsignarFrm, $null)

            $pBmp4 = [object[]]::new(1)
            $pBmp4[0] = $bmpMock4.PSObject.BaseObject
            $mostrarImagenFrmMethod.Invoke($frmInst4, $pBmp4)

            if ($script:capturedActionRaceFrm) {
                $script:capturedActionRaceFrm.Invoke()
            }

            $bmp4Disposed = $false
            try {
                $bmpMock4.GetHbitmap() | Out-Null
            } catch {
                $bmp4Disposed = $true
            }

            $lateDisposedSeamPassed = ($script:disposedInSeam -and $bmp4Disposed)
            Assert-Check "Delegate disposes bitmap within critical section if control is disposed and avoids assignment" $lateDisposedSeamPassed `
                $(if ($lateDisposedSeamPassed) { "Verified: Delegate safely detected disposed control in critical section, disposed bitmap immediately, and prevented assignment" } else { "Disposed critical section check failed: disposedInSeam=$script:disposedInSeam, bmp4Disposed=$bmp4Disposed" })


            # --- Huellas entre puestos, huella repetida e intento de captura (#81) ---
            $huellasResultados = @($bioAsm.GetType('BiometricApp.Tests.HuellasPuestosTest').GetMethod('Ejecutar').Invoke($null, @())) +
                @($bioAsm.GetType('BiometricApp.Tests.CapturaRepetidaTest').GetMethod('Ejecutar').Invoke($null, @()))
            foreach ($r in $huellasResultados) {
                Assert-Check "Huellas (#81): $($r.Key)" ($null -eq $r.Value) $(if ($null -eq $r.Value) { "OK" } else { $r.Value })
            }
            Assert-Check "Huellas (#81): se ejecutaron los 57 escenarios" ($huellasResultados.Count -eq 57) "$($huellasResultados.Count) escenarios"

            # Clean up cache state
            $limpiarMethod.Invoke($null, @())

        } catch {
            Assert-Check "Seam Unit Tests Execution" $false "Exception during seam execution: $($_.Exception.Message)`n$($_.Exception.StackTrace)"
        }
    }
}

# ---------------------------------------------------------
# Summary
# ---------------------------------------------------------
Write-Host "`n====================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Phase 3 Validation: ALL CHECKS PASSED ($failedChecks failures)" -ForegroundColor Green
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Phase 3 Validation: $failedChecks CHECK(S) FAILED" -ForegroundColor Red
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 1
}
