using System;
using System.Collections.Generic;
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
            FechaTablero.Text = referencia.ToString("D", Mexico);
            SemanaTablero.Text = $"{semana.Lunes:dd/MM} al {semana.Domingo:dd/MM} · Por día";
            MesTablero.Text = referencia.ToString("MMMM yyyy", Mexico) + " · Por semana";
            CargarGraficoSemanaActual(referencia);
            CargarDatos(referencia);
            CargarGraficoMensual();
            CargarPagosRecientes();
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

            decimal totalFiltrado = pagosConexion.ObtenerTotal();
            txtTotalPagado.Content = totalFiltrado.ToString("C2", Mexico);
            decimal totalFiltradoDias = pagosConexion.ObtenerTotalDias(fechaReferencia);
            txtTotalPagadoDias.Content = totalFiltradoDias.ToString("C2", Mexico);
            decimal totalFiltradoSemana = pagosConexion.ObtenerTotalSemana(fechaReferencia);
            txtTotalPagadoSemana.Content = totalFiltradoSemana.ToString("C2", Mexico);
            decimal totalFiltradoMeses = pagosConexion.ObtenerTotalMes(fechaReferencia);
            txtTotalPagadoMes.Content = totalFiltradoMeses.ToString("C2", Mexico);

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
            icPagosRecientes.ItemsSource = pagosConexion.ObtenerPagosRecientes();
        }
    }
}
