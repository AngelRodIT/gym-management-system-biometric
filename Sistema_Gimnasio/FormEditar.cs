using System;
using System.Data;
using System.Drawing;
using System.Globalization;
using System.Windows.Forms;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;

namespace Sistema_Gimnasio
{
    public partial class FormEditar : Form
    {
        private static readonly Color ColorCampoNormal = Color.White;
        private static readonly Color ColorCampoError = Color.FromArgb(254, 242, 242);
        private static readonly Color ColorBannerErrorFondo = Color.FromArgb(254, 242, 242);
        private static readonly Color ColorBannerErrorTexto = Color.FromArgb(153, 27, 27);
        private static readonly Color ColorBannerExitoFondo = Color.FromArgb(240, 253, 244);
        private static readonly Color ColorBannerExitoTexto = Color.FromArgb(22, 101, 52);

        private readonly long _idUsuario;
        private readonly Func<IRepositorioMiembros> _repositorioFactory;
        private MiembrosRegistroServicio _servicioRegistro;
        private MiembroDatosOriginales _datosOriginales;
        private bool _validacionMostrada;
        private bool _cargandoDatos;
        private bool _datosCargados;
        private bool _guardandoEnCurso;

        public FormEditar(long idUsuario)
            : this(idUsuario, () => new Miembro_Conexion(), true)
        {
        }

        internal FormEditar(long idUsuario, IRepositorioMiembros repositorio, bool cargarAlIniciar = false)
            : this(idUsuario, () => repositorio, cargarAlIniciar)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }
        }

        private FormEditar(long idUsuario, Func<IRepositorioMiembros> repositorioFactory, bool cargarAlIniciar)
        {
            _idUsuario = idUsuario;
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

            if (cargarAlIniciar)
            {
                CargarDatosUsuario(_idUsuario);
            }
            else
            {
                _datosCargados = true;
            }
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
            if (_cargandoDatos)
            {
                return;
            }

            if (_validacionMostrada || !string.IsNullOrWhiteSpace(campo.Text))
            {
                accionValidacion();
            }
        }

        private void ValidarCampoNombreEnVivo()
        {
            if (_cargandoDatos)
            {
                return;
            }

            if (_datosOriginales != null && !MiembrosValidador.EsCampoModificado(NombreText.Text, _datosOriginales.Nombre))
            {
                MostrarErrorCampo(NombreText, lblErrorNombre, null);
                return;
            }

            if (!_validacionMostrada && NombreText.Text.Trim().Length <= MiembrosValidador.NombreLongitudMaxima)
            {
                return;
            }

            string nombreLimpio;
            string error = MiembrosValidador.ValidarNombre(NombreText.Text, out nombreLimpio);
            MostrarErrorCampo(NombreText, lblErrorNombre, error);
        }

        private void ValidarCampoTelefonoEnVivo()
        {
            if (_cargandoDatos)
            {
                return;
            }

            if (_datosOriginales != null && !MiembrosValidador.EsCampoModificado(TelefonoText.Text, _datosOriginales.Telefono))
            {
                MostrarErrorCampo(TelefonoText, lblErrorTelefono, null);
                return;
            }

            if (!_validacionMostrada && TelefonoText.Text.Trim().Length <= MiembrosValidador.TelefonoLongitudMaxima)
            {
                return;
            }

            string telefonoLimpio;
            string error = MiembrosValidador.ValidarTelefono(TelefonoText.Text, out telefonoLimpio);
            MostrarErrorCampo(TelefonoText, lblErrorTelefono, error);
        }

        private void ValidarCampoDireccionEnVivo()
        {
            if (_cargandoDatos)
            {
                return;
            }

            if (_datosOriginales != null && !MiembrosValidador.EsCampoModificado(DireccionText.Text, _datosOriginales.Direccion))
            {
                MostrarErrorCampo(DireccionText, lblErrorDireccion, null);
                return;
            }

            if (!_validacionMostrada && DireccionText.Text.Trim().Length <= MiembrosValidador.DireccionLongitudMaxima)
            {
                return;
            }

            string direccionLimpia;
            string error = MiembrosValidador.ValidarDireccion(DireccionText.Text, out direccionLimpia);
            MostrarErrorCampo(DireccionText, lblErrorDireccion, error);
        }

        private void ValidarCampoEdadEnVivo()
        {
            if (_cargandoDatos)
            {
                return;
            }

            if (_datosOriginales != null && !MiembrosValidador.EsCampoModificado(EdadText.Text, _datosOriginales.EdadTexto))
            {
                MostrarErrorCampo(EdadText, lblErrorEdad, null);
                return;
            }

            if (!_validacionMostrada && string.IsNullOrEmpty(EdadText.Text))
            {
                MostrarErrorCampo(EdadText, lblErrorEdad, null);
                return;
            }

            int edadValidada;
            string error = MiembrosValidador.ValidarEdad(EdadText.Text, out edadValidada);
            MostrarErrorCampo(EdadText, lblErrorEdad, error);
        }

        private MiembrosValidacionResultado ValidarYMostrarErrores()
        {
            _validacionMostrada = true;

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarDatosEdicion(
                NombreText.Text,
                TelefonoText.Text,
                DireccionText.Text,
                EdadText.Text,
                _datosOriginales);

            AplicarErroresValidacion(validacion);
            return validacion;
        }

        private void AplicarErroresValidacion(MiembrosValidacionResultado validacion)
        {
            MostrarErrorCampo(NombreText, lblErrorNombre, validacion.ErrorNombre);
            MostrarErrorCampo(TelefonoText, lblErrorTelefono, validacion.ErrorTelefono);
            MostrarErrorCampo(DireccionText, lblErrorDireccion, validacion.ErrorDireccion);
            MostrarErrorCampo(EdadText, lblErrorEdad, validacion.ErrorEdad);

            if (!string.IsNullOrWhiteSpace(validacion.ErrorGeneral))
            {
                MostrarBannerEstado(validacion.ErrorGeneral, true, false);
            }
            else if (validacion.EsValido)
            {
                OcultarBannerEstado();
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

        private void MostrarBannerEstado(string mensaje, bool esError, bool mostrarReintento)
        {
            lblEstadoGuardado.Text = mensaje;
            lblEstadoGuardado.ForeColor = esError ? ColorBannerErrorTexto : ColorBannerExitoTexto;
            panelEstadoGuardado.BackColor = esError ? ColorBannerErrorFondo : ColorBannerExitoFondo;
            panelEstadoGuardado.Visible = !string.IsNullOrWhiteSpace(mensaje);
            ReintentarBut.Visible = mostrarReintento;
            ReintentarBut.Enabled = mostrarReintento;
        }

        private void OcultarBannerEstado()
        {
            lblEstadoGuardado.Text = string.Empty;
            panelEstadoGuardado.Visible = false;
            ReintentarBut.Visible = false;
            ReintentarBut.Enabled = false;
        }

        private void ContinuarBut_Click(object sender, EventArgs e)
        {
            IntentarGuardarCambios();
        }

        private void ReintentarBut_Click(object sender, EventArgs e)
        {
            if (!_datosCargados)
            {
                CargarDatosUsuario(_idUsuario);
                return;
            }

            IntentarGuardarCambios();
        }

        private void IntentarGuardarCambios()
        {
            if (_guardandoEnCurso)
            {
                return;
            }

            if (!_datosCargados)
            {
                MostrarBannerEstado(
                    "Los datos del socio no se pudieron cargar. Pulsa Reintentar para volver a consultar SQL Server.",
                    true,
                    true);
                ReintentarBut.Focus();
                return;
            }

            MiembrosValidacionResultado validacionPrevia = ValidarYMostrarErrores();
            if (!validacionPrevia.EsValido)
            {
                MostrarBannerEstado("Revisa los campos marcados antes de guardar los cambios.", true, false);
                EnfocarPrimerCampoInvalido(validacionPrevia);
                return;
            }

            long sesion = SesionOperador.Generacion;
            _guardandoEnCurso = true;
            ContinuarBut.Enabled = false;
            ReintentarBut.Enabled = false;

            try
            {
                MiembrosRegistroServicio servicio = ObtenerServicioRegistro();
                MiembroGuardadoResultado resultado = servicio.GuardarEdicion(
                    _idUsuario,
                    NombreText.Text,
                    TelefonoText.Text,
                    DireccionText.Text,
                    EdadText.Text,
                    _datosOriginales,
                    sesion);

                if (!resultado.Exito)
                {
                    if (resultado.Validacion != null && !resultado.Validacion.EsValido)
                    {
                        AplicarErroresValidacion(resultado.Validacion);
                        EnfocarPrimerCampoInvalido(resultado.Validacion);
                        return;
                    }

                    // Fallo de SQL: conservar los cambios en pantalla y ofrecer reintento explícito
                    MostrarBannerEstado(resultado.ErrorPersistencia, true, resultado.PermitirReintento);
                    if (ReintentarBut.Visible)
                    {
                        ReintentarBut.Focus();
                    }
                    return;
                }

                if (resultado.PersistenciaEjecutada)
                {
                    BiometricApp.BiometricCache.Invalidar();
                }
                MostrarBannerEstado(resultado.MensajeConfirmacion, false, false);

                MessageBox.Show(
                    resultado.MensajeConfirmacion,
                    "Actualización confirmada",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);

                this.DialogResult = DialogResult.OK;
                this.Close();
            }
            catch (AutorizacionException ex)
            {
                MostrarBannerEstado(MiembrosRegistroServicio.MensajeNoGuardado(ex, sesion), true, false);
            }
            catch (EsquemaIncompletoException ex)
            {
                MostrarBannerEstado(ex.Message, true, false);
            }
            catch (Exception ex)
            {
                string mensaje = "No se pudieron guardar los cambios del socio. " +
                    "Tus datos permanecen intactos; revisa la conexión y pulsa Reintentar. Detalle: " + ex.Message;
                MostrarBannerEstado(mensaje, true, true);
                ReintentarBut.Focus();
            }
            finally
            {
                _guardandoEnCurso = false;
                ContinuarBut.Enabled = _datosCargados;
                if (ReintentarBut.Visible)
                {
                    ReintentarBut.Enabled = true;
                }
            }
        }

        private void CargarDatosUsuario(long idUsuario)
        {
            _cargandoDatos = true;
            try
            {
                Miembro_Conexion conexion = new Miembro_Conexion();
                DataTable dt = conexion.ObtenerUsuarioPorId(idUsuario);

                if (dt.Rows.Count > 0)
                {
                    DataRow row = dt.Rows[0];
                    string nombreCargado = row["nombre"] == DBNull.Value ? string.Empty : row["nombre"].ToString();
                    string edadTextoCargada = row["edad"] == DBNull.Value ? string.Empty : row["edad"].ToString();
                    bool direccionEraNull = row["direccion"] == DBNull.Value;
                    string direccionCargada = direccionEraNull ? string.Empty : row["direccion"].ToString();
                    bool telefonoEraNull = row["telefono"] == DBNull.Value;
                    string telefonoCargado = telefonoEraNull ? string.Empty : row["telefono"].ToString();

                    int edadNumerica;
                    int? edadOriginal = (!string.IsNullOrWhiteSpace(edadTextoCargada) &&
                        int.TryParse(edadTextoCargada.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out edadNumerica))
                        ? (int?)edadNumerica
                        : null;

                    _datosOriginales = new MiembroDatosOriginales(
                        nombreCargado,
                        telefonoCargado,
                        direccionCargada,
                        edadTextoCargada,
                        edadOriginal,
                        telefonoEraNull,
                        direccionEraNull);

                    NombreText.Text = nombreCargado;
                    EdadText.Text = edadTextoCargada;
                    DireccionText.Text = direccionCargada;
                    TelefonoText.Text = telefonoCargado;
                    _datosCargados = true;
                    ContinuarBut.Enabled = true;
                    OcultarBannerEstado();
                }
                else
                {
                    _datosCargados = false;
                    ContinuarBut.Enabled = false;
                    MostrarBannerEstado("Socio no encontrado en la base de datos.", true, false);
                }
            }
            catch (Exception ex)
            {
                _datosCargados = false;
                ContinuarBut.Enabled = false;
                MostrarBannerEstado(
                    "Error al cargar los datos del socio desde SQL Server. Pulsa Reintentar. Detalle: " + ex.Message,
                    true,
                    true);
            }
            finally
            {
                _cargandoDatos = false;
            }
        }
    }
}
