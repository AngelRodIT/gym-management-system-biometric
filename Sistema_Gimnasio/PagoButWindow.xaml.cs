using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Data;
using System.Globalization;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Gym_System.Core;
using Gym_System.Data;

namespace Sistema_Gimnasio
{
    public partial class PagoButWindow : Window
    {
        private readonly long _idMiembro;
        private readonly ControlReintentoCobro _controlReintento;
        private readonly CoordinadorEstadoCobro _coordinador = new CoordinadorEstadoCobro();
        private readonly Func<Miembro_Conexion> _crearMiembroConexion;
        private readonly Func<Membresias_conexion> _crearMembresiasConexion;
        private readonly Func<string, string, MessageBoxButton, MessageBoxImage, MessageBoxResult> _mostrarMensaje;
        // Cobros que el operador ya reconoció como distintos, en esta ventana o al confirmar la pendiente que se reintenta: solo se
        // avisa de los demás, también dentro de la transacción del cobro (#107).
        private readonly HashSet<long> _cobrosReconocidos = new HashSet<long>();
        private bool _cobroEnCurso;
        private bool _modoTactil;
        // Solo administración elige la fecha; los demás cobran con la del día que da el servidor (#78).
        private readonly bool _puedeCambiarFecha;

        // Presentación táctil (PagoButWindow.Tactil.cs). Son métodos parciales: si ese archivo no se compila
        // (p. ej. una prueba que compila este archivo suelto) las llamadas desaparecen y la vista clásica no cambia.
        partial void ConfigurarModoTactil();
        partial void ActualizarVistaTactil();

        internal CoordinadorEstadoCobro Coordinador => _coordinador;
        internal bool CobroEnCurso => _cobroEnCurso;

        public PagoButWindow(long idMiembro)
            : this(idMiembro, false)
        {
        }

        /// <summary>
        /// <paramref name="modoTactil"/>: misma ventana y misma secuencia de cobro, con presentación táctil a pantalla completa
        /// (ver PagoButWindow.Tactil.cs).
        /// </summary>
        public PagoButWindow(long idMiembro, bool modoTactil)
            : this(
                idMiembro,
                new ControlReintentoCobro(),
                () => new Miembro_Conexion(),
                () => new Membresias_conexion(),
                (mensaje, titulo, botones, icono) => MessageBox.Show(mensaje, titulo, botones, icono),
                modoTactil)
        {
        }

        internal PagoButWindow(
            long idMiembro,
            ControlReintentoCobro controlReintento,
            Func<Miembro_Conexion> crearMiembroConexion,
            Func<Membresias_conexion> crearMembresiasConexion,
            Func<string, string, MessageBoxButton, MessageBoxImage, MessageBoxResult> mostrarMensaje,
            bool modoTactil = false)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Abrir cobro de plan");
            _controlReintento = controlReintento ?? throw new ArgumentNullException(nameof(controlReintento));
            _crearMiembroConexion = crearMiembroConexion ?? throw new ArgumentNullException(nameof(crearMiembroConexion));
            _crearMembresiasConexion = crearMembresiasConexion ?? throw new ArgumentNullException(nameof(crearMembresiasConexion));
            if (mostrarMensaje == null) throw new ArgumentNullException(nameof(mostrarMensaje));
            // Un cobro puede terminar después del bloqueo: con la ventana cerrada o sin sesión no se muestra nada a quien esté delante. Lo que
            // no se sepa sigue pendiente y aparece al volver a abrir el cobro del socio (#122).
            bool cerrada = false;
            Closed += (s, e) => cerrada = true;
            _mostrarMensaje = (mensaje, titulo, botones, icono) => cerrada || !SesionOperador.EstaAutenticado
                ? MessageBoxResult.None
                : mostrarMensaje(mensaje, titulo, botones, icono);

            InitializeComponent();
            _puedeCambiarFecha = Autorizacion.TienePermisoActual(PermisoOperacion.CobrarFechaDistinta);
            if (!_puedeCambiarFecha)
            {
                // Un control desactivado no recibe el foco: el motivo va en su nombre y en la ayuda emergente.
                AutomationProperties.SetName(datePickerPago, "Fecha de pago. " + FechaCobro.AvisoSoloAdministrador);
                datePickerPago.ToolTip = FechaCobro.AvisoSoloAdministrador;
                ToolTipService.SetShowOnDisabled(datePickerPago, true);
            }

            _idMiembro = idMiembro;
            _modoTactil = modoTactil;

            CargarDatosSocio();
            CargarComboMembresias();
            CargarComboMediosPago();
            cmbPeriodos.ItemsSource = PeriodosCobro.Opciones;
            cmbPeriodos.SelectedItem = PeriodosCobro.PorDefecto;
            datePickerPago.SelectedDate = DateTime.Today;
            MostrarFechaDelDia();
            RestaurarOperacionPendiente();
            if (_modoTactil)
            {
                ConfigurarModoTactil();
            }

            ActualizarInterfazEstado();
            Loaded += Window_Loaded;
        }

        private async void Window_Loaded(object sender, RoutedEventArgs e)
        {
            try
            {
                await ComprobarCobroPrevioAlAbrirAsync();
            }
            catch (Exception)
            {
                // Sin respuesta aquí no se bloquea la captura: la comprobación se repite al confirmar y, si vuelve a fallar, no se cobra.
            }
        }

        /// <summary>
        /// Conexión ligada a la sesión de quien inició la acción. Entre un paso en segundo plano y el siguiente puede cerrarse esa sesión
        /// y entrar otro operador: los pasos que falten se rechazan en vez de hacerse a su nombre (#120).
        /// </summary>
        private Miembro_Conexion CrearConexion(long sesion)
        {
            Miembro_Conexion conexion = _crearMiembroConexion();
            conexion.SesionEsperada = sesion;
            return conexion;
        }

        /// <summary>
        /// Al abrir el cobro, por cualquier vía, avisa si el socio ya tiene un cobro recién registrado o un intento sin terminar
        /// (p. ej. SQL confirmó el cobro y la aplicación se cerró antes de saberlo, #107). Con una pendiente de este mismo programa
        /// no hace falta: la ventana ya obliga a resolverla.
        /// </summary>
        internal async Task ComprobarCobroPrevioAlAbrirAsync()
        {
            if (_coordinador.EstadoActual != EstadoInterfazCobro.Seleccion)
            {
                return;
            }

            AvisoCobroPrevio aviso = await ConsultarCobroPrevioAsync(CrearConexion(SesionOperador.Generacion), null);

            // Si mientras tanto el operador ya está confirmando, esa confirmación hace su propia comprobación.
            if (aviso == null || _cobroEnCurso || _coordinador.AvisoCobroPrevio != null || !_coordinador.PuedeIniciarNuevoCobro)
            {
                return;
            }

            _coordinador.MostrarCobroPrevio(aviso);
            ActualizarInterfazEstado();
        }

        private async Task<AvisoCobroPrevio> ConsultarCobroPrevioAsync(Miembro_Conexion conexion, string referenciaPropia)
        {
            AvisoCobroPrevio aviso = await Task.Run(() => conexion.ConsultarCobrosPrevios(_idMiembro, referenciaPropia));
            return aviso.Sin(_cobrosReconocidos, _controlReintento.FueDescartada);
        }

        private void btnCobroPrevioCerrar_Click(object sender, RoutedEventArgs e)
        {
            Close();
        }

        private async void btnCobroPrevioContinuar_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                await EjecutarContinuarTrasAvisoAsync();
            }
            catch (Exception ex)
            {
                ManejarErrorInesperadoAsync("continuar con el cobro", ex);
            }
        }

        /// <summary>
        /// El operador afirma que es otro cobro. Los intentos sin terminar se anulan antes en el servidor: así ningún puesto puede
        /// completarlos después. Si entretanto alguno se cobró, no se anula y se vuelve a avisar con ese cobro. Si alguno se acaba de
        /// emitir, otro puesto puede tener ya el dinero en la mano: no se anula ni se reconoce nada, solo se vuelve a comprobar.
        /// </summary>
        private async Task EjecutarContinuarTrasAvisoAsync()
        {
            AvisoCobroPrevio aviso = _coordinador.AvisoCobroPrevio;
            if (aviso == null || _cobroEnCurso)
            {
                return;
            }

            long sesion = SesionOperador.Generacion;
            bool soloComprobar = aviso.SoloComprobar;
            List<string> anulados = new List<string>();
            List<string> yaCobrados = new List<string>();
            _cobroEnCurso = true;
            ActualizarInterfazEstado();
            try
            {
                ClaveOperacionCobro clavePendiente;
                string referenciaPendiente;
                bool tienePendiente = _controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente);

                if (!soloComprobar)
                {
                    foreach (PagoRegistrado cobro in aviso.Cobros)
                    {
                        _cobrosReconocidos.Add(cobro.Id);
                    }

                    if (tienePendiente)
                    {
                        _controlReintento.GuardarCobrosReconocidos(referenciaPendiente, _cobrosReconocidos);
                    }
                }

                AvisoCobroPrevio restante = null;
                if (soloComprobar || aviso.Referencias.Count > 0)
                {
                    Miembro_Conexion conexion = CrearConexion(sesion);
                    foreach (ReferenciaSinResolver intento in aviso.Referencias)
                    {
                        if (soloComprobar)
                        {
                            break;
                        }

                        try
                        {
                            ResultadoAnulacionReferencia resultado = await Task.Run(() => conexion.AnularReferenciaPendiente(
                                _idMiembro,
                                intento.ReferenciaOperacion,
                                "Intento de cobro sin terminar anulado en recepción antes de un cobro nuevo",
                                true));
                            (resultado.LiberaReferencia ? anulados : yaCobrados).Add(intento.ReferenciaOperacion);
                        }
                        catch (ConflictoReferenciaOperacionException)
                        {
                            // El servidor ya no la atribuye a este socio: no hay nada que anular. Decide la comprobación siguiente.
                        }
                    }

                    restante = await ConsultarCobroPrevioAsync(conexion, referenciaPendiente);
                }

                if (restante != null)
                {
                    _coordinador.MostrarCobroPrevio(restante);
                }
                else
                {
                    _coordinador.AceptarCobroPrevio();
                }
            }
            catch (Exception ex)
            {
                // Lo ya anulado en el servidor no puede seguir en el aviso como pendiente (#120).
                bool porSesion = ex is AutorizacionException;
                string detalle = "No se terminó de revisar el cobro anterior: " + (porSesion ? MotivoRechazoSesion(ex, sesion) : ex.Message);
                if (!soloComprobar)
                {
                    List<ReferenciaSinResolver> restantes = new List<ReferenciaSinResolver>();
                    foreach (ReferenciaSinResolver intento in aviso.Referencias)
                    {
                        if (!anulados.Contains(intento.ReferenciaOperacion) && !yaCobrados.Contains(intento.ReferenciaOperacion))
                        {
                            restantes.Add(intento);
                        }
                    }

                    // Un rechazo por sesión se produce siempre antes de confirmar la anulación; con otro error (p. ej. la red) no se sabe.
                    detalle += ListaReferencias("Anulado, sin ningún cargo:", anulados)
                        + ListaReferencias("Ya se había cobrado, no se anuló:", yaCobrados)
                        + ListaReferencias(porSesion ? "Sin anular:" : "Sin confirmar si se anuló:", restantes.ConvertAll(r => r.ReferenciaOperacion));
                    _coordinador.MostrarCobroPrevio(new AvisoCobroPrevio(aviso.Cobros, restantes, detalle));
                }

                _mostrarMensaje(
                    detalle + "\n\nNo se hizo ningún cargo nuevo. Pulsa «Volver a comprobar» antes de cobrar.",
                    "Revisión sin terminar",
                    MessageBoxButton.OK,
                    porSesion ? MessageBoxImage.Warning : MessageBoxImage.Error);
            }
            finally
            {
                _cobroEnCurso = false;
                ActualizarInterfazEstado();
            }
        }

        private static string ListaReferencias(string titulo, List<string> referencias)
        {
            return referencias.Count == 0 ? string.Empty : "\n" + titulo + " " + string.Join(", ", referencias);
        }

        // «Inicia sesión nuevamente» no ayuda a quien ya volvió a entrar.
        private static string MotivoRechazoSesion(Exception ex, long sesion)
        {
            return SesionOperador.EstaAutenticado && SesionOperador.Generacion != sesion
                ? "la sesión cambió antes de terminar."
                : ex.Message;
        }

        /// <summary>
        /// Un paso se rechazó por la sesión: la referencia sigue pendiente y se resuelve desde esta misma ventana, también si quien
        /// volvió a entrar es el mismo operador. Una sesión nueva siempre exige volver a confirmar (#120).
        /// </summary>
        private void MostrarPendientePorSesion(
            string queNoSeHizo,
            string referencia,
            AutorizacionException ex,
            long sesion,
            InstantaneaPlanMostrado planMostrado = null,
            string medioPago = null)
        {
            string detalle = queNoSeHizo + " Motivo: " + MotivoRechazoSesion(ex, sesion)
                + "\n\nNo vuelvas a cobrar todavía. Pulsa «Verificar estado del cobro»: si ya estaba registrado verás su comprobante; si no, podrás reintentarlo con la misma referencia o anularlo.";
            _coordinador.RegistrarResultadoIncierto(referencia, detalle, verificadoNoExiste: false, planMostrado: planMostrado, medioPago: medioPago);
            ActualizarInterfazEstado();
            _mostrarMensaje(detalle, "Cobro pendiente de verificar", MessageBoxButton.OK, MessageBoxImage.Warning);
        }

        // Mismo texto en la vista clásica y en la táctil.
        private static string TextoCobroPrevio(AvisoCobroPrevio aviso)
        {
            List<string> partes = new List<string>();
            if (aviso.RevisionIncompleta != null)
            {
                partes.Add(aviso.RevisionIncompleta);
            }

            foreach (PagoRegistrado cobro in aviso.Cobros)
            {
                partes.Add(string.Format(
                    CultureInfo.CurrentCulture,
                    "Cobro registrado el {0}\nFolio: {1}\nPlan: {2}\nPeriodos: {3}\nImporte: {4}\nMedio de pago: {5} · Operador: {6}",
                    TextoMomento(cobro.RegistradoUtc.Value),
                    cobro.FolioComprobante ?? "sin folio",
                    ComprobanteInterno.ConstruirConcepto(cobro.NombrePlanHistorico, cobro.DuracionPlanHistorico, cobro.UnidadDuracionHistorico),
                    cobro.Periodos,
                    TextoImporte(cobro.Monto, cobro.Periodos, cobro.PrecioPlanHistorico),
                    cobro.MedioPago ?? ComprobanteInterno.MedioPagoNoEspecificado,
                    cobro.OperadorUsuario ?? ComprobanteInterno.OperadorNoRegistrado));
            }

            foreach (ReferenciaSinResolver intento in aviso.Referencias)
            {
                partes.Add(string.Format(
                    CultureInfo.CurrentCulture,
                    "Intento sin terminar del {0}, {3}\nOperador: {1}\nReferencia: {2}",
                    TextoMomento(intento.EmitidaUtc),
                    intento.OperadorUsuario,
                    intento.ReferenciaOperacion,
                    // Con la revisión a medias el dato es de antes: otro puesto pudo cobrarlo entretanto.
                    aviso.RevisionIncompleta != null ? "sin comprobar si ya se cobró" : "sin ningún cargo registrado"));
            }

            if (aviso.Cobros.Count > 0)
            {
                partes.Add("Si es el mismo cobro, no cobres de nuevo: su comprobante está en Miembros, menú «…» > Historial y comprobantes.");
            }

            if (aviso.RevisionIncompleta != null)
            {
                partes.Add("Pulsa «Volver a comprobar» para ver cómo está ahora antes de cobrar.");
            }
            else if (aviso.HayCobroEnCurso)
            {
                DateTime ultima = DateTime.MinValue;
                foreach (ReferenciaSinResolver intento in aviso.Referencias)
                {
                    ultima = intento.EmitidaUtc > ultima ? intento.EmitidaUtc : ultima;
                }

                partes.Add("Otro puesto puede estar cobrando a este socio ahora mismo. Espera a que termine o pregunta antes de seguir. Si nadie lo está cobrando, podrás anular el intento a partir del "
                    + TextoMomento(ultima.AddMinutes(AvisoCobroPrevio.MinutosEsperaReferencia + 1)) + ".");
            }
            else if (aviso.Referencias.Count > 0)
            {
                partes.Add("El intento sin terminar no se puede retomar: al continuar se anula y se cobra desde cero. Si otro puesto está cobrando ahora a este socio, espera a que termine.");
            }

            return string.Join("\n\n", partes);
        }

        private static string TextoMomento(DateTime utc)
        {
            return DateTime.SpecifyKind(utc, DateTimeKind.Utc).ToLocalTime().ToString("dd/MM/yyyy 'a las' HH:mm", CultureInfo.CurrentCulture);
        }

        private static string TituloCobroPrevio(AvisoCobroPrevio aviso)
        {
            return aviso.RevisionIncompleta != null
                ? "No se terminó de revisar el cobro anterior"
                : aviso.HayCobroEnCurso
                ? "Otro puesto puede estar cobrando a este socio"
                : aviso.Cobros.Count > 0
                ? "Este socio ya tiene un cobro reciente"
                : "Quedó un cobro sin terminar de este socio";
        }

        private static string TextoContinuarCobroPrevio(AvisoCobroPrevio aviso)
        {
            return aviso.SoloComprobar
                ? "Volver a comprobar"
                : aviso.Cobros.Count == 0
                ? "Anular el intento y continuar"
                : aviso.Referencias.Count == 0 ? "Es otro cobro, continuar" : "Es otro cobro, anular el intento y continuar";
        }

        private void CargarDatosSocio()
        {
            try
            {
                Miembro_Conexion conexion = _crearMiembroConexion();
                DataTable dt = conexion.ObtenerUsuarioPorId(_idMiembro);
                if (dt != null && dt.Rows.Count > 0)
                {
                    DataRow row = dt.Rows[0];
                    string nombre = row["nombre"] != DBNull.Value ? row["nombre"].ToString() : ("Socio #" + _idMiembro);
                    DateTime? finActual = row.Table.Columns.Contains("fechaFin") && row["fechaFin"] != DBNull.Value
                        ? (DateTime?)Convert.ToDateTime(row["fechaFin"])
                        : null;

                    txtSocioEncabezado.Text = string.Format(CultureInfo.CurrentCulture, "Socio: {0} (ID #{1})", nombre, _idMiembro);
                    txtVigenciaActual.Text = finActual.HasValue
                        ? string.Format(CultureInfo.CurrentCulture, "Vigencia actual hasta: {0:dd/MM/yyyy}", finActual.Value)
                        : "Vigencia actual: Sin membresía activa";
                }
                else
                {
                    txtSocioEncabezado.Text = "Socio #" + _idMiembro;
                    txtVigenciaActual.Text = "Vigencia actual: No encontrada";
                }
            }
            catch
            {
                txtSocioEncabezado.Text = "Socio #" + _idMiembro;
                txtVigenciaActual.Text = "Vigencia actual: No disponible";
            }
        }

        // Solo informativo: la fecha se vuelve a pedir al preparar el resumen y se comprueba al registrar el cobro.
        private void MostrarFechaDelDia()
        {
            if (_puedeCambiarFecha || !SesionOperador.EstaAutenticado) return;

            try
            {
                datePickerPago.SelectedDate = _crearMiembroConexion().ObtenerFechaDelDia();
            }
            catch (Exception)
            {
                // Sin respuesta del servidor queda la de este equipo; tampoco se podrá preparar el resumen.
            }
        }

        private void CargarComboMediosPago()
        {
            cmbMedioPago.ItemsSource = MedioPagoCatalogo.ObtenerOpciones();
            cmbMedioPago.SelectedIndex = -1;
        }

        /// <summary>
        /// Si existe un intento de cobro pendiente para este socio (respuesta incierta y ventana cerrada,
        /// por ejemplo, por bloqueo de inactividad), restaura su plan, fecha y medio de pago y coloca la
        /// interfaz en estado de resultado incierto para verificar primero en el servidor.
        /// </summary>
        private void RestaurarOperacionPendiente()
        {
            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (!_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                return;
            }

            _cobrosReconocidos.UnionWith(_controlReintento.ObtenerCobrosReconocidos(referenciaPendiente));
            datePickerPago.SelectedDate = clavePendiente.FechaPago;
            List<Membresias_agregar> membresias = cmbMembresias.ItemsSource as List<Membresias_agregar>;
            if (membresias != null)
            {
                Membresias_agregar planPendiente = membresias.Find(m => m.id == clavePendiente.IdMembresia);
                if (planPendiente != null)
                {
                    cmbMembresias.SelectedItem = planPendiente;
                }
            }

            string medioGuardado;
            if (_controlReintento.TryObtenerMedioPagoPendiente(clavePendiente, out medioGuardado))
            {
                SeleccionarMedioPagoEnCombo(medioGuardado);
            }

            InstantaneaPlanMostrado planMostradoPendiente;
            _controlReintento.TryObtenerPlanMostradoPendiente(clavePendiente, out planMostradoPendiente);
            cmbPeriodos.SelectedItem = planMostradoPendiente != null ? planMostradoPendiente.Periodos : PeriodosCobro.PorDefecto;

            string descripcionPlan = planMostradoPendiente != null
                ? string.Format(
                    CultureInfo.CurrentCulture,
                    "{0} ({1} {2}){3}, monto {4:C}",
                    planMostradoPendiente.NombrePlan,
                    planMostradoPendiente.DuracionPlan,
                    planMostradoPendiente.UnidadDuracion,
                    planMostradoPendiente.Periodos > 1 ? " × " + planMostradoPendiente.Periodos + " periodos" : string.Empty,
                    planMostradoPendiente.Total)
                : string.Format(
                    CultureInfo.CurrentCulture,
                    "Plan #{0}, monto {1:C}",
                    clavePendiente.IdMembresia,
                    clavePendiente.Monto);

            _coordinador.RegistrarResultadoIncierto(
                referenciaPendiente,
                string.Format(
                    CultureInfo.CurrentCulture,
                    "Existe un cobro pendiente sin resolver para este socio ({0}, fecha {1:dd/MM/yyyy}{2}). No se puede iniciar un nuevo cobro; verifica su estado en el servidor antes de reintentar con la misma referencia.",
                    descripcionPlan,
                    clavePendiente.FechaPago,
                    !string.IsNullOrWhiteSpace(medioGuardado) ? ", medio " + medioGuardado : string.Empty),
                verificadoNoExiste: false,
                planMostrado: planMostradoPendiente,
                medioPago: medioGuardado);
        }

        private void SeleccionarMedioPagoEnCombo(string medioPago)
        {
            if (string.IsNullOrWhiteSpace(medioPago))
            {
                return;
            }

            IReadOnlyList<string> opciones = cmbMedioPago.ItemsSource as IReadOnlyList<string>;
            if (opciones == null)
            {
                return;
            }

            for (int i = 0; i < opciones.Count; i++)
            {
                if (string.Equals(opciones[i], medioPago, StringComparison.OrdinalIgnoreCase))
                {
                    cmbMedioPago.SelectedIndex = i;
                    return;
                }
            }
        }

        private void CargarComboMembresias()
        {
            // Tras un mensaje que cerró el bloqueo ya no hay sesión (#125).
            if (!SesionOperador.EstaAutenticado) return;

            try
            {
                Membresias_conexion conexion = _crearMembresiasConexion();
                List<Membresias_agregar> membresias = conexion.ObtenerMembresiasActivas();
                cmbMembresias.ItemsSource = membresias;
                cmbMembresias.DisplayMemberPath = "Nombre";
                cmbMembresias.SelectedValuePath = "id";
            }
            catch (AutorizacionException ex)
            {
                _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                _mostrarMensaje("Error al cargar membresías: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void cmbMembresias_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            if (cmbMembresias.SelectedItem is Membresias_agregar seleccionada)
            {
                txtPrecio.Text = seleccionada.Precio.ToString("C", CultureInfo.CurrentCulture);
            }
            else
            {
                txtPrecio.Text = string.Empty;
            }

            ActualizarTotal();
        }

        private void cmbPeriodos_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            ActualizarTotal();
        }

        private int PeriodosSeleccionados
        {
            get { return cmbPeriodos.SelectedItem is int periodos ? periodos : PeriodosCobro.PorDefecto; }
        }

        // Solo informativo: el importe que se cobra lo calcula el servidor en el resumen con el precio vigente del plan.
        private void ActualizarTotal()
        {
            Membresias_agregar plan = cmbMembresias.SelectedItem as Membresias_agregar;
            txtTotal.Text = plan != null
                ? (plan.Precio * PeriodosSeleccionados).ToString("C", CultureInfo.CurrentCulture)
                : string.Empty;
        }

        // «$500.00» con un periodo; «$1,500.00 (3 periodos × $500.00)» con varios.
        private static string TextoImporte(decimal total, int periodos, decimal? precioPorPeriodo)
        {
            string desglose = PeriodosCobro.Desglose(periodos, precioPorPeriodo);
            string importe = total.ToString("C", CultureInfo.CurrentCulture);
            return desglose.Length > 0 ? importe + " (" + desglose + ")" : importe;
        }

        private static bool TienePrecioInvalido(Membresias_agregar plan)
        {
            return plan.Precio < CobroReferencia.MontoMinimo;
        }

        private void datePickerPago_SelectedDateChanged(object sender, SelectionChangedEventArgs e)
        {
            // Reservado para mantener sincronía si el operador cambia la fecha en estado Selección.
        }

        private void btnRevisarResumen_Click(object sender, RoutedEventArgs e)
        {
            if (_cobroEnCurso || _coordinador.AvisoCobroPrevio != null)
            {
                return;
            }

            // Mientras exista una referencia pendiente sin resolver para este socio, no permitir
            // preparar ni generar un cobro nuevo.
            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                RestaurarOperacionPendiente();
                ActualizarInterfazEstado();
                return;
            }

            Membresias_agregar seleccionada = cmbMembresias.SelectedItem as Membresias_agregar;
            if (seleccionada == null)
            {
                _mostrarMensaje("Selecciona una membresía.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            // Plan anterior a la migración 012 con precio negativo: no se cobra hasta corregirlo (#78).
            if (TienePrecioInvalido(seleccionada))
            {
                _mostrarMensaje(
                    "El plan «" + seleccionada.Nombre + "» tiene un precio negativo y no se puede cobrar. Un administrador debe corregirlo en Membresías.",
                    "Precio inválido",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            string medioSeleccionado = cmbMedioPago.SelectedItem as string;
            if (string.IsNullOrWhiteSpace(medioSeleccionado))
            {
                _mostrarMensaje(
                    "Selecciona el medio de pago (" + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ").",
                    "Medio de pago obligatorio",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            DateTime fechaPago = datePickerPago.SelectedDate ?? DateTime.Today;

            try
            {
                Miembro_Conexion conexion = _crearMiembroConexion();
                if (!_puedeCambiarFecha)
                {
                    // La ventana puede llevar abierta desde ayer.
                    fechaPago = conexion.ObtenerFechaDelDia();
                    datePickerPago.SelectedDate = fechaPago;
                }

                ResumenCobro resumen = conexion.PrepararResumenCobro(_idMiembro, seleccionada.id, fechaPago, PeriodosSeleccionados);
                _coordinador.MostrarResumen(resumen, medioSeleccionado);
                ActualizarInterfazEstado();
            }
            catch (AutorizacionException ex)
            {
                _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                _mostrarMensaje("No se pudo preparar el resumen de cobro: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                CargarComboMembresias();
            }
        }

        private void btnModificarResumen_Click(object sender, RoutedEventArgs e)
        {
            if (_cobroEnCurso)
            {
                return;
            }

            _coordinador.VolverASeleccion();
            ActualizarInterfazEstado();
        }

        private async void btnVerificarCobro_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                await EjecutarVerificacionCobroAsync();
            }
            catch (Exception ex)
            {
                ManejarErrorInesperadoAsync("verificar el cobro pendiente", ex);
            }
        }

        private async Task EjecutarVerificacionCobroAsync()
        {
            if (_cobroEnCurso)
            {
                return;
            }

            long sesion = SesionOperador.Generacion;

            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (!_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                _coordinador.RegistrarRechazoLimpio("No se encontró ninguna referencia pendiente para verificar.");
                ActualizarInterfazEstado();
                return;
            }

            _cobroEnCurso = true;
            _coordinador.IniciarGuardado(referenciaPendiente, "Verificando en el servidor si el cobro ya quedó registrado...");
            ActualizarInterfazEstado();

            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Verificar estado de cobro pendiente", sesion);
                Miembro_Conexion conexion = CrearConexion(sesion);

                // Verificación bloqueante (UPDLOCK en Miembros + READCOMMITTEDLOCK en Pagos) para
                // esperar a cualquier transacción de cobro en curso incluso bajo READ_COMMITTED_SNAPSHOT.
                // También valida la titularidad: un pago ajeno o con auditoría contradictoria lanza conflicto.
                PagoRegistrado pagoPrevio = await Task.Run(() =>
                    conexion.VerificarPagoPendiente(_idMiembro, referenciaPendiente));
                if (pagoPrevio != null)
                {
                    _controlReintento.ConfirmarCompletado(
                        clavePendiente.IdMiembro,
                        clavePendiente.IdMembresia,
                        clavePendiente.FechaPago,
                        clavePendiente.Monto);
                    BiometricApp.BiometricCache.Invalidar();

                    ComprobanteInterno comprobante = ComprobanteInterno.DesdePagoRegistrado(pagoPrevio);
                    if (comprobante != null)
                    {
                        _coordinador.RegistrarConfirmado(comprobante, yaEstabaRegistrado: true);
                        ActualizarInterfazEstado();
                        return;
                    }

                    _mostrarMensaje(
                        string.Format(
                            CultureInfo.CurrentCulture,
                            "Cobro ya registrado (Pago #{0}, Ref: {1}). No se realizó un nuevo cargo ni se volvió a extender la vigencia.",
                            pagoPrevio.Id,
                            pagoPrevio.ReferenciaOperacion),
                        "Cobro ya registrado",
                        MessageBoxButton.OK,
                        MessageBoxImage.Information);
                    this.Close();
                    return;
                }

                _coordinador.RegistrarVerificacionNoEncontrado();
                ActualizarInterfazEstado();
            }
            catch (ConflictoReferenciaOperacionException ex)
            {
                // La referencia ya está usada por un pago que no es demostrablemente de este socio: no se muestra
                // su comprobante y la pendiente se libera, igual que en el conflicto al confirmar el cobro.
                _controlReintento.DescartarPendiente(
                    clavePendiente.IdMiembro,
                    clavePendiente.IdMembresia,
                    clavePendiente.FechaPago,
                    clavePendiente.Monto);
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Conflicto de operación", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (AutorizacionException ex)
            {
                MostrarPendientePorSesion("No se pudo verificar el cobro pendiente.", referenciaPendiente, ex, sesion);
            }
            catch (Exception ex)
            {
                _coordinador.RegistrarResultadoIncierto(
                    referenciaPendiente,
                    "No se pudo verificar el cobro en el servidor: " + ex.Message + " Intenta verificar nuevamente cuando se restablezca la conexión.",
                    verificadoNoExiste: false);
                ActualizarInterfazEstado();
            }
            finally
            {
                _cobroEnCurso = false;
                ActualizarInterfazEstado();
            }
        }

        /// <summary>
        /// Cancela definitivamente en el servidor la referencia del cobro pendiente (p. ej. el intento en
        /// efectivo se revirtió y el socio prefiere pagar con tarjeta, cambiar de plan o no pagar). Solo si
        /// el servidor confirma la anulación se libera la pendiente y se permite un cobro nuevo; si el cobro
        /// ya estaba registrado, no se anula y se muestra su comprobante.
        /// </summary>
        private async void btnAnularPendiente_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                await EjecutarAnulacionPendienteAsync();
            }
            catch (Exception ex)
            {
                ManejarErrorInesperadoAsync("anular el cobro pendiente", ex);
            }
        }

        private async Task EjecutarAnulacionPendienteAsync()
        {
            if (_cobroEnCurso)
            {
                return;
            }

            long sesion = SesionOperador.Generacion;

            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (!_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                _coordinador.RegistrarRechazoLimpio("No hay ningún cobro pendiente que anular para este socio.");
                ActualizarInterfazEstado();
                return;
            }

            MessageBoxResult confirmacion = _mostrarMensaje(
                string.Format(
                    CultureInfo.CurrentCulture,
                    "Se anulará definitivamente en el servidor la referencia pendiente {0}.\n\n" +
                    "Si el cobro ya quedó registrado no se anulará y se mostrará su comprobante. " +
                    "Si se anula, no se realizará ningún cargo con ella y podrás cobrar con otro medio de pago u otro plan.\n\n¿Continuar?",
                    referenciaPendiente),
                "Anular cobro pendiente",
                MessageBoxButton.YesNo,
                MessageBoxImage.Question);
            if (confirmacion != MessageBoxResult.Yes)
            {
                return;
            }

            _cobroEnCurso = true;
            _coordinador.IniciarGuardado(referenciaPendiente, "Anulando en el servidor la referencia pendiente...");
            ActualizarInterfazEstado();

            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Anular cobro pendiente", sesion);
                Miembro_Conexion conexion = CrearConexion(sesion);
                ResultadoAnulacionReferencia resultado = await Task.Run(() =>
                    _controlReintento.AnularPendienteEnServidor(
                        conexion,
                        _idMiembro,
                        "Cobro pendiente cancelado en recepción (cambio de medio de pago, de plan o cancelación del socio)"));

                if (resultado.LiberaReferencia)
                {
                    _coordinador.RegistrarAnulacion(string.Format(
                        CultureInfo.CurrentCulture,
                        "Cobro pendiente anulado (Ref: {0}). No se realizó ningún cargo. Selecciona plan y medio de pago para un cobro nuevo.",
                        resultado.ReferenciaOperacion));
                    CargarComboMembresias();
                    MostrarFechaDelDia();
                    cmbMedioPago.SelectedIndex = -1;
                    cmbPeriodos.SelectedItem = PeriodosCobro.PorDefecto;
                    return;
                }

                // El cobro ya existía: no se anuló.
                BiometricApp.BiometricCache.Invalidar();
                ComprobanteInterno comprobante = resultado.Comprobante;
                if (comprobante != null)
                {
                    _coordinador.RegistrarConfirmado(comprobante, yaEstabaRegistrado: true);
                    ActualizarInterfazEstado();
                    _mostrarMensaje(
                        "El cobro ya estaba registrado en el servidor, por lo que no se anuló. Se muestra su comprobante.",
                        "Cobro ya registrado",
                        MessageBoxButton.OK,
                        MessageBoxImage.Information);
                    return;
                }

                _mostrarMensaje(
                    string.Format(
                        CultureInfo.CurrentCulture,
                        "El cobro ya estaba registrado (Ref: {0}), por lo que no se anuló.",
                        resultado.ReferenciaOperacion),
                    "Cobro ya registrado",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
                this.Close();
            }
            catch (AutorizacionException ex)
            {
                MostrarPendientePorSesion("No se anuló el cobro pendiente.", referenciaPendiente, ex, sesion);
            }
            catch (ConflictoReferenciaOperacionException ex)
            {
                // El servidor sí respondió: la referencia es de otro socio (o no está vinculada a este) y no se anuló nada.
                // Reintentar daría siempre el mismo resultado, así que se libera la pendiente como en verificar y cobrar.
                _controlReintento.DescartarPendiente(
                    clavePendiente.IdMiembro,
                    clavePendiente.IdMembresia,
                    clavePendiente.FechaPago,
                    clavePendiente.Monto);
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Conflicto de operación", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                // La pendiente se conserva: sin confirmación del servidor no se permite un cobro nuevo.
                _coordinador.RegistrarResultadoIncierto(
                    referenciaPendiente,
                    "No se pudo anular el cobro pendiente: " + ex.Message + " La referencia sigue pendiente; verifica su estado o vuelve a intentar la anulación.",
                    verificadoNoExiste: false);
            }
            finally
            {
                _cobroEnCurso = false;
                ActualizarInterfazEstado();
            }
        }

        private async void regPagoButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                await EjecutarConfirmacionCobroAsync();
            }
            catch (Exception ex)
            {
                ManejarErrorInesperadoAsync("procesar el cobro", ex);
            }
        }

        private async Task EjecutarConfirmacionCobroAsync()
        {
            if (_cobroEnCurso)
            {
                return;
            }

            // La sesión de quien confirma el cobro: la exigen todos los pasos siguientes (#120).
            long sesion = SesionOperador.Generacion;

            bool esReintentoDesdeIncierto = _coordinador.EstadoActual == EstadoInterfazCobro.ResultadoIncierto;
            if (esReintentoDesdeIncierto && !_coordinador.PuedeReintentarMismaReferencia)
            {
                _mostrarMensaje(
                    "Primero pulsa «Verificar estado del cobro» para confirmar si la operación pendiente ya quedó registrada.",
                    "Verificación obligatoria",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            if (!esReintentoDesdeIncierto && !_coordinador.PuedeConfirmarResumen)
            {
                _mostrarMensaje(
                    "Primero revisa el resumen del cobro y selecciona un medio de pago.",
                    "Resumen requerido",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            long idMembresia;
            DateTime fechaPago;
            decimal monto;
            string medioPago;
            InstantaneaPlanMostrado planMostrado = null;

            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            bool tienePendienteSocio = _controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente);

            if (tienePendienteSocio && !esReintentoDesdeIncierto)
            {
                RestaurarOperacionPendiente();
                ActualizarInterfazEstado();
                _mostrarMensaje(
                    "Existe una operación pendiente sin resolver para este socio. Verifica su estado antes de continuar.",
                    "Operación pendiente",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            if (esReintentoDesdeIncierto && tienePendienteSocio)
            {
                idMembresia = clavePendiente.IdMembresia;
                fechaPago = clavePendiente.FechaPago;
                monto = clavePendiente.Monto;
                string medioPendiente;
                if (_controlReintento.TryObtenerMedioPagoPendiente(clavePendiente, out medioPendiente))
                {
                    medioPago = medioPendiente;
                }
                else
                {
                    medioPago = _coordinador.MedioPagoSeleccionado ?? (cmbMedioPago.SelectedItem as string);
                }

                InstantaneaPlanMostrado planGuardado;
                if (_controlReintento.TryObtenerPlanMostradoPendiente(clavePendiente, out planGuardado))
                {
                    planMostrado = planGuardado;
                }
                else if (_coordinador.PlanMostradoPendiente != null)
                {
                    planMostrado = _coordinador.PlanMostradoPendiente;
                }
                else if (_coordinador.UltimoResumen != null && _coordinador.UltimoResumen.IdMembresia == idMembresia)
                {
                    planMostrado = _coordinador.UltimoResumen.CrearInstantaneaPlan();
                }
            }
            else if (_coordinador.UltimoResumen != null)
            {
                ResumenCobro resumenActual = _coordinador.UltimoResumen;
                idMembresia = resumenActual.IdMembresia;
                fechaPago = resumenActual.FechaPago;
                monto = resumenActual.Monto;
                medioPago = _coordinador.MedioPagoSeleccionado;
                planMostrado = resumenActual.CrearInstantaneaPlan();
            }
            else
            {
                _mostrarMensaje("Selecciona una membresía y revisa el resumen antes de confirmar.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            if (string.IsNullOrWhiteSpace(medioPago))
            {
                _mostrarMensaje(
                    "Selecciona el medio de pago (" + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ").",
                    "Medio de pago obligatorio",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            if (planMostrado == null)
            {
                _mostrarMensaje(
                    "No se cuenta con la instantánea del resumen previo para validar el plan en el servidor. Verifica el estado del cobro o prepara nuevamente el resumen.",
                    "Resumen requerido",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            _cobroEnCurso = true;
            _coordinador.IniciarGuardado(
                tienePendienteSocio ? referenciaPendiente : null,
                "Operación en curso: guardando cobro en el servidor...");
            ActualizarInterfazEstado();

            string referenciaOperacion = null;
            bool cobroEnviadoAlServidor = tienePendienteSocio;
            try
            {
                Autorizacion.Exigir(
                    PermisoOperacion.CobrarPlan,
                    "Cobrar plan de membresía",
                    sesion);

                Miembro_Conexion conexion = CrearConexion(sesion);

                // Antes de generar un GUID nuevo, buscar cualquier referencia pendiente del socio
                // y consultar siempre en SQL con lectura confirmada bloqueante si ya se confirmó.
                if (tienePendienteSocio)
                {
                    PagoRegistrado pagoPrevio = await Task.Run(() =>
                        conexion.VerificarPagoPendiente(_idMiembro, referenciaPendiente));
                    if (pagoPrevio != null)
                    {
                        _controlReintento.ConfirmarCompletado(
                            clavePendiente.IdMiembro,
                            clavePendiente.IdMembresia,
                            clavePendiente.FechaPago,
                            clavePendiente.Monto);
                        BiometricApp.BiometricCache.Invalidar();

                        ComprobanteInterno comprobantePrevio = ComprobanteInterno.DesdePagoRegistrado(pagoPrevio);
                        if (comprobantePrevio != null)
                        {
                            _coordinador.RegistrarConfirmado(comprobantePrevio, yaEstabaRegistrado: true);
                            ActualizarInterfazEstado();
                            return;
                        }

                        _mostrarMensaje(
                            string.Format(
                                CultureInfo.CurrentCulture,
                                "Cobro ya registrado (Pago #{0}, Ref: {1}). No se realizó un nuevo cargo.",
                                pagoPrevio.Id,
                                pagoPrevio.ReferenciaOperacion),
                            "Cobro ya registrado",
                            MessageBoxButton.OK,
                            MessageBoxImage.Information);
                        this.Close();
                        return;
                    }

                    idMembresia = clavePendiente.IdMembresia;
                    fechaPago = clavePendiente.FechaPago;
                    monto = clavePendiente.Monto;
                }

                // Comprobar otra vez, no solo al abrir: otro puesto pudo cobrar mientras tanto (#107). Se hace antes de emitir la
                // referencia, así que detenerse aquí no deja nada pendiente. Si la consulta falla, no se cobra.
                AvisoCobroPrevio cobroPrevio = await ConsultarCobroPrevioAsync(conexion, tienePendienteSocio ? referenciaPendiente : null);
                if (cobroPrevio != null)
                {
                    _coordinador.MostrarCobroPrevio(cobroPrevio);
                    return;
                }

                // Obtiene o reutiliza la referencia GUID almacenada a nivel de aplicación (sin generar
                // otra referencia mientras exista una pendiente sin resolver para este socio).
                bool eraPendiente;
                referenciaOperacion = _controlReintento.ObtenerOReutilizarReferenciaUnicaPorSocio(
                    _idMiembro,
                    idMembresia,
                    fechaPago,
                    monto,
                    out eraPendiente);
                _controlReintento.GuardarContextoPendiente(_idMiembro, idMembresia, fechaPago, monto, medioPago, planMostrado);
                _controlReintento.GuardarCobrosReconocidos(referenciaOperacion, _cobrosReconocidos);

                // Vincular la referencia al socio titular en el servidor antes del intento de cobro
                // (migración 007) para rechazar cualquier anulación cruzada por otro socio.
                await Task.Run(() => conexion.RegistrarReferenciaPendiente(_idMiembro, referenciaOperacion, fechaPago));
                cobroEnviadoAlServidor = true;

                // Registro atómico transaccional e idempotente con validación de plan mostrado, medio de pago y comprobante interno.
                bool exito = await Task.Run(() =>
                    conexion.RegistrarPago(_idMiembro, idMembresia, fechaPago, monto, referenciaOperacion, medioPago, planMostrado, _cobrosReconocidos));

                if (exito)
                {
                    ResultadoRegistroPago detalle = conexion.UltimoResultadoPago;
                    _controlReintento.ConfirmarCompletado(_idMiembro, idMembresia, fechaPago, monto);
                    BiometricApp.BiometricCache.Invalidar();

                    ComprobanteInterno comprobante = detalle != null ? detalle.Comprobante : null;
                    bool fueReintento = detalle != null && detalle.FueReintentoIdempotente;
                    if (comprobante != null)
                    {
                        _coordinador.RegistrarConfirmado(comprobante, yaEstabaRegistrado: fueReintento);
                    }
                    else
                    {
                        _mostrarMensaje("Pago registrado exitosamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                        this.Close();
                        return;
                    }

                    ActualizarInterfazEstado();
                }
                else
                {
                    _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                    _coordinador.RegistrarRechazoLimpio("No se pudo registrar el pago. Verifica que el socio exista y que el plan siga activo.");
                    CargarComboMembresias();
                    ActualizarInterfazEstado();
                    _mostrarMensaje(
                        "No se pudo registrar el pago. Verifica que el socio exista y que el plan seleccionado siga activo.",
                        "Error",
                        MessageBoxButton.OK,
                        MessageBoxImage.Error);
                }
            }
            catch (CobroPrevioSinReconocerException ex)
            {
                // Otro puesto cobró entre la comprobación y el registro: el servidor revirtió sin cargo. Una referencia nueva se descarta;
                // la de un reintento sigue pendiente y se puede reintentar o anular después de reconocer el cobro.
                if (!tienePendienteSocio)
                {
                    _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                }

                _coordinador.MostrarCobroPrevio(ex.Aviso);
            }
            catch (FechaCobroNoPermitidaException ex) when (tienePendienteSocio)
            {
                // Core ya no recuerda la fecha de esta pendiente. No se descarta: solo anularla en el servidor garantiza que nadie la complete.
                string detalle = string.Format(
                    CultureInfo.CurrentCulture,
                    "Este cobro pendiente es del {0:dd/MM/yyyy} y ya no se puede reintentar con esa fecha.\n\nPulsa «Verificar estado del cobro». Si no está registrado, pulsa «Anular cobro pendiente» y cobra de nuevo con la fecha de hoy ({1:dd/MM/yyyy}).",
                    ex.FechaSolicitada,
                    ex.FechaDelDia);
                _coordinador.RegistrarResultadoIncierto(referenciaPendiente, detalle, verificadoNoExiste: false, planMostrado: planMostrado, medioPago: medioPago);
                ActualizarInterfazEstado();
                _mostrarMensaje(detalle, "Cobro pendiente de verificar", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (FechaCobroNoPermitidaException ex)
            {
                // Pasó la medianoche con el resumen abierto: no hubo cargo. Se conserva lo elegido y se vuelve a confirmar con la fecha nueva.
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                datePickerPago.SelectedDate = ex.FechaDelDia;
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Confirma con la fecha de hoy", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (PlanModificadoDuranteCobroException ex)
            {
                // El servidor revirtió la transacción antes de insertar: no se generó ningún cobro.
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                _coordinador.RegistrarPlanModificado(ex.MotivoCambio, ex.ResumenActualizado);
                CargarComboMembresias();
                if (ex.ResumenActualizado != null)
                {
                    SeleccionarPlanEnCombo(ex.ResumenActualizado.IdMembresia);
                }

                ActualizarInterfazEstado();
                _mostrarMensaje(
                    ex.MotivoCambio,
                    "Plan modificado — Reconfirmación requerida",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
            catch (ReferenciaCobroAnuladaException ex)
            {
                // La referencia fue anulada en el servidor: no hubo cargo y no puede reutilizarse.
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                _coordinador.RegistrarAnulacion(ex.Message);
                CargarComboMembresias();
                MostrarFechaDelDia();
                cmbMedioPago.SelectedIndex = -1;
                cmbPeriodos.SelectedItem = PeriodosCobro.PorDefecto;
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Referencia anulada", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (ConflictoReferenciaOperacionException ex)
            {
                // Con clave explícita: si el conflicto surge en la verificación previa, el control aún no tiene clave activa.
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Conflicto de operación", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (AutorizacionException ex)
            {
                // Este intento se rechazó antes de confirmarse, pero su referencia pudo quedar emitida, y en un reintento el intento
                // anterior pudo quedar cobrado: la referencia sigue pendiente hasta verificarla.
                string refPendiente = tienePendienteSocio ? referenciaPendiente : referenciaOperacion;
                if (refPendiente != null)
                {
                    MostrarPendientePorSesion("Este intento no confirmó el cobro.", refPendiente, ex, sesion, planMostrado, medioPago);
                    return;
                }

                string detalle = "El cobro no se confirmó y no hay ningún cargo. Motivo: " + MotivoRechazoSesion(ex, sesion) + " Para cobrar, revisa otra vez el resumen y confírmalo.";
                _coordinador.RegistrarRechazoLimpio(detalle);
                ActualizarInterfazEstado();
                _mostrarMensaje(detalle, "Cobro sin confirmar", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (ArgumentException ex)
            {
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Datos inválidos", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                // Timeout o conexión perdida: se conserva la referencia pendiente y se bloquea un nuevo cobro
                // hasta verificar el estado con VerificarPagoPendiente. Si falló antes de registrar/enviar
                // un cobro nuevo al servidor, no hubo intento de cargo y se limpia la pendiente local.
                string refIncierta = !string.IsNullOrWhiteSpace(referenciaOperacion)
                    ? referenciaOperacion
                    : (tienePendienteSocio ? referenciaPendiente : null);

                if (cobroEnviadoAlServidor && !string.IsNullOrWhiteSpace(refIncierta))
                {
                    _coordinador.RegistrarResultadoIncierto(
                        refIncierta,
                        "Resultado incierto al guardar el cobro (conexión perdida o tiempo de espera agotado): " + ex.Message
                        + "\n\nNo vuelvas a cobrar todavía. Pulsa «Verificar estado del cobro» para consultar con lectura confirmada si ya quedó registrado con la misma referencia.",
                        verificadoNoExiste: false,
                        planMostrado: planMostrado,
                        medioPago: medioPago);
                }
                else
                {
                    if (!string.IsNullOrWhiteSpace(referenciaOperacion))
                    {
                        _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                    }

                    _coordinador.RegistrarRechazoLimpio("No se pudo comunicar con el servidor antes de iniciar el cobro: " + ex.Message);
                    _mostrarMensaje("Error antes de enviar el cobro: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                }
                ActualizarInterfazEstado();
            }
            finally
            {
                _cobroEnCurso = false;
                ActualizarInterfazEstado();
            }
        }

        private void ManejarErrorInesperadoAsync(string accion, Exception ex)
        {
            _cobroEnCurso = false;
            try
            {
                ClaveOperacionCobro clavePendiente;
                string referenciaPendiente;
                if (_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
                {
                    _coordinador.RegistrarResultadoIncierto(
                        referenciaPendiente,
                        "Error inesperado al " + accion + ": " + ex.Message,
                        verificadoNoExiste: false);
                }
                else
                {
                    _coordinador.RegistrarRechazoLimpio("Error inesperado al " + accion + ": " + ex.Message);
                }

                ActualizarInterfazEstado();
            }
            catch
            {
                // Nunca dejar escapar una excepción desde un manejador async void.
            }

            try
            {
                _mostrarMensaje(
                    "Error inesperado al " + accion + ": " + ex.Message,
                    "Error",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
            }
            catch
            {
                // Nunca dejar escapar una excepción desde un manejador async void.
            }
        }

        private void SeleccionarPlanEnCombo(long idMembresia)
        {
            List<Membresias_agregar> membresias = cmbMembresias.ItemsSource as List<Membresias_agregar>;
            if (membresias == null)
            {
                return;
            }

            Membresias_agregar plan = membresias.Find(m => m.id == idMembresia);
            if (plan != null)
            {
                cmbMembresias.SelectedItem = plan;
            }
        }

        private void ActualizarInterfazEstado()
        {
            EstadoInterfazCobro estado = _coordinador.EstadoActual;
            bool enCurso = estado == EstadoInterfazCobro.EnCurso;
            AvisoCobroPrevio cobroPrevio = _coordinador.AvisoCobroPrevio;
            bool ocupado = enCurso || (cobroPrevio != null && _cobroEnCurso);

            Cursor = ocupado ? Cursors.Wait : Cursors.Arrow;
            pbGuardando.Visibility = ocupado ? Visibility.Visible : Visibility.Collapsed;

            // Controles de captura habilitados únicamente en Selección
            bool edicionHabilitada = _coordinador.ControlesEdicionHabilitados && !_cobroEnCurso;
            cmbMembresias.IsEnabled = edicionHabilitada;
            cmbPeriodos.IsEnabled = edicionHabilitada;
            cmbMedioPago.IsEnabled = edicionHabilitada;
            datePickerPago.IsEnabled = edicionHabilitada && _puedeCambiarFecha;
            btnRevisarResumen.IsEnabled = edicionHabilitada;

            // Visibilidad de paneles según estado
            panelSeleccion.Visibility = cobroPrevio == null && (estado == EstadoInterfazCobro.Seleccion || estado == EstadoInterfazCobro.Resumen || estado == EstadoInterfazCobro.EnCurso)
                ? Visibility.Visible
                : Visibility.Collapsed;

            panelResumen.Visibility = cobroPrevio == null && (estado == EstadoInterfazCobro.Resumen || (estado == EstadoInterfazCobro.EnCurso && _coordinador.UltimoResumen != null && !_coordinador.VerificadoNoExisteEnServidor))
                ? Visibility.Visible
                : Visibility.Collapsed;

            panelIncierto.Visibility = cobroPrevio == null && estado == EstadoInterfazCobro.ResultadoIncierto
                ? Visibility.Visible
                : Visibility.Collapsed;

            panelConfirmado.Visibility = (estado == EstadoInterfazCobro.Confirmado && _coordinador.ComprobanteConfirmado != null)
                ? Visibility.Visible
                : Visibility.Collapsed;

            panelCobroPrevio.Visibility = cobroPrevio != null ? Visibility.Visible : Visibility.Collapsed;
            if (cobroPrevio != null)
            {
                txtCobroPrevioTitulo.Text = TituloCobroPrevio(cobroPrevio);
                txtCobroPrevioDetalle.Text = TextoCobroPrevio(cobroPrevio);
                btnCobroPrevioContinuar.Content = TextoContinuarCobroPrevio(cobroPrevio);
            }

            btnCobroPrevioCerrar.IsEnabled = !_cobroEnCurso;
            btnCobroPrevioContinuar.IsEnabled = !_cobroEnCurso;

            // Botones bloqueados mientras está EnCurso
            btnModificarResumen.IsEnabled = (estado == EstadoInterfazCobro.Resumen) && !_cobroEnCurso;
            btnConfirmarCobro.IsEnabled = _coordinador.PuedeConfirmarResumen && !_cobroEnCurso;
            btnVerificarCobro.IsEnabled = _coordinador.PuedeVerificarPendiente && !_cobroEnCurso;
            btnReintentarMismaRef.IsEnabled = _coordinador.PuedeReintentarMismaReferencia && !_cobroEnCurso;
            btnAnularPendiente.IsEnabled = _coordinador.PuedeAnularPendiente && !_cobroEnCurso;
            btnReintentarMismaRef.Visibility = _coordinador.PuedeReintentarMismaReferencia ? Visibility.Visible : Visibility.Collapsed;

            // Banner de plan modificado
            if (!string.IsNullOrWhiteSpace(_coordinador.AvisoPlanModificado))
            {
                bannerPlanModificado.Visibility = Visibility.Visible;
                txtPlanModificadoDetalle.Text = _coordinador.AvisoPlanModificado;
            }
            else
            {
                bannerPlanModificado.Visibility = Visibility.Collapsed;
                txtPlanModificadoDetalle.Text = string.Empty;
            }

            // Datos del resumen previo
            if (_coordinador.UltimoResumen != null)
            {
                ResumenCobro r = _coordinador.UltimoResumen;
                txtResumenSocio.Text = string.Format(CultureInfo.CurrentCulture, "{0} (ID #{1})", r.NombreSocio, r.IdMiembro);
                txtResumenPlan.Text = r.Concepto;
                txtResumenMonto.Text = TextoImporte(r.Monto, r.Periodos, r.PrecioPlan);
                txtResumenMedioPago.Text = _coordinador.MedioPagoSeleccionado ?? string.Empty;
                txtResumenFecha.Text = r.FechaPago.ToString("dd/MM/yyyy", CultureInfo.CurrentCulture);
                txtResumenVigencia.Text = string.Format(
                    CultureInfo.CurrentCulture,
                    "{0:dd/MM/yyyy} al {1:dd/MM/yyyy}{2}",
                    r.NuevaVigenciaInicio,
                    r.NuevaVigenciaFin,
                    r.EsRenovacionAnticipada ? " (conserva días restantes)" : string.Empty);
            }

            // Datos de resultado incierto
            if (estado == EstadoInterfazCobro.ResultadoIncierto)
            {
                txtInciertoDetalle.Text = _coordinador.MensajeEstado;
                txtInciertoReferencia.Text = "Referencia pendiente: " + (_coordinador.ReferenciaIncierta ?? string.Empty);
            }

            // Datos de comprobante confirmado
            if (estado == EstadoInterfazCobro.Confirmado && _coordinador.ComprobanteConfirmado != null)
            {
                ComprobanteInterno c = _coordinador.ComprobanteConfirmado;
                txtConfirmadoTitulo.Text = _coordinador.EsReintentoConfirmado
                    ? "Cobro ya registrado — Sin cargo duplicado"
                    : "Cobro confirmado — Comprobante interno";
                txtCompFolio.Text = c.Folio;
                txtCompSocio.Text = c.IdMiembro.HasValue
                    ? string.Format(CultureInfo.CurrentCulture, "{0} (ID #{1})", c.NombreSocio, c.IdMiembro.Value)
                    : c.NombreSocio;
                txtCompConcepto.Text = c.Concepto;
                txtCompFecha.Text = c.Fecha.ToString("dd/MM/yyyy HH:mm", CultureInfo.CurrentCulture);
                txtCompMonto.Text = TextoImporte(c.Monto, c.Periodos, c.PrecioPorPeriodo);
                txtCompMedioPago.Text = c.MedioPagoVisible;
                txtCompVigencia.Text = c.VigenciaVisible;
                txtCompOperador.Text = c.OperadorVisible;
            }

            // Estilo del banner superior según estado
            switch (estado)
            {
                case EstadoInterfazCobro.Seleccion:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "InfoBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "InfoLine");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Info");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Info");
                    txtEstadoTitulo.Text = "Paso 1: Selecciona plan, periodos, medio de pago y fecha";
                    txtEstadoDetalle.Text = string.IsNullOrWhiteSpace(_coordinador.MensajeEstado)
                        ? "Antes de cobrar se mostrará el resumen completo con la nueva vigencia."
                        : _coordinador.MensajeEstado;
                    break;

                case EstadoInterfazCobro.Resumen:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "OkBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Ok");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoTitulo.Text = "Paso 2: Verifica el resumen antes de confirmar";
                    txtEstadoDetalle.Text = _coordinador.MensajeEstado ?? "Confirma el cobro si los datos coinciden.";
                    break;

                case EstadoInterfazCobro.EnCurso:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "InfoBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Accion");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Info");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Info");
                    txtEstadoTitulo.Text = "En curso...";
                    txtEstadoDetalle.Text = _coordinador.MensajeEstado ?? "Guardando cobro en el servidor. Controles bloqueados.";
                    break;

                case EstadoInterfazCobro.ResultadoIncierto:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "WarnBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Warn");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                    txtEstadoTitulo.Text = "Resultado incierto — No cobrar de nuevo";
                    txtEstadoDetalle.Text = "Usa «Verificar estado del cobro» para consultar con la misma referencia, o «Anular cobro pendiente» si el socio paga con otro medio o cancela.";
                    break;

                case EstadoInterfazCobro.Confirmado:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "OkBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Ok");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoTitulo.Text = _coordinador.EsReintentoConfirmado ? "Confirmado (Cobro ya registrado)" : "Confirmado";
                    txtEstadoDetalle.Text = _coordinador.MensajeEstado ?? "Comprobante interno emitido.";
                    break;
            }

            if (cobroPrevio != null)
            {
                bannerEstado.SetResourceReference(Border.BackgroundProperty, "WarnBg");
                bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Warn");
                txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                txtEstadoTitulo.Text = "Revisa antes de cobrar";
                txtEstadoDetalle.Text = "Puede ser el mismo cobro. Todavía no se ha hecho ningún cargo nuevo.";
            }

            ActualizarVistaTactil();
        }

        private void btnVerComprobante_Click(object sender, RoutedEventArgs e)
        {
            if (_coordinador.ComprobanteConfirmado == null)
            {
                return;
            }

            try
            {
                ComprobanteWindow ventana = new ComprobanteWindow(
                    _coordinador.ComprobanteConfirmado,
                    esReimpresion: _coordinador.EsReintentoConfirmado)
                {
                    Owner = this
                };
                ventana.ShowDialog();
            }
            catch (AutorizacionException ex)
            {
                _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

        private void btnImprimirComprobante_Click(object sender, RoutedEventArgs e)
        {
            if (_coordinador.ComprobanteConfirmado == null)
            {
                return;
            }

            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Imprimir comprobante interno");
                ComprobanteDocumentoBuilder.Imprimir(
                    _coordinador.ComprobanteConfirmado,
                    esReimpresion: _coordinador.EsReintentoConfirmado);
            }
            catch (AutorizacionException ex)
            {
                _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                _mostrarMensaje("Error al imprimir el comprobante: " + ex.Message, "Error de impresión", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnCerrarConfirmado_Click(object sender, RoutedEventArgs e)
        {
            this.Close();
        }

        private void Window_Closing(object sender, CancelEventArgs e)
        {
            if (_cobroEnCurso && SesionOperador.EstaAutenticado)
            {
                e.Cancel = true;
                _mostrarMensaje(
                    "Hay un cobro en curso. Espera a que termine o se muestre el resultado antes de cerrar la ventana.",
                    "Operación en curso",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
            }
        }
    }
}
