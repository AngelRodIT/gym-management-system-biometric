using BiometricApp;
using Gym_System.Core;
using System;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static BiometricApp.UCVerifyFingerprint;

namespace Sistema_Gimnasio
{
    public partial class SistemaAcceso : Window
    {
        private UCVerifyFingerprint verificador;
        private ServicioExcepcionesAcceso _servicioExcepciones;

        public SistemaAcceso()
        {
            Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Abrir sistema de acceso");
            InitializeComponent();
            InicializarServicioExcepciones();
            IniciarVerificacion();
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

            Dispatcher.BeginInvoke((Action)(() =>
            {
                if (!this.IsLoaded) return;

                txtNombre.Text = $"Nombre: {e.Nombre}";
                txtMembresia.Text = $"Membresía: {e.Membresia}";
                txtFechaFin.Text = $"Vigencia: {e.FechaFin:dd/MM/yyyy}";

                Task.Delay(5000).ContinueWith(_ =>
                {
                    if (Dispatcher != null && !Dispatcher.HasShutdownStarted)
                    {
                        Dispatcher.BeginInvoke((Action)(() =>
                        {
                            if (this.IsLoaded)
                            {
                                txtNombre.Text = "Nombre: ";
                                txtMembresia.Text = "Membresía: ";
                                txtFechaFin.Text = "Vigencia: ";
                            }
                        }));
                    }
                });
            }));
        }
    }
}
