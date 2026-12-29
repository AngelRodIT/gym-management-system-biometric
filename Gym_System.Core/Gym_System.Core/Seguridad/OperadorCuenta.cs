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

        /// <summary>
        /// Token de la sesión emitida por el servidor (dbo.usp_SesionOperador_Abrir, migración 006). Los procedimientos
        /// que atribuyen una operación al operador (p. ej. la carga de contingencia) obtienen la identidad de este token,
        /// no de un Id declarado. Null si la base no tiene la 006 o si no se pudo abrir la sesión en el servidor.
        /// </summary>
        internal byte[] TokenSesionServidor
        {
            get { return _tokenSesionServidor == null ? null : (byte[])_tokenSesionServidor.Clone(); }
        }

        internal bool TieneSesionServidor
        {
            get { return _tokenSesionServidor != null; }
        }

        private readonly byte[] _tokenSesionServidor;

        /// <summary>
        /// <see cref="SesionOperador.Generacion"/> de la sesión que autorizó la operación, en el operador que devuelve
        /// <see cref="Autorizacion"/>. Con ella, <see cref="SesionOperador.ObtenerGeneracionSiCoincide"/> no toma por suya otra sesión
        /// de la misma cuenta (#132). Null en el resto.
        /// </summary>
        internal long? GeneracionAutorizada { get; private set; }

        internal OperadorAutenticado(
            long id,
            string usuario,
            string nombreCompleto,
            string rol,
            DateTime inicioSesionUtc,
            bool requiereCambioClave = false,
            byte[] tokenSesionServidor = null)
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
            _tokenSesionServidor = tokenSesionServidor == null ? null : (byte[])tokenSesionServidor.Clone();
        }

        /// <summary>La misma identidad y el mismo token, ligados a la sesión que autorizó una operación.</summary>
        internal OperadorAutenticado AutorizadoEn(long generacion)
        {
            OperadorAutenticado autorizado = (OperadorAutenticado)MemberwiseClone();
            autorizado.GeneracionAutorizada = generacion;
            return autorizado;
        }

        /// <summary>Misma identidad con el token de la sesión del servidor.</summary>
        internal OperadorAutenticado ConSesionServidor(byte[] tokenSesionServidor)
        {
            return new OperadorAutenticado(Id, Usuario, NombreCompleto, Rol, InicioSesionUtc, RequiereCambioClave, tokenSesionServidor);
        }
    }

    /// <summary>
    /// Parámetros no secretos (sal, iteraciones, algoritmo) obtenidos por dbo.usp_Operador_ObtenerParametrosClave
    /// para derivar PBKDF2 en cliente sin exponer jamás claveHash.
    /// </summary>
    internal sealed class OperadorParametrosClave
    {
        public bool Encontrado { get; }
        public string ClaveSal { get; }
        public int ClaveIteraciones { get; }
        public string ClaveAlgoritmo { get; }

        public OperadorParametrosClave(bool encontrado, string claveSal, int claveIteraciones, string claveAlgoritmo)
        {
            Encontrado = encontrado;
            ClaveSal = claveSal ?? string.Empty;
            ClaveIteraciones = claveIteraciones;
            ClaveAlgoritmo = claveAlgoritmo ?? string.Empty;
        }
    }

    /// <summary>
    /// Resultado de abrir sesión directamente en SQL Server mediante dbo.usp_SesionOperador_Abrir.
    /// </summary>
    internal sealed class ResultadoAperturaSesionServidor
    {
        public byte[] TokenSesion { get; }
        public long OperadorId { get; }
        public string Rol { get; }
        public string NombreCompleto { get; }
        public bool RequiereCambioClave { get; }

        public ResultadoAperturaSesionServidor(
            byte[] tokenSesion,
            long operadorId,
            string rol,
            string nombreCompleto,
            bool requiereCambioClave)
        {
            TokenSesion = tokenSesion == null ? null : (byte[])tokenSesion.Clone();
            OperadorId = operadorId;
            Rol = RolOperador.Normalizar(rol);
            NombreCompleto = nombreCompleto ?? string.Empty;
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
