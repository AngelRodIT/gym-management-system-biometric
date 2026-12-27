using System;
using System.Windows;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class ComprobanteWindow : Window
    {
        private readonly ComprobanteInterno _comprobante;
        private readonly bool _esReimpresion;

        public ComprobanteWindow(ComprobanteInterno comprobante, bool esReimpresion = false)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Visualizar comprobante interno de pago");

            if (comprobante == null)
            {
                throw new ArgumentNullException(nameof(comprobante));
            }

            InitializeComponent();
            _comprobante = comprobante;
            _esReimpresion = esReimpresion;

            Title = string.Format(
                "Comprobante Interno {0}{1}",
                _comprobante.Folio,
                _esReimpresion ? " (Reimpresión)" : string.Empty);

            docViewerComprobante.Document = ComprobanteDocumentoBuilder.ConstruirFlowDocument(
                _comprobante,
                _esReimpresion);
        }

        private void btnImprimir_Click(object sender, RoutedEventArgs e)
        {
            long sesion = SesionOperador.Generacion;
            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Imprimir comprobante interno de pago");
                ComprobanteDocumentoBuilder.Imprimir(_comprobante, _esReimpresion);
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
                // El diálogo del sistema pudo fallar después de un bloqueo: el error no es de quien entró.
                if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion) return;
                MessageBox.Show("No se pudo imprimir el comprobante: " + ex.Message, "Error de impresión", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnCerrar_Click(object sender, RoutedEventArgs e)
        {
            this.Close();
        }
    }
}
