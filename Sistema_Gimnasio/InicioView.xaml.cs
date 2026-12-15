using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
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

            LabelsSemanaActual = datos.Select(d => d.Semana).ToArray();
            var valores = datos.Select(d => (double)d.Total).ToArray();

            decimal totalFiltrado = pagosConexion.ObtenerTotal();
            txtTotalPagado.Text = totalFiltrado.ToString("C");
            decimal totalFiltradoDias = pagosConexion.ObtenerTotalDias(fechaReferencia);
            txtTotalPagadoDias.Text = totalFiltradoDias.ToString("C");
            decimal totalFiltradoSemana = pagosConexion.ObtenerTotalSemana(fechaReferencia);
            txtTotalPagadoSemana.Text = totalFiltradoSemana.ToString("C");
            decimal totalFiltradoMeses = pagosConexion.ObtenerTotalMes(fechaReferencia);
            txtTotalPagadoMes.Text = totalFiltradoMeses.ToString("C");

            SeriesCollection = new SeriesCollection
            {
                new LineSeries
                {
                    Title = "Ingresos",
                    Values = new ChartValues<double>(valores),
                    PointGeometry = DefaultGeometries.Circle,
                    PointGeometrySize = 5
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

            LabelsSemanasMes = ReportesPeriodoCalculador.NombresDiasSemana;
            var valores = montosOrdenados.Select(m => (double)m).ToArray();

            SeriesCollection1 = new SeriesCollection
            {
                new LineSeries
                {
                    Title = "Ingresos",
                    Values = new ChartValues<double>(valores),
                    PointGeometry = DefaultGeometries.Circle,
                    PointGeometrySize = 5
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
