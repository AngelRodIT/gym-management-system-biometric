using System;
using System.Collections.Generic;
using System.Text.RegularExpressions;

namespace Gym_System.Core
{
    /// <summary>
    /// Servicio de autenticación y administración de cuentas de operador.
    /// Aplica las restricciones de permisos en Core y registra auditoría sin contraseñas ni datos sensibles.
    /// </summary>
    public sealed class ServicioOperadores
    {
        private static readonly Regex PatronUsuario = new Regex(
            @"^[a-z0-9._-]{3,50}$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private readonly IRepositorioOperadores _repositorio;

        public ServicioOperadores()
            : this(new Operadores_conexion())
        {
        }

        public ServicioOperadores(IRepositorioOperadores repositorio)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            _repositorio = repositorio;
        }

        public static string NormalizarYValidarUsuario(string usuario)
        {
            if (string.IsNullOrWhiteSpace(usuario))
            {
                throw new ArgumentException("Ingresa un nombre de usuario.", nameof(usuario));
            }

            string limpio = usuario.Trim().ToLowerInvariant();
            if (!PatronUsuario.IsMatch(limpio))
            {
                throw new ArgumentException(
                    "El usuario debe tener entre 3 y 50 caracteres (solo letras minúsculas, números, '.', '_' o '-').",
                    nameof(usuario));
            }

            return limpio;
        }

        public static string ValidarNombreCompleto(string nombreCompleto)
        {
            if (string.IsNullOrWhiteSpace(nombreCompleto))
            {
                throw new ArgumentException("Ingresa el nombre completo del operador.", nameof(nombreCompleto));
            }

            string limpio = nombreCompleto.Trim();
            if (limpio.Length < 2 || limpio.Length > 120)
            {
                throw new ArgumentException("El nombre completo debe tener entre 2 y 120 caracteres.", nameof(nombreCompleto));
            }

            return limpio;
        }

        public bool ExistenOperadoresRegistrados()
        {
            return _repositorio.ContarOperadoresTotales() > 0;
        }

        public ResultadoAutenticacion Autenticar(string usuario, string clave, DateTime? ahoraUtc = null)
        {
            DateTime marcaUtc = ahoraUtc ?? DateTime.UtcNow;

            if (string.IsNullOrWhiteSpace(usuario) || string.IsNullOrEmpty(clave))
            {
                return ResultadoAutenticacion.Fallido("Ingresa tu usuario y contraseña.");
            }

            string usuarioNormalizado = usuario.Trim().ToLowerInvariant();
            OperadorCredencialRegistro registro = _repositorio.ObtenerPorUsuario(usuarioNormalizado);

            if (registro == null || !registro.Cuenta.Activo)
            {
                RegistrarAuditoriaLoginFallido(usuarioNormalizado, registro != null ? registro.Cuenta.Id : (long?)null, marcaUtc);
                return ResultadoAutenticacion.Fallido("Usuario o contraseña incorrectos.");
            }

            bool claveValida = ClaveHasher.Verificar(
                clave,
                registro.ClaveHash,
                registro.ClaveSal,
                registro.ClaveIteraciones,
                registro.ClaveAlgoritmo);

            if (!claveValida)
            {
                RegistrarAuditoriaLoginFallido(usuarioNormalizado, registro.Cuenta.Id, marcaUtc);
                return ResultadoAutenticacion.Fallido("Usuario o contraseña incorrectos.");
            }

            _repositorio.RegistrarUltimoAcceso(registro.Cuenta.Id, marcaUtc);

            OperadorAutenticado autenticado = new OperadorAutenticado(
                registro.Cuenta.Id,
                registro.Cuenta.Usuario,
                registro.Cuenta.NombreCompleto,
                registro.Cuenta.Rol,
                marcaUtc,
                registro.Cuenta.RequiereCambioClave);

            SesionOperador.Iniciar(autenticado, marcaUtc);

            Auditoria.Registrar(
                CategoriaAuditoria.Sesion,
                OperacionAuditoria.SesionLogin,
                entidad: "Operador",
                entidadId: autenticado.Id,
                motivo: null,
                detalle: "Inicio de sesión correcto.",
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: autenticado);

            return ResultadoAutenticacion.Correcto(autenticado);
        }

        public void CerrarSesion(bool porInactividad = false, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            DateTime marcaUtc = ahoraUtc ?? DateTime.UtcNow;

            if (actual != null)
            {
                try
                {
                    Auditoria.Registrar(
                        CategoriaAuditoria.Sesion,
                        porInactividad ? OperacionAuditoria.SesionBloqueoInactividad : OperacionAuditoria.SesionLogout,
                        entidad: "Operador",
                        entidadId: actual.Id,
                        motivo: porInactividad ? "Bloqueo automático tras 10 minutos de inactividad" : null,
                        detalle: porInactividad ? "Sesión bloqueada por inactividad." : "Cierre de sesión voluntario.",
                        resultado: ResultadoAuditoria.Exitoso,
                        fechaUtc: marcaUtc,
                        operadorExplicito: actual);
                }
                catch
                {
                    // El cierre o bloqueo de sesión siempre debe completarse aun si falla el registro secundario.
                }
            }

            SesionOperador.Cerrar();
        }

        public List<OperadorResumen> ListarOperadores()
        {
            Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Listar cuentas de operador");
            return _repositorio.ListarTodos();
        }

        public OperadorResumen CrearOperador(
            string usuario,
            string nombreCompleto,
            string rol,
            string claveInicial,
            bool requiereCambioClave = true,
            DateTime? ahoraUtc = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(
                PermisoOperacion.GestionarOperadores,
                "Crear cuenta de operador");

            string usuarioNorm = NormalizarYValidarUsuario(usuario);
            string nombreLimpio = ValidarNombreCompleto(nombreCompleto);
            string rolNorm = RolOperador.Normalizar(rol);

            if (!RolOperador.EsRolCuentaValido(rolNorm))
            {
                throw new ArgumentException("El rol debe ser 'admin' o 'recepcion'.", nameof(rol));
            }

            if (_repositorio.ObtenerPorUsuario(usuarioNorm) != null)
            {
                throw new InvalidOperationException("Ya existe un operador con el usuario '" + usuarioNorm + "'.");
            }

            ClaveHashResultado hash = ClaveHasher.GenerarHash(claveInicial);
            DateTime marcaUtc = ahoraUtc ?? DateTime.UtcNow;

            long nuevoId = _repositorio.Crear(
                usuarioNorm,
                nombreLimpio,
                rolNorm,
                hash,
                requiereCambioClave,
                admin.Id,
                marcaUtc);

            Auditoria.Registrar(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorCrear,
                entidad: "Operador",
                entidadId: nuevoId,
                motivo: null,
                detalle: "Usuario=" + usuarioNorm + "; Rol=" + rolNorm + "; RequiereCambioClave=" + requiereCambioClave,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: admin);

            return new OperadorResumen(
                nuevoId,
                usuarioNorm,
                nombreLimpio,
                rolNorm,
                activo: true,
                requiereCambioClave: requiereCambioClave,
                fechaCreacionUtc: marcaUtc);
        }

        public OperadorResumen EditarOperador(
            long operadorId,
            string nombreCompleto,
            string rol,
            bool activo,
            DateTime? ahoraUtc = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(
                PermisoOperacion.GestionarOperadores,
                "Editar cuenta de operador");

            if (operadorId <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(operadorId), "El identificador de operador no es válido.");
            }

            OperadorResumen existente = _repositorio.ObtenerPorId(operadorId);
            if (existente == null)
            {
                throw new InvalidOperationException("No se encontró el operador especificado.");
            }

            string nombreLimpio = ValidarNombreCompleto(nombreCompleto);
            string rolNorm = RolOperador.Normalizar(rol);

            if (!RolOperador.EsRolCuentaValido(rolNorm))
            {
                throw new ArgumentException("El rol debe ser 'admin' o 'recepcion'.", nameof(rol));
            }

            bool eraAdminActivo = existente.Activo && string.Equals(existente.Rol, RolOperador.Admin, StringComparison.Ordinal);
            bool seguiraAdminActivo = activo && string.Equals(rolNorm, RolOperador.Admin, StringComparison.Ordinal);

            if (eraAdminActivo && !seguiraAdminActivo)
            {
                int adminsActivos = _repositorio.ContarAdministradoresActivos();
                if (adminsActivos <= 1)
                {
                    throw new InvalidOperationException(
                        "No se puede desactivar ni cambiar de rol al último administrador activo del sistema.");
                }
            }

            DateTime marcaUtc = ahoraUtc ?? DateTime.UtcNow;
            bool actualizado = _repositorio.ActualizarPerfil(operadorId, nombreLimpio, rolNorm, activo, marcaUtc);
            if (!actualizado)
            {
                throw new InvalidOperationException("No se pudo actualizar la cuenta del operador.");
            }

            Auditoria.Registrar(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorEditar,
                entidad: "Operador",
                entidadId: operadorId,
                motivo: null,
                detalle: "Usuario=" + existente.Usuario + "; Rol=" + existente.Rol + "->" + rolNorm + "; Activo=" + activo,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: admin);

            return new OperadorResumen(
                operadorId,
                existente.Usuario,
                nombreLimpio,
                rolNorm,
                activo,
                existente.RequiereCambioClave,
                existente.FechaCreacionUtc,
                marcaUtc,
                existente.UltimoAccesoUtc);
        }

        public void RestablecerClave(
            long operadorId,
            string nuevaClaveTemporal,
            bool requiereCambioClave = true,
            DateTime? ahoraUtc = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(
                PermisoOperacion.GestionarOperadores,
                "Restablecer contraseña de operador");

            if (operadorId <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(operadorId), "El identificador de operador no es válido.");
            }

            OperadorResumen existente = _repositorio.ObtenerPorId(operadorId);
            if (existente == null)
            {
                throw new InvalidOperationException("No se encontró el operador especificado.");
            }

            ClaveHashResultado hash = ClaveHasher.GenerarHash(nuevaClaveTemporal);
            DateTime marcaUtc = ahoraUtc ?? DateTime.UtcNow;

            bool actualizado = _repositorio.ActualizarClave(operadorId, hash, requiereCambioClave, marcaUtc);
            if (!actualizado)
            {
                throw new InvalidOperationException("No se pudo restablecer la contraseña del operador.");
            }

            Auditoria.Registrar(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorRestablecerClave,
                entidad: "Operador",
                entidadId: operadorId,
                motivo: "Restablecimiento administrativo de credencial",
                detalle: "Usuario=" + existente.Usuario + "; RequiereCambioClave=" + requiereCambioClave,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: admin);
        }

        public void CambiarClavePropia(string claveActual, string nuevaClave, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado actual = Autorizacion.ExigirAutenticado("Cambiar contraseña propia");

            if (string.IsNullOrEmpty(claveActual))
            {
                throw new ArgumentException("Ingresa tu contraseña actual.", nameof(claveActual));
            }

            OperadorCredencialRegistro registro = _repositorio.ObtenerPorUsuario(actual.Usuario);
            if (registro == null || !registro.Cuenta.Activo)
            {
                throw new InvalidOperationException("La cuenta actual no se encuentra activa.");
            }

            bool claveValida = ClaveHasher.Verificar(
                claveActual,
                registro.ClaveHash,
                registro.ClaveSal,
                registro.ClaveIteraciones,
                registro.ClaveAlgoritmo);

            if (!claveValida)
            {
                throw new InvalidOperationException("La contraseña actual no es correcta.");
            }

            if (string.Equals(claveActual, nuevaClave, StringComparison.Ordinal))
            {
                throw new ArgumentException("La nueva contraseña debe ser diferente a la actual.", nameof(nuevaClave));
            }

            ClaveHashResultado nuevoHash = ClaveHasher.GenerarHash(nuevaClave);
            DateTime marcaUtc = ahoraUtc ?? DateTime.UtcNow;

            bool actualizado = _repositorio.ActualizarClave(actual.Id, nuevoHash, false, marcaUtc);
            if (!actualizado)
            {
                throw new InvalidOperationException("No se pudo actualizar la contraseña.");
            }

            OperadorAutenticado actualizadoSesion = new OperadorAutenticado(
                actual.Id,
                actual.Usuario,
                actual.NombreCompleto,
                actual.Rol,
                actual.InicioSesionUtc,
                requiereCambioClave: false);
            SesionOperador.Iniciar(actualizadoSesion, marcaUtc);

            Auditoria.Registrar(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorCambiarClave,
                entidad: "Operador",
                entidadId: actual.Id,
                motivo: null,
                detalle: "Cambio de contraseña realizado por el propio operador.",
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: actualizadoSesion);
        }

        private static void RegistrarAuditoriaLoginFallido(string usuarioNormalizado, long? operadorId, DateTime marcaUtc)
        {
            try
            {
                Auditoria.Registrar(
                    CategoriaAuditoria.Sesion,
                    OperacionAuditoria.SesionLogin,
                    entidad: "Operador",
                    entidadId: operadorId,
                    motivo: null,
                    detalle: "Intento de inicio de sesión rechazado.",
                    resultado: ResultadoAuditoria.Denegado,
                    fechaUtc: marcaUtc,
                    operadorExplicito: null,
                    usuarioSistemaFallback: usuarioNormalizado);
            }
            catch
            {
                // Nunca interrumpir la respuesta de autenticación por un fallo de auditoría.
            }
        }
    }
}
