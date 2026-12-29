using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Apartado de devoluciones de membresías y ventas desde Configuración (solo administración, #139).
    /// Conserva el movimiento original, aplica el plazo de 7 días por el mismo medio de pago y reutiliza usp_Venta_Cancelar para ventas.
    /// </summary>
    public partial class DevolucionesWindow : Window
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");

        private sealed class IntentoPendiente
        {
            public bool EsVenta;
            public long Id;
            public string Folio;
            public string Motivo;
            public string Referencia;
            public bool ConfirmarSinRestaurar;
            public string Detalle;
        }

        private readonly Devoluciones_conexion _conexion;
        // Devoluciones de resultado incierto, la más reciente primero. Cada una conserva su referencia hasta que se resuelve o se cierra su aviso.
        private readonly List<IntentoPendiente> _pendientes = new List<IntentoPendiente>();

        /// <summary>Seam de pruebas: confirma la devolución de una membresía. Devuelve (aceptado, motivo, confirmarSinRestaurar).</summary>
        internal Func<PagoParaDevolucion, Tuple<bool, string, bool>> ConfirmarDevolucionPago { get; set; }

        /// <summary>Seam de pruebas: confirma la devolución de una venta. Devuelve (aceptado, motivo).</summary>
        internal Func<VentaParaDevolucion, Tuple<bool, string>> ConfirmarDevolucionVenta { get; set; }

        public DevolucionesWindow()
            : this(new Devoluciones_conexion())
        {
        }

        internal DevolucionesWindow(Devoluciones_conexion conexion)
        {
            Autorizacion.Exigir(PermisoOperacion.DevolverCobros, "Abrir devoluciones de membresías y ventas");
            InitializeComponent();
            _conexion = conexion ?? throw new ArgumentNullException(nameof(conexion));
            ConfirmarDevolucionPago = PedirConfirmacionPago;
            ConfirmarDevolucionVenta = PedirConfirmacionVenta;

            dpDesde.SelectedDate = DateTime.Today.AddDays(-Devoluciones_conexion.PlazoMaximoDias);
            dpHasta.SelectedDate = DateTime.Today;
            apartadoMembresias.IsChecked = true;
        }

        private Brush Recurso(string clave)
        {
            return TryFindResource(clave) as Brush ?? Brushes.Gray;
        }

        private void MostrarEstado(string mensaje, bool exito)
        {
            bordeEstado.Background = Recurso(exito ? "OkBg" : "BadBg");
            bordeEstado.BorderBrush = Recurso(exito ? "Ok" : "Bad");
            txtEstado.Foreground = Recurso(exito ? "Ok" : "Bad");
            txtEstado.Text = mensaje;
            bordeEstado.Visibility = Visibility.Visible;
        }

        private void OcultarEstado()
        {
            bordeEstado.Visibility = Visibility.Collapsed;
        }

        private void DejarPendiente(IntentoPendiente intento, string detalleError)
        {
            intento.Detalle = detalleError;
            _pendientes.Remove(intento);
            _pendientes.Insert(0, intento);
            MostrarPendiente();
        }

        /// <summary>Quita solo este intento: el aviso y la referencia de las demás devoluciones sin confirmar se conservan.</summary>
        private void ResolverPendiente(IntentoPendiente intento)
        {
            _pendientes.Remove(intento);
            MostrarPendiente();
        }

        private void MostrarPendiente()
        {
            IntentoPendiente intento = _pendientes.FirstOrDefault();
            if (intento == null)
            {
                panelReintento.Visibility = Visibility.Collapsed;
                return;
            }

            txtReintentoDetalle.Text = "No se pudo confirmar si se registró la devolución de " + intento.Folio +
                " (ref. " + intento.Referencia + "). " + intento.Detalle +
                (_pendientes.Count > 1 ? " Después de esta quedan por confirmar: " + string.Join(", ", _pendientes.Skip(1).Select(p => p.Folio)) + "." : string.Empty);
            panelReintento.Visibility = Visibility.Visible;
        }

        /// <summary>
        /// Volver a devolver un movimiento sin confirmar es reintentarlo: conserva su referencia, para que el servidor reconozca la
        /// devolución si ya se había registrado.
        /// </summary>
        private IntentoPendiente PrepararIntento(bool esVenta, long id, string folio, string motivo, bool confirmarSinRestaurar)
        {
            IntentoPendiente intento = _pendientes.FirstOrDefault(p => p.EsVenta == esVenta && p.Id == id) ??
                new IntentoPendiente { EsVenta = esVenta, Id = id, Folio = folio, Referencia = CobroReferencia.GenerarNueva() };
            intento.Motivo = motivo;
            intento.ConfirmarSinRestaurar = confirmarSinRestaurar;
            return intento;
        }

        private void Apartado_Checked(object sender, RoutedEventArgs e)
        {
            bool esMembresias = apartadoMembresias.IsChecked == true;
            panelMembresias.Visibility = esMembresias ? Visibility.Visible : Visibility.Collapsed;
            panelVentas.Visibility = esMembresias ? Visibility.Collapsed : Visibility.Visible;
            btnDevolverPago.Visibility = esMembresias ? Visibility.Visible : Visibility.Collapsed;
            btnDevolverVenta.Visibility = esMembresias ? Visibility.Collapsed : Visibility.Visible;
            OcultarEstado();
            CargarLista();
        }

        private void Fecha_DateValidationError(object sender, DatePickerDateValidationErrorEventArgs e)
        {
            e.ThrowException = false;
            ((DatePicker)sender).SelectedDate = null;
            MostrarEstado("Escribe una fecha válida en formato día/mes/año.", false);
        }

        private void txtBuscar_KeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                CargarLista();
                e.Handled = true;
            }
            else if (e.Key == Key.Escape)
            {
                txtBuscar.Clear();
                CargarLista();
                e.Handled = true;
            }
        }

        private void btnBuscar_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado();
            CargarLista();
        }

        internal void CargarLista(long? seleccionarId = null)
        {
            if (!dpDesde.SelectedDate.HasValue || !dpHasta.SelectedDate.HasValue || dpDesde.SelectedDate.Value > dpHasta.SelectedDate.Value)
            {
                MostrarEstado("Revisa el periodo: la fecha inicial debe ser anterior o igual a la final.", false);
                return;
            }

            DateTime desde = dpDesde.SelectedDate.Value;
            DateTime hasta = dpHasta.SelectedDate.Value;
            string filtro = txtBuscar.Text;

            try
            {
                if (apartadoMembresias.IsChecked == true)
                {
                    List<PagoParaDevolucion> pagos = _conexion.ListarPagos(desde, hasta, filtro);
                    gridPagos.ItemsSource = pagos;
                    txtSinPagos.Visibility = pagos.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
                    int devueltos = pagos.Count(p => p.Devuelto);
                    txtResumen.Text = string.Format(Mexico, "{0:N0} cobro(s) · {1:N0} devuelto(s)", pagos.Count, devueltos);
                    if (seleccionarId.HasValue)
                    {
                        gridPagos.SelectedItem = pagos.FirstOrDefault(p => p.IdPago == seleccionarId.Value);
                    }

                    ActualizarSeleccionPago();
                }
                else
                {
                    List<VentaParaDevolucion> ventas = _conexion.ListarVentas(desde, hasta, filtro);
                    gridVentas.ItemsSource = ventas;
                    txtSinVentas.Visibility = ventas.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
                    int devueltas = ventas.Count(v => v.Cancelada);
                    txtResumen.Text = string.Format(Mexico, "{0:N0} venta(s) · {1:N0} devuelta(s)", ventas.Count, devueltas);
                    if (seleccionarId.HasValue)
                    {
                        gridVentas.SelectedItem = ventas.FirstOrDefault(v => v.Id == seleccionarId.Value);
                    }

                    ActualizarSeleccionVenta();
                }
            }
            catch (AutorizacionException ex)
            {
                if (SesionOperador.EstaAutenticado) MostrarEstado(ex.Message, false);
            }
            catch (EsquemaIncompletoException ex)
            {
                MostrarEstado(ex.Message, false);
            }
            catch (Exception ex)
            {
                MostrarEstado("No se pudo consultar la lista: " + ex.Message, false);
            }
        }

        private void gridPagos_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            ActualizarSeleccionPago();
        }

        private void gridVentas_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            ActualizarSeleccionVenta();
        }

        private void ActualizarSeleccionPago()
        {
            PagoParaDevolucion p = gridPagos.SelectedItem as PagoParaDevolucion;
            btnDevolverPago.IsEnabled = p != null && p.PuedeDevolverse;
            if (p == null)
            {
                txtDetalleSeleccion.Text = "Selecciona un cobro de membresía para ver su detalle o iniciar la devolución.";
                return;
            }

            if (p.Devuelto)
            {
                txtDetalleSeleccion.Text = string.Format(
                    Mexico,
                    "Devuelto ({0}) el {1:dd/MM/yyyy HH:mm} por {2}. Motivo: {3}. Vigencia: {4}.",
                    p.FolioDevolucion,
                    p.DevueltoEl ?? DateTime.MinValue,
                    p.DevueltoPor ?? "N/D",
                    p.MotivoDevolucion ?? "N/D",
                    p.EfectoVigenciaTexto);
            }
            else
            {
                txtDetalleSeleccion.Text = string.Format(
                    Mexico,
                    "{0} · {1} · {2:C2} ({3}) · Estado: {4} · {5}.",
                    p.FolioVisible,
                    p.NombreSocio,
                    p.Monto,
                    p.MedioPagoVisible,
                    p.EstadoTexto,
                    p.EfectoVigenciaTexto);
            }
        }

        private void ActualizarSeleccionVenta()
        {
            VentaParaDevolucion v = gridVentas.SelectedItem as VentaParaDevolucion;
            btnDevolverVenta.IsEnabled = v != null && v.PuedeDevolverse;
            if (v == null)
            {
                txtDetalleSeleccion.Text = "Selecciona una venta de productos para ver su detalle o iniciar la devolución.";
                return;
            }

            if (v.Cancelada)
            {
                txtDetalleSeleccion.Text = string.Format(
                    Mexico,
                    "Devuelta/cancelada el {0:dd/MM/yyyy HH:mm} por {1}. Motivo: {2}.",
                    v.CanceladaEl ?? DateTime.MinValue,
                    v.CanceladaPor ?? "N/D",
                    string.IsNullOrWhiteSpace(v.MotivoCancelacion) ? "Sin motivo" : v.MotivoCancelacion);
            }
            else
            {
                txtDetalleSeleccion.Text = string.Format(
                    Mexico,
                    "{0} · {1} · {2:C2} ({3}) · Estado: {4}.",
                    v.Folio,
                    v.ProductosTexto,
                    v.Total,
                    v.MedioPago,
                    v.EstadoTexto);
            }
        }

        private void btnDevolverPago_Click(object sender, RoutedEventArgs e)
        {
            PagoParaDevolucion p = gridPagos.SelectedItem as PagoParaDevolucion;
            if (p == null || !p.PuedeDevolverse) return;

            OcultarEstado();
            long sesion = SesionOperador.Generacion;
            Tuple<bool, string, bool> confirmacion = ConfirmarDevolucionPago(p);
            if (confirmacion == null || !confirmacion.Item1 || !SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
            {
                return;
            }

            EjecutarIntento(PrepararIntento(false, p.IdPago, p.FolioVisible, confirmacion.Item2, confirmacion.Item3), sesion);
        }

        private void btnDevolverVenta_Click(object sender, RoutedEventArgs e)
        {
            VentaParaDevolucion v = gridVentas.SelectedItem as VentaParaDevolucion;
            if (v == null || !v.PuedeDevolverse) return;

            OcultarEstado();
            long sesion = SesionOperador.Generacion;
            Tuple<bool, string> confirmacion = ConfirmarDevolucionVenta(v);
            if (confirmacion == null || !confirmacion.Item1 || !SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
            {
                return;
            }

            EjecutarIntento(PrepararIntento(true, v.Id, v.Folio, confirmacion.Item2, false), sesion);
        }

        private void btnReintentar_Click(object sender, RoutedEventArgs e)
        {
            if (_pendientes.Count == 0) return;
            OcultarEstado();
            EjecutarIntento(_pendientes[0], SesionOperador.Generacion);
        }

        private void btnDescartarReintento_Click(object sender, RoutedEventArgs e)
        {
            if (_pendientes.Count > 0) ResolverPendiente(_pendientes[0]);
            CargarLista();
        }

        private void EjecutarIntento(IntentoPendiente intento, long sesion)
        {
            try
            {
                if (!intento.EsVenta)
                {
                    ResultadoDevolucionPago r = _conexion.DevolverPago(
                        intento.Id, intento.Motivo, intento.Referencia, intento.ConfirmarSinRestaurar, sesion);
                    ResolverPendiente(intento);
                    CargarLista(intento.Id);
                    MostrarEstado(
                        (r.EraExistente ? "Esta devolución ya se había registrado; no se duplicó. " : string.Empty) +
                        "Devolución " + r.FolioDevolucion + " por " + r.Importe.ToString("C2", Mexico) +
                        " (" + r.MedioPago + "). " + (r.VigenciaDetalle ?? string.Empty),
                        true);
                }
                else
                {
                    ResultadoDevolucionVenta r = _conexion.DevolverVenta(
                        intento.Id, intento.Motivo, intento.Referencia, sesion);
                    ResolverPendiente(intento);
                    CargarLista(intento.Id);
                    MostrarEstado(
                        (r.EraExistente ? "Esta devolución ya se había registrado; no se duplicó. " : string.Empty) +
                        "Venta " + r.FolioVenta + " devuelta por " + r.Importe.ToString("C2", Mexico) +
                        " (" + r.MedioPago + "). Su total se resta de los ingresos de hoy.",
                        true);
                }
            }
            // Sin permiso, sesión o esquema no se llegó a comprobar la referencia: si el intento ya estaba pendiente, lo sigue estando.
            catch (AutorizacionException ex)
            {
                if (SesionOperador.EstaAutenticado) MostrarEstado(ex.Message, false);
            }
            catch (EsquemaIncompletoException ex)
            {
                MostrarEstado(ex.Message, false);
            }
            catch (DevolucionException ex)
            {
                // Rechazo definitivo: el servidor busca primero la referencia, así que este intento no se registró.
                ResolverPendiente(intento);
                MostrarEstado(ex.Message, false);
                CargarLista(intento.Id);
            }
            catch (ArgumentException ex)
            {
                MostrarEstado(ex.Message, false);
            }
            catch (SqlException ex)
            {
                // Error de transporte o servidor, o bloqueo agotado (50160): el COMMIT pudo ocurrir sin que llegara la respuesta. Se ofrece
                // reintento idempotente.
                DejarPendiente(intento, "Detalle: " + ex.Message);
            }
            catch (Exception ex)
            {
                DejarPendiente(intento, "Detalle: " + ex.Message);
            }
        }

        private Tuple<bool, string, bool> PedirConfirmacionPago(PagoParaDevolucion p)
        {
            bool aceptado = false;
            bool requiereCheck = p.RequiereConfirmacionSinRestaurar;

            TextBox txtMotivo = new TextBox
            {
                MaxLength = Devoluciones_conexion.MotivoLongitudMaxima,
                Height = 64,
                TextWrapping = TextWrapping.Wrap,
                AcceptsReturn = false,
                Margin = new Thickness(0, 4, 0, 0)
            };
            System.Windows.Automation.AutomationProperties.SetName(txtMotivo, "Motivo de la devolución (obligatorio)");

            CheckBox chkSinRestaurar = new CheckBox
            {
                Content = "Confirmo devolver el importe sin modificar la vigencia actual del socio.",
                Margin = new Thickness(0, 10, 0, 0),
                Visibility = requiereCheck ? Visibility.Visible : Visibility.Collapsed
            };

            TextBlock txtError = new TextBlock
            {
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 8, 0, 0),
                Visibility = Visibility.Collapsed
            };
            txtError.SetResourceReference(TextBlock.ForegroundProperty, "Bad");

            Button confirmar = new Button { Content = "Confirmar devolución", Margin = new Thickness(0, 0, 8, 0), Height = 34 };
            confirmar.SetResourceReference(StyleProperty, "PrimaryAction");
            Button volver = new Button { Content = "Volver", IsCancel = true, IsDefault = true, Height = 34 };
            volver.SetResourceReference(StyleProperty, "SecondaryAction");

            StackPanel botones = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 16, 0, 0) };
            botones.Children.Add(confirmar);
            botones.Children.Add(volver);

            StackPanel contenido = new StackPanel { Margin = new Thickness(20) };
            contenido.Children.Add(new TextBlock
            {
                Text = "¿Devolver el cobro " + p.FolioVisible + " por " + p.Monto.ToString("C2", Mexico) + "?\n" +
                       p.NombreSocio + " · " + p.NombrePlan + " · Medio de pago: " + p.MedioPagoVisible,
                TextWrapping = TextWrapping.Wrap,
                FontSize = 14,
                FontWeight = FontWeights.SemiBold
            });
            contenido.Children.Add(new TextBlock
            {
                Text = "Se devuelve el total completo por el mismo medio de pago y no se puede deshacer. El cobro original se conserva auditado.\n" +
                       "Vigencia: " + p.EfectoVigenciaTexto + ".",
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 8, 0, 12)
            });

            if (requiereCheck)
            {
                Border aviso = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(10, 8, 10, 8),
                    Margin = new Thickness(0, 0, 0, 10)
                };
                aviso.SetResourceReference(Border.BackgroundProperty, "WarnBg");
                aviso.SetResourceReference(Border.BorderBrushProperty, "Warn");
                TextBlock avisoTexto = new TextBlock
                {
                    Text = "Este cobro no tiene vigencia previa registrada (anterior a la migración 018) o la vigencia del socio cambió fuera de la aplicación. La devolución solo descontará el importe y NO tocará la vigencia del socio.",
                    TextWrapping = TextWrapping.Wrap
                };
                avisoTexto.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                aviso.Child = avisoTexto;
                contenido.Children.Add(aviso);
            }

            contenido.Children.Add(new TextBlock { Text = "Motivo (obligatorio, mínimo 3 caracteres)", FontWeight = FontWeights.SemiBold });
            contenido.Children.Add(txtMotivo);
            contenido.Children.Add(chkSinRestaurar);
            contenido.Children.Add(txtError);
            contenido.Children.Add(botones);

            Window dialogo = new Window
            {
                Title = "Confirmar devolución de membresía",
                Owner = this,
                Width = 500,
                SizeToContent = SizeToContent.Height,
                ResizeMode = ResizeMode.NoResize,
                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                ShowInTaskbar = false,
                Content = contenido
            };
            dialogo.SetResourceReference(BackgroundProperty, "DialogBg");
            dialogo.SetResourceReference(ForegroundProperty, "Ink");

            confirmar.Click += (s, ev) =>
            {
                string limpio = (txtMotivo.Text ?? string.Empty).Trim();
                if (limpio.Length < Devoluciones_conexion.MotivoLongitudMinima)
                {
                    txtError.Text = "Escribe un motivo de al menos " + Devoluciones_conexion.MotivoLongitudMinima + " caracteres.";
                    txtError.Visibility = Visibility.Visible;
                    txtMotivo.Focus();
                    return;
                }

                if (requiereCheck && chkSinRestaurar.IsChecked != true)
                {
                    txtError.Text = "Marca la casilla de confirmación para devolver sin modificar la vigencia del socio.";
                    txtError.Visibility = Visibility.Visible;
                    chkSinRestaurar.Focus();
                    return;
                }

                aceptado = true;
                dialogo.DialogResult = true;
            };

            dialogo.Loaded += (s, ev) => txtMotivo.Focus();
            dialogo.ShowDialog();
            return Tuple.Create(aceptado, (txtMotivo.Text ?? string.Empty).Trim(), requiereCheck && chkSinRestaurar.IsChecked == true);
        }

        private Tuple<bool, string> PedirConfirmacionVenta(VentaParaDevolucion v)
        {
            bool aceptado = false;
            TextBox txtMotivo = new TextBox
            {
                MaxLength = Devoluciones_conexion.MotivoLongitudMaxima,
                Height = 64,
                TextWrapping = TextWrapping.Wrap,
                AcceptsReturn = false,
                Margin = new Thickness(0, 4, 0, 0)
            };
            System.Windows.Automation.AutomationProperties.SetName(txtMotivo, "Motivo de la devolución (obligatorio)");

            TextBlock txtError = new TextBlock
            {
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 8, 0, 0),
                Visibility = Visibility.Collapsed
            };
            txtError.SetResourceReference(TextBlock.ForegroundProperty, "Bad");

            Button confirmar = new Button { Content = "Confirmar devolución", Margin = new Thickness(0, 0, 8, 0), Height = 34 };
            confirmar.SetResourceReference(StyleProperty, "PrimaryAction");
            Button volver = new Button { Content = "Volver", IsCancel = true, IsDefault = true, Height = 34 };
            volver.SetResourceReference(StyleProperty, "SecondaryAction");

            StackPanel botones = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 16, 0, 0) };
            botones.Children.Add(confirmar);
            botones.Children.Add(volver);

            StackPanel contenido = new StackPanel { Margin = new Thickness(20) };
            contenido.Children.Add(new TextBlock
            {
                Text = "¿Devolver la venta " + v.Folio + " por " + v.Total.ToString("C2", Mexico) + "?\n" +
                       v.ProductosTexto + " · Medio de pago: " + v.MedioPago,
                TextWrapping = TextWrapping.Wrap,
                FontSize = 14,
                FontWeight = FontWeights.SemiBold
            });
            contenido.Children.Add(new TextBlock
            {
                Text = "Se devuelve la venta completa por el mismo medio de pago y no se puede deshacer. La venta original se conserva y su total se resta de los ingresos de hoy.",
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 8, 0, 12)
            });
            contenido.Children.Add(new TextBlock { Text = "Motivo (obligatorio, mínimo 3 caracteres)", FontWeight = FontWeights.SemiBold });
            contenido.Children.Add(txtMotivo);
            contenido.Children.Add(txtError);
            contenido.Children.Add(botones);

            Window dialogo = new Window
            {
                Title = "Confirmar devolución de venta",
                Owner = this,
                Width = 480,
                SizeToContent = SizeToContent.Height,
                ResizeMode = ResizeMode.NoResize,
                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                ShowInTaskbar = false,
                Content = contenido
            };
            dialogo.SetResourceReference(BackgroundProperty, "DialogBg");
            dialogo.SetResourceReference(ForegroundProperty, "Ink");

            confirmar.Click += (s, ev) =>
            {
                string limpio = (txtMotivo.Text ?? string.Empty).Trim();
                if (limpio.Length < Devoluciones_conexion.MotivoLongitudMinima)
                {
                    txtError.Text = "Escribe un motivo de al menos " + Devoluciones_conexion.MotivoLongitudMinima + " caracteres.";
                    txtError.Visibility = Visibility.Visible;
                    txtMotivo.Focus();
                    return;
                }

                aceptado = true;
                dialogo.DialogResult = true;
            };

            dialogo.Loaded += (s, ev) => txtMotivo.Focus();
            dialogo.ShowDialog();
            return Tuple.Create(aceptado, (txtMotivo.Text ?? string.Empty).Trim());
        }
    }
}
