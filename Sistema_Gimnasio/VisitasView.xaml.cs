using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Media;
using System.Windows.Threading;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Interaction logic for VisitasView.xaml
    /// </summary>
    public partial class VisitasView : UserControl
    {
        private VisitasCobroServicio _servicioVisitas;
        private Visitas_conexion _conexion;
        // Visita anunciada en el servidor cuyo resultado no se conoce: mientras exista no se captura otra. Al cerrar la vista la recuerda el servidor.
        private IntentoVisita _pendiente;
        private bool _pendienteEsDeEstaCaptura;
        private Func<DataTable> _cargarVisitasMes;
        private DatePickerTextBox _datePickerTextBox;
        private string _textoFechaInvalido;
        private bool _actualizandoFechaInternamente;
        private bool _puedeCambiarFecha;

        private Brush _bordeOriginalNombre;
        private Brush _bordeOriginalPrecio;
        private Brush _bordeOriginalFecha;
        private Brush _bordeOriginalMedioPago;

        /// <summary>Pregunta si la visita es otra distinta de las iguales ya registradas. Las pruebas la sustituyen.</summary>
        internal Func<string, bool> ConfirmarVisitaIgual { get; set; }

        public VisitasView()
        {
            InitializeComponent();
            InicializarControles();

            try
            {
                Conectar();
            }
            catch (Exception ex)
            {
                MostrarEstadoError("Error al inicializar la conexión de visitas: " + ex.Message);
            }

            if (_cargarVisitasMes != null)
            {
                CargarVisitas(false);
                RevisarUltimoIntento();
            }
        }

        internal VisitasView(IRepositorioVisitas repositorio, Func<DataTable> cargarVisitasMes = null)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            InitializeComponent();
            InicializarControles();

            _servicioVisitas = new VisitasCobroServicio(repositorio);
            _conexion = repositorio as Visitas_conexion;
            _cargarVisitasMes = cargarVisitasMes;

            if (_cargarVisitasMes != null)
            {
                CargarVisitas(false);
            }

            RevisarUltimoIntento();
        }

        private void Conectar()
        {
            Visitas_conexion conexion = new Visitas_conexion();
            _conexion = conexion;
            _servicioVisitas = new VisitasCobroServicio(conexion);
            _cargarVisitasMes = conexion.ObtenerVisitasDelMesActual;
        }

        // Pincel del tema actual (Temas/Oscuro.xaml o Claro.xaml); sin App.xaml (pruebas) cae a un gris neutro
        private Brush Recurso(string clave)
        {
            return TryFindResource(clave) as Brush ?? Brushes.Gray;
        }

        private void InicializarControles()
        {
            _bordeOriginalNombre = txtNombre.BorderBrush;
            _bordeOriginalPrecio = txtPrecio.BorderBrush;
            _bordeOriginalFecha = datePickerPago.BorderBrush;
            _bordeOriginalMedioPago = cmbMedioPago.BorderBrush;
            cmbMedioPago.ItemsSource = MedioPagoCatalogo.ObtenerOpciones();
            cmbMedioPago.SelectedIndex = -1;
            ConfirmarVisitaIgual = texto => MessageBox.Show(Window.GetWindow(this), texto, "Esta visita ya se registró",
                MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) == MessageBoxResult.Yes;

            datePickerPago.Loaded += datePickerPago_Loaded;
            EstablecerFechaSeleccionadaInterna(DateTime.Today);

            _puedeCambiarFecha = Autorizacion.TienePermisoActual(PermisoOperacion.CobrarFechaDistinta);
            datePickerPago.IsEnabled = _puedeCambiarFecha;
            if (!_puedeCambiarFecha)
            {
                // Un control desactivado no recibe el foco: el motivo va en su nombre y en la ayuda emergente (#78).
                AutomationProperties.SetName(datePickerPago, "Fecha de pago. " + FechaCobro.AvisoSoloAdministrador);
                datePickerPago.ToolTip = FechaCobro.AvisoSoloAdministrador;
                ToolTipService.SetShowOnDisabled(datePickerPago, true);
            }
        }

        private void EstablecerFechaSeleccionadaInterna(DateTime? fecha)
        {
            _textoFechaInvalido = null;
            _actualizandoFechaInternamente = true;
            try
            {
                datePickerPago.SelectedDate = fecha;
            }
            finally
            {
                _actualizandoFechaInternamente = false;
            }
        }

        private void regPagoButton_Click(object sender, RoutedEventArgs e)
        {
            LimpiarErroresCampos();
            OcultarEstadoFormulario();

            DateTime? fechaSeleccionada;
            bool fechaTextoInvalido;
            ResolverFechaFormulario(out fechaSeleccionada, out fechaTextoInvalido);

            if (_servicioVisitas == null)
            {
                try
                {
                    Conectar();
                }
                catch (Exception ex)
                {
                    MostrarEstadoError(
                        "No se pudo conectar con SQL Server. Los datos del formulario se conservaron para revisión. Detalle: " +
                        ex.Message);
                    return;
                }
            }

            bool conMedioPago;
            try
            {
                conMedioPago = ActualizarMedioPago();
            }
            catch (Exception ex)
            {
                MostrarEstadoError("No se cobró nada: no se pudo consultar SQL Server. Los datos del formulario se conservaron. Detalle: " + ex.Message);
                return;
            }

            if (conMedioPago)
            {
                CobrarConReferencia(fechaSeleccionada, fechaTextoInvalido);
                return;
            }

            VisitasCobroResultado resultado;
            regPagoButton.IsEnabled = false;
            try
            {
                resultado = _servicioVisitas.RegistrarCobro(
                    txtNombre.Text,
                    txtPrecio.Text,
                    fechaSeleccionada,
                    fechaTextoInvalido);
            }
            catch (AutorizacionException ex)
            {
                MostrarEstadoError(ex.Message);
                return;
            }
            catch (FechaCobroNoPermitidaException ex)
            {
                // La vista llevaba abierta desde ayer: se pone la fecha de hoy y se vuelve a confirmar.
                EstablecerFechaSeleccionadaInterna(ex.FechaDelDia);
                MostrarEstadoError(ex.Message);
                return;
            }
            catch (Exception ex)
            {
                // Conservar los datos ingresados en el formulario ante errores recuperables (p. ej. SqlException).
                MostrarEstadoError(
                    "No se pudo completar el cobro de la visita en SQL Server. " +
                    "Los datos del formulario se conservaron para revisión. Detalle: " + ex.Message);
                return;
            }
            finally
            {
                regPagoButton.IsEnabled = true;
            }

            if (!string.IsNullOrWhiteSpace(resultado.ErrorPersistencia))
            {
                // Conservar los datos ingresados en el formulario para revisión y reintento.
                MostrarEstadoError(resultado.ErrorPersistencia);
                return;
            }

            if (resultado.Validacion != null && !resultado.Validacion.EsValido)
            {
                MostrarErroresValidacion(resultado.Validacion);
                return;
            }

            if (!resultado.Exito)
            {
                // Conservar los datos ingresados en el formulario para revisión y reintento.
                MostrarEstadoError(resultado.ErrorPersistencia ?? "No se pudo guardar la visita. Revisa los datos e intenta nuevamente.");
                return;
            }

            // Limpiar formulario y emitir confirmación únicamente después de persistir con éxito.
            LimpiarFormulario();
            MostrarEstadoExito(resultado.MensajeConfirmacion);

            if (_cargarVisitasMes != null)
            {
                CargarVisitas(true);
            }
        }

        // Sin la migración 018 la base no guarda el medio de pago: no se pide y la visita se cobra como antes.
        private bool ActualizarMedioPago()
        {
            bool admite = _conexion != null && _conexion.AdmiteMedioPago();
            panelMedioPago.Visibility = admite ? Visibility.Visible : Visibility.Collapsed;
            return admite;
        }

        // ---------- Cobro con referencia (migración 018) ----------

        /// <summary>Al abrir la pantalla: qué pasó con la última visita de este puesto, por si la aplicación se cerró sin saberlo.</summary>
        private void RevisarUltimoIntento()
        {
            if (_conexion == null)
            {
                return;
            }

            try
            {
                IntentoVisita ultimo = ActualizarMedioPago() ? _conexion.ObtenerUltimoIntento() : null;
                if (ultimo == null)
                {
                    return;
                }

                if (ultimo.Estado == EstadoIntentoVisita.SinResolver)
                {
                    MostrarPendiente(ultimo, false, null);
                }
                else if (ultimo.Estado == EstadoIntentoVisita.Caducado)
                {
                    MostrarEstadoError("No consta que se registrara la visita " + Describir(ultimo) + ". Ya no puede registrarse: si se cobró, captúrala de nuevo.");
                }
                else if (ultimo.Estado == EstadoIntentoVisita.Registrada && ultimo.Hora > DateTime.Now.AddHours(-AvisoCobroPrevio.HorasVentana))
                {
                    MostrarEstadoExito("La última visita de este puesto quedó registrada: " + Describir(ultimo) + ". No la captures otra vez.");
                }
            }
            catch (Exception ex)
            {
                MostrarEstadoError("No se pudo comprobar si quedó una visita sin terminar: " + ex.Message);
            }
        }

        private static string Describir(IntentoVisita intento)
        {
            return string.Format(VisitasValidador.CulturaGimnasio, "{0} · {1} · {2} · {3:dd/MM/yyyy HH:mm} · {4}",
                intento.Nombre, VisitasValidador.FormatearPrecioConMoneda(intento.Precio), intento.MedioPago, intento.Hora, intento.OperadorUsuario);
        }

        private void CobrarConReferencia(DateTime? fecha, bool fechaTextoInvalido)
        {
            string medio = cmbMedioPago.SelectedItem as string;
            VisitasValidacionResultado validacion = VisitasValidador.ValidarFormulario(txtNombre.Text, txtPrecio.Text, fecha, fechaTextoInvalido);
            if (!validacion.EsValido || medio == null)
            {
                if (medio == null)
                {
                    MostrarErrorCampo(txtErrorMedioPago, "Elige el medio de pago.", cmbMedioPago);
                    cmbMedioPago.Focus();
                }

                MostrarErroresValidacion(validacion);
                return;
            }

            // La confirmación vale solo para la sesión que la dio (#120).
            long sesion = SesionOperador.Generacion;
            IntentoVisita intento;
            regPagoButton.IsEnabled = false;
            try
            {
                List<VisitaIgual> iguales = _conexion.ListarVisitasIguales(validacion.VisitaValidada, sesion);
                if (iguales.Count > 0 && !ConfirmarVisitaIgual(TextoVisitasIguales(iguales)))
                {
                    return;
                }

                intento = _conexion.EmitirReferencia(validacion.VisitaValidada, medio, iguales.Count > 0 ? iguales[0].Id : 0, sesion);
            }
            catch (FechaCobroNoPermitidaException ex)
            {
                // La vista llevaba abierta desde ayer: se pone la fecha de hoy y se vuelve a confirmar.
                EstablecerFechaSeleccionadaInterna(ex.FechaDelDia);
                MostrarEstadoError(ex.Message);
                return;
            }
            catch (VisitasException ex) when (ex.Numero == VisitasException.OtroIntento)
            {
                // Otra ventana de este puesto, o una emisión cuya respuesta se perdió.
                RevisarUltimoIntento();
                if (_pendiente != null)
                {
                    bool esLaMisma = _pendiente.Nombre == validacion.VisitaValidada.Nombre && _pendiente.Precio == validacion.VisitaValidada.Precio;
                    MostrarPendiente(_pendiente, esLaMisma, esLaMisma ? null : "La visita que estabas capturando no se cobró.");
                }
                else if (borderEstadoFormulario.Visibility != Visibility.Visible)
                {
                    MostrarEstadoError(ex.Message);
                }

                return;
            }
            catch (VisitasException ex)
            {
                MostrarEstadoError(ex.Message);
                return;
            }
            catch (Exception ex)
            {
                MostrarEstadoError("No se cobró nada. Los datos del formulario se conservaron. Detalle: " + ex.Message);
                return;
            }
            finally
            {
                regPagoButton.IsEnabled = true;
            }

            RegistrarIntento(intento, true, sesion);
        }

        private static string TextoVisitasIguales(List<VisitaIgual> iguales)
        {
            const int maximo = 3;
            string texto = "Ya hay una visita con el mismo nombre y precio:";
            for (int i = 0; i < iguales.Count && i < maximo; i++)
            {
                texto += string.Format(VisitasValidador.CulturaGimnasio, "\n• {0:dd/MM/yyyy HH:mm}, {1}, {2}", iguales[i].Hora, iguales[i].MedioPago, iguales[i].OperadorUsuario);
            }

            return texto + (iguales.Count > maximo ? "\n• y " + (iguales.Count - maximo) + " más" : string.Empty) +
                "\n\nSi es la misma, responde «No»: ya está cobrada.\n\n¿Es otra visita distinta y quieres cobrarla?";
        }

        private void RegistrarIntento(IntentoVisita intento, bool deEstaCaptura, long sesion)
        {
            bool yaRegistrada;
            DateTime? fechaGuardada;
            try
            {
                _conexion.RegistrarVisita(intento.ReferenciaOperacion, sesion, out yaRegistrada, out fechaGuardada);
            }
            catch (VisitasException ex) when (ex.Numero == VisitasException.YaNoRegistrable)
            {
                OcultarPendiente();
                MostrarEstadoError(ex.Message);
                return;
            }
            catch (Exception ex)
            {
                // Puede haberse registrado sin que llegara la respuesta.
                MostrarPendiente(intento, deEstaCaptura, "Detalle: " + ex.Message);
                return;
            }

            if (fechaGuardada.HasValue)
            {
                intento.Fecha = fechaGuardada.Value;
            }

            MostrarRegistrada(intento, deEstaCaptura, yaRegistrada);
        }

        private void MostrarRegistrada(IntentoVisita intento, bool deEstaCaptura, bool yaRegistrada)
        {
            OcultarPendiente();
            if (deEstaCaptura)
            {
                LimpiarFormulario();
            }

            MostrarEstadoExito(string.Format(VisitasValidador.CulturaGimnasio, "{0}: {1} · {2} · {3} · {4}.",
                yaRegistrada ? "Esta visita ya estaba registrada; no se cobró otra vez" : "Visita registrada correctamente",
                intento.Nombre, VisitasValidador.FormatearPrecioConMoneda(intento.Precio), intento.MedioPago, FechaCobro.FormatearFechaOHora(intento.Fecha, VisitasValidador.CulturaGimnasio)));

            if (_cargarVisitasMes != null)
            {
                CargarVisitas(true);
            }
        }

        private void MostrarPendiente(IntentoVisita intento, bool deEstaCaptura, string detalle)
        {
            _pendiente = intento;
            _pendienteEsDeEstaCaptura = deEstaCaptura;
            OcultarEstadoFormulario();
            txtPendienteDetalle.Text = Describir(intento) +
                "\nNo se sabe si quedó registrada. Verifica su estado. Reintentar no la cobra dos veces; para capturar otra, anula antes esta." +
                (string.IsNullOrEmpty(detalle) ? string.Empty : "\n" + detalle);
            ActivarCaptura(false);
        }

        private void OcultarPendiente()
        {
            _pendiente = null;
            ActivarCaptura(true);
        }

        private void ActivarCaptura(bool activa)
        {
            panelVisitaPendiente.Visibility = activa ? Visibility.Collapsed : Visibility.Visible;
            panelCaptura.IsEnabled = activa;
        }

        private void btnVerificarVisita_Click(object sender, RoutedEventArgs e)
        {
            Resolver((p, sesion) =>
            {
                IntentoVisita actual = _conexion.VerificarIntento(p.ReferenciaOperacion, sesion);
                if (actual != null && actual.Estado == EstadoIntentoVisita.Registrada)
                {
                    MostrarRegistrada(actual, _pendienteEsDeEstaCaptura, true);
                }
                else if (actual != null && actual.Estado == EstadoIntentoVisita.SinResolver)
                {
                    MostrarPendiente(p, _pendienteEsDeEstaCaptura, "El servidor aún no la tiene registrada. Puedes reintentarla o anularla.");
                }
                else
                {
                    OcultarPendiente();
                    MostrarEstadoError("La visita no se registró y ese intento ya no puede registrarse. Captúrala de nuevo.");
                }
            });
        }

        private void btnReintentarVisita_Click(object sender, RoutedEventArgs e)
        {
            Resolver((p, sesion) => RegistrarIntento(p, _pendienteEsDeEstaCaptura, sesion));
        }

        private void btnAnularVisita_Click(object sender, RoutedEventArgs e)
        {
            Resolver((p, sesion) =>
            {
                if (_conexion.AnularReferencia(p.ReferenciaOperacion, sesion).HasValue)
                {
                    MostrarRegistrada(LeerRegistrada(p, sesion), _pendienteEsDeEstaCaptura, true);
                    return;
                }

                OcultarPendiente();
                MostrarEstadoExito("Intento anulado: ya no puede registrarse y no se cobró nada. Puedes capturar otra visita.");
            });
        }

        /// <summary>La visita ya registrada con la hora que guardó el servidor; si no se puede releer, el intento en memoria.</summary>
        private IntentoVisita LeerRegistrada(IntentoVisita intento, long sesion)
        {
            try
            {
                IntentoVisita actual = _conexion.VerificarIntento(intento.ReferenciaOperacion, sesion);
                return actual != null && actual.Estado == EstadoIntentoVisita.Registrada ? actual : intento;
            }
            catch (Exception)
            {
                // La visita consta como registrada: no poder releer la hora no debe dejarla como pendiente.
                return intento;
            }
        }

        private void Resolver(Action<IntentoVisita, long> accion)
        {
            IntentoVisita p = _pendiente;
            if (p == null)
            {
                return;
            }

            try
            {
                accion(p, SesionOperador.Generacion);
            }
            catch (Exception ex)
            {
                MostrarPendiente(p, _pendienteEsDeEstaCaptura, "Detalle: " + ex.Message);
            }
        }

        private void ResolverFechaFormulario(out DateTime? fechaSeleccionada, out bool fechaTextoInvalido)
        {
            if (!string.IsNullOrEmpty(_textoFechaInvalido))
            {
                RestaurarTextoFechaInvalidaEnControl();
                fechaSeleccionada = null;
                fechaTextoInvalido = true;
                return;
            }

            DatePickerTextBox textBox = ObtenerDatePickerTextBox();
            string textoFecha = (textBox != null ? textBox.Text : datePickerPago.Text ?? string.Empty).Trim();

            if (string.IsNullOrEmpty(textoFecha))
            {
                fechaSeleccionada = null;
                fechaTextoInvalido = false;
                return;
            }

            if (datePickerPago.SelectedDate.HasValue &&
                CoincideConFechaSeleccionada(textoFecha, datePickerPago.SelectedDate.Value))
            {
                fechaSeleccionada = datePickerPago.SelectedDate.Value.Date;
                fechaTextoInvalido = false;
                return;
            }

            DateTime fechaParseada;
            if (IntentarParsearFechaTexto(textoFecha, out fechaParseada))
            {
                fechaSeleccionada = fechaParseada.Date;
                fechaTextoInvalido = false;
                return;
            }

            MarcarFechaInvalida(textoFecha);
            RestaurarTextoFechaInvalidaEnControl();
            fechaSeleccionada = null;
            fechaTextoInvalido = true;
        }

        private bool CoincideConFechaSeleccionada(string textoFecha, DateTime fechaSeleccionada)
        {
            CultureInfo culturaControl = ObtenerCulturaDatePicker();
            return string.Equals(textoFecha, fechaSeleccionada.ToString("d", culturaControl), StringComparison.OrdinalIgnoreCase) ||
                   string.Equals(textoFecha, VisitasValidador.FormatearFecha(fechaSeleccionada), StringComparison.OrdinalIgnoreCase);
        }

        private bool IntentarParsearFechaTexto(string textoFecha, out DateTime fecha)
        {
            if (DateTime.TryParseExact(
                textoFecha,
                VisitasValidador.FormatoFecha,
                VisitasValidador.CulturaGimnasio,
                DateTimeStyles.None,
                out fecha))
            {
                return true;
            }

            if (DateTime.TryParse(textoFecha, VisitasValidador.CulturaGimnasio, DateTimeStyles.None, out fecha))
            {
                return true;
            }

            return DateTime.TryParse(textoFecha, ObtenerCulturaDatePicker(), DateTimeStyles.None, out fecha);
        }

        private CultureInfo ObtenerCulturaDatePicker()
        {
            try
            {
                if (datePickerPago != null &&
                    datePickerPago.Language != null &&
                    !string.IsNullOrWhiteSpace(datePickerPago.Language.IetfLanguageTag))
                {
                    return datePickerPago.Language.GetSpecificCulture();
                }
            }
            catch (InvalidOperationException)
            {
            }

            return VisitasValidador.CulturaGimnasio;
        }

        private DatePickerTextBox ObtenerDatePickerTextBox()
        {
            if (_datePickerTextBox != null)
            {
                return _datePickerTextBox;
            }

            if (datePickerPago.Template == null)
            {
                datePickerPago.ApplyTemplate();
            }

            DatePickerTextBox textBox = datePickerPago.Template != null
                ? datePickerPago.Template.FindName("PART_TextBox", datePickerPago) as DatePickerTextBox
                : null;

            if (textBox != null)
            {
                _datePickerTextBox = textBox;
                _datePickerTextBox.TextChanged += datePickerPagoTextBox_TextChanged;
            }

            return _datePickerTextBox;
        }

        private void MarcarFechaInvalida(string textoInvalido)
        {
            string textoPreservado = textoInvalido != null ? textoInvalido.Trim() : string.Empty;
            bool esSoloEspacios = string.IsNullOrEmpty(textoPreservado);

            _textoFechaInvalido = esSoloEspacios ? null : textoPreservado;

            // Descarta la fecha anterior para impedir que WPF o el formulario la reutilicen
            // mientras el texto siga siendo inválido, y evita que el rollback de WPF borre el error.
            _actualizandoFechaInternamente = true;
            try
            {
                if (datePickerPago.SelectedDate.HasValue)
                {
                    datePickerPago.SelectedDate = null;
                }

                DatePickerTextBox textBox = ObtenerDatePickerTextBox();
                if (textBox != null && textBox.Text.Length > 0)
                {
                    textBox.Text = string.Empty;
                }
            }
            finally
            {
                _actualizandoFechaInternamente = false;
            }

            if (esSoloEspacios)
            {
                return;
            }

            MostrarErrorCampo(
                txtErrorFecha,
                "La fecha ingresada no es válida. Usa el formato " + VisitasValidador.FormatoFecha + ".",
                datePickerPago);

            datePickerPago.Dispatcher.BeginInvoke(
                new Action(RestaurarTextoFechaInvalidaEnControl),
                DispatcherPriority.DataBind);
        }

        private void RestaurarTextoFechaInvalidaEnControl()
        {
            if (string.IsNullOrEmpty(_textoFechaInvalido))
            {
                return;
            }

            DatePickerTextBox textBox = ObtenerDatePickerTextBox();
            if (textBox == null || string.Equals(textBox.Text, _textoFechaInvalido, StringComparison.Ordinal))
            {
                return;
            }

            _actualizandoFechaInternamente = true;
            try
            {
                textBox.Text = _textoFechaInvalido;
                textBox.CaretIndex = _textoFechaInvalido.Length;
            }
            finally
            {
                _actualizandoFechaInternamente = false;
            }
        }

        private void MostrarErroresValidacion(VisitasValidacionResultado validacion)
        {
            Control primerControlInvalido = null;

            if (!string.IsNullOrWhiteSpace(validacion.ErrorNombre))
            {
                MostrarErrorCampo(txtErrorNombre, validacion.ErrorNombre, txtNombre);
                primerControlInvalido = txtNombre;
            }

            if (!string.IsNullOrWhiteSpace(validacion.ErrorPrecio))
            {
                MostrarErrorCampo(txtErrorPrecio, validacion.ErrorPrecio, txtPrecio);
                if (primerControlInvalido == null)
                {
                    primerControlInvalido = txtPrecio;
                }
            }

            if (!string.IsNullOrWhiteSpace(validacion.ErrorFecha))
            {
                MostrarErrorCampo(txtErrorFecha, validacion.ErrorFecha, datePickerPago);
                if (primerControlInvalido == null)
                {
                    primerControlInvalido = datePickerPago;
                }
            }

            if (primerControlInvalido != null)
            {
                primerControlInvalido.Focus();
            }
        }

        private void MostrarErrorCampo(TextBlock errorTextBlock, string mensaje, Control campoControl)
        {
            if (errorTextBlock != null)
            {
                errorTextBlock.Text = mensaje;
                errorTextBlock.Visibility = Visibility.Visible;
            }

            if (campoControl != null)
            {
                campoControl.BorderBrush = Recurso("Bad");
            }
        }

        private void LimpiarErrorCampo(TextBlock errorTextBlock, Control campoControl, Brush bordeOriginal)
        {
            if (errorTextBlock != null)
            {
                errorTextBlock.Text = string.Empty;
                errorTextBlock.Visibility = Visibility.Collapsed;
            }

            if (campoControl != null && bordeOriginal != null)
            {
                campoControl.BorderBrush = bordeOriginal;
            }
        }

        private void LimpiarErroresCampos()
        {
            LimpiarErrorCampo(txtErrorNombre, txtNombre, _bordeOriginalNombre);
            LimpiarErrorCampo(txtErrorPrecio, txtPrecio, _bordeOriginalPrecio);
            LimpiarErrorCampo(txtErrorFecha, datePickerPago, _bordeOriginalFecha);
            LimpiarErrorCampo(txtErrorMedioPago, cmbMedioPago, _bordeOriginalMedioPago);
        }

        private void LimpiarFormulario()
        {
            txtNombre.Text = string.Empty;
            txtPrecio.Text = string.Empty;
            cmbMedioPago.SelectedIndex = -1;
            // Sin permiso para cambiarla, la que el servidor acaba de aceptar es la del día.
            if (_puedeCambiarFecha) EstablecerFechaSeleccionadaInterna(DateTime.Today);
            LimpiarErroresCampos();
        }

        private void MostrarEstadoExito(string mensaje)
        {
            borderEstadoFormulario.Background = Recurso("OkBg");
            borderEstadoFormulario.BorderBrush = Recurso("Ok");
            txtEstadoFormulario.Foreground = Recurso("Ok");
            txtEstadoFormulario.Text = mensaje;
            borderEstadoFormulario.Visibility = Visibility.Visible;
        }

        private void MostrarEstadoError(string mensaje)
        {
            borderEstadoFormulario.Background = Recurso("BadBg");
            borderEstadoFormulario.BorderBrush = Recurso("Bad");
            txtEstadoFormulario.Foreground = Recurso("Bad");
            txtEstadoFormulario.Text = mensaje;
            borderEstadoFormulario.Visibility = Visibility.Visible;
        }

        private void OcultarEstadoFormulario()
        {
            if (txtEstadoFormulario != null)
            {
                txtEstadoFormulario.Text = string.Empty;
            }

            if (borderEstadoFormulario != null)
            {
                borderEstadoFormulario.Visibility = Visibility.Collapsed;
            }
        }

        private void txtNombre_TextChanged(object sender, TextChangedEventArgs e)
        {
            LimpiarErrorCampo(txtErrorNombre, txtNombre, _bordeOriginalNombre);
        }

        private void txtPrecio_TextChanged(object sender, TextChangedEventArgs e)
        {
            LimpiarErrorCampo(txtErrorPrecio, txtPrecio, _bordeOriginalPrecio);
        }

        private void cmbMedioPago_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            LimpiarErrorCampo(txtErrorMedioPago, cmbMedioPago, _bordeOriginalMedioPago);
        }

        private void datePickerPago_Loaded(object sender, RoutedEventArgs e)
        {
            ObtenerDatePickerTextBox();
            RestaurarTextoFechaInvalidaEnControl();
        }

        private void datePickerPagoTextBox_TextChanged(object sender, TextChangedEventArgs e)
        {
            if (_actualizandoFechaInternamente)
            {
                return;
            }

            _textoFechaInvalido = null;
            LimpiarErrorCampo(txtErrorFecha, datePickerPago, _bordeOriginalFecha);
        }

        private void datePickerPago_SelectedDateChanged(object sender, SelectionChangedEventArgs e)
        {
            if (_actualizandoFechaInternamente)
            {
                return;
            }

            _textoFechaInvalido = null;
            LimpiarErrorCampo(txtErrorFecha, datePickerPago, _bordeOriginalFecha);
        }

        private void datePickerPago_DateValidationError(object sender, DatePickerDateValidationErrorEventArgs e)
        {
            e.ThrowException = false;
            MarcarFechaInvalida(e.Text);
        }

        private void CargarVisitas(bool preservarConfirmacion)
        {
            try
            {
                DataTable dt = _cargarVisitasMes();

                if (dt != null)
                {
                    PrepararResumenPorDia(dt);
                    colMedioPago.Visibility = colOperador.Visibility = dt.Columns.Contains("medioPago") ? Visibility.Visible : Visibility.Collapsed;
                    dt.DefaultView.Sort = (visitasDataGrid.ItemsSource as DataView)?.Sort ?? "fecha DESC, id DESC";
                    FiltroTabla.Aplicar(dt.DefaultView, txtSearch.Text);

                    visitasDataGrid.ItemsSource = dt.DefaultView;
                    AgruparPorDia();
                }
                else
                {
                    MostrarEstadoError("No se pudieron cargar las visitas del mes actual.");
                }
            }
            catch (Exception ex)
            {
                if (preservarConfirmacion && borderEstadoFormulario.Visibility == Visibility.Visible)
                {
                    txtEstadoFormulario.Text = txtEstadoFormulario.Text +
                        Environment.NewLine +
                        "Aviso: la visita se guardó, pero no se pudo actualizar la tabla (" + ex.Message + ").";
                }
                else
                {
                    MostrarEstadoError("Error al cargar visitas: " + ex.Message);
                }
            }
        }

        // Precio rápido: $80, $50, $100 o "Otro" (limpia el campo para escribir un importe distinto).
        private void PrecioRapido_Click(object sender, RoutedEventArgs e)
        {
            Button boton = sender as Button;
            string importe = boton != null ? boton.Tag as string : null;
            txtPrecio.Text = string.IsNullOrEmpty(importe) ? string.Empty : importe;
            txtPrecio.Focus();
            txtPrecio.CaretIndex = txtPrecio.Text.Length;
        }

        // Columnas de apoyo para agrupar por día (con el total de cada día) y totales de hoy y del mes.
        private void PrepararResumenPorDia(DataTable dt)
        {
            if (!dt.Columns.Contains("fecha") || !dt.Columns.Contains("precio"))
            {
                return;
            }

            CultureInfo mexico = CultureInfo.GetCultureInfo("es-MX");
            DateTime hoy = DateTime.Today;
            Dictionary<DateTime, decimal> totalesPorDia = new Dictionary<DateTime, decimal>();
            decimal totalMes = 0m;

            foreach (DataRow fila in dt.Rows)
            {
                if (fila["fecha"] == DBNull.Value || fila["precio"] == DBNull.Value)
                {
                    continue;
                }

                DateTime dia = Convert.ToDateTime(fila["fecha"]).Date;
                // La columna SQL "precio" es DECIMAL(10,2): se lee con su tipo, sin convertir.
                decimal precio = (decimal)fila["precio"];
                decimal acumulado;
                totalesPorDia.TryGetValue(dia, out acumulado);
                totalesPorDia[dia] = acumulado + precio;
                totalMes += precio;
            }

            if (!dt.Columns.Contains("diaGrupo")) dt.Columns.Add("diaGrupo", typeof(string));
            if (!dt.Columns.Contains("totalDia")) dt.Columns.Add("totalDia", typeof(string));
            if (!dt.Columns.Contains("fechaTexto")) dt.Columns.Add("fechaTexto", typeof(string));

            foreach (DataRow fila in dt.Rows)
            {
                if (fila["fecha"] == DBNull.Value)
                {
                    continue;
                }

                DateTime fechaFila = Convert.ToDateTime(fila["fecha"]);
                DateTime dia = fechaFila.Date;
                string etiqueta = dia.ToString("dddd d 'de' MMMM", mexico);
                etiqueta = char.ToUpper(etiqueta[0], mexico) + etiqueta.Substring(1);
                if (dia == hoy) etiqueta = "Hoy · " + etiqueta;
                else if (dia == hoy.AddDays(-1)) etiqueta = "Ayer · " + etiqueta;

                fila["diaGrupo"] = etiqueta;
                fila["fechaTexto"] = FechaCobro.FormatearFechaOHora(fechaFila, mexico);
                decimal totalDelDia;
                totalesPorDia.TryGetValue(dia, out totalDelDia);
                fila["totalDia"] = totalDelDia.ToString("C2", mexico);
            }

            decimal totalHoy;
            totalesPorDia.TryGetValue(hoy, out totalHoy);
            TextBlock bloqueHoy = FindName("txtTotalHoy") as TextBlock;
            TextBlock bloqueMes = FindName("txtTotalMes") as TextBlock;
            if (bloqueHoy != null) bloqueHoy.Text = totalHoy.ToString("C2", mexico);
            if (bloqueMes != null) bloqueMes.Text = totalMes.ToString("C2", mexico);
        }

        private void AgruparPorDia()
        {
            DataView vista = visitasDataGrid.ItemsSource as DataView;
            if (vista == null || !vista.Table.Columns.Contains("diaGrupo"))
            {
                return;
            }

            visitasDataGrid.Items.GroupDescriptions.Clear();
            visitasDataGrid.Items.GroupDescriptions.Add(new PropertyGroupDescription("diaGrupo"));
        }

        private void visitasDataGrid_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
        }
        private void txtSearch_TextChanged(object sender, TextChangedEventArgs e)
        {
            FiltroTabla.Aplicar(visitasDataGrid?.ItemsSource as DataView, ((TextBox)sender).Text);
        }
    }
}
