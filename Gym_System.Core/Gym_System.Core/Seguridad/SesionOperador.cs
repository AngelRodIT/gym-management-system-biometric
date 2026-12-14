using System;

namespace Gym_System.Core
{
    /// <summary>
    /// Mantiene el contexto de sesión del operador autenticado y el reloj de inactividad (10 minutos por defecto).
    /// </summary>
    public static class SesionOperador
    {
        public static readonly TimeSpan TiempoInactividadPorDefecto = TimeSpan.FromMinutes(10);

        private static readonly object _sync = new object();
        private static OperadorAutenticado _actual;
        private static DateTime _ultimaActividadUtc = DateTime.MinValue;

        public static event EventHandler<OperadorAutenticado> SesionCambiada;

        public static OperadorAutenticado Actual
        {
            get
            {
                lock (_sync)
                {
                    return _actual;
                }
            }
        }

        public static bool EstaAutenticado
        {
            get
            {
                lock (_sync)
                {
                    return _actual != null;
                }
            }
        }

        public static DateTime UltimaActividadUtc
        {
            get
            {
                lock (_sync)
                {
                    return _ultimaActividadUtc;
                }
            }
        }

        public static void Iniciar(OperadorAutenticado operador, DateTime? ahoraUtc = null)
        {
            if (operador == null)
            {
                throw new ArgumentNullException(nameof(operador));
            }

            DateTime marca = ahoraUtc ?? DateTime.UtcNow;
            lock (_sync)
            {
                _actual = operador;
                _ultimaActividadUtc = marca;
            }

            NotificarCambio(operador);
        }

        public static void Cerrar()
        {
            lock (_sync)
            {
                _actual = null;
                _ultimaActividadUtc = DateTime.MinValue;
            }

            NotificarCambio(null);
        }

        public static void RegistrarActividad(DateTime? ahoraUtc = null)
        {
            DateTime marca = ahoraUtc ?? DateTime.UtcNow;
            lock (_sync)
            {
                if (_actual != null)
                {
                    _ultimaActividadUtc = marca;
                }
            }
        }

        public static bool EstaInactiva(TimeSpan? limite = null, DateTime? ahoraUtc = null)
        {
            TimeSpan umbral = limite ?? TiempoInactividadPorDefecto;
            if (umbral <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(limite), "El tiempo de inactividad debe ser mayor a cero.");
            }

            DateTime referencia = ahoraUtc ?? DateTime.UtcNow;
            lock (_sync)
            {
                if (_actual == null)
                {
                    return false;
                }

                return (referencia - _ultimaActividadUtc) >= umbral;
            }
        }

        /// <summary>
        /// Establece temporalmente una sesión (útil en pruebas automatizadas) y restaura el estado previo al disponer.
        /// </summary>
        public static IDisposable UsarContextoTemporal(OperadorAutenticado operador, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado previo;
            DateTime actividadPrevia;
            DateTime marca = ahoraUtc ?? DateTime.UtcNow;

            lock (_sync)
            {
                previo = _actual;
                actividadPrevia = _ultimaActividadUtc;
                _actual = operador;
                _ultimaActividadUtc = operador != null ? marca : DateTime.MinValue;
            }

            return new AlcanceSesionTemporal(previo, actividadPrevia);
        }

        private static void NotificarCambio(OperadorAutenticado operador)
        {
            EventHandler<OperadorAutenticado> manejador = SesionCambiada;
            if (manejador == null)
            {
                return;
            }

            foreach (Delegate suscriptor in manejador.GetInvocationList())
            {
                try
                {
                    ((EventHandler<OperadorAutenticado>)suscriptor)(null, operador);
                }
                catch
                {
                    // Aislar fallos de UI para no corromper el estado de sesión.
                }
            }
        }

        private sealed class AlcanceSesionTemporal : IDisposable
        {
            private readonly OperadorAutenticado _previo;
            private readonly DateTime _actividadPrevia;
            private bool _dispuesto;

            public AlcanceSesionTemporal(OperadorAutenticado previo, DateTime actividadPrevia)
            {
                _previo = previo;
                _actividadPrevia = actividadPrevia;
            }

            public void Dispose()
            {
                if (_dispuesto)
                {
                    return;
                }

                _dispuesto = true;
                lock (_sync)
                {
                    _actual = _previo;
                    _ultimaActividadUtc = _actividadPrevia;
                }
            }
        }
    }
}
