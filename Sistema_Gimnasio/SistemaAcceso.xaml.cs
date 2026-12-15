using BiometricApp;
using Gym_System.Core;
using System;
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
        private long _secuenciaDecision;

        public SistemaAcceso()
        {
            Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Abrir sistema de acceso");
            InitializeComponent();
            InicializarServicioExcepciones();
            InicializarServicioAsistencia();
            IniciarVerificacion();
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
                MostrarDecision(ResultadoAcceso.NoDisponible(null, OrigenAsistencia.Huella, ex), mantener: true);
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
            txtEstadoExcepcion.Foreground = esError
                ? new SolidColorBrush(Color.FromRgb(185, 28, 28))
                : new SolidColorBrush(Color.FromRgb(22, 101, 52));
            txtEstadoExcepcion.Visibility = Visibility.Visible;
        }

        private void Verificador_HuellaVerificada(object sender, HuellaVerificadaEventArgs e)
        {
            if (Dispatcher == null || Dispatcher.HasShutdownStarted) return;

            // La huella solo identifica al socio. Nombre, plan y vigencia de la caché biométrica pueden estar
            // desfasados: la decisión se toma con los datos vigentes de SQL en ServicioAsistencia.
            long idMiembro = e.IdMiembro;
            Dispatcher.BeginInvoke((Action)(() =>
            {
                if (!this.IsLoaded) return;
                MostrarConsultando("Huella reconocida. Verificando vigencia…");
                EjecutarAcceso(() => ObtenerServicioAsistencia().RegistrarPorHuella(idMiembro), idMiembro, OrigenAsistencia.Huella, null);
            }));
        }

        private void btnRegistrarManual_Click(object sender, RoutedEventArgs e)
        {
            string textoId = (txtManualSocioId.Text ?? string.Empty).Trim();
            if (!long.TryParse(textoId, out long idMiembro) || idMiembro <= 0)
            {
                MostrarErrorEntrada("El ID de socio debe ser un número entero positivo.");
                return;
            }

            string motivo = txtManualMotivo.Text;
            btnRegistrarManual.IsEnabled = false;
            MostrarConsultando("Verificando vigencia del socio " + idMiembro + "…");
            EjecutarAcceso(() => ObtenerServicioAsistencia().RegistrarManual(idMiembro, motivo), idMiembro, OrigenAsistencia.Manual, () =>
            {
                btnRegistrarManual.IsEnabled = true;
            });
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

        private void EjecutarAcceso(Func<ResultadoAcceso> accion, long idMiembro, string origen, Action alTerminar)
        {
            Task.Run(accion).ContinueWith(t =>
            {
                if (Dispatcher == null || Dispatcher.HasShutdownStarted) return;

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    try
                    {
                        if (!this.IsLoaded) return;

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
                                MostrarDecision(ResultadoAcceso.NoDisponible(idMiembro, origen, error), mantener: false);
                            }

                            return;
                        }

                        ResultadoAcceso resultado = t.Result;
                        MostrarDecision(resultado, mantener: false);

                        if (origen == OrigenAsistencia.Manual && resultado != null && resultado.Decision != null &&
                            resultado.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles)
                        {
                            txtManualSocioId.Text = string.Empty;
                            txtManualMotivo.Text = string.Empty;
                        }
                    }
                    finally
                    {
                        alTerminar?.Invoke();
                    }
                }));
            });
        }

        private void MostrarConsultando(string mensaje)
        {
            Interlocked.Increment(ref _secuenciaDecision);
            bdDecision.Background = new SolidColorBrush(Color.FromRgb(243, 244, 246));
            bdDecision.BorderBrush = new SolidColorBrush(Color.FromRgb(209, 213, 219));
            txtDecision.Foreground = new SolidColorBrush(Color.FromRgb(55, 65, 81));
            txtDecision.Text = mensaje;
            txtMotivoDecision.Text = string.Empty;
            txtAccionDecision.Text = string.Empty;
            txtAsistencia.Text = string.Empty;
        }

        private void MostrarErrorEntrada(string mensaje)
        {
            Interlocked.Increment(ref _secuenciaDecision);
            bdDecision.Background = new SolidColorBrush(Color.FromRgb(254, 242, 242));
            bdDecision.BorderBrush = new SolidColorBrush(Color.FromRgb(185, 28, 28));
            txtDecision.Foreground = new SolidColorBrush(Color.FromRgb(185, 28, 28));
            txtDecision.Text = "No se pudo procesar";
            txtMotivoDecision.Text = mensaje;
            txtAccionDecision.Text = string.Empty;
            txtAsistencia.Text = string.Empty;
        }

        private void MostrarDecision(ResultadoAcceso resultado, bool mantener)
        {
            if (resultado == null || resultado.Decision == null || txtDecision == null)
            {
                return;
            }

            DecisionAcceso decision = resultado.Decision;
            long secuencia = Interlocked.Increment(ref _secuenciaDecision);

            Color fondo;
            Color borde;
            if (decision.PuedeAdmitir)
            {
                fondo = Color.FromRgb(220, 252, 231);
                borde = Color.FromRgb(22, 101, 52);
            }
            else if (decision.Estado == EstadoDecisionAcceso.DatosNoDisponibles)
            {
                fondo = Color.FromRgb(254, 243, 199);
                borde = Color.FromRgb(146, 64, 14);
            }
            else
            {
                fondo = Color.FromRgb(254, 226, 226);
                borde = Color.FromRgb(185, 28, 28);
            }

            bdDecision.Background = new SolidColorBrush(fondo);
            bdDecision.BorderBrush = new SolidColorBrush(borde);
            txtDecision.Foreground = new SolidColorBrush(borde);
            txtDecision.Text = decision.EtiquetaEstado;
            txtMotivoDecision.Text = "Motivo: " + decision.Motivo;
            txtAccionDecision.Text = "Siguiente paso: " + decision.AccionSugerida;

            txtNombre.Text = "Nombre: " + (decision.NombreSocio ?? string.Empty);
            txtMembresia.Text = "Membresía: " + (decision.NombrePlan ?? string.Empty);
            txtFechaFin.Text = "Vigencia: " + (decision.FechaFin.HasValue ? decision.FechaFin.Value.ToString("dd/MM/yyyy") : string.Empty);

            if (resultado.AsistenciaRegistrada && resultado.FechaHoraServidor.HasValue)
            {
                txtAsistencia.Text = string.Format("Entrada registrada ({0}) a las {1:HH:mm:ss}.",
                    resultado.Origen == OrigenAsistencia.Manual ? "manual, auditada" : "huella",
                    resultado.FechaHoraServidor.Value);
            }
            else if (resultado.YaRegistradaEnVentana && resultado.FechaHoraServidor.HasValue)
            {
                txtAsistencia.Text = string.Format("Entrada ya registrada a las {0:HH:mm:ss}; no se duplica.",
                    resultado.FechaHoraServidor.Value);
            }
            else
            {
                txtAsistencia.Text = decision.PuedeAdmitir ? string.Empty : "No se registró entrada.";
            }

            if (mantener)
            {
                return;
            }

            Task.Delay(TimeSpan.FromSeconds(SegundosVisibleDecision)).ContinueWith(_ =>
            {
                if (Dispatcher == null || Dispatcher.HasShutdownStarted) return;

                Dispatcher.BeginInvoke((Action)(() =>
                {
                    // Solo limpia si no llegó otra decisión mientras tanto.
                    if (!this.IsLoaded || Interlocked.Read(ref _secuenciaDecision) != secuencia) return;

                    txtNombre.Text = "Nombre: ";
                    txtMembresia.Text = "Membresía: ";
                    txtFechaFin.Text = "Vigencia: ";
                    MostrarConsultando("Esperando lectura de huella…");
                }));
            });
        }
    }
}
