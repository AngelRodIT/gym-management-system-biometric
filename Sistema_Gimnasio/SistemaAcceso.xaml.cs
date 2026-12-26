using BiometricApp;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;
using System;
using System.Globalization;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static BiometricApp.UCVerifyFingerprint;

namespace Sistema_Gimnasio
{
    public partial class SistemaAcceso : Window
    {
        private const int SegundosVisibleDecision = 8;

        private UCVerifyFingerprint verificador;
        private ServicioExcepcionesAcceso _servicioExcepciones;
        private ServicioAsistencia _servicioAsistencia;
        private const string FormatoFechaHora = "dd/MM/yyyy HH:mm";

        // Cada lectura (huella, manual o fallo de identificación) recibe un número; solo la última se publica. También recuerda el turno del
        // lector, para que una lectura pedida antes de un alta no sustituya una entrada decidida después.
        private readonly CoordinadorSolicitudesAcceso _coordinadorSolicitudes = new CoordinadorSolicitudesAcceso(() => FingerprintManager.Instance.Turno);
        private readonly DespachadorLecturasAcceso _despachadorLecturas;

        public SistemaAcceso()
        {
            // Lanza AutorizacionException sin permiso; si SQL no responde al revalidar al operador,
            // la vista se abre en modo contingencia (DatosNoDisponibles) en lugar de propagar la excepción.
            DecisionAcceso aperturaNoDisponible = ServicioAsistencia.ComprobarAperturaVistaAcceso();
            _despachadorLecturas = new DespachadorLecturasAcceso(
                _coordinadorSolicitudes,
                () => Dispatcher,
                () => this.IsLoaded,
                (solicitud, idMiembro, turno) =>
                {
                    // La huella solo identifica al socio. Nombre, plan y vigencia de la caché biométrica pueden estar
                    // desfasados: la decisión se toma con los datos vigentes de SQL en ServicioAsistencia.
                    // Si se abre un alta antes de que se confirme, no se registra: el turno se comprueba justo antes del COMMIT.
                    MostrarConsultando("Huella reconocida. Verificando vigencia…");
                    EjecutarAccesoConSolicitud(solicitud, () => ObtenerServicioAsistencia().RegistrarPorHuella(idMiembro, () => FingerprintManager.Instance.SigueEnRecepcion(turno)), idMiembro, OrigenAsistencia.Huella, null);
                },
                (solicitud, resultado) => MostrarDecision(resultado, mantener: false, solicitud: solicitud));
            _vigilante = new VigilanteLector();
            InitializeComponent();
            ConfigurarBloqueContingencia();
            InicializarPanelRecepcion();
            InicializarServicioExcepciones();
            InicializarServicioAsistencia();
            IniciarVerificacion();

            if (aperturaNoDisponible != null)
            {
                MostrarDecision(new ResultadoAcceso { Decision = aperturaNoDisponible, Origen = OrigenAsistencia.Huella }, mantener: true, solicitud: _coordinadorSolicitudes.Iniciar());
            }
        }

        private void MostrarFormulario(object sender, RoutedEventArgs e)
        {
            var formulario = (Expander)sender;
            Dispatcher.InvokeAsync(() =>
            {
                var contenido = (UIElement)scrollFormularios.Content;
                scrollFormularios.ScrollToVerticalOffset(formulario.TranslatePoint(new Point(), contenido).Y);
            }, System.Windows.Threading.DispatcherPriority.Loaded);
        }

        private void ConfigurarBloqueContingencia()
        {
            bool puedeCargar;
            try
            {
                puedeCargar = Autorizacion.TienePermisoActual(PermisoOperacion.CargarAsistenciaContingencia);
            }
            catch
            {
                puedeCargar = false;
            }

            bdContingencia.Visibility = puedeCargar ? Visibility.Visible : Visibility.Collapsed;
        }

        private void InicializarServicioAsistencia()
        {
            try
            {
                _servicioAsistencia = new ServicioAsistencia();
            }
            catch (Exception ex)
            {
                // Sin configuración de BD no se puede decidir: fallar cerrado y mostrar la contingencia.
                _servicioAsistencia = null;
                MostrarDecision(ResultadoAcceso.NoDisponible(null, OrigenAsistencia.Huella, ex), mantener: true, solicitud: _coordinadorSolicitudes.Iniciar());
            }
        }

        private void InicializarServicioExcepciones()
        {
            try
            {
                _servicioExcepciones = new ServicioExcepcionesAcceso();
            }
            catch (Exception ex)
            {
                MostrarEstadoExcepcion("No se pudo inicializar el registro de excepciones: " + ex.Message, esError: true);
            }
        }

        private void IniciarVerificacion()
        {
            try
            {
                LimpiarVerificador();

                verificador = new UCVerifyFingerprint();
                winFormsHost.Child = verificador;
                verificador.HuellaVerificada += Verificador_HuellaVerificada;
                verificador.IdentificacionNoDisponible += Verificador_IdentificacionNoDisponible;
                verificador.LecturaNoIdentificada += Verificador_LecturaNoIdentificada;
            }
            catch (Exception ex)
            {
                MessageBox.Show("Error iniciando verificación: " + ex.Message);
            }
        }

        private void LimpiarVerificador()
        {
            try
            {
                if (verificador != null)
                {
                    verificador.HuellaVerificada -= Verificador_HuellaVerificada;
                    verificador.IdentificacionNoDisponible -= Verificador_IdentificacionNoDisponible;
                    verificador.LecturaNoIdentificada -= Verificador_LecturaNoIdentificada;
                    verificador.DetenerLector();
                    if (winFormsHost != null)
                    {
                        winFormsHost.Child = null;
                    }
                    verificador.Dispose();
                    verificador = null;
                }
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("Error al limpiar verificador biométrico: " + ex.Message);
            }
        }

        protected override void OnClosed(EventArgs e)
        {
            DetenerPanelRecepcion();
            LimpiarVerificador();
            base.OnClosed(e);
        }

        private void btnRegistrarExcepcion_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                if (_servicioExcepciones == null)
                {
                    _servicioExcepciones = new ServicioExcepcionesAcceso();
                }

                long? miembroId = null;
                string textoId = (txtExcepcionSocioId.Text ?? string.Empty).Trim();
                if (!string.IsNullOrEmpty(textoId))
                {
                    if (!long.TryParse(textoId, out long parsedId) || parsedId <= 0)
                    {
                        MostrarEstadoExcepcion("El ID de socio debe ser un número entero positivo.", esError: true);
                        return;
                    }

                    miembroId = parsedId;
                }

                ComboBoxItem itemDecision = cmbDecisionExcepcion.SelectedItem as ComboBoxItem;
                string decision = itemDecision != null ? itemDecision.Content.ToString() : DecisionAccesoExcepcion.Permitido;

                ExcepcionAccesoRegistro registro = _servicioExcepciones.RegistrarExcepcion(
                    miembroId,
                    txtExcepcionReferencia.Text,
                    decision,
                    txtMotivoExcepcion.Text);

                txtExcepcionSocioId.Text = string.Empty;
                txtExcepcionReferencia.Text = string.Empty;
                txtMotivoExcepcion.Text = string.Empty;

                MostrarEstadoExcepcion(
                    string.Format(
                        "Excepción #{0} ({1}) registrada y auditada por {2}.",
                        registro.Id,
                        registro.Decision,
                        registro.OperadorUsuario),
                    esError: false);
            }
            catch (AutorizacionException ex)
            {
                MostrarEstadoExcepcion(ex.Message, esError: true);
            }
            catch (Exception ex)
            {
                MostrarEstadoExcepcion("Error al registrar excepción: " + ex.Message, esError: true);
            }
        }

        private void MostrarEstadoExcepcion(string mensaje, bool esError)
        {
            if (txtEstadoExcepcion == null)
            {
                return;
            }

            txtEstadoExcepcion.Text = mensaje;
            txtEstadoExcepcion.SetResourceReference(TextBlock.ForegroundProperty, esError ? "Bad" : "Ok");
            txtEstadoExcepcion.Visibility = Visibility.Visible;
        }

        private void Verificador_HuellaVerificada(object sender, HuellaVerificadaEventArgs e)
        {
            _despachadorLecturas.Verificador_HuellaVerificada(sender, e);
        }

        private void Verificador_IdentificacionNoDisponible(object sender, AvisoLectorEventArgs e)
        {
            _despachadorLecturas.Verificador_IdentificacionNoDisponible(sender, e);
        }

        private void Verificador_LecturaNoIdentificada(object sender, AvisoLectorEventArgs e)
        {
            _despachadorLecturas.Verificador_LecturaNoIdentificada(sender, e);
        }

        private void btnRegistrarManual_Click(object sender, RoutedEventArgs e)
        {
            // La de quien pulsa: si entra otro operador antes de que se registre, no queda a su nombre (#122).
            long sesion = SesionOperador.Generacion;
            string textoId = (txtManualSocioId.Text ?? string.Empty).Trim();
            if (!long.TryParse(textoId, out long idMiembro) || idMiembro <= 0)
            {
                MostrarErrorEntrada("El ID de socio debe ser un número entero positivo.");
                return;
            }

            string motivo = txtManualMotivo.Text;
            btnRegistrarManual.IsEnabled = false;
            MostrarConsultando("Verificando vigencia del socio " + idMiembro + "…");
            EjecutarAcceso(() => ObtenerServicioAsistencia().RegistrarManual(idMiembro, motivo, sesion), idMiembro, OrigenAsistencia.Manual, () =>
            {
                btnRegistrarManual.IsEnabled = true;
            }, sesion, "La entrada manual del socio " + idMiembro);
        }

        private void btnCargarContingencia_Click(object sender, RoutedEventArgs e)
        {
            long sesion = SesionOperador.Generacion;
            string textoId = (txtContSocioId.Text ?? string.Empty).Trim();
            if (!long.TryParse(textoId, out long idMiembro) || idMiembro <= 0)
            {
                MostrarResultadoHistorico("Entrada histórica no cargada", "El ID de socio debe ser un número entero positivo.", requiereAccion: true);
                return;
            }

            if (!TryLeerFechaHora(txtContFechaHora.Text, out DateTime fechaHoraReal) ||
                !TryLeerFechaHora(txtContInicio.Text, out DateTime inicioCaida) ||
                !TryLeerFechaHora(txtContFin.Text, out DateTime finCaida))
            {
                MostrarResultadoHistorico("Entrada histórica no cargada", "Las fechas deben tener el formato " + FormatoFechaHora + " (p. ej. 15/12/2026 09:30).", requiereAccion: true);
                return;
            }

            DesambiguacionHora desambiguacion = (DesambiguacionHora)Math.Max(0, cmbContDesambiguacion.SelectedIndex);
            DesambiguacionHora desambiguacionFin = cmbContDesambiguacionFin != null && cmbContDesambiguacionFin.SelectedIndex == 1
                ? DesambiguacionHora.PrimeraOcurrencia
                : DesambiguacionHora.SegundaOcurrencia;
            string motivo = txtContMotivo.Text;
            btnCargarContingencia.IsEnabled = false;
            MostrarResultadoHistorico("Cargando entrada histórica…", string.Empty, requiereAccion: false);

            // Carga histórica: NO pasa por el panel de decisión ni por el coordinador de lecturas en vivo.
            Task.Run(() => ObtenerServicioAsistencia().RegistrarCargaContingencia(
                    idMiembro,
                    fechaHoraReal,
                    inicioCaida,
                    finCaida,
                    motivo,
                    desambiguacion,
                    DesambiguacionHora.PrimeraOcurrencia,
                    desambiguacionFin,
                    sesion))
                .ContinueWith(t =>
                {
                    if (Dispatcher == null || Dispatcher.HasShutdownStarted) return;
                    Dispatcher.BeginInvoke((Action)(() =>
                    {
                        try
                        {
                            string aviso = EsSesionActual(sesion) ? null : AvisoTrasRelevo(
                                "La entrada de contingencia del socio " + idMiembro + " (" + fechaHoraReal.ToString(FormatoFechaHora, CultureInfo.InvariantCulture) + ")",
                                t,
                                "Conserva la hoja y vuelve a cargar esa línea con una cuenta de administración.");
                            if (aviso != null)
                            {
                                MostrarResultadoHistorico("Entrada histórica por revisar", "La sesión terminó antes de saber si se cargó.", requiereAccion: true);
                                MainWindow.RegistrarAvisoTrasLogin(PermisoOperacion.CargarAsistenciaContingencia, aviso);
                                return;
                            }

                            if (!this.IsLoaded) return;
                            if (t.IsFaulted)
                            {
                                Exception error = t.Exception != null ? t.Exception.GetBaseException() : null;
                                MostrarResultadoHistorico("Entrada histórica no cargada", error != null ? error.Message : "Error desconocido.", requiereAccion: true);
                                return;
                            }

                            PresentacionCargaHistorica p = PresentacionCargaHistorica.Describir(t.Result);
                            MostrarResultadoHistorico(p.Titulo, p.Detalle, p.RequiereAccion);
                            if (!p.RequiereAccion)
                            {
                                // Se conservan periodo de caída y motivo para la siguiente línea de la misma hoja.
                                txtContSocioId.Text = string.Empty;
                                txtContFechaHora.Text = string.Empty;
                                cmbContDesambiguacion.SelectedIndex = 0;
                            }
                        }
                        finally
                        {
                            btnCargarContingencia.IsEnabled = true;
                        }
                    }));
                });
        }

        private void MostrarResultadoHistorico(string titulo, string detalle, bool requiereAccion)
        {
            // Presentación neutra (sin verde/rojo de admisión): la persona de la hoja ya no está en recepción.
            txtResultadoContingencia.Text = string.IsNullOrEmpty(detalle) ? titulo : titulo + ". " + detalle;
            txtResultadoContingencia.SetResourceReference(TextBlock.ForegroundProperty, requiereAccion ? "Warn" : "Ink2");
            txtResultadoContingencia.Visibility = Visibility.Visible;
        }

        private static bool TryLeerFechaHora(string texto, out DateTime valor)
        {
            return DateTime.TryParseExact((texto ?? string.Empty).Trim(), FormatoFechaHora, CultureInfo.InvariantCulture, DateTimeStyles.None, out valor);
        }

        private ServicioAsistencia ObtenerServicioAsistencia()
        {
            ServicioAsistencia servicio = _servicioAsistencia;
            if (servicio == null)
            {
                // Reintenta crear el servicio (p. ej. tras corregir la configuración); si falla, la excepción
                // se traduce a DatosNoDisponibles en EjecutarAcceso.
                servicio = new ServicioAsistencia();
                _servicioAsistencia = servicio;
            }

            return servicio;
        }

        private static bool EsSesionActual(long sesion)
        {
            return SesionOperador.EstaAutenticado && SesionOperador.Generacion == sesion;
        }

        /// <summary>
        /// Texto para quien inicia sesión después, si terminó la sesión que pidió la entrada: el relevo cierra esta ventana y sin él nadie
        /// sabría que no quedó. Null si sí quedó registrada. Un fallo de conexión no permite afirmar ni lo uno ni lo otro (#122).
        /// </summary>
        private static string AvisoTrasRelevo(string entrada, Task<ResultadoAcceso> t, string queHacer)
        {
            if (t.IsFaulted)
            {
                Exception error = t.Exception.GetBaseException();
                return entrada + " NO quedó registrada: "
                    + (error is AutorizacionException ? "la sesión de quien la pidió terminó antes de guardarla." : error.Message)
                    + " " + queHacer;
            }

            ResultadoAcceso resultado = t.Result;
            if (resultado.AsistenciaRegistrada || resultado.YaRegistradaEnVentana) return null;
            return resultado.Decision.Estado == EstadoDecisionAcceso.DatosNoDisponibles
                ? entrada + " quedó sin confirmar: falló la conexión y puede estar registrada o no. Compruébalo antes de repetirla. " + queHacer
                : entrada + " NO quedó registrada: " + resultado.Decision.Motivo;
        }

        private void EjecutarAcceso(Func<ResultadoAcceso> accion, long idMiembro, string origen, Action alTerminar, long sesion, string entrada)
        {
            // Número de esta solicitud: si mientras tanto llega otra lectura (otra persona), este resultado
            // queda obsoleto y no se pinta sobre el de la persona actual.
            long solicitud = _coordinadorSolicitudes.Iniciar();
            EjecutarAccesoConSolicitud(solicitud, accion, idMiembro, origen, alTerminar, sesion, entrada);
        }

        // Con «sesion», la entrada la pidió un operador («entrada» dice cuál, para el aviso). Sin ella, la leyó el lector.
        private void EjecutarAccesoConSolicitud(long solicitud, Func<ResultadoAcceso> accion, long idMiembro, string origen, Action alTerminar, long? sesion = null, string entrada = null, PermisoOperacion permiso = PermisoOperacion.RegistrarAsistenciaManual)
        {
            Task.Run(accion).ContinueWith(t =>
            {
                if (Dispatcher == null || Dispatcher.HasShutdownStarted) return;

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    try
                    {
                        string aviso = !sesion.HasValue || EsSesionActual(sesion.Value) ? null : AvisoTrasRelevo(entrada, t,
                            "Si la persona sigue en recepción, registra su entrada con la huella o con la entrada manual.");
                        if (this.IsLoaded)
                        {
                            _coordinadorSolicitudes.PublicarSiVigente(solicitud, () => PublicarResultado(t, idMiembro, origen, solicitud));
                        }

                        if (aviso != null) MainWindow.RegistrarAvisoTrasLogin(permiso, aviso);
                    }
                    finally
                    {
                        alTerminar?.Invoke();
                    }
                }));
            });
        }

        private void PublicarResultado(Task<ResultadoAcceso> t, long idMiembro, string origen, long solicitud)
        {
            if (t.IsFaulted)
            {
                Exception error = t.Exception != null ? t.Exception.GetBaseException() : null;
                if (error is AutorizacionException)
                {
                    MostrarErrorEntrada(error.Message + " No se registró la entrada.");
                }
                else if (error is ArgumentException)
                {
                    MostrarErrorEntrada(error.Message);
                }
                else
                {
                    MostrarDecision(ResultadoAcceso.NoDisponible(idMiembro, origen, error), mantener: false, solicitud: solicitud);
                }

                return;
            }

            ResultadoAcceso resultado = t.Result;
            MostrarDecision(resultado, mantener: false, solicitud: solicitud);

            bool decidido = resultado != null && resultado.Decision != null &&
                            resultado.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles;
            if (decidido && origen == OrigenAsistencia.Manual)
            {
                txtManualSocioId.Text = string.Empty;
                txtManualMotivo.Text = string.Empty;
            }
        }

        private void MostrarSocio(DecisionAcceso decision)
        {
            txtNombre.Text = decision?.NombreSocio ?? "—";
            txtMembresia.Text = decision?.NombrePlan ?? "—";
            txtFechaFin.Text = decision?.FechaFin?.ToString("dd/MM/yyyy") ?? "—";
        }

        private void MostrarConsultando(string mensaje)
        {
            MostrarSocio(null);
            bdDecision.SetResourceReference(Border.BackgroundProperty, "Soft");
            bdDecision.SetResourceReference(Border.BorderBrushProperty, "Line");
            txtDecision.SetResourceReference(TextBlock.ForegroundProperty, "Ink2");
            txtDecision.Text = mensaje;
            txtMotivoDecision.Text = string.Empty;
            txtAccionDecision.Text = string.Empty;
            txtAsistencia.Text = string.Empty;
            ActualizarTarjetaEspera(mensaje);
        }

        private void MostrarErrorEntrada(string mensaje)
        {
            // Un error de entrada invalida cualquier resultado pendiente anterior.
            _coordinadorSolicitudes.Iniciar();
            MostrarSocio(null);
            bdDecision.SetResourceReference(Border.BackgroundProperty, "BadBg");
            bdDecision.SetResourceReference(Border.BorderBrushProperty, "Bad");
            txtDecision.SetResourceReference(TextBlock.ForegroundProperty, "Bad");
            txtDecision.Text = "No se pudo procesar";
            txtMotivoDecision.Text = mensaje;
            txtAccionDecision.Text = string.Empty;
            txtAsistencia.Text = string.Empty;
            PintarCabeceraLectura("No se pudo procesar", "!", "BadBg", "Bad");
            OcultarAccionesTarjeta();
        }

        private void MostrarDecision(ResultadoAcceso resultado, bool mantener, long solicitud)
        {
            if (resultado == null || resultado.Decision == null || txtDecision == null)
            {
                return;
            }

            DecisionAcceso decision = resultado.Decision;

            string claveFondo;
            string claveBorde;
            if (decision.PuedeAdmitir)
            {
                claveFondo = "OkBg";
                claveBorde = "Ok";
            }
            else if (decision.Estado == EstadoDecisionAcceso.DatosNoDisponibles)
            {
                claveFondo = "WarnBg";
                claveBorde = "Warn";
            }
            else
            {
                claveFondo = "BadBg";
                claveBorde = "Bad";
            }

            // Pinceles del tema (SetResourceReference): siguen el cambio de tema Oscuro/Claro.
            bdDecision.SetResourceReference(Border.BackgroundProperty, claveFondo);
            bdDecision.SetResourceReference(Border.BorderBrushProperty, claveBorde);
            txtDecision.SetResourceReference(TextBlock.ForegroundProperty, claveBorde);
            txtDecision.Text = decision.EtiquetaEstado;
            txtMotivoDecision.Text = "Motivo: " + decision.Motivo;
            txtAccionDecision.Text = "Siguiente paso: " + decision.AccionSugerida;

            MostrarSocio(decision);

            if (resultado.AsistenciaRegistrada && resultado.FechaHoraServidor.HasValue)
            {
                string origenTexto = resultado.Origen == OrigenAsistencia.Manual ? "manual, auditada" : "huella";
                txtAsistencia.Text = string.Format("Entrada registrada ({0}) a las {1:dd/MM HH:mm:ss}.", origenTexto, resultado.FechaHoraServidor.Value);
            }
            else if (resultado.YaRegistradaEnVentana && resultado.FechaHoraServidor.HasValue)
            {
                txtAsistencia.Text = string.Format("Entrada ya registrada a las {0:dd/MM HH:mm:ss}; no se duplica.",
                    resultado.FechaHoraServidor.Value);
            }
            else
            {
                txtAsistencia.Text = decision.PuedeAdmitir ? string.Empty : "No se registró entrada.";
            }

            ActualizarTarjetaDecision(resultado, solicitud);
            RegistrarLecturaRecepcion(resultado);

            // Un rechazo cobrable queda en pantalla hasta elegir «Cobrar y dejar pasar» o «No pasa».
            if (mantener || RequiereDecisionManual(resultado))
            {
                return;
            }

            Task.Delay(TimeSpan.FromSeconds(SegundosVisibleDecision)).ContinueWith(_ =>
            {
                if (Dispatcher == null || Dispatcher.HasShutdownStarted) return;

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    // Solo limpia si no llegó otra solicitud mientras tanto.
                    if (!this.IsLoaded) return;
                    _coordinadorSolicitudes.PublicarSiVigente(solicitud, () =>
                    {
                        MostrarConsultando("Esperando lectura de huella…");
                    });
                }));
            });
        }
    }
}
