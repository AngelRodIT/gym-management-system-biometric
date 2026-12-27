using BiometricApp;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;
using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Pantalla de recepción: búsqueda, lector y reloj, última lectura, "Por cobrar" y "Entradas de hoy".
    /// Solo presentación y navegación: la decisión de acceso, el registro de entrada y el cobro siguen en
    /// ServicioAsistencia y PagoButWindow (sin lógica nueva de admisión).
    /// </summary>
    public partial class SistemaAcceso
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");

        private const int DiasPorVencer = 3;
        private const string MotivoEntradaTrasCobro = "Entrada tras cobro de renovación en recepción";

        private bool _modoBloqueo;
        private DispatcherTimer _relojTimer;
        private int _ticsReloj;
        private bool _actualizandoActividad;
        // Un refresco pedido mientras otro está en curso no se pierde: se repite al terminar.
        private bool _refrescoPendiente;
        // "Pagó y pasó" pertenece a una solicitud concreta de acceso (y a un socio): una lectura posterior no lo hereda.
        private long _solicitudTrasCobro;
        private long? _socioTrasCobro;

        // Última lectura mostrada en la tarjeta (para "Cobrar y dejar pasar")
        private long? _socioTarjeta;
        private string _origenTarjeta;

        // Rechazos por huella de esta sesión que la auditoría aún no refleja (sin #61 no los persiste; con #61 se fusionan sin duplicar).
        private readonly List<RechazoSesion> _rechazosSesion = new List<RechazoSesion>();

        private List<SocioBusqueda> _catalogoSocios;
        private bool _cargandoCatalogo;

        // Recupera el lector si deja de leer. Mientras lo tenga un alta o la huella de un socio (FingerprintManager.Reservado) no lo toca.
        private readonly VigilanteLector _vigilante;

        private sealed class RechazoSesion
        {
            public long? IdMiembro { get; set; }
            public string Nombre { get; set; }
            public string Detalle { get; set; }
            // Estado de la decisión (Vencido, SinPlan, PendienteInicio): igual que "Decision=" de la auditoría.
            public string Estado { get; set; }
            public DateTime Fecha { get; set; }
        }

        // Ventana en la que dos rechazos del mismo socio y motivo se consideran el mismo intento.
        private const int SegundosDuplicado = 60;

        internal sealed class SocioPorCobrar
        {
            public long Id { get; set; }
            public string Nombre { get; set; }
            public string Subtitulo { get; set; }
            public string Clave { get; set; }
            public bool Urgente { get; set; }
        }

        internal sealed class EventoAccesoVista
        {
            public DateTime Fecha { get; set; }
            public string Hora { get; set; }
            public string Nombre { get; set; }
            public string Detalle { get; set; }
            public string Clave { get; set; }
        }

        private sealed class SocioBusqueda
        {
            public long Id { get; set; }
            public string Nombre { get; set; }
            public string Detalle { get; set; }
            public string Texto { get; set; }
        }

        private sealed class ActividadRecepcion
        {
            public List<SocioPorCobrar> Intentaron = new List<SocioPorCobrar>();
            public List<SocioPorCobrar> VencenHoy = new List<SocioPorCobrar>();
            public List<SocioPorCobrar> PorVencer = new List<SocioPorCobrar>();
            public List<EventoAccesoVista> Eventos = new List<EventoAccesoVista>();
        }

        // Hora local de este equipo (la regla de acceso la decide ServicioAsistencia con la hora del servidor).
        private static DateTime AhoraLocal()
        {
            return DateTime.UtcNow.ToLocalTime();
        }

        /// <summary>Abre la vista ya bloqueada (pruebas); en la aplicación se bloquea con el botón «Bloquear pantalla».</summary>
        public SistemaAcceso(bool bloqueada)
            : this()
        {
            if (bloqueada) ActivarPantallaBloqueada();
        }

        /// <summary>
        /// Pantalla completa y sin botones de ventana, con el lector y la decisión en curso intactos. Salir exige la sesión de operador
        /// (ver MainWindow.BloquearPantallaAcceso).
        /// </summary>
        internal void ActivarPantallaBloqueada()
        {
            if (_modoBloqueo) return;

            _modoBloqueo = true;
            // Una ventana ya maximizada conserva el hueco de la barra de tareas si solo se le quita el borde.
            WindowState = WindowState.Normal;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            WindowState = WindowState.Maximized;
            btnBloquearPantalla.Visibility = Visibility.Collapsed;
            btnSalirModoAcceso.Visibility = Visibility.Visible;
            if (_distribucionCompacta.HasValue)
            {
                expPorCobrar.IsExpanded = expEntradasHoy.IsExpanded = !_distribucionCompacta.Value;
            }
        }

        // Por debajo de estas medidas la decisión, el lector y los formularios no caben a la vez (p. ej. 1280×720 al 150 %).
        private const double AltoDistribucionCompleta = 720;
        private const double AnchoDistribucionCompleta = 1000;
        private bool? _distribucionCompacta;

        private void vistaAcceso_SizeChanged(object sender, SizeChangedEventArgs e)
        {
            AjustarDistribucion();
        }

        /// <summary>
        /// Distribución completa: los formularios van debajo del lector. Compacta: el lector y la decisión ocupan toda la altura
        /// y «Más opciones» muestra los formularios en el lugar del lector, con la decisión siempre a la vista.
        /// </summary>
        private void AjustarDistribucion()
        {
            // Con el margen incluido: la medida no depende de la distribución que se elija.
            double alto = vistaAcceso.ActualHeight + vistaAcceso.Margin.Top + vistaAcceso.Margin.Bottom;
            double ancho = vistaAcceso.ActualWidth + vistaAcceso.Margin.Left + vistaAcceso.Margin.Right;
            bool compacta = alto < AltoDistribucionCompleta || ancho < AnchoDistribucionCompleta;
            if (_distribucionCompacta == compacta)
            {
                return;
            }

            _distribucionCompacta = compacta;
            vistaAcceso.Margin = compacta ? new Thickness(12, 8, 12, 8) : new Thickness(22, 16, 22, 16);
            txtTituloVista.Visibility = compacta ? Visibility.Collapsed : Visibility.Visible;
            btnMasOpciones.Visibility = compacta ? Visibility.Visible : Visibility.Collapsed;
            filaPrincipal.Height = compacta ? new GridLength(1, GridUnitType.Star) : new GridLength(420);
            filaFormularios.Height = compacta ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
            Grid.SetRow(scrollFormularios, compacta ? 1 : 2);
            Grid.SetColumnSpan(scrollFormularios, compacta ? 1 : 2);
            scrollFormularios.Margin = compacta ? new Thickness(0) : new Thickness(0, 8, 0, 0);

            Grid.SetColumnSpan(tarjetaPorCobrar, compacta ? 3 : 1);
            Grid.SetRow(tarjetaEntradas, compacta ? 1 : 0);
            Grid.SetColumn(tarjetaEntradas, compacta ? 0 : 2);
            Grid.SetColumnSpan(tarjetaEntradas, compacta ? 3 : 1);
            tarjetaEntradas.Margin = compacta ? new Thickness(0, 8, 0, 0) : new Thickness(0);
            if (_modoBloqueo)
            {
                expPorCobrar.IsExpanded = expEntradasHoy.IsExpanded = !compacta;
            }

            MostrarOpciones(false);
        }

        // El control WinForms del lector no admite nada encima: mientras se ven los formularios, su tarjeta se oculta (sigue leyendo).
        private void MostrarOpciones(bool abiertas)
        {
            bool compacta = _distribucionCompacta == true;
            bool enLugarDelLector = compacta && abiertas;
            tarjetaLector.Visibility = enLugarDelLector ? Visibility.Collapsed : Visibility.Visible;
            scrollFormularios.Visibility = !compacta || abiertas ? Visibility.Visible : Visibility.Collapsed;
            columnaLector.Width = enLugarDelLector ? new GridLength(1, GridUnitType.Star) : new GridLength(300);
            btnMasOpciones.Content = abiertas ? "Ver lector" : "Más opciones";
        }

        private void MasOpciones_Click(object sender, RoutedEventArgs e)
        {
            MostrarOpciones(scrollFormularios.Visibility != Visibility.Visible);
        }

        private void InicializarPanelRecepcion()
        {
            // En pantallas pequeñas la ventana no debe salirse del área de trabajo.
            Width = Math.Min(Width, SystemParameters.WorkArea.Width);
            Height = Math.Min(Height, SystemParameters.WorkArea.Height);
            ActualizarReloj();
            _relojTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _relojTimer.Tick += RelojTimer_Tick;
            _relojTimer.Start();
            Loaded += (s, e) => RefrescarActividad();
        }

        private void DetenerPanelRecepcion()
        {
            _vigilante.Detener();
            if (_relojTimer != null)
            {
                _relojTimer.Stop();
                _relojTimer.Tick -= RelojTimer_Tick;
                _relojTimer = null;
            }
        }

        private void RelojTimer_Tick(object sender, EventArgs e)
        {
            VigilarLector();
            ActualizarReloj();
            _ticsReloj++;
            // Sin sesión de operador (bloqueo, cierre o expiración) no se consulta nada: ver RefrescarActividad.
            if (_ticsReloj % 60 == 0 && IsVisible && SesionOperador.EstaAutenticado)
            {
                RefrescarActividad();
            }
        }

        // Si el lector está abierto pero no verifica (modo detenido tras un alta cancelada o captura fallida) o se cerró porque falló,
        // el vigilante lo recupera con retroceso (2, 4, 8... hasta 30 s) sin reabrir la recepción.
        private void VigilarLector()
        {
            try
            {
                _vigilante.Tic(verificador != null);
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("No se pudo reintentar la verificación de huellas: " + ex.Message);
            }
        }

        private void ActualizarReloj()
        {
            txtReloj.Text = AhoraLocal().ToString("HH:mm", Mexico);

            // El indicador refleja el estado real: abierto no basta; si el lector no está en modo verificación
            // (p. ej. tras un alta de socio) la recepción no está leyendo huellas y se avisa.
            bool lectorAbierto;
            bool verificando;
            try
            {
                lectorAbierto = FingerprintManager.Instance.IsOpen;
                // En modo verificación debe haber una captura activa (si CaptureAsync falló, p. ej. DP_DEVICE_BUSY, no la hay).
                verificando = lectorAbierto
                    && FingerprintManager.Instance.ModoActual == FingerprintManager.Modo.Verificacion
                    && (FingerprintManager.Instance.EstaCapturando || !_vigilante.SinCaptura);
            }
            catch (Exception)
            {
                lectorAbierto = false;
                verificando = false;
            }

            txtEstadoLector.Text = !lectorAbierto ? "Lector no detectado" : (verificando ? "Lector conectado" : "Lector en pausa");
            // El texto junto a la huella puede quedar recortado: el motivo completo se ve al pasar el ratón sobre el indicador.
            txtEstadoLector.ToolTip = verificando ? null : verificador?.UltimoFallo;
            dotLector.SetResourceReference(
                System.Windows.Shapes.Shape.FillProperty,
                !lectorAbierto ? "Bad" : (verificando ? "Ok" : "Warn"));
        }

        // ---- Tarjeta de última lectura -------------------------------------------------------------------

        private void PintarCabeceraLectura(string titulo, string icono, string claveFondo, string claveTexto)
        {
            txtTituloLectura.Text = titulo;
            txtIconoLectura.Text = icono;
            txtHoraLectura.Text = AhoraLocal().ToString("HH:mm", Mexico);
            cabeceraLectura.Visibility = titulo.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            bdDecision.SetResourceReference(Border.BackgroundProperty, claveFondo);
            bdDecision.SetResourceReference(Border.BorderBrushProperty, claveTexto == "Ink2" ? "Line" : claveTexto);
            txtTituloLectura.SetResourceReference(TextBlock.ForegroundProperty, claveTexto);
            txtIconoLectura.SetResourceReference(TextBlock.ForegroundProperty, claveTexto);
        }

        private void OcultarAccionesTarjeta()
        {
            panelAccionRechazo.Visibility = Visibility.Collapsed;
            btnCobrarRenovacion.Visibility = Visibility.Collapsed;
            btnCobrarRenovacion.Content = "Cobrar renovación";
        }

        // Se invoca desde MostrarConsultando: estado de espera o de verificación en curso.
        private void ActualizarTarjetaEspera(string mensaje)
        {
            _socioTarjeta = null;
            _origenTarjeta = null;
            bool esperando = mensaje != null && mensaje.StartsWith("Esperando", StringComparison.Ordinal);
            PintarCabeceraLectura(esperando ? string.Empty : "Verificando…", "…", "Soft", "Ink2");
            txtHoraLectura.Text = string.Empty;
            OcultarAccionesTarjeta();
        }

        // Se invoca desde MostrarDecision con el resultado ya evaluado por ServicioAsistencia.
        private void ActualizarTarjetaDecision(ResultadoAcceso resultado, long solicitud)
        {
            DecisionAcceso decision = resultado.Decision;
            _socioTarjeta = decision.IdMiembro;
            _origenTarjeta = resultado.Origen;

            if (decision.PuedeAdmitir)
            {
                // «Pagó y pasó» solo si esta solicitud nació del cobro, es del mismo socio y la entrada quedó registrada.
                bool trasCobro = _solicitudTrasCobro == solicitud && solicitud != 0
                                 && _socioTrasCobro.HasValue && decision.IdMiembro == _socioTrasCobro
                                 && (resultado.AsistenciaRegistrada || resultado.YaRegistradaEnVentana);
                PintarCabeceraLectura(trasCobro ? "Pagó y pasó" : "Acceso permitido", "✓", "OkBg", "Ok");
            }
            else if (decision.Estado == EstadoDecisionAcceso.DatosNoDisponibles)
            {
                PintarCabeceraLectura("Datos no disponibles", "!", "WarnBg", "Warn");
            }
            else
            {
                PintarCabeceraLectura("No puede pasar", "✕", "BadBg", "Bad");
            }

            OcultarAccionesTarjeta();

            if (!decision.IdMiembro.HasValue)
            {
                return;
            }

            if (EsRechazoCobrable(decision))
            {
                panelAccionRechazo.Visibility = Visibility.Visible;
            }
            else if (decision.PuedeAdmitir && decision.FechaFin.HasValue
                     && (decision.FechaFin.Value.Date - DateTime.Today).Days <= DiasPorVencer)
            {
                btnCobrarRenovacion.Visibility = Visibility.Visible;
            }
        }

        // Solo vencido o sin plan se resuelve cobrando; no se cobra a un socio inexistente ni sin datos.
        private static bool EsRechazoCobrable(DecisionAcceso decision)
        {
            return decision != null && decision.IdMiembro.HasValue
                   && (decision.Estado == EstadoDecisionAcceso.Vencido || decision.Estado == EstadoDecisionAcceso.SinPlan);
        }

        // Un rechazo cobrable permanece en pantalla hasta que recepción elija "Cobrar y dejar pasar" o "No pasa".
        private static bool RequiereDecisionManual(ResultadoAcceso resultado)
        {
            return resultado != null && resultado.Decision != null && EsRechazoCobrable(resultado.Decision);
        }

        private void RegistrarLecturaRecepcion(ResultadoAcceso resultado)
        {
            DecisionAcceso decision = resultado.Decision;
            // Solo rechazos de un socio identificado (vencido, sin plan o plan por iniciar). «No identificado» y los fallos
            // del lector no son entradas del día: quedan, como mucho, en la tarjeta de última lectura.
            if (decision.IdMiembro.HasValue && resultado.Origen == OrigenAsistencia.Huella
                && (decision.Estado == EstadoDecisionAcceso.Vencido
                    || decision.Estado == EstadoDecisionAcceso.SinPlan
                    || decision.Estado == EstadoDecisionAcceso.PendienteInicio))
            {
                DateTime ahora = ConsultaActividadAcceso.AhoraDelGimnasio();
                string estado = decision.Estado.ToString();
                if (!_rechazosSesion.Any(r => r.IdMiembro == decision.IdMiembro && r.Estado == estado
                                              && Math.Abs((ahora - r.Fecha).TotalSeconds) <= SegundosDuplicado))
                {
                    _rechazosSesion.Add(new RechazoSesion
                    {
                        IdMiembro = decision.IdMiembro,
                        Nombre = decision.NombreSocio,
                        Detalle = decision.Motivo,
                        Estado = estado,
                        Fecha = ahora
                    });
                }
            }

            RefrescarActividad();
        }

        private void NoPasa_Click(object sender, RoutedEventArgs e)
        {
            _coordinadorSolicitudes.Iniciar();
            MostrarConsultando("Esperando lectura de huella…");
            RefrescarActividad();
        }

        private void CobrarYPasar_Click(object sender, RoutedEventArgs e)
        {
            if (_socioTarjeta.HasValue)
            {
                AbrirCobro(_socioTarjeta.Value, true, _origenTarjeta);
            }
        }

        private void CobrarRenovacion_Click(object sender, RoutedEventArgs e)
        {
            if (_socioTarjeta.HasValue)
            {
                AbrirCobro(_socioTarjeta.Value, false, _origenTarjeta);
            }
        }

        private void CobrarLista_Click(object sender, RoutedEventArgs e)
        {
            object etiqueta = (sender as FrameworkElement)?.Tag;
            if (etiqueta == null)
            {
                return;
            }

            AbrirCobro(Convert.ToInt64(etiqueta, CultureInfo.InvariantCulture), false, null);
        }

        // ---- Cobro -----------------------------------------------------------------------------------------

        /// <summary>
        /// Abre el cobro táctil (PagoButWindow en modo táctil: mismo servicio y misma secuencia que el cobro de Miembros).
        /// Con <paramref name="dejarPasar"/>, solo si el cobro queda confirmado se vuelve a evaluar y se registra la entrada
        /// con el flujo existente de ServicioAsistencia; si no se confirma, no se registra nada.
        /// </summary>
        private void AbrirCobro(long idMiembro, bool dejarPasar, string origen)
        {
            // La entrada es de quien pidió cobrar y dejar pasar. Un aviso del cobro puede seguir abierto tras un relevo, y entonces
            // ShowDialog no vuelve hasta que lo responde quien entró (#122).
            long sesion = SesionOperador.Generacion;
            PagoButWindow ventana;
            try
            {
                ventana = new PagoButWindow(idMiembro, true);
                if (SesionOperador.EstaAutenticado) ventana.Owner = this;
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                return;
            }
            catch (Exception ex)
            {
                MessageBox.Show("No se pudo abrir el cobro: " + ex.Message, "Cobro", MessageBoxButton.OK, MessageBoxImage.Error);
                return;
            }

            // Si se bloqueó con un mensaje de la propia apertura a la vista, la ventana ya está cerrada y no se puede mostrar (#125).
            if (SesionOperador.EstaAutenticado) ventana.ShowDialog();
            _catalogoSocios = null;

            if (dejarPasar && ventana.CobroConfirmado)
            {
                if (EsSesionActual(sesion))
                {
                    RegistrarEntradaTrasCobro(idMiembro, origen, sesion);
                }
                else
                {
                    MostrarEntradaNoRegistradaTrasCobro(idMiembro);
                }

                return;
            }

            if (dejarPasar && ventana.CobroSinConfirmar && !EsSesionActual(sesion))
            {
                // El bloqueo cerró el cobro sin saber si quedó hecho: puede confirmarse después, pero ya nadie registrará la entrada.
                MainWindow.RegistrarAvisoTrasLogin(
                    PermisoOperacion.CobrarPlan,
                    "El cobro del socio " + idMiembro + " estaba sin confirmar cuando terminó la sesión y su entrada NO quedó registrada. " +
                    "Comprueba en su ficha si el cobro se hizo antes de registrar la entrada.");
            }

            RefrescarActividad();
        }

        // El cobro quedó confirmado pero la sesión se cerró antes de registrar la entrada: no se afirma que pasó.
        private void MostrarEntradaNoRegistradaTrasCobro(long idMiembro)
        {
            _socioTarjeta = null;
            _origenTarjeta = null;
            PintarCabeceraLectura("Entrada no registrada", "!", "WarnBg", "Warn");
            txtDecision.Text = "Cobro confirmado";
            txtDecision.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
            txtMotivoDecision.Text = "El cobro quedó registrado, pero la sesión del operador se cerró y la entrada NO se registró.";
            txtAccionDecision.Text = "Registra la entrada con su huella o la entrada manual.";
            OcultarAccionesTarjeta();

            // Esta ventana suele cerrarla ya el bloqueo de sesión: el aviso se repite tras volver a iniciar sesión.
            MainWindow.RegistrarAvisoTrasLogin(
                PermisoOperacion.CobrarPlan,
                "El cobro del socio " + idMiembro + " quedó confirmado, pero la sesión terminó antes de registrar su entrada, que NO quedó registrada. " +
                "Registra su entrada con la huella o con la entrada manual.");
        }

        private void RegistrarEntradaTrasCobro(long idMiembro, string origen, long sesion)
        {
            string entrada = "El cobro del socio " + idMiembro + " quedó confirmado, pero su entrada";
            // La solicitud se registra aquí para vincular «Pagó y pasó» a ella (EjecutarAcceso crearía otra sin que la conozcamos).
            long solicitud = _coordinadorSolicitudes.Iniciar();
            _solicitudTrasCobro = solicitud;
            _socioTrasCobro = idMiembro;
            MostrarConsultando("Cobro confirmado. Verificando vigencia…");

            if (origen == OrigenAsistencia.Huella)
            {
                // Mismo flujo que una lectura de huella: evalúa con datos vigentes de SQL y registra si procede.
                EjecutarAccesoConSolicitud(solicitud, () => ObtenerServicioAsistencia().RegistrarPorHuella(idMiembro, null, sesion), idMiembro, OrigenAsistencia.Huella, null, sesion, entrada, PermisoOperacion.CobrarPlan);
            }
            else
            {
                string motivo = MotivoEntradaTrasCobro;
                EjecutarAccesoConSolicitud(solicitud, () => ObtenerServicioAsistencia().RegistrarManual(idMiembro, motivo, sesion), idMiembro, OrigenAsistencia.Manual, null, sesion, entrada, PermisoOperacion.CobrarPlan);
            }
        }

        // ---- Actividad: por cobrar y entradas de hoy ----------------------------------------------------------

        private void RefrescarActividad()
        {
            // Sin ventana cargada o sin sesión de operador no se consulta nada (la consulta renovaría o fallaría en silencio).
            if (!IsLoaded || !SesionOperador.EstaAutenticado)
            {
                return;
            }

            if (_actualizandoActividad)
            {
                _refrescoPendiente = true;
                return;
            }

            _actualizandoActividad = true;
            DateTime hoy = ConsultaActividadAcceso.HoyDelGimnasio();
            // Solo los rechazos del día del gimnasio; los de días anteriores se descartan de la memoria.
            _rechazosSesion.RemoveAll(r => r.Fecha.Date != hoy);
            RechazoSesion[] rechazosSesion = _rechazosSesion.ToArray();

            Task.Run(() => CargarActividad(hoy, rechazosSesion)).ContinueWith(t =>
            {
                if (Dispatcher == null || Dispatcher.HasShutdownStarted)
                {
                    return;
                }

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    _actualizandoActividad = false;
                    bool repetir = _refrescoPendiente;
                    _refrescoPendiente = false;
                    if (!IsLoaded)
                    {
                        return;
                    }

                    if (!t.IsFaulted)
                    {
                        AplicarActividad(t.Result);
                    }

                    if (repetir)
                    {
                        RefrescarActividad();
                    }
                }));
            });
        }

        private static ActividadRecepcion CargarActividad(DateTime hoy, RechazoSesion[] rechazosSesion)
        {
            ActividadRecepcion actividad = new ActividadRecepcion();
            List<EventoAccesoVista> eventos = new List<EventoAccesoVista>();
            Dictionary<long, DataRow> socios = new Dictionary<long, DataRow>();
            List<IntentoAccesoDenegado> denegados = new List<IntentoAccesoDenegado>();
            Miembro_Conexion miembros = null;
            try
            {
                miembros = new Miembro_Conexion();
            }
            catch (Exception)
            {
                // Sin conexión no hay listas: la tarjeta de lectura sigue funcionando.
            }

            // Entradas del día
            try
            {
                ConsultaActividadAcceso consulta = new ConsultaActividadAcceso();
                foreach (EntradaAsistenciaDia entrada in consulta.ObtenerEntradasDelDia(hoy, 40))
                {
                    string detalle = entrada.Origen == OrigenAsistencia.Manual ? "Entrada manual"
                        : entrada.Origen == OrigenAsistencia.Contingencia ? "Carga de la hoja de contingencia"
                        : "Permitido";
                    if (entrada.RequiereRevision)
                    {
                        detalle += " · a revisar";
                    }

                    eventos.Add(new EventoAccesoVista
                    {
                        Fecha = entrada.FechaHora,
                        Hora = entrada.FechaHora.ToString("HH:mm", Mexico),
                        Nombre = entrada.Nombre,
                        Detalle = detalle,
                        Clave = entrada.RequiereRevision ? "warn" : "ok"
                    });
                }

                // Rechazos auditados del día: entrada manual y, con #61, rechazos por huella (resultado DENEGADO)
                denegados = consulta.ObtenerIntentosDenegados(hoy, 50);
            }
            catch (AutorizacionException)
            {
                // La sesión terminó durante el refresco: se aborta (cada consulta siguiente registraría otro PERMISO_DENEGADO
                // sin operador). MainWindow ya muestra el inicio de sesión.
                return actividad;
            }
            catch (Exception)
            {
                // Sin SQL: se muestra lo que sí se pudo leer.
            }

            if (!SesionOperador.EstaAutenticado)
            {
                return actividad;
            }

            // Rechazos por huella de esta sesión que la auditoría aún no refleja (o no persiste, sin #61):
            // el mismo socio y motivo dentro de 60 s es el mismo intento y no se duplica.
            List<RechazoSesion> propios = new List<RechazoSesion>();
            foreach (RechazoSesion r in rechazosSesion.Where(x => x.Fecha.Date == hoy).OrderBy(x => x.Fecha))
            {
                bool yaAuditado = denegados.Any(d => d.IdMiembro == r.IdMiembro && d.Decision == r.Estado
                                                     && Math.Abs((d.Fecha - r.Fecha).TotalSeconds) <= SegundosDuplicado);
                bool repetido = propios.Any(x => x.IdMiembro == r.IdMiembro && x.Estado == r.Estado
                                                 && Math.Abs((x.Fecha - r.Fecha).TotalSeconds) <= SegundosDuplicado);
                if (!yaAuditado && !repetido)
                {
                    propios.Add(r);
                }
            }

            // Datos de los socios rechazados, sin plantillas de huella y en una sola consulta (máximo 12 socios).
            if (miembros != null)
            {
                try
                {
                    List<long> ids = denegados.Where(d => d.IdMiembro.HasValue).OrderByDescending(d => d.Fecha).Select(d => d.IdMiembro.Value)
                        .Concat(propios.Where(r => r.IdMiembro.HasValue).OrderByDescending(r => r.Fecha).Select(r => r.IdMiembro.Value))
                        .Distinct().Take(12).ToList();
                    foreach (DataRow fila in miembros.ObtenerResumenVigenciaPorIds(ids, false).Rows)
                    {
                        socios[Convert.ToInt64(fila["id"], CultureInfo.InvariantCulture)] = fila;
                    }
                }
                catch (AutorizacionException)
                {
                    return actividad;
                }
                catch (Exception)
                {
                    // Sin datos de socios: los rechazos se listan sin nombre y no entran en «Por cobrar».
                }
            }

            foreach (IntentoAccesoDenegado d in denegados)
            {
                DataRow fila;
                string nombre = d.IdMiembro.HasValue && socios.TryGetValue(d.IdMiembro.Value, out fila)
                    ? Convert.ToString(fila["nombre"], CultureInfo.CurrentCulture)
                    : "Socio #" + (d.IdMiembro.HasValue ? d.IdMiembro.Value.ToString(CultureInfo.InvariantCulture) : "?");
                eventos.Add(new EventoAccesoVista
                {
                    Fecha = d.Fecha,
                    Hora = d.Fecha.ToString("HH:mm", Mexico),
                    Nombre = nombre,
                    Detalle = DescribirDecision(d.Decision),
                    Clave = "bad"
                });

                if (d.IdMiembro.HasValue)
                {
                    AgregarIntento(actividad, socios, d.IdMiembro.Value, hoy);
                }
            }

            foreach (RechazoSesion r in propios)
            {
                eventos.Add(new EventoAccesoVista
                {
                    Fecha = r.Fecha,
                    Hora = r.Fecha.ToString("HH:mm", Mexico),
                    Nombre = string.IsNullOrWhiteSpace(r.Nombre) ? "Socio #" + r.IdMiembro : r.Nombre,
                    Detalle = DescribirDecision(r.Estado),
                    Clave = "bad"
                });

                if (r.IdMiembro.HasValue)
                {
                    AgregarIntento(actividad, socios, r.IdMiembro.Value, hoy);
                }
            }

            // Vencen hoy y por vencer (≤ 3 días), con la misma regla de vigencia que el resto de la aplicación
            if (miembros != null && SesionOperador.EstaAutenticado)
            {
                try
                {
                    DataTable tabla = miembros.ObtenerSociosPorVencer(hoy, 0, DiasPorVencer, false);
                    foreach (DataRow fila in tabla.Rows)
                    {
                        DateTime fin = Convert.ToDateTime(fila["fechaFin"]);
                        DateTime? inicio = fila.Table.Columns.Contains("fechaInicio") && fila["fechaInicio"] != DBNull.Value
                            ? (DateTime?)Convert.ToDateTime(fila["fechaInicio"]) : null;
                        bool tienePlan = fila.Table.Columns.Contains("idMembresia") && fila["idMembresia"] != DBNull.Value;
                        EstadoVigencia estado = VigenciaVista.Evaluar(inicio, fin, hoy, tienePlan);
                        if (estado.Clave == "gray" || estado.Clave == "pend")
                        {
                            // Sin plan o con inicio futuro no está «por vencer»: no se le ofrece cobrar una renovación.
                            continue;
                        }

                        string plan = fila["NombreMembresia"] == DBNull.Value ? "Sin plan" : fila["NombreMembresia"].ToString();
                        string nombre = fila["nombre"].ToString();
                        SocioPorCobrar socio = new SocioPorCobrar
                        {
                            Id = Convert.ToInt64(fila["id"], CultureInfo.InvariantCulture),
                            Nombre = nombre,
                            Subtitulo = plan + " · " + (fin.Date == hoy ? "vence hoy" : estado.Texto.ToLowerInvariant()),
                            Clave = fin.Date == hoy ? "warn" : "gray",
                            Urgente = false
                        };

                        if (fin.Date == hoy)
                        {
                            actividad.VencenHoy.Add(socio);
                        }
                        else
                        {
                            actividad.PorVencer.Add(socio);
                        }
                    }
                }
                catch (Exception)
                {
                    // Sin permiso de socios, sin sesión o sin SQL: las listas quedan vacías.
                }
            }

            actividad.Eventos = eventos.OrderByDescending(ev => ev.Fecha).Take(14).ToList();
            return actividad;
        }

        // Un rechazado sigue "por cobrar" mientras no tenga una membresía vigente: se usa la regla compartida de vigencia
        // (VigenciaVista): entran vencidos y sin plan; no entran quienes ya renovaron ni quienes tienen un plan que aún no inicia.
        private static void AgregarIntento(ActividadRecepcion actividad, Dictionary<long, DataRow> socios, long id, DateTime hoy)
        {
            DataRow fila;
            if (!socios.TryGetValue(id, out fila) || actividad.Intentaron.Any(s => s.Id == id))
            {
                return;
            }

            DateTime? inicio = fila.Table.Columns.Contains("fechaInicio") && fila["fechaInicio"] != DBNull.Value
                ? (DateTime?)Convert.ToDateTime(fila["fechaInicio"])
                : null;
            DateTime? fin = fila.Table.Columns.Contains("fechaFin") && fila["fechaFin"] != DBNull.Value
                ? (DateTime?)Convert.ToDateTime(fila["fechaFin"])
                : null;
            bool tienePlan = fila.Table.Columns.Contains("idMembresia") && fila["idMembresia"] != DBNull.Value;
            EstadoVigencia estado = VigenciaVista.Evaluar(inicio, fin, hoy, tienePlan);
            if (estado.Clave != "bad" && estado.Clave != "gray")
            {
                return;
            }

            string nombre = Convert.ToString(fila["nombre"], CultureInfo.CurrentCulture);
            actividad.Intentaron.Add(new SocioPorCobrar
            {
                Id = id,
                Nombre = nombre,
                Subtitulo = estado.Clave == "gray" ? "sin membresía" : estado.Texto.ToLowerInvariant(),
                Clave = "bad",
                Urgente = true
            });
        }

        private static string DescribirDecision(string decision)
        {
            switch (decision)
            {
                case "Vencido": return "Membresía vencida";
                case "SinPlan": return "Sin plan";
                case "PendienteInicio": return "Plan aún no inicia";
                case "NoEncontrado": return "Socio no encontrado";
                default: return "No admitido";
            }
        }

        private void AplicarActividad(ActividadRecepcion actividad)
        {
            icIntentaron.ItemsSource = actividad.Intentaron;
            icVencenHoy.ItemsSource = actividad.VencenHoy;
            icPorVencer.ItemsSource = actividad.PorVencer;
            txtConteoIntentaron.Text = actividad.Intentaron.Count.ToString(CultureInfo.InvariantCulture);
            txtConteoVencenHoy.Text = actividad.VencenHoy.Count.ToString(CultureInfo.InvariantCulture);
            txtConteoPorVencer.Text = actividad.PorVencer.Count.ToString(CultureInfo.InvariantCulture);
            seccionIntentaron.Visibility = actividad.Intentaron.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            seccionVencenHoy.Visibility = actividad.VencenHoy.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            seccionPorVencer.Visibility = actividad.PorVencer.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            txtSinPorCobrar.Visibility = actividad.Intentaron.Count + actividad.VencenHoy.Count + actividad.PorVencer.Count == 0
                ? Visibility.Visible
                : Visibility.Collapsed;

            icEntradasHoy.ItemsSource = actividad.Eventos;
            txtSinEntradas.Visibility = actividad.Eventos.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        // ---- Búsqueda de socio -----------------------------------------------------------------------------------

        private void txtBuscarSocio_TextChanged(object sender, TextChangedEventArgs e)
        {
            string texto = (txtBuscarSocio.Text ?? string.Empty).Trim();
            if (texto.Length < 2)
            {
                popBusqueda.IsOpen = false;
                return;
            }

            if (_catalogoSocios == null)
            {
                CargarCatalogoSocios();
                return;
            }

            FiltrarBusqueda(texto);
        }

        private void txtBuscarSocio_PreviewKeyDown(object sender, System.Windows.Input.KeyEventArgs e)
        {
            if (e.Key == System.Windows.Input.Key.Escape)
            {
                txtBuscarSocio.Clear();
                popBusqueda.IsOpen = false;
                e.Handled = true;
            }
        }

        private void CargarCatalogoSocios()
        {
            if (_cargandoCatalogo)
            {
                return;
            }

            _cargandoCatalogo = true;
            Task.Run(() =>
            {
                DataTable dt = new Miembro_Conexion().ObtenerMiembros();
                List<SocioBusqueda> lista = new List<SocioBusqueda>();
                foreach (DataRow fila in dt.Rows)
                {
                    string nombre = Convert.ToString(fila["nombre"], CultureInfo.CurrentCulture) ?? string.Empty;
                    string telefono = dt.Columns.Contains("telefono") && fila["telefono"] != DBNull.Value
                        ? fila["telefono"].ToString()
                        : string.Empty;
                    lista.Add(new SocioBusqueda
                    {
                        Id = Convert.ToInt64(fila["id"], CultureInfo.InvariantCulture),
                        Nombre = nombre,
                        Detalle = (string.IsNullOrWhiteSpace(telefono) ? "Sin teléfono" : telefono) + " · ID " + fila["id"],
                        Texto = (nombre + " " + telefono).ToLowerInvariant()
                    });
                }

                return lista;
            }).ContinueWith(t =>
            {
                if (Dispatcher == null || Dispatcher.HasShutdownStarted)
                {
                    return;
                }

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    _cargandoCatalogo = false;
                    if (!IsLoaded)
                    {
                        return;
                    }

                    if (t.IsFaulted)
                    {
                        // Un fallo del catálogo no es una lectura de acceso: se avisa solo en la búsqueda. No usa el error de
                        // entrada de la tarjeta ni toca el coordinador de solicitudes, así que nunca invalida una huella en curso
                        // ni cambia la tarjeta de última lectura.
                        Exception error = t.Exception != null ? t.Exception.GetBaseException() : null;
                        MostrarErrorBusqueda(error is AutorizacionException
                            ? error.Message
                            : "No se pudo consultar la lista de socios. " + (error != null ? error.Message : string.Empty));
                        return;
                    }

                    _catalogoSocios = t.Result;
                    string texto = (txtBuscarSocio.Text ?? string.Empty).Trim();
                    if (texto.Length >= 2)
                    {
                        FiltrarBusqueda(texto);
                    }
                }));
            });
        }

        private void MostrarErrorBusqueda(string mensaje)
        {
            if ((txtBuscarSocio.Text ?? string.Empty).Trim().Length < 2)
            {
                return;
            }

            lbBusqueda.SelectionChanged -= lbBusqueda_SelectionChanged;
            lbBusqueda.ItemsSource = null;
            lbBusqueda.SelectionChanged += lbBusqueda_SelectionChanged;
            txtErrorBusqueda.Text = mensaje + " Sigue escribiendo para reintentar.";
            txtErrorBusqueda.Visibility = Visibility.Visible;
            popBusqueda.IsOpen = true;
        }

        private void FiltrarBusqueda(string texto)
        {
            txtErrorBusqueda.Visibility = Visibility.Collapsed;
            string minusculas = texto.ToLowerInvariant();
            List<SocioBusqueda> resultados = _catalogoSocios.Where(s => s.Texto.Contains(minusculas)).Take(8).ToList();
            lbBusqueda.SelectionChanged -= lbBusqueda_SelectionChanged;
            lbBusqueda.ItemsSource = resultados;
            lbBusqueda.SelectedIndex = -1;
            lbBusqueda.SelectionChanged += lbBusqueda_SelectionChanged;
            popBusqueda.IsOpen = resultados.Count > 0;
        }

        private void lbBusqueda_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            SocioBusqueda elegido = lbBusqueda.SelectedItem as SocioBusqueda;
            if (elegido == null)
            {
                return;
            }

            popBusqueda.IsOpen = false;
            txtBuscarSocio.Clear();
            MostrarSocioConsultado(elegido.Id);
        }

        // Consulta de un socio elegido en la búsqueda: no registra entrada ni audita; solo ofrece cobrar.
        private void MostrarSocioConsultado(long idMiembro)
        {
            // La búsqueda se registra ANTES de lanzar la consulta: una huella posterior la invalida y su resultado se descarta.
            long solicitud = _coordinadorSolicitudes.Iniciar();
            // Consulta ligera (sin plantilla de huella): solo nombre y vigencia.
            Task.Run(() => new Miembro_Conexion().ObtenerResumenVigenciaPorIds(new[] { idMiembro })).ContinueWith(t =>
            {
                if (Dispatcher == null || Dispatcher.HasShutdownStarted)
                {
                    return;
                }

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    if (!IsLoaded || !_coordinadorSolicitudes.EsVigente(solicitud))
                    {
                        // Una huella posterior (o cerrar la ventana) invalida la consulta: su resultado se descarta.
                        return;
                    }

                    if (t.IsFaulted)
                    {
                        Exception error = t.Exception != null ? t.Exception.GetBaseException() : null;
                        MostrarConsultaFallida(error is AutorizacionException
                            ? error.Message
                            : "No se pudo consultar al socio: la base de datos no respondió." + (error != null ? " " + error.Message : string.Empty));
                        return;
                    }

                    if (t.Result == null || t.Result.Rows.Count == 0)
                    {
                        MostrarConsultaFallida("No se encontró al socio seleccionado (puede haber sido dado de baja).");
                        return;
                    }

                    DataRow fila = t.Result.Rows[0];
                    string nombre = Convert.ToString(fila["nombre"], CultureInfo.CurrentCulture);
                    DateTime? inicio = t.Result.Columns.Contains("fechaInicio") && fila["fechaInicio"] != DBNull.Value
                        ? (DateTime?)Convert.ToDateTime(fila["fechaInicio"]) : null;
                    DateTime? fin = t.Result.Columns.Contains("fechaFin") && fila["fechaFin"] != DBNull.Value
                        ? (DateTime?)Convert.ToDateTime(fila["fechaFin"]) : null;
                    bool tienePlan = t.Result.Columns.Contains("idMembresia") && fila["idMembresia"] != DBNull.Value;
                    EstadoVigencia estado = VigenciaVista.Evaluar(inicio, fin, ConsultaActividadAcceso.HoyDelGimnasio(), tienePlan);

                    txtNombre.Text = nombre;
                    txtMembresia.Text = "—";
                    txtFechaFin.Text = fin.HasValue ? fin.Value.ToString("dd/MM/yyyy", Mexico) : "—";
                    txtDecision.Text = estado.Etiqueta;
                    txtDecision.SetResourceReference(TextBlock.ForegroundProperty,
                        estado.Clave == "ok" ? "Ok" : estado.Clave == "warn" ? "Warn" : estado.Clave == "bad" ? "Bad" : "Ink2");
                    txtMotivoDecision.Text = estado.Texto;
                    txtAccionDecision.Text = "Consulta: no se registró entrada. Para dejarlo pasar usa su huella o la entrada manual.";
                    txtAsistencia.Text = string.Empty;
                    PintarCabeceraLectura("Socio consultado", "i", "Soft", "Ink2");
                    OcultarAccionesTarjeta();
                    _socioTarjeta = idMiembro;
                    _origenTarjeta = null;
                    btnCobrarRenovacion.Content = "Cobrar membresía";
                    btnCobrarRenovacion.Visibility = Visibility.Visible;
                }));
            });
        }

        // La consulta no pudo completarse: la tarjeta lo dice explícitamente en vez de dejar al socio anterior a la vista.
        private void MostrarConsultaFallida(string mensaje)
        {
            _socioTarjeta = null;
            _origenTarjeta = null;
            PintarCabeceraLectura("Consulta no disponible", "!", "WarnBg", "Warn");
            txtNombre.Text = "Socio no consultado";
            txtMembresia.Text = "—";
            txtFechaFin.Text = "—";
            txtDecision.Text = "Sin datos";
            txtDecision.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
            txtMotivoDecision.Text = mensaje;
            txtAccionDecision.Text = "Vuelve a buscar al socio o usa su huella.";
            txtAsistencia.Text = string.Empty;
            OcultarAccionesTarjeta();
        }

        private static void MostrarDatosNoDisponibles(string contexto, Exception ex)
        {
            MessageBox.Show(
                "No se pudo completar \"" + contexto + "\" porque la base de datos no está disponible.\n\n" +
                "Detalle: " + ex.Message,
                "Datos no disponibles",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }

        // ---- Accesos directos ------------------------------------------------------------------------

        private void PaseDia_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.VerVisitas, "Ver y cobrar visitas");
                Window ventana = new Window
                {
                    Title = "Pase de día",
                    Owner = this,
                    Width = 1100,
                    Height = 760,
                    WindowStartupLocation = WindowStartupLocation.CenterOwner,
                    Content = new VisitasView()
                };
                ventana.SetResourceReference(Window.BackgroundProperty, "WindowBg");
                ventana.SetResourceReference(Window.ForegroundProperty, "Ink");
                ventana.ShowDialog();
                RefrescarActividad();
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
                // SQL caído al revalidar el permiso (o al abrir la vista): se avisa en vez de cerrar la aplicación.
                MostrarDatosNoDisponibles("Pase de día", ex);
            }
        }

        private void NuevoSocio_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.AltaSocio, "Registrar nuevo socio");
                try
                {
                    using (FormAgregar formAgregar = new FormAgregar())
                    {
                        RegistroFormulariosAbiertos.Registrar(formAgregar);
                        formAgregar.ShowDialog();
                    }
                }
                finally
                {
                    // El alta reserva el lector compartido y al cerrar lo deja detenido: tanto si se guardó, se canceló o falló, la
                    // recepción vuelve a verificar huellas.
                    ReanudarVerificacionRecepcion();
                }

                _catalogoSocios = null;
                if (SesionOperador.EstaAutenticado)
                {
                    RefrescarActividad();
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
                MostrarDatosNoDisponibles("Nuevo socio", ex);
            }
        }

        private void ReanudarVerificacionRecepcion()
        {
            try
            {
                if (verificador != null)
                {
                    FingerprintManager.Instance.IniciarVerificacion();
                }
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("No se pudo reanudar la verificación de huellas: " + ex.Message);
            }

            _vigilante.Reiniciar();
            ActualizarReloj();
        }

        private void BloquearPantalla_Click(object sender, RoutedEventArgs e)
        {
            MainWindow principal = Application.Current != null ? Application.Current.MainWindow as MainWindow : null;
            if (principal != null)
            {
                principal.BloquearPantallaAcceso(this);
            }
        }

        // Salir de la pantalla bloqueada: MainWindow cierra la sesión y pide el inicio de sesión del operador (LoginWindow en modo desbloqueo).
        private void SalirModoAcceso_Click(object sender, RoutedEventArgs e)
        {
            MainWindow principal = Application.Current != null ? Application.Current.MainWindow as MainWindow : null;
            if (principal != null)
            {
                principal.SalirPantallaBloqueada();
            }
        }
    }
}
