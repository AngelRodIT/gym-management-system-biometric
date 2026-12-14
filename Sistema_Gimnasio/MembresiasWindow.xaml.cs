using System;
using System.Data;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;
using Gym_System.Data;

namespace Sistema_Gimnasio.Views
{
    public partial class MembresiasView : UserControl
    {
        public MembresiasView()
        {
            InitializeComponent();
            CargarMembresia();
        }

        private void retireButton_Click(object sender, RoutedEventArgs e)
        {
            DataRowView selectedRow = (sender as FrameworkElement)?.DataContext as DataRowView
                                      ?? membershipsDataGrid.SelectedItem as DataRowView;

            if (selectedRow == null)
            {
                System.Windows.MessageBox.Show(
                    "Selecciona un plan primero.",
                    "Advertencia",
                    MessageBoxButton.OK,
                    MessageBoxImage.Exclamation
                );
                return;
            }

            if (!long.TryParse(selectedRow.Row["id"]?.ToString(), out long idMembresia))
            {
                System.Windows.MessageBox.Show(
                    "ID de plan no válido.",
                    "Error",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error
                );
                return;
            }

            string nombrePlan = selectedRow.Row["Nombre"]?.ToString() ?? string.Empty;
            bool estaActiva = selectedRow.Row.Table.Columns.Contains("activa")
                              && selectedRow.Row["activa"] != DBNull.Value
                              && Convert.ToBoolean(selectedRow.Row["activa"]);

            if (!estaActiva)
            {
                System.Windows.MessageBox.Show(
                    $"El plan \"{nombrePlan}\" ya se encuentra retirado.",
                    "Plan retirado",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information
                );
                return;
            }

            try
            {
                Membresias_conexion conexion = new Membresias_conexion();
                int sociosVigentes = conexion.ContarSociosVigentesPorMembresia(idMembresia);
                string mensajeConfirmacion = Membresias_conexion.ConstruirMensajeConfirmacionRetiro(nombrePlan, sociosVigentes);

                MessageBoxResult result = System.Windows.MessageBox.Show(
                    mensajeConfirmacion,
                    "Confirmar retiro de plan",
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning
                );

                if (result == MessageBoxResult.Yes)
                {
                    bool retirado = conexion.RetirarMembresia(idMembresia);

                    if (retirado)
                    {
                        System.Windows.MessageBox.Show(
                            "Plan retirado correctamente. Ya no aparecerá en cobros nuevos y se conservaron los pagos, montos y vigencias existentes.",
                            "Plan retirado",
                            MessageBoxButton.OK,
                            MessageBoxImage.Information
                        );
                        CargarMembresia();
                    }
                    else
                    {
                        System.Windows.MessageBox.Show(
                            "No se pudo retirar el plan. Verifica si ya fue retirado anteriormente.",
                            "Aviso",
                            MessageBoxButton.OK,
                            MessageBoxImage.Warning
                        );
                        CargarMembresia();
                    }
                }
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show(
                    $"Error al retirar el plan: {ex.Message}",
                    "Error",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error
                );
            }
        }

        private void chkMostrarRetiradas_Changed(object sender, RoutedEventArgs e)
        {
            if (!IsLoaded || membershipsDataGrid == null)
            {
                return;
            }

            CargarMembresia();
        }

        private void membersDataGrid_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
        }

        private void editButton_Click(object sender, RoutedEventArgs e)
        {
        }

        // Botón de agregar membresía
        private void addButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Membresias_agregar membresia = new Membresias_agregar();

                membresia.Nombre = txtNombre.Text;

                if (!int.TryParse(txtDuracion.Text, out int duracion))
                {
                    MessageBox.Show("La duración debe ser un número.");
                    return;
                }
                membresia.Duracion = duracion;

                if (!decimal.TryParse(txtPrecio.Text, out decimal precio))
                {
                    MessageBox.Show("El precio debe ser un número válido.");
                    return;
                }
                membresia.Precio = precio;

                // Obtener la unidad de duración desde el ComboBox
                membresia.UnidadDuracion = ((ComboBoxItem)cbUnidadTiempo.SelectedItem).Content.ToString();

                Membresias_conexion conexion = new Membresias_conexion();
                conexion.InsertarMembresia(membresia);

                MessageBox.Show("Membresía agregada correctamente.");
                CargarMembresia();
            }
            catch (Exception ex)
            {
                MessageBox.Show("Error al agregar la membresía: " + ex.Message);
            }
        }

        private void CargarMembresia()
        {
            try
            {
                bool incluirRetiradas = chkMostrarRetiradas == null || chkMostrarRetiradas.IsChecked == true;
                Membresias_conexion conexion = new Membresias_conexion();
                DataTable dt = conexion.ObtenerMembresia(incluirRetiradas);

                if (dt != null)
                {
                    membershipsDataGrid.ItemsSource = null;
                    membershipsDataGrid.ItemsSource = dt.DefaultView;
                }
                else
                {
                    System.Windows.MessageBox.Show("La tabla devuelta es null.");
                }
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("Error al cargar membresías: " + ex.Message);
            }
        }

        private void membershipsDataGrid_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
        }
    }
}
