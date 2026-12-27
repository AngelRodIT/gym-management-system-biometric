using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Input;
using System.Windows.Controls;
using System.Windows.Threading;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;
using Sistema_Gimnasio.Views;

namespace Sistema_Gimnasio
{
    public partial class MainWindow : Window
    {
        private readonly MonitorInactividad _monitorInactividad;
        private SistemaAcceso _ventanaAcceso;
        private bool _bloqueoEnCurso;
        private bool _cerrandoVentana;
        private string _ultimoUsuarioSesion;
        private Button _botonActivo;

        public MainWindow()
        {
            Autorizacion.ExigirAutenticado("Abrir ventana principal");
            InitializeComponent();
            // A 1366×768 con escala del 125 % el área de trabajo mide menos de 720: sin esto, la barra superior queda fuera.
            Height = Math.Min(Height, SystemParameters.WorkArea.Height);

            _monitorInactividad = new MonitorInactividad(SesionOperador.TiempoInactividadPorDefecto);
            _monitorInactividad.InactividadDetectada += MonitorInactividad_InactividadDetectada;
            _monitorInactividad.Iniciar();

            // Cualquier cierre de sesión que no venga de la interfaz (caducidad detectada por una consulta automática del
            // modo acceso, revocación en el servidor) debe acabar en el login: el monitor de inactividad no actúa sin sesión.
            _ultimoUsuarioSesion = SesionOperador.Actual != null ? SesionOperador.Actual.Usuario : null;
            SesionOperador.SesionCambiada += SesionOperador_SesionCambiada;
            NotificadorCambioMiembro.OnMiembroModificado += MiembroModificado;

            AplicarContextoOperador();
            CargarVistaInicial();
        }

        private void AplicarContextoOperador()
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            // Se llama al iniciar sesión y al desbloquear: la búsqueda global nunca arrastra el texto del operador previo.
            txtBusquedaGlobal.Clear();
            if (actual != null)
            {
                txtOperadorActual.Text = string.Format("{0} ({1})", actual.NombreCompleto, actual.RolEtiqueta);
            }
            else
            {
                txtOperadorActual.Text = "Sin sesión";
            }

            bool puedeVerReportes = Autorizacion.TienePermisoActual(PermisoOperacion.VerReportesIngresos);
            bool puedeGestionarPlanes = Autorizacion.TienePermisoActual(PermisoOperacion.VerCatalogoPlanes);
            bool puedeGestionarUsuarios = Autorizacion.TienePermisoActual(PermisoOperacion.GestionarOperadores);

            InicioButton.Visibility = puedeVerReportes ? Visibility.Visible : Visibility.Collapsed;
            pagosButton.Visibility = puedeVerReportes ? Visibility.Visible : Visibility.Collapsed;
            membresiasButton.Visibility = puedeGestionarPlanes ? Visibility.Visible : Visibility.Collapsed;
            usuariosButton.Visibility = puedeGestionarUsuarios ? Visibility.Visible : Visibility.Collapsed;
            ventasButton.Visibility = Autorizacion.TienePermisoActual(PermisoOperacion.VenderProductos) || Autorizacion.TienePermisoActual(PermisoOperacion.VerVentas)
                ? Visibility.Visible : Visibility.Collapsed;
            configuracionButton.Visibility = Autorizacion.TienePermisoActual(PermisoOperacion.ConfigurarSistema) ? Visibility.Visible : Visibility.Collapsed;
            ActualizarAvisoLimpieza();
            ActualizarAvisoMigraciones();
            accesoButton.Visibility = Autorizacion.TienePermisoActual(PermisoOperacion.OperarAcceso) ? Visibility.Visible : Visibility.Collapsed;
            bloquearAccesoButton.Visibility = Autorizacion.TienePermisoActual(PermisoOperacion.OperarAcceso) ? Visibility.Visible : Visibility.Collapsed;
        }

        private void MostrarVista(Button boton, UserControl vista)
        {
            if (_botonActivo != null)
                _botonActivo.Tag = null;

            _botonActivo = boton;
            _botonActivo.Tag = "Active";
            MainContent.Content = vista;
        }

        private void CargarVistaInicial()
        {
            try
            {
                if (Autorizacion.TienePermisoActual(PermisoOperacion.VerReportesIngresos))
                {
                    MostrarVista(InicioButton, new InicioView());
                }
                else
                {
                    MostrarVista(miembrosButton, new MiembrosView());
                }
            }
            catch (AutorizacionException ex)
            {
                if (SesionOperador.EstaAutenticado) { MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning); }
            }
        }

        private void SesionOperador_SesionCambiada(object sender, OperadorAutenticado operador)
        {
            if (operador != null)
            {
                _ultimoUsuarioSesion = operador.Usuario;
                return;
            }

            if (_cerrandoVentana)
            {
                return;
            }

            // Cerrar() borra MotivoFinSesion antes de avisar: el motivo real (servidor, tope de 12 h, cuenta desactivada)
            // se toma de UltimoMotivoCierre ahora, antes de que otra sesión lo reemplace.
            string motivoCierre = SesionOperador.UltimoMotivoCierre ?? SesionOperador.MotivoFinInactividad;

            // Puede llegar desde un hilo de fondo (consultas del modo acceso): se pasa al hilo de la interfaz.
            Dispatcher.BeginInvoke(DispatcherPriority.Normal, new Action(() =>
            {
                // Un solo bloqueo a la vez: el guard _bloqueoEnCurso también cubre el aviso del MonitorInactividad
                // y el bloqueo ya iniciado por el propio menú; si ya se volvió a iniciar sesión, no hay nada que hacer.
                if (_cerrandoVentana || _bloqueoEnCurso || SesionOperador.EstaAutenticado
                    || Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished)
                {
                    return;
                }

                BloquearPorInactividadOCambio(
                    porInactividad: true,
                    mensajeBloqueo: motivoCierre);
            }));
        }

        private void MonitorInactividad_InactividadDetectada(object sender, EventArgs e)
        {
            // Mismo flujo para inactividad, rechazo de la renovación en el servidor o tope de 12 h (#31/#39).
            BloquearPorInactividadOCambio(
                porInactividad: true,
                mensajeBloqueo: SesionOperador.MotivoFinSesion ?? SesionOperador.UltimoMotivoCierre ?? SesionOperador.MotivoFinInactividad);
        }

        // Aviso que debe verlo el operador al volver a iniciar sesión (p. ej. un cobro confirmado cuya entrada no se registró
        // porque la sesión terminó con el cobro abierto: el bloqueo cierra la pantalla de acceso antes de poder avisar en ella).
        // Cada uno se guarda, mientras la aplicación siga abierta, hasta que entre alguien con el permiso de la operación (#122).
        private static readonly List<KeyValuePair<PermisoOperacion, string>> _avisosPendientes = new List<KeyValuePair<PermisoOperacion, string>>();

        internal static void RegistrarAvisoTrasLogin(PermisoOperacion permiso, string aviso)
        {
            _avisosPendientes.Add(new KeyValuePair<PermisoOperacion, string>(permiso, aviso));

            // Si el resultado llega cuando ya se inició sesión, no habrá otro inicio de sesión que lo muestre.
            MainWindow principal = Application.Current != null ? Application.Current.MainWindow as MainWindow : null;
            if (principal != null && !principal._bloqueoEnCurso && SesionOperador.EstaAutenticado)
            {
                principal.MostrarAvisosPendientes();
            }
        }

        // Sesión que tiene un aviso abierto: lo que llegue entretanto lo muestra ese mismo bucle.
        private static long? _sesionConAviso;

        private void MostrarAvisosPendientes()
        {
            int reservados = 0;
            // Cerrado con la X: no cuenta como leído y espera al siguiente inicio de sesión (#125).
            List<KeyValuePair<PermisoOperacion, string>> sinLeer = new List<KeyValuePair<PermisoOperacion, string>>();
            long sesion = SesionOperador.Generacion;
            if (_sesionConAviso == sesion) return;

            _sesionConAviso = sesion;
            while (SesionOperador.EstaAutenticado && SesionOperador.Generacion == sesion)
            {
                ILookup<bool, KeyValuePair<PermisoOperacion, string>> avisos = _avisosPendientes.ToLookup(a => Autorizacion.TienePermisoActual(a.Key));
                List<KeyValuePair<PermisoOperacion, string>> visibles = avisos[true].Where(a => !sinLeer.Contains(a)).ToList();
                List<string> textos = visibles.Select(a => a.Value).ToList();
                if (avisos[false].Count() > reservados)
                {
                    textos.Add("Una entrada pedida en una sesión anterior quedó por revisar. Tu cuenta no puede ver el detalle: avisa a quien la pidió o a un administrador.");
                }

                reservados = avisos[false].Count();
                if (textos.Count == 0) break;

                // Si lo cerró un bloqueo o la X, nadie lo aceptó: se conserva para el siguiente inicio de sesión.
                if (AbrirAviso(string.Join("\n\n", textos))) visibles.ForEach(a => _avisosPendientes.Remove(a));
                else sinLeer.AddRange(visibles);
            }

            if (_sesionConAviso == sesion) _sesionConAviso = null;
        }

        // Una ventana y no un MessageBox: el bloqueo la oculta y la cierra como a las demás, y no deja los datos a la vista (#122).
        // Devuelve si se pulsó «Aceptar».
        private bool AbrirAviso(string texto)
        {
            bool aceptado = false;
            Button aceptar = new Button { Content = "Aceptar", IsDefault = true, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 16, 0, 0) };
            aceptar.SetResourceReference(StyleProperty, "PrimaryAction");
            StackPanel contenido = new StackPanel { Margin = new Thickness(20) };
            contenido.Children.Add(new TextBlock { Text = texto, TextWrapping = TextWrapping.Wrap, FontSize = 14 });
            contenido.Children.Add(aceptar);
            Window aviso = new Window
            {
                Title = "Entrada por revisar",
                Owner = IsVisible ? (Window)this : _ventanaAcceso,
                Width = 480,
                SizeToContent = SizeToContent.Height,
                ResizeMode = ResizeMode.NoResize,
                WindowStartupLocation = WindowStartupLocation.CenterScreen,
                Content = contenido
            };
            aviso.SetResourceReference(BackgroundProperty, "DialogBg");
            aviso.SetResourceReference(ForegroundProperty, "Ink");
            aceptar.Click += (s, e) => { aceptado = true; aviso.Close(); };
            aviso.ShowDialog();
            return aceptado;
        }

        private void BloquearPorInactividadOCambio(bool porInactividad, string mensajeBloqueo)
        {
            if (_bloqueoEnCurso)
            {
                return;
            }

            _bloqueoEnCurso = true;
            string usuarioPrevio = SesionOperador.Actual != null ? SesionOperador.Actual.Usuario : _ultimoUsuarioSesion;

            _monitorInactividad.Detener();
            // Primero se oculta todo y se cierra la sesión; las ventanas se cierran después. Así no depende de SQL ni de lo que responda una
            // ventana: con la sesión abierta, la de un cobro en curso no se deja cerrar y abre un mensaje. Ocultar una ventana modal hace además
            // que su ShowDialog vuelva; si solo se cerrara su dueña, no volvería y no se avisaría de la entrada pendiente (#122).
            // Los cuadros de mensaje van antes: se responden como «No» y lo que sigue a cada uno se ejecuta ya sin sesión (#125).
            CuadrosMensaje.Cerrar();
            OcultarVentanas();

            try
            {
                new ServicioOperadores().CerrarSesionSinEsperar(porInactividad: porInactividad);
            }
            catch
            {
                SesionOperador.Cerrar();
            }

            CerrarVentanasSecundariasAbiertas();
            MainContent.Content = null;
            // Lo que el operador anterior buscó no debe verse al volver a entrar (otro operador, otro contexto).
            txtBusquedaGlobal.Clear();

            DiferirLoginDesbloqueo(porInactividad, mensajeBloqueo, usuarioPrevio);
        }

        private void DiferirLoginDesbloqueo(bool porInactividad, string mensajeBloqueo, string usuarioPrevio)
        {
            // Diferir LoginWindow.ShowDialog() para permitir que cualquier bucle modal activo
            // (FormAgregar/FormEditar en WinForms o diálogos WPF) termine antes de mostrar el login.
            Dispatcher.BeginInvoke(
                DispatcherPriority.Normal,
                new Action(() => MostrarLoginDesbloqueo(porInactividad, mensajeBloqueo, usuarioPrevio)));
        }

        private void MostrarLoginDesbloqueo(bool porInactividad, string mensajeBloqueo, string usuarioPrevio)
        {
            // Un mensaje abierto después de bloquear: se cierra y se espera a que termine quien lo abrió. Si no, el inicio de sesión se
            // abriría dentro de él y lo que lo sigue se ejecutaría con la sesión de quien entre (#125).
            if (CuadrosMensaje.Cerrar() > 0)
            {
                DiferirLoginDesbloqueo(porInactividad, mensajeBloqueo, usuarioPrevio);
                return;
            }

            bool entro = false;
            try
            {
                if (Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished)
                {
                    return;
                }

                // Garantizar que ningún diálogo WinForms o ventana auxiliar permanezca visible antes del login.
                CerrarVentanasSecundariasAbiertas();

                LoginWindow desbloqueo = new LoginWindow(
                    modoDesbloqueo: true,
                    mensajeBloqueo: mensajeBloqueo,
                    usuarioSugerido: porInactividad ? usuarioPrevio : null);

                bool? resultado = desbloqueo.ShowDialog();
                if (resultado == true && SesionOperador.EstaAutenticado)
                {
                    AplicarContextoOperador();
                    CargarVistaInicial();
                    this.Show();
                    this.Activate();
                    _monitorInactividad.ReanudarTrasDesbloqueo();
                    entro = true;
                }
                else if (Application.Current != null)
                {
                    Application.Current.Shutdown(0);
                }
            }
            finally
            {
                _bloqueoEnCurso = false;
            }

            // Ya fuera del bloqueo: con un aviso abierto, la sesión también debe poder bloquearse.
            if (entro) MostrarAvisosPendientes();
        }

        private void OcultarVentanas()
        {
            RegistroFormulariosAbiertos.CerrarTodos();
            this.Hide();
            if (Application.Current == null)
            {
                return;
            }

            foreach (Window w in Application.Current.Windows.Cast<Window>().ToList())
            {
                try
                {
                    w.Hide();
                }
                catch (InvalidOperationException)
                {
                    // Ya se estaba cerrando.
                }
            }
        }

        private void CerrarVentanasSecundariasAbiertas()
        {
            CerrarVentanaAccesoSiAbierta();
            RegistroFormulariosAbiertos.CerrarTodos();

            if (Application.Current == null)
            {
                return;
            }

            // Cerrar cualquier ventana auxiliar WPF abierta (AuditoriaWindow, UsuariosWindow, CambiarClaveWindow, PagoButWindow, etc.)
            // además de los diálogos WinForms cerrados arriba (FormAgregar, FormEditar), para impedir que permanezcan visibles tras el bloqueo.
            Window[] ventanas = new Window[Application.Current.Windows.Count];
            Application.Current.Windows.CopyTo(ventanas, 0);
            for (int i = 0; i < ventanas.Length; i++)
            {
                Window w = ventanas[i];
                if (w != null && !ReferenceEquals(w, this))
                {
                    try
                    {
                        w.Close();
                    }
                    catch
                    {
                        // Ignorar si ya fue cerrada.
                    }
                }
            }
        }

        private void CerrarVentanaAccesoSiAbierta()
        {
            if (_ventanaAcceso != null)
            {
                try
                {
                    _ventanaAcceso.Close();
                }
                catch
                {
                    // Ignorar si ya fue cerrada.
                }
                finally
                {
                    _ventanaAcceso = null;
                }
            }
        }

        protected override void OnClosed(EventArgs e)
        {
            _cerrandoVentana = true;
            SesionOperador.SesionCambiada -= SesionOperador_SesionCambiada;
            NotificadorCambioMiembro.OnMiembroModificado -= MiembroModificado;
            _monitorInactividad.InactividadDetectada -= MonitorInactividad_InactividadDetectada;
            _monitorInactividad.Dispose();
            CerrarVentanaAccesoSiAbierta();
            base.OnClosed(e);
        }

        private void Border_MouseDown(object sender, MouseButtonEventArgs e)
        {
            if (e.ChangedButton == MouseButton.Left)
            {
                DragMove();
            }
        }

        private bool isMaximized = false;

        private void Border_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
        {
            if (e.ClickCount == 2)
            {
                if (isMaximized)
                {
                    this.WindowState = WindowState.Normal;
                    this.Width = 1080;
                    this.Height = Math.Min(720, SystemParameters.WorkArea.Height);

                    isMaximized = false;
                }
                else
                {
                    this.WindowState = WindowState.Maximized;

                    isMaximized = true;
                }
            }
        }

        private void maximizingButton_Click(object sender, RoutedEventArgs e)
        {
            ToggleWindowState();
        }

        public void ToggleWindowState()
        {
            if (this.WindowState == WindowState.Normal)
            {
                this.WindowState = WindowState.Maximized;
            }
            else
            {
                this.WindowState = WindowState.Normal;
            }
        }

        private void closeButton_Click_1(object sender, RoutedEventArgs e)
        {
            this.Close();
        }

        private void minimizeButton_Click(object sender, RoutedEventArgs e)
        {
            this.WindowState = WindowState.Minimized;
        }

        private void InicioButton_Click(object sender, RoutedEventArgs e)
        {
            EjecutarConPermiso(PermisoOperacion.VerReportesIngresos, "Ver tablero de ingresos", () =>
            {
                MostrarVista(InicioButton, new InicioView());
            });
        }

        private void miembrosButton_Click(object sender, RoutedEventArgs e)
        {
            EjecutarConPermiso(PermisoOperacion.VerSocios, "Ver socios", () =>
            {
                MostrarVista(miembrosButton, new MiembrosView());
            });
        }

        /// <summary>Abre Miembros (con permiso) y aplica búsqueda, filtro "vencen pronto" o prepara el cobro.</summary>
        internal void AbrirMiembros(string busqueda, bool vencenPronto, bool prepararCobro)
        {
            EjecutarConPermiso(PermisoOperacion.VerSocios, "Ver socios", () =>
            {
                MiembrosView vista = new MiembrosView();
                MostrarVista(miembrosButton, vista);
                if (!string.IsNullOrWhiteSpace(busqueda)) vista.AplicarBusqueda(busqueda);
                if (vencenPronto) vista.MostrarVencenPronto();
                if (prepararCobro) vista.PrepararCobro();
            });
        }

        // Ctrl+K enfoca la búsqueda global.
        private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            if (Keyboard.Modifiers != ModifierKeys.Control || MainContent == null)
            {
                return;
            }

            switch (e.Key)
            {
                case Key.K:
                    // La búsqueda vive en la barra superior: no hace falta expandir el menú lateral.
                    txtBusquedaGlobal.Focus();
                    txtBusquedaGlobal.SelectAll();
                    break;
                default:
                    return;
            }

            e.Handled = true;
        }

        private void txtBusquedaGlobal_KeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape)
            {
                txtBusquedaGlobal.Clear();
                e.Handled = true;
                return;
            }

            if (e.Key != Key.Enter)
            {
                return;
            }

            string texto = txtBusquedaGlobal.Text.Trim();
            if (texto.Length > 0)
            {
                AbrirMiembros(texto, false, false);
            }

            e.Handled = true;
        }

        private void pagosButton_Click(object sender, RoutedEventArgs e)
        {
            AbrirPagos();
        }

        internal void AbrirPagos()
        {
            EjecutarConPermiso(PermisoOperacion.VerReportesIngresos, "Ver reportes de ingresos", () =>
            {
                MostrarVista(pagosButton, new PagosView());
            });
        }

        private void membresiasButton_Click(object sender, RoutedEventArgs e)
        {
            EjecutarConPermiso(PermisoOperacion.VerCatalogoPlanes, "Administrar planes de membresía", () =>
            {
                MostrarVista(membresiasButton, new MembresiasView());
            });
        }

        private void visitasButton_Click(object sender, RoutedEventArgs e)
        {
            EjecutarConPermiso(PermisoOperacion.VerVisitas, "Ver y cobrar visitas", () =>
            {
                MostrarVista(visitasButton, new VisitasView());
            });
        }

        private void ventasButton_Click(object sender, RoutedEventArgs e)
        {
            PermisoOperacion permiso = Autorizacion.TienePermisoActual(PermisoOperacion.VenderProductos) ? PermisoOperacion.VenderProductos : PermisoOperacion.VerVentas;
            EjecutarConPermiso(permiso, "Ventas de productos", () =>
            {
                MostrarVista(ventasButton, new VentasView());
            });
        }

        private void acessoButton_Click(object sender, RoutedEventArgs e)
        {
            // SistemaAcceso comprueba el permiso (ServicioAsistencia.ComprobarAperturaVistaAcceso). Si SQL no responde
            // al revalidar al operador, la vista se abre en modo contingencia (DatosNoDisponibles) en vez de lanzar.
            try
            {
                CerrarVentanaAccesoSiAbierta();
                _ventanaAcceso = new SistemaAcceso();
                if (!SesionOperador.EstaAutenticado) return; // El bloqueo ya la cerró (#125).
                _ventanaAcceso.Closed += (s, args) => _ventanaAcceso = null;
                _ventanaAcceso.Show();
            }
            catch (AutorizacionException ex)
            {
                if (SesionOperador.EstaAutenticado) { MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning); }
            }
            catch (Exception ex)
            {
                MostrarDatosNoDisponibles("Abrir sistema de acceso", ex);
            }
        }

        /// <summary>
        /// "Bloquear · modo acceso": abre la pantalla de recepción a pantalla completa y oculta el panel. La sesión de operador
        /// sigue activa (el acceso la necesita para registrar entradas). Para volver al panel se usa el mismo bloqueo de siempre:
        /// se cierra la sesión y LoginWindow en modo desbloqueo pide las credenciales (ver SalirModoAcceso).
        /// </summary>
        private void bloquearAccesoButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                CerrarVentanaAccesoSiAbierta();
                SistemaAcceso ventana = new SistemaAcceso(true);
                if (!SesionOperador.EstaAutenticado) return; // El bloqueo ya la cerró (#125).
                _ventanaAcceso = ventana;
                ventana.Closed += (s, args) =>
                {
                    if (ReferenceEquals(_ventanaAcceso, ventana))
                    {
                        _ventanaAcceso = null;
                    }

                    // Cerrar la pantalla de otra forma (Alt+F4, por ejemplo) con el panel oculto no devuelve al panel:
                    // equivale a pedir salir del modo acceso y exige iniciar sesión, también si el servidor ya revocó
                    // la sesión (EstaAutenticado falso). Solo se omite si ya hay un bloqueo o se está cerrando la aplicación.
                    bool cerrandoAplicacion = _cerrandoVentana || Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished;
                    if (!_bloqueoEnCurso && !cerrandoAplicacion && !IsVisible)
                    {
                        SalirModoAcceso();
                    }
                };
                ventana.Show();
                Hide();
            }
            catch (AutorizacionException ex)
            {
                if (SesionOperador.EstaAutenticado) { MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning); }
            }
            catch (Exception ex)
            {
                _ventanaAcceso = null;
                Show();
                MostrarDatosNoDisponibles("Abrir sistema de acceso", ex);
            }
        }

        /// <summary>Salida del modo acceso: mismo flujo que "Bloquear" (cierra sesión y pide credenciales para volver).</summary>
        internal void SalirModoAcceso()
        {
            BloquearPorInactividadOCambio(
                porInactividad: false,
                mensajeBloqueo: "Modo acceso finalizado. Inicia sesión para volver al panel.");
        }

        private static void MostrarDatosNoDisponibles(string contexto, Exception ex)
        {
            MessageBox.Show(
                "No se pudo completar \"" + contexto + "\" porque la base de datos no está disponible.\n\n" +
                "No admitir automáticamente: aplicar la contingencia en papel (Docs/OPERATIONS.md §6) y avisar al responsable.\n\n" +
                "Detalle: " + ex.Message,
                "Datos no disponibles",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }

        private void usuariosButton_Click(object sender, RoutedEventArgs e)
        {
            EjecutarConPermiso(PermisoOperacion.GestionarOperadores, "Administrar usuarios y roles", () =>
            {
                UsuariosWindow ventana = new UsuariosWindow();
                if (!SesionOperador.EstaAutenticado) return; // El bloqueo ya la cerró (#125).
                ventana.Owner = this;
                ventana.ShowDialog();
            });
        }

        private void configuracionButton_Click(object sender, RoutedEventArgs e)
        {
            EjecutarConPermiso(PermisoOperacion.ConfigurarSistema, "Abrir configuración", () =>
            {
                ConfiguracionView vista = new ConfiguracionView();
                vista.LimpiezaCambiada += (s, args) => ActualizarAvisoLimpieza();
                MostrarVista(configuracionButton, vista);
            });
        }

        // Renovar, editar o borrar a un socio en este puesto puede cambiar cuántos hay por revisar. El aviso llega desde cualquier hilo.
        private void MiembroModificado()
        {
            Dispatcher.BeginInvoke((Action)ActualizarAvisoLimpieza);
        }

        private int _consultaAvisoLimpieza;

        // «Configuración (3)»: aviso, sin interrumpir, de que hay socios vencidos por revisar. Se consulta en segundo plano al iniciar
        // sesión; si falla, el menú queda sin número y la propia vista mostrará el error al abrirla.
        private void ActualizarAvisoLimpieza()
        {
            int consulta = ++_consultaAvisoLimpieza;
            txtConfiguracion.Text = "Configuración";
            configuracionButton.ToolTip = "Configuración";
            if (!Autorizacion.TienePermisoActual(PermisoOperacion.ConfigurarSistema)) return;

            OperadorAutenticado operador = SesionOperador.Actual;
            long sesion = SesionOperador.Generacion;
            Task.Run(() => new LimpiezaSocios().ContarPropuestos(sesion)).ContinueWith(t =>
            {
                // Leer la excepción la marca como observada.
                int total = t.Exception == null ? t.Result : 0;
                if (total == 0 || Dispatcher.HasShutdownStarted) return;
                Dispatcher.BeginInvoke((Action)(() =>
                {
                    // Una consulta anterior puede terminar después: solo cuenta la última pedida.
                    if (consulta != _consultaAvisoLimpieza || SesionOperador.Actual == null || SesionOperador.Actual.Id != operador.Id) return;
                    txtConfiguracion.Text = "Configuración (" + total + ")";
                    configuracionButton.ToolTip = "Configuración · socios vencidos por revisar: " + total;
                }));
            });
        }

        private int _consultaAvisoMigraciones;

        // Avisa si a la base le faltan migraciones. Se consulta en segundo plano al iniciar sesión, sin retrasarla; si la
        // comprobación falla no se muestra nada: un fallo de conexión ya lo cuentan las propias vistas.
        private void ActualizarAvisoMigraciones()
        {
            int consulta = ++_consultaAvisoMigraciones;
            avisoMigraciones.Visibility = Visibility.Collapsed;

            Task.Run(() => new ComprobacionMigraciones().Comprobar()).ContinueWith(t =>
            {
                if (t.Exception != null)
                {
                    // Leer la excepción la marca como observada.
                    System.Diagnostics.Trace.TraceWarning("No se pudieron comprobar las migraciones de la base: " + t.Exception.GetBaseException().Message);
                    return;
                }

                if (Dispatcher.HasShutdownStarted) return;
                Dispatcher.BeginInvoke((Action)(() =>
                {
                    if (consulta == _consultaAvisoMigraciones) MostrarAvisoMigraciones(t.Result);
                }));
            });
        }

        private void MostrarAvisoMigraciones(ResultadoMigraciones resultado)
        {
            txtMigracionesTitulo.Text = resultado.Titulo;
            txtMigracionesDetalle.Text = resultado.Detalle;
            avisoMigraciones.Visibility = resultado.HayAviso ? Visibility.Visible : Visibility.Collapsed;
        }

        private void ocultarMigracionesButton_Click(object sender, RoutedEventArgs e)
        {
            avisoMigraciones.Visibility = Visibility.Collapsed;
        }

        private void cambiarClaveButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                CambiarClaveWindow ventana = new CambiarClaveWindow(esObligatorio: false) { Owner = this };
                ventana.ShowDialog();
            }
            catch (AutorizacionException ex)
            {
                if (SesionOperador.EstaAutenticado) { MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning); }
            }
        }

        private void bloquearButton_Click(object sender, RoutedEventArgs e)
        {
            BloquearPorInactividadOCambio(
                porInactividad: false,
                mensajeBloqueo: "Sesión bloqueada manualmente por el operador.");
        }

        private void cerrarSesionButton_Click(object sender, RoutedEventArgs e)
        {
            BloquearPorInactividadOCambio(
                porInactividad: false,
                mensajeBloqueo: "Sesión cerrada. Inicia sesión con una cuenta de operador.");
        }

        private static void EjecutarConPermiso(PermisoOperacion permiso, string contexto, Action accion)
        {
            try
            {
                Autorizacion.Exigir(permiso, contexto);
                accion();
            }
            catch (AutorizacionException ex)
            {
                if (SesionOperador.EstaAutenticado) { MessageBox.Show(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning); }
            }
            catch (System.Data.SqlClient.SqlException ex)
            {
                // La revalidación del operador consulta SQL: si SQL cae, mensaje controlado en lugar de excepción no manejada.
                MostrarDatosNoDisponibles(contexto, ex);
            }
            catch (InvalidOperationException ex)
            {
                MostrarDatosNoDisponibles(contexto, ex);
            }
        }
    }
}
