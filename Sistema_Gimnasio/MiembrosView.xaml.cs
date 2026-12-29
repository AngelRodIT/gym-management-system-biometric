using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Navigation;
using System.Windows.Shapes;
using Gym_System.Core;
using Gym_System.Data;
using Sistema_Gimnasio.Seguridad;

namespace Sistema_Gimnasio.Views
{
  
    public partial class MiembrosView : UserControl
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");

        // Filtro por estado activo: todos, activos, vencen, inactivos o sinhuella
        // Abre siempre en Activos: los vencidos de años anteriores no estorban y quedan a un clic.
        private string _filtroEstado = "activos";
        private long? _idSeleccionado;
        // Cambia cada vez que la ficha se abre, se cierra o pasa a otro socio, aunque después vuelva al mismo.
        private int _aperturaFicha;
        private bool _quitandoHuella;

        public MiembrosView()
        {
            InitializeComponent();
            CargarMiembros();

        }

        /// <summary>Muestra la lista ya filtrada por el texto indicado (búsqueda global del shell).</summary>
        public void AplicarBusqueda(string texto)
        {
            chipTodos.IsChecked = true;
            _filtroEstado = "todos";
            txtSearch.Text = texto ?? string.Empty;
            AplicarFiltros();
            EnfocarBusqueda();
        }

        /// <summary>Muestra solo los socios que vencen pronto (enlace "Ver todos" del tablero).</summary>
        public void MostrarVencenPronto()
        {
            chipVencen.IsChecked = true;
            _filtroEstado = "vencen";
            AplicarFiltros();
        }

        /// <summary>"Registrar pago" de Inicio: deja la búsqueda lista; el cobro se abre desde la ficha del socio.</summary>
        public void PrepararCobro()
        {
            EnfocarBusqueda();
        }

        private void EnfocarBusqueda()
        {
            if (IsLoaded)
            {
                txtSearch.Focus();
                return;
            }

            // Recién creada, la vista aún no puede recibir el foco: se pide al cargarse, una sola vez. Si antes se
            // cambia de vista, esta no llega a cargarse y no quita el foco a la nueva.
            Loaded += EnfocarBusquedaAlCargar;
        }

        private void EnfocarBusquedaAlCargar(object sender, RoutedEventArgs e)
        {
            Loaded -= EnfocarBusquedaAlCargar;
            if (IsLoaded)
            {
                txtSearch.Focus();
            }
        }

        private void CargarMiembros()
        {
            // Tras un mensaje que cerró el bloqueo ya no hay sesión (#125).
            if (!SesionOperador.EstaAutenticado) return;

            try
            {
                Miembro_Conexion conexion = new Miembro_Conexion();
                DataTable dt = conexion.ObtenerMiembros();

                if (dt != null)
                {
                    // null = la consulta falló (huella desconocida); se conserva aparte de las filas para que también valga con 0 socios.
                    HashSet<long> idsSinHuella = ObtenerIdsSinHuella(conexion);
                    PrepararColumnasVista(dt, idsSinHuella, ObtenerPlanes());
                    dt.DefaultView.Sort = (membersDataGrid.ItemsSource as DataView)?.Sort ?? "id DESC";
                    FiltroTabla.Aplicar(dt.DefaultView, txtSearch.Text, ExpresionFiltroEstado());

                    // Al reemplazar ItemsSource la selección se limpia y SelectionChanged anula _idSeleccionado:
                    // se captura antes para mantener abierta la ficha si el socio sigue en el filtro.
                    long? idPrevio = _idSeleccionado;
                    bool focoEnFicha = FocoEnFicha();
                    membersDataGrid.ItemsSource = dt.DefaultView;
                    ActualizarConteos(dt, idsSinHuella == null);
                    AvisarFueraDelFiltro();
                    RestaurarSeleccion(dt.DefaultView, idPrevio);
                    if (focoEnFicha && fichaPanel.Visibility == Visibility.Visible)
                    {
                        btnPagoFicha.Focus();
                    }
                }
                else
                {
                    System.Windows.MessageBox.Show("La tabla devuelta es null.");
                }
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("Error al cargar miembros: " + ex.Message);
            }
        }






        // Lógica para agregar miembro 
        private void addButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.AltaSocio, "Registrar nuevo socio");
                using (FormAgregar formAgregar = new FormAgregar())
                {
                    RegistroFormulariosAbiertos.Registrar(formAgregar);
                    formAgregar.ShowDialog();
                }

                if (SesionOperador.EstaAutenticado)
                {
                    long ultimoAntes = UltimoId();
                    CargarMiembros();

                    // Recién dado de alta aún no tiene membresía: no es «Activo» y quedaría oculto justo cuando se le va a cobrar.
                    if (UltimoId() > ultimoAntes) MostrarTodos();
                }
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
        }

        private long UltimoId()
        {
            DataTable tabla = (membersDataGrid.ItemsSource as DataView)?.Table;
            return tabla == null || tabla.Rows.Count == 0 ? 0 : tabla.Rows.Cast<DataRow>().Max(f => (long)f["id"]);
        }

        private void MostrarTodos()
        {
            chipTodos.IsChecked = true;
            _filtroEstado = "todos";
            AplicarFiltros();
        }

        private void FueraFiltro_Click(object sender, RoutedEventArgs e)
        {
            MostrarTodos();
            txtSearch.Focus();
        }

        // Quien busca a un socio vencido desde «Activos» debe saber que existe: si no, lo daría de alta otra vez.
        private void AvisarFueraDelFiltro()
        {
            DataView vista = membersDataGrid.ItemsSource as DataView;
            int fuera = 0;
            if (vista != null && _filtroEstado != "todos" && !string.IsNullOrWhiteSpace(txtSearch.Text))
            {
                using (DataView todos = new DataView(vista.Table))
                {
                    FiltroTabla.Aplicar(todos, txtSearch.Text);
                    fuera = todos.Count - vista.Count;
                }
            }

            btnFueraFiltro.Visibility = fuera > 0 ? Visibility.Visible : Visibility.Collapsed;
            btnFueraFiltro.Content = (fuera == 1 ? "1 coincidencia más" : fuera + " coincidencias más") + " fuera de este filtro · Ver todos";
        }

        private void membersDataGrid_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            MostrarFicha(membersDataGrid.SelectedItem as DataRowView);
        }

        private void CerrarFicha_Click(object sender, RoutedEventArgs e)
        {
            CerrarFicha();
        }

        // Esc cierra la ficha desde cualquier punto de la vista; con el menú «…» abierto, Esc solo cierra el menú.
        private void Vista_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key != Key.Escape || fichaPanel.Visibility != Visibility.Visible || menuFicha.IsOpen)
            {
                return;
            }

            CerrarFicha();
            e.Handled = true;
        }

        // Flecha abajo en la búsqueda: selecciona el primer resultado y pasa a la tabla, sin recorrer antes botones y filtros.
        private void txtSearch_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key != Key.Down || membersDataGrid.Items.Count == 0)
            {
                return;
            }

            object fila = membersDataGrid.Items[0];
            membersDataGrid.SelectedItem = fila;
            EnfocarFila(fila);
            e.Handled = true;
        }

        // Enter sobre una fila abre su ficha (si estaba cerrada) y lleva el foco a sus acciones.
        private void membersDataGrid_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key != Key.Enter || !(membersDataGrid.CurrentItem is DataRowView fila))
            {
                return;
            }

            membersDataGrid.SelectedItem = fila;
            btnPagoFicha.Focus();
            e.Handled = true;
        }

        private void Filtro_Click(object sender, RoutedEventArgs e)
        {
            if (ReferenceEquals(sender, chipActivos)) _filtroEstado = "activos";
            else if (ReferenceEquals(sender, chipVencen)) _filtroEstado = "vencen";
            else if (ReferenceEquals(sender, chipInactivos)) _filtroEstado = "inactivos";
            else if (ReferenceEquals(sender, chipSinHuella)) _filtroEstado = "sinhuella";
            else _filtroEstado = "todos";

            AplicarFiltros();
        }

        // Lógica para editar un miembro
        private void editButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Editar socio");

                if ((sender as Button)?.DataContext is DataRowView selectedRow)
                {
                    long idUsuario = (long)selectedRow.Row["id"];
                    using (FormEditar formEditar = new FormEditar(idUsuario))
                    {
                        RegistroFormulariosAbiertos.Registrar(formEditar);
                        formEditar.ShowDialog();
                    }

                    if (SesionOperador.EstaAutenticado)
                    {
                        CargarMiembros();
                    }
                }
                else
                {
                    System.Windows.MessageBox.Show("Seleccione un miembro para editar.");
                }
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
        }
        private void trashButton_Loaded(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn)
            {
                bool puedeEliminar = Autorizacion.TienePermisoActual(PermisoOperacion.EliminarSocio);
                btn.Visibility = puedeEliminar ? Visibility.Visible : Visibility.Collapsed;
                btn.IsEnabled = puedeEliminar;
            }
        }

        // Lógica para borrar un miembro (solo administración)
        private void trashButton_Click(object sender, RoutedEventArgs e)
        {
            // Antes de autorizar: después podría ser ya otra sesión de la misma cuenta (#132).
            long sesion = SesionOperador.Generacion;
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EliminarSocio, "Eliminar socio", sesion);
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
                return;
            }

            if ((sender as Button)?.DataContext is DataRowView selectedRow)
            {
                long idUsuario = (long)selectedRow.Row["id"];

                // Mostrar confirmación
                MessageBoxResult result = System.Windows.MessageBox.Show(
                    "¿Estás seguro que deseas eliminar este usuario?",
                    "Confirmación",
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning
                );

                if (result == MessageBoxResult.Yes)
                {
                    // La pregunta puede seguir abierta tras un relevo: solo vale en la sesión en que se hizo (#122).
                    if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
                    {
                        if (SesionOperador.EstaAutenticado)
                        {
                            System.Windows.MessageBox.Show("No se eliminó al socio: la sesión cambió antes de confirmar. Vuelve a intentarlo desde Miembros.",
                                "Eliminar miembro", MessageBoxButton.OK, MessageBoxImage.Warning);
                        }

                        return;
                    }

                    try
                    {
                        Miembro_Conexion conexion = new Miembro_Conexion { SesionEsperada = sesion };
                        bool eliminado = conexion.EliminarUsuario(idUsuario);

                        if (eliminado)
                        {
                            BiometricApp.BiometricCache.Invalidar();
                            System.Windows.MessageBox.Show("Usuario eliminado correctamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                            CargarMiembros(); // recarga la tabla
                        }
                        else
                        {
                            System.Windows.MessageBox.Show("No se pudo eliminar el usuario.", "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                        }
                    }
                    catch (AutorizacionException ex)
                    {
                        // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                        if (SesionOperador.EstaAutenticado)
                        {
                            System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                        }
                    }
                    catch (SocioNoEliminableException ex)
                    {
                        System.Windows.MessageBox.Show(ex.Message, "No se puede eliminar", MessageBoxButton.OK, MessageBoxImage.Warning);
                    }
                    catch (Exception ex)
                    {
                        System.Windows.MessageBox.Show("Error al eliminar el usuario: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                    }
                }
            }
            else
            {
                System.Windows.MessageBox.Show("Selecciona un usuario primero.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Exclamation);
            }
        }

        private void payButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Cobrar plan de membresía");

                if ((sender as Button)?.DataContext is DataRowView selectedRow)
                {
                    long idUsuario = (long)selectedRow.Row["id"];

                    // Abrir la nueva ventana WPF como ventana emergente
                    PagoButWindow pagoWindow = new PagoButWindow(idUsuario);
                    // Se bloqueó con un mensaje de la propia apertura a la vista: la ventana ya está cerrada y no se puede mostrar (#125).
                    if (!SesionOperador.EstaAutenticado) return;
                    pagoWindow.ShowDialog();

                    // Actualizar los estados de los miembros tras el pago y refrescar el DataGrid
                    ActualizarEstados_Automatico();
                }
                else
                {
                    System.Windows.MessageBox.Show("Seleccione un miembro para registrar el pago.");
                }
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
        }

        private void btnMasFicha_Click(object sender, RoutedEventArgs e)
        {
            menuFicha.PlacementTarget = btnMasFicha;
            menuFicha.Placement = PlacementMode.Bottom;
            menuFicha.IsOpen = true;
        }

        // Registra o reemplaza la huella de un socio que ya existe (#81), con la misma captura del alta.
        private void btnHuellaFicha_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Registrar huella de socio");

                if (!(fichaPanel.DataContext is DataRowView fila))
                {
                    return;
                }

                long id = (long)fila.Row["id"];
                string nombre = fila.Row["nombre"].ToString();
                // La lista puede estar desactualizada: se confirma sobre la huella que hay ahora en la base.
                string marcaActual = new HuellaMiembro_conexion().ObtenerMarca(id);
                if (marcaActual != null && System.Windows.MessageBox.Show(
                    nombre + " ya tiene una huella registrada. ¿Quieres reemplazarla?\n\nLa huella actual sigue funcionando hasta que guardes la nueva.",
                    "Reemplazar huella",
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning,
                    MessageBoxResult.No) != MessageBoxResult.Yes)
                {
                    return;
                }

                bool guardada;
                using (FormHuella formHuella = new FormHuella(id, nombre, marcaActual))
                {
                    guardada = formHuella.ShowDialog() == System.Windows.Forms.DialogResult.OK;
                }

                if (guardada && SesionOperador.EstaAutenticado)
                {
                    CargarMiembros();
                    System.Windows.MessageBox.Show("Huella de " + nombre + " guardada.", "Huella", MessageBoxButton.OK, MessageBoxImage.Information);
                }
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("No se pudo abrir el registro de huella: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        // Quita solo la huella (#11); para borrar al socio está «Eliminar miembro».
        private void btnQuitarHuellaFicha_Click(object sender, RoutedEventArgs e)
        {
            if (_quitandoHuella)
            {
                return;
            }

            _quitandoHuella = true;
            try
            {
                long sesion = SesionOperador.Generacion;
                Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Quitar huella de socio", sesion);
                int apertura = _aperturaFicha;

                if (!(fichaPanel.DataContext is DataRowView fila))
                {
                    return;
                }

                long id = (long)fila.Row["id"];
                string nombre = fila.Row["nombre"].ToString();
                HuellaMiembro_conexion huellas = new HuellaMiembro_conexion();
                string marcaActual = huellas.ObtenerMarca(id);
                if (marcaActual == null)
                {
                    AvisarHuellaYRecargar(nombre + " ya no tiene huella registrada.");
                    return;
                }

                if (System.Windows.MessageBox.Show(
                    "¿Quitar la huella de " + nombre + " (miembro #" + id + ")?\n\n" +
                    "Se conservan el socio, sus pagos, su vigencia y sus entradas. Ya no podrá entrar con la huella: usa la entrada manual o registra otra.\n\n" +
                    "Los respaldos ya hechos la conservan hasta que se borren.",
                    "Quitar huella",
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning,
                    MessageBoxResult.No) != MessageBoxResult.Yes)
                {
                    return;
                }

                // La pregunta puede seguir abierta tras un bloqueo o un cambio de ficha: solo vale en la sesión y en la
                // ficha en que se hizo, aunque después vuelva a entrar la misma persona o se abra el mismo socio.
                if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion || apertura != _aperturaFicha || !fichaPanel.IsVisible)
                {
                    if (SesionOperador.EstaAutenticado)
                    {
                        System.Windows.MessageBox.Show("No se quitó la huella: la sesión o la ficha cambió antes de confirmar. Vuelve a intentarlo desde la ficha del socio.",
                            "Huella", MessageBoxButton.OK, MessageBoxImage.Warning);
                    }

                    return;
                }

                huellas.Quitar(id, marcaActual, sesion);
                AvisarHuellaYRecargar("Se quitó la huella de " + nombre + ".");
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (HuellaCambioException ex)
            {
                AvisarHuellaYRecargar(ex.MarcaActual == null
                    ? "La huella ya se había quitado en otro puesto."
                    : "No se quitó la huella: se registró otra en otro puesto. Si también quieres quitar esa, vuelve a intentarlo.");
            }
            catch (InvalidOperationException ex)
            {
                // El socio ya no existe o falta la migración 011: no se escribió nada.
                AvisarHuellaYRecargar(ex.Message);
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("No se pudo confirmar si la huella se quitó. Vuelve a intentarlo. Detalle: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
            finally
            {
                _quitandoHuella = false;
            }
        }

        private void AvisarHuellaYRecargar(string mensaje)
        {
            CargarMiembros();
            System.Windows.MessageBox.Show(mensaje, "Huella", MessageBoxButton.OK, MessageBoxImage.Information);
        }

        private void receiptButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Consultar comprobantes del socio");

                if (fichaPanel.DataContext is DataRowView selectedRow)
                {
                    long idUsuario = (long)selectedRow.Row["id"];
                    string nombreSocio = selectedRow.Row["nombre"] != DBNull.Value
                        ? selectedRow.Row["nombre"].ToString()
                        : ("Socio #" + idUsuario);

                    HistorialComprobantesWindow historialWindow = new HistorialComprobantesWindow(idUsuario, nombreSocio);
                    if (!SesionOperador.EstaAutenticado) return; // El bloqueo ya la cerró (#125).
                    historialWindow.ShowDialog();
                }
                else
                {
                    System.Windows.MessageBox.Show("Seleccione un miembro para consultar sus comprobantes.");
                }
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
        }


        private void ActualizarEstados_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Actualizar estados de vigencia de socios");

                Miembro_Conexion conexion = new Miembro_Conexion();
                int actualizados = conexion.ActualizarEstadosMasivo();
                BiometricApp.BiometricCache.Invalidar();

                System.Windows.MessageBox.Show("Estados actualizados correctamente (" + actualizados + " registros).");
                CargarMiembros(); // Método que refresca el DataGrid
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión el bloqueo ya está en marcha (inicio de sesión): no se apila un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    System.Windows.MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show("Error al actualizar estados: " + ex.Message);
            }
        }

        private void ActualizarEstados_Automatico()
        {
            try
            {
                if (!Autorizacion.TienePermisoActual(PermisoOperacion.EditarSocio))
                {
                    return;
                }

                Miembro_Conexion conexion = new Miembro_Conexion();
                conexion.ActualizarEstadosMasivo();
                BiometricApp.BiometricCache.Invalidar();
                CargarMiembros(); // Refresca el DataGrid
            }
            catch (Exception)
            {
                // Silencioso en modo automático para evitar popups repetitivos
            }
        }



        private void txtSearch_TextChanged(object sender, TextChangedEventArgs e)
        {
            AplicarFiltros();
        }

        private void AplicarFiltros()
        {
            if (membersDataGrid == null)
            {
                return;
            }

            FiltroTabla.Aplicar(membersDataGrid.ItemsSource as DataView, txtSearch.Text, ExpresionFiltroEstado());
            AvisarFueraDelFiltro();
        }

        private string ExpresionFiltroEstado()
        {
            switch (_filtroEstado)
            {
                case "activos": return "EstadoClave IN ('ok', 'warn')";
                // Misma ventana que «Vencen pronto» de Inicio: VigenciaVista.DiasVencePronto (clave "warn").
                case "vencen": return "EstadoClave = 'warn' AND DiasRestantes <= " + VigenciaVista.DiasVencePronto.ToString(CultureInfo.InvariantCulture);
                case "inactivos": return "EstadoClave IN ('bad', 'gray', 'pend')";
                case "sinhuella": return "TieneHuella = false";
                default: return null;
            }
        }

        // ---------- Datos derivados para la vista (solo presentación; no se escriben en la base) ----------

        // null = la consulta falló (estado desconocido); un conjunto vacío significa "todos tienen huella".
        private static HashSet<long> ObtenerIdsSinHuella(Miembro_Conexion conexion)
        {
            try
            {
                return conexion.ObtenerIdsSociosSinHuella();
            }
            catch (Exception)
            {
                // Sin permiso o sin conexión: no se afirma nada sobre las huellas (ver HuellaConocida); el resto sigue funcionando.
                return null;
            }
        }

        private static Dictionary<long, Membresias_agregar> ObtenerPlanes()
        {
            Dictionary<long, Membresias_agregar> planes = new Dictionary<long, Membresias_agregar>();
            try
            {
                // Recepción solo puede consultar los planes activos (permiso VerPlanesActivos); el catálogo completo
                // (incluye retirados) se reserva al rol con VerCatalogoPlanes. Así no se pide un permiso que sería denegado y auditado.
                Membresias_conexion membresias = new Membresias_conexion();
                DataTable catalogo;
                if (Autorizacion.TienePermisoActual(PermisoOperacion.VerCatalogoPlanes))
                {
                    catalogo = membresias.ObtenerMembresia(true);
                }
                else if (Autorizacion.TienePermisoActual(PermisoOperacion.VerPlanesActivos))
                {
                    catalogo = new DataTable();
                    foreach (string col in new[] { "id", "Nombre", "Duracion", "Precio", "UnidadDuracion" })
                    {
                        catalogo.Columns.Add(col, typeof(object));
                    }

                    foreach (Membresias_agregar activo in membresias.ObtenerMembresiasActivas())
                    {
                        catalogo.Rows.Add(activo.id, activo.Nombre, activo.Duracion, activo.Precio, activo.UnidadDuracion);
                    }
                }
                else
                {
                    return planes;
                }

                foreach (DataRow fila in catalogo.Rows)
                {
                    long id = Convert.ToInt64(fila["id"]);
                    planes[id] = new Membresias_agregar
                    {
                        id = id,
                        Nombre = fila["Nombre"].ToString(),
                        Duracion = Convert.ToInt32(fila["Duracion"]),
                        Precio = Convert.ToDecimal(fila["Precio"]),
                        UnidadDuracion = fila["UnidadDuracion"] == DBNull.Value ? string.Empty : fila["UnidadDuracion"].ToString()
                    };
                }
            }
            catch (Exception)
            {
                // Sin permiso de catálogo: la lista se muestra sin precio ni aviso de renovación.
            }

            return planes;
        }

        private static string TextoDuracion(Membresias_agregar plan)
        {
            bool meses = string.Equals(plan.UnidadDuracion, "Meses", StringComparison.OrdinalIgnoreCase);
            string unidad = meses ? (plan.Duracion == 1 ? "mes" : "meses") : (plan.Duracion == 1 ? "día" : "días");
            return plan.Duracion.ToString(Mexico) + " " + unidad;
        }

        private static string TextoPrecio(decimal precio)
        {
            return precio.ToString(precio % 1 == 0 ? "C0" : "C2", Mexico);
        }

        private static string TextoOVacio(object valor, string vacio)
        {
            string texto = valor == null || valor == DBNull.Value ? null : valor.ToString().Trim();
            return string.IsNullOrEmpty(texto) ? vacio : texto;
        }

        private static void AgregarColumna(DataTable dt, string nombre, Type tipo)
        {
            if (!dt.Columns.Contains(nombre))
            {
                dt.Columns.Add(nombre, tipo);
            }
        }

        private static void PrepararColumnasVista(DataTable dt, HashSet<long> sinHuella, Dictionary<long, Membresias_agregar> planes)
        {
            string[] textos =
            {
                "Iniciales", "EstadoClave", "EstadoEtiqueta", "VigenciaTexto", "VigenciaRango", "HuellaTexto", "PlanDetalle",
                "TelefonoTexto", "DireccionTexto", "EdadTexto", "RegistroTexto", "InicioTexto", "FinTexto", "RestanTexto", "AvisoPago"
            };
            foreach (string nombre in textos)
            {
                AgregarColumna(dt, nombre, typeof(string));
            }

            AgregarColumna(dt, "Progreso", typeof(double));
            AgregarColumna(dt, "DiasRestantes", typeof(int));
            AgregarColumna(dt, "TieneHuella", typeof(bool));
            AgregarColumna(dt, "HuellaConocida", typeof(bool));
            bool huellaConocida = sinHuella != null;

            DateTime hoy = DateTime.Today;

            foreach (DataRow fila in dt.Rows)
            {
                var palabras = fila["nombre"].ToString().Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
                fila["Iniciales"] = string.Concat(palabras.Take(2).Select(p => StringInfo.GetNextTextElement(p))).ToUpperInvariant();

                DateTime? inicio = fila["fechaInicio"] == DBNull.Value ? (DateTime?)null : Convert.ToDateTime(fila["fechaInicio"]);
                DateTime? fin = fila["fechaFin"] == DBNull.Value ? (DateTime?)null : Convert.ToDateTime(fila["fechaFin"]);
                EstadoVigencia estado = VigenciaVista.Evaluar(inicio, fin, hoy, fila["idMembresia"] != DBNull.Value);

                fila["EstadoClave"] = estado.Clave;
                fila["EstadoEtiqueta"] = estado.Etiqueta;
                fila["VigenciaTexto"] = estado.Texto;
                fila["Progreso"] = estado.Progreso;
                fila["DiasRestantes"] = estado.Dias.HasValue ? (object)estado.Dias.Value : DBNull.Value;
                fila["VigenciaRango"] = fin.HasValue
                    ? (inicio.HasValue ? inicio.Value.ToString("dd/MM/yyyy") : "—") + " → " + fin.Value.ToString("dd/MM/yyyy")
                    : "Sin vigencia";
                fila["InicioTexto"] = inicio.HasValue ? inicio.Value.ToString("dd/MM/yyyy") : "—";
                fila["FinTexto"] = fin.HasValue ? fin.Value.ToString("dd/MM/yyyy") : "—";
                fila["RestanTexto"] = estado.Dias.HasValue ? VigenciaVista.Plural(Math.Max(0, estado.Dias.Value)) : "—";

                long id = Convert.ToInt64(fila["id"]);
                bool tieneHuella = !huellaConocida || !sinHuella.Contains(id);
                fila["HuellaConocida"] = huellaConocida;
                fila["TieneHuella"] = tieneHuella;
                fila["HuellaTexto"] = !huellaConocida ? "No disponible" : tieneHuella ? "Registrada" : "Sin registrar";

                fila["TelefonoTexto"] = TextoOVacio(fila["telefono"], "Sin teléfono");
                fila["DireccionTexto"] = TextoOVacio(fila["direccion"], "—");
                fila["EdadTexto"] = fila["edad"] == DBNull.Value ? "—" : fila["edad"] + " años";
                fila["RegistroTexto"] = fila["fechaRegistro"] == DBNull.Value ? "—" : Convert.ToDateTime(fila["fechaRegistro"]).ToString("dd/MM/yyyy");

                Membresias_agregar plan = null;
                if (fila["idMembresia"] != DBNull.Value)
                {
                    planes.TryGetValue(Convert.ToInt64(fila["idMembresia"]), out plan);
                }

                fila["PlanDetalle"] = plan == null ? string.Empty : TextoPrecio(plan.Precio) + " · " + TextoDuracion(plan);
                fila["AvisoPago"] = ConstruirAvisoPago(estado, inicio, fin, plan, hoy);
            }
        }

        private static string ConstruirAvisoPago(EstadoVigencia estado, DateTime? inicio, DateTime? fin, Membresias_agregar plan, DateTime hoy)
        {
            if (!fin.HasValue)
            {
                return string.Empty;
            }

            if (estado.Clave == "bad")
            {
                return estado.Texto + ". Al pagar, la vigencia empieza hoy.";
            }

            if (estado.Clave == "pend")
            {
                return estado.Texto + ". No puede entrar hasta esa fecha.";
            }

            if (plan == null || plan.Duracion <= 0)
            {
                return string.Empty;
            }

            DateTime nuevoFin = VigenciaCalculador.CalcularVigencia(inicio, fin, hoy, plan.Duracion, plan.UnidadDuracion).FechaFin;
            return "Si paga hoy, los días se suman: terminaría el " + nuevoFin.ToString("dd/MM/yyyy") + ".";
        }

        private void ActualizarConteos(DataTable dt, bool huellasDesconocidas)
        {
            int total = dt.Rows.Count;
            int activos = 0, vencen = 0, inactivos = 0, sinHuella = 0;
            foreach (DataRow fila in dt.Rows)
            {
                string clave = fila["EstadoClave"] as string;
                if (clave == "ok" || clave == "warn") activos++;
                if (clave == "warn") vencen++;
                if (clave == "bad" || clave == "gray" || clave == "pend") inactivos++;
                if ((bool)fila["HuellaConocida"] && !(bool)fila["TieneHuella"]) sinHuella++;
            }

            chipTodos.Content = "Todos  " + total;
            chipActivos.Content = "Activos  " + activos;
            chipVencen.Content = "Vencen pronto  " + vencen;
            chipInactivos.Content = "Inactivos  " + inactivos;
            chipSinHuella.Content = huellasDesconocidas ? "Sin huella  ?" : "Sin huella  " + sinHuella;
            chipSinHuella.IsEnabled = !huellasDesconocidas;
            chipSinHuella.ToolTip = huellasDesconocidas ? "No se pudo consultar las huellas registradas" : null;
            txtAvisoHuellas.Visibility = huellasDesconocidas ? Visibility.Visible : Visibility.Collapsed;
            if (huellasDesconocidas && _filtroEstado == "sinhuella")
            {
                // El filtro ya no es fiable: se vuelve a "Todos" en vez de mostrar una lista vacía engañosa.
                _filtroEstado = "todos";
                chipTodos.IsChecked = true;
                FiltroTabla.Aplicar(dt.DefaultView, txtSearch.Text, ExpresionFiltroEstado());
            }
            txtResumenMiembros.Text = activos + " activos de " + total;
        }

        private void RestaurarSeleccion(DataView vista, long? idPrevio)
        {
            if (!idPrevio.HasValue)
            {
                return;
            }

            foreach (DataRowView fila in vista)
            {
                if ((long)fila.Row["id"] == idPrevio.Value)
                {
                    membersDataGrid.SelectedItem = fila;
                    return;
                }
            }

            MostrarFicha(null);
        }

        // ---------- Ficha superpuesta ----------

        private void CerrarFicha()
        {
            object fila = membersDataGrid.SelectedItem;
            bool focoEnFicha = FocoEnFicha();
            membersDataGrid.SelectedItem = null;

            // El foco vuelve a la fila de la que salió la ficha, no al principio de la ventana; Enter la abre de nuevo.
            if (focoEnFicha && fila != null)
            {
                EnfocarFila(fila);
            }
        }

        private void EnfocarFila(object fila)
        {
            // La fila puede no tener contenedor todavía (tabla virtualizada o recién filtrada).
            membersDataGrid.ScrollIntoView(fila);
            membersDataGrid.UpdateLayout();
            membersDataGrid.CurrentCell = new DataGridCellInfo(fila, membersDataGrid.Columns[0]);
            DataGridRow contenedor = membersDataGrid.ItemContainerGenerator.ContainerFromItem(fila) as DataGridRow;
            if (contenedor == null || !contenedor.MoveFocus(new TraversalRequest(FocusNavigationDirection.First)))
            {
                membersDataGrid.Focus();
            }
        }

        // Foco lógico de la ventana: sigue apuntando a la ficha aunque un diálogo modal acabe de cerrarse.
        private bool FocoEnFicha()
        {
            Window ventana = Window.GetWindow(this);
            return ventana != null
                && FocusManager.GetFocusedElement(ventana) is Visual enfocado
                && fichaPanel.IsAncestorOf(enfocado);
        }

        private void MostrarFicha(DataRowView fila)
        {
            _aperturaFicha++;
            if (fila == null)
            {
                _idSeleccionado = null;
                fichaPanel.DataContext = null;
                fichaPanel.Visibility = Visibility.Collapsed;
                return;
            }

            long id = (long)fila.Row["id"];
            if (_idSeleccionado != id)
            {
                fichaScroll.ScrollToTop();
            }

            _idSeleccionado = id;
            fichaPanel.DataContext = fila;

            string clave = fila.Row["EstadoClave"] as string;
            string texto = clave == "ok" ? "Ok" : clave == "warn" ? "Warn" : clave == "bad" ? "Bad" : "Muted";
            string fondo = clave == "ok" ? "OkBg" : clave == "warn" ? "WarnBg" : clave == "bad" ? "BadBg" : "GrayBg";

            FichaBadge.SetResourceReference(Border.BackgroundProperty, fondo);
            FichaStatus.SetResourceReference(TextBlock.ForegroundProperty, texto);
            FichaBarra.SetResourceReference(ProgressBar.ForegroundProperty, clave == "warn" ? "Warn" : clave == "bad" ? "Bad" : "Brand");

            FichaRestan.SetResourceReference(TextBlock.ForegroundProperty, clave == "warn" ? "Warn" : clave == "bad" ? "Bad" : "Ink");

            string aviso = fila.Row["AvisoPago"] as string;
            FichaAviso.Visibility = string.IsNullOrEmpty(aviso) ? Visibility.Collapsed : Visibility.Visible;
            FichaAviso.SetResourceReference(Border.BackgroundProperty, clave == "bad" ? "BadBg" : clave == "warn" ? "WarnBg" : "Soft");
            FichaAvisoTexto.SetResourceReference(TextBlock.ForegroundProperty, clave == "bad" ? "Bad" : clave == "warn" ? "Warn" : "Ink2");

            bool huellaConocida = (bool)fila.Row["HuellaConocida"];
            bool tieneHuella = (bool)fila.Row["TieneHuella"];
            FichaHuella.SetResourceReference(TextBlock.ForegroundProperty, !huellaConocida ? "Muted" : tieneHuella ? "Ok" : "Warn");
            // Sin saber si hay huella (la consulta falló) no se ofrece registrar ni reemplazar.
            btnHuellaFicha.Visibility = huellaConocida && Autorizacion.TienePermisoActual(PermisoOperacion.EditarSocio)
                ? Visibility.Visible
                : Visibility.Collapsed;
            btnQuitarHuellaFicha.Visibility = tieneHuella ? btnHuellaFicha.Visibility : Visibility.Collapsed;
            btnHuellaFicha.Content = tieneHuella ? "Reemplazar" : "Registrar";
            AutomationProperties.SetName(btnHuellaFicha, tieneHuella ? "Reemplazar huella" : "Registrar huella");
            fichaPanel.Visibility = Visibility.Visible;
        }
    }
}
