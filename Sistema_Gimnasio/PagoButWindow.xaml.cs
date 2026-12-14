using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Windows;
using Gym_System.Core;
using Gym_System.Data;

namespace Sistema_Gimnasio
{
    public partial class PagoButWindow : Window
    {
        private long _idMiembro;

        public PagoButWindow(long idMiembro)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Abrir cobro de plan");
            InitializeComponent();
            _idMiembro = idMiembro;

            CargarComboMembresias();
            datePickerPago.SelectedDate = DateTime.Today;
        }

        private void CargarComboMembresias()
        {
            try
            {
                Membresias_conexion conexion = new Membresias_conexion();
                List<Membresias_agregar> membresias = conexion.ObtenerMembresiasActivas();
                cmbMembresias.ItemsSource = membresias;
                cmbMembresias.DisplayMemberPath = "Nombre";
                cmbMembresias.SelectedValuePath = "id";
            }
            catch (AutorizacionException ex)
            {
                MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                MessageBox.Show("Error al cargar membresías: " + ex.Message);
            }
        }

        private void cmbMembresias_SelectionChanged(object sender, System.Windows.Controls.SelectionChangedEventArgs e)
        {
            if (cmbMembresias.SelectedItem is Membresias_agregar seleccionada)
            {
                txtPrecio.Text = seleccionada.Precio.ToString("C");
            }
        }

        private void regPagoButton_Click(object sender, RoutedEventArgs e)
        {
            if (cmbMembresias.SelectedItem is Membresias_agregar seleccionada)
            {
                try
                {
                    OperadorAutenticado operador = Autorizacion.Exigir(
                        PermisoOperacion.CobrarPlan,
                        "Cobrar plan de membresía");

                    DateTime fechaPago = datePickerPago.SelectedDate ?? DateTime.Today;
                    Miembro_Conexion conexion = new Miembro_Conexion();

                    long idMembresia = seleccionada.id;
                    decimal monto = seleccionada.Precio;

                    // Registro atómico transaccional: calcula vigencia restante bajo bloqueo SQL,
                    // actualiza fechas del miembro, estado Activo e inserta pago en una sola transacción.
                    bool exito = conexion.RegistrarPago(_idMiembro, idMembresia, fechaPago, monto);

                    if (exito)
                    {
                        try
                        {
                            string detalle = string.Format(
                                CultureInfo.InvariantCulture,
                                "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}",
                                _idMiembro,
                                idMembresia,
                                seleccionada.Nombre,
                                monto,
                                fechaPago);

                            Auditoria.Registrar(
                                CategoriaAuditoria.Cobro,
                                OperacionAuditoria.CobroPlan,
                                entidad: "Pago",
                                entidadId: null,
                                motivo: null,
                                detalle: detalle,
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);
                        }
                        catch
                        {
                            // El cobro ya se confirmó; si falla el registro auxiliar de auditoría, no impedir la notificación de cobro.
                        }

                        BiometricApp.BiometricCache.Invalidar();
                        MessageBox.Show("Pago registrado exitosamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                        this.Close();
                    }
                    else
                    {
                        MessageBox.Show("No se pudo registrar el pago. Verifica que el socio exista y que el plan seleccionado siga activo.", "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                        CargarComboMembresias();
                    }
                }
                catch (AutorizacionException ex)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                catch (Exception ex)
                {
                    MessageBox.Show("Error al registrar el pago: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                }
            }
            else
            {
                MessageBox.Show("Selecciona una membresía.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

    }
}
