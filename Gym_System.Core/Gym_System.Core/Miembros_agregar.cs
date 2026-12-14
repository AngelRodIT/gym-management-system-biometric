using System;
using System.Collections.Generic;
using System.Globalization;
using System.Threading;

namespace Gym_System.Core
{
    public class Miembros_agregar
    {
        public long id { get; set; }
        public string Nombre { get; set; }
        public string Telefono { get; set; }
        public string Direccion { get; set; }
        public int Edad { get; set; }
        public string Estado { get; set; }
        public DateTime FechaRegistro { get; set; }
        public DateTime? FechaInicio { get; set; }
        public DateTime? FechaFin { get; set; }
        public long? IdMembresia { get; set; }
        public string TemplateHuella { get; set; }
        public string NombreMembresia { get; set; }

        public Miembros_agregar() { }

        public Miembros_agregar(long id, string nombre, string telefono, string direccion, int edad, string estado, DateTime fechaRegistro, DateTime? fechaInicio, DateTime? fechaFin, long? idMembresia, string templateHuella)
        {
            this.id = id;
            Nombre = nombre;
            Telefono = telefono;
            Direccion = direccion;
            Edad = edad;
            Estado = estado;
            FechaRegistro = fechaRegistro;
            FechaInicio = fechaInicio;
            FechaFin = fechaFin;
            IdMembresia = idMembresia;
            TemplateHuella = templateHuella;
        }
    }

    /// <summary>
    /// Contrato de persistencia para desacoplar el alta y la edición de socios de SQL Server
    /// y permitir pruebas reproducibles con dobles o con una instancia SQL aislada.
    /// </summary>
    public interface IRepositorioMiembros
    {
        void InsertarMiembro(Miembros_agregar miembro);
        void ActualizarMiembro(Miembros_agregar miembro);
    }

    /// <summary>
    /// Resultado determinista de la validación de datos personales y entidad de socio.
    /// </summary>
    public sealed class MiembrosValidacionResultado
    {
        public bool EsValido { get; }
        public string ErrorNombre { get; }
        public string ErrorTelefono { get; }
        public string ErrorDireccion { get; }
        public string ErrorEdad { get; }
        public string ErrorGeneral { get; }
        public string NombreNormalizado { get; }
        public string TelefonoNormalizado { get; }
        public string DireccionNormalizada { get; }
        public int? EdadValidada { get; }

        public string ResumenErrores
        {
            get
            {
                List<string> errores = new List<string>();
                if (!string.IsNullOrWhiteSpace(ErrorNombre))
                {
                    errores.Add(ErrorNombre);
                }
                if (!string.IsNullOrWhiteSpace(ErrorTelefono))
                {
                    errores.Add(ErrorTelefono);
                }
                if (!string.IsNullOrWhiteSpace(ErrorDireccion))
                {
                    errores.Add(ErrorDireccion);
                }
                if (!string.IsNullOrWhiteSpace(ErrorEdad))
                {
                    errores.Add(ErrorEdad);
                }
                if (!string.IsNullOrWhiteSpace(ErrorGeneral))
                {
                    errores.Add(ErrorGeneral);
                }

                return string.Join(" ", errores);
            }
        }

        private MiembrosValidacionResultado(
            bool esValido,
            string errorNombre,
            string errorTelefono,
            string errorDireccion,
            string errorEdad,
            string errorGeneral,
            string nombreNormalizado,
            string telefonoNormalizado,
            string direccionNormalizada,
            int? edadValidada)
        {
            EsValido = esValido;
            ErrorNombre = errorNombre;
            ErrorTelefono = errorTelefono;
            ErrorDireccion = errorDireccion;
            ErrorEdad = errorEdad;
            ErrorGeneral = errorGeneral;
            NombreNormalizado = nombreNormalizado;
            TelefonoNormalizado = telefonoNormalizado;
            DireccionNormalizada = direccionNormalizada;
            EdadValidada = edadValidada;
        }

        public static MiembrosValidacionResultado Valido(
            string nombreNormalizado,
            string telefonoNormalizado,
            string direccionNormalizada,
            int edadValidada)
        {
            return new MiembrosValidacionResultado(
                true,
                null,
                null,
                null,
                null,
                null,
                nombreNormalizado,
                telefonoNormalizado,
                direccionNormalizada,
                edadValidada);
        }

        public static MiembrosValidacionResultado Invalido(
            string errorNombre,
            string errorTelefono,
            string errorDireccion,
            string errorEdad,
            string errorGeneral = null)
        {
            return new MiembrosValidacionResultado(
                false,
                errorNombre,
                errorTelefono,
                errorDireccion,
                errorEdad,
                errorGeneral,
                null,
                null,
                null,
                null);
        }
    }

    /// <summary>
    /// Reglas compartidas de obligatoriedad, formato, longitud y rango para alta y edición de socios.
    /// Alineadas con el esquema dbo.Miembros (nombre NVARCHAR(100), telefono NVARCHAR(20),
    /// direccion NVARCHAR(200), edad INT, estado NVARCHAR(20)).
    /// </summary>
    public static class MiembrosValidador
    {
        public const int NombreLongitudMinima = 2;
        public const int NombreLongitudMaxima = 100;
        public const int TelefonoLongitudMaxima = 20;
        public const int TelefonoDigitosMinimos = 7;
        public const int TelefonoDigitosMaximos = 15;
        public const int DireccionLongitudMinima = 5;
        public const int DireccionLongitudMaxima = 200;
        public const int EdadMinima = 10;
        public const int EdadMaxima = 110;
        public const int EstadoLongitudMaxima = 20;
        public const string EstadoInicialPorDefecto = "Sin Membresía";
        public static readonly DateTime FechaMinimaSql = new DateTime(1753, 1, 1);

        public static MiembrosValidacionResultado ValidarDatosPersonales(
            string nombreTexto,
            string telefonoTexto,
            string direccionTexto,
            string edadTexto)
        {
            string nombreLimpio;
            string errorNombre = ValidarNombre(nombreTexto, out nombreLimpio);

            string telefonoLimpio;
            string errorTelefono = ValidarTelefono(telefonoTexto, out telefonoLimpio);

            string direccionLimpia;
            string errorDireccion = ValidarDireccion(direccionTexto, out direccionLimpia);

            int edadValidada;
            string errorEdad = ValidarEdad(edadTexto, out edadValidada);

            if (errorNombre != null || errorTelefono != null || errorDireccion != null || errorEdad != null)
            {
                return MiembrosValidacionResultado.Invalido(errorNombre, errorTelefono, errorDireccion, errorEdad);
            }

            return MiembrosValidacionResultado.Valido(nombreLimpio, telefonoLimpio, direccionLimpia, edadValidada);
        }

        public static MiembrosValidacionResultado ValidarEntidadParaAlta(Miembros_agregar miembro)
        {
            if (miembro == null)
            {
                return MiembrosValidacionResultado.Invalido(
                    "Ingresa el nombre completo del socio.",
                    "Ingresa el teléfono del socio.",
                    "Ingresa la dirección del socio.",
                    "Ingresa la edad del socio (entre " + EdadMinima + " y " + EdadMaxima + " años).",
                    "Los datos del socio son obligatorios.");
            }

            MiembrosValidacionResultado personales = ValidarDatosPersonales(
                miembro.Nombre,
                miembro.Telefono,
                miembro.Direccion,
                miembro.Edad.ToString(CultureInfo.InvariantCulture));

            string errorGeneral = null;
            if (!string.IsNullOrWhiteSpace(miembro.Estado) && miembro.Estado.Trim().Length > EstadoLongitudMaxima)
            {
                errorGeneral = "El estado del socio no puede superar " + EstadoLongitudMaxima + " caracteres.";
            }
            else if (miembro.FechaRegistro < FechaMinimaSql)
            {
                errorGeneral = "La fecha de registro del socio no es válida para SQL Server.";
            }

            if (!personales.EsValido || errorGeneral != null)
            {
                return MiembrosValidacionResultado.Invalido(
                    personales.ErrorNombre,
                    personales.ErrorTelefono,
                    personales.ErrorDireccion,
                    personales.ErrorEdad,
                    errorGeneral);
            }

            return personales;
        }

        public static MiembrosValidacionResultado ValidarEntidadParaEdicion(Miembros_agregar miembro)
        {
            if (miembro == null)
            {
                return MiembrosValidacionResultado.Invalido(
                    "Ingresa el nombre completo del socio.",
                    "Ingresa el teléfono del socio.",
                    "Ingresa la dirección del socio.",
                    "Ingresa la edad del socio (entre " + EdadMinima + " y " + EdadMaxima + " años).",
                    "Los datos del socio son obligatorios.");
            }

            MiembrosValidacionResultado personales = ValidarDatosPersonales(
                miembro.Nombre,
                miembro.Telefono,
                miembro.Direccion,
                miembro.Edad.ToString(CultureInfo.InvariantCulture));

            string errorGeneral = miembro.id <= 0
                ? "El identificador del socio no es válido para edición."
                : null;

            if (!personales.EsValido || errorGeneral != null)
            {
                return MiembrosValidacionResultado.Invalido(
                    personales.ErrorNombre,
                    personales.ErrorTelefono,
                    personales.ErrorDireccion,
                    personales.ErrorEdad,
                    errorGeneral);
            }

            return personales;
        }

        public static string ValidarNombre(string nombreTexto, out string nombreLimpio)
        {
            nombreLimpio = null;

            if (string.IsNullOrWhiteSpace(nombreTexto))
            {
                return "Ingresa el nombre completo del socio.";
            }

            string limpio = nombreTexto.Trim();

            bool tieneLetra = false;
            for (int i = 0; i < limpio.Length; i++)
            {
                char c = limpio[i];
                if (char.IsControl(c))
                {
                    return "El nombre contiene caracteres de control no permitidos.";
                }

                if (char.IsLetter(c))
                {
                    tieneLetra = true;
                }
            }

            if (limpio.Length < NombreLongitudMinima)
            {
                return "El nombre debe tener al menos " + NombreLongitudMinima + " caracteres.";
            }

            if (limpio.Length > NombreLongitudMaxima)
            {
                return "El nombre no puede superar " + NombreLongitudMaxima + " caracteres.";
            }

            if (!tieneLetra)
            {
                return "Ingresa un nombre válido (debe contener al menos una letra).";
            }

            nombreLimpio = limpio;
            return null;
        }

        public static string ValidarTelefono(string telefonoTexto, out string telefonoLimpio)
        {
            telefonoLimpio = null;

            if (string.IsNullOrWhiteSpace(telefonoTexto))
            {
                return "Ingresa el teléfono del socio.";
            }

            string limpio = telefonoTexto.Trim();

            if (limpio.Length > TelefonoLongitudMaxima)
            {
                return "El teléfono no puede superar " + TelefonoLongitudMaxima + " caracteres.";
            }

            int cantidadDigitos = 0;
            for (int i = 0; i < limpio.Length; i++)
            {
                char c = limpio[i];
                if (c >= '0' && c <= '9')
                {
                    cantidadDigitos++;
                }
                else if (c == ' ' || c == '-' || c == '(' || c == ')')
                {
                    continue;
                }
                else if (c == '+' && i == 0)
                {
                    continue;
                }
                else
                {
                    return "El teléfono solo puede contener dígitos, espacios, guiones, paréntesis y '+' al inicio.";
                }
            }

            if (cantidadDigitos < TelefonoDigitosMinimos || cantidadDigitos > TelefonoDigitosMaximos)
            {
                return "Ingresa un teléfono válido (entre " + TelefonoDigitosMinimos + " y " + TelefonoDigitosMaximos + " dígitos).";
            }

            telefonoLimpio = limpio;
            return null;
        }

        public static string ValidarDireccion(string direccionTexto, out string direccionLimpia)
        {
            direccionLimpia = null;

            if (string.IsNullOrWhiteSpace(direccionTexto))
            {
                return "Ingresa la dirección del socio.";
            }

            string limpio = direccionTexto.Trim();

            for (int i = 0; i < limpio.Length; i++)
            {
                if (char.IsControl(limpio[i]))
                {
                    return "La dirección contiene caracteres de control no permitidos.";
                }
            }

            if (limpio.Length < DireccionLongitudMinima)
            {
                return "La dirección debe tener al menos " + DireccionLongitudMinima + " caracteres.";
            }

            if (limpio.Length > DireccionLongitudMaxima)
            {
                return "La dirección no puede superar " + DireccionLongitudMaxima + " caracteres.";
            }

            direccionLimpia = limpio;
            return null;
        }

        public static string ValidarEdad(string edadTexto, out int edadValidada)
        {
            edadValidada = 0;

            if (string.IsNullOrWhiteSpace(edadTexto))
            {
                return "Ingresa la edad del socio (entre " + EdadMinima + " y " + EdadMaxima + " años).";
            }

            string limpio = edadTexto.Trim();
            int indiceInicio = 0;

            if (limpio[0] == '-')
            {
                if (limpio.Length == 1)
                {
                    return "La edad debe ser un número entero (sin letras ni decimales).";
                }
                indiceInicio = 1;
            }

            for (int i = indiceInicio; i < limpio.Length; i++)
            {
                char c = limpio[i];
                if (c < '0' || c > '9')
                {
                    return "La edad debe ser un número entero (sin letras ni decimales).";
                }
            }

            int valor;
            if (!int.TryParse(limpio, NumberStyles.Integer, CultureInfo.InvariantCulture, out valor) ||
                valor < EdadMinima ||
                valor > EdadMaxima)
            {
                return "La edad debe estar entre " + EdadMinima + " y " + EdadMaxima + " años.";
            }

            edadValidada = valor;
            return null;
        }
    }

    /// <summary>
    /// Resultado de guardar (alta o edición) un socio: incluye estado de validación,
    /// conservación de datos ante error SQL, disponibilidad de reintento explícito
    /// y protección contra duplicación tras un alta confirmada.
    /// </summary>
    public sealed class MiembroGuardadoResultado
    {
        public bool Exito { get; }
        public bool PersistenciaEjecutada { get; }
        public bool YaConfirmado { get; }
        public bool ConservarFormulario { get; }
        public bool PermitirReintento { get; }
        public MiembrosValidacionResultado Validacion { get; }
        public string ErrorPersistencia { get; }
        public string MensajeConfirmacion { get; }
        public Miembros_agregar MiembroGuardado { get; }

        private MiembroGuardadoResultado(
            bool exito,
            bool persistenciaEjecutada,
            bool yaConfirmado,
            bool conservarFormulario,
            bool permitirReintento,
            MiembrosValidacionResultado validacion,
            string errorPersistencia,
            string mensajeConfirmacion,
            Miembros_agregar miembroGuardado)
        {
            Exito = exito;
            PersistenciaEjecutada = persistenciaEjecutada;
            YaConfirmado = yaConfirmado;
            ConservarFormulario = conservarFormulario;
            PermitirReintento = permitirReintento;
            Validacion = validacion;
            ErrorPersistencia = errorPersistencia;
            MensajeConfirmacion = mensajeConfirmacion;
            MiembroGuardado = miembroGuardado;
        }

        public static MiembroGuardadoResultado FalloValidacion(MiembrosValidacionResultado validacion)
        {
            return new MiembroGuardadoResultado(false, false, false, true, false, validacion, null, null, null);
        }

        public static MiembroGuardadoResultado FalloPersistencia(MiembrosValidacionResultado validacion, string errorPersistencia)
        {
            return new MiembroGuardadoResultado(false, false, false, true, true, validacion, errorPersistencia, null, null);
        }

        public static MiembroGuardadoResultado ExitoPersistencia(
            MiembrosValidacionResultado validacion,
            Miembros_agregar miembroGuardado,
            string mensajeConfirmacion)
        {
            return new MiembroGuardadoResultado(true, true, false, false, false, validacion, null, mensajeConfirmacion, miembroGuardado);
        }

        public static MiembroGuardadoResultado AltaYaConfirmada(Miembros_agregar miembroConfirmado)
        {
            return new MiembroGuardadoResultado(
                false,
                false,
                true,
                false,
                false,
                null,
                null,
                "El alta de este socio ya fue confirmada en esta ventana.",
                miembroConfirmado);
        }

        public static MiembroGuardadoResultado OperacionEnCurso()
        {
            return new MiembroGuardadoResultado(
                false,
                false,
                false,
                true,
                false,
                null,
                "Ya hay un guardado en curso. Espera a que termine antes de reintentar.",
                null,
                null);
        }
    }

    /// <summary>
    /// Orquesta validación, persistencia, reintento explícito sin pérdida de datos y protección
    /// contra duplicación en alta confirmada, sin dependencias de UI ni SQL directo.
    /// </summary>
    public sealed class MiembrosRegistroServicio
    {
        private readonly IRepositorioMiembros _repositorio;
        private readonly Func<DateTime> _reloj;
        private int _operacionEnCurso;
        private bool _altaConfirmada;
        private Miembros_agregar _miembroConfirmado;

        public bool AltaConfirmada
        {
            get { return _altaConfirmada; }
        }

        public MiembrosRegistroServicio(IRepositorioMiembros repositorio, Func<DateTime> reloj = null)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            _repositorio = repositorio;
            _reloj = reloj ?? (() => DateTime.Now);
        }

        public MiembroGuardadoResultado RegistrarAlta(
            string nombreTexto,
            string telefonoTexto,
            string direccionTexto,
            string edadTexto,
            string templateHuellaXml = null,
            string estadoInicial = MiembrosValidador.EstadoInicialPorDefecto)
        {
            if (Interlocked.CompareExchange(ref _operacionEnCurso, 1, 0) != 0)
            {
                return MiembroGuardadoResultado.OperacionEnCurso();
            }

            try
            {
                if (_altaConfirmada)
                {
                    return MiembroGuardadoResultado.AltaYaConfirmada(_miembroConfirmado);
                }

                MiembrosValidacionResultado validacion = MiembrosValidador.ValidarDatosPersonales(
                    nombreTexto,
                    telefonoTexto,
                    direccionTexto,
                    edadTexto);

                if (!validacion.EsValido)
                {
                    return MiembroGuardadoResultado.FalloValidacion(validacion);
                }

                string estadoNormalizado = string.IsNullOrWhiteSpace(estadoInicial)
                    ? MiembrosValidador.EstadoInicialPorDefecto
                    : estadoInicial.Trim();

                Miembros_agregar persona = new Miembros_agregar
                {
                    Nombre = validacion.NombreNormalizado,
                    Telefono = validacion.TelefonoNormalizado,
                    Direccion = validacion.DireccionNormalizada,
                    Edad = validacion.EdadValidada.Value,
                    Estado = estadoNormalizado,
                    FechaRegistro = _reloj(),
                    FechaInicio = null,
                    FechaFin = null,
                    IdMembresia = null,
                    TemplateHuella = string.IsNullOrEmpty(templateHuellaXml) ? null : templateHuellaXml
                };

                try
                {
                    _repositorio.InsertarMiembro(persona);
                }
                catch (Exception ex)
                {
                    string mensajeError = "No se pudo guardar el socio en SQL Server. " +
                        "Tus datos permanecen intactos; revisa la conexión y pulsa Reintentar. Detalle: " + ex.Message;
                    return MiembroGuardadoResultado.FalloPersistencia(validacion, mensajeError);
                }

                _altaConfirmada = true;
                _miembroConfirmado = persona;

                string confirmacion = "Socio registrado correctamente: " + persona.Nombre + ".";
                return MiembroGuardadoResultado.ExitoPersistencia(validacion, persona, confirmacion);
            }
            finally
            {
                Interlocked.Exchange(ref _operacionEnCurso, 0);
            }
        }

        public MiembroGuardadoResultado GuardarEdicion(
            long idUsuario,
            string nombreTexto,
            string telefonoTexto,
            string direccionTexto,
            string edadTexto)
        {
            if (Interlocked.CompareExchange(ref _operacionEnCurso, 1, 0) != 0)
            {
                return MiembroGuardadoResultado.OperacionEnCurso();
            }

            try
            {
                MiembrosValidacionResultado validacion = MiembrosValidador.ValidarDatosPersonales(
                    nombreTexto,
                    telefonoTexto,
                    direccionTexto,
                    edadTexto);

                if (idUsuario <= 0)
                {
                    MiembrosValidacionResultado conErrorId = MiembrosValidacionResultado.Invalido(
                        validacion.ErrorNombre,
                        validacion.ErrorTelefono,
                        validacion.ErrorDireccion,
                        validacion.ErrorEdad,
                        "El identificador del socio no es válido para edición.");
                    return MiembroGuardadoResultado.FalloValidacion(conErrorId);
                }

                if (!validacion.EsValido)
                {
                    return MiembroGuardadoResultado.FalloValidacion(validacion);
                }

                Miembros_agregar miembro = new Miembros_agregar
                {
                    id = idUsuario,
                    Nombre = validacion.NombreNormalizado,
                    Telefono = validacion.TelefonoNormalizado,
                    Direccion = validacion.DireccionNormalizada,
                    Edad = validacion.EdadValidada.Value
                };

                try
                {
                    _repositorio.ActualizarMiembro(miembro);
                }
                catch (Exception ex)
                {
                    string mensajeError = "No se pudieron actualizar los datos del socio en SQL Server. " +
                        "Tus cambios permanecen intactos; pulsa Reintentar para intentarlo de nuevo. Detalle: " + ex.Message;
                    return MiembroGuardadoResultado.FalloPersistencia(validacion, mensajeError);
                }

                string confirmacion = "Datos del socio actualizados correctamente: " + miembro.Nombre + ".";
                return MiembroGuardadoResultado.ExitoPersistencia(validacion, miembro, confirmacion);
            }
            finally
            {
                Interlocked.Exchange(ref _operacionEnCurso, 0);
            }
        }
    }
}
