using System;
using System.Data;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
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
        private bool _fechaTextoInvalido;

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

            datePickerPago.SelectedDate = DateTime.Today;
            _fechaTextoInvalido = false;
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
            finally
            {
                regPagoButton.IsEnabled = true;
            }

            if (!resultado.Validacion.EsValido)
            {
                MostrarErroresValidacion(resultado.Validacion);
                return;
            }

            if (!resultado.Exito)
            {
                // Conservar los datos ingresados en el formulario para revisión y reintento.
                MostrarEstadoError(resultado.ErrorPersistencia);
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
            string textoFecha = (datePickerPago.Text ?? string.Empty).Trim();

            if (string.IsNullOrEmpty(textoFecha))
            {
                if (datePickerPago.IsLoaded || !datePickerPago.SelectedDate.HasValue)
                {
                    _fechaTextoInvalido = false;
                    fechaSeleccionada = null;
                    fechaTextoInvalido = false;
                    return;
                }

                _fechaTextoInvalido = false;
                fechaSeleccionada = datePickerPago.SelectedDate.Value.Date;
                fechaTextoInvalido = false;
                return;
            }

            if (!_fechaTextoInvalido && datePickerPago.SelectedDate.HasValue)
            {
                fechaSeleccionada = datePickerPago.SelectedDate.Value.Date;
                fechaTextoInvalido = false;
                return;
            }

            DateTime fechaParseada;
            if (IntentarParsearFechaTexto(textoFecha, out fechaParseada))
            {
                _fechaTextoInvalido = false;
                fechaSeleccionada = fechaParseada.Date;
                fechaTextoInvalido = false;
                return;
            }

            _fechaTextoInvalido = true;
            fechaSeleccionada = null;
            fechaTextoInvalido = true;
        }

        private static bool IntentarParsearFechaTexto(string textoFecha, out DateTime fecha)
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

            if (DateTime.TryParse(textoFecha, CultureInfo.CurrentCulture, DateTimeStyles.None, out fecha))
            {
                return true;
            }

            return DateTime.TryParse(textoFecha, VisitasValidador.CulturaGimnasio, DateTimeStyles.None, out fecha);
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
            datePickerPago.SelectedDate = DateTime.Today;
            _fechaTextoInvalido = false;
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

        private void datePickerPago_SelectedDateChanged(object sender, SelectionChangedEventArgs e)
        {
            _fechaTextoInvalido = false;
            LimpiarErrorCampo(txtErrorFecha, datePickerPago, _bordeOriginalFecha);
        }

        private void datePickerPago_DateValidationError(object sender, DatePickerDateValidationErrorEventArgs e)
        {
            _fechaTextoInvalido = true;
            e.ThrowException = false;
            MostrarErrorCampo(
                txtErrorFecha,
                "La fecha ingresada no es válida. Usa el formato " + VisitasValidador.FormatoFecha + ".",
                datePickerPago);
        }

        private void CargarVisitas(bool preservarConfirmacion)
        {
            try
            {
                DataTable dt = _cargarVisitasMes();

                if (dt != null)
                {
                    visitasDataGrid.ItemsSource = null;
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
    }
}
