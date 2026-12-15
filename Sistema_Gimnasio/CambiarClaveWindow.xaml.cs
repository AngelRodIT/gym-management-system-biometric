using System;
using System.Windows;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class CambiarClaveWindow : Window
    {
        public CambiarClaveWindow(bool esObligatorio = false)
        {
            Autorizacion.ExigirAutenticado("Abrir cambio de contraseña");
            InitializeComponent();

            if (esObligatorio)
            {
                txtEncabezado.Text = "Cambio de contraseña obligatorio";
                txtIndicacion.Text = "Tu cuenta requiere definir una contraseña personal (mínimo 8 caracteres) antes de continuar.";
            }
        }

        private void btnGuardar_Click(object sender, RoutedEventArgs e)
        {
            txtError.Visibility = Visibility.Collapsed;
            string actual = pwdActual.Password;
            string nueva = pwdNueva.Password;
            string confirmar = pwdConfirmar.Password;

            pwdActual.Clear();
            pwdNueva.Clear();
            pwdConfirmar.Clear();

            try
            {
                if (!string.Equals(nueva, confirmar, StringComparison.Ordinal))
                {
                    MostrarError("La confirmación no coincide con la nueva contraseña.");
                    return;
                }

                ServicioOperadores servicio = new ServicioOperadores();
                servicio.CambiarClavePropia(actual, nueva);

                MessageBox.Show("Contraseña actualizada correctamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                DialogResult = true;
                Close();
            }
            catch (Exception ex)
            {
                MostrarError(ex.Message);
            }
            finally
            {
                actual = string.Empty;
                nueva = string.Empty;
                confirmar = string.Empty;
            }
        }

        private void btnCancelar_Click(object sender, RoutedEventArgs e)
        {
            DialogResult = false;
            Close();
        }

        private void MostrarError(string mensaje)
        {
            txtError.Text = mensaje;
            txtError.Visibility = Visibility.Visible;
        }
    }
}
