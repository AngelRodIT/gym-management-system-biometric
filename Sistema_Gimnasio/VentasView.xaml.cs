using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Ventas de productos: vender (recepción y administración), historial con reimpresión y cancelación (solo administración
    /// cancela) y catálogo de categorías y productos (solo administración).
    /// </summary>
    public partial class VentasView : UserControl
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");
        private static readonly CompareInfo Comparador = CultureInfo.GetCultureInfo("es-MX").CompareInfo;

        private readonly Ventas_conexion _conexion;
        private readonly CarritoVenta _carrito = new CarritoVenta();
        private List<Producto> _aLaVenta = new List<Producto>();
        private long? _categoriaFiltro;

        private List<CategoriaProducto> _categorias = new List<CategoriaProducto>();
        private List<Producto> _catalogo = new List<Producto>();
        private bool _cargandoCatalogo;

        private readonly bool _puedeVender;
        private readonly bool _puedeVerHistorial;
        private readonly bool _puedeGestionar;
        private readonly bool _puedeCancelar;

        public VentasView()
            : this(new Ventas_conexion())
        {
        }

        internal VentasView(Ventas_conexion conexion)
        {
            InitializeComponent();
            _conexion = conexion;

            _puedeVender = Autorizacion.TienePermisoActual(PermisoOperacion.VenderProductos);
            _puedeVerHistorial = Autorizacion.TienePermisoActual(PermisoOperacion.VerVentas);
            _puedeGestionar = Autorizacion.TienePermisoActual(PermisoOperacion.GestionarProductos);
            _puedeCancelar = Autorizacion.TienePermisoActual(PermisoOperacion.CancelarVenta);

            apartadoVender.Visibility = _puedeVender ? Visibility.Visible : Visibility.Collapsed;
            apartadoHistorial.Visibility = _puedeVerHistorial ? Visibility.Visible : Visibility.Collapsed;
            apartadoCatalogo.Visibility = _puedeGestionar ? Visibility.Visible : Visibility.Collapsed;
            btnCancelarVenta.Visibility = _puedeCancelar ? Visibility.Visible : Visibility.Collapsed;

            cmbMedioPago.ItemsSource = MedioPagoCatalogo.ObtenerOpciones();
            cmbMedioPago.SelectedIndex = -1;
            listaCarrito.ItemsSource = _carrito.Renglones;
            _carrito.Renglones.CollectionChanged += (s, e) => ActualizarTotal();
            dpDesde.SelectedDate = DateTime.Today;
            dpHasta.SelectedDate = DateTime.Today;
            ActualizarTotal();
            ActualizarBotonesHistorial();

            if (_puedeVender) apartadoVender.IsChecked = true;
            else if (_puedeVerHistorial) apartadoHistorial.IsChecked = true;
            else if (_puedeGestionar) apartadoCatalogo.IsChecked = true;
            RestaurarPendiente();
        }

        private Brush Recurso(string clave)
        {
            return TryFindResource(clave) as Brush ?? Brushes.Gray;
        }

        private Window Dueña { get { return Window.GetWindow(this); } }

        private void Apartado_Checked(object sender, RoutedEventArgs e)
        {
            panelVender.Visibility = apartadoVender.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
            panelHistorial.Visibility = apartadoHistorial.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
            panelCatalogo.Visibility = apartadoCatalogo.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;

            if (ReferenceEquals(sender, apartadoVender)) CargarProductosALaVenta();
            else if (ReferenceEquals(sender, apartadoHistorial)) CargarHistorial();
            else if (ReferenceEquals(sender, apartadoCatalogo)) CargarCatalogo(null, null);
        }

        // ---------- Mensajes ----------

        private void MostrarEstado(Border borde, TextBlock texto, string mensaje, bool exito)
        {
            borde.Background = Recurso(exito ? "OkBg" : "BadBg");
            borde.BorderBrush = Recurso(exito ? "Ok" : "Bad");
            texto.Foreground = Recurso(exito ? "Ok" : "Bad");
            texto.Text = mensaje;
            borde.Visibility = Visibility.Visible;
        }

        private static void OcultarEstado(Border borde)
        {
            borde.Visibility = Visibility.Collapsed;
        }

        /// <summary>Ejecuta la acción y traduce los errores esperados a un mensaje. Devuelve si terminó sin error.</summary>
        private bool Intentar(Action accion, Action<string> mostrarError, string contexto)
        {
            try
            {
                accion();
                return true;
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha: no se apila otro aviso.
                if (SesionOperador.EstaAutenticado) mostrarError(ex.Message);
            }
            catch (EsquemaIncompletoException ex)
            {
                mostrarError(ex.Message);
            }
            catch (VentasException ex)
            {
                mostrarError(ex.Message);
            }
            catch (ArgumentException ex)
            {
                mostrarError(ex.Message);
            }
            catch (SqlException ex)
            {
                mostrarError("No se pudo " + contexto + ": la base de datos no respondió. Verifica la conexión e inténtalo de nuevo. Detalle: " + ex.Message);
            }
            catch (InvalidOperationException ex)
            {
                mostrarError("No se pudo " + contexto + ". Detalle: " + ex.Message);
            }

            return false;
        }

        // ---------- Vender ----------

        private void CargarProductosALaVenta()
        {
            if (!_puedeVender) return;
            bool cargados = Intentar(() =>
            {
                _aLaVenta = _conexion.ListarProductos(false);
                ConstruirChips();
                FiltrarProductos();
            }, m => MostrarEstado(estadoVenta, txtEstadoVenta, m, false), "cargar los productos");

            // Si la aplicación se cerró con una venta sin resolver, aquí no queda rastro: solo lo sabe el servidor (#129).
            if (!cargados || VentaPendiente.Actual != null) return;
            Intentar(() =>
            {
                IntentoVenta intento = IntentosSinResolver(SesionOperador.Generacion).FirstOrDefault(i => i.EsDeEstePuesto);
                if (intento != null) Retomar(intento, null);
            }, m => MostrarEstado(estadoVenta, txtEstadoVenta, m, false), "comprobar si quedó una venta sin terminar");
        }

        private List<IntentoVenta> IntentosSinResolver(long sesion)
        {
            return SinDescartadas(_conexion.ListarIntentosSinResolver(sesion));
        }

        private static List<IntentoVenta> SinDescartadas(List<IntentoVenta> intentos)
        {
            return intentos.Where(i => !VentaPendiente.Descartadas.Contains(i.ReferenciaOperacion)).ToList();
        }

        private void Retomar(IntentoVenta intento, string detalle)
        {
            VentaPendiente.Actual = new VentaPendiente(intento);
            RestaurarPendiente();
            MostrarPendiente(detalle);
        }

        private void ConstruirChips()
        {
            chipsCategorias.Children.Clear();
            var categorias = _aLaVenta.GroupBy(p => p.CategoriaId).Select(g => g.First()).OrderBy(p => p.Categoria, StringComparer.CurrentCulture).ToList();
            if (_categoriaFiltro.HasValue && categorias.All(c => c.CategoriaId != _categoriaFiltro.Value)) _categoriaFiltro = null;

            chipsCategorias.Children.Add(CrearChip("Todas", null));
            foreach (Producto p in categorias) chipsCategorias.Children.Add(CrearChip(p.Categoria, p.CategoriaId));
            chipsCategorias.Visibility = categorias.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        }

        private RadioButton CrearChip(string texto, long? categoriaId)
        {
            RadioButton chip = new RadioButton
            {
                Content = texto,
                GroupName = "CategoriaVenta",
                IsChecked = categoriaId == _categoriaFiltro,
                Margin = new Thickness(0, 0, 8, 6)
            };
            chip.SetResourceReference(StyleProperty, "FiltroChip");
            chip.Checked += (s, e) =>
            {
                _categoriaFiltro = categoriaId;
                FiltrarProductos();
            };
            return chip;
        }

        private void FiltrarProductos()
        {
            string texto = (txtBuscarProducto.Text ?? string.Empty).Trim();
            List<Producto> visibles = _aLaVenta
                .Where(p => !_categoriaFiltro.HasValue || p.CategoriaId == _categoriaFiltro.Value)
                .Where(p => texto.Length == 0
                    || Comparador.IndexOf(p.Nombre, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0
                    || Comparador.IndexOf(p.Categoria, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0)
                .ToList();
            gridProductos.ItemsSource = visibles;

            if (_aLaVenta.Count == 0)
            {
                txtSinProductos.Text = _puedeGestionar
                    ? "No hay productos a la venta. Agrégalos en «Catálogo»: primero una categoría y después sus productos con su precio."
                    : "No hay productos a la venta. Pide a un administrador que los agregue al catálogo.";
            }
            else
            {
                txtSinProductos.Text = "Ningún producto coincide con la búsqueda.";
            }

            txtSinProductos.Visibility = visibles.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        private void txtBuscarProducto_TextChanged(object sender, TextChangedEventArgs e)
        {
            FiltrarProductos();
        }

        // Enter en la búsqueda agrega el único producto que coincide (o el primero de la lista).
        private void txtBuscarProducto_KeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                Producto primero = (gridProductos.ItemsSource as List<Producto>)?.FirstOrDefault();
                if (primero != null) Agregar(primero);
                e.Handled = true;
            }
            else if (e.Key == Key.Escape)
            {
                txtBuscarProducto.Clear();
                e.Handled = true;
            }
        }

        private void AgregarProducto_Click(object sender, RoutedEventArgs e)
        {
            Producto p = (sender as FrameworkElement)?.DataContext as Producto;
            if (p != null) Agregar(p);
        }

        private void gridProductos_MouseDoubleClick(object sender, MouseButtonEventArgs e)
        {
            if (e.OriginalSource is DependencyObject origen && BuscarAncestro<ButtonBase>(origen) != null) return;
            Producto p = gridProductos.SelectedItem as Producto;
            if (p != null) Agregar(p);
        }

        private void gridProductos_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key != Key.Enter) return;
            Producto p = gridProductos.SelectedItem as Producto;
            if (p != null) Agregar(p);
            e.Handled = true;
        }

        private void Agregar(Producto producto)
        {
            // Con una venta pendiente la captura está bloqueada; su panel dice cómo resolverla.
            if (VentaPendiente.Actual != null) return;
            OcultarEstado(estadoVenta);
            if (!_carrito.Agregar(producto))
            {
                MostrarEstado(estadoVenta, txtEstadoVenta,
                    "Límite de la venta: hasta " + Ventas_conexion.MaximoRenglones + " productos distintos y " + Ventas_conexion.CantidadMaxima + " piezas de cada uno.", false);
            }

            ActualizarTotal();
        }

        private void Mas_Click(object sender, RoutedEventArgs e)
        {
            RenglonCarrito r = (sender as FrameworkElement)?.DataContext as RenglonCarrito;
            if (r == null) return;
            _carrito.CambiarCantidad(r, r.Cantidad + 1);
            ActualizarTotal();
        }

        private void Menos_Click(object sender, RoutedEventArgs e)
        {
            RenglonCarrito r = (sender as FrameworkElement)?.DataContext as RenglonCarrito;
            if (r == null) return;
            _carrito.CambiarCantidad(r, r.Cantidad - 1);
            ActualizarTotal();
        }

        private void QuitarRenglon_Click(object sender, RoutedEventArgs e)
        {
            RenglonCarrito r = (sender as FrameworkElement)?.DataContext as RenglonCarrito;
            if (r == null) return;
            _carrito.Quitar(r);
            ActualizarTotal();
        }

        private void btnVaciar_Click(object sender, RoutedEventArgs e)
        {
            VaciarCarrito();
            OcultarEstado(estadoVenta);
        }

        private void cmbMedioPago_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            txtMedioPagoAyuda.Foreground = Recurso("Muted");
        }

        private void ActualizarTotal()
        {
            txtTotalVenta.Text = _carrito.Total.ToString("C2", Mexico);
            int piezas = _carrito.Piezas;
            txtPiezas.Text = piezas == 0 ? "Sin productos" : piezas == 1 ? "1 pieza" : piezas.ToString(Mexico) + " piezas";
            txtCarritoVacio.Visibility = _carrito.EstaVacio ? Visibility.Visible : Visibility.Collapsed;
            btnVaciar.Visibility = _carrito.EstaVacio ? Visibility.Collapsed : Visibility.Visible;
        }

        private void btnCobrar_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado(estadoVenta);
            if (_carrito.EstaVacio)
            {
                MostrarEstado(estadoVenta, txtEstadoVenta, "Agrega al menos un producto a la venta.", false);
                return;
            }

            string medio = cmbMedioPago.SelectedItem as string;
            if (string.IsNullOrWhiteSpace(medio))
            {
                txtMedioPagoAyuda.Foreground = Recurso("Bad");
                MostrarEstado(estadoVenta, txtEstadoVenta, "Elige el medio de pago antes de cobrar.", false);
                cmbMedioPago.Focus();
                return;
            }

            // La confirmación vale solo para la sesión que la dio: si el bloqueo la cierra mientras se revisa, no se cobra (#120).
            Cobrar(_carrito.CrearSolicitud(medio), SesionOperador.Generacion);
        }

        private void Cobrar(SolicitudVenta solicitud, long sesion)
        {
            // Si la aplicación se cerró sin saber qué pasó con la venta, aquí no queda rastro: se pregunta al servidor.
            RevisionVenta revision = null;
            if (!Intentar(() => revision = _conexion.RevisarVenta(solicitud, sesion),
                    m => MostrarEstado(estadoVenta, txtEstadoVenta, "No se cobró nada. " + m, false), "comprobar si la venta ya estaba registrada")) return;

            List<IntentoVenta> intentos = SinDescartadas(revision.Intentos);
            List<Venta> iguales = revision.Iguales.Where(v => !VentaPendiente.Conocidas.Contains(v.Id)).ToList();

            IntentoVenta sinResolver = intentos.FirstOrDefault(i => i.ImpideCobrar(solicitud));
            if (sinResolver != null)
            {
                Retomar(sinResolver, "La venta que estabas capturando no se cobró.");
                return;
            }

            // Recién anunciadas en otro puesto: pueden estar cobrándose ahora. Se avisa, pero ni se anulan ni impiden vender aquí.
            List<IntentoVenta> enOtroPuesto = intentos.Where(i => i.EsLaMismaVenta(solicitud)).ToList();
            bool sospechosa = iguales.Count + enOtroPuesto.Count > 0;
            if (!Confirmar(TextoVentasIguales(iguales) + TextoEnOtroPuesto(enOtroPuesto) + _carrito.Resumen(solicitud.MedioPago) + (sospechosa ? "\n\n¿Es otra venta distinta y quieres cobrarla?" : "\n\n¿Cobrar esta venta?"),
                    iguales.Count > 0 ? "Esta venta ya se registró" : sospechosa ? "Venta igual en otro puesto" : "Revisar venta", sospechosa, sesion)) return;

            VentaPendiente.Conocidas.UnionWith(iguales.Select(v => v.Id));
            bool otraIgual = false;
            if (!Intentar(() =>
                {
                    try { _conexion.EmitirReferencia(solicitud, revision.UltimaEmision, sesion); }
                    catch (VentasException ex) when (ex.Numero == VentasException.OtraIgual) { otraIgual = true; }
                }, m => MostrarEstado(estadoVenta, txtEstadoVenta, "No se cobró nada. " + m, false), "preparar la venta"))
            {
                // El cobro no se envió: aunque la referencia haya quedado anunciada, no puede ser una venta.
                VentaPendiente.Descartadas.Add(solicitud.ReferenciaOperacion);
                _carrito.RenovarReferencia();
                return;
            }

            // Con la pregunta abierta apareció otra venta igual, de otra ventana o de otro puesto: se muestra y se vuelve a preguntar.
            if (otraIgual)
            {
                Cobrar(solicitud, sesion);
                return;
            }

            VentaPendiente.Actual = new VentaPendiente(_carrito, solicitud);
            Registrar(VentaPendiente.Actual, sesion, false);
        }

        private bool Confirmar(string texto, string titulo, bool sospechosa, long sesion)
        {
            return MessageBox.Show(Dueña, texto, titulo, MessageBoxButton.YesNo, sospechosa ? MessageBoxImage.Warning : MessageBoxImage.Question,
                    sospechosa ? MessageBoxResult.No : MessageBoxResult.Yes) == MessageBoxResult.Yes
                && SesionOperador.EstaAutenticado && SesionOperador.Generacion == sesion;
        }

        private static string TextoVentasIguales(List<Venta> iguales)
        {
            if (iguales.Count == 0) return string.Empty;
            const int maximo = 3;
            return "Ya hay una venta con los mismos productos:\n"
                + string.Join("\n", iguales.Take(maximo).Select(v => "• " + v.Folio + ", " + v.FechaHora.ToString("dd/MM/yyyy HH:mm", Mexico) + ", " + v.Total.ToString("C2", Mexico) + ", " + v.MedioPago + ", " + v.OperadorVisible))
                + (iguales.Count > maximo ? "\n• y " + (iguales.Count - maximo).ToString(Mexico) + " más" : string.Empty)
                + "\n\nSi es la misma, responde «No»: ya está cobrada y su comprobante está en Historial.\n\n";
        }

        private static string TextoEnOtroPuesto(List<IntentoVenta> intentos)
        {
            if (intentos.Count == 0) return string.Empty;
            return "En otro puesto hay una venta igual sin terminar:\n"
                + string.Join("\n", intentos.Select(i => "• " + i.EmitidoEl.ToString("dd/MM/yyyy HH:mm", Mexico) + ", " + i.OperadorUsuario + ", equipo " + i.Puesto))
                + "\n\nSi es la misma, responde «No» y resuélvela en ese puesto.\n\n";
        }

        /// <summary>
        /// Envía la venta pendiente, ya anunciada en el servidor. Solo deja de estar pendiente cuando se sabe qué pasó: se registró y se mostró, o el servidor la rechazó.
        /// </summary>
        private void Registrar(VentaPendiente pendiente, long sesion, bool esReintento)
        {
            Venta venta;
            btnCobrar.IsEnabled = false;
            try
            {
                venta = _conexion.RegistrarVenta(pendiente.Solicitud, sesion);
            }
            catch (VentaSinComprobanteException ex)
            {
                pendiente.VentaId = ex.VentaId;
                // Sin el detalle: es el de la lectura y puede decir que «no se cambió nada».
                MostrarPendiente(null);
                return;
            }
            catch (CatalogoCambiadoException)
            {
                // Rechazado este intento, uno anterior puede seguir en curso: antes de cambiar la venta hay que anularlo.
                if (esReintento && !SinRegistrar(pendiente, () => _conexion.AnularReferencia(pendiente.Solicitud.ReferenciaOperacion, sesion), "anular el intento", sesion)) return;
                if (!esReintento) Descartar(pendiente, sesion);
                VolverALaCaptura(pendiente);
                List<string> cambios = new List<string>();
                bool recargado = Intentar(() =>
                {
                    _aLaVenta = _conexion.ListarProductos(false);
                    cambios = _carrito.ActualizarConCatalogo(_aLaVenta);
                    ConstruirChips();
                    FiltrarProductos();
                }, m => { }, "recargar los productos");
                ActualizarTotal();
                MostrarEstado(estadoVenta, txtEstadoVenta,
                    "No se cobró nada: el catálogo cambió desde que se armó la venta." +
                    (cambios.Count > 0 ? "\n" + string.Join("\n", cambios) : string.Empty) +
                    (recargado ? "\nRevisa el nuevo total y vuelve a cobrar." : "\nNo se pudieron recargar los precios; vuelve a abrir Ventas."), false);
                return;
            }
            catch (Exception ex) when (EsRechazo(ex, esReintento))
            {
                if (ex is AutorizacionException) VentaPendiente.Descartadas.Add(pendiente.Solicitud.ReferenciaOperacion);
                else Descartar(pendiente, sesion);
                VolverALaCaptura(pendiente);
                if (!(ex is AutorizacionException) || SesionOperador.EstaAutenticado)
                {
                    MostrarEstado(estadoVenta, txtEstadoVenta, "No se cobró: " + ex.Message, false);
                }

                return;
            }
            catch (Exception ex)
            {
                // Puede haberse registrado sin que llegara la respuesta.
                MostrarPendiente("Detalle: " + ex.Message);
                return;
            }
            finally
            {
                btnCobrar.IsEnabled = true;
            }

            MostrarVentaRegistrada(pendiente, venta, sesion);
        }

        // El servidor rechazó el único intento. Se anula para que, si la aplicación se cierra, no parezca una venta sin terminar.
        private void Descartar(VentaPendiente pendiente, long sesion)
        {
            VentaPendiente.Descartadas.Add(pendiente.Solicitud.ReferenciaOperacion);
            try
            {
                _conexion.AnularReferencia(pendiente.Solicitud.ReferenciaOperacion, sesion);
            }
            catch (Exception)
            {
                // Sin anular tampoco se cobra: como mucho, tras reiniciar la aplicación habrá que verificarla.
            }
        }

        /// <summary>Deja la captura con los mismos productos y otra referencia.</summary>
        private void VolverALaCaptura(VentaPendiente pendiente)
        {
            VentaPendiente.Actual = null;
            _carrito.RenovarReferencia();
            // El medio de pago lo eligió quien dejó el intento, quizá en otro puesto: hay que elegirlo de nuevo.
            if (pendiente.Intento != null) cmbMedioPago.SelectedIndex = -1;
            MostrarPendiente(null);
        }

        // Con esa referencia no hay ni habrá venta: es el primer intento y se rechazó, o la referencia está anulada (50156). Con 50153 ya
        // tiene una venta: hay que verificarla.
        private static bool EsRechazo(Exception ex, bool esReintento)
        {
            VentasException negocio = ex as VentasException;
            if (negocio != null && negocio.Numero == 50156) return true;
            if (esReintento) return false;
            return ex is AutorizacionException || ex is EsquemaIncompletoException || ex is ArgumentException || (negocio != null && negocio.Numero != 50153);
        }

        private void MostrarVentaRegistrada(VentaPendiente pendiente, Venta venta, long sesion)
        {
            if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
            {
                // La sesión terminó mientras respondía SQL: nadie va a ver el resultado aquí. Lo verá quien abra Ventas.
                pendiente.VentaId = venta.Id;
                return;
            }

            VentaPendiente.Actual = null;
            VentaPendiente.Conocidas.Add(venta.Id);
            VaciarCarrito();
            MostrarPendiente(null);
            MostrarEstado(estadoVenta, txtEstadoVenta,
                (venta.EraExistente ? "Esta venta ya estaba registrada; no se cobró otra vez. " : string.Empty) +
                "Venta " + venta.Folio + " por " + venta.Total.ToString("C2", Mexico) + " (" + venta.MedioPago + ")." +
                (venta.Cancelada ? " Después se canceló." : string.Empty), true);

            AbrirComprobante(venta, false);
        }

        private void VaciarCarrito()
        {
            _carrito.Vaciar();
            cmbMedioPago.SelectedIndex = -1;
            ActualizarTotal();
        }

        // ---------- Venta pendiente ----------

        // El servidor respondió que aún no la tiene. Es de esta vista: al volver a abrir Ventas hay que verificar otra vez.
        private bool _pendienteNoExiste;

        /// <summary>Muestra la venta pendiente y bloquea la captura; sin ninguna, vuelve a la captura normal.</summary>
        private void MostrarPendiente(string detalle, bool noExiste = false)
        {
            VentaPendiente p = VentaPendiente.Actual;
            _pendienteNoExiste = noExiste;
            bool libre = p == null;
            listaCarrito.IsEnabled = btnVaciar.IsEnabled = cmbMedioPago.IsEnabled = libre;
            btnCobrar.Visibility = txtMedioPagoAyuda.Visibility = libre ? Visibility.Visible : Visibility.Collapsed;
            panelVentaPendiente.Visibility = libre ? Visibility.Collapsed : Visibility.Visible;
            if (libre) return;

            OcultarEstado(estadoVenta);
            bool registrada = p.VentaId.HasValue;
            txtPendienteTitulo.Text = registrada ? "Venta registrada: no la cobres otra vez" : noExiste ? "La venta aún no está registrada" : "Resultado incierto: no cobres de nuevo";
            txtPendienteDetalle.Text =
                (registrada ? "La venta quedó cobrada, pero no se pudo mostrar su comprobante. También está en Historial."
                    : noExiste ? "El servidor no la tiene, pero el intento podría seguir en curso. Reintentar no la cobra dos veces. Para cambiarla o descartarla, anula antes el intento."
                    : p.Intento != null ? "El " + p.Intento.EmitidoEl.ToString("dd/MM/yyyy", Mexico) + " a las " + p.Intento.EmitidoEl.ToString("HH:mm", Mexico) + ", " + p.Intento.OperadorUsuario
                        + " empezó a cobrar esta venta en " + (p.Intento.EsDeEstePuesto ? "este puesto" : "el equipo " + p.Intento.Puesto) + " y no se sabe si quedó registrada. Verifica su estado antes de cobrar otra."
                    : "No se sabe si la venta quedó registrada. Verifica su estado antes de cobrar otra.")
                + (string.IsNullOrEmpty(detalle) ? string.Empty : "\n" + detalle);
            btnResolverVenta.Content = registrada ? "Abrir comprobante" : noExiste ? "Reintentar el cobro" : "Verificar estado de la venta";
            btnSoltarVenta.Content = registrada ? "Empezar otra venta" : "Anular y volver a la captura";
            btnSoltarVenta.Visibility = registrada || noExiste ? Visibility.Visible : Visibility.Collapsed;
        }

        private void RestaurarPendiente()
        {
            VentaPendiente p = VentaPendiente.Actual;
            if (p == null || !_puedeVender) return;
            _carrito.Restaurar(p);
            cmbMedioPago.SelectedItem = p.Solicitud.MedioPago;
            ActualizarTotal();
            MostrarPendiente(null);
        }

        private void btnResolverVenta_Click(object sender, RoutedEventArgs e)
        {
            VentaPendiente p = VentaPendiente.Actual;
            if (p == null) return;
            long sesion = SesionOperador.Generacion;

            if (_pendienteNoExiste)
            {
                // Pudo dejarla pendiente otro operador: quien la reintenta la confirma y queda a su nombre.
                if (Confirmar(_carrito.Resumen(p.Solicitud.MedioPago) + "\n\n¿Cobrar esta venta?", "Reintentar venta", false, sesion)) Registrar(p, sesion, true);
                return;
            }

            if (SinRegistrar(p, () => p.VentaId.HasValue ? _conexion.ObtenerVenta(p.VentaId.Value) : _conexion.BuscarVentaPorReferencia(p.Solicitud.ReferenciaOperacion, sesion),
                    p.VentaId.HasValue ? "leer el comprobante" : "verificar la venta", sesion))
            {
                MostrarPendiente(null, !p.VentaId.HasValue);
            }
        }

        /// <summary>
        /// Pregunta al servidor por la venta pendiente. True si respondió que no está registrada. Si lo está, la muestra; si no se pudo
        /// saber, sigue pendiente con el motivo a la vista.
        /// </summary>
        private bool SinRegistrar(VentaPendiente p, Func<Venta> consulta, string contexto, long sesion)
        {
            Venta venta = null;
            try
            {
                if (!Intentar(() => venta = consulta(), m => MostrarPendiente(m), contexto)) return false;
            }
            catch (VentaSinComprobanteException ex)
            {
                p.VentaId = ex.VentaId;
                MostrarPendiente(null);
                return false;
            }

            if (venta == null) return true;
            venta.EraExistente = true;
            MostrarVentaRegistrada(p, venta, sesion);
            return false;
        }

        private void btnSoltarVenta_Click(object sender, RoutedEventArgs e)
        {
            VentaPendiente p = VentaPendiente.Actual;
            if (p == null || (!p.VentaId.HasValue && !_pendienteNoExiste)) return;
            if (p.VentaId.HasValue)
            {
                VentaPendiente.Actual = null;
                VentaPendiente.Conocidas.Add(p.VentaId.Value);
                VaciarCarrito();
                MostrarPendiente(null);
                return;
            }

            // El intento puede seguir vivo en el servidor: solo se abandona cuando ya no puede registrarse.
            long sesion = SesionOperador.Generacion;
            if (!SinRegistrar(p, () => _conexion.AnularReferencia(p.Solicitud.ReferenciaOperacion, sesion), "anular el intento", sesion)) return;
            VolverALaCaptura(p);
            MostrarEstado(estadoVenta, txtEstadoVenta, "Intento anulado: ya no puede registrarse y no se cobró nada. Cambia la venta o vuelve a cobrarla.", true);
        }

        private void AbrirComprobante(Venta venta, bool esReimpresion)
        {
            Intentar(() =>
            {
                ComprobanteVentaWindow ventana = new ComprobanteVentaWindow(venta, esReimpresion) { Owner = Dueña };
                if (!SesionOperador.EstaAutenticado) return;
                ventana.ShowDialog();
            }, m => MessageBox.Show(Dueña, m, "Comprobante", MessageBoxButton.OK, MessageBoxImage.Warning), "abrir el comprobante");
        }

        // ---------- Historial ----------

        private void Fecha_DateValidationError(object sender, DatePickerDateValidationErrorEventArgs e)
        {
            e.ThrowException = false;
            ((DatePicker)sender).SelectedDate = null;
            MostrarEstado(estadoHistorial, txtEstadoHistorial, "Escribe una fecha válida en formato día/mes/año.", false);
        }

        private void btnCargarHistorial_Click(object sender, RoutedEventArgs e)
        {
            CargarHistorial();
        }

        private void CargarHistorial(long? seleccionar = null)
        {
            if (!_puedeVerHistorial) return;
            OcultarEstado(estadoHistorial);
            if (!dpDesde.SelectedDate.HasValue || !dpHasta.SelectedDate.HasValue || dpDesde.SelectedDate.Value > dpHasta.SelectedDate.Value)
            {
                MostrarEstado(estadoHistorial, txtEstadoHistorial, "Revisa el periodo: la fecha inicial debe ser anterior o igual a la final.", false);
                return;
            }

            Intentar(() =>
            {
                List<Venta> ventas = _conexion.ListarVentas(dpDesde.SelectedDate.Value, dpHasta.SelectedDate.Value);
                gridVentas.ItemsSource = ventas;
                txtSinVentas.Visibility = ventas.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
                int canceladas = ventas.Count(v => v.Cancelada);
                decimal vigente = ventas.Where(v => !v.Cancelada).Sum(v => v.Total);
                txtResumenHistorial.Text = string.Format(Mexico, "{0:N0} venta(s) · {1:N0} cancelada(s) · Vigente {2:C2}", ventas.Count, canceladas, vigente);
                if (seleccionar.HasValue) gridVentas.SelectedItem = ventas.FirstOrDefault(v => v.Id == seleccionar.Value);
            }, m => MostrarEstado(estadoHistorial, txtEstadoHistorial, m, false), "cargar el historial");
            ActualizarBotonesHistorial();
        }

        private void gridVentas_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            ActualizarBotonesHistorial();
        }

        private void ActualizarBotonesHistorial()
        {
            Venta v = gridVentas.SelectedItem as Venta;
            btnVerComprobante.IsEnabled = v != null;
            btnCancelarVenta.IsEnabled = v != null && !v.Cancelada && _puedeCancelar;
        }

        private void gridVentas_MouseDoubleClick(object sender, MouseButtonEventArgs e)
        {
            if (gridVentas.SelectedItem is Venta) btnVerComprobante_Click(sender, e);
        }

        private void btnVerComprobante_Click(object sender, RoutedEventArgs e)
        {
            Venta seleccionada = gridVentas.SelectedItem as Venta;
            if (seleccionada == null) return;
            Venta actual = null;
            if (!Intentar(() => actual = _conexion.ObtenerVenta(seleccionada.Id), m => MostrarEstado(estadoHistorial, txtEstadoHistorial, m, false), "leer el comprobante")) return;
            if (actual == null)
            {
                MostrarEstado(estadoHistorial, txtEstadoHistorial, "La venta ya no existe.", false);
                return;
            }

            AbrirComprobante(actual, true);
        }

        private void btnCancelarVenta_Click(object sender, RoutedEventArgs e)
        {
            Venta v = gridVentas.SelectedItem as Venta;
            if (v == null || v.Cancelada) return;

            long sesion = SesionOperador.Generacion;
            string motivo;
            if (!PedirCancelacion(v, out motivo) || !SesionOperador.EstaAutenticado) return;

            bool cancelada = false;
            if (Intentar(() => cancelada = _conexion.CancelarVenta(v.Id, motivo, sesion), m => MostrarEstado(estadoHistorial, txtEstadoHistorial, m, false), "cancelar la venta"))
            {
                CargarHistorial(v.Id);
                MostrarEstado(estadoHistorial, txtEstadoHistorial,
                    cancelada ? "Venta " + v.Folio + " cancelada. Su total (" + v.Total.ToString("C2", Mexico) + ") se resta de los ingresos de hoy."
                              : "La venta " + v.Folio + " ya estaba cancelada.", true);
            }
        }

        // Confirmación de la cancelación con motivo opcional. Una ventana y no un MessageBox: hace falta el cuadro de texto; el bloqueo
        // la cierra como a las demás.
        private bool PedirCancelacion(Venta v, out string motivo)
        {
            bool aceptado = false;
            TextBox txtMotivo = new TextBox { MaxLength = Ventas_conexion.MotivoLongitudMaxima, Height = 60, TextWrapping = TextWrapping.Wrap, AcceptsReturn = false, Margin = new Thickness(0, 4, 0, 0) };
            System.Windows.Automation.AutomationProperties.SetName(txtMotivo, "Motivo de la cancelación (opcional)");
            Button confirmar = new Button { Content = "Cancelar venta", Margin = new Thickness(0, 0, 8, 0), Height = 34 };
            confirmar.SetResourceReference(StyleProperty, "PrimaryAction");
            Button volver = new Button { Content = "Volver", IsCancel = true, IsDefault = true, Height = 34 };
            volver.SetResourceReference(StyleProperty, "SecondaryAction");

            StackPanel botones = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 16, 0, 0) };
            botones.Children.Add(confirmar);
            botones.Children.Add(volver);

            StackPanel contenido = new StackPanel { Margin = new Thickness(20) };
            contenido.Children.Add(new TextBlock
            {
                Text = "¿Cancelar la venta " + v.Folio + " por " + v.Total.ToString("C2", Mexico) + "?\n" + v.ProductosTexto + " · " + v.MedioPago,
                TextWrapping = TextWrapping.Wrap,
                FontSize = 14,
                FontWeight = FontWeights.SemiBold
            });
            contenido.Children.Add(new TextBlock
            {
                Text = "Se cancela completa y no se puede deshacer. La venta se conserva y su total se resta de los ingresos de hoy.",
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 8, 0, 12)
            });
            contenido.Children.Add(new TextBlock { Text = "Motivo (opcional)", FontWeight = FontWeights.SemiBold });
            contenido.Children.Add(txtMotivo);
            contenido.Children.Add(botones);

            Window dialogo = new Window
            {
                Title = "Cancelar venta",
                Owner = Dueña,
                Width = 460,
                SizeToContent = SizeToContent.Height,
                ResizeMode = ResizeMode.NoResize,
                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                ShowInTaskbar = false,
                Content = contenido
            };
            dialogo.SetResourceReference(BackgroundProperty, "DialogBg");
            dialogo.SetResourceReference(ForegroundProperty, "Ink");
            confirmar.Click += (s, e) => { aceptado = true; dialogo.Close(); };
            dialogo.Loaded += (s, e) => txtMotivo.Focus();
            dialogo.ShowDialog();

            motivo = aceptado ? txtMotivo.Text : null;
            return aceptado;
        }

        // ---------- Catálogo ----------

        private void chkMostrarRetirados_Changed(object sender, RoutedEventArgs e)
        {
            MostrarCatalogo((listaCategorias.SelectedItem as CategoriaProducto)?.Id, (gridCatalogo.SelectedItem as Producto)?.Id);
        }

        private void CargarCatalogo(long? categoria, long? producto)
        {
            if (!_puedeGestionar) return;
            Intentar(() =>
            {
                _categorias = _conexion.ListarCategorias(true);
                _catalogo = _conexion.ListarProductos(true);
                MostrarCatalogo(categoria, producto);
            }, m => MostrarEstado(estadoCatalogo, txtEstadoCatalogo, m, false), "cargar el catálogo");
        }

        private void MostrarCatalogo(long? categoria, long? producto)
        {
            bool retirados = chkMostrarRetirados.IsChecked == true;
            _cargandoCatalogo = true;
            try
            {
                List<CategoriaProducto> categorias = _categorias.Where(c => retirados || c.Activa).ToList();
                listaCategorias.ItemsSource = categorias;
                listaCategorias.SelectedItem = categorias.FirstOrDefault(c => c.Id == categoria);
                cmbCategoriaProducto.ItemsSource = _categorias.Where(c => c.Activa).ToList();
            }
            finally
            {
                _cargandoCatalogo = false;
            }

            PrepararFormularioCategoria();
            FiltrarCatalogo(producto);
        }

        private void FiltrarCatalogo(long? producto)
        {
            bool retirados = chkMostrarRetirados.IsChecked == true;
            CategoriaProducto categoria = listaCategorias.SelectedItem as CategoriaProducto;
            List<Producto> visibles = _catalogo
                .Where(p => retirados || p.Disponible)
                .Where(p => categoria == null || p.CategoriaId == categoria.Id)
                .ToList();

            _cargandoCatalogo = true;
            try
            {
                gridCatalogo.ItemsSource = visibles;
                gridCatalogo.SelectedItem = visibles.FirstOrDefault(p => p.Id == producto);
            }
            finally
            {
                _cargandoCatalogo = false;
            }

            txtCatalogoVacio.Text = _categorias.Count == 0
                ? "Aún no hay productos. Crea primero una categoría y después sus productos con su precio."
                : categoria != null ? "Esta categoría no tiene productos" + (retirados ? "." : " activos.") : "Aún no hay productos" + (retirados ? "." : " activos.");
            txtCatalogoVacio.Visibility = visibles.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            PrepararFormularioProducto();
        }

        private void listaCategorias_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            if (_cargandoCatalogo) return;
            OcultarEstado(estadoCatalogo);
            PrepararFormularioCategoria();
            FiltrarCatalogo(null);
        }

        private void PrepararFormularioCategoria()
        {
            CategoriaProducto c = listaCategorias.SelectedItem as CategoriaProducto;
            txtTituloCategoria.Text = c == null ? "Nueva categoría" : "Editar categoría";
            txtNombreCategoria.Text = c?.Nombre ?? string.Empty;
            btnEstadoCategoria.Visibility = c == null ? Visibility.Collapsed : Visibility.Visible;
            btnEstadoCategoria.Content = c != null && !c.Activa ? "Reactivar" : "Retirar";
        }

        private void btnNuevaCategoria_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado(estadoCatalogo);
            listaCategorias.SelectedItem = null;
            txtNombreCategoria.Focus();
        }

        private void btnGuardarCategoria_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado(estadoCatalogo);
            CategoriaProducto actual = listaCategorias.SelectedItem as CategoriaProducto;
            long id = 0;
            if (Intentar(() => id = _conexion.GuardarCategoria(actual?.Id, txtNombreCategoria.Text), m => MostrarEstado(estadoCatalogo, txtEstadoCatalogo, m, false), "guardar la categoría"))
            {
                CargarCatalogo(id, null);
                MostrarEstado(estadoCatalogo, txtEstadoCatalogo, actual == null ? "Categoría creada." : "Categoría guardada.", true);
            }
        }

        private void btnEstadoCategoria_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado(estadoCatalogo);
            CategoriaProducto c = listaCategorias.SelectedItem as CategoriaProducto;
            if (c == null) return;
            bool activar = !c.Activa;
            // Como al cobrar y al cancelar: la respuesta solo vale en la sesión en la que se preguntó.
            long sesion = SesionOperador.Generacion;
            if (!activar && MessageBox.Show(Dueña, "¿Retirar la categoría «" + c.Nombre + "»? Deja de aparecer al vender; las ventas anteriores no cambian.",
                    "Retirar categoría", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            if (!SesionOperador.EstaAutenticado) return;

            if (Intentar(() => _conexion.CambiarEstadoCategoria(c.Id, activar, sesion), m => MostrarEstado(estadoCatalogo, txtEstadoCatalogo, m, false), activar ? "reactivar la categoría" : "retirar la categoría"))
            {
                if (!activar) chkMostrarRetirados.IsChecked = true;
                CargarCatalogo(c.Id, null);
                MostrarEstado(estadoCatalogo, txtEstadoCatalogo, activar ? "Categoría reactivada." : "Categoría retirada.", true);
            }
        }

        private void gridCatalogo_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            if (_cargandoCatalogo) return;
            OcultarEstado(estadoCatalogo);
            PrepararFormularioProducto();
        }

        private void PrepararFormularioProducto()
        {
            Producto p = gridCatalogo.SelectedItem as Producto;
            CategoriaProducto categoriaLista = listaCategorias.SelectedItem as CategoriaProducto;
            List<CategoriaProducto> activas = (cmbCategoriaProducto.ItemsSource as List<CategoriaProducto>) ?? new List<CategoriaProducto>();

            txtTituloProducto.Text = p == null ? "Nuevo producto" : "Editar producto";
            txtNombreProducto.Text = p?.Nombre ?? string.Empty;
            txtPrecioProducto.Text = p != null ? p.Precio.ToString("0.00", CultureInfo.InvariantCulture) : string.Empty;
            long? categoria = p != null ? p.CategoriaId : categoriaLista?.Id;
            cmbCategoriaProducto.SelectedItem = activas.FirstOrDefault(c => c.Id == categoria);
            btnEstadoProducto.Visibility = p == null ? Visibility.Collapsed : Visibility.Visible;
            btnEstadoProducto.Content = p != null && !p.Activo ? "Reactivar" : "Retirar";
        }

        private void btnNuevoProducto_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado(estadoCatalogo);
            gridCatalogo.SelectedItem = null;
            PrepararFormularioProducto();
            txtNombreProducto.Focus();
        }

        private void btnGuardarProducto_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado(estadoCatalogo);
            Producto actual = gridCatalogo.SelectedItem as Producto;
            CategoriaProducto categoria = cmbCategoriaProducto.SelectedItem as CategoriaProducto;
            if (categoria == null)
            {
                MostrarEstado(estadoCatalogo, txtEstadoCatalogo, _categorias.Any(c => c.Activa) ? "Elige la categoría del producto." : "Crea primero una categoría.", false);
                return;
            }

            decimal precio;
            string error;
            if (string.IsNullOrWhiteSpace(txtPrecioProducto.Text))
            {
                MostrarEstado(estadoCatalogo, txtEstadoCatalogo, "Escribe el precio del producto (ej. 35.00).", false);
                return;
            }

            if (!VisitasValidador.IntentarParsearPrecio(txtPrecioProducto.Text, out precio, out error))
            {
                MostrarEstado(estadoCatalogo, txtEstadoCatalogo, error, false);
                return;
            }

            long id = 0;
            if (Intentar(() => id = _conexion.GuardarProducto(actual?.Id, categoria.Id, txtNombreProducto.Text, precio), m => MostrarEstado(estadoCatalogo, txtEstadoCatalogo, m, false), "guardar el producto"))
            {
                CargarCatalogo((listaCategorias.SelectedItem as CategoriaProducto)?.Id, id);
                MostrarEstado(estadoCatalogo, txtEstadoCatalogo,
                    actual == null ? "Producto creado." :
                    actual.Precio != precio ? "Producto guardado. El nuevo precio aplica a las próximas ventas; las anteriores conservan el suyo." : "Producto guardado.", true);
            }
        }

        private void btnEstadoProducto_Click(object sender, RoutedEventArgs e)
        {
            OcultarEstado(estadoCatalogo);
            Producto p = gridCatalogo.SelectedItem as Producto;
            if (p == null) return;
            bool activar = !p.Activo;
            // Como al cobrar y al cancelar: la respuesta solo vale en la sesión en la que se preguntó.
            long sesion = SesionOperador.Generacion;
            if (!activar && MessageBox.Show(Dueña, "¿Retirar «" + p.Nombre + "»? Deja de poder venderse; sigue apareciendo en las ventas anteriores.",
                    "Retirar producto", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            if (!SesionOperador.EstaAutenticado) return;

            if (Intentar(() => _conexion.CambiarEstadoProducto(p.Id, activar, sesion), m => MostrarEstado(estadoCatalogo, txtEstadoCatalogo, m, false), activar ? "reactivar el producto" : "retirar el producto"))
            {
                if (!activar) chkMostrarRetirados.IsChecked = true;
                CargarCatalogo((listaCategorias.SelectedItem as CategoriaProducto)?.Id, p.Id);
                MostrarEstado(estadoCatalogo, txtEstadoCatalogo, activar ? "Producto reactivado." : "Producto retirado.", true);
            }
        }

        private static T BuscarAncestro<T>(DependencyObject d) where T : DependencyObject
        {
            while (d != null && !(d is T))
            {
                d = d is Visual || d is System.Windows.Media.Media3D.Visual3D ? VisualTreeHelper.GetParent(d) : LogicalTreeHelper.GetParent(d);
            }

            return d as T;
        }
    }
}
