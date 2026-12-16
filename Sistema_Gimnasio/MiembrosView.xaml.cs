using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Navigation;
using System.Windows.Shapes;
using Gym_System.Core;
using Gym_System.Data;
using Sistema_Gimnasio.Seguridad;

namespace Sistema_Gimnasio.Views
{
  
    public partial class MiembrosView : UserControl
    {
        public MiembrosView()
        {
            InitializeComponent();
            CargarMiembros();

        }
        private void CargarMiembros()
        {
            try
            {
                Miembro_Conexion conexion = new Miembro_Conexion();
                DataTable dt = conexion.ObtenerMiembros();

                if (dt != null)
                {
                    membersDataGrid.ItemsSource = null;
                    membersDataGrid.ItemsSource = dt.DefaultView;
                }
                else
                {
                    System.Windows.MessageBox.Show("La tabla devuelta es null.");
                }
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("Error al cargar miembros: " + ex.Message);
            }
        }






        // Lógica para agregar miembro 
        private void addButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.AltaSocio, "Registrar nuevo socio");
                using (FormAgregar formAgregar = new FormAgregar())
                {
                    RegistroFormulariosAbiertos.Registrar(formAgregar);
                    formAgregar.ShowDialog();
                }

                if (SesionOperador.EstaAutenticado)
                {
                    CargarMiembros();
                }
            }
            catch (AutorizacionException ex)
            {
                System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

         private void membersDataGrid_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
           
        }

        // Lógica para buscar un miembro con el buscador
        private void txtSearch_TextChanged(object sender, TextChangedEventArgs e)
        {
            string filtro = txtSearch.Text.Trim().ToLower().Replace("'", "''");

            if (string.IsNullOrEmpty(filtro))
            {
                CargarMiembros();
                return;
            }

            try
            {
                Miembro_Conexion conexion = new Miembro_Conexion();
                DataTable dt = conexion.ObtenerMiembros();

                if (dt != null)
                {
                    DataView dv = dt.DefaultView;

                    dv.RowFilter = $"nombre LIKE '%{filtro}%'"; 

                    membersDataGrid.ItemsSource = null;
                    membersDataGrid.ItemsSource = dv; 
                }
                else
                {
                    System.Windows.MessageBox.Show("No se pudo obtener la lista de miembros.");
                }
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("Error al filtrar miembros: " + ex.Message);
            }
        }
        // Lógica para editar un miembro
        private void editButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Editar socio");

                if (membersDataGrid.SelectedItem is DataRowView selectedRow)
                {
                    long idUsuario = (long)selectedRow.Row["id"];
                    using (FormEditar formEditar = new FormEditar(idUsuario))
                    {
                        RegistroFormulariosAbiertos.Registrar(formEditar);
                        formEditar.ShowDialog();
                    }

                    if (SesionOperador.EstaAutenticado)
                    {
                        CargarMiembros();
                    }
                }
                else
                {
                    System.Windows.MessageBox.Show("Seleccione un miembro para editar.");
                }
            }
            catch (AutorizacionException ex)
            {
                System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }
        private void trashButton_Loaded(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn)
            {
                bool puedeEliminar = Autorizacion.TienePermisoActual(PermisoOperacion.EliminarSocio);
                btn.Visibility = puedeEliminar ? Visibility.Visible : Visibility.Collapsed;
                btn.IsEnabled = puedeEliminar;
            }
        }

        // Lógica para borrar un miembro (solo administración)
        private void trashButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EliminarSocio, "Eliminar socio");
            }
            catch (AutorizacionException ex)
            {
                System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            if (membersDataGrid.SelectedItem is DataRowView selectedRow)
            {
                long idUsuario = (long)selectedRow.Row["id"];

                // Mostrar confirmación
                MessageBoxResult result = System.Windows.MessageBox.Show(
                    "¿Estás seguro que deseas eliminar este usuario?",
                    "Confirmación",
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning
                );

                if (result == MessageBoxResult.Yes)
                {
                    try
                    {
                        Miembro_Conexion conexion = new Miembro_Conexion();
                        bool eliminado = conexion.EliminarUsuario(idUsuario);

                        if (eliminado)
                        {
                            BiometricApp.BiometricCache.Invalidar();
                            System.Windows.MessageBox.Show("Usuario eliminado correctamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                            CargarMiembros(); // recarga la tabla
                        }
                        else
                        {
                            System.Windows.MessageBox.Show("No se pudo eliminar el usuario.", "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                        }
                    }
                    catch (AutorizacionException ex)
                    {
                        System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                    }
                    catch (Exception ex)
                    {
                        System.Windows.MessageBox.Show("Error al eliminar el usuario: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                    }
                }
            }
            else
            {
                System.Windows.MessageBox.Show("Selecciona un usuario primero.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Exclamation);
            }
        }

        private void payButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Cobrar plan de membresía");

                if (membersDataGrid.SelectedItem is DataRowView selectedRow)
                {
                    long idUsuario = (long)selectedRow.Row["id"];

                    // Abrir la nueva ventana WPF como ventana emergente
                    PagoButWindow pagoWindow = new PagoButWindow(idUsuario);
                    pagoWindow.ShowDialog();

                    // Actualizar los estados de los miembros tras el pago y refrescar el DataGrid
                    ActualizarEstados_Automatico();
                }
                else
                {
                    System.Windows.MessageBox.Show("Seleccione un miembro para registrar el pago.");
                }
            }
            catch (AutorizacionException ex)
            {
                System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

        private void receiptButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Consultar comprobantes del socio");

                if (membersDataGrid.SelectedItem is DataRowView selectedRow)
                {
                    long idUsuario = (long)selectedRow.Row["id"];
                    string nombreSocio = selectedRow.Row["nombre"] != DBNull.Value
                        ? selectedRow.Row["nombre"].ToString()
                        : ("Socio #" + idUsuario);

                    HistorialComprobantesWindow historialWindow = new HistorialComprobantesWindow(idUsuario, nombreSocio);
                    historialWindow.ShowDialog();
                }
                else
                {
                    System.Windows.MessageBox.Show("Seleccione un miembro para consultar sus comprobantes.");
                }
            }
            catch (AutorizacionException ex)
            {
                System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }


        private void ActualizarEstados_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Actualizar estados de vigencia de socios");

                Miembro_Conexion conexion = new Miembro_Conexion();
                int actualizados = conexion.ActualizarEstadosMasivo();
                BiometricApp.BiometricCache.Invalidar();

                System.Windows.MessageBox.Show("Estados actualizados correctamente (" + actualizados + " registros).");
                CargarMiembros(); // Método que refresca el DataGrid
            }
            catch (AutorizacionException ex)
            {
                System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("Error al actualizar estados: " + ex.Message);
            }
        }

        private void ActualizarEstados_Automatico()
        {
            try
            {
                if (!Autorizacion.TienePermisoActual(PermisoOperacion.EditarSocio))
                {
                    return;
                }

                Miembro_Conexion conexion = new Miembro_Conexion();
                conexion.ActualizarEstadosMasivo();
                BiometricApp.BiometricCache.Invalidar();
                CargarMiembros(); // Refresca el DataGrid
            }
            catch (Exception)
            {
                // Silencioso en modo automático para evitar popups repetitivos
            }
        }



    }
}
