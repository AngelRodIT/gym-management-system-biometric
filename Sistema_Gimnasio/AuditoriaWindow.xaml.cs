using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class AuditoriaWindow : Window
    {
        public AuditoriaWindow()
        {
            Autorizacion.Exigir(PermisoOperacion.VerAuditoria, "Abrir consulta de auditoría");
            InitializeComponent();
            CargarDatos();
        }

        private void CargarDatos()
        {
            // Tras un mensaje que cerró el bloqueo ya no hay sesión (#125).
            if (!SesionOperador.EstaAutenticado) return;

            try
            {
                string categoriaSel = ((ComboBoxItem)cmbCategoria.SelectedItem)?.Content?.ToString();
                string categoria = string.IsNullOrWhiteSpace(categoriaSel) || categoriaSel == "TODAS"
                    ? null
                    : categoriaSel;

                string trimestre = string.IsNullOrWhiteSpace(txtTrimestre.Text)
                    ? null
                    : txtTrimestre.Text.Trim().ToUpperInvariant();

                bool incluirArchivados = chkIncluirArchivados.IsChecked == true;

                List<EventoAuditoria> eventos = Auditoria.Consultar(
                    desdeUtc: null,
                    hastaUtc: null,
                    categoria: categoria,
                    trimestre: trimestre,
                    incluirArchivados: incluirArchivados,
                    limite: 500);

                dgEventos.ItemsSource = null;
                dgEventos.ItemsSource = eventos;

                List<ResumenTrimestreAuditoria> resumen = Auditoria.ObtenerResumenTrimestral();
                dgTrimestres.ItemsSource = null;
                dgTrimestres.ItemsSource = resumen;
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
                MessageBox.Show("Error al consultar auditoría: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnConsultar_Click(object sender, RoutedEventArgs e)
        {
            CargarDatos();
        }

        private void btnArchivarTrimestre_Click(object sender, RoutedEventArgs e)
        {
            ResumenTrimestreAuditoria seleccionado = dgTrimestres.SelectedItem as ResumenTrimestreAuditoria;
            if (seleccionado == null)
            {
                MessageBox.Show("Selecciona un trimestre en la tabla inferior.", "Aviso", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            if (seleccionado.EventosPendientesArchivo <= 0)
            {
                MessageBox.Show(
                    "El trimestre " + seleccionado.Trimestre + " ya se encuentra marcado como archivado/revisado.",
                    "Información",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
                return;
            }

            MessageBoxResult confirmar = MessageBox.Show(
                string.Format(
                    "¿Marcar como archivado/revisado el trimestre {0} ({1} evento(s) pendientes)?\n\n" +
                    "Esta acción NO borra ningún registro de auditoría; únicamente registra la revisión trimestral.",
                    seleccionado.Trimestre,
                    seleccionado.EventosPendientesArchivo),
                "Confirmar revisión trimestral",
                MessageBoxButton.YesNo,
                MessageBoxImage.Question);

            if (confirmar != MessageBoxResult.Yes)
            {
                return;
            }

            try
            {
                int marcados = Auditoria.ArchivarTrimestre(seleccionado.Trimestre);
                MessageBox.Show(
                    string.Format("Trimestre {0} revisado y archivado ({1} eventos marcados, 0 eliminados).", seleccionado.Trimestre, marcados),
                    "Archivado trimestral",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
                CargarDatos();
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
                MessageBox.Show("No se pudo archivar el trimestre: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }
    }
}
