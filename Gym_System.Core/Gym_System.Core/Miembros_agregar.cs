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
        /// <summary>Versión de las huellas contra la que se comprobó que TemplateHuella no está repetida (null = sin comprobar).</summary>
        public long? VersionHuellasComparada { get; set; }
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
    /// Se registró, reemplazó o eliminó otra huella después de comprobar que la nueva no estaba repetida. No se escribió nada:
    /// hay que volver a comprobar y guardar.
    /// </summary>
    public sealed class HuellasCambiaronException : InvalidOperationException
    {
        public HuellasCambiaronException()
            : base("Las huellas registradas cambiaron mientras se guardaba. Vuelve a intentarlo.")
        {
        }
    }

    /// <summary>
    /// Instantánea inmutable de los valores originales cargados al abrir la edición de un socio.
    /// Permite validar y persistir únicamente los campos modificados por el operador.
    /// </summary>
    public sealed class MiembroDatosOriginales
    {
        public string Nombre { get; }
        public string Telefono { get; }
        public string Direccion { get; }
        public string EdadTexto { get; }
        public int? EdadOriginal { get; }
        public bool TelefonoEraNull { get; }
        public bool DireccionEraNull { get; }

        public MiembroDatosOriginales(
            string nombre,
            string telefono,
            string direccion,
            string edadTexto,
            int? edadOriginal = null,
            bool telefonoEraNull = false,
            bool direccionEraNull = false)
        {
            Nombre = nombre ?? string.Empty;
            Telefono = telefono ?? string.Empty;
            Direccion = direccion ?? string.Empty;
            EdadTexto = edadTexto ?? string.Empty;
            EdadOriginal = edadOriginal;
            TelefonoEraNull = telefonoEraNull || telefono == null;
            DireccionEraNull = direccionEraNull || direccion == null;
        }
    }

    /// <summary>
    /// Solicitud de actualización parcial que indica explícitamente qué columnas modificó el operador,
    /// evitando revalidar o sobrescribir datos históricos sin cambios (ni vigencia/membresía).
    /// </summary>
    public sealed class MiembroEdicionSolicitud
    {
        public long IdUsuario { get; set; }
        public MiembroDatosOriginales DatosOriginales { get; set; }
        public bool ActualizarNombre { get; set; }
        public bool ReenvioValorOriginalNombre { get; set; }
        public string Nombre { get; set; }
        public bool ActualizarTelefono { get; set; }
        public bool ReenvioValorOriginalTelefono { get; set; }
        public string Telefono { get; set; }
        public bool ActualizarDireccion { get; set; }
        public bool ReenvioValorOriginalDireccion { get; set; }
        public string Direccion { get; set; }
        public bool ActualizarEdad { get; set; }
        public bool ReenvioValorOriginalEdad { get; set; }
        public int? Edad { get; set; }

        public bool TieneCambios
        {
            get { return ActualizarNombre || ActualizarTelefono || ActualizarDireccion || ActualizarEdad; }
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
        void ActualizarMiembroCampos(MiembroEdicionSolicitud solicitud);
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
            int? edadValidada)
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
    /// Reglas compartidas de obligatoriedad, longitud y rango para alta y edición de socios.
    /// Alineadas con el esquema dbo.Miembros (nombre NVARCHAR(100), telefono NVARCHAR(20),
    /// direccion NVARCHAR(200), edad INT, estado NVARCHAR(20)) sin endurecer formatos de
    /// teléfono aceptados previamente.
    /// </summary>
    public static class MiembrosValidador
    {
        public const int NombreLongitudMaxima = 100;
        public const int TelefonoLongitudMaxima = 20;
        public const int DireccionLongitudMaxima = 200;
        public const int EdadMinima = 10;
        public const int EdadMaxima = 110;
        public const int EstadoLongitudMaxima = 20;
        public const string EstadoInicialPorDefecto = "Sin Membresía";
        public static readonly DateTime FechaMinimaSql = new DateTime(1753, 1, 1);

        public static bool EsCampoModificado(string valorActual, string valorOriginal)
        {
            return !string.Equals(valorActual ?? string.Empty, valorOriginal ?? string.Empty, StringComparison.Ordinal);
        }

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

        /// <summary>
        /// Valida únicamente los campos modificados respecto a los datos originales cargados en edición.
        /// Un valor igual al original cargado (incluso histórico vacío o NULL tras un fallo ambiguo)
        /// nunca bloquea el guardado.
        /// </summary>
        public static MiembrosValidacionResultado ValidarDatosEdicion(
            string nombreTexto,
            string telefonoTexto,
            string direccionTexto,
            string edadTexto,
            MiembroDatosOriginales originales)
        {
            if (originales == null)
            {
                return ValidarDatosPersonales(nombreTexto, telefonoTexto, direccionTexto, edadTexto);
            }

            string nombreFinal = originales.Nombre;
            string errorNombre = null;
            if (EsCampoModificado(nombreTexto, originales.Nombre))
            {
                errorNombre = ValidarNombre(nombreTexto, out nombreFinal);
            }

            string telefonoFinal = originales.Telefono;
            string errorTelefono = null;
            if (EsCampoModificado(telefonoTexto, originales.Telefono))
            {
                errorTelefono = ValidarTelefono(telefonoTexto, out telefonoFinal);
            }

            string direccionFinal = originales.Direccion;
            string errorDireccion = null;
            if (EsCampoModificado(direccionTexto, originales.Direccion))
            {
                errorDireccion = ValidarDireccion(direccionTexto, out direccionFinal);
            }

            int? edadFinal = originales.EdadOriginal;
            string errorEdad = null;
            if (EsCampoModificado(edadTexto, originales.EdadTexto))
            {
                int edadParseada;
                errorEdad = ValidarEdad(edadTexto, out edadParseada);
                if (errorEdad == null)
                {
                    edadFinal = edadParseada;
                }
            }

            if (errorNombre != null || errorTelefono != null || errorDireccion != null || errorEdad != null)
            {
                return MiembrosValidacionResultado.Invalido(errorNombre, errorTelefono, errorDireccion, errorEdad);
            }

            return MiembrosValidacionResultado.Valido(nombreFinal, telefonoFinal, direccionFinal, edadFinal);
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

        public static MiembrosValidacionResultado ValidarSolicitudEdicionParcial(MiembroEdicionSolicitud solicitud)
        {
            if (solicitud == null)
            {
                return MiembrosValidacionResultado.Invalido(
                    null,
                    null,
                    null,
                    null,
                    "La solicitud de edición del socio es obligatoria.");
            }

            string errorGeneral = solicitud.IdUsuario <= 0
                ? "El identificador del socio no es válido para edición."
                : null;

            string nombreNormalizado = null;
            string errorNombre = null;
            if (solicitud.ActualizarNombre)
            {
                if (solicitud.ReenvioValorOriginalNombre)
                {
                    if (solicitud.DatosOriginales == null)
                    {
                        errorNombre = "El reenvío del nombre original requiere adjuntar DatosOriginales cargados del socio.";
                    }
                    else if (solicitud.Nombre == null ||
                             !string.Equals(solicitud.Nombre, solicitud.DatosOriginales.Nombre, StringComparison.Ordinal))
                    {
                        errorNombre = "El nombre marcado como reenvío no coincide con el valor original cargado.";
                    }
                    else if (solicitud.Nombre.Length > NombreLongitudMaxima)
                    {
                        errorNombre = "El nombre no puede superar " + NombreLongitudMaxima + " caracteres.";
                    }
                    else
                    {
                        nombreNormalizado = solicitud.Nombre;
                    }
                }
                else
                {
                    errorNombre = ValidarNombre(solicitud.Nombre, out nombreNormalizado);
                }
            }

            string telefonoNormalizado = null;
            string errorTelefono = null;
            if (solicitud.ActualizarTelefono)
            {
                if (solicitud.ReenvioValorOriginalTelefono)
                {
                    if (solicitud.DatosOriginales == null)
                    {
                        errorTelefono = "El reenvío del teléfono original requiere adjuntar DatosOriginales cargados del socio.";
                    }
                    else
                    {
                        string telefonoOriginalEsperado = solicitud.DatosOriginales.TelefonoEraNull
                            ? null
                            : solicitud.DatosOriginales.Telefono;

                        if (!string.Equals(solicitud.Telefono, telefonoOriginalEsperado, StringComparison.Ordinal))
                        {
                            errorTelefono = "El teléfono marcado como reenvío no coincide con el valor original cargado.";
                        }
                        else if (solicitud.Telefono != null && solicitud.Telefono.Length > TelefonoLongitudMaxima)
                        {
                            errorTelefono = "El teléfono no puede superar " + TelefonoLongitudMaxima + " caracteres.";
                        }
                        else
                        {
                            telefonoNormalizado = solicitud.Telefono;
                        }
                    }
                }
                else
                {
                    errorTelefono = ValidarTelefono(solicitud.Telefono, out telefonoNormalizado);
                }
            }

            string direccionNormalizada = null;
            string errorDireccion = null;
            if (solicitud.ActualizarDireccion)
            {
                if (solicitud.ReenvioValorOriginalDireccion)
                {
                    if (solicitud.DatosOriginales == null)
                    {
                        errorDireccion = "El reenvío de la dirección original requiere adjuntar DatosOriginales cargados del socio.";
                    }
                    else
                    {
                        string direccionOriginalEsperada = solicitud.DatosOriginales.DireccionEraNull
                            ? null
                            : solicitud.DatosOriginales.Direccion;

                        if (!string.Equals(solicitud.Direccion, direccionOriginalEsperada, StringComparison.Ordinal))
                        {
                            errorDireccion = "La dirección marcada como reenvío no coincide con el valor original cargado.";
                        }
                        else if (solicitud.Direccion != null && solicitud.Direccion.Length > DireccionLongitudMaxima)
                        {
                            errorDireccion = "La dirección no puede superar " + DireccionLongitudMaxima + " caracteres.";
                        }
                        else
                        {
                            direccionNormalizada = solicitud.Direccion;
                        }
                    }
                }
                else
                {
                    errorDireccion = ValidarDireccion(solicitud.Direccion, out direccionNormalizada);
                }
            }

            int? edadValidada = null;
            string errorEdad = null;
            if (solicitud.ActualizarEdad)
            {
                if (solicitud.ReenvioValorOriginalEdad)
                {
                    if (solicitud.DatosOriginales == null)
                    {
                        errorEdad = "El reenvío de la edad original requiere adjuntar DatosOriginales cargados del socio.";
                    }
                    else if (solicitud.Edad != solicitud.DatosOriginales.EdadOriginal)
                    {
                        errorEdad = "La edad marcada como reenvío no coincide con el valor original cargado.";
                    }
                    else
                    {
                        edadValidada = solicitud.Edad;
                    }
                }
                else
                {
                    int edadParseada;
                    string edadTexto = solicitud.Edad.HasValue
                        ? solicitud.Edad.Value.ToString(CultureInfo.InvariantCulture)
                        : string.Empty;
                    errorEdad = ValidarEdad(edadTexto, out edadParseada);
                    if (errorEdad == null)
                    {
                        edadValidada = edadParseada;
                    }
                }
            }

            if (errorNombre != null || errorTelefono != null || errorDireccion != null || errorEdad != null || errorGeneral != null)
            {
                return MiembrosValidacionResultado.Invalido(errorNombre, errorTelefono, errorDireccion, errorEdad, errorGeneral);
            }

            return MiembrosValidacionResultado.Valido(nombreNormalizado, telefonoNormalizado, direccionNormalizada, edadValidada);
        }

        public static string ValidarNombre(string nombreTexto, out string nombreLimpio)
        {
            nombreLimpio = null;

            if (string.IsNullOrWhiteSpace(nombreTexto))
            {
                return "Ingresa el nombre completo del socio.";
            }

            string limpio = nombreTexto.Trim();

            for (int i = 0; i < limpio.Length; i++)
            {
                if (char.IsControl(limpio[i]))
                {
                    return "El nombre contiene caracteres de control no permitidos.";
                }
            }

            if (limpio.Length > NombreLongitudMaxima)
            {
                return "El nombre no puede superar " + NombreLongitudMaxima + " caracteres.";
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

            for (int i = 0; i < limpio.Length; i++)
            {
                if (char.IsControl(limpio[i]))
                {
                    return "El teléfono contiene caracteres de control no permitidos.";
                }
            }

            if (limpio.Length > TelefonoLongitudMaxima)
            {
                return "El teléfono no puede superar " + TelefonoLongitudMaxima + " caracteres.";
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
            string mensajeConfirmacion,
            bool persistenciaEjecutada = true)
        {
            return new MiembroGuardadoResultado(
                true,
                persistenciaEjecutada,
                false,
                false,
                false,
                validacion,
                null,
                mensajeConfirmacion,
                miembroGuardado);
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
    /// Orquesta validación, persistencia, reintento explícito sin heurísticas de similitud
    /// y edición diferencial sin bloquear datos históricos sin cambios.
    /// </summary>
    public sealed class MiembrosRegistroServicio
    {
        public const string MensajeFalloConfirmacionAlta =
            "No se pudo confirmar el guardado. Verifique en el listado de socios si ya existe antes de reintentar.";

        public const string MensajeFalloConfirmacionEdicion =
            "No se pudo confirmar el guardado. Verifique en el listado de socios si los cambios ya se aplicaron antes de reintentar.";

        private readonly IRepositorioMiembros _repositorio;
        private readonly Func<DateTime> _reloj;
        private int _operacionEnCurso;
        private bool _altaConfirmada;
        private Miembros_agregar _miembroConfirmado;

        // Campos que participaron en un intento previo de edición fallido/ambiguo.
        // Si el operador los revierte al valor cargado originalmente antes de confirmar,
        // se vuelven a enviar explícitamente a SQL en lugar de asumir "sin cambios".
        private bool _nombreConFalloAmbiguo;
        private bool _telefonoConFalloAmbiguo;
        private bool _direccionConFalloAmbiguo;
        private bool _edadConFalloAmbiguo;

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

        /// <summary>
        /// Lo que se muestra cuando <see cref="RegistrarAlta"/> o <see cref="GuardarEdicion"/> rechazan la sesión o el permiso: no se
        /// escribió nada, así que no es un guardado sin confirmar. Al terminar la sesión la ventana se cierra y lo capturado se
        /// descarta (#111).
        /// </summary>
        public static string MensajeNoGuardado(AutorizacionException rechazo, long sesion)
        {
            string mensaje = "No se guardó: no se escribió ningún dato del socio. " + rechazo.Message;
            return SesionOperador.EstaAutenticado && SesionOperador.Generacion == sesion
                ? mensaje
                : mensaje + " Hay que volver a capturar los datos.";
        }

        // El repositorio vuelve a autorizar: solo escribe en la sesión que pidió este guardado, no en la de quien entre después.
        private void LigarASesion(long sesion)
        {
            if (_repositorio is Miembro_Conexion conexion)
            {
                conexion.SesionEsperada = sesion;
            }
        }

        /// <param name="sesionEsperada">
        /// <see cref="SesionOperador.Generacion"/> al pulsar Guardar: con otra sesión, aunque sea de la misma cuenta, se rechaza.
        /// </param>
        public MiembroGuardadoResultado RegistrarAlta(
            string nombreTexto,
            string telefonoTexto,
            string direccionTexto,
            string edadTexto,
            string templateHuellaXml = null,
            string estadoInicial = MiembrosValidador.EstadoInicialPorDefecto,
            long? versionHuellasComparada = null,
            long? sesionEsperada = null)
        {
            if (Interlocked.CompareExchange(ref _operacionEnCurso, 1, 0) != 0)
            {
                return MiembroGuardadoResultado.OperacionEnCurso();
            }

            try
            {
                OperadorAutenticado operador = Autorizacion.Exigir(
                    PermisoOperacion.AltaSocio,
                    "Registrar nuevo socio",
                    sesionEsperada,
                    out long sesion);
                LigarASesion(sesion);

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
                string huellaNormalizada = string.IsNullOrEmpty(templateHuellaXml) ? null : templateHuellaXml;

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
                    TemplateHuella = huellaNormalizada,
                    VersionHuellasComparada = versionHuellasComparada
                };

                try
                {
                    _repositorio.InsertarMiembro(persona);
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (EsquemaIncompletoException)
                {
                    // No se escribió nada: no es un guardado sin confirmar.
                    throw;
                }
                catch (HuellasCambiaronException)
                {
                    // Revertido sin escribir: quien llama vuelve a comprobar la huella y repite el alta.
                    throw;
                }
                catch (Exception ex)
                {
                    string mensajeError = MensajeFalloConfirmacionAlta + " Detalle: " + ex.Message;
                    return MiembroGuardadoResultado.FalloPersistencia(validacion, mensajeError);
                }

                if (!(_repositorio is Miembro_Conexion) && Auditoria.TieneRepositorioPersonalizado)
                {
                    Auditoria.RegistrarInterno(
                        CategoriaAuditoria.Socio,
                        OperacionAuditoria.SocioCrear,
                        entidad: "Miembro",
                        entidadId: persona.id > 0 ? (long?)persona.id : null,
                        motivo: null,
                        detalle: "SocioId=" + persona.id + "; Estado=" + estadoNormalizado,
                        resultado: ResultadoAuditoria.Exitoso,
                        operadorExplicito: operador);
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

        /// <param name="sesionEsperada">Igual que en <see cref="RegistrarAlta"/>.</param>
        public MiembroGuardadoResultado GuardarEdicion(
            long idUsuario,
            string nombreTexto,
            string telefonoTexto,
            string direccionTexto,
            string edadTexto,
            MiembroDatosOriginales originales = null,
            long? sesionEsperada = null)
        {
            if (Interlocked.CompareExchange(ref _operacionEnCurso, 1, 0) != 0)
            {
                return MiembroGuardadoResultado.OperacionEnCurso();
            }

            try
            {
                OperadorAutenticado operador = Autorizacion.Exigir(
                    PermisoOperacion.EditarSocio,
                    "Editar datos de socio",
                    sesionEsperada,
                    out long sesion);
                LigarASesion(sesion);

                MiembrosValidacionResultado validacion = originales != null
                    ? MiembrosValidador.ValidarDatosEdicion(
                        nombreTexto,
                        telefonoTexto,
                        direccionTexto,
                        edadTexto,
                        originales)
                    : MiembrosValidador.ValidarDatosPersonales(nombreTexto, telefonoTexto, direccionTexto, edadTexto);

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

                if (originales != null)
                {
                    bool nombreModificado = MiembrosValidador.EsCampoModificado(nombreTexto, originales.Nombre);
                    bool telefonoModificado = MiembrosValidador.EsCampoModificado(telefonoTexto, originales.Telefono);
                    bool direccionModificada = MiembrosValidador.EsCampoModificado(direccionTexto, originales.Direccion);
                    bool edadModificada = MiembrosValidador.EsCampoModificado(edadTexto, originales.EdadTexto);

                    bool reenvioOriginalNombre = !nombreModificado && _nombreConFalloAmbiguo;
                    bool reenvioOriginalTelefono = !telefonoModificado && _telefonoConFalloAmbiguo;
                    bool reenvioOriginalDireccion = !direccionModificada && _direccionConFalloAmbiguo;
                    bool reenvioOriginalEdad = !edadModificada && _edadConFalloAmbiguo;

                    MiembroEdicionSolicitud solicitud = new MiembroEdicionSolicitud
                    {
                        IdUsuario = idUsuario,
                        DatosOriginales = originales,
                        ActualizarNombre = nombreModificado || reenvioOriginalNombre,
                        ReenvioValorOriginalNombre = reenvioOriginalNombre,
                        Nombre = reenvioOriginalNombre ? originales.Nombre : validacion.NombreNormalizado,
                        ActualizarTelefono = telefonoModificado || reenvioOriginalTelefono,
                        ReenvioValorOriginalTelefono = reenvioOriginalTelefono,
                        Telefono = reenvioOriginalTelefono
                            ? (originales.TelefonoEraNull ? null : originales.Telefono)
                            : validacion.TelefonoNormalizado,
                        ActualizarDireccion = direccionModificada || reenvioOriginalDireccion,
                        ReenvioValorOriginalDireccion = reenvioOriginalDireccion,
                        Direccion = reenvioOriginalDireccion
                            ? (originales.DireccionEraNull ? null : originales.Direccion)
                            : validacion.DireccionNormalizada,
                        ActualizarEdad = edadModificada || reenvioOriginalEdad,
                        ReenvioValorOriginalEdad = reenvioOriginalEdad,
                        Edad = reenvioOriginalEdad ? originales.EdadOriginal : validacion.EdadValidada
                    };

                    Miembros_agregar miembroActualizado = new Miembros_agregar
                    {
                        id = idUsuario,
                        Nombre = validacion.NombreNormalizado,
                        Telefono = validacion.TelefonoNormalizado,
                        Direccion = validacion.DireccionNormalizada,
                        Edad = validacion.EdadValidada ?? 0
                    };

                    if (!solicitud.TieneCambios)
                    {
                        return MiembroGuardadoResultado.ExitoPersistencia(
                            validacion,
                            miembroActualizado,
                            "No se detectaron cambios en los datos del socio.",
                            persistenciaEjecutada: false);
                    }

                    try
                    {
                        _repositorio.ActualizarMiembroCampos(solicitud);
                    }
                    catch (AutorizacionException)
                    {
                        throw;
                    }
                    catch (EsquemaIncompletoException)
                    {
                        // No se escribió nada: no es un guardado sin confirmar.
                        throw;
                    }
                    catch (Exception ex)
                    {
                        // El estado en SQL para estos campos es ahora ambiguo: si el operador
                        // revierte alguno a su valor original cargado, el próximo guardado volverá
                        // a enviarlo explícitamente en lugar de asumir "sin cambios".
                        _nombreConFalloAmbiguo |= solicitud.ActualizarNombre;
                        _telefonoConFalloAmbiguo |= solicitud.ActualizarTelefono;
                        _direccionConFalloAmbiguo |= solicitud.ActualizarDireccion;
                        _edadConFalloAmbiguo |= solicitud.ActualizarEdad;

                        string mensajeError = MensajeFalloConfirmacionEdicion + " Detalle: " + ex.Message;
                        return MiembroGuardadoResultado.FalloPersistencia(validacion, mensajeError);
                    }

                    if (!(_repositorio is Miembro_Conexion) && Auditoria.TieneRepositorioPersonalizado)
                    {
                        Auditoria.RegistrarInterno(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioEditar,
                            entidad: "Miembro",
                            entidadId: idUsuario,
                            motivo: null,
                            detalle: "SocioId=" + idUsuario + "; EdicionParcial=true",
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);
                    }

                    _nombreConFalloAmbiguo = false;
                    _telefonoConFalloAmbiguo = false;
                    _direccionConFalloAmbiguo = false;
                    _edadConFalloAmbiguo = false;

                    string confirmacionParcial = "Datos del socio actualizados correctamente: " + miembroActualizado.Nombre + ".";
                    return MiembroGuardadoResultado.ExitoPersistencia(validacion, miembroActualizado, confirmacionParcial);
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
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (EsquemaIncompletoException)
                {
                    // No se escribió nada: no es un guardado sin confirmar.
                    throw;
                }
                catch (Exception ex)
                {
                    string mensajeError = MensajeFalloConfirmacionEdicion + " Detalle: " + ex.Message;
                    return MiembroGuardadoResultado.FalloPersistencia(validacion, mensajeError);
                }

                if (!(_repositorio is Miembro_Conexion) && Auditoria.TieneRepositorioPersonalizado)
                {
                    Auditoria.RegistrarInterno(
                        CategoriaAuditoria.Socio,
                        OperacionAuditoria.SocioEditar,
                        entidad: "Miembro",
                        entidadId: idUsuario,
                        motivo: null,
                        detalle: "SocioId=" + idUsuario + "; EdicionCompleta=true",
                        resultado: ResultadoAuditoria.Exitoso,
                        operadorExplicito: operador);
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
