using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;
using Gym_System.Data;

namespace Sistema_Gimnasio.Views
{
    public partial class MembresiasView : UserControl
    {
        private long? _idPlanEnEdicion;

        public MembresiasView()
        {
            InitializeComponent();
            AplicarPermisosVista();
            CargarMembresia();
        }

        private void AplicarPermisosVista()
        {
            bool puedeCrearOEditar = Autorizacion.TienePermisoActual(PermisoOperacion.CrearPlan)
                                     || Autorizacion.TienePermisoActual(PermisoOperacion.EditarPlan);
            if (addButton != null)
            {
                addButton.IsEnabled = puedeCrearOEditar;
            }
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
                // Antes de autorizar: después podría ser ya otra sesión de la misma cuenta (#132).
                long sesion = SesionOperador.Generacion;
                Autorizacion.Exigir(PermisoOperacion.RetirarPlan, "Retirar plan de membresía", sesion);

                Membresias_conexion conexion = new Membresias_conexion { SesionEsperada = sesion };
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
                    // La pregunta puede seguir abierta tras un relevo: solo vale en la sesión en que se hizo (#122).
                    if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
                    {
                        if (SesionOperador.EstaAutenticado)
                        {
                            System.Windows.MessageBox.Show(
                                "No se retiró el plan: la sesión cambió antes de confirmar. Vuelve a intentarlo desde Membresías.",
                                "Retirar plan",
                                MessageBoxButton.OK,
                                MessageBoxImage.Warning
                            );
                        }

                        return;
                    }

                    bool retirado = conexion.RetirarMembresia(idMembresia);

                    if (retirado)
                    {
                        System.Windows.MessageBox.Show(
                            "Plan retirado correctamente. Ya no aparecerá en cobros nuevos y se conservaron los pagos, montos y vigencias existentes.",
                            "Plan retirado",
                            MessageBoxButton.OK,
                            MessageBoxImage.Information
                        );
                        LimpiarFormularioEdicion();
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
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(
                        ex.Message,
                        "Acceso denegado",
                        MessageBoxButton.OK,
                        MessageBoxImage.Warning
                    );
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
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EditarPlan, "Editar plan de membresía");

                DataRowView selectedRow = (sender as FrameworkElement)?.DataContext as DataRowView
                                          ?? membershipsDataGrid.SelectedItem as DataRowView;

                if (selectedRow == null || !long.TryParse(selectedRow.Row["id"]?.ToString(), out long idPlan))
                {
                    MessageBox.Show("Selecciona un plan válido para editar.", "Aviso", MessageBoxButton.OK, MessageBoxImage.Warning);
                    return;
                }

                _idPlanEnEdicion = idPlan;
                addButton.Content = "Guardar cambios";
                txtTituloFormularioPlan.Text = "Editar plan: " + selectedRow.Row["Nombre"];
                barraEdicion.Visibility = Visibility.Visible;
                txtNombre.Text = selectedRow.Row["Nombre"]?.ToString() ?? string.Empty;
                txtDuracion.Text = selectedRow.Row["Duracion"]?.ToString() ?? string.Empty;
                txtPrecio.Text = selectedRow.Row["Precio"] != DBNull.Value
                    ? Convert.ToDecimal(selectedRow.Row["Precio"]).ToString("0.00", CultureInfo.InvariantCulture)
                    : string.Empty;

                string unidad = selectedRow.Row["UnidadDuracion"]?.ToString() ?? "Días";
                for (int i = 0; i < cbUnidadTiempo.Items.Count; i++)
                {
                    ComboBoxItem item = cbUnidadTiempo.Items[i] as ComboBoxItem;
                    if (item != null && string.Equals(item.Content?.ToString(), unidad, StringComparison.OrdinalIgnoreCase))
                    {
                        cbUnidadTiempo.SelectedIndex = i;
                        break;
                    }
                }

                MessageBox.Show(
                    "Plan cargado en el formulario para edición. Modifica los campos y pulsa 'Guardar cambios' (o 'Cancelar edición' para descartarlos).",
                    "Modo edición de plan",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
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
                MessageBox.Show("Error al preparar edición del plan: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        // Botón de agregar o guardar edición de membresía
        private void addButton_Click(object sender, RoutedEventArgs e)
        {
            long sesion = SesionOperador.Generacion;
            try
            {
                Membresias_agregar membresia = new Membresias_agregar();

                membresia.Nombre = txtNombre.Text;

                if (!int.TryParse(txtDuracion.Text, out int duracion) || duracion <= 0)
                {
                    MessageBox.Show("La duración debe ser un número entero mayor a cero.");
                    return;
                }
                membresia.Duracion = duracion;

                if (!decimal.TryParse(txtPrecio.Text, NumberStyles.Number, CultureInfo.InvariantCulture, out decimal precio)
                    && !decimal.TryParse(txtPrecio.Text, out precio))
                {
                    MessageBox.Show("El precio debe ser un número válido.");
                    return;
                }
                if (precio < Membresias_conexion.PrecioMinimo)
                {
                    MessageBox.Show("El precio no puede ser negativo. Usa 0 para un plan de cortesía.");
                    return;
                }
                membresia.Precio = precio;

                ComboBoxItem unidadSeleccionada = cbUnidadTiempo.SelectedItem as ComboBoxItem;
                membresia.UnidadDuracion = unidadSeleccionada != null ? unidadSeleccionada.Content.ToString() : "Días";

                Membresias_conexion conexion = new Membresias_conexion { SesionEsperada = sesion };
                if (_idPlanEnEdicion.HasValue)
                {
                    membresia.id = _idPlanEnEdicion.Value;
                    bool editado = conexion.EditarMembresia(membresia);
                    if (editado)
                    {
                        MessageBox.Show("Membresía actualizada correctamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                        LimpiarFormularioEdicion();
                        CargarMembresia();
                    }
                    else
                    {
                        MessageBox.Show("No se pudo actualizar la membresía seleccionada.", "Aviso", MessageBoxButton.OK, MessageBoxImage.Warning);
                    }
                }
                else
                {
                    conexion.InsertarMembresia(membresia);
                    MessageBox.Show("Membresía agregada correctamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                    LimpiarFormularioEdicion();
                    CargarMembresia();
                }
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
                MessageBox.Show("Error al guardar la membresía: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnCancelarEdicion_Click(object sender, RoutedEventArgs e)
        {
            LimpiarFormularioEdicion();
        }

        private void LimpiarFormularioEdicion()
        {
            _idPlanEnEdicion = null;
            addButton.Content = "Agregar membresía";
            barraEdicion.Visibility = Visibility.Collapsed;
            txtNombre.Text = string.Empty;
            txtDuracion.Text = string.Empty;
            txtPrecio.Text = string.Empty;
        }

        private void CargarMembresia()
        {
            // Tras un mensaje que cerró el bloqueo ya no hay sesión (#125).
            if (!SesionOperador.EstaAutenticado) return;

            try
            {
                bool incluirRetiradas = chkMostrarRetiradas == null || chkMostrarRetiradas.IsChecked == true;
                Membresias_conexion conexion = new Membresias_conexion();
                DataTable dt = conexion.ObtenerMembresia(incluirRetiradas);

                if (dt != null)
                {
                    AgregarColumnasReporte(dt);
                    dt.DefaultView.Sort = (membershipsDataGrid.ItemsSource as DataView)?.Sort ?? "id DESC";
                    FiltroTabla.Aplicar(dt.DefaultView, txtSearch.Text);

                    membershipsDataGrid.ItemsSource = dt.DefaultView;
                }
                else
                {
                    System.Windows.MessageBox.Show("La tabla devuelta es null.");
                }
            }
            catch (AutorizacionException ex)
            {
                membershipsDataGrid.ItemsSource = null;
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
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

        // Socios vigentes e importe esperado de cada plan (reporte de Pagos_conexion).
        private static void AgregarColumnasReporte(DataTable dt)
        {
            CultureInfo mexico = CultureInfo.GetCultureInfo("es-MX");
            Dictionary<long, Pagos_agregar> activos = new Dictionary<long, Pagos_agregar>();
            try
            {
                foreach (Pagos_agregar p in new Pagos_conexion().ObtenerReporteMembresiasActivos())
                {
                    if (p.IdMembresia.HasValue)
                    {
                        activos[p.IdMembresia.Value] = p;
                    }
                }
            }
            catch (Exception)
            {
                // Sin permiso de reportes: la tabla muestra "—" en socios y esperado.
            }

            foreach (string nombre in new[] { "SociosTexto", "EsperadoTexto" })
            {
                if (!dt.Columns.Contains(nombre))
                {
                    dt.Columns.Add(nombre, typeof(string));
                }
            }

            foreach (DataRow fila in dt.Rows)
            {
                Pagos_agregar dato;
                long id = Convert.ToInt64(fila["id"]);
                if (activos.TryGetValue(id, out dato))
                {
                    fila["SociosTexto"] = dato.TotalUsuarios.ToString("N0", mexico);
                    fila["EsperadoTexto"] = dato.TotalEsperado.ToString("C2", mexico);
                }
                else if (activos.Count > 0)
                {
                    fila["SociosTexto"] = "0";
                    fila["EsperadoTexto"] = (0m).ToString("C2", mexico);
                }
                else
                {
                    fila["SociosTexto"] = "—";
                    fila["EsperadoTexto"] = "—";
                }
            }
        }
        private void txtSearch_TextChanged(object sender, TextChangedEventArgs e)
        {
            FiltroTabla.Aplicar(membershipsDataGrid?.ItemsSource as DataView, ((TextBox)sender).Text);
        }
    }
}
