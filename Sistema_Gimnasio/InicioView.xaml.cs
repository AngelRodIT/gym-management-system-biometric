using System;
using System.Collections.Generic;
using System.Data;
using System.ComponentModel;
using System.Linq;
using System.Globalization;
using System.Windows;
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

        private void ReintentarPorVencer_Click(object sender, RoutedEventArgs e)
        {
            CargarPorVencer(_referenciaPorVencer);
        }

        // Socios que vencen entre hoy y VigenciaVista.DiasVencePronto: la misma ventana que el filtro «Vencen pronto» de Miembros
        // (el enlace «Ver todos»), con su botón Cobrar.
        private void CargarPorVencer(DateTime referencia)
        {
            _referenciaPorVencer = referencia;
            txtTituloPorVencer.Text = "Vencen en los próximos " + VigenciaVista.DiasVencePronto + " días";
            List<SocioPorVencer> lista = new List<SocioPorVencer>();
            bool falloConsulta = false;
            try
            {
                DataTable tabla = new Miembro_Conexion().ObtenerSociosPorVencer(referencia, 0, VigenciaVista.DiasVencePronto);
                foreach (DataRow fila in tabla.Rows)
                {
                    DateTime fin = Convert.ToDateTime(fila["fechaFin"]);
                    DateTime? inicio = fila["fechaInicio"] == DBNull.Value ? (DateTime?)null : Convert.ToDateTime(fila["fechaInicio"]);
                    // Misma regla que acceso y Miembros (inicio, fin y plan): sin plan o con inicio futuro no "vence".
                    EstadoVigencia estado = VigenciaVista.Evaluar(inicio, fin, referencia, fila["idMembresia"] != DBNull.Value);
                    if (estado.Clave == "gray" || estado.Clave == "pend")
                    {
                        continue;
                    }

                    string nombre = fila["nombre"].ToString();
                    string plan = fila["NombreMembresia"] == DBNull.Value ? "Sin plan" : fila["NombreMembresia"].ToString();
                    if (fila["PrecioMembresia"] != DBNull.Value)
                    {
                        decimal precio = Convert.ToDecimal(fila["PrecioMembresia"]);
                        plan += " · " + precio.ToString(precio % 1 == 0 ? "C0" : "C2", Mexico);
                    }

                    var palabras = nombre.Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
                    lista.Add(new SocioPorVencer
                    {
                        Id = Convert.ToInt64(fila["id"]),
                        Nombre = nombre,
                        Iniciales = string.Concat(palabras.Take(2).Select(p => StringInfo.GetNextTextElement(p))).ToUpperInvariant(),
                        PlanTexto = plan,
                        EstadoClave = estado.Clave,
                        EstadoTexto = estado.Texto
                    });
                }
            }
            catch (Exception)
            {
                // Sin permiso de socios o sin conexión: se avisa con «Reintentar» (no se afirma que nadie vence) y el resto del tablero sigue.
                falloConsulta = true;
                lista.Clear();
            }

            icPorVencer.ItemsSource = lista;
            panelErrorPorVencer.Visibility = falloConsulta ? Visibility.Visible : Visibility.Collapsed;
            txtSinPorVencer.Visibility = lista.Count == 0 && !falloConsulta ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    /// <summary>Fila de "Vencen esta semana" en el tablero de inicio.</summary>
    internal sealed class SocioPorVencer
    {
        public long Id { get; set; }
        public string Nombre { get; set; }
        public string Iniciales { get; set; }
        public string PlanTexto { get; set; }
        public string EstadoClave { get; set; }
        public string EstadoTexto { get; set; }
    }
}
