using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using BiometricApp;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>Lista de socios propuestos para borrar. Solo borra a los marcados, tras confirmar y con un respaldo previo.</summary>
    public partial class LimpiezaWindow : Window
    {
        private sealed class Fila : INotifyPropertyChanged
        {
            private bool _elegido;
            public event PropertyChangedEventHandler PropertyChanged;
            public long Id { get; set; }
            public string Nombre { get; set; }
            public string Plan { get; set; }
            public DateTime VencioEl { get; set; }
            public string Hace { get; set; }
            public string UltimoPago { get; set; }
            public ImpedimentoLimpieza Impedimento { get; set; }
            public bool SePuede { get { return Impedimento == ImpedimentoLimpieza.Ninguno; } }

            public bool Elegido
            {
                get { return _elegido; }
                set
                {
                    if (_elegido == value) return;
                    _elegido = value;
                    PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Elegido)));
                }
            }
        }

        private readonly LimpiezaSocios _limpieza = new LimpiezaSocios();
        private List<Fila> _filas = new List<Fila>();
        private int _meses;
        private bool _borrando;

        /// <summary>Confirmación previa (seam de pruebas).</summary>
        internal Func<int, bool> Confirmar { get; set; }

        public LimpiezaWindow()
        {
            InitializeComponent();
            Confirmar = total => MessageBox.Show(
                this,
                "Se va a borrar a " + Personas(total) + ". Esta acción no se puede deshacer desde el programa.\n\nAntes se guardará un respaldo completo. ¿Continuar?",
                "Confirmar limpieza", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) == MessageBoxResult.Yes;
            Cargar();
        }

        private static string Personas(int total) => total == 1 ? "1 socio" : total + " socios";

        private static string Personas(int total, string siEsUno, string siSonVarios) => Personas(total) + " " + (total == 1 ? siEsUno : siSonVarios);

        private void Cargar()
        {
            _filas = _limpieza.ObtenerPropuestos(out _meses).Select(s => new Fila
            {
                Id = s.Id,
                Nombre = s.Nombre,
                Plan = s.Plan,
                VencioEl = s.VencioEl,
                Hace = s.MesesVencido + " meses",
                UltimoPago = s.Impedimento == ImpedimentoLimpieza.SinNombreGuardado ? "Sin nombre guardado"
                    : s.Impedimento == ImpedimentoLimpieza.CobroPendiente ? "Cobro sin resolver"
                    : s.UltimoPago.HasValue ? s.UltimoPago.Value.ToString("dd/MM/yyyy") : "Sin pagos",
                Impedimento = s.Impedimento,
                Elegido = s.Impedimento == ImpedimentoLimpieza.Ninguno
            }).ToList();
            foreach (Fila fila in _filas) fila.PropertyChanged += (s, e) => ActualizarBoton();

            dgSocios.ItemsSource = _filas;
            txtVacio.Visibility = _filas.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            int sinNombre = _filas.Count(f => f.Impedimento == ImpedimentoLimpieza.SinNombreGuardado);
            int conCobro = _filas.Count(f => f.Impedimento == ImpedimentoLimpieza.CobroPendiente);
            List<string> avisos = new List<string>();
            if (sinNombre > 0)
            {
                avisos.Add(Personas(sinNombre, "no se puede", "no se pueden") + " borrar aquí: sus pagos o excepciones de acceso antiguos no guardaron el nombre y quedarían sin titular.");
            }

            if (conCobro > 0)
            {
                avisos.Add(Personas(conCobro, "tiene un cobro sin resolver y se conserva", "tienen un cobro sin resolver y se conservan") +
                    ". Verifica o anula el cobro en su ventana; si nadie lo resuelve, deja de contar a los " +
                    LimpiezaSocios.DiasCobroPendiente + " días.");
            }

            Estado(string.Join("\n", avisos), "Warn");
            ActualizarBoton();
        }

        private void ActualizarBoton()
        {
            int elegidos = _filas.Count(f => f.Elegido);
            btnBorrar.Content = elegidos == 0 ? "Borrar" : "Borrar a " + Personas(elegidos);
            btnBorrar.IsEnabled = !_borrando && elegidos > 0;
            btnTodos.IsEnabled = btnNinguno.IsEnabled = dgSocios.IsEnabled = !_borrando && _filas.Count > 0;
            btnCerrar.IsEnabled = !_borrando;
        }

        private void Estado(string texto, string color)
        {
            txtEstado.Text = texto;
            txtEstado.Visibility = texto.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            txtEstado.SetResourceReference(TextBlock.ForegroundProperty, color);
        }

        private void btnTodos_Click(object sender, RoutedEventArgs e)
        {
            foreach (Fila fila in _filas) fila.Elegido = fila.SePuede;
        }

        private void btnNinguno_Click(object sender, RoutedEventArgs e)
        {
            foreach (Fila fila in _filas) fila.Elegido = false;
        }

        private async void btnBorrar_Click(object sender, RoutedEventArgs e)
        {
            await BorrarAsync();
        }

        private async Task BorrarAsync()
        {
            // La de quien confirma: si entra otro operador antes de que empiece el borrado, no se hace a su nombre (#120).
            long sesion = SesionOperador.Generacion;
            long[] ids = _filas.Where(f => f.Elegido).Select(f => f.Id).ToArray();
            if (_borrando || ids.Length == 0 || !Confirmar(ids.Length)) return;

            int meses = _meses;
            _borrando = true;
            ActualizarBoton();
            Estado("Guardando el respaldo y borrando… No cierres el programa.", "Ink2");
            try
            {
                ResultadoLimpieza r = await Task.Run(() => _limpieza.Ejecutar(ids, meses, sesion));
                BiometricCache.Invalidar();
                _borrando = false;
                Cargar();
                Estado(Resumen(r), "Ok");
            }
            catch (Exception ex)
            {
                _borrando = false;
                Estado("No se pudo completar la limpieza: " + ex.Message + " Vuelve a abrir la lista para ver su estado actual.", "Bad");
            }
            finally
            {
                ActualizarBoton();
            }
        }

        private static string Resumen(ResultadoLimpieza r)
        {
            int noCumplen = r.Omitidos - r.Cambiados - r.ConCobroPendiente;
            return (r.Borrados == 0 ? "No se borró a nadie." : "Se borró a " + Personas(r.Borrados) + ".") +
                (noCumplen > 0 ? " " + Personas(noCumplen, "ya no cumplía la regla y se conservó.", "ya no cumplían la regla y se conservaron.") : string.Empty) +
                (r.Cambiados > 0 ? " " + Personas(r.Cambiados, "cambió mientras se hacía el respaldo y se conservó.", "cambiaron mientras se hacía el respaldo y se conservaron.") : string.Empty) +
                (r.ConCobroPendiente > 0 ? " " + Personas(r.ConCobroPendiente, "tiene un cobro sin resolver y se conservó.", "tienen un cobro sin resolver y se conservaron.") : string.Empty) +
                "\nRespaldo: " + r.ArchivoRespaldo;
        }

        private void Window_Closing(object sender, CancelEventArgs e)
        {
            // Con la sesión cerrada el bloqueo cierra todas las ventanas: no se le impide.
            if (_borrando && SesionOperador.EstaAutenticado) e.Cancel = true;
        }
    }
}
