using System;
using System.Collections.Generic;
using System.Globalization;
using System.Windows;
using System.Windows.Input;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class HistorialComprobantesWindow : Window
    {
        private readonly long _idMiembro;
        private readonly string _nombreSocio;

        public HistorialComprobantesWindow(long idMiembro, string nombreSocio)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Abrir historial de comprobantes del socio");
            InitializeComponent();

            _idMiembro = idMiembro;
            _nombreSocio = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + idMiembro : nombreSocio.Trim();
            txtTituloSocio.Text = string.Format(
                CultureInfo.CurrentCulture,
                "Comprobantes de {0} (ID #{1})",
                _nombreSocio,
                _idMiembro);

            CargarHistorial();
        }

        private void CargarHistorial()
        {
            try
            {
                Miembro_Conexion conexion = new Miembro_Conexion();
                List<ComprobanteInterno> lista = conexion.ObtenerComprobantesPorMiembro(_idMiembro);
                dgComprobantes.ItemsSource = lista;
                txtResumenLista.Text = lista.Count == 0
                    ? "No se encontraron comprobantes registrados para este socio."
                    : string.Format(CultureInfo.CurrentCulture, "Total de comprobantes: {0}", lista.Count);
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                this.Close();
            }
            catch (Exception ex)
            {
                MessageBox.Show("Error al consultar comprobantes del socio: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void AbrirComprobanteSeleccionado()
        {
            ComprobanteInterno seleccionado = dgComprobantes.SelectedItem as ComprobanteInterno;
            if (seleccionado == null)
            {
                MessageBox.Show("Selecciona un pago de la lista para ver o reimprimir su comprobante.", "Aviso", MessageBoxButton.OK, MessageBoxImage.Information);
                return;
            }

            try
            {
                // Lectura en vivo por Id (solo lectura, sin generar otro cargo)
                Miembro_Conexion conexion = new Miembro_Conexion();
                ComprobanteInterno actualizado = conexion.ObtenerComprobantePorPagoId(seleccionado.IdPago);
                if (actualizado == null)
                {
                    MessageBox.Show("No se encontró el comprobante seleccionado.", "No encontrado", MessageBoxButton.OK, MessageBoxImage.Warning);
                    return;
                }

                ComprobanteWindow ventana = new ComprobanteWindow(actualizado, esReimpresion: true) { Owner = this };
                ventana.ShowDialog();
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
                MessageBox.Show("Error al consultar el comprobante: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnBuscarFolio_Click(object sender, RoutedEventArgs e)
        {
            string criterio = txtBuscarFolio.Text != null ? txtBuscarFolio.Text.Trim() : string.Empty;
            if (string.IsNullOrWhiteSpace(criterio))
            {
                CargarHistorial();
                return;
            }

            try
            {
                Miembro_Conexion conexion = new Miembro_Conexion();
                ComprobanteInterno encontrado = null;
                long idExtraido;
                if (FolioComprobante.TryExtraerIdPago(criterio, out idExtraido))
                {
                    encontrado = conexion.ObtenerComprobantePorFolio(criterio);
                }
                else
                {
                    encontrado = conexion.ObtenerComprobantePorReferencia(criterio);
                }

                if (encontrado == null)
                {
                    MessageBox.Show("No se encontró ningún comprobante con ese folio o referencia.", "Sin resultados", MessageBoxButton.OK, MessageBoxImage.Information);
                    return;
                }

                ComprobanteWindow ventana = new ComprobanteWindow(encontrado, esReimpresion: true) { Owner = this };
                ventana.ShowDialog();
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
                MessageBox.Show("Error al buscar comprobante: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnActualizar_Click(object sender, RoutedEventArgs e)
        {
            txtBuscarFolio.Text = string.Empty;
            CargarHistorial();
        }

        private void btnVerComprobante_Click(object sender, RoutedEventArgs e)
        {
            AbrirComprobanteSeleccionado();
        }

        private void dgComprobantes_MouseDoubleClick(object sender, MouseButtonEventArgs e)
        {
            if (dgComprobantes.SelectedItem is ComprobanteInterno)
            {
                AbrirComprobanteSeleccionado();
            }
        }

        private void btnCerrar_Click(object sender, RoutedEventArgs e)
        {
            this.Close();
        }
    }
}
