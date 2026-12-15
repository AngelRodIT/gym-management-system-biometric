using System;

namespace Gym_System.Core
{
    /// <summary>
    /// Excepción explícita cuando la base de datos aún no tiene aplicada la migración 002
    /// de operadores y auditoría.
    /// </summary>
    public sealed class EsquemaNoMigradoException : InvalidOperationException
    {
        public EsquemaNoMigradoException(string mensaje, Exception innerException = null)
            : base(mensaje, innerException)
        {
        }
    }

    /// <summary>
    /// Vista pública y segura de una cuenta de operador (sin hash ni sal de contraseña).
    /// </summary>
    public sealed class OperadorResumen
    {
        public long Id { get; }
        public string Usuario { get; }
        public string NombreCompleto { get; }
        public string Rol { get; }
        public bool Activo { get; }
        public bool RequiereCambioClave { get; }
        public DateTime FechaCreacionUtc { get; }
        public DateTime? FechaActualizacionUtc { get; }
        public DateTime? UltimoAccesoUtc { get; }

        public string RolEtiqueta
        {
            get { return RolOperador.ObtenerEtiqueta(Rol); }
        }

        public string EstadoEtiqueta
        {
            get { return Activo ? "Activo" : "Inactivo"; }
        }

        public OperadorResumen(
            long id,
            string usuario,
            string nombreCompleto,
            string rol,
            bool activo,
            bool requiereCambioClave,
            DateTime fechaCreacionUtc,
            DateTime? fechaActualizacionUtc = null,
            DateTime? ultimoAccesoUtc = null)
        {
            Id = id;
            Usuario = usuario ?? string.Empty;
            NombreCompleto = nombreCompleto ?? string.Empty;
            Rol = RolOperador.Normalizar(rol);
            Activo = activo;
            RequiereCambioClave = requiereCambioClave;
            FechaCreacionUtc = fechaCreacionUtc;
            FechaActualizacionUtc = fechaActualizacionUtc;
            UltimoAccesoUtc = ultimoAccesoUtc;
        }
    }

    /// <summary>
    /// Identidad inmutable del operador autenticado en la sesión activa.
    /// Su constructor es internal para impedir que código externo a Gym_System.Core fabrique roles o identidades.
    /// </summary>
    public sealed class OperadorAutenticado
    {
        public long Id { get; }
        public string Usuario { get; }
        public string NombreCompleto { get; }
        public string Rol { get; }
        public DateTime InicioSesionUtc { get; }
        public bool RequiereCambioClave { get; }

        public string RolEtiqueta
        {
            get { return RolOperador.ObtenerEtiqueta(Rol); }
        }

        internal OperadorAutenticado(
            long id,
            string usuario,
            string nombreCompleto,
            string rol,
            DateTime inicioSesionUtc,
            bool requiereCambioClave = false)
        {
            if (string.IsNullOrWhiteSpace(usuario))
            {
                throw new ArgumentException("El usuario autenticado es obligatorio.", nameof(usuario));
            }

            string rolNormalizado = RolOperador.Normalizar(rol);
            if (!RolOperador.EsRolCuentaValido(rolNormalizado))
            {
                throw new ArgumentException("Rol de operador no válido.", nameof(rol));
            }

            Id = id;
            Usuario = usuario.Trim().ToLowerInvariant();
            NombreCompleto = string.IsNullOrWhiteSpace(nombreCompleto) ? Usuario : nombreCompleto.Trim();
            Rol = rolNormalizado;
            InicioSesionUtc = inicioSesionUtc;
            RequiereCambioClave = requiereCambioClave;
        }
    }

    /// <summary>
    /// Registro de persistencia de credenciales usado exclusivamente durante la verificación de acceso.
    /// </summary>
    public sealed class OperadorCredencialRegistro
    {
        public OperadorResumen Cuenta { get; }
        public string ClaveHash { get; }
        public string ClaveSal { get; }
        public int ClaveIteraciones { get; }
        public string ClaveAlgoritmo { get; }

        public OperadorCredencialRegistro(
            OperadorResumen cuenta,
            string claveHash,
            string claveSal,
            int claveIteraciones,
            string claveAlgoritmo)
        {
            if (cuenta == null)
            {
                throw new ArgumentNullException(nameof(cuenta));
            }

            Cuenta = cuenta;
            ClaveHash = claveHash ?? string.Empty;
            ClaveSal = claveSal ?? string.Empty;
            ClaveIteraciones = claveIteraciones;
            ClaveAlgoritmo = claveAlgoritmo ?? string.Empty;
        }
    }

    /// <summary>
    /// Resultado de un intento de autenticación sin exponer detalles sensibles.
    /// </summary>
    public sealed class ResultadoAutenticacion
    {
        public bool Exito { get; }
        public OperadorAutenticado Operador { get; }
        public string MensajeError { get; }
        public bool BloqueadoPorIntentos { get; }

        private ResultadoAutenticacion(
            bool exito,
            OperadorAutenticado operador,
            string mensajeError,
            bool bloqueadoPorIntentos)
        {
            Exito = exito;
            Operador = operador;
            MensajeError = mensajeError;
            BloqueadoPorIntentos = bloqueadoPorIntentos;
        }

        public static ResultadoAutenticacion Correcto(OperadorAutenticado operador)
        {
            return new ResultadoAutenticacion(true, operador, null, false);
        }

        public static ResultadoAutenticacion Fallido(string mensajeError, bool bloqueadoPorIntentos = false)
        {
            return new ResultadoAutenticacion(false, null, mensajeError, bloqueadoPorIntentos);
        }
    }
}
