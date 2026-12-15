using System;
using System.Diagnostics;
using System.Drawing;
using System.Windows.Forms;
using BiometricApp;
using DPUruNet;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;

namespace Sistema_Gimnasio
{
    public partial class FormAgregar : Form
    {
        private static readonly Color ColorCampoNormal = Color.White;
        private static readonly Color ColorCampoError = Color.FromArgb(254, 242, 242);
        private static readonly Color ColorBannerErrorFondo = Color.FromArgb(254, 242, 242);
        private static readonly Color ColorBannerErrorTexto = Color.FromArgb(153, 27, 27);
        private static readonly Color ColorBannerExitoFondo = Color.FromArgb(240, 253, 244);
        private static readonly Color ColorBannerExitoTexto = Color.FromArgb(22, 101, 52);

        private frmDBEnrollment Huella;
        private bool mostrarEnUnaSolaPagina = false;
        private readonly Func<IRepositorioMiembros> _repositorioFactory;
        private MiembrosRegistroServicio _servicioRegistro;
        private bool _validacionMostrada;
        private bool _guardandoEnCurso;

        public FormAgregar()
            : this(() => new Miembro_Conexion())
        {
        }

        internal FormAgregar(IRepositorioMiembros repositorio)
            : this(() => repositorio)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }
        }

        private FormAgregar(Func<IRepositorioMiembros> repositorioFactory)
        {
            _repositorioFactory = repositorioFactory ?? throw new ArgumentNullException(nameof(repositorioFactory));

            InitializeComponent();
            RegistroFormulariosAbiertos.Registrar(this);

            NombreText.TextChanged += (s, e) => ValidarCampoNombreEnVivo();
            TelefonoText.TextChanged += (s, e) => ValidarCampoTelefonoEnVivo();
            DireccionText.TextChanged += (s, e) => ValidarCampoDireccionEnVivo();
            EdadText.TextChanged += (s, e) => ValidarCampoEdadEnVivo();

            NombreText.Leave += (s, e) => ValidarCampoAlSalir(NombreText, ValidarCampoNombreEnVivo);
            TelefonoText.Leave += (s, e) => ValidarCampoAlSalir(TelefonoText, ValidarCampoTelefonoEnVivo);
            DireccionText.Leave += (s, e) => ValidarCampoAlSalir(DireccionText, ValidarCampoDireccionEnVivo);
            EdadText.Leave += (s, e) => ValidarCampoAlSalir(EdadText, ValidarCampoEdadEnVivo);

            AceptarBut.Enabled = true;
            ContinuarBut.Enabled = true;
            ReintentarBut.Visible = false;
            panelEstadoGuardado.Visible = false;

            this.FormClosing += (s, e) => LimpiarControlHuella();
        }

        private MiembrosRegistroServicio ObtenerServicioRegistro()
        {
            if (_servicioRegistro == null)
            {
                _servicioRegistro = new MiembrosRegistroServicio(_repositorioFactory());
            }

            return _servicioRegistro;
        }

        private void ValidarCampoAlSalir(TextBox campo, Action accionValidacion)
        {
            if (_validacionMostrada || !string.IsNullOrWhiteSpace(campo.Text))
            {
                accionValidacion();
            }
        }

        private void ValidarCampoNombreEnVivo()
        {
            if (!_validacionMostrada && NombreText.Text.Trim().Length <= MiembrosValidador.NombreLongitudMaxima)
            {
                return;
            }

            string nombreLimpio;
            string error = MiembrosValidador.ValidarNombre(NombreText.Text, out nombreLimpio);
            MostrarErrorCampo(NombreText, lblErrorNombre, error);
            ActualizarResumenDatosSiAplica();
        }

        private void ValidarCampoTelefonoEnVivo()
        {
            if (!_validacionMostrada && TelefonoText.Text.Trim().Length <= MiembrosValidador.TelefonoLongitudMaxima)
            {
                return;
            }

            string telefonoLimpio;
            string error = MiembrosValidador.ValidarTelefono(TelefonoText.Text, out telefonoLimpio);
            MostrarErrorCampo(TelefonoText, lblErrorTelefono, error);
            ActualizarResumenDatosSiAplica();
        }

        private void ValidarCampoDireccionEnVivo()
        {
            if (!_validacionMostrada && DireccionText.Text.Trim().Length <= MiembrosValidador.DireccionLongitudMaxima)
            {
                return;
            }

            string direccionLimpia;
            string error = MiembrosValidador.ValidarDireccion(DireccionText.Text, out direccionLimpia);
            MostrarErrorCampo(DireccionText, lblErrorDireccion, error);
            ActualizarResumenDatosSiAplica();
        }

        private void ValidarCampoEdadEnVivo()
        {
            if (!_validacionMostrada && string.IsNullOrEmpty(EdadText.Text))
            {
                MostrarErrorCampo(EdadText, lblErrorEdad, null);
                return;
            }

            int edadValidada;
            string error = MiembrosValidador.ValidarEdad(EdadText.Text, out edadValidada);
            MostrarErrorCampo(EdadText, lblErrorEdad, error);
            ActualizarResumenDatosSiAplica();
        }

        private void ActualizarResumenDatosSiAplica()
        {
            if (!_validacionMostrada)
            {
                return;
            }

            MiembrosValidacionResultado resultado = MiembrosValidador.ValidarDatosPersonales(
                NombreText.Text,
                TelefonoText.Text,
                DireccionText.Text,
                EdadText.Text);

            if (resultado.EsValido)
            {
                lblEstadoDatos.Text = string.Empty;
                lblEstadoDatos.Visible = false;
            }
        }

        private MiembrosValidacionResultado ValidarYMostrarErrores()
        {
            _validacionMostrada = true;

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarDatosPersonales(
                NombreText.Text,
                TelefonoText.Text,
                DireccionText.Text,
                EdadText.Text);

            AplicarErroresValidacion(validacion);
            return validacion;
        }

        private void AplicarErroresValidacion(MiembrosValidacionResultado validacion)
        {
            MostrarErrorCampo(NombreText, lblErrorNombre, validacion.ErrorNombre);
            MostrarErrorCampo(TelefonoText, lblErrorTelefono, validacion.ErrorTelefono);
            MostrarErrorCampo(DireccionText, lblErrorDireccion, validacion.ErrorDireccion);
            MostrarErrorCampo(EdadText, lblErrorEdad, validacion.ErrorEdad);

            if (validacion.EsValido)
            {
                lblEstadoDatos.Text = string.Empty;
                lblEstadoDatos.Visible = false;
            }
            else
            {
                lblEstadoDatos.Text = "Revisa los campos marcados antes de continuar.";
                lblEstadoDatos.Visible = true;
            }
        }

        private void MostrarErrorCampo(TextBox campo, Label etiquetaError, string mensajeError)
        {
            bool tieneError = !string.IsNullOrWhiteSpace(mensajeError);
            etiquetaError.Text = tieneError ? mensajeError : string.Empty;
            etiquetaError.Visible = tieneError;
            campo.BackColor = tieneError ? ColorCampoError : ColorCampoNormal;
        }

        private void EnfocarPrimerCampoInvalido(MiembrosValidacionResultado validacion)
        {
            if (!string.IsNullOrWhiteSpace(validacion.ErrorNombre))
            {
                NombreText.Focus();
            }
            else if (!string.IsNullOrWhiteSpace(validacion.ErrorTelefono))
            {
                TelefonoText.Focus();
            }
            else if (!string.IsNullOrWhiteSpace(validacion.ErrorDireccion))
            {
                DireccionText.Focus();
            }
            else if (!string.IsNullOrWhiteSpace(validacion.ErrorEdad))
            {
                EdadText.Focus();
            }
        }

        private void MostrarPanelDatosPersonales()
        {
            if (mostrarEnUnaSolaPagina)
            {
                return;
            }

            panelDatosper.Size = new Size(1214, 446);
            panelDatosper.Location = new Point(16, 63);
            panelDatosper.Visible = true;
            panelDatosper.SendToBack();

            panelBiometrico.Size = new Size(1214, 56);
            panelBiometrico.Location = new Point(16, 515);
            panelBiometrico.Visible = true;
            panelBiometrico.BringToFront();

            // Si se regresa a datos personales, pausar la captura del lector
            FingerprintManager.Instance.Detener();
        }

        private void MostrarBannerEstado(string mensaje, bool esError, bool mostrarReintento)
        {
            lblEstadoGuardado.Text = mensaje;
            lblEstadoGuardado.ForeColor = esError ? ColorBannerErrorTexto : ColorBannerExitoTexto;
            panelEstadoGuardado.BackColor = esError ? ColorBannerErrorFondo : ColorBannerExitoFondo;
            panelEstadoGuardado.Visible = !string.IsNullOrWhiteSpace(mensaje);
            ReintentarBut.Visible = mostrarReintento;
            ReintentarBut.Enabled = mostrarReintento;
        }

        public void ToggleWindowState()
        {
            AceptarBut.Visible = false;
        }

        private void button2_Click(object sender, EventArgs e)
        {
            MostrarPanelDatosPersonales();
        }

        private void AceptarBut_Click(object sender, EventArgs e)
        {
            IntentarGuardarSocio();
        }

        private void RecapturarHuellaBut_Click(object sender, EventArgs e)
        {
            RecapturarHuella();
        }

        /// <summary>
        /// Descarta la plantilla biométrica en memoria y reinicia el enrolamiento sin cerrar el alta
        /// ni perder los datos personales capturados.
        /// </summary>
        internal void RecapturarHuella()
        {
            if (_guardandoEnCurso)
            {
                return;
            }

            if (_servicioRegistro != null && _servicioRegistro.AltaConfirmada)
            {
                return;
            }

            if (Huella == null || Huella.IsDisposed)
            {
                Huella = new frmDBEnrollment();
                AbrirFormularioEnPanel(Huella);
            }
            else
            {
                AbrirFormularioEnPanel(Huella);
                Huella.ReiniciarEnrolamiento();
            }

            MostrarBannerEstado(string.Empty, false, false);
        }

        private void ReintentarBut_Click(object sender, EventArgs e)
        {
            IntentarGuardarSocio();
        }

        private void IntentarGuardarSocio()
        {
            if (_guardandoEnCurso)
            {
                return;
            }

            if (_servicioRegistro != null && _servicioRegistro.AltaConfirmada)
            {
                return;
            }

            MiembrosValidacionResultado validacionPrevia = ValidarYMostrarErrores();
            if (!validacionPrevia.EsValido)
            {
                MostrarPanelDatosPersonales();
                EnfocarPrimerCampoInvalido(validacionPrevia);
                return;
            }

            _guardandoEnCurso = true;
            AceptarBut.Enabled = false;
            RecapturarHuellaBut.Enabled = false;
            ReintentarBut.Enabled = false;

            try
            {
                string templateHuellaXml = null;
                if (Huella != null && Huella.TemplateHuellaFinal != null)
                {
                    templateHuellaXml = Fmd.SerializeXml(Huella.TemplateHuellaFinal);
                }

                MiembrosRegistroServicio servicio = ObtenerServicioRegistro();
                MiembroGuardadoResultado resultado = servicio.RegistrarAlta(
                    NombreText.Text,
                    TelefonoText.Text,
                    DireccionText.Text,
                    EdadText.Text,
                    templateHuellaXml);

                if (resultado.YaConfirmado)
                {
                    return;
                }

                if (!resultado.Exito)
                {
                    if (resultado.Validacion != null && !resultado.Validacion.EsValido)
                    {
                        AplicarErroresValidacion(resultado.Validacion);
                        MostrarPanelDatosPersonales();
                        EnfocarPrimerCampoInvalido(resultado.Validacion);
                        return;
                    }

                    // Fallo de SQL: conservar campos y plantilla en memoria y habilitar reintento explícito
                    MostrarBannerEstado(resultado.ErrorPersistencia, true, resultado.PermitirReintento);
                    if (ReintentarBut.Visible)
                    {
                        ReintentarBut.Focus();
                    }
                    return;
                }

                // Invalidar caché biométrica para que el nuevo miembro sea reconocido inmediatamente
                BiometricCache.Invalidar();
                LimpiarControlHuella();

                MostrarBannerEstado(resultado.MensajeConfirmacion, false, false);
                MessageBox.Show(
                    resultado.MensajeConfirmacion,
                    "Registro confirmado",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);

                this.DialogResult = DialogResult.OK;
                this.Close();
            }
            catch (Exception ex)
            {
                string mensaje = MiembrosRegistroServicio.MensajeFalloConfirmacionAlta + " Detalle: " + ex.Message;
                MostrarBannerEstado(mensaje, true, true);
                ReintentarBut.Focus();
            }
            finally
            {
                _guardandoEnCurso = false;
                bool altaConfirmada = _servicioRegistro != null && _servicioRegistro.AltaConfirmada;
                AceptarBut.Enabled = !altaConfirmada;
                RecapturarHuellaBut.Enabled = !altaConfirmada;
                if (!altaConfirmada && ReintentarBut.Visible)
                {
                    ReintentarBut.Enabled = true;
                }
            }
        }

        private void ContinuarBut_Click(object sender, EventArgs e)
        {
            MiembrosValidacionResultado validacion = ValidarYMostrarErrores();
            if (!validacion.EsValido)
            {
                EnfocarPrimerCampoInvalido(validacion);
                return;
            }

            if (mostrarEnUnaSolaPagina)
            {
                return;
            }

            panelDatosper.Size = new Size(1214, 56);
            panelDatosper.Location = new Point(16, 63);
            panelDatosper.Visible = true;
            panelDatosper.SendToBack();

            panelBiometrico.Size = new Size(1214, 446);
            panelBiometrico.Location = new Point(16, 124);
            panelBiometrico.Visible = true;
            panelBiometrico.BringToFront();

            if (Huella == null || Huella.IsDisposed)
            {
                Huella = new frmDBEnrollment();
                AbrirFormularioEnPanel(Huella);
            }
            else
            {
                AbrirFormularioEnPanel(Huella);
                if (Huella.TemplateHuellaFinal == null)
                {
                    Huella.ReiniciarEnrolamiento();
                }
            }
        }

        private void AbrirFormularioEnPanel(Form formulario)
        {
            panelContenedor.Controls.Clear();
            formulario.TopLevel = false;
            formulario.Dock = DockStyle.Fill;
            panelContenedor.Controls.Add(formulario);
            panelContenedor.Tag = formulario;
            formulario.Show();
        }

        private void NombreText_TextChanged(object sender, EventArgs e)
        {
        }

        private void FormAgregar_Load_1(object sender, EventArgs e)
        {
        }

        private void panelDatosper_Paint(object sender, PaintEventArgs e)
        {
        }

        private void closeButton_Click(object sender, EventArgs e)
        {
            LimpiarControlHuella();
            this.Close();
        }

        private void LimpiarControlHuella()
        {
            try
            {
                if (Huella != null)
                {
                    if (!Huella.IsDisposed)
                    {
                        Huella.Close();
                        Huella.Dispose();
                    }
                    Huella = null;
                }
            }
            catch (Exception ex)
            {
                Debug.WriteLine("Error al limpiar control de huella: " + ex.Message);
            }
        }

        private void panel1_Paint(object sender, PaintEventArgs e)
        {
        }

        private void NombreText_TextChanged_1(object sender, EventArgs e)
        {
        }
    }
}
