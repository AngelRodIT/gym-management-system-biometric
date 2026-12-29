using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>Configuración del gimnasio (solo administración): limpieza de socios, exportación y auditoría.</summary>
    public partial class ConfiguracionView : UserControl
    {
        private readonly LimpiezaSocios _limpieza = new LimpiezaSocios();
        private readonly ExportacionTrimestral _exportacion = new ExportacionTrimestral();
        private bool _cargando;

        /// <summary>Cambió el plazo o se borraron socios: el menú debe actualizar su aviso.</summary>
        public event EventHandler LimpiezaCambiada;

        public ConfiguracionView()
        {
            Autorizacion.Exigir(PermisoOperacion.ConfigurarSistema, "Abrir configuración");
            InitializeComponent();

            _cargando = true;
            for (int meses = LimpiezaSocios.MesesMinimo; meses <= LimpiezaSocios.MesesMaximo; meses++)
            {
                cmbMeses.Items.Add(meses + " meses");
            }

            cmbMeses.SelectedIndex = _limpieza.ObtenerMeses() - LimpiezaSocios.MesesMinimo;

            DateTime trimestreAnterior = DateTime.Today.AddMonths(-3);
            for (int anio = DateTime.Today.Year; anio >= Math.Min(_exportacion.ObtenerPrimerAnio(), trimestreAnterior.Year); anio--)
            {
                cmbAnio.Items.Add(anio);
            }

            // Lo habitual es exportar el último trimestre completo.
            cmbAnio.SelectedItem = trimestreAnterior.Year;
            cmbTrimestre.SelectedIndex = (trimestreAnterior.Month - 1) / 3;
            panelDevoluciones.Visibility = Autorizacion.TienePermisoActual(PermisoOperacion.DevolverCobros) ? Visibility.Visible : Visibility.Collapsed;
            panelUsuarios.Visibility = Autorizacion.TienePermisoActual(PermisoOperacion.GestionarOperadores) ? Visibility.Visible : Visibility.Collapsed;
            panelAuditoria.Visibility = Autorizacion.TienePermisoActual(PermisoOperacion.VerAuditoria) ? Visibility.Visible : Visibility.Collapsed;
            _cargando = false;

            MostrarPropuestos();
        }

        private void MostrarPropuestos()
        {
            int total = _limpieza.ContarPropuestos();
            txtPropuestos.Text = total == 0
                ? "Ningún socio cumple hoy la regla."
                : total == 1 ? "1 socio cumple hoy la regla." : total.ToString("N0", CultureInfo.CurrentCulture) + " socios cumplen hoy la regla.";
        }

        private void cmbMeses_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            if (_cargando) return;

            Ejecutar("No se guardó el plazo", () =>
            {
                try
                {
                    _limpieza.FijarMeses(cmbMeses.SelectedIndex + LimpiezaSocios.MesesMinimo);
                }
                catch
                {
                    // La lista muestra siempre el plazo realmente guardado.
                    _cargando = true;
                    try { cmbMeses.SelectedItem = e.RemovedItems.Cast<object>().FirstOrDefault(); }
                    finally { _cargando = false; }
                    throw;
                }

                MostrarPropuestos();
                LimpiezaCambiada?.Invoke(this, EventArgs.Empty);
            });
        }

        private void btnRevisar_Click(object sender, RoutedEventArgs e)
        {
            Ejecutar("No se pudo revisar la lista", () =>
            {
                new LimpiezaWindow { Owner = Window.GetWindow(this) }.ShowDialog();
                if (!SesionOperador.EstaAutenticado) return;
                MostrarPropuestos();
                LimpiezaCambiada?.Invoke(this, EventArgs.Empty);
            });
        }

        private async void btnExportar_Click(object sender, RoutedEventArgs e)
        {
            // La de quien pide la exportación: si entra otro operador mientras se elige la carpeta o antes de empezar, no se exporta (#120).
            long sesion = SesionOperador.Generacion;
            int anio = (int)cmbAnio.SelectedItem;
            int trimestre = cmbTrimestre.SelectedIndex + 1;
            string carpeta;
            using (var dialogo = new System.Windows.Forms.FolderBrowserDialog { Description = "Elige dónde guardar los archivos CSV" })
            {
                if (dialogo.ShowDialog() != System.Windows.Forms.DialogResult.OK) return;
                carpeta = dialogo.SelectedPath;
            }

            if (ExportacionTrimestral.NombresArchivos(anio, trimestre).Any(n => File.Exists(Path.Combine(carpeta, n))) &&
                MessageBox.Show("La carpeta ya tiene archivos de ese trimestre. ¿Reemplazarlos?", "Exportar datos",
                    MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes)
            {
                return;
            }

            await ExportarAsync(carpeta, anio, trimestre, sesion);
        }

        private async Task ExportarAsync(string carpeta, int anio, int trimestre, long sesion)
        {
            btnExportar.IsEnabled = false;
            txtExportacion.Visibility = Visibility.Visible;
            txtExportacion.SetResourceReference(TextBlock.ForegroundProperty, "Ink2");
            txtExportacion.Text = "Exportando…";
            try
            {
                ResultadoExportacion r = await Task.Run(() => _exportacion.Exportar(carpeta, anio, trimestre, sesion));
                txtExportacion.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                txtExportacion.Text = string.Format(CultureInfo.CurrentCulture, "Listo: {0:N0} pagos y {1:N0} visitas en {2}", r.Pagos, r.Visitas, carpeta);
                if (r.Aviso != null)
                {
                    txtExportacion.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                    txtExportacion.Text = r.Aviso;
                }
            }
            catch (ExportacionIncompletaException ex)
            {
                txtExportacion.SetResourceReference(TextBlock.ForegroundProperty, "Bad");
                txtExportacion.Text = "No se completó la exportación: " + ex.Message;
            }
            catch (Exception ex)
            {
                txtExportacion.SetResourceReference(TextBlock.ForegroundProperty, "Bad");
                txtExportacion.Text = "No se exportó: " + ex.Message + (ex is IOException ? " Si un archivo está abierto en Excel, ciérralo e inténtalo de nuevo." : string.Empty);
            }
            finally
            {
                btnExportar.IsEnabled = true;
            }
        }

        private void btnDevoluciones_Click(object sender, RoutedEventArgs e)
        {
            Ejecutar("No se pudieron abrir las devoluciones", () =>
            {
                Autorizacion.Exigir(PermisoOperacion.DevolverCobros, "Gestionar devoluciones de membresías y ventas");
                DevolucionesWindow ventana = new DevolucionesWindow();
                if (!SesionOperador.EstaAutenticado) return;
                ventana.Owner = Window.GetWindow(this);
                ventana.ShowDialog();
            });
        }

        private void usuariosButton_Click(object sender, RoutedEventArgs e)
        {
            Ejecutar("No se pudieron abrir los usuarios", () =>
            {
                Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Administrar usuarios y roles");
                UsuariosWindow ventana = new UsuariosWindow();
                if (!SesionOperador.EstaAutenticado) return; // El bloqueo ya la cerró (#125).
                ventana.Owner = Window.GetWindow(this);
                ventana.ShowDialog();
            });
        }

        private void auditoriaButton_Click(object sender, RoutedEventArgs e)
        {
            Ejecutar("No se pudo abrir la auditoría", () =>
            {
                AuditoriaWindow ventana = new AuditoriaWindow();
                // Se bloqueó con un mensaje de la propia apertura a la vista: la ventana ya está cerrada y no se puede mostrar (#125).
                if (!SesionOperador.EstaAutenticado) return;
                ventana.Owner = Window.GetWindow(this);
                ventana.ShowDialog();
            });
        }

        private static void Ejecutar(string titulo, Action accion)
        {
            try
            {
                accion();
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado) MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                MessageBox.Show(titulo + ": " + ex.Message, "Configuración", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }
    }
}
