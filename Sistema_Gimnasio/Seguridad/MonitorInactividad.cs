using System;
using System.Windows.Input;
using System.Windows.Threading;
using Gym_System.Core;

namespace Sistema_Gimnasio.Seguridad
{
    /// <summary>
    /// Supervisa la actividad del operador en WPF y dispara el bloqueo automático tras 10 minutos sin interacción.
    /// Si la sesión ya venció antes de recibir un nuevo evento de entrada, NO la renueva y dispara el bloqueo de inmediato.
    /// </summary>
    public sealed class MonitorInactividad : IDisposable
    {
        private readonly DispatcherTimer _timer;
        private readonly TimeSpan _tiempoLimite;
        private bool _activo;
        private bool _bloqueoEnCurso;
        private bool _dispuesto;

        public event EventHandler InactividadDetectada;

        public TimeSpan TiempoLimite
        {
            get { return _tiempoLimite; }
        }

        public MonitorInactividad(TimeSpan? tiempoLimite = null, TimeSpan? intervaloRevision = null)
        {
            _tiempoLimite = tiempoLimite ?? SesionOperador.TiempoInactividadPorDefecto;
            if (_tiempoLimite <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(tiempoLimite), "El tiempo límite debe ser mayor a cero.");
            }

            TimeSpan intervalo = intervaloRevision ?? TimeSpan.FromSeconds(15);
            _timer = new DispatcherTimer
            {
                Interval = intervalo
            };
            _timer.Tick += Timer_Tick;
        }

        public void Iniciar()
        {
            if (_dispuesto || _activo)
            {
                return;
            }

            _activo = true;
            _bloqueoEnCurso = false;
            SesionOperador.RegistrarActividad(limite: _tiempoLimite);
            InputManager.Current.PreProcessInput += InputManager_PreProcessInput;
            _timer.Start();
        }

        public void Detener()
        {
            if (!_activo)
            {
                return;
            }

            _activo = false;
            _timer.Stop();
            InputManager.Current.PreProcessInput -= InputManager_PreProcessInput;
        }

        public void ReanudarTrasDesbloqueo()
        {
            _bloqueoEnCurso = false;
            SesionOperador.RegistrarActividad(limite: _tiempoLimite);
            if (!_activo && !_dispuesto)
            {
                Iniciar();
            }
        }

        private void InputManager_PreProcessInput(object sender, PreProcessInputEventArgs e)
        {
            if (!_activo || _bloqueoEnCurso || !SesionOperador.EstaAutenticado || e == null || e.StagingItem == null)
            {
                return;
            }

            InputEventArgs input = e.StagingItem.Input;
            if (input is KeyboardEventArgs || input is MouseButtonEventArgs || input is MouseWheelEventArgs || input is MouseEventArgs)
            {
                // Nunca renovar una sesión ya vencida: si expiró, disparar bloqueo inmediato.
                if (!SesionOperador.RegistrarActividad(limite: _tiempoLimite))
                {
                    DispararBloqueo();
                }
            }
        }

        private void Timer_Tick(object sender, EventArgs e)
        {
            if (!_activo || _bloqueoEnCurso || !SesionOperador.EstaAutenticado)
            {
                return;
            }

            if (SesionOperador.EstaInactiva(_tiempoLimite))
            {
                DispararBloqueo();
            }
        }

        private void DispararBloqueo()
        {
            if (_bloqueoEnCurso)
            {
                return;
            }

            _bloqueoEnCurso = true;
            EventHandler handler = InactividadDetectada;
            if (handler != null)
            {
                handler(this, EventArgs.Empty);
            }
        }

        public void Dispose()
        {
            if (_dispuesto)
            {
                return;
            }

            _dispuesto = true;
            Detener();
            _timer.Tick -= Timer_Tick;
        }
    }
}
