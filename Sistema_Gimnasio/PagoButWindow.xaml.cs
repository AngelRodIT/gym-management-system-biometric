using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;
using Gym_System.Data;

namespace Sistema_Gimnasio
{
    public partial class PagoButWindow : Window
    {
        private readonly long _idMiembro;
        private readonly ControlReintentoCobro _controlReintento = new ControlReintentoCobro();
        private bool _cobroEnCurso;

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
            if (_cobroEnCurso)
            {
                return;
            }

            if (cmbMembresias.SelectedItem is Membresias_agregar seleccionada)
            {
                Button boton = sender as Button;
                _cobroEnCurso = true;
                if (boton != null)
                {
                    boton.IsEnabled = false;
                }

                try
                {
                    Autorizacion.Exigir(
                        PermisoOperacion.CobrarPlan,
                        "Cobrar plan de membresía");

                    DateTime fechaPago = datePickerPago.SelectedDate ?? DateTime.Today;
                    Miembro_Conexion conexion = new Miembro_Conexion();

                    long idMembresia = seleccionada.id;
                    decimal monto = seleccionada.Precio;

                    // Genera una única referencia GUID por intento de cobro y la reutiliza si el operador
                    // reintenta tras un error o respuesta incierta (evita cobros o extensiones duplicadas).
                    string referenciaOperacion = _controlReintento.ObtenerOReutilizarReferencia(
                        _idMiembro,
                        idMembresia,
                        fechaPago,
                        monto);

                    // Registro atómico transaccional e idempotente: valida CobrarPlan en Core, calcula vigencia bajo bloqueo SQL,
                    // vincula el pago al socio con referencia única e instantánea histórica del plan, actualiza estado Activo
                    // y persiste el evento COBRO_PLAN en una sola transacción.
                    bool exito = conexion.RegistrarPago(_idMiembro, idMembresia, fechaPago, monto, referenciaOperacion);

                    if (exito)
                    {
                        ResultadoRegistroPago detalle = conexion.UltimoResultadoPago;
                        _controlReintento.ConfirmarCompletado();
                        BiometricApp.BiometricCache.Invalidar();

                        string mensaje = (detalle != null && detalle.FueReintentoIdempotente)
                            ? string.Format(
                                CultureInfo.CurrentCulture,
                                "El cobro ya había sido confirmado previamente (Pago #{0}, Ref: {1}). No se duplicó el pago ni la vigencia.",
                                detalle.IdPago,
                                detalle.ReferenciaOperacion)
                            : "Pago registrado exitosamente.";

                        MessageBox.Show(mensaje, "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                        this.Close();
                    }
                    else
                    {
                        _controlReintento.Reiniciar();
                        MessageBox.Show("No se pudo registrar el pago. Verifica que el socio exista y que el plan seleccionado siga activo.", "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                        CargarComboMembresias();
                    }
                }
                catch (ConflictoReferenciaOperacionException ex)
                {
                    _controlReintento.Reiniciar();
                    MessageBox.Show(ex.Message, "Conflicto de operación", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                catch (AutorizacionException ex)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                catch (Exception ex)
                {
                    // Se conserva _controlReintento con la misma referencia GUID para que el siguiente intento
                    // sea idempotente si SQL Server sí alcanzó a confirmar la operación original.
                    MessageBox.Show(
                        "Error o respuesta incierta al registrar el pago: " + ex.Message
                        + "\n\nSi reintentas este mismo cobro, se reutilizará la misma referencia de operación para evitar duplicados.",
                        "Error",
                        MessageBoxButton.OK,
                        MessageBoxImage.Error);
                }
                finally
                {
                    _cobroEnCurso = false;
                    if (boton != null)
                    {
                        boton.IsEnabled = true;
                    }
                }
            }
            else
            {
                MessageBox.Show("Selecciona una membresía.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

    }
}
