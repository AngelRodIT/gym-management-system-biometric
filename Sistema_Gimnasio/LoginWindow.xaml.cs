using System;
using System.Windows;
using System.Windows.Input;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class LoginWindow : Window
    {
        private readonly bool _modoDesbloqueo;

        public LoginWindow(bool modoDesbloqueo = false, string mensajeBloqueo = null, string usuarioSugerido = null)
        {
            InitializeComponent();
            _modoDesbloqueo = modoDesbloqueo;

            if (_modoDesbloqueo)
            {
                Title = "Sesión bloqueada — Gimnasio Zona Fitness";
                txtSubtitulo.Text = "Reingresa tus credenciales para continuar";
                btnIngresar.Content = "Desbloquear";
                btnCancelar.Content = "Cerrar app";

                if (!string.IsNullOrWhiteSpace(mensajeBloqueo))
                {
                    txtAviso.Text = mensajeBloqueo;
                    borderAviso.Visibility = Visibility.Visible;
                }
            }

            if (!string.IsNullOrWhiteSpace(usuarioSugerido))
            {
                txtUsuario.Text = usuarioSugerido;
            }

            Loaded += LoginWindow_Loaded;
        }

        private void LoginWindow_Loaded(object sender, RoutedEventArgs e)
        {
            if (string.IsNullOrWhiteSpace(txtUsuario.Text))
            {
                txtUsuario.Focus();
            }
            else
            {
                pwdClave.Focus();
            }
        }

        private void Campo_KeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                IntentarAutenticar();
            }
        }

        private void btnIngresar_Click(object sender, RoutedEventArgs e)
        {
            IntentarAutenticar();
        }

        private void btnCancelar_Click(object sender, RoutedEventArgs e)
        {
            DialogResult = false;
            Close();
        }

        private void IntentarAutenticar()
        {
            OcultarError();
            string usuario = txtUsuario.Text;
            string claveIngresada = pwdClave.Password;
            pwdClave.Clear();

            btnIngresar.IsEnabled = false;
            try
            {
                ServicioOperadores servicio = new ServicioOperadores();
                if (!servicio.ExistenOperadoresRegistrados())
                {
                    MostrarError(
                        "No hay operadores registrados en la base de datos. " +
                        "Un administrador debe ejecutar scripts/Initialize-FirstAdmin.ps1 para dar de alta la primera cuenta.");
                    return;
                }

                ResultadoAutenticacion resultado = servicio.Autenticar(usuario, claveIngresada);
                if (!resultado.Exito)
                {
                    MostrarError(resultado.MensajeError);
                    pwdClave.Focus();
                    return;
                }

                if (resultado.Operador.RequiereCambioClave)
                {
                    CambiarClaveWindow cambioVentana = new CambiarClaveWindow(esObligatorio: true)
                    {
                        Owner = this
                    };

                    bool? cambioOk = cambioVentana.ShowDialog();
                    if (cambioOk != true)
                    {
                        servicio.CerrarSesion(porInactividad: false);
                        MostrarError("Debes establecer una nueva contraseña para ingresar al sistema.");
                        return;
                    }
                }

                DialogResult = true;
                Close();
            }
            catch (EsquemaNoMigradoException ex)
            {
                MostrarError(ex.Message);
            }
            catch (Exception ex)
            {
                MostrarError("No se pudo verificar las credenciales en SQL Server: " + ex.Message);
            }
            finally
            {
                claveIngresada = string.Empty;
                btnIngresar.IsEnabled = true;
            }
        }

        private void MostrarError(string mensaje)
        {
            txtError.Text = mensaje;
            txtError.Visibility = Visibility.Visible;
        }

        private void OcultarError()
        {
            txtError.Text = string.Empty;
            txtError.Visibility = Visibility.Collapsed;
        }
    }
}
