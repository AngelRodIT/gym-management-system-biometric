[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$DatabaseName = "",
    [switch]$RequireSql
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

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Pruebas Automatizadas: Alta y Edición de Socios (Issue #4)" -ForegroundColor Cyan
Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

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
# 1. Validación estática de FormAgregar, FormEditar y capa Core
# ---------------------------------------------------------
Write-Host "`n--- Sección 1: Contratos estáticos de UI y Core ---" -ForegroundColor Yellow

$miembrosAgregarPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_agregar.cs"
$miembrosConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"
$limpiezaPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\LimpiezaSocios.cs"
$vigenciaPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\VigenciaCalculador.cs"
$notificadorPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\NotificadorCambioMiembro.cs"
$formAgregarCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\FormAgregar.cs"
$formAgregarDesignerPath = Join-Path $RepoRoot "Sistema_Gimnasio\FormAgregar.Designer.cs"
$formEditarCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\FormEditar.cs"
$formEditarDesignerPath = Join-Path $RepoRoot "Sistema_Gimnasio\FormEditar.Designer.cs"

$allFilesExist = (Test-Path -LiteralPath $miembrosAgregarPath) -and
                 (Test-Path -LiteralPath $miembrosConexionPath) -and
                 (Test-Path -LiteralPath $vigenciaPath) -and
                 (Test-Path -LiteralPath $notificadorPath) -and
                 (Test-Path -LiteralPath $formAgregarCsPath) -and
                 (Test-Path -LiteralPath $formAgregarDesignerPath) -and
                 (Test-Path -LiteralPath $formEditarCsPath) -and
                 (Test-Path -LiteralPath $formEditarDesignerPath)

Assert-Check "Archivos de alta y edición de socios presentes" $allFilesExist `
    $(if ($allFilesExist) { "Todos los archivos esperados de Core y WinForms existen" } else { "Falta alguno de los archivos esperados de socios" })

if ($allFilesExist) {
    $agregarCoreText = Get-Content -LiteralPath $miembrosAgregarPath -Raw
    $conexionCoreText = Get-Content -LiteralPath $miembrosConexionPath -Raw
    $formAgregarCsText = Get-Content -LiteralPath $formAgregarCsPath -Raw
    $formAgregarDesText = Get-Content -LiteralPath $formAgregarDesignerPath -Raw
    $formEditarCsText = Get-Content -LiteralPath $formEditarCsPath -Raw
    $formEditarDesText = Get-Content -LiteralPath $formEditarDesignerPath -Raw

    $noDirectAgeParse = (-not ($formAgregarCsText -match 'Convert\.ToInt32\s*\(|int\.Parse\s*\(')) -and
                        (-not ($formEditarCsText -match 'Convert\.ToInt32\s*\(|int\.Parse\s*\('))
    Assert-Check "FormAgregar y FormEditar sin Convert.ToInt32 ni int.Parse directos" $noDirectAgeParse `
        $(if ($noDirectAgeParse) { "Ambos formularios delegan la conversión de edad al validador compartido" } else { "Se detectó Convert.ToInt32 o int.Parse directo en FormAgregar/FormEditar" })

    $noHardcodedAddress = -not ($formAgregarDesText -match 'Genova entre Camelias')
    Assert-Check "FormAgregar.Designer sin dirección hardcodeada" $noHardcodedAddress `
        $(if ($noHardcodedAddress) { "DireccionText inicia vacío sin dirección hardcodeada" } else { "DireccionText conserva una dirección hardcodeada en Designer" })

    $sharedRulesInForms = ($formAgregarCsText -match 'MiembrosValidador\.ValidarDatosPersonales') -and
                          ($formAgregarCsText -match 'MiembrosRegistroServicio') -and
                          ($formEditarCsText -match 'MiembrosValidador\.ValidarDatosEdicion') -and
                          ($formEditarCsText -match 'MiembroDatosOriginales') -and
                          ($formEditarCsText -match 'MiembrosRegistroServicio')
    Assert-Check "FormAgregar y FormEditar comparten MiembrosValidador (y edición diferencial)" $sharedRulesInForms `
        $(if ($sharedRulesInForms) { "Alta valida con MiembrosValidador y edición valida solo campos modificados respecto a MiembroDatosOriginales" } else { "Falta cableado de MiembrosValidador/MiembroDatosOriginales en FormAgregar o FormEditar" })

    $recaptureOk = ($formAgregarDesText -match 'RecapturarHuellaBut') -and
                   ($formAgregarCsText -match 'RecapturarHuellaBut_Click') -and
                   ($formAgregarCsText -match 'internal\s+void\s+RecapturarHuella\s*\(\)') -and
                   ($formAgregarCsText -match 'Huella\.ReiniciarEnrolamiento\(\)')
    Assert-Check "FormAgregar ofrece recaptura explícita de huella sin cerrar el alta" $recaptureOk `
        $(if ($recaptureOk) { "RecapturarHuellaBut descarta plantilla en memoria y reinicia enrolamiento conservando los datos capturados" } else { "Falta vía explícita de recaptura de huella en FormAgregar" })

    $noSimilarityHeuristic = -not (($agregarCoreText + "`n" + $conexionCoreText) -match 'BuscarMiembroPorIntento|RecuperadoDeIntentoPrevio')
    Assert-Check "Sin heurística de recuperación automática por similitud en Core" $noSimilarityHeuristic `
        $(if ($noSimilarityHeuristic) { "BuscarMiembroPorIntento y RecuperadoDeIntentoPrevio eliminados; el reintento no consulta por similitud" } else { "Aún existen restos de la heurística de similitud en Core" })

    $explicitWarningPresent = ($agregarCoreText -match 'No se pudo confirmar el guardado\. Verifique en el listado de socios si ya existe antes de reintentar\.') -and
                              ($formAgregarCsText -match 'MensajeFalloConfirmacionAlta')
    Assert-Check "Aviso claro ante fallo ambiguo de guardado presente" $explicitWarningPresent `
        $(if ($explicitWarningPresent) { "Se informa al operador que verifique en el listado de socios antes de reintentar" } else { "Falta el mensaje de advertencia esperado ante fallo de confirmación" })

    $inlineControlsAgregar = ($formAgregarDesText -match 'lblErrorNombre') -and
                             ($formAgregarDesText -match 'lblErrorTelefono') -and
                             ($formAgregarDesText -match 'lblErrorDireccion') -and
                             ($formAgregarDesText -match 'lblErrorEdad') -and
                             ($formAgregarDesText -match 'panelEstadoGuardado') -and
                             ($formAgregarDesText -match 'ReintentarBut')
    Assert-Check "FormAgregar define ayuda inline por campo y botón Reintentar" $inlineControlsAgregar `
        $(if ($inlineControlsAgregar) { "FormAgregar.Designer define etiquetas de error por campo, banner de estado y ReintentarBut" } else { "Faltan controles inline de error o reintento en FormAgregar.Designer" })

    $inlineControlsEditar = ($formEditarDesText -match 'lblErrorNombre') -and
                            ($formEditarDesText -match 'lblErrorTelefono') -and
                            ($formEditarDesText -match 'lblErrorDireccion') -and
                            ($formEditarDesText -match 'lblErrorEdad') -and
                            ($formEditarDesText -match 'panelEstadoGuardado') -and
                            ($formEditarDesText -match 'ReintentarBut')
    Assert-Check "FormEditar define ayuda inline por campo y botón Reintentar" $inlineControlsEditar `
        $(if ($inlineControlsEditar) { "FormEditar.Designer define etiquetas de error por campo, banner de estado y ReintentarBut" } else { "Faltan controles inline de error o reintento en FormEditar.Designer" })

    $cacheInvalidationOk = ($formAgregarCsText -match 'BiometricCache\.Invalidar\(\)') -and
                           ($formEditarCsText -match 'BiometricCache\.Invalidar\(\)')
    Assert-Check "FormAgregar y FormEditar invalidan BiometricCache tras confirmar" $cacheInvalidationOk `
        $(if ($cacheInvalidationOk) { "Ambos formularios invalidan la caché biométrica al confirmar cambios" } else { "Falta BiometricCache.Invalidar() en alguno de los formularios" })

    $noUiOrBiometricInCore = -not (($agregarCoreText + "`n" + $conexionCoreText) -match '\bMessageBox\b|System\.Windows\.Forms|BiometricApp|BiometricCache')
    Assert-Check "Core de socios desacoplado de UI y BiometricApp" $noUiOrBiometricInCore `
        $(if ($noUiOrBiometricInCore) { "Miembros_agregar.cs y Miembros_Conexion.cs no referencian WinForms, MessageBox ni BiometricApp" } else { "Se detectó referencia prohibida a UI o BiometricApp en Core" })

    $conexionHardened = ($conexionCoreText -match ':\s*IRepositorioMiembros') -and
                        ($conexionCoreText -match 'MiembrosValidador\.ValidarEntidadParaAlta') -and
                        ($conexionCoreText -match 'MiembrosValidador\.ValidarEntidadParaEdicion') -and
                        ($conexionCoreText -match 'ActualizarMiembroCampos') -and
                        ($conexionCoreText -match 'SCOPE_IDENTITY\(\)') -and
                        ($conexionCoreText -match 'SqlDbType\.NVarChar') -and
                        ($conexionCoreText -match 'NotificadorCambioMiembro\.Notificar\(\)')
    Assert-Check "Miembros_Conexion soporta edición parcial, parámetros tipados y SCOPE_IDENTITY" $conexionHardened `
        $(if ($conexionHardened) { "Miembros_Conexion implementa IRepositorioMiembros con validación previa y parámetros tipados" } else { "Falta alguna salvaguarda o método en Miembros_Conexion.cs" })

    # Huella de un socio existente (#81). El comportamiento contra SQL se prueba en test-operadores-auditoria.ps1.
    $formHuellaText = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\FormHuella.cs") -Raw -Encoding UTF8
    $miembrosViewCsText = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml.cs") -Raw -Encoding UTF8
    $huellaUiOk = ($miembrosViewCsText -match 'btnHuellaFicha_Click[\s\S]{0,300}Autorizacion\.Exigir\(PermisoOperacion\.EditarSocio') -and
                  ($miembrosViewCsText -match 'MessageBoxResult\.No\)\s*!=\s*MessageBoxResult\.Yes') -and
                  ($formHuellaText -match 'new frmDBEnrollment') -and
                  ($formHuellaText -match 'catch \(HuellaCambioException ex\)[\s\S]{0,250}PreguntarReemplazo\(\)') -and
                  ($formHuellaText -match 'GuardadoHuella\.Guardar\(plantilla, _idMiembro') -and ($formAgregarCsText -match 'GuardadoHuella\.Guardar\(plantilla, null') -and
                  ($formHuellaText -match 'BiometricCache\.Invalidar\(\)') -and
                  ($formHuellaText -match 'RegistroFormulariosAbiertos\.Registrar\(this\)')
    Assert-Check "La ficha registra o reemplaza la huella de un socio existente con la captura del alta (#81)" $huellaUiOk `
        $(if ($huellaUiOk) { "Exige EditarSocio, confirma el reemplazo (No por defecto), reutiliza frmDBEnrollment, invalida la caché y se cierra al bloquear la sesión" } else { "Falta permiso, confirmación, captura compartida, caché o registro del formulario" })
}

# ---------------------------------------------------------
# 2. Pruebas unitarias y seams compiladas en fresco vía csc.exe
# ---------------------------------------------------------
Write-Host "`n--- Sección 2: Pruebas unitarias y seams de validación/alta/edición ---" -ForegroundColor Yellow

function Find-RoslynCsc {
    if (-not [string]::IsNullOrWhiteSpace($env:ROSLYN_CSC_PATH) -and (Test-Path -LiteralPath $env:ROSLYN_CSC_PATH)) {
        return $env:ROSLYN_CSC_PATH
    }

    $vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vsWhere) {
        $installPaths = & $vsWhere -all -products * -requires Microsoft.Component.MSBuild -property installationPath 2>$null
        foreach ($path in $installPaths) {
            if ([string]::IsNullOrWhiteSpace($path)) { continue }
            $candidate = Join-Path $path "MSBuild\Current\Bin\Roslyn\csc.exe"
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }

    $candidates = @(
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe"
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    $cmd = Get-Command "csc.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

$cscExe = Find-RoslynCsc
$compiledAssembly = $null

if (-not $cscExe) {
    Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
} else {
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("SociosTests_" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $harnessPath = Join-Path $tempDir "SociosTestHarness.cs"
    $tempDll = Join-Path $tempDir "SociosTests.dll"

    $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.IO;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public sealed class RepositorioMiembrosFalso : IRepositorioMiembros
    {
        private long _siguienteId = 1;
        public int IntentosInsertar { get; private set; }
        public int IntentosActualizar { get; private set; }
        public int IntentosActualizarParcial { get; private set; }
        public List<Miembros_agregar> Insertados { get; } = new List<Miembros_agregar>();
        public List<Miembros_agregar> Actualizados { get; } = new List<Miembros_agregar>();
        public List<MiembroEdicionSolicitud> ActualizacionesParciales { get; } = new List<MiembroEdicionSolicitud>();
        public Exception ErrorEnInsertar { get; set; }
        public Exception ErrorEnActualizar { get; set; }

        public void InsertarMiembro(Miembros_agregar miembro)
        {
            IntentosInsertar++;
            if (ErrorEnInsertar != null)
            {
                throw ErrorEnInsertar;
            }

            long idPersistido = _siguienteId++;
            miembro.id = idPersistido;
            Insertados.Add(miembro);
        }

        public void ActualizarMiembro(Miembros_agregar miembro)
        {
            IntentosActualizar++;
            if (ErrorEnActualizar != null)
            {
                throw ErrorEnActualizar;
            }

            Actualizados.Add(miembro);
        }

        public void ActualizarMiembroCampos(MiembroEdicionSolicitud solicitud)
        {
            IntentosActualizarParcial++;
            if (ErrorEnActualizar != null)
            {
                throw ErrorEnActualizar;
            }

            ActualizacionesParciales.Add(solicitud);
        }
    }

    public static class SociosSuiteRunner
    {
        private const string NombreValido = "Socio Sintético 01";
        private const string TelefonoValido = "555.010.2030";
        private const string DireccionValida = "Calle Sintética 123, Col. Prueba";
        private const string EdadValida = "28";

        public static List<string> EjecutarPruebasUnitarias()
        {
            OperadorAutenticado recepPrueba = new OperadorAutenticado(
                1L,
                "recep.socios.test",
                "Recepcion Pruebas Socios",
                RolOperador.Recepcion,
                DateTime.UtcNow);
            using (SesionOperador.UsarContextoTemporal(recepPrueba))
            {
                return EjecutarPruebasUnitariasInterno();
            }
        }

        private static List<string> EjecutarPruebasUnitariasInterno()
        {
            List<string> fallos = new List<string>();
            DateTime fechaFija = new DateTime(2026, 7, 23, 10, 30, 15);

            // 1. Edad vacía, con letras/decimales y fuera de rango (tanto en alta como en edición)
            VerificarRechazoEnAmbos(fallos, "Edad vacía", NombreValido, TelefonoValido, DireccionValida, "", exigirEdad: true);
            VerificarRechazoEnAmbos(fallos, "Edad solo espacios", NombreValido, TelefonoValido, DireccionValida, "   ", exigirEdad: true);

            string[] edadesConLetrasOFormato = new[] { "abc", "25a", "25.5", "2 5", "+25", "-", "veinte", "25 años" };
            foreach (string edadInvalida in edadesConLetrasOFormato)
            {
                VerificarRechazoEnAmbos(fallos, "Edad formato inválido (" + edadInvalida + ")", NombreValido, TelefonoValido, DireccionValida, edadInvalida, exigirEdad: true, textoEsperadoEnEdad: "entero");
            }

            string[] edadesFueraDeRango = new[] { "-5", "0", "9", "111", "999", "999999999999" };
            foreach (string edadFuera in edadesFueraDeRango)
            {
                VerificarRechazoEnAmbos(fallos, "Edad fuera de rango (" + edadFuera + ")", NombreValido, TelefonoValido, DireccionValida, edadFuera, exigirEdad: true, textoEsperadoEnEdad: "entre 10 y 110");
            }

            // 2. Edades en límites válidos y teléfonos aceptados previamente (incluyendo puntos como 555.010.2030)
            foreach (string edadOk in new[] { "10", "28", "110" })
            {
                MiembrosValidacionResultado resEdad = MiembrosValidador.ValidarDatosPersonales(NombreValido, TelefonoValido, DireccionValida, edadOk);
                if (!resEdad.EsValido || !resEdad.EdadValidada.HasValue)
                {
                    fallos.Add("Edad válida límite (" + edadOk + ") fue rechazada inesperadamente.");
                }
            }

            foreach (string telOk in new[] { "555.010.2030", "555-010-2030", "+52 (55) 1234-5678", "Ext 1234", "5550102" })
            {
                MiembrosValidacionResultado resTel = MiembrosValidador.ValidarDatosPersonales(NombreValido, telOk, "S/N", "28");
                if (!resTel.EsValido)
                {
                    fallos.Add("Teléfono admitido previamente (" + telOk + ") fue rechazado: " + resTel.ResumenErrores);
                }
            }

            // 3. Reglas de longitud y obligatoriedad del esquema (alta y edición idénticas al modificar)
            VerificarRechazoEnAmbos(fallos, "Nombre vacío", "   ", TelefonoValido, DireccionValida, EdadValida, exigirNombre: true);
            VerificarRechazoEnAmbos(fallos, "Nombre > 100 chars", new string('A', 101), TelefonoValido, DireccionValida, EdadValida, exigirNombre: true);
            VerificarRechazoEnAmbos(fallos, "Nombre con salto de línea", "Socio\nPrueba", TelefonoValido, DireccionValida, EdadValida, exigirNombre: true);

            VerificarRechazoEnAmbos(fallos, "Teléfono vacío", NombreValido, "", DireccionValida, EdadValida, exigirTelefono: true);
            VerificarRechazoEnAmbos(fallos, "Teléfono > 20 chars", NombreValido, "555.123.4567.89012345", DireccionValida, EdadValida, exigirTelefono: true);
            VerificarRechazoEnAmbos(fallos, "Teléfono con salto de línea", NombreValido, "555\n010", DireccionValida, EdadValida, exigirTelefono: true);

            VerificarRechazoEnAmbos(fallos, "Dirección vacía", NombreValido, TelefonoValido, "   ", EdadValida, exigirDireccion: true);
            VerificarRechazoEnAmbos(fallos, "Dirección > 200 chars", NombreValido, TelefonoValido, new string('D', 201), EdadValida, exigirDireccion: true);
            VerificarRechazoEnAmbos(fallos, "Dirección con tab", NombreValido, TelefonoValido, "Calle\tPrueba 123", EdadValida, exigirDireccion: true);

            // 4. Límites exactos de longitud aceptados (Nombre=100, Teléfono=20, Dirección=200)
            {
                MiembrosValidacionResultado resMax = MiembrosValidador.ValidarDatosPersonales(
                    new string('N', 100),
                    "555.010.2030 ext 999",
                    new string('C', 200),
                    "45");
                if (!resMax.EsValido)
                {
                    fallos.Add("Longitudes máximas exactas (100/20/200) fueron rechazadas: " + resMax.ResumenErrores);
                }
            }

            // 5. Edición diferencial: datos históricos sin cambios no bloquean y revertir tras fallo ambiguo SÍ reenvía
            {
                RepositorioMiembrosFalso repo = new RepositorioMiembrosFalso();
                MiembrosRegistroServicio svc = new MiembrosRegistroServicio(repo, () => fechaFija);

                MiembroDatosOriginales originalesHistoricos = new MiembroDatosOriginales(
                    "Socio Histórico 01",
                    "555.010.2030",
                    "Dirección Antigua 10",
                    "",
                    null);

                // 5a. Modificar solo dirección sobre registro histórico con edad NULL
                MiembroGuardadoResultado resEditSoloDir = svc.GuardarEdicion(
                    15,
                    "Socio Histórico 01",
                    "555.010.2030",
                    "Calle Corregida 456",
                    "",
                    originalesHistoricos);

                if (!resEditSoloDir.Exito || !resEditSoloDir.PersistenciaEjecutada ||
                    repo.IntentosActualizarParcial != 1 || repo.ActualizacionesParciales.Count != 1 ||
                    !repo.ActualizacionesParciales[0].ActualizarDireccion ||
                    repo.ActualizacionesParciales[0].ActualizarTelefono ||
                    repo.ActualizacionesParciales[0].ActualizarNombre ||
                    repo.ActualizacionesParciales[0].ActualizarEdad ||
                    repo.ActualizacionesParciales[0].Direccion != "Calle Corregida 456")
                {
                    fallos.Add("Edición diferencial falló al actualizar únicamente la dirección de un registro histórico.");
                }

                // 5b. Si un guardado falla ambiguamente y el operador devuelve el campo a su valor original,
                // NO debe declarar 'No se detectaron cambios'; debe reenviar explícitamente el campo.
                MiembrosRegistroServicio svcAmbiguo = new MiembrosRegistroServicio(repo, () => fechaFija);
                repo.ErrorEnActualizar = new IOException("Corte simulado tras UPDATE");

                MiembroGuardadoResultado resEditFallido = svcAmbiguo.GuardarEdicion(
                    15,
                    "Socio Histórico 01",
                    "555.010.2030",
                    "Calle Temporal 999",
                    "",
                    originalesHistoricos);

                if (resEditFallido.Exito || !resEditFallido.PermitirReintento || !resEditFallido.ConservarFormulario)
                {
                    fallos.Add("Fallo ambiguo en edición no conservó cambios ni habilitó reintento.");
                }

                repo.ErrorEnActualizar = null;
                MiembroGuardadoResultado resRevertido = svcAmbiguo.GuardarEdicion(
                    15,
                    "Socio Histórico 01",
                    "555.010.2030",
                    "Dirección Antigua 10",
                    "",
                    originalesHistoricos);

                if (!resRevertido.Exito || !resRevertido.PersistenciaEjecutada ||
                    resRevertido.MensajeConfirmacion.IndexOf("No se detectaron cambios", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    repo.ActualizacionesParciales.Count != 2 ||
                    !repo.ActualizacionesParciales[1].ActualizarDireccion ||
                    repo.ActualizacionesParciales[1].Direccion != "Dirección Antigua 10" ||
                    repo.ActualizacionesParciales[1].ActualizarEdad ||
                    repo.ActualizacionesParciales[1].ActualizarTelefono)
                {
                    fallos.Add("Revertir un campo a su valor original tras fallo ambiguo devolvió 'No se detectaron cambios' o no reenvió el UPDATE.");
                }

                // 5c. Tras confirmar el guardado anterior, guardar sin cambios ya puede omitir SQL
                MiembroGuardadoResultado resSinCambios = svcAmbiguo.GuardarEdicion(
                    15,
                    "Socio Histórico 01",
                    "555.010.2030",
                    "Dirección Antigua 10",
                    "",
                    originalesHistoricos);

                if (!resSinCambios.Exito || resSinCambios.PersistenciaEjecutada || repo.ActualizacionesParciales.Count != 2)
                {
                    fallos.Add("Guardar edición sin cambios tras confirmación previa ejecutó SQL innecesario.");
                }

                // 5d. Modificar edad a valor inválido sigue bloqueando con ayuda en ErrorEdad
                MiembroGuardadoResultado resEdadEditInvalida = svc.GuardarEdicion(
                    15,
                    "Socio Histórico 01",
                    "555.010.2030",
                    "Dirección Antigua 10",
                    "abc",
                    originalesHistoricos);

                if (resEdadEditInvalida.Exito || string.IsNullOrWhiteSpace(resEdadEditInvalida.Validacion.ErrorEdad))
                {
                    fallos.Add("Edición diferencial no rechazó la edad cuando el operador sí la modificó a 'abc'.");
                }

                // 5e. Hallazgo Sol: edad NULL -> 32 con fallo ambiguo -> vuelve a vacío + dirección corregida:
                // debe guardar ambos (edad explícitamente a NULL y dirección nueva) sin bloquear por obligatoriedad.
                {
                    RepositorioMiembrosFalso repoNull = new RepositorioMiembrosFalso
                    {
                        ErrorEnActualizar = new IOException("Corte simulado tras UPDATE de edad=32")
                    };
                    MiembrosRegistroServicio svcEdadNull = new MiembrosRegistroServicio(repoNull, () => fechaFija);

                    MiembroGuardadoResultado resFalloEdad32 = svcEdadNull.GuardarEdicion(
                        21,
                        "Socio Histórico 01",
                        "555.010.2030",
                        "Dirección Antigua 10",
                        "32",
                        originalesHistoricos);

                    if (resFalloEdad32.Exito || !resFalloEdad32.PermitirReintento)
                    {
                        fallos.Add("Intento con edad=32 fallido no habilitó reintento.");
                    }

                    repoNull.ErrorEnActualizar = null;
                    MiembroGuardadoResultado resRevertEdadYDir = svcEdadNull.GuardarEdicion(
                        21,
                        "Socio Histórico 01",
                        "555.010.2030",
                        "Calle Corregida 777",
                        "",
                        originalesHistoricos);

                    if (!resRevertEdadYDir.Exito || !resRevertEdadYDir.PersistenciaEjecutada ||
                        repoNull.ActualizacionesParciales.Count != 1)
                    {
                        fallos.Add("Revertir edad histórica NULL a vacío tras fallo ambiguo bloqueó el guardado de edad NULL y dirección corregida.");
                    }
                    else
                    {
                        MiembroEdicionSolicitud sol = repoNull.ActualizacionesParciales[0];
                        MiembrosValidacionResultado valSol = MiembrosValidador.ValidarSolicitudEdicionParcial(sol);
                        if (!sol.ActualizarEdad || !sol.ReenvioValorOriginalEdad || sol.Edad.HasValue ||
                            !sol.ActualizarDireccion || sol.ReenvioValorOriginalDireccion || sol.Direccion != "Calle Corregida 777" ||
                            !valSol.EsValido || valSol.EdadValidada.HasValue || valSol.DireccionNormalizada != "Calle Corregida 777")
                        {
                            fallos.Add("La solicitud tras revertir edad NULL + editar dirección no envió edad=NULL y dirección corregida.");
                        }
                    }

                    // Mismo patrón para teléfono histórico NULL (NULL -> valor -> fallo ambiguo -> vacío + dirección corregida)
                    MiembroDatosOriginales originalesTelNull = new MiembroDatosOriginales(
                        "Socio Histórico 02",
                        "",
                        "Dirección Antigua 20",
                        "30",
                        30,
                        telefonoEraNull: true,
                        direccionEraNull: false);
                    MiembrosRegistroServicio svcTelNull = new MiembrosRegistroServicio(repoNull, () => fechaFija);
                    repoNull.ErrorEnActualizar = new IOException("Corte simulado tras UPDATE de teléfono");
                    MiembroGuardadoResultado resFalloTel = svcTelNull.GuardarEdicion(
                        22,
                        "Socio Histórico 02",
                        "555.010.2030",
                        "Dirección Antigua 20",
                        "30",
                        originalesTelNull);

                    repoNull.ErrorEnActualizar = null;
                    MiembroGuardadoResultado resRevertTelYDir = svcTelNull.GuardarEdicion(
                        22,
                        "Socio Histórico 02",
                        "",
                        "Calle Nueva 888",
                        "30",
                        originalesTelNull);

                    if (resFalloTel.Exito || !resRevertTelYDir.Exito || !resRevertTelYDir.PersistenciaEjecutada ||
                        repoNull.ActualizacionesParciales.Count != 2)
                    {
                        fallos.Add("Revertir teléfono histórico NULL tras fallo ambiguo bloqueó el guardado.");
                    }
                    else
                    {
                        MiembroEdicionSolicitud solTel = repoNull.ActualizacionesParciales[1];
                        MiembrosValidacionResultado valSolTel = MiembrosValidador.ValidarSolicitudEdicionParcial(solTel);
                        if (!solTel.ActualizarTelefono || !solTel.ReenvioValorOriginalTelefono || solTel.Telefono != null ||
                            !solTel.ActualizarDireccion || solTel.Direccion != "Calle Nueva 888" ||
                            !valSolTel.EsValido || valSolTel.TelefonoNormalizado != null)
                        {
                            fallos.Add("La solicitud tras revertir teléfono NULL + editar dirección no envió telefono=NULL y dirección nueva.");
                        }
                    }
                }
            }

            // 6. Fallo SQL en alta: muestra aviso claro, NO consulta por similitud, reintenta con INSERT nuevo y respeta cambios
            {
                // Verificar que IRepositorioMiembros no expone búsqueda por similitud
                if (typeof(IRepositorioMiembros).GetMethod("BuscarMiembroPorIntento") != null)
                {
                    fallos.Add("IRepositorioMiembros todavía expone BuscarMiembroPorIntento.");
                }

                RepositorioMiembrosFalso repo = new RepositorioMiembrosFalso
                {
                    ErrorEnInsertar = new IOException("Corte de conexión simulado en SQL Server")
                };
                MiembrosRegistroServicio svc = new MiembrosRegistroServicio(repo, () => fechaFija);

                const string avisoEsperado = "No se pudo confirmar el guardado. Verifique en el listado de socios si ya existe antes de reintentar.";

                // Intento 1: falla conexión -> conserva formulario y muestra aviso claro
                MiembroGuardadoResultado resFallo = svc.RegistrarAlta(
                    "  Socio Sintético Reintento  ",
                    " 555.010.2030 ",
                    "  Av. Pruebas 456, Col. Norte  ",
                    " 32 ",
                    "SYNTHETIC_PLACEHOLDER_TOKEN_A");

                if (resFallo.Exito || resFallo.PersistenciaEjecutada || !resFallo.ConservarFormulario ||
                    !resFallo.PermitirReintento || svc.AltaConfirmada || resFallo.MensajeConfirmacion != null ||
                    string.IsNullOrWhiteSpace(resFallo.ErrorPersistencia) ||
                    resFallo.ErrorPersistencia.IndexOf(avisoEsperado, StringComparison.Ordinal) < 0 ||
                    repo.IntentosInsertar != 1 || repo.Insertados.Count != 0)
                {
                    fallos.Add("Fallo SQL en alta no mostró el aviso exacto o no conservó el formulario para reintento.");
                }

                // Intento 2: el operador corrigió dirección y recapturó huella; el reintento ejecuta un INSERT nuevo con los datos actuales
                repo.ErrorEnInsertar = null;
                MiembroGuardadoResultado resExito = svc.RegistrarAlta(
                    "  Socio Sintético Reintento  ",
                    " 555.010.2030 ",
                    "  Av. Corregida 789  ",
                    " 32 ",
                    "SYNTHETIC_PLACEHOLDER_TOKEN_B");

                if (!resExito.Exito || !resExito.PersistenciaEjecutada || !svc.AltaConfirmada ||
                    repo.IntentosInsertar != 2 || repo.Insertados.Count != 1 ||
                    repo.Insertados[0].Nombre != "Socio Sintético Reintento" ||
                    repo.Insertados[0].Telefono != "555.010.2030" ||
                    repo.Insertados[0].Direccion != "Av. Corregida 789" ||
                    repo.Insertados[0].TemplateHuella != "SYNTHETIC_PLACEHOLDER_TOKEN_B" ||
                    repo.Insertados[0].Edad != 32)
                {
                    fallos.Add("Reintento explícito tras fallo no ejecutó un INSERT nuevo con los datos actuales del formulario.");
                }

                // Intento 3 (tras alta confirmada): AltaConfirmada=true bloquea segundo INSERT -> un único socio creado
                MiembroGuardadoResultado resDuplicado = svc.RegistrarAlta(
                    "  Socio Sintético Reintento  ",
                    " 555.010.2030 ",
                    "  Av. Corregida 789  ",
                    " 32 ",
                    "SYNTHETIC_PLACEHOLDER_TOKEN_B");

                if (resDuplicado.Exito || resDuplicado.PersistenciaEjecutada || !resDuplicado.YaConfirmado ||
                    repo.IntentosInsertar != 2 || repo.Insertados.Count != 1)
                {
                    fallos.Add("Alta ya confirmada permitió una segunda inserción o no indicó YaConfirmado.");
                }
            }

            // 7. Validación defensiva en Miembro_Conexion antes de abrir SQL
            {
                Miembro_Conexion conexion = new Miembro_Conexion("Server=.;Database=NoUsadaEnValidacion;Integrated Security=True;");

                bool rechazoAltaEdadInvalida = false;
                try
                {
                    conexion.InsertarMiembro(new Miembros_agregar
                    {
                        Nombre = NombreValido,
                        Telefono = TelefonoValido,
                        Direccion = DireccionValida,
                        Edad = 5,
                        Estado = "Sin Membresía",
                        FechaRegistro = fechaFija
                    });
                }
                catch (ArgumentException)
                {
                    rechazoAltaEdadInvalida = true;
                }

                bool rechazoEdicionIdInvalido = false;
                try
                {
                    conexion.ActualizarMiembroCampos(new MiembroEdicionSolicitud
                    {
                        IdUsuario = 0,
                        ActualizarDireccion = true,
                        Direccion = DireccionValida
                    });
                }
                catch (ArgumentException)
                {
                    rechazoEdicionIdInvalido = true;
                }

                if (!rechazoAltaEdadInvalida || !rechazoEdicionIdInvalido)
                {
                    fallos.Add("Miembro_Conexion no rechazó defensivamente entidades inválidas antes de abrir SQL.");
                }

                // 8. ReenvioValorOriginal* solo se acepta si coincide exactamente con DatosOriginales (los 4 campos)
                MiembroDatosOriginales origConValores = new MiembroDatosOriginales(
                    "Socio Con Valores",
                    "555.010.2030",
                    "Calle Real 100",
                    "30",
                    30,
                    telefonoEraNull: false,
                    direccionEraNull: false);

                MiembroEdicionSolicitud[] reenviosInvalidos = new[]
                {
                    // Sin DatosOriginales
                    new MiembroEdicionSolicitud { IdUsuario = 10, ActualizarTelefono = true, ReenvioValorOriginalTelefono = true, Telefono = null },
                    // Nombre distinto del original (vaciado)
                    new MiembroEdicionSolicitud { IdUsuario = 10, DatosOriginales = origConValores, ActualizarNombre = true, ReenvioValorOriginalNombre = true, Nombre = "" },
                    // Teléfono 555.010.2030 -> null
                    new MiembroEdicionSolicitud { IdUsuario = 10, DatosOriginales = origConValores, ActualizarTelefono = true, ReenvioValorOriginalTelefono = true, Telefono = null },
                    // Dirección distinta del original -> null
                    new MiembroEdicionSolicitud { IdUsuario = 10, DatosOriginales = origConValores, ActualizarDireccion = true, ReenvioValorOriginalDireccion = true, Direccion = null },
                    // Edad 30 -> null
                    new MiembroEdicionSolicitud { IdUsuario = 10, DatosOriginales = origConValores, ActualizarEdad = true, ReenvioValorOriginalEdad = true, Edad = null }
                };

                for (int idx = 0; idx < reenviosInvalidos.Length; idx++)
                {
                    MiembroEdicionSolicitud solInvalida = reenviosInvalidos[idx];
                    MiembrosValidacionResultado valInv = MiembrosValidador.ValidarSolicitudEdicionParcial(solInvalida);
                    bool lanzoArgEx = false;
                    try
                    {
                        conexion.ActualizarMiembroCampos(solInvalida);
                    }
                    catch (ArgumentException)
                    {
                        lanzoArgEx = true;
                    }

                    if (valInv.EsValido || !lanzoArgEx)
                    {
                        fallos.Add("Reenvío con valor distinto del original o sin DatosOriginales (caso " + idx + ") no fue rechazado antes de SQL.");
                    }
                }

                // Reenvío exacto de valores originales históricos (edad NULL, teléfono NULL, dirección NULL, nombre vacío) sigue siendo válido
                MiembroDatosOriginales origHistoricosNull = new MiembroDatosOriginales(
                    "",
                    "",
                    "",
                    "",
                    null,
                    telefonoEraNull: true,
                    direccionEraNull: true);

                MiembroEdicionSolicitud solReenvioValido = new MiembroEdicionSolicitud
                {
                    IdUsuario = 10,
                    DatosOriginales = origHistoricosNull,
                    ActualizarNombre = true,
                    ReenvioValorOriginalNombre = true,
                    Nombre = "",
                    ActualizarTelefono = true,
                    ReenvioValorOriginalTelefono = true,
                    Telefono = null,
                    ActualizarDireccion = true,
                    ReenvioValorOriginalDireccion = true,
                    Direccion = null,
                    ActualizarEdad = true,
                    ReenvioValorOriginalEdad = true,
                    Edad = null
                };

                MiembrosValidacionResultado valReenvioOk = MiembrosValidador.ValidarSolicitudEdicionParcial(solReenvioValido);
                if (!valReenvioOk.EsValido || valReenvioOk.NombreNormalizado != "" ||
                    valReenvioOk.TelefonoNormalizado != null || valReenvioOk.DireccionNormalizada != null ||
                    valReenvioOk.EdadValidada.HasValue)
                {
                    fallos.Add("Reenvío exacto de valores originales históricos (edad/teléfono/dirección NULL y nombre vacío) fue rechazado: " + valReenvioOk.ResumenErrores);
                }
            }

            return fallos;
        }

        private static void VerificarRechazoEnAmbos(
            List<string> fallos,
            string etiqueta,
            string nombre,
            string telefono,
            string direccion,
            string edad,
            bool exigirNombre = false,
            bool exigirTelefono = false,
            bool exigirDireccion = false,
            bool exigirEdad = false,
            string textoEsperadoEnEdad = null)
        {
            RepositorioMiembrosFalso repo = new RepositorioMiembrosFalso();
            MiembrosRegistroServicio svc = new MiembrosRegistroServicio(repo);

            MiembroGuardadoResultado resAlta = svc.RegistrarAlta(nombre, telefono, direccion, edad);
            MiembroGuardadoResultado resEdit = svc.GuardarEdicion(7, nombre, telefono, direccion, edad);

            if (resAlta.Exito || resAlta.PersistenciaEjecutada || !resAlta.ConservarFormulario || resAlta.PermitirReintento ||
                resEdit.Exito || resEdit.PersistenciaEjecutada || !resEdit.ConservarFormulario || resEdit.PermitirReintento ||
                repo.IntentosInsertar != 0 || repo.IntentosActualizar != 0 || repo.IntentosActualizarParcial != 0)
            {
                fallos.Add(etiqueta + ": no bloqueó SQL o no conservó formulario en alta/edición.");
                return;
            }

            if (exigirNombre && (string.IsNullOrWhiteSpace(resAlta.Validacion.ErrorNombre) || resAlta.Validacion.ErrorNombre != resEdit.Validacion.ErrorNombre))
            {
                fallos.Add(etiqueta + ": faltó o difirió ErrorNombre entre alta y edición.");
            }
            if (exigirTelefono && (string.IsNullOrWhiteSpace(resAlta.Validacion.ErrorTelefono) || resAlta.Validacion.ErrorTelefono != resEdit.Validacion.ErrorTelefono))
            {
                fallos.Add(etiqueta + ": faltó o difirió ErrorTelefono entre alta y edición.");
            }
            if (exigirDireccion && (string.IsNullOrWhiteSpace(resAlta.Validacion.ErrorDireccion) || resAlta.Validacion.ErrorDireccion != resEdit.Validacion.ErrorDireccion))
            {
                fallos.Add(etiqueta + ": faltó o difirió ErrorDireccion entre alta y edición.");
            }
            if (exigirEdad)
            {
                if (string.IsNullOrWhiteSpace(resAlta.Validacion.ErrorEdad) || resAlta.Validacion.ErrorEdad != resEdit.Validacion.ErrorEdad)
                {
                    fallos.Add(etiqueta + ": faltó o difirió ErrorEdad entre alta y edición.");
                }
                else if (!string.IsNullOrEmpty(textoEsperadoEnEdad) &&
                         resAlta.Validacion.ErrorEdad.IndexOf(textoEsperadoEnEdad, StringComparison.OrdinalIgnoreCase) < 0)
                {
                    fallos.Add(etiqueta + ": ErrorEdad no contiene '" + textoEsperadoEnEdad + "' (actual: " + resAlta.Validacion.ErrorEdad + ").");
                }
            }
        }
    }

    /// <summary>
    /// Sesión de operador para la sección SQL (#93): cuenta de recepción sintética y token emitido por el servidor
    /// (dbo.usp_SesionOperador_Abrir). Al liberarla cierra la sesión en el servidor y restaura el estado estático de Core.
    /// </summary>
    public sealed class SociosSesionSql : IDisposable
    {
        private const string Usuario = "recep.socios93";
        private const string Nombre = "Recepcion Socios 93";
        private const string Hash = "HASH_SOCIOS93";

        private readonly Operadores_conexion _operadores;
        private readonly byte[] _token;
        private readonly Func<byte[], bool> _renovadorPrevio;
        private readonly IDisposable _contexto;

        public long OperadorId { get; private set; }

        public SociosSesionSql(string connectionString)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            using (SqlCommand cmd = new SqlCommand(
                "IF NOT EXISTS (SELECT 1 FROM dbo.Operadores WHERE usuario = @usuario) " +
                "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) " +
                "VALUES (@usuario, @nombre, N'recepcion', @hash, N'SAL_SOCIOS93'); SELECT id FROM dbo.Operadores WHERE usuario = @usuario;", conn))
            {
                cmd.Parameters.AddWithValue("@usuario", Usuario);
                cmd.Parameters.AddWithValue("@nombre", Nombre);
                cmd.Parameters.AddWithValue("@hash", Hash);
                conn.Open();
                OperadorId = Convert.ToInt64(cmd.ExecuteScalar());
            }

            _operadores = new Operadores_conexion(connectionString);
            _token = _operadores.AbrirSesionServidor(Usuario, Hash);
            if (_token == null || _token.Length != 32)
            {
                throw new InvalidOperationException("No se abrió la sesión de operador en el servidor.");
            }

            _renovadorPrevio = SesionOperador.RenovadorSesionServidor;
            SesionOperador.RenovadorSesionServidor = t => _operadores.RenovarSesionServidor(t);
            Autorizacion.ConfigurarValidadorOperador(id => _operadores.ObtenerPorId(id));
            _contexto = SesionOperador.UsarContextoTemporal(
                new OperadorAutenticado(OperadorId, Usuario, Nombre, RolOperador.Recepcion, DateTime.UtcNow, false, (byte[])_token.Clone()));
        }

        /// <summary>Otro puesto cierra la sesión en el servidor: aquí solo la detecta la transacción que escribe (#111).</summary>
        public void Revocar()
        {
            _operadores.CerrarSesionServidor(_token);
        }

        public void Dispose()
        {
            _contexto.Dispose();
            Autorizacion.RestablecerValidadorPorDefecto();
            SesionOperador.RenovadorSesionServidor = _renovadorPrevio;
            _operadores.CerrarSesionServidor(_token);
        }
    }
}
'@

    try {
        [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
        $seguridadDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad"
        $segFiles = @()
        if (Test-Path -LiteralPath $seguridadDir) {
            $segFiles = Get-ChildItem -LiteralPath $seguridadDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }
        }
        $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll", "$miembrosAgregarPath", "$miembrosConexionPath", "$limpiezaPath", "$vigenciaPath", "$notificadorPath", "$harnessPath") + $segFiles
        $compileOut = & $cscExe @cscArgs 2>&1
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            $compiledAssembly = [System.Reflection.Assembly]::Load($bytes)
            Assert-Check "Compilación en fresco de Socios Core" $true "Compilado con $cscExe"
        } else {
            Assert-Check "Compilación en fresco de Socios Core" $false "Error de compilación: $($compileOut -join '; ')"
        }
    } catch {
        Assert-Check "Compilación en fresco de Socios Core" $false "Excepción al compilar: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($null -ne $compiledAssembly) {
    try {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.SociosSuiteRunner")
        $fallos = $runnerType.GetMethod("EjecutarPruebasUnitarias").Invoke($null, $null)
        Assert-Check "Suite unitaria y seams de MiembrosValidador/MiembrosRegistroServicio" ($fallos.Count -eq 0) `
            $(if ($fallos.Count -eq 0) { "Todos los casos de validación, edición diferencial, reintento sin heurística, aviso claro y unicidad pasaron" } else { "Fallos: $($fallos -join ' | ')" })
    } catch {
        Assert-Check "Suite unitaria y seams de MiembrosValidador/MiembrosRegistroServicio" $false "Excepción al ejecutar suite: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------
# 3. Prueba de integración con SQL Server aislado (opcional salvo -RequireSql)
# ---------------------------------------------------------
Write-Host "`n--- Sección 3: Prueba de integración con SQL aislado ---" -ForegroundColor Yellow

if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    if ($RequireSql) {
        Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se especificó -RequireSql pero falta -SqlServerInstance (ej. '.\SQLEXPRESS01')"
    } else {
        Write-Host "[SKIP] Prueba con SQL aislado omitida (no se indicó -SqlServerInstance). Para ejecutarla en Windows con SQL Server:" -ForegroundColor DarkYellow
        Write-Host "       powershell -ExecutionPolicy Bypass -File scripts/test-socios.ps1 -SqlServerInstance '.\SQLEXPRESS01' -RequireSql" -ForegroundColor DarkYellow
    }
} elseif ($null -eq $compiledAssembly) {
    Assert-Check "Prueba con SQL aislado" $false "No se puede ejecutar sin compilar previamente Socios Core"
} else {
    $testDbName = if ([string]::IsNullOrWhiteSpace($DatabaseName)) {
        "SistemaGimnasio_TestSocios_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
    } else {
        $DatabaseName.Trim()
    }

    # Guardrail absoluto: nunca tocar la base de datos de producción
    if ($testDbName -ieq "SistemaGimnasio" -or $testDbName -ieq "[SistemaGimnasio]") {
        Assert-Check "Guardrail de base aislada" $false "Prohibido ejecutar pruebas de integración sobre la base de producción 'SistemaGimnasio'."
    } else {
        $masterConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $masterConnBuilder["Data Source"] = $SqlServerInstance
        $masterConnBuilder["Initial Catalog"] = "master"
        $masterConnBuilder["Integrated Security"] = $true
        $masterConnBuilder["Connect Timeout"] = 10

        $testConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $testConnBuilder["Data Source"] = $SqlServerInstance
        $testConnBuilder["Initial Catalog"] = $testDbName
        $testConnBuilder["Integrated Security"] = $true
        $testConnBuilder["Connect Timeout"] = 10

        $dbCreated = $false
        try {
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
            $masterConn.Open()
            try {
                $cmdCreate = $masterConn.CreateCommand()
                $cmdCreate.CommandText = "CREATE DATABASE [$testDbName];"
                [void]$cmdCreate.ExecuteNonQuery()
                $dbCreated = $true
            } finally {
                $masterConn.Close()
                $masterConn.Dispose()
            }

            $setupConn = New-Object System.Data.SqlClient.SqlConnection($testConnBuilder.ConnectionString)
            $setupConn.Open()
            try {
                # Esquema real del producto: el alta exige sesión de operador y audita en la misma transacción (#93).
                $schemaText = Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8
                $schemaText = [regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                $schemaText = [regex]::Replace($schemaText, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                $schemaText = [regex]::Replace($schemaText, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$testDbName];")
                foreach ($batch in [regex]::Split($schemaText, '(?im)^\s*GO\s*$')) {
                    if ([string]::IsNullOrWhiteSpace($batch)) { continue }
                    $cmdSchema = $setupConn.CreateCommand()
                    $cmdSchema.CommandTimeout = 120
                    $cmdSchema.CommandText = $batch
                    [void]$cmdSchema.ExecuteNonQuery()
                }
            } finally {
                $setupConn.Close()
                $setupConn.Dispose()
            }

            $conexionType = $compiledAssembly.GetType("Gym_System.Core.Miembro_Conexion")
            $servicioType = $compiledAssembly.GetType("Gym_System.Core.MiembrosRegistroServicio")
            $originalesType = $compiledAssembly.GetType("Gym_System.Core.MiembroDatosOriginales")

            $conexionSql = [Activator]::CreateInstance($conexionType, @($testConnBuilder.ConnectionString))
            $servicioAltaSql = [Activator]::CreateInstance($servicioType, @($conexionSql, $null))

            $verifyConn = New-Object System.Data.SqlClient.SqlConnection($testConnBuilder.ConnectionString)
            $verifyConn.Open()
            $sesionSql = $null
            try {
                $cmdCount = $verifyConn.CreateCommand()
                $cmdCount.CommandText = "SELECT COUNT(*) FROM dbo.Miembros;"

                # SQL Test 0: Sin sesión de operador, el alta se rechaza y no escribe (la prueba no debe relajar la autorización)
                $rechazoSinSesion = $null
                try {
                    [void]$servicioAltaSql.RegistrarAlta("Socio Sin Sesión", "555.010.2030", "Calle Prueba 123", "28", $null, "Sin Membresía")
                } catch {
                    $rechazoSinSesion = $_.Exception
                    while ($null -ne $rechazoSinSesion.InnerException) { $rechazoSinSesion = $rechazoSinSesion.InnerException }
                }
                $countSinSesion = [int]$cmdCount.ExecuteScalar()
                $okSinSesion = ($null -ne $rechazoSinSesion) -and ($rechazoSinSesion.GetType().Name -eq "AutorizacionException") -and ($countSinSesion -eq 0)
                Assert-Check "SQL aislado - Alta sin sesión de operador rechazada" $okSinSesion `
                    $(if ($okSinSesion) { "AutorizacionException y 0 filas insertadas" } else { "Se esperaba AutorizacionException y 0 filas (Count=$countSinSesion): $rechazoSinSesion" })

                # El resto del flujo corre como recepción, con una sesión emitida por el servidor
                $sesionSql = [Activator]::CreateInstance($compiledAssembly.GetType("Gym_System.Tests.SociosSesionSql"), @($testConnBuilder.ConnectionString))

                # SQL Test A: Entradas inválidas no escriben en dbo.Miembros
                [void]$servicioAltaSql.RegistrarAlta("Socio Inválido", "555.010.2030", "Calle Prueba 123", "abc", $null, "Sin Membresía")
                [void]$servicioAltaSql.RegistrarAlta("Socio Inválido", "555.010.2030", "Calle Prueba 123", "150", $null, "Sin Membresía")
                [void]$servicioAltaSql.RegistrarAlta("Socio Inválido", "555.010.2030", "Calle Prueba 123", "", $null, "Sin Membresía")
                [void]$servicioAltaSql.RegistrarAlta(("A" * 101), "555.010.2030", "Calle Prueba 123", "28", $null, "Sin Membresía")
                $countA = [int]$cmdCount.ExecuteScalar()
                Assert-Check "SQL aislado - Entradas inválidas no escriben en dbo.Miembros" ($countA -eq 0) `
                    $(if ($countA -eq 0) { "0 filas insertadas tras 4 intentos inválidos" } else { "Se esperaban 0 filas, se encontraron $countA" })

                # SQL Test B: Fallo SQL simulado (rollback) emite aviso claro + reintento crea un único socio y persiste columna huella no nula
                # Nota: token sintético de texto, sin datos biométricos reales.
                $placeholderHuella = "SYNTHETIC_PLACEHOLDER_TOKEN_SQL_01"

                $cmdTrigIns = $verifyConn.CreateCommand()
                $cmdTrigIns.CommandText = @"
CREATE TRIGGER dbo.TR_Miembros_SimularFalloInsert
ON dbo.Miembros
AFTER INSERT
AS
BEGIN
    RAISERROR(N'Fallo simulado de escritura SQL en alta', 16, 1);
    ROLLBACK TRANSACTION;
END;
"@
                [void]$cmdTrigIns.ExecuteNonQuery()

                $resFalloAlta = $servicioAltaSql.RegistrarAlta("Socio Sintético SQL", "555.010.2030", "Av. Sintética 100", "29", $placeholderHuella, "Sin Membresía")
                $countTrasFallo = [int]$cmdCount.ExecuteScalar()

                $cmdDropTrigIns = $verifyConn.CreateCommand()
                $cmdDropTrigIns.CommandText = "DROP TRIGGER dbo.TR_Miembros_SimularFalloInsert;"
                [void]$cmdDropTrigIns.ExecuteNonQuery()

                $okFalloAlta = (-not $resFalloAlta.Exito) -and $resFalloAlta.ConservarFormulario -and
                               $resFalloAlta.PermitirReintento -and (-not $servicioAltaSql.AltaConfirmada) -and
                               ($resFalloAlta.ErrorPersistencia -like '*No se pudo confirmar el guardado. Verifique en el listado de socios si ya existe antes de reintentar.*') -and
                               ($countTrasFallo -eq 0)
                Assert-Check "SQL aislado - Fallo en alta conserva datos, avisa verificación y habilita reintento" $okFalloAlta `
                    $(if ($okFalloAlta) { "Fallo controlado sin filas ($countTrasFallo), aviso claro y reintento explícito" } else { "Comportamiento inesperado en fallo SQL de alta" })

                $resRetryAlta = $servicioAltaSql.RegistrarAlta("Socio Sintético SQL", "555.010.2030", "Av. Sintética 100", "29", $placeholderHuella, "Sin Membresía")
                $resDuplicadoAlta = $servicioAltaSql.RegistrarAlta("Socio Sintético SQL", "555.010.2030", "Av. Sintética 100", "29", $placeholderHuella, "Sin Membresía")
                $countUnico = [int]$cmdCount.ExecuteScalar()

                $idSocio = [long]$resRetryAlta.MiembroGuardado.id
                $cmdCheckHuella = $verifyConn.CreateCommand()
                $cmdCheckHuella.CommandText = "SELECT huella FROM dbo.Miembros WHERE id = $idSocio;"
                $huellaGuardada = [string]$cmdCheckHuella.ExecuteScalar()

                $okUnico = $resRetryAlta.Exito -and $resRetryAlta.PersistenciaEjecutada -and
                           ($idSocio -gt 0) -and ($huellaGuardada -eq $placeholderHuella) -and
                           (-not $resDuplicadoAlta.Exito) -and $resDuplicadoAlta.YaConfirmado -and
                           ($countUnico -eq 1)
                Assert-Check "SQL aislado - Reintento confirmado crea un único socio y persiste columna huella no nula" $okUnico `
                    $(if ($okUnico) { "Alta confirmada creó exactamente 1 socio (id=$idSocio), persistió placeholder en huella y bloqueó reenvío duplicado" } else { "Se esperaba 1 socio único con huella persistida (Count=$countUnico)" })

                # SQL Test C: Edición diferencial de registro histórico conserva vigencia/huella y reenvía si se revierte tras fallo ambiguo
                $cmdSeedVigencia = $verifyConn.CreateCommand()
                $cmdSeedVigencia.CommandText = @"
UPDATE dbo.Miembros
SET estado = N'Activo',
    edad = NULL,
    fechaInicio = '2026-07-01',
    fechaFin = '2026-08-01'
WHERE id = $idSocio;
"@
                [void]$cmdSeedVigencia.ExecuteNonQuery()

                $originalesSql = [Activator]::CreateInstance($originalesType, @("Socio Sintético SQL", "555.010.2030", "Av. Sintética 100", "", $null, $false, $false))
                $servicioEditSql = [Activator]::CreateInstance($servicioType, @($conexionSql, $null))

                $cmdTrigUpd = $verifyConn.CreateCommand()
                $cmdTrigUpd.CommandText = @"
CREATE TRIGGER dbo.TR_Miembros_SimularFalloUpdate
ON dbo.Miembros
AFTER UPDATE
AS
BEGIN
    RAISERROR(N'Fallo simulado de escritura SQL en edición', 16, 1);
    ROLLBACK TRANSACTION;
END;
"@
                [void]$cmdTrigUpd.ExecuteNonQuery()

                # Simula intento ambiguo cambiando edad NULL -> 32
                $resFalloEdit = $servicioEditSql.GuardarEdicion($idSocio, "Socio Sintético SQL", "555.010.2030", "Av. Sintética 100", "32", $originalesSql)

                $cmdDropTrigUpd = $verifyConn.CreateCommand()
                $cmdDropTrigUpd.CommandText = "DROP TRIGGER dbo.TR_Miembros_SimularFalloUpdate;"
                [void]$cmdDropTrigUpd.ExecuteNonQuery()

                # Simula que SQL sí había guardado edad=32 antes del corte
                $cmdSimularEdad32 = $verifyConn.CreateCommand()
                $cmdSimularEdad32.CommandText = "UPDATE dbo.Miembros SET edad = 32 WHERE id = $idSocio;"
                [void]$cmdSimularEdad32.ExecuteNonQuery()

                # El operador vuelve a dejar edad vacía (NULL histórico) y corrige la dirección -> guarda ambos (edad vuelve a NULL y dirección se actualiza)
                $resRetryEdit = $servicioEditSql.GuardarEdicion($idSocio, "Socio Sintético SQL", "555.010.2030", "Calle Editada 200", "", $originalesSql)

                $cmdRead = $verifyConn.CreateCommand()
                $cmdRead.CommandText = "SELECT nombre, telefono, direccion, edad, estado, fechaInicio, fechaFin, huella FROM dbo.Miembros WHERE id = $idSocio;"
                $reader = $cmdRead.ExecuteReader()
                $editRowOk = $false
                if ($reader.Read()) {
                    $editRowOk = ($reader.GetString(0) -eq "Socio Sintético SQL") -and
                                 ($reader.GetString(1) -eq "555.010.2030") -and
                                 ($reader.GetString(2) -eq "Calle Editada 200") -and
                                 $reader.IsDBNull(3) -and
                                 ($reader.GetString(4) -eq "Activo") -and
                                 ($reader.GetDateTime(5).Date -eq [DateTime]::new(2026, 7, 1)) -and
                                 ($reader.GetDateTime(6).Date -eq [DateTime]::new(2026, 8, 1)) -and
                                 ($reader.GetString(7) -eq $placeholderHuella)
                }
                $reader.Close()

                $okEditSql = (-not $resFalloEdit.Exito) -and $resFalloEdit.ConservarFormulario -and $resFalloEdit.PermitirReintento -and
                             $resRetryEdit.Exito -and $resRetryEdit.PersistenciaEjecutada -and $editRowOk
                Assert-Check "SQL aislado - Reversión de edad NULL tras fallo ambiguo + edición dirección conserva vigencia y huella" $okEditSql `
                    $(if ($okEditSql) { "Edad revertida explícitamente a NULL, dirección actualizada y vigencia/huella preservadas" } else { "Fallo en flujo SQL de reversión de edad NULL y edición diferencial" })

                # SQL Test D: Solo el alta y la edición confirmadas quedan auditadas, a nombre del operador de la sesión
                $cmdAudit = $verifyConn.CreateCommand()
                $cmdAudit.CommandText = @"
SELECT CONCAT(
    SUM(CASE WHEN operacion = N'SOCIO_CREAR' AND esperada = 1 THEN 1 ELSE 0 END), N'/',
    SUM(CASE WHEN operacion = N'SOCIO_EDITAR' AND esperada = 1 THEN 1 ELSE 0 END), N'/',
    COUNT(*))
FROM (
    SELECT operacion,
        CASE WHEN categoria = N'SOCIO' AND resultado = N'EXITOSO' AND entidadId = $idSocio AND operadorId = $($sesionSql.OperadorId) THEN 1 ELSE 0 END AS esperada
    FROM dbo.AuditoriaOperaciones
    WHERE categoria = N'SOCIO' OR operacion LIKE N'SOCIO[_]%'
) AS a;
"@
                $auditoria = [string]$cmdAudit.ExecuteScalar()
                Assert-Check "SQL aislado - Alta y edición auditadas con el operador de la sesión" ($auditoria -eq "1/1/2") `
                    "altas/ediciones del socio y operador esperados / total de auditorías de socios de cualquier operador = $auditoria (esperado 1/1/2)"

                # SQL Test E (#111): con la sesión revocada en el servidor, el alta y la edición no escriben ni auditan
                $sesionRevocada = $sesionSql
                $cmdFoto = $verifyConn.CreateCommand()
                $cmdFoto.CommandText = "SELECT CONCAT((SELECT * FROM dbo.Miembros ORDER BY id FOR XML PATH('m')), N'|', (SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion LIKE N'SOCIO[_]%'));"
                $fotoAntes = [string]$cmdFoto.ExecuteScalar()
                $rechazos = foreach ($guardar in @(
                    { [void][Activator]::CreateInstance($servicioType, @($conexionSql, $null)).RegistrarAlta("Socio Revocado", "555.010.2030", "Calle Prueba 123", "28", $null, "Sin Membresía") },
                    { [void]$servicioEditSql.GuardarEdicion($idSocio, "Socio Revocado", "555.010.2030", "Calle Editada 200", "", $originalesSql) }
                )) {
                    $sesionRevocada.Dispose()
                    $sesionRevocada = [Activator]::CreateInstance($compiledAssembly.GetType("Gym_System.Tests.SociosSesionSql"), @($testConnBuilder.ConnectionString))
                    $sesionRevocada.Revocar()
                    try {
                        & $guardar
                        "sin rechazo"
                    } catch {
                        $rechazo = $_.Exception
                        while ($null -ne $rechazo.InnerException) { $rechazo = $rechazo.InnerException }
                        $rechazo.GetType().Name
                    }
                }
                $sesionSql = $sesionRevocada
                $sinEscribir = ([string]$cmdFoto.ExecuteScalar()) -eq $fotoAntes
                Assert-Check "SQL aislado - Con la sesión revocada en el servidor, alta y edición no escriben ni auditan (#111)" (($rechazos -join ',') -eq "AutorizacionException,AutorizacionException" -and $sinEscribir) `
                    "alta, edición = $($rechazos -join ', '); datos y auditoría intactos = $sinEscribir"
            } finally {
                # Con su propio catch: un fallo aquí cuenta como FAIL sin sustituir al error original de la prueba
                if ($null -ne $sesionSql) {
                    try {
                        $sesionSql.Dispose()
                    } catch {
                        Assert-Check "SQL aislado - Cierre de la sesión de operador" $false "Error: $($_.Exception.Message)"
                    }
                }
                $verifyConn.Close()
                $verifyConn.Dispose()
            }
        } catch {
            Assert-Check "SQL aislado - Ejecución contra instancia '$SqlServerInstance'" $false "Error: $($_.Exception.Message)"
        } finally {
            if ($dbCreated) {
                try {
                    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                    $dropConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
                    $dropConn.Open()
                    try {
                        $cmdDrop = $dropConn.CreateCommand()
                        $cmdDrop.CommandText = "ALTER DATABASE [$testDbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$testDbName];"
                        [void]$cmdDrop.ExecuteNonQuery()
                    } finally {
                        $dropConn.Close()
                        $dropConn.Dispose()
                    }
                } catch {
                    Assert-Check "SQL aislado - Limpieza de la base temporal" $false "No se pudo borrar [$testDbName]; bórrala a mano: $($_.Exception.Message)"
                }
            }
        }
    }
}

# ---------------------------------------------------------
# Resumen
# ---------------------------------------------------------
Write-Host "`n==========================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Resultado Socios (Issue #4): TODOS LOS CHECKS PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Resultado Socios (Issue #4): $failedChecks CHECK(S) FALLARON" -ForegroundColor Red
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 1
}
