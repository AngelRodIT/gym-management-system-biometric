using System;
using System.Windows;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class ComprobanteVentaWindow : Window
    {
        private readonly Venta _venta;
        private readonly bool _esReimpresion;

        public ComprobanteVentaWindow(Venta venta, bool esReimpresion = false)
        {
            Autorizacion.Exigir(PermisoOperacion.VerVentas, "Ver comprobante de venta");
            if (venta == null) throw new ArgumentNullException(nameof(venta));

            InitializeComponent();
            _venta = venta;
            _esReimpresion = esReimpresion;
            Title = "Comprobante interno " + venta.Folio + (venta.Cancelada ? " (cancelada)" : esReimpresion ? " (reimpresión)" : string.Empty);
            docViewerComprobante.Document = ComprobanteVentaDocumento.Construir(venta, esReimpresion);
        }

        private void btnImprimir_Click(object sender, RoutedEventArgs e)
        {
            long sesion = SesionOperador.Generacion;
            try
            {
                Autorizacion.Exigir(PermisoOperacion.VerVentas, "Imprimir comprobante de venta");
                ComprobanteVentaDocumento.Imprimir(_venta, _esReimpresion);
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show(this, ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                // El diálogo del sistema pudo fallar después de un bloqueo: el error no es de quien entró.
                if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion) return;
                MessageBox.Show(this, "No se pudo imprimir el comprobante: " + ex.Message, "Error de impresión", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnCerrar_Click(object sender, RoutedEventArgs e)
        {
            Close();
        }
    }
}
