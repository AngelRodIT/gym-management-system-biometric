using System;

namespace Gym_System.Core
{
    /// <summary>
    /// Mantiene el contexto de sesión del operador autenticado y el reloj de inactividad (10 minutos por defecto).
    /// Iniciar sesión es internal para que únicamente ServicioOperadores tras verificar credenciales establezca sesión.
    /// </summary>
    public static class SesionOperador
    {
        public static readonly TimeSpan TiempoInactividadPorDefecto = TimeSpan.FromMinutes(10);

        private static readonly object _sync = new object();
        private static OperadorAutenticado _actual;
        private static DateTime _ultimaActividadUtc = DateTime.MinValue;
        private static Func<DateTime> _proveedorRelojUtc = () => DateTime.UtcNow;

        public static event EventHandler<OperadorAutenticado> SesionCambiada;

        internal static DateTime ObtenerAhoraUtc()
        {
            Func<DateTime> proveedor;
            lock (_sync)
            {
                proveedor = _proveedorRelojUtc;
            }

            return proveedor != null ? proveedor() : DateTime.UtcNow;
        }

        internal static void ConfigurarRelojUtc(Func<DateTime> proveedorRelojUtc)
        {
            lock (_sync)
            {
                _proveedorRelojUtc = proveedorRelojUtc ?? (() => DateTime.UtcNow);
            }
        }

        internal static void RestablecerRelojPorDefecto()
        {
            lock (_sync)
            {
                _proveedorRelojUtc = () => DateTime.UtcNow;
            }
        }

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

        internal static void Iniciar(OperadorAutenticado operador, DateTime? ahoraUtc = null)
        {
            if (operador == null)
            {
                throw new ArgumentNullException(nameof(operador));
            }

            DateTime marca = ahoraUtc ?? ObtenerAhoraUtc();
            lock (_sync)
            {
                _actual = operador;
                _ultimaActividadUtc = marca;
            }

            NotificarCambio(operador);
        }

        internal static OperadorAutenticado ActualizarRolEnSesion(string nuevoRol)
        {
            OperadorAutenticado actualizado = null;
            lock (_sync)
            {
                if (_actual == null)
                {
                    return null;
                }

                actualizado = new OperadorAutenticado(
                    _actual.Id,
                    _actual.Usuario,
                    _actual.NombreCompleto,
                    nuevoRol,
                    _actual.InicioSesionUtc,
                    _actual.RequiereCambioClave,
                    _actual.TokenSesionServidor);
                _actual = actualizado;
            }

            NotificarCambio(actualizado);
            return actualizado;
        }

        /// <summary>
        /// Cierra en el servidor la sesión asociada al token (best effort, fuera del hilo que llama). Lo configura
        /// <see cref="ServicioOperadores"/> al abrir una sesión de servidor; si no hay, Cerrar solo limpia la memoria.
        /// </summary>
        internal static Action<byte[]> CerradorSesionServidor { get; set; }

        public static void Cerrar()
        {
            byte[] tokenServidor = null;
            lock (_sync)
            {
                tokenServidor = _actual != null ? _actual.TokenSesionServidor : null;
                _actual = null;
                _ultimaActividadUtc = DateTime.MinValue;
            }

            Action<byte[]> cerrador = CerradorSesionServidor;
            if (tokenServidor != null && cerrador != null)
            {
                System.Threading.Tasks.Task.Run(() =>
                {
                    try { cerrador(tokenServidor); }
                    catch { /* La sesión del servidor caduca sola (12 h); el cierre local nunca falla por esto. */ }
                });
            }

            NotificarCambio(null);
        }

        /// <summary>
        /// Renueva la marca de última actividad ÚNICAMENTE si la sesión sigue vigente.
        /// Si la sesión ya venció por inactividad, NO renueva el reloj y devuelve false.
        /// </summary>
        public static bool RegistrarActividad(DateTime? ahoraUtc = null, TimeSpan? limite = null)
        {
            TimeSpan umbral = limite ?? TiempoInactividadPorDefecto;
            if (umbral <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(limite), "El tiempo de inactividad debe ser mayor a cero.");
            }

            DateTime marca = ahoraUtc ?? ObtenerAhoraUtc();
            lock (_sync)
            {
                if (_actual == null)
                {
                    return false;
                }

                if ((marca - _ultimaActividadUtc) >= umbral)
                {
                    return false;
                }

                _ultimaActividadUtc = marca;
                return true;
            }
        }

        public static bool EstaInactiva(TimeSpan? limite = null, DateTime? ahoraUtc = null)
        {
            TimeSpan umbral = limite ?? TiempoInactividadPorDefecto;
            if (umbral <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(limite), "El tiempo de inactividad debe ser mayor a cero.");
            }

            DateTime referencia = ahoraUtc ?? ObtenerAhoraUtc();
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
        /// Establece temporalmente una sesión (internal para pruebas del mismo ensamblado) y restaura el estado previo al disponer.
        /// </summary>
        internal static IDisposable UsarContextoTemporal(OperadorAutenticado operador, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado previo;
            DateTime actividadPrevia;
            DateTime marca = ahoraUtc ?? ObtenerAhoraUtc();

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
