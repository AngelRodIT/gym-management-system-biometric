[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$SqlUser = "",
    [string]$SqlPassword = "",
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

$ErrorActionPreference = "Stop"
$totalChecks = 0
$passedChecks = 0
$failedChecks = 0

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Pruebas Automatizadas: Cobro de Visitas (Issue #5)" -ForegroundColor Cyan
Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

function Assert-Check {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Message
    )
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

function Set-SqlCredenciales {
    param([System.Data.SqlClient.SqlConnectionStringBuilder]$Builder)
    if ([string]::IsNullOrWhiteSpace($SqlUser)) {
        $Builder["Integrated Security"] = $true
    } else {
        $Builder["Integrated Security"] = $false
        $Builder["User ID"] = $SqlUser
        $Builder["Pass" + "word"] = $SqlPassword
    }
}

function Invoke-SqlBatches {
    param(
        [string]$ConnectionString,
        [string]$SqlScript
    )
    $conn = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
    $conn.Open()
    try {
        foreach ($batch in [regex]::Split($SqlScript, '(?im)^\s*GO\s*$')) {
            if ([string]::IsNullOrWhiteSpace($batch)) { continue }
            $cmd = $conn.CreateCommand()
            $cmd.CommandTimeout = 120
            $cmd.CommandText = $batch
            [void]$cmd.ExecuteNonQuery()
        }
    } finally {
        $conn.Close()
        $conn.Dispose()
    }
}

try {
# ---------------------------------------------------------
# 1. Validación estática de VisitasView y capa Core
# ---------------------------------------------------------
Write-Host "`n--- Sección 1: Contratos estáticos de UI y Core ---" -ForegroundColor Yellow

$visitasAgregarPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Visitas_agregar.cs"
$visitasConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Visitas_conexion.cs"
$visitasViewXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\VisitasView.xaml"
$visitasViewCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\VisitasView.xaml.cs"

$allFilesExist = (Test-Path -LiteralPath $visitasAgregarPath) -and
                 (Test-Path -LiteralPath $visitasConexionPath) -and
                 (Test-Path -LiteralPath $visitasViewXamlPath) -and
                 (Test-Path -LiteralPath $visitasViewCsPath)

Assert-Check "Archivos de visitas presentes" $allFilesExist `
    $(if ($allFilesExist) { "Visitas_agregar.cs, Visitas_conexion.cs, VisitasView.xaml y VisitasView.xaml.cs existen" } else { "Falta alguno de los archivos esperados de visitas" })

if ($allFilesExist) {
    $agregarText = Get-Content -LiteralPath $visitasAgregarPath -Raw
    $conexionText = Get-Content -LiteralPath $visitasConexionPath -Raw
    $viewXamlText = Get-Content -LiteralPath $visitasViewXamlPath -Raw
    $viewCsText = Get-Content -LiteralPath $visitasViewCsPath -Raw

    $noDirectConvert = -not ($viewCsText -match 'Convert\.ToDecimal\s*\(')
    Assert-Check "VisitasView sin Convert.ToDecimal directo" $noDirectConvert `
        $(if ($noDirectConvert) { "VisitasView.xaml.cs no convierte txtPrecio directamente con Convert.ToDecimal" } else { "Se detectó Convert.ToDecimal directo en VisitasView.xaml.cs" })

    $usesServicio = $viewCsText -match 'VisitasCobroServicio' -and $viewCsText -match 'RegistrarCobro\s*\('
    Assert-Check "VisitasView delega en VisitasCobroServicio" $usesServicio `
        $(if ($usesServicio) { "VisitasView delega validación y persistencia en VisitasCobroServicio" } else { "VisitasView no invoca VisitasCobroServicio.RegistrarCobro" })

    $hasInlineErrors = ($viewXamlText -match 'x:Name="txtErrorNombre"') -and
                       ($viewXamlText -match 'x:Name="txtErrorPrecio"') -and
                       ($viewXamlText -match 'x:Name="txtErrorFecha"') -and
                       ($viewXamlText -match 'x:Name="borderEstadoFormulario"') -and
                       ($viewXamlText -match 'x:Name="txtEstadoFormulario"')
    Assert-Check "VisitasView define mensajes inline por campo y estado" $hasInlineErrors `
        $(if ($hasInlineErrors) { "Se encontraron los TextBlock inline para Nombre, Precio, Fecha y el banner de estado" } else { "Faltan controles inline de error/estado en VisitasView.xaml" })

    $hasMxnFormatInXaml = ($viewXamlText -match 'xml:lang="es-MX"') -and
                          ($viewXamlText -match 'StringFormat=C2,\s*ConverterCulture=es-MX') -and
                          ($viewXamlText -match 'StringFormat=dd/MM/yyyy,\s*ConverterCulture=es-MX')
    Assert-Check "VisitasView aplica moneda MXN y formato regional es-MX" $hasMxnFormatInXaml `
        $(if ($hasMxnFormatInXaml) { "VisitasView.xaml configura es-MX, formato C2 y fecha dd/MM/yyyy" } else { "Falta configuración de cultura es-MX o formatos en VisitasView.xaml" })

    $noUiInCore = -not (($agregarText + "`n" + $conexionText) -match '\bMessageBox\b|System\.Windows\.Forms')
    Assert-Check "Core de visitas sin MessageBox ni WinForms" $noUiInCore `
        $(if ($noUiInCore) { "Visitas_agregar.cs y Visitas_conexion.cs están desacoplados de UI" } else { "Se detectó acoplamiento a UI en Core de visitas" })

    $conexionHardened = ($conexionText -match 'VisitasValidador\.ValidarVisita') -and
                        (-not ($conexionText -match 'filasAfectadas\s*<=\s*0')) -and
                        ($conexionText -match 'OUTPUT\s+INSERTED\.id\s+INTO\s+@Insertado') -and
                        ($conexionText -match 'SqlDbType\.Decimal') -and
                        ($conexionText -match '<\s*@FinMesExclusivo')
    Assert-Check "Visitas_conexion valida, tipa parámetros, usa OUTPUT INTO, tolera NOCOUNT ON y usa rango semiabierto" $conexionHardened `
        $(if ($conexionHardened) { "Visitas_conexion valida antes de SQL, usa parámetros tipados y OUTPUT INSERTED.id INTO @Insertado, no rechaza ExecuteNonQuery() == -1 (SET NOCOUNT ON) y aplica < @FinMesExclusivo" } else { "Falta alguna salvaguarda (OUTPUT INTO @Insertado, validación o rango semiabierto) en Visitas_conexion.cs" })

    $selfScriptPath = Join-Path $RepoRoot "scripts\test-visitas.ps1"
    $selfScriptText = Get-Content -LiteralPath $selfScriptPath -Raw
    $usesQuotenameForDb = ($selfScriptText -match "N'CREATE DATABASE '\s*\+\s*@quotedDb") -and
                          ($selfScriptText -match "N'ALTER DATABASE '\s*\+\s*@quotedDb") -and
                          ($selfScriptText -match "N'DROP DATABASE '\s*\+\s*@quotedDb") -and
                          ($selfScriptText -match 'QUOTENAME\(@dbName\)') -and
                          (-not ($selfScriptText -match 'CREATE\s+DATABASE\s+\[\$testDbName\]')) -and
                          (-not ($selfScriptText -match 'DROP\s+DATABASE\s+\[\$testDbName\]'))
    Assert-Check "test-visitas.ps1 usa QUOTENAME(@dbName) al crear/eliminar BD aislada" $usesQuotenameForDb `
        $(if ($usesQuotenameForDb) { "CREATE/ALTER/DROP DATABASE usan QUOTENAME(@dbName) parametrizado sin interpolación directa de -DatabaseName" } else { "Se detectó interpolación directa de -DatabaseName sin QUOTENAME en scripts/test-visitas.ps1" })
}

# ---------------------------------------------------------
# 2. Pruebas unitarias y de seams compiladas en fresco vía csc.exe
# ---------------------------------------------------------
Write-Host "`n--- Sección 2: Pruebas unitarias y seams de validación/cobro ---" -ForegroundColor Yellow

function Find-RoslynCsc {
    $vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vsWhere) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $installPaths = & $vsWhere -all -products * -requires Microsoft.Component.MSBuild -property installationPath 2>$null
        } finally {
            $ErrorActionPreference = $prevEap
        }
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
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("VisitasTests_" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $harnessPath = Join-Path $tempDir "VisitasTestHarness.cs"
    $sesionHarnessPath = Join-Path $tempDir "VisitasSesionSqlHarness.cs"
    $tempDll = Join-Path $tempDir "VisitasTests.dll"

    $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Markup;
using System.Windows.Threading;
using Gym_System.Core;
using Sistema_Gimnasio;

namespace Sistema_Gimnasio
{
    public partial class VisitasView
    {
        internal TextBox txtSearch;
        internal TextBox txtNombre;
        internal TextBlock txtErrorNombre;
        internal TextBox txtPrecio;
        internal TextBlock txtErrorPrecio;
        internal DatePicker datePickerPago;
        internal TextBlock txtErrorFecha;
        internal Button regPagoButton;
        internal Border borderEstadoFormulario;
        internal TextBlock txtEstadoFormulario;
        internal DataGrid visitasDataGrid;

        private void InitializeComponent()
        {
            Language = XmlLanguage.GetLanguage("es-MX");

            txtSearch = new TextBox();
            txtSearch.TextChanged += txtSearch_TextChanged;

            txtNombre = new TextBox { MaxLength = 100 };
            txtNombre.TextChanged += txtNombre_TextChanged;
            txtErrorNombre = new TextBlock { Visibility = Visibility.Collapsed };

            txtPrecio = new TextBox();
            txtPrecio.TextChanged += txtPrecio_TextChanged;
            txtErrorPrecio = new TextBlock { Visibility = Visibility.Collapsed };

            datePickerPago = new DatePicker();
            datePickerPago.SelectedDateChanged += datePickerPago_SelectedDateChanged;
            datePickerPago.DateValidationError += datePickerPago_DateValidationError;
            txtErrorFecha = new TextBlock { Visibility = Visibility.Collapsed };

            regPagoButton = new Button { Content = "Registrar Pago" };
            regPagoButton.Click += regPagoButton_Click;

            txtEstadoFormulario = new TextBlock();
            borderEstadoFormulario = new Border
            {
                Child = txtEstadoFormulario,
                Visibility = Visibility.Collapsed
            };

            visitasDataGrid = new DataGrid();
            visitasDataGrid.SelectionChanged += visitasDataGrid_SelectionChanged;

            StackPanel panel = new StackPanel();
            panel.Children.Add(txtNombre);
            panel.Children.Add(txtErrorNombre);
            panel.Children.Add(txtPrecio);
            panel.Children.Add(txtErrorPrecio);
            panel.Children.Add(datePickerPago);
            panel.Children.Add(txtErrorFecha);
            panel.Children.Add(regPagoButton);
            panel.Children.Add(borderEstadoFormulario);
            panel.Children.Add(visitasDataGrid);

            Content = panel;
        }
    }
}

namespace Gym_System.Tests
{
    public sealed class RepositorioVisitasFalso : IRepositorioVisitas
    {
        public int Invocaciones { get; private set; }
        public List<Visitas_agregar> Registradas { get; } = new List<Visitas_agregar>();
        public Exception ErrorSimulado { get; set; }

        public void InsertarVisita(Visitas_agregar visita)
        {
            Invocaciones++;
            if (ErrorSimulado != null)
            {
                throw ErrorSimulado;
            }
            Registradas.Add(visita);
        }
    }

    internal sealed class RepositorioAuditoriaNoOp : IRepositorioAuditoria
    {
        public long Insertar(EventoAuditoria evento) { return 1L; }
        public List<EventoAuditoria> Consultar(DateTime? desdeUtc, DateTime? hastaUtc, string categoria, string trimestre, bool incluirArchivados, int limite) { return new List<EventoAuditoria>(); }
        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral() { return new List<ResumenTrimestreAuditoria>(); }
        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc, EventoAuditoria eventoArchivo) { return 0; }
    }

    public sealed class ComandoFalsoNocount : IDbCommand
    {
        public int RetornoExecuteNonQuery { get; set; } = -1;
        public Exception ErrorSimulado { get; set; }
        public int InvocacionesExecuteNonQuery { get; private set; }

        public IDbConnection Connection { get; set; }
        public IDbTransaction Transaction { get; set; }
        public string CommandText { get; set; }
        public int CommandTimeout { get; set; }
        public CommandType CommandType { get; set; }
        public IDataParameterCollection Parameters { get { return null; } }
        public UpdateRowSource UpdatedRowSource { get; set; }

        public void Prepare() { }
        public void Cancel() { }
        public IDbDataParameter CreateParameter() { return null; }

        public int ExecuteNonQuery()
        {
            InvocacionesExecuteNonQuery++;
            if (ErrorSimulado != null)
            {
                throw ErrorSimulado;
            }
            return RetornoExecuteNonQuery;
        }

        public IDataReader ExecuteReader() { return null; }
        public IDataReader ExecuteReader(CommandBehavior behavior) { return null; }
        public object ExecuteScalar() { return null; }
        public void Dispose() { }
    }

    public sealed class RepositorioViaComando : IRepositorioVisitas
    {
        private readonly IDbCommand _comando;

        public RepositorioViaComando(IDbCommand comando)
        {
            _comando = comando;
        }

        public void InsertarVisita(Visitas_agregar visita)
        {
            Visitas_conexion.EjecutarInsercion(_comando);
        }
    }

    public static class VisitasSuiteRunner
    {
        public static IDisposable IniciarSesionSqlAislada(long operadorId, string usuario, string connectionString)
        {
            DateTime ahora = DateTime.UtcNow;
            Operadores_conexion repoOperadores = new Operadores_conexion(connectionString);
            Autorizacion.ConfigurarValidadorOperador(id => repoOperadores.ObtenerPorId(id));
            OperadorAutenticado op = new OperadorAutenticado(
                operadorId,
                usuario,
                "Administracion SQL Aislada",
                RolOperador.Admin, // cobra con fechas fijas (#78)
                ahora);
            IDisposable scope = SesionOperador.UsarContextoTemporal(op, ahora);
            return new RestablecedorSesionSql(scope);
        }

        private sealed class RestablecedorSesionSql : IDisposable
        {
            private readonly IDisposable _scope;
            public RestablecedorSesionSql(IDisposable scope) { _scope = scope; }
            public void Dispose()
            {
                try { _scope.Dispose(); }
                finally { Autorizacion.RestablecerValidadorPorDefecto(); }
            }
        }

        public static List<string> EjecutarPruebasUnitarias()
        {
            DateTime ahora = DateTime.UtcNow;
            Auditoria.ConfigurarRepositorio(new RepositorioAuditoriaNoOp());
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                id,
                "recep.visitas.test",
                "Recepcion Pruebas Visitas",
                RolOperador.Recepcion,
                true,
                false,
                ahora));
            OperadorAutenticado recepPrueba = new OperadorAutenticado(
                1L,
                "recep.visitas.test",
                "Recepcion Pruebas Visitas",
                RolOperador.Recepcion,
                ahora);
            using (SesionOperador.UsarContextoTemporal(recepPrueba))
            {
                try
                {
                    return EjecutarPruebasUnitariasInterno();
                }
                finally
                {
                    Autorizacion.RestablecerValidadorPorDefecto();
                    Auditoria.RestablecerRepositorioPorDefecto();
                }
            }
        }

        private static List<string> EjecutarPruebasUnitariasInterno()
        {
            List<string> fallos = new List<string>();
            DateTime fechaValida = new DateTime(2026, 7, 23);

            // 1. Precio vacío -> error junto al campo, sin escribir en repositorio
            VerificarRechazo(fallos, "Precio vacío", "Visitante Prueba", "", fechaValida, false, exigirPrecio: true);
            VerificarRechazo(fallos, "Precio solo espacios", "Visitante Prueba", "   ", fechaValida, false, exigirPrecio: true);

            // 2. Formato inválido -> error junto al campo, sin escribir en repositorio
            string[] formatosInvalidos = new[] { "abc", "50,50", "1,23,456", "50..00", "50.", ".", "$.", "-.", "..50", ".505", "50.123", "$", "50 pesos", "+50", "100000000.00" };
            foreach (string invalido in formatosInvalidos)
            {
                VerificarRechazo(fallos, "Formato inválido (" + invalido + ")", "Visitante Prueba", invalido, fechaValida, false, exigirPrecio: true);
            }

            // 3. Importe negativo -> error de importe negativo junto al campo, sin escribir en repositorio
            string[] negativos = new[] { "-1", "-50.00", "-$25.50", "$-10", "-0.01", "-0", "-.50", "-$.50", "$-.50" };
            foreach (string neg in negativos)
            {
                RepositorioVisitasFalso repoNeg = new RepositorioVisitasFalso();
                VisitasCobroServicio svcNeg = new VisitasCobroServicio(repoNeg);
                VisitasCobroResultado resNeg = svcNeg.RegistrarCobro("Visitante Prueba", neg, fechaValida, false);
                if (resNeg.Exito || resNeg.PersistenciaEjecutada || !resNeg.ConservarFormulario ||
                    repoNeg.Invocaciones != 0 || resNeg.MensajeConfirmacion != null ||
                    string.IsNullOrWhiteSpace(resNeg.Validacion.ErrorPrecio) ||
                    resNeg.Validacion.ErrorPrecio.IndexOf("negativo", StringComparison.OrdinalIgnoreCase) < 0)
                {
                    fallos.Add("Importe negativo (" + neg + ") no produjo el rechazo esperado.");
                }
            }

            // 4. Fecha faltante, texto de fecha inválido y fecha fuera de rango SQL DATETIME
            VerificarRechazo(fallos, "Fecha faltante (null)", "Visitante Prueba", "50.00", null, false, exigirFecha: true);
            VerificarRechazo(fallos, "Fecha texto inválido", "Visitante Prueba", "50.00", fechaValida, true, exigirFecha: true);
            VerificarRechazo(fallos, "Fecha anterior a 1753", "Visitante Prueba", "50.00", new DateTime(1700, 1, 1), false, exigirFecha: true);

            // 5. Nombre vacío o mayor a 100 caracteres
            VerificarRechazo(fallos, "Nombre vacío", "   ", "50.00", fechaValida, false, exigirNombre: true);
            VerificarRechazo(fallos, "Nombre > 100 chars", new string('A', 101), "50.00", fechaValida, false, exigirNombre: true);

            // 6. Múltiples errores simultáneos
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("", "abc", null, false);
                if (res.Exito || repo.Invocaciones != 0 ||
                    string.IsNullOrWhiteSpace(res.Validacion.ErrorNombre) ||
                    string.IsNullOrWhiteSpace(res.Validacion.ErrorPrecio) ||
                    string.IsNullOrWhiteSpace(res.Validacion.ErrorFecha))
                {
                    fallos.Add("Errores múltiples no reportaron mensajes simultáneos en Nombre, Precio y Fecha.");
                }
            }

            // 7. Moneda MXN y formato acordado + flujo válido con confirmación después de persistir
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("  Visitante Sintético 01  ", "$1,250.50", fechaValida, false);
                if (!res.Exito || !res.PersistenciaEjecutada || res.ConservarFormulario ||
                    repo.Invocaciones != 1 || repo.Registradas.Count != 1 ||
                    repo.Registradas[0].Nombre != "Visitante Sintético 01" ||
                    repo.Registradas[0].Precio != 1250.50m ||
                    repo.Registradas[0].Fecha != fechaValida.Date ||
                    string.IsNullOrWhiteSpace(res.MensajeConfirmacion) ||
                    res.MensajeConfirmacion.IndexOf("$1,250.50 MXN", StringComparison.Ordinal) < 0 ||
                    res.MensajeConfirmacion.IndexOf("23/07/2026", StringComparison.Ordinal) < 0)
                {
                    fallos.Add("Flujo válido MXN ($1,250.50) no persistió o no generó confirmación esperada.");
                }
            }

            // 8. Importe 0.00 (cortesía) e importes decimales sin cero inicial (.50, .5, $.50, .00) aceptados y formateados
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("Visitante Cortesía", "0.00", fechaValida, false);
                if (!res.Exito || repo.Invocaciones != 1 || repo.Registradas[0].Precio != 0.00m)
                {
                    fallos.Add("Importe 0.00 no fue aceptado como pase no negativo.");
                }

                string[] decimalesSinCero = new[] { ".50", ".5", "$.50", " .50 " };
                foreach (string entrada in decimalesSinCero)
                {
                    RepositorioVisitasFalso repoDec = new RepositorioVisitasFalso();
                    VisitasCobroServicio svcDec = new VisitasCobroServicio(repoDec);
                    VisitasCobroResultado resDec = svcDec.RegistrarCobro("Visitante Decimal", entrada, fechaValida, false);
                    if (!resDec.Exito || !resDec.PersistenciaEjecutada || resDec.ConservarFormulario ||
                        repoDec.Invocaciones != 1 || repoDec.Registradas.Count != 1 ||
                        repoDec.Registradas[0].Precio != 0.50m ||
                        string.IsNullOrWhiteSpace(resDec.MensajeConfirmacion) ||
                        resDec.MensajeConfirmacion.IndexOf("$0.50 MXN", StringComparison.Ordinal) < 0)
                    {
                        fallos.Add("Importe decimal sin cero inicial (" + entrada + ") no fue aceptado como 0.50 MXN.");
                    }
                }

                RepositorioVisitasFalso repoCeroDec = new RepositorioVisitasFalso();
                VisitasCobroServicio svcCeroDec = new VisitasCobroServicio(repoCeroDec);
                VisitasCobroResultado resCeroDec = svcCeroDec.RegistrarCobro("Visitante Cero Decimal", ".00", fechaValida, false);
                if (!resCeroDec.Exito || repoCeroDec.Invocaciones != 1 || repoCeroDec.Registradas[0].Precio != 0.00m)
                {
                    fallos.Add("Importe .00 no fue aceptado como 0.00 MXN.");
                }
            }

            // 9. Error de persistencia SQL -> conserva formulario y NO muestra confirmación
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso
                {
                    ErrorSimulado = new InvalidOperationException("Timeout simulado en SQL Server")
                };
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("Visitante Sintético 02", "80.00", fechaValida, false);
                if (res.Exito || res.PersistenciaEjecutada || !res.ConservarFormulario ||
                    repo.Invocaciones != 1 || res.MensajeConfirmacion != null ||
                    string.IsNullOrWhiteSpace(res.ErrorPersistencia) ||
                    res.ErrorPersistencia.IndexOf("conservaron", StringComparison.OrdinalIgnoreCase) < 0)
                {
                    fallos.Add("Fallo de persistencia no conservó formulario o emitió confirmación indebida.");
                }
            }

            // 10. Validación defensiva en Visitas_conexion.InsertarVisita antes de abrir SQL
            {
                Visitas_conexion conexion = new Visitas_conexion("Server=.;Database=NoUsadaEnValidacion;Integrated Security=True;");
                bool lanzoArgumentException = false;
                try
                {
                    conexion.InsertarVisita(new Visitas_agregar { Nombre = "Prueba", Precio = -10m, Fecha = fechaValida });
                }
                catch (ArgumentException)
                {
                    lanzoArgumentException = true;
                }
                if (!lanzoArgumentException)
                {
                    fallos.Add("Visitas_conexion.InsertarVisita no rechazó defensivamente un precio negativo antes de SQL.");
                }
            }

            // 11. SET NOCOUNT ON (ExecuteNonQuery() devuelve -1) debe considerarse éxito sin duplicar en reintento
            {
                ComandoFalsoNocount cmdNocount = new ComandoFalsoNocount { RetornoExecuteNonQuery = -1 };
                RepositorioViaComando repoNocount = new RepositorioViaComando(cmdNocount);
                VisitasCobroServicio svcNocount = new VisitasCobroServicio(repoNocount);
                VisitasCobroResultado resNocount = svcNocount.RegistrarCobro("Visitante NOCOUNT", "75.00", fechaValida, false);
                if (!resNocount.Exito || !resNocount.PersistenciaEjecutada || resNocount.ConservarFormulario ||
                    cmdNocount.InvocacionesExecuteNonQuery != 1 ||
                    string.IsNullOrWhiteSpace(resNocount.MensajeConfirmacion) ||
                    resNocount.ErrorPersistencia != null)
                {
                    fallos.Add("ExecuteNonQuery() == -1 (SET NOCOUNT ON) no se trató como éxito; habría conservado el formulario y duplicado el cobro.");
                }

                ComandoFalsoNocount cmdFallo = new ComandoFalsoNocount
                {
                    ErrorSimulado = new InvalidOperationException("Error SQL simulado bajo NOCOUNT")
                };
                VisitasCobroServicio svcFallo = new VisitasCobroServicio(new RepositorioViaComando(cmdFallo));
                VisitasCobroResultado resFallo = svcFallo.RegistrarCobro("Visitante NOCOUNT Fallo", "75.00", fechaValida, false);
                if (resFallo.Exito || resFallo.PersistenciaEjecutada || !resFallo.ConservarFormulario ||
                    resFallo.MensajeConfirmacion != null || string.IsNullOrWhiteSpace(resFallo.ErrorPersistencia))
                {
                    fallos.Add("Una excepción real en EjecutarInsercion no conservó el formulario ni suprimió la confirmación.");
                }
            }

            return fallos;
        }

        public static Visitas_conexion CrearConexionConNocountOn(string connectionString)
        {
            return new Visitas_conexion(connectionString, conn =>
            {
                using (SqlCommand cmd = new SqlCommand("SET NOCOUNT ON;", conn))
                {
                    cmd.ExecuteNonQuery();
                }
            });
        }

        public static List<string> EjecutarPruebasFormularioWpf()
        {
            List<string> fallos = new List<string>();
            Exception errorSta = null;

            DateTime ahora = DateTime.UtcNow;
            Auditoria.ConfigurarRepositorio(new RepositorioAuditoriaNoOp());
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                id,
                "recep.visitas.wpf",
                "Recepcion Pruebas WPF",
                RolOperador.Admin, // elige la fecha (#78)
                true,
                false,
                ahora));
            OperadorAutenticado recepPrueba = new OperadorAutenticado(
                1L,
                "recep.visitas.wpf",
                "Recepcion Pruebas WPF",
                RolOperador.Admin, // elige la fecha (#78)
                ahora);

            using (SesionOperador.UsarContextoTemporal(recepPrueba))
            {
                try
                {
                    Thread hiloSta = new Thread(() =>
                    {
                        try
                        {
                            EjecutarEscenariosDatePickerWpf(fallos);
                        }
                        catch (Exception ex)
                        {
                            errorSta = ex;
                        }
                        finally
                        {
                            Dispatcher.CurrentDispatcher.InvokeShutdown();
                        }
                    });

                    hiloSta.SetApartmentState(ApartmentState.STA);
                    hiloSta.Start();
                    hiloSta.Join();
                }
                finally
                {
                    Autorizacion.RestablecerValidadorPorDefecto();
                    Auditoria.RestablecerRepositorioPorDefecto();
                }
            }

            if (errorSta != null)
            {
                fallos.Add("Excepción al ejecutar pruebas WPF de VisitasView: " + errorSta.Message);
            }

            return fallos;
        }

        public static List<string> EjecutarPruebasFormularioRetencionWpf()
        {
            List<string> fallos = new List<string>();
            Exception errorSta = null;

            DateTime ahora = DateTime.UtcNow;
            Auditoria.ConfigurarRepositorio(new RepositorioAuditoriaNoOp());
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                id,
                "recep.visitas.wpf.form",
                "Recepcion Pruebas WPF Formulario",
                RolOperador.Admin, // elige la fecha (#78)
                true,
                false,
                ahora));
            OperadorAutenticado recepPrueba = new OperadorAutenticado(
                1L,
                "recep.visitas.wpf.form",
                "Recepcion Pruebas WPF Formulario",
                RolOperador.Admin, // elige la fecha (#78)
                ahora);

            using (SesionOperador.UsarContextoTemporal(recepPrueba))
            {
                try
                {
                    Thread hiloSta = new Thread(() =>
                    {
                        try
                        {
                            EjecutarEscenariosRetencionYMensajesWpf(fallos);
                        }
                        catch (Exception ex)
                        {
                            errorSta = ex;
                        }
                        finally
                        {
                            Dispatcher.CurrentDispatcher.InvokeShutdown();
                        }
                    });

                    hiloSta.SetApartmentState(ApartmentState.STA);
                    hiloSta.Start();
                    hiloSta.Join();
                }
                finally
                {
                    Autorizacion.RestablecerValidadorPorDefecto();
                    Auditoria.RestablecerRepositorioPorDefecto();
                }
            }

            if (errorSta != null)
            {
                fallos.Add("Excepción al ejecutar pruebas WPF de retención/mensajes de VisitasView: " + errorSta.Message);
            }

            return fallos;
        }

        private static void EjecutarEscenariosRetencionYMensajesWpf(List<string> fallos)
        {
            DateTime fechaPrevia = new DateTime(2026, 7, 23);

            // Escenario WPF 3a: Precio vacío -> mensaje inline solo en txtErrorPrecio y retención de los 3 controles
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.ApplyTemplate();
                view.txtNombre.Text = "Visitante Sin Precio";
                view.txtPrecio.Text = "";
                view.datePickerPago.SelectedDate = fechaPrevia;

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 0)
                {
                    fallos.Add("WPF 3a (precio vacío): intentó escribir en repositorio.");
                }
                if (view.txtErrorPrecio.Visibility != Visibility.Visible || string.IsNullOrWhiteSpace(view.txtErrorPrecio.Text) ||
                    view.txtErrorNombre.Visibility != Visibility.Collapsed || view.txtErrorFecha.Visibility != Visibility.Collapsed ||
                    view.borderEstadoFormulario.Visibility != Visibility.Collapsed)
                {
                    fallos.Add("WPF 3a (precio vacío): mensajes por campo o estado incorrectos.");
                }
                if (view.txtNombre.Text != "Visitante Sin Precio" || view.txtPrecio.Text != "" ||
                    view.datePickerPago.SelectedDate != fechaPrevia)
                {
                    fallos.Add("WPF 3a (precio vacío): no conservó los 3 controles del formulario.");
                }
            }

            // Escenario WPF 3b: Formato inválido (50,50) -> mensaje inline en txtErrorPrecio y retención de los 3 controles
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.ApplyTemplate();
                view.txtNombre.Text = "Visitante Formato";
                view.txtPrecio.Text = "50,50";
                view.datePickerPago.SelectedDate = fechaPrevia;

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 0 ||
                    view.txtErrorPrecio.Visibility != Visibility.Visible || string.IsNullOrWhiteSpace(view.txtErrorPrecio.Text) ||
                    view.txtErrorNombre.Visibility != Visibility.Collapsed || view.txtErrorFecha.Visibility != Visibility.Collapsed ||
                    view.txtNombre.Text != "Visitante Formato" || view.txtPrecio.Text != "50,50" ||
                    view.datePickerPago.SelectedDate != fechaPrevia)
                {
                    fallos.Add("WPF 3b (formato inválido): no mostró error en Precio o no conservó los 3 controles.");
                }
            }

            // Escenario WPF 3c: Importe negativo (-25.00) -> mensaje inline de negativo en txtErrorPrecio y retención de los 3 controles
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.ApplyTemplate();
                view.txtNombre.Text = "Visitante Negativo";
                view.txtPrecio.Text = "-25.00";
                view.datePickerPago.SelectedDate = fechaPrevia;

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 0 ||
                    view.txtErrorPrecio.Visibility != Visibility.Visible ||
                    view.txtErrorPrecio.Text.IndexOf("negativo", StringComparison.OrdinalIgnoreCase) < 0 ||
                    view.txtErrorNombre.Visibility != Visibility.Collapsed || view.txtErrorFecha.Visibility != Visibility.Collapsed ||
                    view.txtNombre.Text != "Visitante Negativo" || view.txtPrecio.Text != "-25.00" ||
                    view.datePickerPago.SelectedDate != fechaPrevia)
                {
                    fallos.Add("WPF 3c (importe negativo): no mostró error de importe negativo o no conservó los 3 controles.");
                }
            }

            // Escenario WPF 3d: Fecha faltante (null) -> mensaje inline en txtErrorFecha y retención de los 3 controles
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.ApplyTemplate();
                view.txtNombre.Text = "Visitante Sin Fecha";
                view.txtPrecio.Text = "50.00";
                view.datePickerPago.SelectedDate = null;

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 0 ||
                    view.txtErrorFecha.Visibility != Visibility.Visible || string.IsNullOrWhiteSpace(view.txtErrorFecha.Text) ||
                    view.txtErrorNombre.Visibility != Visibility.Collapsed || view.txtErrorPrecio.Visibility != Visibility.Collapsed ||
                    view.txtNombre.Text != "Visitante Sin Fecha" || view.txtPrecio.Text != "50.00" ||
                    view.datePickerPago.SelectedDate.HasValue)
                {
                    fallos.Add(
                        "WPF 3d (fecha faltante): inv=" + repo.Invocaciones +
                        ", errFecha=" + view.txtErrorFecha.Visibility +
                        " ('" + view.txtErrorFecha.Text + "'), dpText='" + view.datePickerPago.Text +
                        "', sel=" + view.datePickerPago.SelectedDate);
                }
            }

            // Escenario WPF 3e: Los 3 campos inválidos simultáneamente -> los 3 mensajes inline visibles, limpieza al editar cada campo,
            //                   y registro exitoso aceptando '.50' con confirmación posterior y limpieza del formulario.
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.ApplyTemplate();
                view.txtNombre.Text = "";
                view.txtPrecio.Text = "abc";
                view.datePickerPago.SelectedDate = null;

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 0 ||
                    view.txtErrorNombre.Visibility != Visibility.Visible || string.IsNullOrWhiteSpace(view.txtErrorNombre.Text) ||
                    view.txtErrorPrecio.Visibility != Visibility.Visible || string.IsNullOrWhiteSpace(view.txtErrorPrecio.Text) ||
                    view.txtErrorFecha.Visibility != Visibility.Visible || string.IsNullOrWhiteSpace(view.txtErrorFecha.Text) ||
                    view.borderEstadoFormulario.Visibility != Visibility.Collapsed ||
                    view.txtNombre.Text != "" || view.txtPrecio.Text != "abc" || view.datePickerPago.SelectedDate.HasValue)
                {
                    fallos.Add(
                        "WPF 3e (3 errores simultáneos): inv=" + repo.Invocaciones +
                        ", errNom=" + view.txtErrorNombre.Visibility +
                        ", errPre=" + view.txtErrorPrecio.Visibility +
                        ", errFec=" + view.txtErrorFecha.Visibility +
                        ", dpText='" + view.datePickerPago.Text + "'");
                }

                // Corregir campo por campo debe limpiar el mensaje inline correspondiente
                view.txtNombre.Text = "Visitante Corregido";
                if (view.txtErrorNombre.Visibility != Visibility.Collapsed)
                {
                    fallos.Add("WPF 3e: editar txtNombre no limpió txtErrorNombre.");
                }

                view.txtPrecio.Text = ".50";
                if (view.txtErrorPrecio.Visibility != Visibility.Collapsed)
                {
                    fallos.Add("WPF 3e: editar txtPrecio no limpió txtErrorPrecio.");
                }

                view.datePickerPago.SelectedDate = fechaPrevia;
                if (view.txtErrorFecha.Visibility != Visibility.Collapsed)
                {
                    fallos.Add("WPF 3e: seleccionar fecha válida no limpió txtErrorFecha.");
                }

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                if (repo.Invocaciones != 1 || repo.Registradas.Count != 1 ||
                    repo.Registradas[0].Nombre != "Visitante Corregido" ||
                    repo.Registradas[0].Precio != 0.50m ||
                    repo.Registradas[0].Fecha != fechaPrevia ||
                    view.borderEstadoFormulario.Visibility != Visibility.Visible ||
                    view.txtEstadoFormulario.Text.IndexOf("$0.50 MXN", StringComparison.Ordinal) < 0 ||
                    view.txtNombre.Text.Length != 0 || view.txtPrecio.Text.Length != 0 ||
                    view.datePickerPago.SelectedDate != DateTime.Today)
                {
                    fallos.Add("WPF 3e (corrección con .50): no persistió 0.50 MXN, no confirmó o no limpió el formulario.");
                }
            }

            // Escenario WPF 4: Fallo de persistencia SQL conserva exactamente los 3 controles sin confirmación y permite reintento exitoso
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso
                {
                    ErrorSimulado = new InvalidOperationException("Fallo SQL simulado en formulario WPF")
                };
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.ApplyTemplate();
                view.txtNombre.Text = "Visitante Fallo WPF";
                view.txtPrecio.Text = "$120.50";
                view.datePickerPago.SelectedDate = fechaPrevia;

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 1 ||
                    view.borderEstadoFormulario.Visibility != Visibility.Visible ||
                    view.txtEstadoFormulario.Text.IndexOf("conservaron", StringComparison.OrdinalIgnoreCase) < 0 ||
                    view.txtEstadoFormulario.Text.IndexOf("Fallo SQL simulado en formulario WPF", StringComparison.Ordinal) < 0 ||
                    view.txtEstadoFormulario.Text.IndexOf("Visita registrada correctamente", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    view.txtErrorNombre.Visibility != Visibility.Collapsed ||
                    view.txtErrorPrecio.Visibility != Visibility.Collapsed ||
                    view.txtErrorFecha.Visibility != Visibility.Collapsed ||
                    view.txtNombre.Text != "Visitante Fallo WPF" ||
                    view.txtPrecio.Text != "$120.50" ||
                    view.datePickerPago.SelectedDate != fechaPrevia)
                {
                    fallos.Add("WPF 4 (fallo persistencia): no conservó los 3 controles o emitió confirmación indebida.");
                }

                // Reintento tras resolverse el fallo SQL sin reingresar datos
                repo.ErrorSimulado = null;
                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 2 || repo.Registradas.Count != 1 ||
                    repo.Registradas[0].Nombre != "Visitante Fallo WPF" ||
                    repo.Registradas[0].Precio != 120.50m ||
                    repo.Registradas[0].Fecha != fechaPrevia ||
                    view.borderEstadoFormulario.Visibility != Visibility.Visible ||
                    view.txtEstadoFormulario.Text.IndexOf("Visita registrada correctamente", StringComparison.OrdinalIgnoreCase) < 0 ||
                    view.txtEstadoFormulario.Text.IndexOf("$120.50 MXN", StringComparison.Ordinal) < 0 ||
                    view.txtNombre.Text.Length != 0 || view.txtPrecio.Text.Length != 0 ||
                    view.datePickerPago.SelectedDate != DateTime.Today)
                {
                    fallos.Add("WPF 4 (reintento tras fallo): no guardó los datos conservados ni limpió tras confirmar.");
                }
            }

            // Escenario WPF 5 (#78): recepción ve la fecha sin poder cambiarla; si el servidor ya está en otro día, reconfirma con la nueva
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                if (!new VisitasView(repo).datePickerPago.IsEnabled)
                {
                    fallos.Add("WPF 5: administración no puede cambiar la fecha.");
                }

                OperadorAutenticado recepcion = new OperadorAutenticado(2L, "recep.visitas.fecha", "Recepcion Fecha", RolOperador.Recepcion, DateTime.UtcNow);
                Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.visitas.fecha", "Recepcion Fecha", RolOperador.Recepcion, true, false, DateTime.UtcNow));
                using (SesionOperador.UsarContextoTemporal(recepcion))
                {
                    VisitasView view = new VisitasView(repo);
                    if (view.datePickerPago.IsEnabled || !view.datePickerPago.SelectedDate.HasValue ||
                        System.Windows.Automation.AutomationProperties.GetName(view.datePickerPago) != "Fecha de pago. " + FechaCobro.AvisoSoloAdministrador ||
                        !ToolTipService.GetShowOnDisabled(view.datePickerPago))
                    {
                        fallos.Add("WPF 5: recepción puede cambiar la fecha, no la ve o falta el motivo accesible.");
                    }

                    DateTime nueva = view.datePickerPago.SelectedDate.Value.AddDays(1);
                    repo.ErrorSimulado = new FechaCobroNoPermitidaException(view.datePickerPago.SelectedDate.Value, nueva);
                    view.txtNombre.Text = "Visitante Medianoche";
                    view.txtPrecio.Text = "80";
                    view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                    if (repo.Registradas.Count != 0 || view.datePickerPago.SelectedDate != nueva || view.txtNombre.Text != "Visitante Medianoche" || view.txtPrecio.Text != "80" ||
                        view.txtEstadoFormulario.Text != repo.ErrorSimulado.Message)
                    {
                        fallos.Add("WPF 5: tras la medianoche no pidió confirmar con la fecha nueva o perdió los datos: " + view.txtEstadoFormulario.Text);
                    }

                    repo.ErrorSimulado = null;
                    view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                    if (repo.Registradas.Count != 1 || repo.Registradas[0].Fecha != nueva || view.txtNombre.Text.Length != 0 || view.datePickerPago.SelectedDate != nueva)
                    {
                        fallos.Add("WPF 5: no guardó con la fecha nueva al confirmar otra vez o volvió a la del equipo.");
                    }
                }
            }
        }

        private static void EjecutarEscenariosDatePickerWpf(List<string> fallos)
        {
            DateTime fechaPrevia = new DateTime(2026, 7, 23);

            // Escenario WPF 1: Con fecha previa seleccionada, escribir 31/02/2026 (DateValidationError + rollback WPF)
            // y pulsar Registrar Pago debe bloquear el guardado, mantener el texto digitado y el estado de error.
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.SelectedDate = fechaPrevia;
                view.datePickerPago.ApplyTemplate();

                DatePickerTextBox textBox = view.datePickerPago.Template != null
                    ? view.datePickerPago.Template.FindName("PART_TextBox", view.datePickerPago) as DatePickerTextBox
                    : null;

                view.txtNombre.Text = "Visitante Fecha Invalida";
                view.txtPrecio.Text = "50.00";

                // Dispara la ruta real de WPF DatePicker: SetSelectedDate -> ParseText -> DateValidationError -> rollback.
                view.datePickerPago.Text = "31/02/2026";
                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));

                if (repo.Invocaciones != 0)
                {
                    fallos.Add("WPF Escenario 1: guardó la visita con la fecha anterior tras escribir 31/02/2026.");
                }
                if (view.datePickerPago.SelectedDate.HasValue)
                {
                    fallos.Add("WPF Escenario 1: no descartó SelectedDate anterior tras DateValidationError.");
                }
                if (view.txtErrorFecha.Visibility != Visibility.Visible || string.IsNullOrWhiteSpace(view.txtErrorFecha.Text))
                {
                    fallos.Add("WPF Escenario 1: no mostró el error inline junto a datePickerPago.");
                }
                if (view.txtNombre.Text != "Visitante Fecha Invalida" || view.txtPrecio.Text != "50.00")
                {
                    fallos.Add("WPF Escenario 1: no conservó Nombre y Precio al rechazar 31/02/2026.");
                }
                if (textBox != null && (textBox.Text != "31/02/2026" || view.datePickerPago.Text != "31/02/2026"))
                {
                    fallos.Add("WPF Escenario 1: no conservó el texto digitado '31/02/2026' (actual='" + textBox.Text + "').");
                }

                // Procesar cola Dispatcher y pulsar Registrar Pago una segunda vez sin corregir: debe seguir bloqueado.
                ProcesarColaDispatcher();
                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                if (repo.Invocaciones != 0 || view.txtErrorFecha.Visibility != Visibility.Visible)
                {
                    fallos.Add("WPF Escenario 1 (reintento sin corregir): permitió guardar o borró el error sin corregir la fecha.");
                }
                if (textBox != null && textBox.Text != "31/02/2026")
                {
                    fallos.Add("WPF Escenario 1 (reintento sin corregir): perdió el texto digitado '31/02/2026'.");
                }

                // Corregir escribiendo incluso la misma fecha previa (23/07/2026) debe limpiar el error y permitir guardar.
                if (textBox != null)
                {
                    textBox.Text = "23/07/2026";
                }
                else
                {
                    view.datePickerPago.Text = "23/07/2026";
                }

                if (view.txtErrorFecha.Visibility != Visibility.Collapsed)
                {
                    fallos.Add("WPF Escenario 1 (corrección): no limpió el error inline al corregir la fecha.");
                }

                view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                if (repo.Invocaciones != 1 || repo.Registradas.Count != 1 || repo.Registradas[0].Fecha != fechaPrevia)
                {
                    fallos.Add("WPF Escenario 1 (corrección): no permitió guardar tras corregir la fecha a 23/07/2026.");
                }
                if (view.borderEstadoFormulario.Visibility != Visibility.Visible ||
                    view.txtNombre.Text.Length != 0 || view.txtPrecio.Text.Length != 0)
                {
                    fallos.Add("WPF Escenario 1 (corrección): no confirmó ni limpió el formulario tras persistir.");
                }
            }

            // Escenario WPF 2: Texto inválido escrito en PART_TextBox sin perder foco antes de pulsar Registrar Pago,
            // seguido de corrección seleccionando la misma fecha anterior desde el calendario.
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasView view = new VisitasView(repo);
                view.datePickerPago.SelectedDate = fechaPrevia;
                view.datePickerPago.ApplyTemplate();

                DatePickerTextBox textBox = view.datePickerPago.Template != null
                    ? view.datePickerPago.Template.FindName("PART_TextBox", view.datePickerPago) as DatePickerTextBox
                    : null;

                if (textBox != null)
                {
                    view.txtNombre.Text = "Visitante Sin LostFocus";
                    view.txtPrecio.Text = "80.00";
                    textBox.Text = "31/02/2026";

                    view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                    if (repo.Invocaciones != 0 || view.datePickerPago.SelectedDate.HasValue ||
                        textBox.Text != "31/02/2026" || view.txtErrorFecha.Visibility != Visibility.Visible)
                    {
                        fallos.Add("WPF Escenario 2: permitió guardar o descartó '31/02/2026' sin LostFocus previo.");
                    }

                    // Seleccionar de nuevo la fecha anterior (23/07/2026) como haría el calendario desplegable.
                    view.datePickerPago.SelectedDate = fechaPrevia;
                    if (view.txtErrorFecha.Visibility != Visibility.Collapsed)
                    {
                        fallos.Add("WPF Escenario 2 (calendario): no limpió el error al seleccionar la fecha anterior.");
                    }

                    view.regPagoButton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                    if (repo.Invocaciones != 1 || repo.Registradas.Count != 1 || repo.Registradas[0].Fecha != fechaPrevia)
                    {
                        fallos.Add("WPF Escenario 2 (calendario): no guardó tras seleccionar la fecha válida 23/07/2026.");
                    }
                }
            }
        }

        private static void ProcesarColaDispatcher()
        {
            DispatcherFrame frame = new DispatcherFrame();
            Dispatcher.CurrentDispatcher.BeginInvoke(
                DispatcherPriority.Background,
                new DispatcherOperationCallback(f =>
                {
                    ((DispatcherFrame)f).Continue = false;
                    return null;
                }),
                frame);
            Dispatcher.PushFrame(frame);
        }

        private static void VerificarRechazo(
            List<string> fallos,
            string etiqueta,
            string nombre,
            string precio,
            DateTime? fecha,
            bool fechaTextoInvalido,
            bool exigirNombre = false,
            bool exigirPrecio = false,
            bool exigirFecha = false)
        {
            RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
            VisitasCobroServicio svc = new VisitasCobroServicio(repo);
            VisitasCobroResultado res = svc.RegistrarCobro(nombre, precio, fecha, fechaTextoInvalido);

            if (res.Exito || res.PersistenciaEjecutada || !res.ConservarFormulario ||
                repo.Invocaciones != 0 || res.MensajeConfirmacion != null)
            {
                fallos.Add(etiqueta + ": no bloqueó la escritura o no conservó el formulario.");
                return;
            }

            if (exigirNombre && string.IsNullOrWhiteSpace(res.Validacion.ErrorNombre))
            {
                fallos.Add(etiqueta + ": faltó mensaje inline en ErrorNombre.");
            }
            if (exigirPrecio && string.IsNullOrWhiteSpace(res.Validacion.ErrorPrecio))
            {
                fallos.Add(etiqueta + ": faltó mensaje inline en ErrorPrecio.");
            }
            if (exigirFecha && string.IsNullOrWhiteSpace(res.Validacion.ErrorFecha))
            {
                fallos.Add(etiqueta + ": faltó mensaje inline en ErrorFecha.");
            }
        }
    }
}
'@

    # Revalidación de la sesión en Visitas_conexion.InsertarVisita (#47) contra SQL real; no depende de WPF.
    $sesionHarnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public static class VisitasSesionSqlTest
    {
        private const string Usuario = "recep.visitas47";
        private const string Hash = "HASH_VISITAS47";

        /// <summary>Devuelve nombre de la prueba -> null si pasó, o el motivo del fallo.</summary>
        public static List<KeyValuePair<string, string>> Ejecutar(string adminCs, string runtimeCs, string usuarioRuntime)
        {
            List<KeyValuePair<string, string>> resultados = new List<KeyValuePair<string, string>>();
            Operadores_conexion operadores = new Operadores_conexion(adminCs);
            NoQuery(adminCs, "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES " +
                "(N'admin.visitas47', N'Admin Visitas 47', N'admin', N'HASH_ADMIN47', N'SAL_ADMIN47'), " +
                "(N'" + Usuario + "', N'Recepcion Visitas 47', N'recepcion', N'" + Hash + "', N'SAL_VISITAS47');");
            long idOp = Escalar(adminCs, "SELECT id FROM dbo.Operadores WHERE usuario = N'" + Usuario + "';");
            byte[] tokenAdmin = operadores.AbrirSesionServidor("admin.visitas47", "HASH_ADMIN47");

            Action<byte[]> cerradorPrev = SesionOperador.CerradorSesionServidor;
            Func<byte[], bool> renovadorPrev = SesionOperador.RenovadorSesionServidor;
            SesionOperador.CerradorSesionServidor = t => operadores.CerrarSesionServidor(t);
            SesionOperador.RenovadorSesionServidor = t => operadores.RenovarSesionServidor(t);
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, Usuario, "Recepcion Visitas 47", RolOperador.Recepcion, true, false, DateTime.UtcNow));

            // Mismo rol de mínimos privilegios que la app (EXECUTE AS USER, sin pool).
            Visitas_conexion visitas = new Visitas_conexion(runtimeCs, conn =>
            {
                using (SqlCommand cmd = new SqlCommand("EXECUTE AS USER = N'" + usuarioRuntime + "';", conn)) cmd.ExecuteNonQuery();
            });

            try
            {
                Probar(resultados, "sesión vigente: con rl_GymAppRuntime registra visita y auditoría y renueva la sesión en el servidor", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp)))
                    {
                        NoQuery(adminCs, "UPDATE dbo.SesionesOperador SET ExpiraUtc = DATEADD(MINUTE, 3, SYSUTCDATETIME()) WHERE CerradaUtc IS NULL AND OperadorId = " + Num(idOp) + ";");
                        visitas.InsertarVisita(Visita("Visita vigente 47"));
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE CerradaUtc IS NULL AND OperadorId = " + Num(idOp) + " AND ExpiraUtc > DATEADD(MINUTE, 10, SYSUTCDATETIME());") != 1)
                            throw new Exception("la transacción no renovó ExpiraUtc.");
                    }
                    ExigirFilas(adminCs, "Visita vigente 47", 1);
                });

                Probar(resultados, "token revocado en el servidor: se rechaza con MotivoFinServidor, cierra la sesión local y no deja visita ni auditoría", () =>
                {
                    OperadorAutenticado op = Abrir(operadores, idOp);
                    using (SesionOperador.UsarContextoTemporal(op))
                    {
                        operadores.CerrarSesionServidor(op.TokenSesionServidor);
                        ExigirRechazoServidor(Capturar(() => visitas.InsertarVisita(Visita("Visita revocada 47"))));
                    }
                    ExigirFilas(adminCs, "Visita revocada 47", 0);
                });

                Probar(resultados, "restablecimiento de clave en curso en otro puesto: el cobro espera a su COMMIT y se rechaza sin visita ni auditoría", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp)))
                    {
                        ExigirRechazoServidor(ConBloqueo(adminCs, tx => Restablecer(tx, tokenAdmin, idOp),
                            () => visitas.InsertarVisita(Visita("Visita reset 47")), null, true));
                    }
                    ExigirFilas(adminCs, "Visita reset 47", 0);
                });

                Probar(resultados, "cierre local entre el INSERT y el COMMIT: la transacción se revierte sin visita ni auditoría y la sesión queda revocada", () =>
                {
                    Task cerrar = null;
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp)))
                    {
                        // Bloquear la auditoría detiene la transacción después de insertar en dbo.Visitas y antes de confirmar.
                        AutorizacionException ex = ConBloqueo(adminCs, tx =>
                        {
                            using (SqlCommand cmd = new SqlCommand("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WITH (TABLOCKX, HOLDLOCK);", tx.Connection, tx)) cmd.ExecuteScalar();
                        },
                        () => visitas.InsertarVisita(Visita("Visita cierre 47")),
                        () =>
                        {
                            cerrar = Task.Run(() => SesionOperador.Cerrar());
                            DateTime limite = DateTime.UtcNow.AddSeconds(5);
                            while (DateTime.UtcNow < limite && SesionOperador.Actual != null) Thread.Sleep(10);
                            if (SesionOperador.Actual != null) throw new Exception("Cerrar() no cerró la sesión local.");
                        },
                        false);
                        if (!cerrar.Wait(TimeSpan.FromSeconds(10))) throw new Exception("Cerrar() no terminó.");
                        if (ex == null) throw new Exception("la visita se confirmó con la sesión local cerrada.");
                    }
                    ExigirFilas(adminCs, "Visita cierre 47", 0);
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE CerradaUtc IS NULL AND OperadorId = " + Num(idOp) + " AND id = (SELECT MAX(id) FROM dbo.SesionesOperador WHERE OperadorId = " + Num(idOp) + ");") != 0)
                        throw new Exception("la sesión no quedó revocada en el servidor.");
                });

                Probar(resultados, "fecha (#78): recepción no guarda con otra fecha y, al cambiar el día en la zona del gimnasio, solo con la nueva", () =>
                {
                    // De UTC-12 a UTC+14 siempre cambia el día: es la medianoche, sin esperarla.
                    Action<string> fijarZona = zona => NoQuery(adminCs, "DELETE FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio'; " +
                        "INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) SELECT N'ZonaHorariaGimnasio', name FROM sys.time_zone_info WHERE name = N'" + zona + "';");
                    Func<DateTime, FechaCobroNoPermitidaException> cobrar = fecha =>
                    {
                        try { visitas.InsertarVisita(new Visitas_agregar { Nombre = "Visita fecha 78", Precio = 50m, Fecha = fecha }); }
                        catch (FechaCobroNoPermitidaException ex) { return ex; }
                        return null;
                    };
                    const string filas = "SELECT COUNT_BIG(*) FROM dbo.Visitas WHERE nombre = N'Visita fecha 78';";
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp)))
                        {
                            fijarZona("Dateline Standard Time");
                            FechaCobroNoPermitidaException rechazo = cobrar(new DateTime(2020, 1, 1));
                            if (rechazo == null) throw new Exception("guardó con una fecha pasada.");
                            DateTime ayer = rechazo.FechaDelDia;
                            if (cobrar(ayer.AddDays(1)) == null || Escalar(adminCs, filas) != 0) throw new Exception("guardó con una fecha futura.");
                            if (cobrar(ayer) != null) throw new Exception("rechazó la fecha del día.");
                            fijarZona("Line Islands Standard Time");
                            rechazo = cobrar(ayer);
                            if (rechazo == null || rechazo.FechaDelDia <= ayer || Escalar(adminCs, filas) != 1) throw new Exception("pasada la medianoche guardó con la fecha anterior.");
                            if (cobrar(rechazo.FechaDelDia) != null || Escalar(adminCs, filas) != 2) throw new Exception("no guardó con la fecha nueva.");
                        }
                    }
                    finally
                    {
                        NoQuery(adminCs, "DELETE FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';");
                    }
                });
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.CerradorSesionServidor = cerradorPrev;
                SesionOperador.RenovadorSesionServidor = renovadorPrev;
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        private static void Probar(List<KeyValuePair<string, string>> resultados, string nombre, Action prueba)
        {
            string fallo = null;
            try { prueba(); }
            catch (Exception ex) { fallo = ex.GetType().Name + ": " + ex.Message; }
            resultados.Add(new KeyValuePair<string, string>(nombre, fallo));
        }

        private static OperadorAutenticado Abrir(Operadores_conexion operadores, long idOp)
        {
            byte[] token = operadores.AbrirSesionServidor(Usuario, Hash);
            if (token == null || token.Length != 32) throw new Exception("no se abrió la sesión de servidor.");
            return new OperadorAutenticado(idOp, Usuario, "Recepcion Visitas 47", RolOperador.Recepcion, DateTime.UtcNow, false, token);
        }

        private static Visitas_agregar Visita(string nombre)
        {
            return new Visitas_agregar { Nombre = nombre, Precio = 50m, Fecha = DateTime.Today };
        }

        private static AutorizacionException Capturar(Action accion)
        {
            try { accion(); }
            catch (AutorizacionException ex) { return ex; }
            return null;
        }

        private static void ExigirRechazoServidor(AutorizacionException ex)
        {
            if (ex == null) throw new Exception("la visita se confirmó con la sesión revocada.");
            if (ex.Message != SesionOperador.MotivoFinServidor) throw new Exception("motivo inesperado: " + ex.Message);
            if (SesionOperador.Actual != null) throw new Exception("la sesión local siguió abierta tras el rechazo.");
        }

        private static void ExigirFilas(string cs, string nombre, long esperadas)
        {
            long filas = Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.Visitas WHERE nombre = N'" + nombre + "';");
            // Las pruebas corren en orden y solo la primera confirma: la auditoría total de visitas es siempre 1.
            long auditoria = Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_VISITA';");
            if (filas != esperadas || auditoria != 1)
                throw new Exception("visitas=" + filas + " (esperadas " + esperadas + "), auditoría COBRO_VISITA=" + auditoria + " (esperada 1).");
        }

        private static void Restablecer(SqlTransaction tx, byte[] tokenAdmin, long idOp)
        {
            using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_RestablecerClave", tx.Connection, tx))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = tokenAdmin;
                cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = idOp;
                cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = Hash;
                cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = "SAL_VISITAS47";
                cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = 600000;
                cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = "PBKDF2-SHA256";
                cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = false;
                cmd.Parameters.Add("@Actualizado", SqlDbType.Bit).Direction = ParameterDirection.Output;
                cmd.ExecuteNonQuery();
            }
        }

        // Retiene un bloqueo en otra conexión, comprueba que la operación lo espera, ejecuta la acción intermedia y lo suelta.
        private static AutorizacionException ConBloqueo(string cs, Action<SqlTransaction> bloquear, Action operacion, Action duranteEspera, bool confirmarBloqueo)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    int spid;
                    using (SqlCommand cmd = new SqlCommand("SELECT CAST(@@SPID AS INT);", conn, tx)) spid = (int)cmd.ExecuteScalar();
                    bloquear(tx);
                    Task tarea = Task.Run(operacion);
                    DateTime limite = DateTime.UtcNow.AddSeconds(10);
                    while (Escalar(cs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = " + Num(spid) + ";") == 0)
                    {
                        if (tarea.IsCompleted) throw new Exception("la operación terminó sin esperar el bloqueo: " + (tarea.Exception != null ? tarea.Exception.GetBaseException().Message : "sin excepción"));
                        if (DateTime.UtcNow > limite) throw new Exception("no se observó a la operación esperando el bloqueo.");
                        Thread.Sleep(25);
                    }

                    if (duranteEspera != null) duranteEspera();
                    if (confirmarBloqueo) tx.Commit(); else tx.Rollback();
                    return Capturar(() =>
                    {
                        try
                        {
                            if (!tarea.Wait(TimeSpan.FromSeconds(20))) throw new Exception("la operación no terminó tras soltar el bloqueo.");
                        }
                        catch (AggregateException agg)
                        {
                            AutorizacionException auth = agg.GetBaseException() as AutorizacionException;
                            if (auth != null) throw auth;
                            throw;
                        }
                    });
                }
            }
        }

        private static string Num(long valor) { return valor.ToString(CultureInfo.InvariantCulture); }

        private static long Escalar(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                conn.Open();
                return Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
            }
        }

        private static void NoQuery(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                conn.Open();
                cmd.ExecuteNonQuery();
            }
        }
    }
}
'@

    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
        $wpfRefArgs = @(
            [System.Windows.Controls.DatePicker].Assembly.Location,
            [System.Windows.UIElement].Assembly.Location,
            [System.Windows.DependencyObject].Assembly.Location,
            [System.Xaml.XamlReader].Assembly.Location
        ) | Select-Object -Unique | ForEach-Object { "/r:$_" }

        [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText($sesionHarnessPath, $sesionHarnessCode, (New-Object System.Text.UTF8Encoding($false)))
        $seguridadDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad"
        $segFiles = @()
        if (Test-Path -LiteralPath $seguridadDir) {
            $segFiles = Get-ChildItem -LiteralPath $seguridadDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }
        }
        $filtroTablaPath = Join-Path $RepoRoot "Sistema_Gimnasio\FiltroTabla.cs"
        $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $wpfRefArgs + @("$visitasAgregarPath", "$visitasConexionPath", "$visitasViewCsPath", "$filtroTablaPath", "$harnessPath", "$sesionHarnessPath") + $segFiles
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $compileOut = & $cscExe @cscArgs 2>&1
        } finally {
            $ErrorActionPreference = $prevEap
        }
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            $compiledAssembly = [System.Reflection.Assembly]::Load($bytes)
            Assert-Check "Compilación en fresco de Visitas Core y VisitasView" $true "Compilado con $cscExe"
        } else {
            Assert-Check "Compilación en fresco de Visitas Core y VisitasView" $false "Error de compilación: $($compileOut -join '; ')"
        }
    } catch {
        Assert-Check "Compilación en fresco de Visitas Core y VisitasView" $false "Excepción al compilar: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($null -ne $compiledAssembly) {
    try {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.VisitasSuiteRunner")
        $fallos = $runnerType.GetMethod("EjecutarPruebasUnitarias").Invoke($null, $null)
        Assert-Check "Suite unitaria y seams de VisitasValidador/VisitasCobroServicio/NOCOUNT" ($fallos.Count -eq 0) `
            $(if ($fallos.Count -eq 0) { "Todos los casos de validación (incluido .50), formato MXN, conservación de formulario, NOCOUNT ON y orden de confirmación pasaron" } else { "Fallos: $($fallos -join ' | ')" })
    } catch {
        Assert-Check "Suite unitaria y seams de VisitasValidador/VisitasCobroServicio/NOCOUNT" $false "Excepción al ejecutar suite: $($_.Exception.Message)"
    }

    try {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.VisitasSuiteRunner")
        $fallosWpf = $runnerType.GetMethod("EjecutarPruebasFormularioWpf").Invoke($null, $null)
        Assert-Check "Suite WPF de VisitasView (DatePicker fecha inválida 31/02/2026)" ($fallosWpf.Count -eq 0) `
            $(if ($fallosWpf.Count -eq 0) { "VisitasView rechaza 31/02/2026 tras DateValidationError, conserva el texto digitado y permite guardar al corregir" } else { "Fallos WPF: $($fallosWpf -join ' | ')" })
    } catch {
        Assert-Check "Suite WPF de VisitasView (DatePicker fecha inválida 31/02/2026)" $false "Excepción al ejecutar pruebas WPF: $($_.Exception.Message)"
    }

    try {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.VisitasSuiteRunner")
        $fallosWpfForm = $runnerType.GetMethod("EjecutarPruebasFormularioRetencionWpf").Invoke($null, $null)
        Assert-Check "Suite WPF de VisitasView en STA (retención de los 3 controles y mensajes inline por campo)" ($fallosWpfForm.Count -eq 0) `
            $(if ($fallosWpfForm.Count -eq 0) { "VisitasView en STA muestra mensajes inline por campo (Nombre, Precio, Fecha), conserva los 3 controles ante validación o fallo SQL y acepta '.50'" } else { "Fallos WPF retención/mensajes: $($fallosWpfForm -join ' | ')" })
    } catch {
        Assert-Check "Suite WPF de VisitasView en STA (retención de los 3 controles y mensajes inline por campo)" $false "Excepción al ejecutar pruebas WPF de retención/mensajes: $($_.Exception.Message)"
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
        Write-Host "       powershell -ExecutionPolicy Bypass -File scripts/test-visitas.ps1 -SqlServerInstance '.\SQLEXPRESS01' -RequireSql" -ForegroundColor DarkYellow
    }
} elseif ($null -eq $compiledAssembly) {
    Assert-Check "Prueba con SQL aislado" $false "No se puede ejecutar sin compilar previamente Visitas Core"
} else {
    $testDbName = if ([string]::IsNullOrWhiteSpace($DatabaseName)) {
        "SistemaGimnasio_TestVisitas_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
    } else {
        $DatabaseName.Trim()
    }

    # Guardrail absoluto: nunca tocar la base de datos de producción ni exceder SYSNAME (128 caracteres)
    if ($testDbName -ieq "SistemaGimnasio" -or $testDbName -ieq "[SistemaGimnasio]" -or $testDbName.Length -gt 128) {
        Assert-Check "Guardrail de base aislada" $false "Nombre de base de datos inválido o prohibido ('$testDbName'). Debe ser una base aislada distinta de 'SistemaGimnasio' y de máximo 128 caracteres."
    } else {
        $masterConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $masterConnBuilder["Data Source"] = $SqlServerInstance
        $masterConnBuilder["Initial Catalog"] = "master"
        Set-SqlCredenciales -Builder $masterConnBuilder
        $masterConnBuilder["Connect Timeout"] = 10

        $testConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $testConnBuilder["Data Source"] = $SqlServerInstance
        $testConnBuilder["Initial Catalog"] = $testDbName
        Set-SqlCredenciales -Builder $testConnBuilder
        $testConnBuilder["Connect Timeout"] = 10

        $dbCreated = $false
        try {
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
            $masterConn.Open()
            try {
                $cmdCreate = $masterConn.CreateCommand()
                $cmdCreate.CommandText = @"
DECLARE @quotedDb NVARCHAR(260) = QUOTENAME(@dbName);
IF @quotedDb IS NULL
    THROW 50001, N'Nombre de base de datos inválido para QUOTENAME.', 1;
DECLARE @sql NVARCHAR(MAX) = N'CREATE DATABASE ' + @quotedDb + N';';
EXEC sp_executesql @sql;
"@
                $pDbCreate = $cmdCreate.Parameters.Add("@dbName", [System.Data.SqlDbType]::NVarChar, 128)
                $pDbCreate.Value = $testDbName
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
CREATE TABLE dbo.Operadores
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    usuario NVARCHAR(50) NOT NULL UNIQUE,
    nombreCompleto NVARCHAR(120) NOT NULL,
    rol NVARCHAR(20) NOT NULL,
    claveHash NVARCHAR(256) NOT NULL,
    claveSal NVARCHAR(128) NOT NULL,
    claveIteraciones INT NOT NULL,
    claveAlgoritmo NVARCHAR(40) NOT NULL,
    activo BIT NOT NULL DEFAULT (1),
    requiereCambioClave BIT NOT NULL DEFAULT (0),
    fechaCreacionUtc DATETIME2(0) NOT NULL DEFAULT (SYSUTCDATETIME()),
    fechaActualizacionUtc DATETIME2(0) NULL,
    ultimoAccesoUtc DATETIME2(0) NULL,
    creadoPorOperadorId BIGINT NULL
);

INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, activo, requiereCambioClave)
VALUES (N'recep.sql.test', N'Administracion SQL Aislada', N'admin', N'HASH_SINTETICO', N'SAL_SINTETICA', 600000, N'PBKDF2-HMAC-SHA256', 1, 0);

CREATE TABLE dbo.AuditoriaOperaciones
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    fechaUtc DATETIME2(0) NOT NULL DEFAULT (SYSUTCDATETIME()),
    operadorId BIGINT NULL,
    operadorUsuario NVARCHAR(50) NOT NULL,
    operadorRol NVARCHAR(20) NOT NULL,
    categoria NVARCHAR(30) NOT NULL,
    operacion NVARCHAR(60) NOT NULL,
    entidad NVARCHAR(40) NULL,
    entidadId BIGINT NULL,
    motivo NVARCHAR(300) NULL,
    detalle NVARCHAR(500) NULL,
    resultado NVARCHAR(20) NOT NULL,
    trimestre CHAR(7) NOT NULL
);

CREATE TABLE dbo.Visitas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    fecha DATETIME NOT NULL,
    precio DECIMAL(10,2) NOT NULL
);
"@
                [void]$cmdTable.ExecuteNonQuery()
            } finally {
                $setupConn.Close()
                $setupConn.Dispose()
            }

            $runnerTypeSql = $compiledAssembly.GetType("Gym_System.Tests.VisitasSuiteRunner")
            $scopeSesionSql = $runnerTypeSql.GetMethod("IniciarSesionSqlAislada").Invoke($null, @([long]1, "recep.sql.test", $testConnBuilder.ConnectionString))

            $conexionType = $compiledAssembly.GetType("Gym_System.Core.Visitas_conexion")
            $servicioType = $compiledAssembly.GetType("Gym_System.Core.VisitasCobroServicio")
            $visitaType = $compiledAssembly.GetType("Gym_System.Core.Visitas_agregar")

            $conexionSql = [Activator]::CreateInstance($conexionType, @($testConnBuilder.ConnectionString))
            $servicioSql = [Activator]::CreateInstance($servicioType, @($conexionSql))

            try {
            # SQL Test A: Flujo válido persiste en SQL aislado y emite confirmación después
            $fechaPrueba = [DateTime]::new(2026, 7, 23)
            $resValido = $servicioSql.RegistrarCobro("Visitante Sintético SQL", "`$1,250.50", $fechaPrueba, $false)

            $verifyConn = New-Object System.Data.SqlClient.SqlConnection($testConnBuilder.ConnectionString)
            $verifyConn.Open()
            try {
                $cmdCount = $verifyConn.CreateCommand()
                $cmdCount.CommandText = "SELECT COUNT(*) FROM dbo.Visitas;"
                $countA = [int]$cmdCount.ExecuteScalar()

                $cmdAuditCount = $verifyConn.CreateCommand()
                $cmdAuditCount.CommandText = "SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_VISITA';"
                $auditCountA = [int]$cmdAuditCount.ExecuteScalar()

                $cmdRow = $verifyConn.CreateCommand()
                $cmdRow.CommandText = "SELECT TOP 1 nombre, fecha, precio FROM dbo.Visitas ORDER BY id DESC;"
                $reader = $cmdRow.ExecuteReader()
                $rowOk = $false
                if ($reader.Read()) {
                    $rowOk = ($reader.GetString(0) -eq "Visitante Sintético SQL") -and
                             ($reader.GetDateTime(1).Date -eq $fechaPrueba.Date) -and
                             ($reader.GetDecimal(2) -eq [decimal]1250.50)
                }
                $reader.Close()

                $okSqlA = $resValido.Exito -and $resValido.PersistenciaEjecutada -and (-not $resValido.ConservarFormulario) -and
                          ($resValido.MensajeConfirmacion -like '*$1,250.50 MXN*') -and ($countA -eq 1) -and ($auditCountA -eq 1) -and $rowOk
                Assert-Check "SQL aislado - Flujo válido persiste y confirma después" $okSqlA `
                    $(if ($okSqlA) { "Registro persistido en [$testDbName].dbo.Visitas con auditoría atómica (1) y formato MXN" } else { "Fallo en flujo válido SQL (Exito=$($resValido.Exito), Count=$countA, AuditCount=$auditCountA, RowOk=$rowOk, Error=$($resValido.ErrorPersistencia))" })

                # SQL Test B: Entradas inválidas no escriben en SQL
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "", $fechaPrueba, $false)
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "50,50", $fechaPrueba, $false)
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "-25.00", $fechaPrueba, $false)
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "50.00", $null, $false)
                $countB = [int]$cmdCount.ExecuteScalar()
                Assert-Check "SQL aislado - Entradas inválidas no escriben en dbo.Visitas" ($countB -eq 1) `
                    $(if ($countB -eq 1) { "Conteo intacto (1) tras 4 intentos inválidos" } else { "Se esperaban 1 fila, se encontraron $countB" })

                # SQL Test C: Fallo de escritura SQL (trigger AFTER INSERT compatible con OUTPUT INTO @Insertado) conserva formulario y revierte auditoría
                $cmdTrig = $verifyConn.CreateCommand()
                $cmdTrig.CommandText = @"
CREATE TRIGGER dbo.TR_Visitas_SimularFalloEscritura
ON dbo.Visitas
AFTER INSERT
AS
BEGIN
    RAISERROR(N'Fallo simulado de escritura SQL en prueba aislada', 16, 1);
    ROLLBACK TRANSACTION;
END;
"@
                [void]$cmdTrig.ExecuteNonQuery()

                $resFalloSql = $servicioSql.RegistrarCobro("Visitante Fallo SQL", "95.00", $fechaPrueba, $false)
                $countC = [int]$cmdCount.ExecuteScalar()
                $auditCountC = [int]$cmdAuditCount.ExecuteScalar()

                $cmdDropTrig = $verifyConn.CreateCommand()
                $cmdDropTrig.CommandText = "DROP TRIGGER dbo.TR_Visitas_SimularFalloEscritura;"
                [void]$cmdDropTrig.ExecuteNonQuery()

                $okSqlC = (-not $resFalloSql.Exito) -and (-not $resFalloSql.PersistenciaEjecutada) -and
                          $resFalloSql.ConservarFormulario -and ($null -eq $resFalloSql.MensajeConfirmacion) -and
                          ($resFalloSql.ErrorPersistencia -like '*Fallo simulado de escritura SQL*') -and ($countC -eq 1) -and ($auditCountC -eq 1)
                Assert-Check "SQL aislado - Fallo de escritura conserva formulario sin confirmación" $okSqlC `
                    $(if ($okSqlC) { "Error SQL del trigger capturado de forma controlada; formulario conservado y conteo intacto (Visitas=$countC, Auditoria=$auditCountC)" } else { "Fallo al manejar error SQL (Exito=$($resFalloSql.Exito), Conservar=$($resFalloSql.ConservarFormulario), Count=$countC, AuditCount=$auditCountC, Error=$($resFalloSql.ErrorPersistencia))" })

                # SQL Test D: ObtenerVisitasDelMesActual incluye último día del mes con hora 23:59:59
                $ahora = Get-Date
                $finMesConHora = ([DateTime]::new($ahora.Year, $ahora.Month, 1)).AddMonths(1).AddSeconds(-1)
                $visitaFinMes = [Activator]::CreateInstance($visitaType)
                $visitaFinMes.Nombre = "Visitante Fin de Mes"
                $visitaFinMes.Precio = [decimal]60.00
                $visitaFinMes.Fecha = $finMesConHora
                $conexionSql.InsertarVisita($visitaFinMes)

                $dtMes = $conexionSql.ObtenerVisitasDelMesActual()
                $encontroFinMes = $false
                foreach ($row in $dtMes.Rows) {
                    if ($row["nombre"] -eq "Visitante Fin de Mes") { $encontroFinMes = $true }
                }
                Assert-Check "SQL aislado - ObtenerVisitasDelMesActual usa rango semiabierto" $encontroFinMes `
                    $(if ($encontroFinMes) { "Visita del último día del mes a las 23:59:59 recuperada correctamente" } else { "La visita del último día del mes con hora 23:59:59 quedó excluida" })

                # SQL Test E: SET NOCOUNT ON persiste con OUTPUT INTO @Insertado sin falso fallo ni duplicación
                $countAntesNocount = [int]$cmdCount.ExecuteScalar()
                $conexionNocount = $runnerTypeSql.GetMethod("CrearConexionConNocountOn").Invoke($null, @($testConnBuilder.ConnectionString))
                $servicioNocount = [Activator]::CreateInstance($servicioType, @($conexionNocount))
                $resNocount = $servicioNocount.RegistrarCobro("Visitante NOCOUNT ON", "75.00", $fechaPrueba, $false)
                $countDespuesNocount = [int]$cmdCount.ExecuteScalar()

                $okSqlE = $resNocount.Exito -and $resNocount.PersistenciaEjecutada -and (-not $resNocount.ConservarFormulario) -and
                          ($resNocount.MensajeConfirmacion -like '*$75.00 MXN*') -and ($countDespuesNocount -eq ($countAntesNocount + 1))
                Assert-Check "SQL aislado - SET NOCOUNT ON persiste sin falso fallo ni duplicados" $okSqlE `
                    $(if ($okSqlE) { "INSERT bajo SET NOCOUNT ON confirmó éxito, limpió formulario y registró 1 fila nueva" } else { "Fallo bajo SET NOCOUNT ON (Exito=$($resNocount.Exito), Conservar=$($resNocount.ConservarFormulario), FilasAntes=$countAntesNocount, FilasDespues=$countDespuesNocount, Error=$($resNocount.ErrorPersistencia))" })

                # SQL Test F (Issue #30 #5): Trigger AFTER INSERT habilitado ejerce OUTPUT INSERTED.id INTO @Insertado (evita Error 334)
                $cmdCreateLog = $verifyConn.CreateCommand()
                $cmdCreateLog.CommandText = @"
CREATE TABLE dbo.VisitasTriggerLog
(
    logId INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    visitaId BIGINT NOT NULL
);
"@
                [void]$cmdCreateLog.ExecuteNonQuery()

                $cmdTrigOk = $verifyConn.CreateCommand()
                $cmdTrigOk.CommandText = @"
CREATE TRIGGER dbo.TR_Visitas_AuditoriaOutputInto
ON dbo.Visitas
AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO dbo.VisitasTriggerLog (visitaId)
    SELECT i.id FROM inserted AS i;
END;
"@
                [void]$cmdTrigOk.ExecuteNonQuery()

                try {
                    $countAntesTrig = [int]$cmdCount.ExecuteScalar()
                    $auditAntesTrig = [int]$cmdAuditCount.ExecuteScalar()
                    $resTrigOk = $servicioSql.RegistrarCobro("Visitante Trigger OutputInto", "85.00", $fechaPrueba, $false)
                    $countDespuesTrig = [int]$cmdCount.ExecuteScalar()
                    $auditDespuesTrig = [int]$cmdAuditCount.ExecuteScalar()

                    $cmdTrigLogMatch = $verifyConn.CreateCommand()
                    $cmdTrigLogMatch.CommandText = @"
SELECT COUNT(*)
FROM dbo.VisitasTriggerLog AS l
INNER JOIN dbo.Visitas AS v ON v.id = l.visitaId
WHERE v.nombre = N'Visitante Trigger OutputInto';
"@
                    $trigLogCount = [int]$cmdTrigLogMatch.ExecuteScalar()

                    $okSqlF = $resTrigOk.Exito -and $resTrigOk.PersistenciaEjecutada -and (-not $resTrigOk.ConservarFormulario) -and
                              ($resTrigOk.MensajeConfirmacion -like '*$85.00 MXN*') -and
                              ($countDespuesTrig -eq ($countAntesTrig + 1)) -and
                              ($auditDespuesTrig -eq ($auditAntesTrig + 1)) -and
                              ($trigLogCount -eq 1)
                    Assert-Check "SQL aislado (Issue #30 #5) - Trigger AFTER INSERT activo ejerce OUTPUT INTO @Insertado sin Error 334" $okSqlF `
                        $(if ($okSqlF) { "INSERT con trigger AFTER INSERT habilitado persistió visita, auditoría y registro en VisitasTriggerLog" } else { "Fallo con trigger AFTER INSERT (Exito=$($resTrigOk.Exito), VisitasAntes=$countAntesTrig, VisitasDespues=$countDespuesTrig, AuditAntes=$auditAntesTrig, AuditDespues=$auditDespuesTrig, TrigLog=$trigLogCount, Error=$($resTrigOk.ErrorPersistencia))" })
                } finally {
                    $cmdCleanTrig = $verifyConn.CreateCommand()
                    $cmdCleanTrig.CommandText = "IF OBJECT_ID(N'dbo.TR_Visitas_AuditoriaOutputInto', N'TR') IS NOT NULL DROP TRIGGER dbo.TR_Visitas_AuditoriaOutputInto; IF OBJECT_ID(N'dbo.VisitasTriggerLog', N'U') IS NOT NULL DROP TABLE dbo.VisitasTriggerLog;"
                    [void]$cmdCleanTrig.ExecuteNonQuery()
                }
            } finally {
                $verifyConn.Close()
                $verifyConn.Dispose()
            }
            } finally {
                if ($null -ne $scopeSesionSql) { $scopeSesionSql.Dispose() }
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
                        $cmdDrop.CommandText = @"
DECLARE @quotedDb NVARCHAR(260) = QUOTENAME(@dbName);
IF @quotedDb IS NULL
    THROW 50002, N'Nombre de base de datos inválido para QUOTENAME.', 1;
DECLARE @sql NVARCHAR(MAX) =
    N'ALTER DATABASE ' + @quotedDb + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; ' +
    N'DROP DATABASE ' + @quotedDb + N';';
EXEC sp_executesql @sql;
"@
                        $pDbDrop = $cmdDrop.Parameters.Add("@dbName", [System.Data.SqlDbType]::NVarChar, 128)
                        $pDbDrop.Value = $testDbName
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

    # ---------------------------------------------------------
    # 4. Revalidación de la sesión en el cobro de visitas (#47): esquema real, migración 008 y rol de mínimos privilegios
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 4: Sesión de operador en el cobro de visitas (SQL real) ---" -ForegroundColor Yellow
    $sufijoSesion = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
    $sesionDbName = "SistemaGimnasio_TestVisitasSesion_$sufijoSesion"
    $runtimeLogin = "GymAppVisitasRt_$sufijoSesion"
    $masterSesion = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $masterSesion["Data Source"] = $SqlServerInstance
    $masterSesion["Initial Catalog"] = "master"
    $masterSesion["Connect Timeout"] = 15
    Set-SqlCredenciales -Builder $masterSesion
    $adminSesion = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterSesion.ConnectionString)
    $adminSesion["Initial Catalog"] = $sesionDbName
    # Conexión sin pool para EXECUTE AS USER (una conexión impersonada no puede volver al pool).
    $runtimeSesion = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($adminSesion.ConnectionString)
    $runtimeSesion["Pooling"] = $false
    try {
        $claveLogin = "GymRt#2026!" + [System.Guid]::NewGuid().ToString("N").Substring(0, 10)
        Invoke-SqlBatches -ConnectionString $masterSesion.ConnectionString -SqlScript "CREATE DATABASE [$sesionDbName];"
        Invoke-SqlBatches -ConnectionString $masterSesion.ConnectionString -SqlScript ("CREATE LOGIN [$runtimeLogin] WITH PASS" + "WORD = N'$claveLogin', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;")

        $schemaText = Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8
        $schemaText = [regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
        $schemaText = [regex]::Replace($schemaText, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
        $schemaText = [regex]::Replace($schemaText, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$sesionDbName];")
        Invoke-SqlBatches -ConnectionString $adminSesion.ConnectionString -SqlScript $schemaText
        Invoke-SqlBatches -ConnectionString $adminSesion.ConnectionString -SqlScript (Get-Content -LiteralPath (Join-Path $RepoRoot "database\migrations\008_sesiones_autorizacion_transaccional.sql") -Raw -Encoding UTF8)
        $leastPrivText = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql") -Raw -Encoding UTF8
        Invoke-SqlBatches -ConnectionString $adminSesion.ConnectionString -SqlScript $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)

        $resultadosSesion = $compiledAssembly.GetType("Gym_System.Tests.VisitasSesionSqlTest").GetMethod("Ejecutar").Invoke($null, @(
            $adminSesion.ConnectionString, $runtimeSesion.ConnectionString, $runtimeLogin))
        foreach ($r in $resultadosSesion) {
            Assert-Check "SQL visitas (#47) - $($r.Key)" ($null -eq $r.Value) $(if ($null -eq $r.Value) { "OK" } else { $r.Value })
        }
    } catch {
        $inner = $_.Exception
        while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
        Assert-Check "SQL visitas (#47) - preparación y ejecución" $false "$($inner.GetType().Name): $($inner.Message)"
    } finally {
        [System.Data.SqlClient.SqlConnection]::ClearAllPools()
        try {
            Invoke-SqlBatches -ConnectionString $masterSesion.ConnectionString -SqlScript @"
IF DB_ID(N'$sesionDbName') IS NOT NULL BEGIN ALTER DATABASE [$sesionDbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$sesionDbName]; END;
IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$runtimeLogin') DROP LOGIN [$runtimeLogin];
"@
        } catch {
            Write-Host "[WARN] No se pudo limpiar la base temporal [$sesionDbName] o su login: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}
} catch {
    $errPos = if ($_.InvocationInfo) { $_.InvocationInfo.PositionMessage } else { "" }
    Assert-Check "Unhandled exception guard in test-visitas.ps1" $false "Excepción no controlada: $($_.Exception.Message) $errPos"
}

# Con -RequireSql deben ejecutarse además los 6 casos de la sección 3 y los 5 de la sección 4 (ningún SKIP).
$minimumExpectedChecks = if ($RequireSql) { 23 } else { 12 }
if ($totalChecks -lt $minimumExpectedChecks) {
    Assert-Check "Minimum executed check count ($minimumExpectedChecks)" $false "Solo se ejecutaron $totalChecks comprobaciones (posible terminación prematura)."
}

# ---------------------------------------------------------
# Resumen
# ---------------------------------------------------------
Write-Host "`n==========================================================" -ForegroundColor Cyan
Write-Host " Pruebas Visitas (Issue #5) ejecutadas: $totalChecks (Pasadas: $passedChecks, Fallidas: $failedChecks)" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Resultado Visitas (Issue #5): TODOS LOS CHECKS PASARON ($passedChecks/$totalChecks pasadas, 0 fallos)" -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Resultado Visitas (Issue #5): $failedChecks CHECK(S) FALLARON ($passedChecks/$totalChecks pasadas, $failedChecks fallos)" -ForegroundColor Red
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 1
}
