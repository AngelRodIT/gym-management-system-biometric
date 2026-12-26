using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class UsuariosWindow : Window
    {
        private readonly ServicioOperadores _servicio;
        private long? _operadorSeleccionadoId;

        public UsuariosWindow()
        {
            Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Abrir administración de usuarios");
            InitializeComponent();
            _servicio = new ServicioOperadores();
            EstablecerModoNuevo();
            CargarOperadores();
        }

        private void CargarOperadores()
        {
            // Tras un mensaje que cerró el bloqueo ya no hay sesión (#125).
            if (!SesionOperador.EstaAutenticado) return;

            try
            {
                List<OperadorResumen> cuentas = _servicio.ListarOperadores();
                dgOperadores.ItemsSource = null;
                dgOperadores.ItemsSource = cuentas;
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                Close();
            }
            catch (Exception ex)
            {
                MessageBox.Show("Error al cargar cuentas de operador: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void EstablecerModoNuevo()
        {
            _operadorSeleccionadoId = null;
            dgOperadores.SelectedItem = null;
            txtTituloFormulario.Text = "Nueva cuenta de operador";
            btnGuardarCuenta.Content = "Crear operador";
            txtUsuario.IsReadOnly = false;
            txtUsuario.Text = string.Empty;
            txtNombreCompleto.Text = string.Empty;
            cmbRol.SelectedIndex = 1; // recepcion por defecto
            chkActivo.IsChecked = true;
            chkActivo.IsEnabled = false;
            panelClaveInicial.Visibility = Visibility.Visible;
            pwdClaveInicial.Clear();
            pwdClaveInicialConfirmar.Clear();
            chkRequiereCambioCrear.IsChecked = true;

            txtOperadorReset.Text = "Selecciona una cuenta en la tabla para restablecer su contraseña.";
            btnRestablecerClave.IsEnabled = false;
            pwdReset.Clear();
            pwdResetConfirmar.Clear();
        }

        private void dgOperadores_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            OperadorResumen seleccionado = dgOperadores.SelectedItem as OperadorResumen;
            if (seleccionado == null)
            {
                return;
            }

            _operadorSeleccionadoId = seleccionado.Id;
            txtTituloFormulario.Text = "Editar operador: " + seleccionado.Usuario;
            btnGuardarCuenta.Content = "Guardar cambios";
            txtUsuario.Text = seleccionado.Usuario;
            txtUsuario.IsReadOnly = true;
            txtNombreCompleto.Text = seleccionado.NombreCompleto;
            cmbRol.SelectedIndex = string.Equals(seleccionado.Rol, RolOperador.Admin, StringComparison.Ordinal) ? 0 : 1;
            chkActivo.IsChecked = seleccionado.Activo;
            chkActivo.IsEnabled = true;
            panelClaveInicial.Visibility = Visibility.Collapsed;
            pwdClaveInicial.Clear();
            pwdClaveInicialConfirmar.Clear();

            txtOperadorReset.Text = string.Format(
                "Cuenta seleccionada: {0} ({1}). Al restablecer, la contraseña anterior dejará de funcionar.",
                seleccionado.Usuario,
                seleccionado.RolEtiqueta);
            btnRestablecerClave.IsEnabled = true;
            pwdReset.Clear();
            pwdResetConfirmar.Clear();
        }

        private void btnModoNuevo_Click(object sender, RoutedEventArgs e)
        {
            EstablecerModoNuevo();
        }

        private void btnRefrescar_Click(object sender, RoutedEventArgs e)
        {
            CargarOperadores();
        }

        private void btnGuardarCuenta_Click(object sender, RoutedEventArgs e)
        {
            string rolSeleccionado = ((ComboBoxItem)cmbRol.SelectedItem)?.Content?.ToString() ?? RolOperador.Recepcion;
            string claveInicial = pwdClaveInicial.Password;
            string claveConfirmacion = pwdClaveInicialConfirmar.Password;
            pwdClaveInicial.Clear();
            pwdClaveInicialConfirmar.Clear();

            try
            {
                if (_operadorSeleccionadoId.HasValue)
                {
                    bool activo = chkActivo.IsChecked == true;
                    _servicio.EditarOperador(
                        _operadorSeleccionadoId.Value,
                        txtNombreCompleto.Text,
                        rolSeleccionado,
                        activo);

                    MessageBox.Show("Cuenta actualizada correctamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                }
                else
                {
                    if (!string.Equals(claveInicial, claveConfirmacion, StringComparison.Ordinal))
                    {
                        MessageBox.Show("La confirmación no coincide con la contraseña inicial.", "Validación", MessageBoxButton.OK, MessageBoxImage.Warning);
                        return;
                    }

                    bool requiereCambio = chkRequiereCambioCrear.IsChecked == true;
                    _servicio.CrearOperador(
                        txtUsuario.Text,
                        txtNombreCompleto.Text,
                        rolSeleccionado,
                        claveInicial,
                        requiereCambio);

                    MessageBox.Show("Operador creado correctamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                }

                EstablecerModoNuevo();
                CargarOperadores();
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show("No se pudo guardar la cuenta: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
            finally
            {
                claveInicial = string.Empty;
                claveConfirmacion = string.Empty;
            }
        }

        private void btnRestablecerClave_Click(object sender, RoutedEventArgs e)
        {
            if (!_operadorSeleccionadoId.HasValue)
            {
                MessageBox.Show("Selecciona un operador primero.", "Aviso", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            string nuevaClave = pwdReset.Password;
            string confirmarClave = pwdResetConfirmar.Password;
            pwdReset.Clear();
            pwdResetConfirmar.Clear();

            try
            {
                if (!string.Equals(nuevaClave, confirmarClave, StringComparison.Ordinal))
                {
                    MessageBox.Show("La confirmación no coincide con la nueva contraseña.", "Validación", MessageBoxButton.OK, MessageBoxImage.Warning);
                    return;
                }

                bool requiereCambio = chkRequiereCambioReset.IsChecked == true;
                _servicio.RestablecerClave(_operadorSeleccionadoId.Value, nuevaClave, requiereCambio);

                MessageBox.Show(
                    "Contraseña restablecida correctamente. Comunique la credencial temporal por un canal seguro.",
                    "Contraseña restablecida",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);

                CargarOperadores();
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show("No se pudo restablecer la contraseña: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
            finally
            {
                nuevaClave = string.Empty;
                confirmarClave = string.Empty;
            }
        }
    }
}
