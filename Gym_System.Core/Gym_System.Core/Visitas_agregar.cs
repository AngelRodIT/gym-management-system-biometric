using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text.RegularExpressions;

namespace Gym_System.Core
{
    public class Visitas_agregar
    {
        public string Nombre { get; set; }
        public decimal Precio { get; set; }
        public DateTime? Fecha { get; set; }
        public long id { get; set; }

        public Visitas_agregar() { }

        public Visitas_agregar(long id, string nombre, DateTime fecha, decimal precio)
        {
            this.id = id;
            Nombre = nombre;
            Fecha = fecha;
            Precio = precio;
        }
    }

    /// <summary>
    /// Contrato de persistencia para desacoplar la lógica de cobro de visitas de SQL Server
    /// y permitir pruebas reproducibles con dobles o con una instancia SQL aislada.
    /// </summary>
    public interface IRepositorioVisitas
    {
        void InsertarVisita(Visitas_agregar visita);
    }

    /// <summary>
    /// Resultado determinista de la validación del formulario o entidad de cobro de visitas.
    /// </summary>
    public sealed class VisitasValidacionResultado
    {
        public bool EsValido { get; }
        public string ErrorNombre { get; }
        public string ErrorPrecio { get; }
        public string ErrorFecha { get; }
        public Visitas_agregar VisitaValidada { get; }
        public string PrecioFormateado { get; }

        public string ResumenErrores
        {
            get
            {
                List<string> errores = new List<string>();
                if (!string.IsNullOrWhiteSpace(ErrorNombre))
                {
                    errores.Add(ErrorNombre);
                }
                if (!string.IsNullOrWhiteSpace(ErrorPrecio))
                {
                    errores.Add(ErrorPrecio);
                }
                if (!string.IsNullOrWhiteSpace(ErrorFecha))
                {
                    errores.Add(ErrorFecha);
                }

                return string.Join(" ", errores);
            }
        }

        private VisitasValidacionResultado(
            bool esValido,
            string errorNombre,
            string errorPrecio,
            string errorFecha,
            Visitas_agregar visitaValidada,
            string precioFormateado)
        {
            EsValido = esValido;
            ErrorNombre = errorNombre;
            ErrorPrecio = errorPrecio;
            ErrorFecha = errorFecha;
            VisitaValidada = visitaValidada;
            PrecioFormateado = precioFormateado;
        }

        public static VisitasValidacionResultado Valido(Visitas_agregar visitaValidada, string precioFormateado)
        {
            return new VisitasValidacionResultado(true, null, null, null, visitaValidada, precioFormateado);
        }

        public static VisitasValidacionResultado Invalido(string errorNombre, string errorPrecio, string errorFecha)
        {
            return new VisitasValidacionResultado(false, errorNombre, errorPrecio, errorFecha, null, null);
        }
    }

    /// <summary>
    /// Validador y formateador determinista del cobro de visitas (pase de día)
    /// conforme a la moneda (MXN) y formato regional acordados para el gimnasio.
    /// </summary>
    public static class VisitasValidador
    {
        public const string CodigoMoneda = "MXN";
        public const string SimboloMoneda = "$";
        public const string FormatoFecha = "dd/MM/yyyy";
        public const int NombreLongitudMaxima = 100;
        public const decimal PrecioMaximo = 99999999.99m;
        public static readonly DateTime FechaMinimaSql = new DateTime(1753, 1, 1);

        private static readonly CultureInfo _culturaGimnasio = CrearCulturaGimnasio();

        // Acepta formato MXN estricto:
        // - Signo negativo opcional (antes o después de '$') para reportar importe negativo con claridad.
        // - Símbolo '$' opcional.
        // - Parte entera sin separadores o con comas de miles válidas (ej. 1,250) con parte decimal opcional,
        //   o bien importe decimal sin cero inicial (ej. .50, .5, $.50).
        // - Rechaza coma decimal (ej. 50,50), punto final sin dígitos (ej. 50.), punto solo (.) y más de 2 decimales.
        private static readonly Regex PatronPrecioMxn = new Regex(
            @"^(?:(?:(?<neg1>-)\s*(?<cur1>\$)?|(?<cur2>\$)\s*(?<neg2>-)?)\s*)?(?:(?<entero>[1-9][0-9]{0,2}(?:,[0-9]{3})+|[0-9]+)(?:\.(?<dec>[0-9]+))?|\.(?<dec>[0-9]+))$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        public static CultureInfo CulturaGimnasio
        {
            get { return _culturaGimnasio; }
        }

        private static CultureInfo CrearCulturaGimnasio()
        {
            CultureInfo cultura = (CultureInfo)CultureInfo.GetCultureInfo("es-MX").Clone();
            cultura.NumberFormat.CurrencySymbol = SimboloMoneda;
            cultura.NumberFormat.CurrencyDecimalSeparator = ".";
            cultura.NumberFormat.CurrencyGroupSeparator = ",";
            cultura.NumberFormat.CurrencyDecimalDigits = 2;
            cultura.NumberFormat.CurrencyPositivePattern = 0; // "$n"
            cultura.NumberFormat.CurrencyNegativePattern = 1; // "-$n"
            cultura.DateTimeFormat.ShortDatePattern = FormatoFecha;
            return CultureInfo.ReadOnly(cultura);
        }

        public static bool IntentarParsearPrecio(string precioTexto, out decimal precio, out string error)
        {
            precio = 0m;
            error = null;

            if (string.IsNullOrWhiteSpace(precioTexto))
            {
                error = "Ingresa el precio de la visita.";
                return false;
            }

            string limpio = precioTexto.Trim();
            Match match = PatronPrecioMxn.Match(limpio);

            if (!match.Success)
            {
                error = "Formato de precio inválido. Usa moneda MXN con punto decimal (ej. 50.00 o $1,250.00).";
                return false;
            }

            bool esNegativo = match.Groups["neg1"].Success || match.Groups["neg2"].Success;
            if (esNegativo)
            {
                error = "El precio no puede ser negativo.";
                return false;
            }

            string decimales = match.Groups["dec"].Value;
            if (decimales.Length > 2)
            {
                error = "El precio debe tener como máximo 2 decimales (ej. 50.00).";
                return false;
            }

            string enteroSinComas = match.Groups["entero"].Value.Replace(",", string.Empty);
            if (string.IsNullOrEmpty(enteroSinComas))
            {
                enteroSinComas = "0";
            }

            string normalizado = decimales.Length > 0
                ? enteroSinComas + "." + decimales
                : enteroSinComas;

            decimal valor;
            if (!decimal.TryParse(normalizado, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out valor))
            {
                error = "El precio excede el límite permitido (" + FormatearPrecioConMoneda(PrecioMaximo) + ").";
                return false;
            }

            if (valor < 0m)
            {
                error = "El precio no puede ser negativo.";
                return false;
            }

            if (valor > PrecioMaximo)
            {
                error = "El precio excede el límite permitido (" + FormatearPrecioConMoneda(PrecioMaximo) + ").";
                return false;
            }

            precio = decimal.Round(valor, 2);
            return true;
        }

        public static VisitasValidacionResultado ValidarFormulario(
            string nombreTexto,
            string precioTexto,
            DateTime? fechaSeleccionada,
            bool fechaTextoInvalido = false)
        {
            string errorNombre = ValidarNombre(nombreTexto, out string nombreLimpio);

            decimal precioValidado;
            string errorPrecio;
            IntentarParsearPrecio(precioTexto, out precioValidado, out errorPrecio);

            string errorFecha = ValidarFecha(fechaSeleccionada, fechaTextoInvalido, out DateTime fechaValidada);

            if (errorNombre != null || errorPrecio != null || errorFecha != null)
            {
                return VisitasValidacionResultado.Invalido(errorNombre, errorPrecio, errorFecha);
            }

            Visitas_agregar visita = new Visitas_agregar
            {
                Nombre = nombreLimpio,
                Precio = precioValidado,
                Fecha = fechaValidada.Date
            };

            return VisitasValidacionResultado.Valido(visita, FormatearPrecioConMoneda(precioValidado));
        }

        public static VisitasValidacionResultado ValidarVisita(Visitas_agregar visita)
        {
            if (visita == null)
            {
                return VisitasValidacionResultado.Invalido(
                    "Los datos de la visita son obligatorios.",
                    "Ingresa el precio de la visita.",
                    "Selecciona una fecha de pago válida.");
            }

            string errorNombre = ValidarNombre(visita.Nombre, out string nombreLimpio);
            string errorPrecio = ValidarPrecioDecimal(visita.Precio, out decimal precioValidado);
            string errorFecha = ValidarFecha(visita.Fecha, false, out DateTime fechaValidada);

            if (errorNombre != null || errorPrecio != null || errorFecha != null)
            {
                return VisitasValidacionResultado.Invalido(errorNombre, errorPrecio, errorFecha);
            }

            Visitas_agregar visitaNormalizada = new Visitas_agregar
            {
                id = visita.id,
                Nombre = nombreLimpio,
                Precio = precioValidado,
                Fecha = fechaValidada
            };

            return VisitasValidacionResultado.Valido(visitaNormalizada, FormatearPrecioConMoneda(precioValidado));
        }

        public static string FormatearPrecio(decimal precio)
        {
            return precio.ToString("C2", _culturaGimnasio);
        }

        public static string FormatearPrecioConMoneda(decimal precio)
        {
            return string.Format(_culturaGimnasio, "{0:C2} {1}", precio, CodigoMoneda);
        }

        public static string FormatearFecha(DateTime fecha)
        {
            return fecha.ToString(FormatoFecha, _culturaGimnasio);
        }

        private static string ValidarNombre(string nombreTexto, out string nombreLimpio)
        {
            nombreLimpio = null;

            if (string.IsNullOrWhiteSpace(nombreTexto))
            {
                return "Ingresa el nombre del visitante.";
            }

            string limpio = nombreTexto.Trim();
            if (limpio.Length > NombreLongitudMaxima)
            {
                return "El nombre no puede superar " + NombreLongitudMaxima + " caracteres.";
            }

            nombreLimpio = limpio;
            return null;
        }

        private static string ValidarPrecioDecimal(decimal precio, out decimal precioValidado)
        {
            precioValidado = 0m;

            if (precio < 0m)
            {
                return "El precio no puede ser negativo.";
            }

            if (precio > PrecioMaximo)
            {
                return "El precio excede el límite permitido (" + FormatearPrecioConMoneda(PrecioMaximo) + ").";
            }

            if (decimal.Round(precio, 2) != precio)
            {
                return "El precio debe tener como máximo 2 decimales (ej. 50.00).";
            }

            precioValidado = decimal.Round(precio, 2);
            return null;
        }

        private static string ValidarFecha(DateTime? fechaSeleccionada, bool fechaTextoInvalido, out DateTime fechaValidada)
        {
            fechaValidada = DateTime.MinValue;

            if (fechaTextoInvalido)
            {
                return "La fecha ingresada no es válida. Usa el formato " + FormatoFecha + ".";
            }

            if (!fechaSeleccionada.HasValue)
            {
                return "Selecciona una fecha de pago válida.";
            }

            if (fechaSeleccionada.Value < FechaMinimaSql)
            {
                return "La fecha debe ser igual o posterior al " + FormatearFecha(FechaMinimaSql) + ".";
            }

            fechaValidada = fechaSeleccionada.Value;
            return null;
        }
    }

    /// <summary>
    /// Resultado de ejecutar el flujo completo de cobro de visita: validación previa,
    /// persistencia y emisión de confirmación únicamente tras persistir con éxito.
    /// </summary>
    public sealed class VisitasCobroResultado
    {
        public bool Exito { get; }
        public bool PersistenciaEjecutada { get; }
        public bool ConservarFormulario { get; }
        public VisitasValidacionResultado Validacion { get; }
        public string ErrorPersistencia { get; }
        public string MensajeConfirmacion { get; }
        public Visitas_agregar VisitaRegistrada { get; }

        private VisitasCobroResultado(
            bool exito,
            bool persistenciaEjecutada,
            bool conservarFormulario,
            VisitasValidacionResultado validacion,
            string errorPersistencia,
            string mensajeConfirmacion,
            Visitas_agregar visitaRegistrada)
        {
            Exito = exito;
            PersistenciaEjecutada = persistenciaEjecutada;
            ConservarFormulario = conservarFormulario;
            Validacion = validacion;
            ErrorPersistencia = errorPersistencia;
            MensajeConfirmacion = mensajeConfirmacion;
            VisitaRegistrada = visitaRegistrada;
        }

        public static VisitasCobroResultado FalloValidacion(VisitasValidacionResultado validacion)
        {
            return new VisitasCobroResultado(false, false, true, validacion, null, null, null);
        }

        public static VisitasCobroResultado FalloPersistencia(VisitasValidacionResultado validacion, string errorPersistencia)
        {
            return new VisitasCobroResultado(false, false, true, validacion, errorPersistencia, null, null);
        }

        public static VisitasCobroResultado ExitoPersistencia(
            VisitasValidacionResultado validacion,
            Visitas_agregar visitaRegistrada,
            string mensajeConfirmacion)
        {
            return new VisitasCobroResultado(true, true, false, validacion, null, mensajeConfirmacion, visitaRegistrada);
        }
    }

    /// <summary>
    /// Orquesta la validación del formulario de visitas y su persistencia sin acoplamiento a WPF.
    /// Garantiza que ningún dato inválido toque SQL, que un fallo de escritura conserve el formulario
    /// y que la confirmación se genere exclusivamente después de persistir.
    /// </summary>
    public sealed class VisitasCobroServicio
    {
        private readonly IRepositorioVisitas _repositorio;

        public VisitasCobroServicio(IRepositorioVisitas repositorio)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            _repositorio = repositorio;
        }

        public VisitasCobroResultado RegistrarCobro(
            string nombreTexto,
            string precioTexto,
            DateTime? fechaSeleccionada,
            bool fechaTextoInvalido = false)
        {
            OperadorAutenticado operador;
            try
            {
                operador = Autorizacion.Exigir(
                    PermisoOperacion.CobrarVisita,
                    "Cobrar visita");
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (Exception ex)
            {
                VisitasValidacionResultado validacionPrevia = VisitasValidador.ValidarFormulario(
                    nombreTexto,
                    precioTexto,
                    fechaSeleccionada,
                    fechaTextoInvalido);
                string mensajeError = "No se pudo verificar los permisos del operador en SQL Server. " +
                    "Los datos del formulario se conservaron para revisión. Detalle: " + ex.Message;
                return VisitasCobroResultado.FalloPersistencia(validacionPrevia, mensajeError);
            }

            VisitasValidacionResultado validacion = VisitasValidador.ValidarFormulario(
                nombreTexto,
                precioTexto,
                fechaSeleccionada,
                fechaTextoInvalido);

            if (!validacion.EsValido)
            {
                return VisitasCobroResultado.FalloValidacion(validacion);
            }

            Visitas_agregar visita = validacion.VisitaValidada;

            try
            {
                _repositorio.InsertarVisita(visita);
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (FechaCobroNoPermitidaException)
            {
                throw;
            }
            catch (Exception ex)
            {
                string mensajeError = "No se pudo guardar la visita en SQL Server. " +
                    "Los datos del formulario se conservaron para revisión. Detalle: " + ex.Message;
                return VisitasCobroResultado.FalloPersistencia(validacion, mensajeError);
            }

            if (!(_repositorio is Visitas_conexion) && Auditoria.TieneRepositorioPersonalizado)
            {
                string detalle = string.Format(
                    CultureInfo.InvariantCulture,
                    "Monto={0:0.00} MXN; Fecha={1:yyyy-MM-dd}",
                    visita.Precio,
                    visita.Fecha.Value);

                Auditoria.RegistrarInterno(
                    CategoriaAuditoria.Cobro,
                    OperacionAuditoria.CobroVisita,
                    entidad: "Visita",
                    entidadId: visita.id > 0 ? (long?)visita.id : null,
                    motivo: null,
                    detalle: detalle,
                    resultado: ResultadoAuditoria.Exitoso,
                    operadorExplicito: operador);
            }

            string confirmacion = string.Format(
                VisitasValidador.CulturaGimnasio,
                "Visita registrada correctamente: {0} · {1} · {2}.",
                visita.Nombre,
                VisitasValidador.FormatearPrecioConMoneda(visita.Precio),
                FechaCobro.FormatearFechaOHora(visita.Fecha.Value, VisitasValidador.CulturaGimnasio));

            return VisitasCobroResultado.ExitoPersistencia(validacion, visita, confirmacion);
        }
    }
}
