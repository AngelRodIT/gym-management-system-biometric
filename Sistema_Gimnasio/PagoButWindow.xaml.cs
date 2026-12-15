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

                    // Obtiene o reutiliza la referencia GUID almacenada a nivel de aplicación
                    // (clave socio + plan + importe + fecha), sobreviviendo a cierres o bloqueos por inactividad.
                    bool eraPendiente;
                    string referenciaOperacion = _controlReintento.ObtenerOReutilizarReferencia(
                        _idMiembro,
                        idMembresia,
                        fechaPago,
                        monto,
                        out eraPendiente);

                    if (eraPendiente)
                    {
                        // Antes de cobrar con una referencia pendiente, verificar en SQL si ya se confirmó.
                        PagoRegistrado pagoPrevio = conexion.ObtenerPagoPorReferencia(referenciaOperacion);
                        if (pagoPrevio != null)
                        {
                            _controlReintento.ConfirmarCompletado(_idMiembro, idMembresia, fechaPago, monto);
                            BiometricApp.BiometricCache.Invalidar();
                            MessageBox.Show(
                                string.Format(
                                    CultureInfo.CurrentCulture,
                                    "Cobro ya registrado (Pago #{0}, Ref: {1}). No se realizó un nuevo cargo ni se volvió a extender la vigencia.",
                                    pagoPrevio.Id,
                                    pagoPrevio.ReferenciaOperacion),
                                "Cobro ya registrado",
                                MessageBoxButton.OK,
                                MessageBoxImage.Information);
                            this.Close();
                            return;
                        }

                        MessageBoxResult decision = MessageBox.Show(
                            string.Format(
                                CultureInfo.CurrentCulture,
                                "Existe un intento de cobro pendiente para este socio, plan, importe y fecha (Ref: {0}) que aún no figura registrado.\n\n"
                                + "• Sí: reintentar con la misma referencia pendiente.\n"
                                + "• No: descartar la referencia pendiente y generar una nueva operación.\n"
                                + "• Cancelar: volver sin cobrar.",
                                referenciaOperacion),
                            "Operación pendiente",
                            MessageBoxButton.YesNoCancel,
                            MessageBoxImage.Question);

                        if (decision == MessageBoxResult.Cancel)
                        {
                            return;
                        }

                        if (decision == MessageBoxResult.No)
                        {
                            _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                            referenciaOperacion = _controlReintento.ObtenerOReutilizarReferencia(
                                _idMiembro,
                                idMembresia,
                                fechaPago,
                                monto,
                                out eraPendiente);
                        }
                    }

                    // Registro atómico transaccional e idempotente: valida CobrarPlan en Core, calcula vigencia bajo bloqueo SQL,
                    // vincula el pago al socio con referencia única e instantánea histórica del plan/socio, actualiza estado Activo
                    // y persiste el evento COBRO_PLAN en una sola transacción.
                    bool exito = conexion.RegistrarPago(_idMiembro, idMembresia, fechaPago, monto, referenciaOperacion);

                    if (exito)
                    {
                        ResultadoRegistroPago detalle = conexion.UltimoResultadoPago;
                        _controlReintento.ConfirmarCompletado(_idMiembro, idMembresia, fechaPago, monto);
                        BiometricApp.BiometricCache.Invalidar();

                        string mensaje = (detalle != null && detalle.FueReintentoIdempotente)
                            ? string.Format(
                                CultureInfo.CurrentCulture,
                                "Cobro ya registrado (Pago #{0}, Ref: {1}). No se duplicó el pago ni la vigencia.",
                                detalle.IdPago,
                                detalle.ReferenciaOperacion)
                            : "Pago registrado exitosamente.";

                        MessageBox.Show(mensaje, "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                        this.Close();
                    }
                    else
                    {
                        _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                        MessageBox.Show("No se pudo registrar el pago. Verifica que el socio exista y que el plan seleccionado siga activo.", "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                        CargarComboMembresias();
                    }
                }
                catch (ConflictoReferenciaOperacionException ex)
                {
                    _controlReintento.DescartarPendiente();
                    MessageBox.Show(ex.Message, "Conflicto de operación", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                catch (AutorizacionException ex)
                {
                    MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                catch (Exception ex)
                {
                    // Se conserva la referencia GUID pendiente en el registro a nivel de aplicación para que
                    // el siguiente intento (incluso tras cerrar o reabrir el diálogo) consulte primero si ya se registró.
                    MessageBox.Show(
                        "Error o respuesta incierta al registrar el pago: " + ex.Message
                        + "\n\nSi reintentas este mismo cobro (incluso al reabrir la ventana), se reutilizará la misma referencia pendiente para evitar duplicados.",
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
