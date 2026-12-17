using System;
using System.Data;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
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
        private static readonly Brush BordeErrorBrush = CrearBrushCongelado(198, 40, 40);
        private static readonly Brush FondoErrorBrush = CrearBrushCongelado(253, 237, 237);
        private static readonly Brush TextoErrorBrush = CrearBrushCongelado(138, 28, 28);

        private static readonly Brush BordeExitoBrush = CrearBrushCongelado(46, 125, 50);
        private static readonly Brush FondoExitoBrush = CrearBrushCongelado(232, 245, 233);
        private static readonly Brush TextoExitoBrush = CrearBrushCongelado(27, 94, 32);

        private VisitasCobroServicio _servicioVisitas;
        private Func<DataTable> _cargarVisitasMes;
        private DatePickerTextBox _datePickerTextBox;
        private string _textoFechaInvalido;
        private bool _actualizandoFechaInternamente;

        private Brush _bordeOriginalNombre;
        private Brush _bordeOriginalPrecio;
        private Brush _bordeOriginalFecha;

        public VisitasView()
        {
            InitializeComponent();
            InicializarControles();

            try
            {
                Visitas_conexion conexion = new Visitas_conexion();
                _servicioVisitas = new VisitasCobroServicio(conexion);
                _cargarVisitasMes = conexion.ObtenerVisitasDelMesActual;
            }
            catch (Exception ex)
            {
                MostrarEstadoError("Error al inicializar la conexión de visitas: " + ex.Message);
            }

            if (_cargarVisitasMes != null)
            {
                CargarVisitas(false);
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
            _cargarVisitasMes = cargarVisitasMes;

            if (_cargarVisitasMes != null)
            {
                CargarVisitas(false);
            }
        }

        private static Brush CrearBrushCongelado(byte r, byte g, byte b)
        {
            SolidColorBrush brush = new SolidColorBrush(Color.FromRgb(r, g, b));
            brush.Freeze();
            return brush;
        }

        private void InicializarControles()
        {
            _bordeOriginalNombre = txtNombre.BorderBrush;
            _bordeOriginalPrecio = txtPrecio.BorderBrush;
            _bordeOriginalFecha = datePickerPago.BorderBrush;

            datePickerPago.Loaded += datePickerPago_Loaded;
            EstablecerFechaSeleccionadaInterna(DateTime.Today);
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
                    Visitas_conexion conexion = new Visitas_conexion();
                    _servicioVisitas = new VisitasCobroServicio(conexion);
                    _cargarVisitasMes = conexion.ObtenerVisitasDelMesActual;
                }
                catch (Exception ex)
                {
                    MostrarEstadoError(
                        "No se pudo conectar con SQL Server. Los datos del formulario se conservaron para revisión. Detalle: " +
                        ex.Message);
                    return;
                }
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
                campoControl.BorderBrush = BordeErrorBrush;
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
        }

        private void LimpiarFormulario()
        {
            txtNombre.Text = string.Empty;
            txtPrecio.Text = string.Empty;
            EstablecerFechaSeleccionadaInterna(DateTime.Today);
            LimpiarErroresCampos();
        }

        private void MostrarEstadoExito(string mensaje)
        {
            borderEstadoFormulario.Background = FondoExitoBrush;
            borderEstadoFormulario.BorderBrush = BordeExitoBrush;
            txtEstadoFormulario.Foreground = TextoExitoBrush;
            txtEstadoFormulario.Text = mensaje;
            borderEstadoFormulario.Visibility = Visibility.Visible;
        }

        private void MostrarEstadoError(string mensaje)
        {
            borderEstadoFormulario.Background = FondoErrorBrush;
            borderEstadoFormulario.BorderBrush = BordeErrorBrush;
            txtEstadoFormulario.Foreground = TextoErrorBrush;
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
                    dt.DefaultView.Sort = (visitasDataGrid.ItemsSource as DataView)?.Sort ?? "id DESC";
                    FiltroTabla.Aplicar(dt.DefaultView, txtSearch.Text);

                    visitasDataGrid.ItemsSource = dt.DefaultView;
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

        private void visitasDataGrid_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
        }
        private void txtSearch_TextChanged(object sender, TextChangedEventArgs e)
        {
            FiltroTabla.Aplicar(visitasDataGrid?.ItemsSource as DataView, ((TextBox)sender).Text);
        }
    }
}
