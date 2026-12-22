using System;
using System.Collections.Generic;
using System.Data;
using System.ComponentModel;
using System.Linq;
using System.Globalization;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;
using System.Windows.Media;
using System.Runtime.CompilerServices;
using System.Windows.Controls;
using Gym_System.Core;
using LiveCharts;
using LiveCharts.Wpf;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Interaction logic for InicioView.xaml
    /// </summary>
    public partial class InicioView : UserControl, INotifyPropertyChanged
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");
        public Func<double, string> FormatoEje { get; } = valor => valor.ToString("N0", Mexico);

        private void VerPagos_Click(object sender, RoutedEventArgs e)
        {
            (Window.GetWindow(this) as MainWindow)?.AbrirPagos();
        }

        private void RegistrarPago_Click(object sender, RoutedEventArgs e)
        {
            (Window.GetWindow(this) as MainWindow)?.AbrirMiembros(null, false, true);
        }

        private void VerVencimientos_Click(object sender, RoutedEventArgs e)
        {
            (Window.GetWindow(this) as MainWindow)?.AbrirMiembros(null, true, false);
        }

        // Abre PagoButWindow con el socio preseleccionado, igual que desde Miembros; el cobro no cambia.
        private void CobrarSocio_Click(object sender, RoutedEventArgs e)
        {
            SocioPorVencer socio = (sender as FrameworkElement)?.DataContext as SocioPorVencer;
            if (socio == null)
            {
                return;
            }

            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Cobrar plan de membresía");

                PagoButWindow pagoWindow = new PagoButWindow(socio.Id);
                pagoWindow.ShowDialog();

                // Si la sesión se cerró durante el cobro, el bloqueo ya llevó al login: no se recarga sin sesión.
                if (SesionOperador.EstaAutenticado)
                {
                    CargarTablero(DateTime.Today);
                }
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                // Revalidar al operador consulta SQL: un fallo de datos no debe cerrar la aplicación.
                MessageBox.Show("No se pudo abrir el cobro: " + ex.Message, "Datos no disponibles", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

        private readonly Pagos_conexion pagosConexion = new Pagos_conexion();

        public event PropertyChangedEventHandler PropertyChanged;

        private SeriesCollection _seriesCollection;
        private SeriesCollection _seriesCollection1;
        private SeriesCollection _seriesCollection2;
        private string[] _labelsSemanaActual;
        private string[] _labelsSemanasMes;
        private string[] _labelsMeses;

        public InicioView()
        {
            Autorizacion.Exigir(PermisoOperacion.VerReportesIngresos, "Abrir tablero de ingresos");
            InitializeComponent();
            CargarTablero(DateTime.Today);
            DataContext = this;

            _refrescoPorVencer.Tick += (s, e) => RefrescarPorVencer();
            Loaded += (s, e) => _refrescoPorVencer.Start();
            Unloaded += (s, e) => _refrescoPorVencer.Stop();
        }

        public SeriesCollection SeriesCollection
        {
            get => _seriesCollection;
            set
            {
                _seriesCollection = value;
                OnPropertyChanged();
            }
        }

        public SeriesCollection SeriesCollection1
        {
            get => _seriesCollection1;
            set
            {
                _seriesCollection1 = value;
                OnPropertyChanged();
            }
        }

        public SeriesCollection SeriesCollection2
        {
            get => _seriesCollection2;
            set
            {
                _seriesCollection2 = value;
                OnPropertyChanged();
            }
        }

        public string[] LabelsSemanaActual
        {
            get => _labelsSemanaActual;
            set
            {
                _labelsSemanaActual = value;
                OnPropertyChanged();
            }
        }

        public string[] LabelsSemanasMes
        {
            get => _labelsSemanasMes;
            set
            {
                _labelsSemanasMes = value;
                OnPropertyChanged();
            }
        }

        public string[] LabelsMeses
        {
            get => _labelsMeses;
            set
            {
                _labelsMeses = value;
                OnPropertyChanged();
            }
        }

        private void OnPropertyChanged([CallerMemberName] string propertyName = null)
        {
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
        }

        /// <summary>
        /// Carga todas las tarjetas y gráficos del tablero tomando una única fecha de referencia local
        /// para evitar desfases entre consultas al cruzar medianoche o de reloj entre cliente y SQL Server.
        /// </summary>
        public void CargarTablero(DateTime fechaReferencia)
        {
            DateTime referencia = fechaReferencia.Date;
            var semana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(referencia);
            int hora = DateTime.Now.Hour;
            SaludoTablero.Text = hora < 12 ? "Buenos días" : hora < 19 ? "Buenas tardes" : "Buenas noches";
            FechaTablero.Text = char.ToUpper(referencia.ToString("D", Mexico)[0], Mexico) + referencia.ToString("D", Mexico).Substring(1)
                + " · los números incluyen membresías y visitas";
            SemanaTablero.Text = $"{semana.Lunes:dd/MM} al {semana.Domingo:dd/MM} · Por día";
            MesTablero.Text = referencia.ToString("MMMM yyyy", Mexico) + " · Por semana";
            CargarGraficoSemanaActual(referencia);
            CargarDatos(referencia);
            CargarGraficoMensual();
            CargarPagosRecientes();
            CargarPorVencer(referencia);
        }

        public void CargarDatos()
        {
            CargarDatos(DateTime.Today);
        }

        public void CargarDatos(DateTime fechaReferencia)
        {
            var datos = pagosConexion.ObtenerPagosPorSemanaDelMesActual(fechaReferencia);

            LabelsSemanaActual = ReportesPeriodoCalculador.CalcularSemanasDelMes(fechaReferencia)
                .Select(s => $"{s.InicioVisible.Day}–{s.FinVisible.Day}").ToArray();
            var valores = datos.Select(d => (double)d.Total).ToArray();

            txtTotalPagado.Text = pagosConexion.ObtenerTotal().ToString("C2", Mexico);
            decimal totalFiltradoDias = pagosConexion.ObtenerTotalDias(fechaReferencia);
            txtTotalPagadoDias.Text = totalFiltradoDias.ToString("C2", Mexico);
            decimal totalFiltradoSemana = pagosConexion.ObtenerTotalSemana(fechaReferencia);
            txtTotalPagadoSemana.Text = totalFiltradoSemana.ToString("C2", Mexico);
            decimal totalFiltradoMeses = pagosConexion.ObtenerTotalMes(fechaReferencia);
            txtTotalPagadoMes.Text = totalFiltradoMeses.ToString("C2", Mexico);
            CargarComparativas(fechaReferencia, totalFiltradoDias, totalFiltradoSemana, totalFiltradoMeses);

            SeriesCollection = new SeriesCollection
            {
                new ColumnSeries
                {
                    Title = "Ingresos",
                    Values = new ChartValues<double>(valores),
                    Fill = TryFindResource("Ink2") as Brush ?? Brushes.Gray, // pincel del tema
                    StrokeThickness = 0,
                    MaxColumnWidth = 42,
                    LabelPoint = p => p.Y.ToString("C2", Mexico)
                }
            };
        }

        // Gráfico diario de la semana actual (Lunes a Domingo)
        public void CargarGraficoSemanaActual()
        {
            CargarGraficoSemanaActual(DateTime.Today);
        }

        public void CargarGraficoSemanaActual(DateTime fechaReferencia)
        {
            var datos = pagosConexion.ObtenerPagosSemanaActual(fechaReferencia);
            decimal[] montosOrdenados = ReportesPeriodoCalculador.ProyectarMontosSemanaActual(datos);

            LabelsSemanasMes = ReportesPeriodoCalculador.NombresDiasSemana.Select(d => d.Substring(0, 3)).ToArray();
            var valores = montosOrdenados.Select(m => (double)m).ToArray();

            SeriesCollection1 = new SeriesCollection
            {
                new ColumnSeries
                {
                    Title = "Ingresos",
                    Values = new ChartValues<double>(valores),
                    Fill = TryFindResource("Ink2") as Brush ?? Brushes.Gray, // pincel del tema
                    StrokeThickness = 0,
                    MaxColumnWidth = 42,
                    LabelPoint = p => p.Y.ToString("C2", Mexico)
                }
            };
        }

        // Gráfico Mensual por año
        public void CargarGraficoMensual()
        {
            var datos = pagosConexion.ObtenerPagosPorMesDeCadaAnio();

            var meses = new[]
            {
                "Enero", "Febrero", "Marzo", "Abril", "Mayo", "Junio",
                "Julio", "Agosto", "Septiembre", "Octubre", "Noviembre", "Diciembre"
            };

            LabelsMeses = meses;

            var datosPorAnio = datos.GroupBy(d => d.Anio)
                .ToDictionary(g => g.Key, g => g.ToDictionary(m => m.Mes, m => m.Total));

            SeriesCollection2 = new SeriesCollection();

            foreach (var anio in datosPorAnio.Keys.OrderBy(x => x))
            {
                var valores = new ChartValues<double>();

                for (int mes = 1; mes <= 12; mes++)
                {
                    valores.Add(datosPorAnio[anio].ContainsKey(mes) ? (double)datosPorAnio[anio][mes] : 0);
                }

                SeriesCollection2.Add(new LineSeries
                {
                    Title = anio.ToString(),
                    Values = valores,
                    PointGeometry = DefaultGeometries.Circle,
                    PointGeometrySize = 5
                });
            }
        }

        private void CargarPagosRecientes()
        {
            icPagosRecientes.ItemsSource = pagosConexion.ObtenerActividadReciente(8);
        }

        // Variación contra el periodo anterior en la misma fecha (ayer, semana pasada, mes anterior) e ingreso esperado.
        private void CargarComparativas(DateTime referencia, decimal hoy, decimal semana, decimal mes)
        {
            DateTime ayer = referencia.AddDays(-1);
            MostrarVariacion(deltaHoy, notaHoy, hoy, pagosConexion.ObtenerTotalIngresosRango(ayer, ayer), "vs. ayer");

            var rangoSemana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(referencia);
            decimal semanaPasada = pagosConexion.ObtenerTotalIngresosRango(rangoSemana.Lunes.AddDays(-7), referencia.AddDays(-7));
            MostrarVariacion(deltaSemana, notaSemana, semana, semanaPasada, "vs. misma fecha sem. pasada");

            DateTime inicioMesAnterior = new DateTime(referencia.Year, referencia.Month, 1).AddMonths(-1);
            int diaComparado = Math.Min(referencia.Day, DateTime.DaysInMonth(inicioMesAnterior.Year, inicioMesAnterior.Month));
            decimal mesAnterior = pagosConexion.ObtenerTotalIngresosRango(inicioMesAnterior, inicioMesAnterior.AddDays(diaComparado - 1));
            MostrarVariacion(deltaMes, notaMes, mes, mesAnterior, "vs. " + inicioMesAnterior.ToString("MMMM", Mexico) + " a esta fecha");

            txtTotalEsperado.Text = pagosConexion.ObtenerTotalEsperadoPagado().ToString("C2", Mexico);
            int sociosActivos = pagosConexion.ObtenerReporteMembresiasActivos().Sum(p => p.TotalUsuarios);
            notaEsperado.Text = sociosActivos.ToString("N0", Mexico) + " socios activos × precio de su plan";
        }

        private void MostrarVariacion(TextBlock porcentaje, TextBlock nota, decimal actual, decimal anterior, string comparado)
        {
            nota.Text = comparado;
            if (anterior <= 0)
            {
                porcentaje.Text = string.Empty;
                return;
            }

            decimal variacion = (actual - anterior) / anterior;
            porcentaje.Text = (variacion >= 0 ? "▲ " : "▼ ") + Math.Abs(variacion).ToString("P0", Mexico);
            porcentaje.SetResourceReference(TextBlock.ForegroundProperty, variacion >= 0 ? "Ok" : "Bad");
        }

        private DateTime _referenciaPorVencer = DateTime.Today;

        // Refresco automático de la lista: recoge renovaciones cobradas en otro puesto con Inicio abierto.
        private readonly DispatcherTimer _refrescoPorVencer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(60) };
        private bool _refrescandoPorVencer;
        // Cambia con cada lista mostrada: una consulta de fondo iniciada antes de un cobro no debe pisar la lista posterior.
        private int _versionPorVencer;

        private void ReintentarPorVencer_Click(object sender, RoutedEventArgs e)
        {
            CargarPorVencer(_referenciaPorVencer);
        }

        // Socios que vencen entre hoy y VigenciaVista.DiasVencePronto: la misma ventana que el filtro «Vencen pronto» de Miembros
        // (el enlace «Ver todos»), con su botón Cobrar.
        private void CargarPorVencer(DateTime referencia)
        {
            List<SocioPorVencer> lista = null;
            try
            {
                DataTable tabla = new Miembro_Conexion().ObtenerSociosPorVencer(referencia, 0, VigenciaVista.DiasVencePronto);
                lista = ListaPorVencer.Construir(tabla, referencia);
            }
            catch (Exception)
            {
                // Sin permiso de socios o sin conexión: se avisa con «Reintentar» (no se afirma que nadie vence) y el resto del tablero sigue.
            }

            MostrarPorVencer(lista, referencia);
        }

        // Consulta en segundo plano y sin contar como actividad del operador (no alarga la sesión por inactividad).
        private void RefrescarPorVencer()
        {
            // Sin permiso no se consulta: cada intento denegado quedaría auditado.
            if (_refrescandoPorVencer || !IsLoaded || !Autorizacion.TienePermisoActual(PermisoOperacion.VerSocios))
            {
                return;
            }

            _refrescandoPorVencer = true;
            int version = _versionPorVencer;
            DateTime hoy = DateTime.Today;
            Task.Run(() => ListaPorVencer.Construir(
                new Miembro_Conexion().ObtenerSociosPorVencer(hoy, 0, VigenciaVista.DiasVencePronto, false), hoy)).ContinueWith(t =>
            {
                // Leer la excepción la marca como observada; el fallo se muestra con «Reintentar».
                List<SocioPorVencer> lista = t.Exception == null ? t.Result : null;
                if (Dispatcher.HasShutdownStarted)
                {
                    return;
                }

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    _refrescandoPorVencer = false;
                    if (IsLoaded && SesionOperador.EstaAutenticado && version == _versionPorVencer)
                    {
                        MostrarPorVencer(lista, hoy);
                    }
                }));
            });
        }

        // lista = null: la consulta falló.
        private void MostrarPorVencer(List<SocioPorVencer> lista, DateTime referencia)
        {
            _versionPorVencer++;
            _referenciaPorVencer = referencia;
            txtTituloPorVencer.Text = VigenciaVista.DiasVencePronto == 1
                ? "Vencen hoy o mañana"
                : "Vencen en los próximos " + VigenciaVista.DiasVencePronto + " días";

            // Sin cambios no se reemplazan las filas: el refresco no quita el foco del teclado ni corta un clic en «Cobrar».
            if (lista == null || !ListaPorVencer.SonIguales(icPorVencer.ItemsSource as List<SocioPorVencer>, lista))
            {
                icPorVencer.ItemsSource = lista;
            }

            panelErrorPorVencer.Visibility = lista == null ? Visibility.Visible : Visibility.Collapsed;
            txtSinPorVencer.Visibility = lista != null && lista.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
    }
}
