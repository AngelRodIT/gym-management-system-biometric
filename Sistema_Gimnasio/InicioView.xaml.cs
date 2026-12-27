using System;
using System.Collections.Generic;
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
                // Se bloqueó con un mensaje de la propia apertura a la vista: la ventana ya está cerrada y no se puede mostrar (#125).
                if (!SesionOperador.EstaAutenticado) return;
                pagoWindow.ShowDialog();

                // Si la sesión se cerró durante el cobro, el bloqueo ya llevó al login: no se recarga sin sesión.
                if (SesionOperador.EstaAutenticado)
                {
                    CargarTablero(Hoy);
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

        public event PropertyChangedEventHandler PropertyChanged;

        private SeriesCollection _seriesCollection;
        private SeriesCollection _seriesCollection1;
        private string[] _labelsSemanaActual;
        private string[] _labelsSemanasMes;

        public InicioView()
        {
            Autorizacion.Exigir(PermisoOperacion.VerReportesIngresos, "Abrir tablero de ingresos");
            InitializeComponent();
            DataContext = this;
            _entregar = accion => Dispatcher.BeginInvoke(accion);
            CargarTablero(Hoy);

            _refresco.Tick += (s, e) => RefrescarTablero();
            Loaded += InicioView_Loaded;
            Unloaded += InicioView_Unloaded;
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

        private void OnPropertyChanged([CallerMemberName] string propertyName = null)
        {
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
        }

        // Refresco automático: recoge renovaciones cobradas en otro puesto con Inicio abierto y el cambio de día.
        private readonly DispatcherTimer _refresco = new DispatcherTimer { Interval = TimeSpan.FromSeconds(60) };

        // Reloj del puesto y entrega de resultados en el hilo de la interfaz: campos para que las pruebas controlen el día y el orden.
        private Func<DateTime> _ahora = () => DateTime.Now;
        private Action<Action> _entregar;

        private DateTime Hoy
        {
            get { return _ahora().Date; }
        }

        // Cada carga pedida invalida las anteriores: una consulta iniciada antes de un cobro no pisa lo que se muestre después.
        private volatile int _versionIngresos;
        private volatile int _versionPorVencer;

        // Día de la carga en curso; null = ninguna.
        private DateTime? _ingresosPedidos;
        private DateTime? _porVencerPedidos;

        // Fecha de referencia de los importes mostrados y momento en que se pidieron los datos mostrados (null = todavía ninguno).
        private DateTime _referenciaIngresos;
        private DateTime? _ingresosConsultados;
        private DateTime? _porVencerConsultado;
        private bool _cargaInterrumpida;

        /// <summary>
        /// Carga en segundo plano todas las tarjetas y gráficos del tablero tomando una única fecha de referencia local
        /// para evitar desfases entre consultas al cruzar medianoche o de reloj entre cliente y SQL Server.
        /// </summary>
        public void CargarTablero(DateTime fechaReferencia)
        {
            CargarIngresos(fechaReferencia.Date, false);
            CargarPorVencer(fechaReferencia.Date, false);
        }

        private void InicioView_Loaded(object sender, RoutedEventArgs e)
        {
            _refresco.Start();

            // Solo si la vista se retiró con una carga a medias y se vuelve a mostrar.
            if (_cargaInterrumpida)
            {
                _cargaInterrumpida = false;
                CargarTablero(Hoy);
            }
        }

        // Fuera de la ventana, lo que quede pendiente ya no se entrega.
        private void InicioView_Unloaded(object sender, RoutedEventArgs e)
        {
            _refresco.Stop();
            _cargaInterrumpida = _ingresosPedidos.HasValue || _porVencerPedidos.HasValue;
            _versionIngresos++;
            _versionPorVencer++;
            _ingresosPedidos = null;
            _porVencerPedidos = null;
        }

        private void RefrescarTablero()
        {
            if (!IsLoaded)
            {
                return;
            }

            // Una carga pendiente de otro día no impide pedir el nuevo.
            // Sin permiso no se consulta: cada intento denegado quedaría auditado.
            DateTime hoy = Hoy;
            if (_porVencerPedidos != hoy && Autorizacion.TienePermisoActual(PermisoOperacion.VerSocios))
            {
                CargarPorVencer(hoy, true);
            }

            // Al cambiar el día, la cabecera y los importes pasan juntos a la fecha nueva. Tras un fallo se vuelve a intentar.
            if (_ingresosPedidos != hoy && (hoy != _referenciaIngresos || avisoIngresos.Visibility == Visibility.Visible)
                && Autorizacion.TienePermisoActual(PermisoOperacion.VerReportesIngresos))
            {
                CargarIngresos(hoy, true);
            }
        }

        // Consulta fuera del hilo de la interfaz y entrega el resultado en él (null = la consulta falló) solo si sigue siendo la
        // última carga pedida, de esta vista, y la sesión es la misma que la pidió.
        // La consulta recibe el número de esa sesión para ligarse a ella: puede ejecutarse cuando ya hay otra.
        private void ConsultarEnSegundoPlano<T>(Func<long, T> consulta, Func<bool> esLaUltima, Action<T> mostrar) where T : class
        {
            long sesion = SesionOperador.Generacion;
            Task.Run(() => consulta(sesion)).ContinueWith(t =>
            {
                // Leer la excepción la marca como observada; el fallo se muestra con «Reintentar».
                T resultado = t.Exception == null ? t.Result : null;
                if (Dispatcher.HasShutdownStarted)
                {
                    return;
                }

                _entregar(() =>
                {
                    if (esLaUltima() && SesionOperador.EstaAutenticado && SesionOperador.Generacion == sesion)
                    {
                        mostrar(resultado);
                    }
                });
            });
        }

        private static string Momento(DateTime? consultado)
        {
            return consultado.Value.ToString("dd/MM 'a las' HH:mm", Mexico);
        }

        // ---------- Importes, gráficos y pagos recientes ----------

        // Contenido de un texto del tablero, preparado fuera del hilo de la interfaz.
        private sealed class Texto
        {
            public string Text = string.Empty;
            public string Pincel;
        }

        // Todo lo que se lee de una vez: se muestra completo o no se toca nada. Cada Texto se llama como el control que lo muestra.
        private sealed class Ingresos
        {
            public DateTime Referencia;
            public double[] Semana;
            public double[] Mes;
            public List<ActividadReciente> Recientes;
            public readonly Texto txtTotalPagado = new Texto();
            public readonly Texto txtTotalPagadoDias = new Texto();
            public readonly Texto deltaHoy = new Texto();
            public readonly Texto notaHoy = new Texto();
            public readonly Texto txtTotalPagadoSemana = new Texto();
            public readonly Texto deltaSemana = new Texto();
            public readonly Texto notaSemana = new Texto();
            public readonly Texto txtTotalPagadoMes = new Texto();
            public readonly Texto deltaMes = new Texto();
            public readonly Texto notaMes = new Texto();
            public readonly Texto txtTotalEsperado = new Texto();
            public readonly Texto notaEsperado = new Texto();
        }

        private void ReintentarIngresos_Click(object sender, RoutedEventArgs e)
        {
            if (_ingresosPedidos != Hoy)
            {
                CargarIngresos(Hoy, false);
            }
        }

        // La recarga automática no muestra «Cargando…»: los datos anteriores siguen a la vista hasta tener los nuevos.
        private void CargarIngresos(DateTime referencia, bool automatica)
        {
            int version = ++_versionIngresos;
            DateTime pedido = _ahora();
            _ingresosPedidos = referencia;
            if (!_ingresosConsultados.HasValue)
            {
                MostrarFechas(referencia);
            }

            if (!automatica)
            {
                txtCargandoIngresos.Visibility = Visibility.Visible;
                MostrarSinRecientes("Cargando…");
            }

            ConsultarEnSegundoPlano(
                sesion => LeerIngresos(referencia, sesion, () => version == _versionIngresos),
                () => version == _versionIngresos,
                datos =>
                {
                    // La respuesta cruzó la medianoche: «hoy» ya es otro día, así que se descarta y se pide el nuevo.
                    if (referencia != Hoy)
                    {
                        CargarIngresos(Hoy, true);
                        return;
                    }

                    _ingresosPedidos = null;
                    MostrarIngresos(datos, pedido);
                });
        }

        // Se deja de consultar si ya se pidió otra carga. Las consultas no cuentan como actividad del operador (pueden terminar mucho
        // después del clic) y se rechazan si ya no está la sesión que las pidió.
        private static Ingresos LeerIngresos(DateTime referencia, long sesion, Func<bool> esLaUltima)
        {
            Pagos_conexion pagosConexion = new Pagos_conexion { RenovarSesion = false, SesionEsperada = sesion };
            Ingresos datos = new Ingresos { Referencia = referencia };
            Action[] consultas =
            {
                () => datos.Semana = ReportesPeriodoCalculador.ProyectarMontosSemanaActual(pagosConexion.ObtenerPagosSemanaActual(referencia))
                    .Select(m => (double)m).ToArray(),
                () => datos.Mes = pagosConexion.ObtenerPagosPorSemanaDelMesActual(referencia).Select(d => (double)d.Total).ToArray(),
                () => LeerTotales(pagosConexion, datos),
                () => LeerEsperado(pagosConexion, datos),
                () => datos.Recientes = pagosConexion.ObtenerActividadReciente(8)
            };

            foreach (Action consulta in consultas)
            {
                if (!esLaUltima())
                {
                    return null;
                }

                consulta();
            }

            return datos;
        }

        // Totales y su variación contra el periodo anterior en la misma fecha (ayer, semana pasada, mes anterior).
        private static void LeerTotales(Pagos_conexion pagosConexion, Ingresos datos)
        {
            DateTime referencia = datos.Referencia;
            datos.txtTotalPagado.Text = pagosConexion.ObtenerTotal().ToString("C2", Mexico);

            decimal hoy = pagosConexion.ObtenerTotalDias(referencia);
            datos.txtTotalPagadoDias.Text = hoy.ToString("C2", Mexico);
            DateTime ayer = referencia.AddDays(-1);
            CalcularVariacion(datos.deltaHoy, datos.notaHoy, hoy, pagosConexion.ObtenerTotalIngresosRango(ayer, ayer), "vs. ayer");

            decimal semana = pagosConexion.ObtenerTotalSemana(referencia);
            datos.txtTotalPagadoSemana.Text = semana.ToString("C2", Mexico);
            var rangoSemana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(referencia);
            decimal semanaPasada = pagosConexion.ObtenerTotalIngresosRango(rangoSemana.Lunes.AddDays(-7), referencia.AddDays(-7));
            CalcularVariacion(datos.deltaSemana, datos.notaSemana, semana, semanaPasada, "vs. misma fecha sem. pasada");

            decimal mes = pagosConexion.ObtenerTotalMes(referencia);
            datos.txtTotalPagadoMes.Text = mes.ToString("C2", Mexico);
            DateTime inicioMesAnterior = new DateTime(referencia.Year, referencia.Month, 1).AddMonths(-1);
            int diaComparado = Math.Min(referencia.Day, DateTime.DaysInMonth(inicioMesAnterior.Year, inicioMesAnterior.Month));
            decimal mesAnterior = pagosConexion.ObtenerTotalIngresosRango(inicioMesAnterior, inicioMesAnterior.AddDays(diaComparado - 1));
            CalcularVariacion(datos.deltaMes, datos.notaMes, mes, mesAnterior, "vs. " + inicioMesAnterior.ToString("MMMM", Mexico) + " a esta fecha");
        }

        private static void LeerEsperado(Pagos_conexion pagosConexion, Ingresos datos)
        {
            datos.txtTotalEsperado.Text = pagosConexion.ObtenerTotalEsperadoPagado().ToString("C2", Mexico);
            int sociosActivos = pagosConexion.ObtenerReporteMembresiasActivos().Sum(p => p.TotalUsuarios);
            datos.notaEsperado.Text = sociosActivos.ToString("N0", Mexico) + " socios activos × precio de su plan";
        }

        private static void CalcularVariacion(Texto porcentaje, Texto nota, decimal actual, decimal anterior, string comparado)
        {
            nota.Text = comparado;
            if (anterior <= 0)
            {
                return;
            }

            decimal variacion = (actual - anterior) / anterior;
            porcentaje.Text = (variacion >= 0 ? "▲ " : "▼ ") + Math.Abs(variacion).ToString("P0", Mexico);
            porcentaje.Pincel = variacion >= 0 ? "Ok" : "Bad";
        }

        // datos = null: la consulta falló. Lo que ya estaba a la vista se conserva, con su fecha.
        private void MostrarIngresos(Ingresos datos, DateTime pedido)
        {
            txtCargandoIngresos.Visibility = Visibility.Collapsed;
            avisoIngresos.Visibility = datos == null ? Visibility.Visible : Visibility.Collapsed;
            if (datos == null)
            {
                txtAvisoIngresos.Text = _ingresosConsultados.HasValue
                    ? "No se pudieron actualizar los ingresos. Se muestran los del " + Momento(_ingresosConsultados) + "."
                    : "No se pudieron consultar los ingresos.";
                MostrarSinRecientes(_ingresosConsultados.HasValue ? "Aún no hay movimientos." : "Sin datos.");
                return;
            }

            _ingresosConsultados = pedido;
            _referenciaIngresos = datos.Referencia;
            MostrarFechas(datos.Referencia);

            Mostrar(txtTotalPagado, datos.txtTotalPagado);
            Mostrar(txtTotalPagadoDias, datos.txtTotalPagadoDias);
            Mostrar(deltaHoy, datos.deltaHoy);
            Mostrar(notaHoy, datos.notaHoy);
            Mostrar(txtTotalPagadoSemana, datos.txtTotalPagadoSemana);
            Mostrar(deltaSemana, datos.deltaSemana);
            Mostrar(notaSemana, datos.notaSemana);
            Mostrar(txtTotalPagadoMes, datos.txtTotalPagadoMes);
            Mostrar(deltaMes, datos.deltaMes);
            Mostrar(notaMes, datos.notaMes);
            Mostrar(txtTotalEsperado, datos.txtTotalEsperado);
            Mostrar(notaEsperado, datos.notaEsperado);

            LabelsSemanasMes = ReportesPeriodoCalculador.NombresDiasSemana.Select(d => d.Substring(0, 3)).ToArray();
            SeriesCollection1 = CrearSerie(datos.Semana);
            LabelsSemanaActual = ReportesPeriodoCalculador.CalcularSemanasDelMes(datos.Referencia)
                .Select(s => $"{s.InicioVisible.Day}–{s.FinVisible.Day}").ToArray();
            SeriesCollection = CrearSerie(datos.Mes);
            graficoSemana.Visibility = Visibility.Visible;
            graficoMes.Visibility = Visibility.Visible;

            icPagosRecientes.ItemsSource = datos.Recientes;
            MostrarSinRecientes("Aún no hay movimientos.");
        }

        private void MostrarFechas(DateTime referencia)
        {
            var semana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(referencia);
            FechaTablero.Text = referencia.ToString("D", Mexico);
            SemanaTablero.Text = $"{semana.Lunes:dd/MM} al {semana.Domingo:dd/MM} · Por día";
            MesTablero.Text = referencia.ToString("MMMM yyyy", Mexico) + " · Por semana";
        }

        private static void Mostrar(TextBlock destino, Texto origen)
        {
            destino.Text = origen.Text;
            if (origen.Pincel != null)
            {
                destino.SetResourceReference(TextBlock.ForegroundProperty, origen.Pincel);
            }
        }

        private void MostrarSinRecientes(string texto)
        {
            txtSinRecientes.Text = texto;
            txtSinRecientes.Visibility = icPagosRecientes.HasItems ? Visibility.Collapsed : Visibility.Visible;
        }

        private SeriesCollection CrearSerie(double[] valores)
        {
            return new SeriesCollection
            {
                new ColumnSeries
                {
                    Title = "Ingresos",
                    Values = new ChartValues<double>(valores),
                    Fill = TryFindResource("Grafico") as Brush ?? Brushes.Gray, // pincel del tema
                    StrokeThickness = 0,
                    MaxColumnWidth = 42,
                    LabelPoint = p => p.Y.ToString("C2", Mexico)
                }
            };
        }

        // ---------- Socios por vencer ----------

        private void ReintentarPorVencer_Click(object sender, RoutedEventArgs e)
        {
            if (_porVencerPedidos != Hoy)
            {
                CargarPorVencer(Hoy, false);
            }
        }

        // Socios que vencen entre hoy y VigenciaVista.DiasVencePronto: la misma ventana que el filtro «Vencen pronto» de Miembros
        // (el enlace «Ver todos»), con su botón Cobrar.
        private void CargarPorVencer(DateTime referencia, bool automatica)
        {
            int version = ++_versionPorVencer;
            DateTime pedido = _ahora();
            _porVencerPedidos = referencia;
            if (!automatica && !icPorVencer.HasItems)
            {
                txtSinPorVencer.Text = "Cargando…";
                txtSinPorVencer.Visibility = Visibility.Visible;
            }

            ConsultarEnSegundoPlano(
                sesion => ListaPorVencer.Construir(
                    new Miembro_Conexion().ObtenerSociosPorVencer(referencia, 0, renovarSesion: false, sesionEsperada: sesion, diasFuturos: VigenciaVista.DiasVencePronto),
                    referencia),
                () => version == _versionPorVencer,
                lista =>
                {
                    if (referencia != Hoy)
                    {
                        CargarPorVencer(Hoy, true);
                        return;
                    }

                    _porVencerPedidos = null;
                    MostrarPorVencer(lista, pedido);
                });
        }

        // lista = null: la consulta falló. No se afirma que nadie vence y la última lista se conserva, con su fecha.
        private void MostrarPorVencer(List<SocioPorVencer> lista, DateTime pedido)
        {
            panelErrorPorVencer.Visibility = lista == null ? Visibility.Visible : Visibility.Collapsed;
            txtSinPorVencer.Visibility = lista != null && lista.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            if (lista == null)
            {
                txtErrorPorVencer.Text = _porVencerConsultado.HasValue
                    ? "No se pudo actualizar. Lista del " + Momento(_porVencerConsultado) + "."
                    : "No se pudo consultar los vencimientos.";
                return;
            }

            _porVencerConsultado = pedido;
            txtSinPorVencer.Text = "Nadie vence en este periodo.";
            txtTituloPorVencer.Text = VigenciaVista.DiasVencePronto == 1
                ? "Vencen hoy o mañana"
                : "Vencen en los próximos " + VigenciaVista.DiasVencePronto + " días";

            // Sin cambios no se reemplazan las filas: el refresco no quita el foco del teclado ni corta un clic en «Cobrar».
            if (!ListaPorVencer.SonIguales(icPorVencer.ItemsSource as List<SocioPorVencer>, lista))
            {
                icPorVencer.ItemsSource = lista;
            }
        }
    }
}
