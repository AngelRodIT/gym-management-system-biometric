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
            public bool SePuede { get; set; }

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

        private void Cargar()
        {
            _filas = _limpieza.ObtenerPropuestos().Select(s => new Fila
            {
                Id = s.Id,
                Nombre = s.Nombre,
                Plan = s.Plan,
                VencioEl = s.VencioEl,
                Hace = s.MesesVencido + " meses",
                UltimoPago = s.PagosSinNombre ? "Sin nombre guardado" : s.UltimoPago.HasValue ? s.UltimoPago.Value.ToString("dd/MM/yyyy") : "Sin pagos",
                SePuede = !s.PagosSinNombre,
                Elegido = !s.PagosSinNombre
            }).ToList();
            foreach (Fila fila in _filas) fila.PropertyChanged += (s, e) => ActualizarBoton();

            dgSocios.ItemsSource = _filas;
            txtVacio.Visibility = _filas.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            int bloqueados = _filas.Count(f => !f.SePuede);
            Estado(bloqueados == 0
                ? string.Empty
                : Personas(bloqueados) + " no se puede borrar aquí: sus pagos antiguos no guardaron el nombre y quedarían sin titular.", "Warn");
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
            long[] ids = _filas.Where(f => f.Elegido).Select(f => f.Id).ToArray();
            if (_borrando || ids.Length == 0 || !Confirmar(ids.Length)) return;

            _borrando = true;
            ActualizarBoton();
            Estado("Guardando el respaldo y borrando… No cierres el programa.", "Ink2");
            try
            {
                ResultadoLimpieza r = await Task.Run(() => _limpieza.Ejecutar(ids));
                BiometricCache.Invalidar();
                _borrando = false;
                Cargar();
                Estado("Se borró a " + Personas(r.Borrados) + "." +
                    (r.Omitidos > 0 ? " " + Personas(r.Omitidos) + " ya no cumplía la regla y se conservó." : string.Empty) +
                    "\nRespaldo: " + r.ArchivoRespaldo, "Ok");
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

        private void Window_Closing(object sender, CancelEventArgs e)
        {
            // Con la sesión cerrada el bloqueo cierra todas las ventanas: no se le impide.
            if (_borrando && SesionOperador.EstaAutenticado) e.Cancel = true;
        }
    }
}
