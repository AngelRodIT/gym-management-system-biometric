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
                        ($conexionCoreText -match 'BuscarMiembroPorIntento') -and
                        ($conexionCoreText -match 'ActualizarMiembroCampos') -and
                        ($conexionCoreText -match 'SCOPE_IDENTITY\(\)') -and
                        ($conexionCoreText -match 'SqlDbType\.NVarChar') -and
                        ($conexionCoreText -match 'NotificadorCambioMiembro\.Notificar\(\)')
    Assert-Check "Miembros_Conexion soporta búsqueda de intento, edición parcial, parámetros tipados y SCOPE_IDENTITY" $conexionHardened `
        $(if ($conexionHardened) { "Miembros_Conexion implementa IRepositorioMiembros completo con salvaguardas" } else { "Falta alguna salvaguarda o método en Miembros_Conexion.cs" })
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
using System.IO;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public sealed class RepositorioMiembrosFalso : IRepositorioMiembros
    {
        private long _siguienteId = 1;
        public int IntentosInsertar { get; private set; }
        public int IntentosBuscar { get; private set; }
        public int IntentosActualizar { get; private set; }
        public int IntentosActualizarParcial { get; private set; }
        public List<Miembros_agregar> Insertados { get; } = new List<Miembros_agregar>();
        public List<Miembros_agregar> Actualizados { get; } = new List<Miembros_agregar>();
        public List<MiembroEdicionSolicitud> ActualizacionesParciales { get; } = new List<MiembroEdicionSolicitud>();
        public Exception ErrorEnInsertar { get; set; }
        public Exception ErrorEnBuscar { get; set; }
        public Exception ErrorEnActualizar { get; set; }
        public bool SimularCorteDespuesDeCommit { get; set; }

        public void InsertarMiembro(Miembros_agregar miembro)
        {
            IntentosInsertar++;
            if (ErrorEnInsertar != null)
            {
                throw ErrorEnInsertar;
            }

            long idPersistido = _siguienteId++;
            Miembros_agregar filaSql = new Miembros_agregar
            {
                id = idPersistido,
                Nombre = miembro.Nombre,
                Telefono = miembro.Telefono,
                Direccion = miembro.Direccion,
                Edad = miembro.Edad,
                Estado = miembro.Estado,
                FechaRegistro = miembro.FechaRegistro,
                FechaInicio = miembro.FechaInicio,
                FechaFin = miembro.FechaFin,
                IdMembresia = miembro.IdMembresia,
                TemplateHuella = miembro.TemplateHuella
            };
            Insertados.Add(filaSql);

            if (SimularCorteDespuesDeCommit)
            {
                // Simula INSERT confirmado en SQL Server seguido de corte de conexión antes de recibir el ID.
                throw new IOException("Corte simulado de conexión tras confirmar INSERT en SQL Server.");
            }

            miembro.id = idPersistido;
        }

        public long? BuscarMiembroPorIntento(
            string nombre,
            string telefono,
            string templateHuella,
            DateTime ventanaInicio,
            DateTime ventanaFin)
        {
            IntentosBuscar++;
            if (ErrorEnBuscar != null)
            {
                throw ErrorEnBuscar;
            }

            for (int i = Insertados.Count - 1; i >= 0; i--)
            {
                Miembros_agregar m = Insertados[i];
                bool mismoNombre = string.Equals(m.Nombre, nombre, StringComparison.Ordinal);
                bool mismoTelefono = string.Equals(m.Telefono, telefono, StringComparison.Ordinal);
                bool mismaHuella = (string.IsNullOrEmpty(m.TemplateHuella) && string.IsNullOrEmpty(templateHuella)) ||
                                   string.Equals(m.TemplateHuella, templateHuella, StringComparison.Ordinal);
                bool enVentana = m.FechaRegistro >= ventanaInicio && m.FechaRegistro <= ventanaFin;

                if (mismoNombre && mismoTelefono && mismaHuella && enVentana)
                {
                    return m.id;
                }
            }

            return null;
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

            // 5. BLOQUEANTE 1: Edición diferencial — un dato histórico sin cambios NUNCA bloquea guardar otro campo
            {
                RepositorioMiembrosFalso repo = new RepositorioMiembrosFalso();
                MiembrosRegistroServicio svc = new MiembrosRegistroServicio(repo, () => fechaFija);

                // Registro histórico con teléfono con puntos, edad vacía/NULL y teléfono sin tocar
                MiembroDatosOriginales originalesHistoricos = new MiembroDatosOriginales(
                    "Socio Histórico 01",
                    "555.010.2030",
                    "Dirección Antigua 10",
                    "",
                    null);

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
                    fallos.Add("Edición diferencial falló al actualizar únicamente la dirección de un registro histórico sin modificar edad/teléfono.");
                }

                // Registro histórico con teléfono vacío o edad histórica fuera de rango: sin cambios no bloquea
                MiembroDatosOriginales originalesLegacy = new MiembroDatosOriginales(
                    "Socio Histórico 02",
                    "",
                    "Calle Vieja 1",
                    "8",
                    8);

                MiembroGuardadoResultado resEditNombre = svc.GuardarEdicion(
                    16,
                    "Socio Histórico 02 Actualizado",
                    "",
                    "Calle Vieja 1",
                    "8",
                    originalesLegacy);

                if (!resEditNombre.Exito || !resEditNombre.PersistenciaEjecutada ||
                    repo.IntentosActualizarParcial != 2 ||
                    !repo.ActualizacionesParciales[1].ActualizarNombre ||
                    repo.ActualizacionesParciales[1].ActualizarTelefono ||
                    repo.ActualizacionesParciales[1].ActualizarEdad)
                {
                    fallos.Add("Edición diferencial bloqueó indebidamente datos históricos sin modificar (teléfono vacío / edad=8).");
                }

                // Si el operador SÍ modifica la edad a un valor inválido, se rechaza con ayuda en ErrorEdad
                MiembroGuardadoResultado resEdadEditInvalida = svc.GuardarEdicion(
                    16,
                    "Socio Histórico 02",
                    "",
                    "Calle Vieja 1",
                    "abc",
                    originalesLegacy);

                if (resEdadEditInvalida.Exito || repo.IntentosActualizarParcial != 2 ||
                    string.IsNullOrWhiteSpace(resEdadEditInvalida.Validacion.ErrorEdad))
                {
                    fallos.Add("Edición diferencial no rechazó la edad cuando el operador sí la modificó a 'abc'.");
                }

                // Guardar sin cambios respecto al registro cargado no bloquea ni ejecuta SQL innecesario
                MiembroGuardadoResultado resSinCambios = svc.GuardarEdicion(
                    16,
                    "Socio Histórico 02",
                    "",
                    "Calle Vieja 1",
                    "8",
                    originalesLegacy);

                if (!resSinCambios.Exito || resSinCambios.PersistenciaEjecutada || repo.IntentosActualizarParcial != 2)
                {
                    fallos.Add("Guardar edición sin modificar ningún campo bloqueó o ejecutó escritura innecesaria.");
                }
            }

            // 6. Fallo SQL genuino (rollback) en alta -> conserva datos, habilita reintento y crea UN ÚNICO SOCIO
            {
                RepositorioMiembrosFalso repo = new RepositorioMiembrosFalso
                {
                    ErrorEnInsertar = new InvalidOperationException("Error transitorio simulado de SQL Server")
                };
                MiembrosRegistroServicio svc = new MiembrosRegistroServicio(repo, () => fechaFija);

                MiembroGuardadoResultado resFallo = svc.RegistrarAlta(
                    "  Socio Sintético Reintento  ",
                    " 555.010.2030 ",
                    "  Av. Pruebas 456, Col. Norte  ",
                    " 32 ",
                    null);

                if (resFallo.Exito || resFallo.PersistenciaEjecutada || !resFallo.ConservarFormulario ||
                    !resFallo.PermitirReintento || svc.AltaConfirmada || resFallo.MensajeConfirmacion != null ||
                    string.IsNullOrWhiteSpace(resFallo.ErrorPersistencia) || repo.IntentosInsertar != 1 || repo.Insertados.Count != 0)
                {
                    fallos.Add("Fallo SQL en alta no conservó formulario o no habilitó reintento explícito.");
                }

                repo.ErrorEnInsertar = null;
                MiembroGuardadoResultado resExito = svc.RegistrarAlta(
                    "  Socio Sintético Reintento  ",
                    " 555.010.2030 ",
                    "  Av. Pruebas 456, Col. Norte  ",
                    " 32 ",
                    null);

                if (!resExito.Exito || !resExito.PersistenciaEjecutada || resExito.RecuperadoDeIntentoPrevio ||
                    !svc.AltaConfirmada || repo.Insertados.Count != 1 || repo.IntentosBuscar != 1 ||
                    repo.Insertados[0].Nombre != "Socio Sintético Reintento" ||
                    repo.Insertados[0].Telefono != "555.010.2030" ||
                    repo.Insertados[0].Direccion != "Av. Pruebas 456, Col. Norte" ||
                    repo.Insertados[0].Edad != 32)
                {
                    fallos.Add("Reintento explícito tras rollback SQL no creó exactamente un socio normalizado.");
                }

                MiembroGuardadoResultado resDuplicado = svc.RegistrarAlta(
                    "  Socio Sintético Reintento  ",
                    " 555.010.2030 ",
                    "  Av. Pruebas 456, Col. Norte  ",
                    " 32 ",
                    null);

                if (resDuplicado.Exito || resDuplicado.PersistenciaEjecutada || !resDuplicado.YaConfirmado ||
                    repo.IntentosInsertar != 2 || repo.Insertados.Count != 1)
                {
                    fallos.Add("Alta ya confirmada permitió una segunda inserción o no indicó YaConfirmado.");
                }
            }

            // 7. BLOQUEANTE 3: INSERT confirmado en SQL + corte de conexión antes de recibir ID -> reintento NO duplica
            {
                RepositorioMiembrosFalso repo = new RepositorioMiembrosFalso
                {
                    SimularCorteDespuesDeCommit = true
                };
                MiembrosRegistroServicio svc = new MiembrosRegistroServicio(repo, () => fechaFija);

                // Token sintético de texto (NO es plantilla biométrica) para validar coincidencia con huella no nula.
                const string tokenSintetico = "SYNTHETIC_PLACEHOLDER_TOKEN_TEST_01";

                // Intento 1: SQL confirma INSERT pero el cliente recibe corte de conexión antes del ID.
                MiembroGuardadoResultado resCorte = svc.RegistrarAlta(
                    "Socio Sintético Corte Red",
                    "555.010.8899",
                    "Calle Resiliente 789",
                    "34",
                    tokenSintetico);

                if (resCorte.Exito || resCorte.PersistenciaEjecutada || !resCorte.ConservarFormulario ||
                    !resCorte.PermitirReintento || svc.AltaConfirmada ||
                    repo.IntentosInsertar != 1 || repo.Insertados.Count != 1)
                {
                    fallos.Add("Simulación de corte tras commit no produjo el estado esperado de reintento.");
                }

                // Intento 2: SQL sigue caído al consultar -> conserva intento pendiente sin insertar duplicado
                repo.SimularCorteDespuesDeCommit = false;
                repo.ErrorEnBuscar = new IOException("SQL aún inaccesible al comprobar intento previo.");
                MiembroGuardadoResultado resVerifFallida = svc.RegistrarAlta(
                    "Socio Sintético Corte Red",
                    "555.010.8899",
                    "Calle Resiliente 789",
                    "34",
                    tokenSintetico);

                if (resVerifFallida.Exito || !resVerifFallida.PermitirReintento || svc.AltaConfirmada ||
                    repo.IntentosInsertar != 1 || repo.Insertados.Count != 1)
                {
                    fallos.Add("Fallo al verificar intento previo no conservó la protección contra duplicados.");
                }

                // Intento 3: conexión restaurada -> detecta fila ya confirmada, cierra como éxito y NO inserta otra vez
                repo.ErrorEnBuscar = null;
                MiembroGuardadoResultado resRecuperado = svc.RegistrarAlta(
                    "Socio Sintético Corte Red",
                    "555.010.8899",
                    "Calle Resiliente 789",
                    "34",
                    tokenSintetico);

                if (!resRecuperado.Exito || !resRecuperado.PersistenciaEjecutada || !resRecuperado.RecuperadoDeIntentoPrevio ||
                    !svc.AltaConfirmada || resRecuperado.MiembroGuardado == null || resRecuperado.MiembroGuardado.id != 1 ||
                    repo.IntentosInsertar != 1 || repo.Insertados.Count != 1)
                {
                    fallos.Add("Reintento tras corte post-commit duplicó el alta o no recuperó el registro confirmado (Insertados=" + repo.Insertados.Count + ").");
                }
            }

            // 8. Validación defensiva en Miembro_Conexion antes de abrir SQL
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
}
'@

    try {
        [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
        $compileOut = & $cscExe /nologo /target:library "/out:$tempDll" /r:System.Data.dll /r:System.Configuration.dll /r:System.Xml.dll "$miembrosAgregarPath" "$miembrosConexionPath" "$vigenciaPath" "$notificadorPath" "$harnessPath" 2>&1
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
            $(if ($fallos.Count -eq 0) { "Todos los casos de validación, edición diferencial, corte post-commit y unicidad pasaron" } else { "Fallos: $($fallos -join ' | ')" })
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
                $cmdTable = $setupConn.CreateCommand()
                $cmdTable.CommandText = @"
CREATE TABLE dbo.Miembros
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    telefono NVARCHAR(20) NULL,
    direccion NVARCHAR(200) NULL,
    edad INT NULL,
    estado NVARCHAR(20) NULL CONSTRAINT DF_Miembros_Estado DEFAULT('Activo'),
    fechaRegistro DATETIME NOT NULL,
    fechaInicio DATETIME NULL,
    fechaFin DATETIME NULL,
    idMembresia BIGINT NULL,
    huella NVARCHAR(MAX) NULL
);
"@
                [void]$cmdTable.ExecuteNonQuery()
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
            try {
                $cmdCount = $verifyConn.CreateCommand()
                $cmdCount.CommandText = "SELECT COUNT(*) FROM dbo.Miembros;"

                # SQL Test A: Entradas inválidas no escriben en dbo.Miembros
                [void]$servicioAltaSql.RegistrarAlta("Socio Inválido", "555.010.2030", "Calle Prueba 123", "abc", $null, "Sin Membresía")
                [void]$servicioAltaSql.RegistrarAlta("Socio Inválido", "555.010.2030", "Calle Prueba 123", "150", $null, "Sin Membresía")
                [void]$servicioAltaSql.RegistrarAlta("Socio Inválido", "555.010.2030", "Calle Prueba 123", "", $null, "Sin Membresía")
                [void]$servicioAltaSql.RegistrarAlta(("A" * 101), "555.010.2030", "Calle Prueba 123", "28", $null, "Sin Membresía")
                $countA = [int]$cmdCount.ExecuteScalar()
                Assert-Check "SQL aislado - Entradas inválidas no escriben en dbo.Miembros" ($countA -eq 0) `
                    $(if ($countA -eq 0) { "0 filas insertadas tras 4 intentos inválidos" } else { "Se esperaban 0 filas, se encontraron $countA" })

                # SQL Test B: Fallo SQL simulado (rollback) + reintento + persistencia de placeholder no nulo en huella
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
                               ($countTrasFallo -eq 0)
                Assert-Check "SQL aislado - Fallo en alta conserva datos y habilita reintento" $okFalloAlta `
                    $(if ($okFalloAlta) { "Fallo controlado sin filas ($countTrasFallo) y con reintento explícito" } else { "Comportamiento inesperado en fallo SQL de alta" })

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

                # SQL Test C (BLOQUEANTE 3): INSERT confirmado en SQL seguido de corte de cliente -> reintento recupera sin duplicar
                $servicioCorteSql = [Activator]::CreateInstance($servicioType, @($conexionSql, $null))
                $conexionSql.SeamDespuesDeCommitInsert = [Action]{
                    throw (New-Object System.IO.IOException("Corte simulado de conexión tras COMMIT en SQL Server"))
                }

                $resCorteSql = $servicioCorteSql.RegistrarAlta("Socio Corte SQL", "555.010.7788", "Calle Corte 200", "33", "SYNTHETIC_PLACEHOLDER_CORTE_02", "Sin Membresía")
                $conexionSql.SeamDespuesDeCommitInsert = $null

                $resRetryCorteSql = $servicioCorteSql.RegistrarAlta("Socio Corte SQL", "555.010.7788", "Calle Corte 200", "33", "SYNTHETIC_PLACEHOLDER_CORTE_02", "Sin Membresía")

                $cmdCountCorte = $verifyConn.CreateCommand()
                $cmdCountCorte.CommandText = "SELECT COUNT(*) FROM dbo.Miembros WHERE nombre = N'Socio Corte SQL';"
                $countCorte = [int]$cmdCountCorte.ExecuteScalar()

                $okCorteSql = (-not $resCorteSql.Exito) -and $resCorteSql.PermitirReintento -and
                              $resRetryCorteSql.Exito -and $resRetryCorteSql.RecuperadoDeIntentoPrevio -and
                              $servicioCorteSql.AltaConfirmada -and ($resRetryCorteSql.MiembroGuardado.id -gt 0) -and
                              ($countCorte -eq 1)
                Assert-Check "SQL aislado - Reintento tras corte post-commit confirma sin duplicar fila" $okCorteSql `
                    $(if ($okCorteSql) { "INSERT confirmado + corte de cliente se recuperó en el reintento dejando exactamente 1 fila (id=$($resRetryCorteSql.MiembroGuardado.id))" } else { "Fallo en recuperación post-commit (CountCorte=$countCorte)" })

                # SQL Test D (BLOQUEANTE 1 + menor de vigencia): Edición parcial de registro histórico no revalida
                # campos sin cambios y NO sobrescribe vigencia (estado, fechaInicio, fechaFin) ni huella.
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

                $originalesSql = [Activator]::CreateInstance($originalesType, @("Socio Sintético SQL", "555.010.2030", "Av. Sintética 100", "", $null))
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

                $resFalloEdit = $servicioEditSql.GuardarEdicion($idSocio, "Socio Sintético SQL", "555.010.2030", "Calle Editada 200", "", $originalesSql)

                $cmdDropTrigUpd = $verifyConn.CreateCommand()
                $cmdDropTrigUpd.CommandText = "DROP TRIGGER dbo.TR_Miembros_SimularFalloUpdate;"
                [void]$cmdDropTrigUpd.ExecuteNonQuery()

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
                Assert-Check "SQL aislado - Edición diferencial conserva históricos, vigencia y huella" $okEditSql `
                    $(if ($okEditSql) { "Edición de dirección sobre socio histórico (teléfono con puntos y edad NULL) manejó fallo SQL, persistió al reintentar y preservó vigencia y huella" } else { "Fallo en flujo SQL de edición diferencial/vigencia" })
            } finally {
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
                    Write-Host "[WARN] No se pudo limpiar la base temporal [$testDbName]: $($_.Exception.Message)" -ForegroundColor Yellow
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
