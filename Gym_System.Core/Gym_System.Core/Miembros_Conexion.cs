using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Text;

namespace Gym_System.Core
{
    /// <summary>
    /// Reglas deterministas para generar, normalizar y validar referencias únicas de cobro
    /// e importes compatibles con DECIMAL(10,2).
    /// </summary>
    public static class CobroReferencia
    {
        public const int LongitudMaxima = 64;
        /// <summary>0.00 es válido: es el cobro de un plan de cortesía. Un importe negativo no es un cobro (#78).</summary>
        public const decimal MontoMinimo = 0m;
        public const decimal MontoMaximo = 99999999.99m;

        public static string GenerarNueva()
        {
            return Guid.NewGuid().ToString("D").ToLowerInvariant();
        }

        public static string Normalizar(string referenciaOperacion)
        {
            if (string.IsNullOrWhiteSpace(referenciaOperacion))
            {
                throw new ArgumentException(
                    "La referencia única de operación es obligatoria y no puede estar vacía.",
                    nameof(referenciaOperacion));
            }

            string limpia = referenciaOperacion.Trim();

            for (int i = 0; i < limpia.Length; i++)
            {
                if (char.IsControl(limpia[i]))
                {
                    throw new ArgumentException(
                        "La referencia única de operación no puede contener caracteres de control.",
                        nameof(referenciaOperacion));
                }
            }

            Guid guid;
            if (Guid.TryParse(limpia, out guid))
            {
                return guid.ToString("D").ToLowerInvariant();
            }

            if (limpia.Length > LongitudMaxima)
            {
                throw new ArgumentException(
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "La referencia única de operación no puede superar {0} caracteres (recibidos: {1}).",
                        LongitudMaxima,
                        limpia.Length),
                    nameof(referenciaOperacion));
            }

            return limpia;
        }

        /// <summary>Importe de un cargo NUEVO: dentro de DECIMAL(10,2) y no negativo (#78).</summary>
        public static void ValidarMonto(decimal monto)
        {
            ValidarFormatoMonto(monto);

            if (monto < MontoMinimo)
            {
                throw new ArgumentException(
                    "El importe del cobro no puede ser negativo. Usa 0.00 para una cortesía.",
                    nameof(monto));
            }
        }

        /// <summary>
        /// Solo el formato DECIMAL(10,2). Una solicitud puede ser el reintento de un pago negativo anterior a la migración 012, que
        /// debe recuperarse por su referencia; el signo se comprueba con <see cref="ValidarMonto"/> al crear un cargo nuevo.
        /// </summary>
        internal static void ValidarFormatoMonto(decimal monto)
        {
            if (monto < -MontoMaximo || monto > MontoMaximo)
            {
                throw new ArgumentException(
                    "El importe del cobro está fuera del rango permitido para DECIMAL(10,2) (máximo 99999999.99).",
                    nameof(monto));
            }

            if (decimal.Round(monto, 2) != monto)
            {
                throw new ArgumentException(
                    "El importe del cobro debe tener como máximo 2 decimales (DECIMAL(10,2)).",
                    nameof(monto));
            }
        }
    }

    /// <summary>
    /// Evento COBRO_PLAN leído de dbo.AuditoriaOperaciones para un pago concreto.
    /// </summary>
    public sealed class EventoCobroPlanAuditado
    {
        public EventoCobroPlanAuditado(string resultado, string detalle)
        {
            Resultado = resultado;
            Detalle = detalle;
        }

        public string Resultado { get; private set; }

        public string Detalle { get; private set; }
    }

    /// <summary>
    /// Regla pura (sin SQL) que decide si la auditoría COBRO_PLAN de un pago huérfano
    /// (Pagos.IdMiembro NULL tras la baja del socio) demuestra que pertenecía al socio solicitado.
    /// Falla cerrada (#35): la aplicación solo escribe un único evento COBRO_PLAN EXITOSO por pago,
    /// dentro de la misma transacción que el pago. Cualquier otra cosa (ningún evento, varios, uno con
    /// resultado ERROR o DENEGADO, otro socio u otra referencia) se trata como contradicción y no
    /// otorga la titularidad, ni siquiera al socio que coincide.
    /// </summary>
    public static class CobroAuditoriaTitularidad
    {
        public static bool EsTitularVerificado(
            IList<EventoCobroPlanAuditado> eventosDelPago,
            long idMiembroSolicitado,
            string referenciaPago)
        {
            if (eventosDelPago == null || eventosDelPago.Count != 1 || idMiembroSolicitado <= 0 || string.IsNullOrWhiteSpace(referenciaPago))
            {
                return false;
            }

            EventoCobroPlanAuditado evento = eventosDelPago[0];
            if (evento == null ||
                !string.Equals(evento.Resultado, ResultadoAuditoria.Exitoso, StringComparison.Ordinal) ||
                string.IsNullOrEmpty(evento.Detalle))
            {
                return false;
            }

            string detalle = evento.Detalle;
            string prefijoSocio = string.Format(CultureInfo.InvariantCulture, "SocioId={0};", idMiembroSolicitado);
            if (!detalle.StartsWith(prefijoSocio, StringComparison.Ordinal))
            {
                return false;
            }

            // El detalle se guarda con los espacios colapsados, mientras que dbo.Pagos conserva la referencia tal
            // cual (CobroReferencia.Normalizar admite espacios internos repetidos). Se compara la forma canónica,
            // la misma regla que dbo.fn_ReferenciaCobro_Canonica en usp_ReferenciaCobro_Emitir/Anular. Si la
            // auditoría omitió parte de la referencia por parecer un secreto, no prueba nada: falla cerrado en ambos.
            string referenciaCanonica = AuditoriaSanitizador.ColapsarEspacios(referenciaPago);
            if (referenciaCanonica.Length == 0)
            {
                return false;
            }

            string segmentoReferencia = "; Ref=" + referenciaCanonica;

            int indice = detalle.IndexOf(segmentoReferencia, StringComparison.Ordinal);
            while (indice >= 0)
            {
                int fin = indice + segmentoReferencia.Length;
                if (fin == detalle.Length || detalle[fin] == ';')
                {
                    return true;
                }

                indice = detalle.IndexOf(segmentoReferencia, indice + 1, StringComparison.Ordinal);
            }

            return false;
        }
    }

    /// <summary>
    /// Excepción lanzada cuando se intenta reutilizar una ReferenciaOperacion existente
    /// con un socio, plan o importe distinto al pago ya persistido.
    /// </summary>
    public sealed class ConflictoReferenciaOperacionException : InvalidOperationException
    {
        public string ReferenciaOperacion { get; }

        public ConflictoReferenciaOperacionException(string referenciaOperacion, string message)
            : base(message)
        {
            ReferenciaOperacion = referenciaOperacion;
        }
    }

    /// <summary>
    /// La referencia de operación fue anulada definitivamente en el servidor (dbo.ReferenciasCobroAnuladas):
    /// ningún cobro puede registrarse ya con ella. Para cobrar hay que preparar un resumen nuevo.
    /// </summary>
    public sealed class ReferenciaCobroAnuladaException : InvalidOperationException
    {
        public string ReferenciaOperacion { get; }

        public ReferenciaCobroAnuladaException(string referenciaOperacion, string message)
            : base(message)
        {
            ReferenciaOperacion = referenciaOperacion;
        }
    }

    public enum EstadoAnulacionReferencia
    {
        /// <summary>La referencia quedó anulada en esta operación.</summary>
        Anulada,
        /// <summary>La referencia ya estaba anulada para este socio (operación idempotente).</summary>
        YaAnulada,
        /// <summary>El cobro con esa referencia ya existe: la anulación no procede y se devuelve el pago.</summary>
        YaRegistrado
    }

    /// <summary>
    /// Resultado de anular en el servidor la referencia de un cobro pendiente sin resolver.
    /// </summary>
    public sealed class ResultadoAnulacionReferencia
    {
        public EstadoAnulacionReferencia Estado { get; private set; }
        public string ReferenciaOperacion { get; private set; }
        public long? IdAnulacion { get; private set; }
        public PagoRegistrado PagoExistente { get; private set; }

        public bool LiberaReferencia
        {
            get { return Estado == EstadoAnulacionReferencia.Anulada || Estado == EstadoAnulacionReferencia.YaAnulada; }
        }

        public ComprobanteInterno Comprobante
        {
            get { return PagoExistente != null ? ComprobanteInterno.DesdePagoRegistrado(PagoExistente) : null; }
        }

        internal static ResultadoAnulacionReferencia Crear(EstadoAnulacionReferencia estado, string referencia, long? idAnulacion, PagoRegistrado pago)
        {
            return new ResultadoAnulacionReferencia
            {
                Estado = estado,
                ReferenciaOperacion = referencia,
                IdAnulacion = idAnulacion,
                PagoExistente = pago
            };
        }
    }

    /// <summary>
    /// Formato determinista y parseo del folio legible único de comprobante interno (ej. COMP-000001),
    /// alineado con la columna calculada persistida dbo.Pagos.FolioComprobante.
    /// </summary>
    public static class FolioComprobante
    {
        public const string Prefijo = "COMP-";

        public static string Formatear(long idPago)
        {
            if (idPago <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idPago), "El identificador de pago debe ser mayor a cero para generar su folio.");
            }

            return Prefijo + idPago.ToString("D6", CultureInfo.InvariantCulture);
        }

        public static bool TryExtraerIdPago(string folio, out long idPago)
        {
            idPago = 0L;
            if (string.IsNullOrWhiteSpace(folio))
            {
                return false;
            }

            string limpio = folio.Trim();
            if (!limpio.StartsWith(Prefijo, StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }

            string parteNumerica = limpio.Substring(Prefijo.Length);
            if (string.IsNullOrWhiteSpace(parteNumerica))
            {
                return false;
            }

            long parsed;
            if (!long.TryParse(parteNumerica, NumberStyles.None, CultureInfo.InvariantCulture, out parsed) || parsed <= 0)
            {
                return false;
            }

            idPago = parsed;
            return true;
        }
    }

    /// <summary>
    /// Catálogo configurable de medios de pago permitidos al cobrar membresías.
    /// Lista por defecto: Efectivo, Tarjeta, Transferencia (configurable mediante App.config: MediosPagoPermitidos).
    /// </summary>
    public static class MedioPagoCatalogo
    {
        public const string AppSettingKey = "MediosPagoPermitidos";
        public const int LongitudMaxima = 40;

        private static readonly string[] OpcionesPorDefecto = new[]
        {
            "Efectivo",
            "Tarjeta",
            "Transferencia"
        };

        private static readonly object _sync = new object();
        private static IReadOnlyList<string> _opcionesPersonalizadas;

        public static IReadOnlyList<string> ObtenerOpcionesPorDefecto()
        {
            return new ReadOnlyCollection<string>(new List<string>(OpcionesPorDefecto));
        }

        public static IReadOnlyList<string> ObtenerOpciones()
        {
            lock (_sync)
            {
                if (_opcionesPersonalizadas != null && _opcionesPersonalizadas.Count > 0)
                {
                    return _opcionesPersonalizadas;
                }
            }

            string valorConfig = null;
            try
            {
                valorConfig = ConfigurationManager.AppSettings[AppSettingKey];
            }
            catch
            {
                valorConfig = null;
            }

            IReadOnlyList<string> parseadas = ParsearLista(valorConfig);
            return parseadas.Count > 0 ? parseadas : ObtenerOpcionesPorDefecto();
        }

        public static IReadOnlyList<string> ParsearLista(string valorConfigurado)
        {
            List<string> resultado = new List<string>();
            if (string.IsNullOrWhiteSpace(valorConfigurado))
            {
                return new ReadOnlyCollection<string>(resultado);
            }

            HashSet<string> vistos = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            string[] partes = valorConfigurado.Split(new[] { ',', ';' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < partes.Length; i++)
            {
                string limpio = partes[i] != null ? partes[i].Trim() : string.Empty;
                if (limpio.Length == 0 || limpio.Length > LongitudMaxima)
                {
                    continue;
                }

                bool tieneControl = false;
                for (int j = 0; j < limpio.Length; j++)
                {
                    if (char.IsControl(limpio[j]))
                    {
                        tieneControl = true;
                        break;
                    }
                }

                if (tieneControl)
                {
                    continue;
                }

                if (vistos.Add(limpio))
                {
                    resultado.Add(limpio);
                }
            }

            return new ReadOnlyCollection<string>(resultado);
        }

        public static void ConfigurarOpcionesPersonalizadas(IEnumerable<string> opciones)
        {
            if (opciones == null)
            {
                throw new ArgumentNullException(nameof(opciones));
            }

            List<string> lista = new List<string>();
            HashSet<string> vistos = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string opcion in opciones)
            {
                if (string.IsNullOrWhiteSpace(opcion))
                {
                    continue;
                }

                string limpia = opcion.Trim();
                if (limpia.Length > LongitudMaxima)
                {
                    throw new ArgumentException(
                        string.Format(CultureInfo.InvariantCulture, "El medio de pago '{0}' supera {1} caracteres.", limpia, LongitudMaxima),
                        nameof(opciones));
                }

                for (int i = 0; i < limpia.Length; i++)
                {
                    if (char.IsControl(limpia[i]))
                    {
                        throw new ArgumentException("Los medios de pago no pueden contener caracteres de control.", nameof(opciones));
                    }
                }

                if (vistos.Add(limpia))
                {
                    lista.Add(limpia);
                }
            }

            if (lista.Count == 0)
            {
                throw new ArgumentException("Debe configurarse al menos un medio de pago válido.", nameof(opciones));
            }

            lock (_sync)
            {
                _opcionesPersonalizadas = new ReadOnlyCollection<string>(lista);
            }
        }

        public static void RestablecerPorDefecto()
        {
            lock (_sync)
            {
                _opcionesPersonalizadas = null;
            }
        }

        public static bool EsValido(string medioPago)
        {
            string normalizado;
            return TryNormalizar(medioPago, out normalizado);
        }

        public static bool TryNormalizar(string medioPago, out string medioNormalizado)
        {
            medioNormalizado = null;
            if (string.IsNullOrWhiteSpace(medioPago))
            {
                return false;
            }

            string limpio = medioPago.Trim();
            if (limpio.Length > LongitudMaxima)
            {
                return false;
            }

            for (int i = 0; i < limpio.Length; i++)
            {
                if (char.IsControl(limpio[i]))
                {
                    return false;
                }
            }

            IReadOnlyList<string> opciones = ObtenerOpciones();
            for (int i = 0; i < opciones.Count; i++)
            {
                if (string.Equals(opciones[i], limpio, StringComparison.OrdinalIgnoreCase))
                {
                    medioNormalizado = opciones[i];
                    return true;
                }
            }

            return false;
        }

        public static string NormalizarYValidar(string medioPago)
        {
            string normalizado;
            if (TryNormalizar(medioPago, out normalizado))
            {
                return normalizado;
            }

            IReadOnlyList<string> opciones = ObtenerOpciones();
            string listaTexto = string.Join(", ", opciones);
            if (string.IsNullOrWhiteSpace(medioPago))
            {
                throw new ArgumentException(
                    "El medio de pago es obligatorio. Opciones permitidas: " + listaTexto + ".",
                    nameof(medioPago));
            }

            throw new ArgumentException(
                string.Format(
                    CultureInfo.InvariantCulture,
                    "El medio de pago '{0}' no está permitido. Opciones permitidas: {1}.",
                    medioPago.Trim(),
                    listaTexto),
                nameof(medioPago));
        }
    }

    /// <summary>
    /// Instantánea del plan y vigencia mostrados en el resumen previo a confirmar.
    /// El servidor la compara dentro de la transacción de cobro para impedir cobrar
    /// con datos distintos de los mostrados al operador.
    /// </summary>
    public sealed class InstantaneaPlanMostrado
    {
        public string NombrePlan { get; }
        public decimal PrecioPlan { get; }
        public int DuracionPlan { get; }
        public string UnidadDuracion { get; }
        public DateTime? NuevaVigenciaInicio { get; }
        public DateTime? NuevaVigenciaFin { get; }

        /// <summary>Periodos que se cobran juntos. Es la única fuente del número de periodos de una solicitud de cobro.</summary>
        public int Periodos { get; }

        /// <summary>Importe de la operación completa: precio × periodos.</summary>
        public decimal Total
        {
            get { return PrecioPlan * Periodos; }
        }

        public InstantaneaPlanMostrado(
            string nombrePlan,
            decimal precioPlan,
            int duracionPlan,
            string unidadDuracion,
            DateTime? nuevaVigenciaInicio = null,
            DateTime? nuevaVigenciaFin = null,
            int periodos = PeriodosCobro.PorDefecto)
        {
            if (string.IsNullOrWhiteSpace(nombrePlan))
            {
                throw new ArgumentException("El nombre del plan mostrado es obligatorio.", nameof(nombrePlan));
            }

            PeriodosCobro.Validar(periodos);
            CobroReferencia.ValidarFormatoMonto(precioPlan);
            CobroReferencia.ValidarFormatoMonto(precioPlan * periodos);

            if (duracionPlan <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(duracionPlan), "La duración del plan mostrado debe ser mayor a cero.");
            }

            if (string.IsNullOrWhiteSpace(unidadDuracion))
            {
                throw new ArgumentException("La unidad de duración del plan mostrado es obligatoria.", nameof(unidadDuracion));
            }

            NombrePlan = nombrePlan.Trim();
            PrecioPlan = precioPlan;
            DuracionPlan = duracionPlan;
            UnidadDuracion = unidadDuracion.Trim();
            NuevaVigenciaInicio = nuevaVigenciaInicio;
            NuevaVigenciaFin = nuevaVigenciaFin;
            Periodos = periodos;
        }
    }

    /// <summary>
    /// Resumen previo al cobro calculado con la misma lógica del servidor (VigenciaCalculador).
    /// Muestra socio, plan, monto, fecha y nueva vigencia antes de confirmar.
    /// </summary>
    public sealed class ResumenCobro
    {
        public long IdMiembro { get; }
        public string NombreSocio { get; }
        public long IdMembresia { get; }
        public string NombrePlan { get; }
        public decimal PrecioPlan { get; }
        public int DuracionPlan { get; }
        public string UnidadDuracion { get; }
        public DateTime FechaPago { get; }
        public DateTime? VigenciaInicioActual { get; }
        public DateTime? VigenciaFinActual { get; }
        public DateTime NuevaVigenciaInicio { get; }
        public DateTime NuevaVigenciaFin { get; }
        public bool EsRenovacionAnticipada { get; }
        public int Periodos { get; }

        /// <summary>Importe de la operación completa: precio × periodos.</summary>
        public decimal Monto
        {
            get { return PrecioPlan * Periodos; }
        }

        public string Concepto
        {
            get
            {
                return ComprobanteInterno.ConstruirConcepto(NombrePlan, DuracionPlan, UnidadDuracion, Periodos);
            }
        }

        public ResumenCobro(
            long idMiembro,
            string nombreSocio,
            long idMembresia,
            string nombrePlan,
            decimal precioPlan,
            int duracionPlan,
            string unidadDuracion,
            DateTime fechaPago,
            DateTime? vigenciaInicioActual,
            DateTime? vigenciaFinActual,
            DateTime nuevaVigenciaInicio,
            DateTime nuevaVigenciaFin,
            int periodos = PeriodosCobro.PorDefecto)
        {
            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El socio debe ser mayor a cero.");
            }

            if (idMembresia <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMembresia), "El plan debe ser mayor a cero.");
            }

            if (duracionPlan <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(duracionPlan), "La duración del plan debe ser mayor a cero.");
            }

            PeriodosCobro.Validar(periodos);
            CobroReferencia.ValidarMonto(precioPlan);
            CobroReferencia.ValidarMonto(precioPlan * periodos);

            IdMiembro = idMiembro;
            NombreSocio = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + idMiembro : nombreSocio.Trim();
            IdMembresia = idMembresia;
            NombrePlan = string.IsNullOrWhiteSpace(nombrePlan) ? "Plan #" + idMembresia : nombrePlan.Trim();
            PrecioPlan = precioPlan;
            DuracionPlan = duracionPlan;
            UnidadDuracion = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
            FechaPago = fechaPago;
            VigenciaInicioActual = vigenciaInicioActual;
            VigenciaFinActual = vigenciaFinActual;
            NuevaVigenciaInicio = nuevaVigenciaInicio;
            NuevaVigenciaFin = nuevaVigenciaFin;
            EsRenovacionAnticipada = vigenciaFinActual.HasValue && vigenciaFinActual.Value > fechaPago;
            Periodos = periodos;
        }

        public InstantaneaPlanMostrado CrearInstantaneaPlan()
        {
            return new InstantaneaPlanMostrado(
                NombrePlan,
                PrecioPlan,
                DuracionPlan,
                UnidadDuracion,
                NuevaVigenciaInicio,
                NuevaVigenciaFin,
                Periodos);
        }
    }

    /// <summary>
    /// Excepción lanzada por el servidor cuando el plan (precio, duración, nombre o estado activo)
    /// o la vigencia resultante cambiaron entre mostrar el resumen y confirmar el cobro.
    /// Ningún cobro se persiste; la UI debe informar y pedir reconfirmar.
    /// </summary>
    public sealed class PlanModificadoDuranteCobroException : InvalidOperationException
    {
        public long IdMembresia { get; }
        public string MotivoCambio { get; }
        public ResumenCobro ResumenActualizado { get; }

        public PlanModificadoDuranteCobroException(
            long idMembresia,
            string motivoCambio,
            ResumenCobro resumenActualizado)
            : base(motivoCambio)
        {
            IdMembresia = idMembresia;
            MotivoCambio = motivoCambio ?? "El plan cambió durante el cobro.";
            ResumenActualizado = resumenActualizado;
        }
    }

    /// <summary>
    /// Comprobante interno (no fiscal) derivado de un pago persistido en dbo.Pagos.
    /// Se puede consultar y reimprimir sin generar nuevos cargos.
    /// </summary>
    public sealed class ComprobanteInterno
    {
        public const string LeyendaNoFiscal = "Comprobante interno (no fiscal) — Sin validez tributaria";
        public const string MedioPagoNoEspecificado = "No especificado";
        public const string OperadorNoRegistrado = "No registrado";

        public long IdPago { get; set; }
        public string Folio { get; set; }
        public string ReferenciaOperacion { get; set; }
        public long? IdMiembro { get; set; }
        public string NombreSocio { get; set; }
        public long IdMembresia { get; set; }
        public string NombrePlan { get; set; }
        public int? DuracionPlan { get; set; }
        public string UnidadDuracion { get; set; }
        public string Concepto { get; set; }
        public DateTime Fecha { get; set; }
        public decimal Monto { get; set; }
        /// <summary>Periodos cobrados en la operación; <see cref="Monto"/> es el total de todos ellos.</summary>
        public int Periodos { get; set; } = PeriodosCobro.PorDefecto;
        public decimal? PrecioPorPeriodo { get; set; }
        public string MedioPago { get; set; }
        public long? OperadorId { get; set; }
        public string OperadorUsuario { get; set; }
        public string OperadorNombre { get; set; }
        public DateTime? VigenciaInicio { get; set; }
        public DateTime? VigenciaFin { get; set; }
        public bool Devuelto { get; set; }
        public DateTime? DevueltoEl { get; set; }
        public string FolioDevolucion { get; set; }
        public string MotivoDevolucion { get; set; }
        public string DevueltoPor { get; set; }

        public bool EsComprobanteFiscal
        {
            get { return false; }
        }

        /// <summary>Fecha del cobro con hora real (dd/MM/yyyy HH:mm) o solo fecha si no tiene hora (#135).</summary>
        public string FechaVisible
        {
            get { return FechaCobro.FormatearFechaOHora(Fecha, CultureInfo.CurrentCulture); }
        }

        public string MedioPagoVisible
        {
            get { return string.IsNullOrWhiteSpace(MedioPago) ? MedioPagoNoEspecificado : MedioPago; }
        }

        public string OperadorVisible
        {
            get
            {
                if (!string.IsNullOrWhiteSpace(OperadorNombre) && !string.IsNullOrWhiteSpace(OperadorUsuario))
                {
                    return string.Equals(OperadorNombre, OperadorUsuario, StringComparison.OrdinalIgnoreCase)
                        ? OperadorNombre
                        : OperadorNombre + " (" + OperadorUsuario + ")";
                }

                if (!string.IsNullOrWhiteSpace(OperadorNombre))
                {
                    return OperadorNombre;
                }

                if (!string.IsNullOrWhiteSpace(OperadorUsuario))
                {
                    return OperadorUsuario;
                }

                return OperadorNoRegistrado;
            }
        }

        public string VigenciaVisible
        {
            get
            {
                if (VigenciaInicio.HasValue && VigenciaFin.HasValue)
                {
                    return string.Format(
                        CultureInfo.InvariantCulture,
                        "{0:dd/MM/yyyy} al {1:dd/MM/yyyy}",
                        VigenciaInicio.Value,
                        VigenciaFin.Value);
                }

                if (VigenciaFin.HasValue)
                {
                    return string.Format(CultureInfo.InvariantCulture, "Hasta {0:dd/MM/yyyy}", VigenciaFin.Value);
                }

                return "No registrada";
            }
        }

        public static string ConstruirConcepto(string nombrePlan, int? duracion, string unidadDuracion, int periodos = PeriodosCobro.PorDefecto)
        {
            string sufijoPeriodos = periodos > 1 ? string.Format(CultureInfo.InvariantCulture, " × {0} periodos", periodos) : string.Empty;
            string planLimpio = string.IsNullOrWhiteSpace(nombrePlan) ? "Sin Membresía" : nombrePlan.Trim();
            if (duracion.HasValue && duracion.Value > 0 && !string.IsNullOrWhiteSpace(unidadDuracion))
            {
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "Membresía {0} ({1} {2})",
                    planLimpio,
                    duracion.Value,
                    unidadDuracion.Trim()) + sufijoPeriodos;
            }

            return "Membresía " + planLimpio + sufijoPeriodos;
        }

        public static ComprobanteInterno DesdePagoRegistrado(
            PagoRegistrado pago,
            DateTime? vigenciaInicio = null,
            DateTime? vigenciaFin = null)
        {
            if (pago == null)
            {
                return null;
            }

            // El folio/comprobante solo existe para pagos con medio de pago registrado.
            bool tieneMedioPago = !string.IsNullOrWhiteSpace(pago.MedioPago);
            string folio = !string.IsNullOrWhiteSpace(pago.FolioComprobante)
                ? pago.FolioComprobante
                : (tieneMedioPago && pago.Id > 0 ? FolioComprobante.Formatear(pago.Id) : null);

            if (string.IsNullOrWhiteSpace(folio))
            {
                return null;
            }

            string nombreSocio = !string.IsNullOrWhiteSpace(pago.NombreSocioHistorico)
                ? pago.NombreSocioHistorico
                : (pago.IdMiembro.HasValue ? "Socio #" + pago.IdMiembro.Value : "Socio desconocido");

            string nombrePlan = !string.IsNullOrWhiteSpace(pago.NombrePlanHistorico)
                ? pago.NombrePlanHistorico
                : "Plan #" + pago.IdMembresia;

            DateTime? inicioEfectivo = pago.VigenciaInicioHistorico ?? vigenciaInicio;
            DateTime? finEfectivo = pago.VigenciaFinHistorico ?? vigenciaFin;

            return new ComprobanteInterno
            {
                IdPago = pago.Id,
                Folio = folio,
                ReferenciaOperacion = pago.ReferenciaOperacion,
                IdMiembro = pago.IdMiembro,
                NombreSocio = nombreSocio,
                IdMembresia = pago.IdMembresia,
                NombrePlan = nombrePlan,
                DuracionPlan = pago.DuracionPlanHistorico,
                UnidadDuracion = pago.UnidadDuracionHistorico,
                Concepto = ConstruirConcepto(nombrePlan, pago.DuracionPlanHistorico, pago.UnidadDuracionHistorico, pago.Periodos),
                Fecha = pago.Fecha,
                Monto = pago.Monto,
                Periodos = pago.Periodos,
                PrecioPorPeriodo = pago.PrecioPlanHistorico,
                MedioPago = pago.MedioPago,
                OperadorId = pago.OperadorId,
                OperadorUsuario = pago.OperadorUsuario,
                OperadorNombre = pago.OperadorNombreHistorico,
                VigenciaInicio = inicioEfectivo,
                VigenciaFin = finEfectivo
            };
        }
    }

    /// <summary>
    /// Estados observables de la interfaz de cobro durante preparación, confirmación y guardado.
    /// </summary>
    public enum EstadoInterfazCobro
    {
        Seleccion = 0,
        Resumen = 1,
        EnCurso = 2,
        Confirmado = 3,
        ResultadoIncierto = 4
    }

    /// <summary>
    /// Referencia de cobro emitida para un socio que no terminó en pago ni en anulación (#107). El servidor solo guarda
    /// quién la emitió y cuándo, no el plan, los periodos, el importe ni el medio: desde otro proceso no se puede retomar, solo anular.
    /// </summary>
    public sealed class ReferenciaSinResolver
    {
        public string ReferenciaOperacion { get; set; }
        public DateTime EmitidaUtc { get; set; }
        public string OperadorUsuario { get; set; }

        /// <summary>Se emitió hace menos de <see cref="AvisoCobroPrevio.MinutosEsperaReferencia"/>: otro puesto puede estar cobrando con ella.</summary>
        public bool PuedeEstarEnCurso { get; set; }
    }

    /// <summary>
    /// Lo que ya consta en el servidor y podría ser el mismo cobro que se va a registrar (#107): por ejemplo, SQL Server lo
    /// confirmó y la aplicación se cerró antes de recibir la respuesta. Solo avisa: el operador decide si es otro cobro.
    /// </summary>
    public sealed class AvisoCobroPrevio
    {
        /// <summary>
        /// Horas hacia atrás que se consideran sospechosas, contadas desde que se hizo el cobro y no desde su fecha de pago.
        /// Cubre el resto del turno y la noche (cierre a las 22:00 y apertura a las 6:00) y queda por debajo de la renovación
        /// corriente más frecuente posible, la de un plan de un día, que se repite cada 24 horas.
        /// </summary>
        public const int HorasVentana = 12;

        /// <summary>
        /// Minutos que se protege de la anulación una referencia que no es de este programa. Se emite al confirmar, con el dinero ya
        /// recibido: cubre los tiempos de espera de la conexión y del cobro (15 y 30 s por paso) y que ese puesto verifique y reintente.
        /// </summary>
        public const int MinutosEsperaReferencia = 5;

        public IReadOnlyList<PagoRegistrado> Cobros { get; }
        public IReadOnlyList<ReferenciaSinResolver> Referencias { get; }

        /// <summary>
        /// Qué quedó anulado y qué no cuando la revisión se cortó a medias; null si el aviso es el que devolvió el servidor. Mientras no
        /// sea null los datos pueden no estar al día: solo se puede volver a comprobar (#120).
        /// </summary>
        public string RevisionIncompleta { get; }

        public AvisoCobroPrevio(IEnumerable<PagoRegistrado> cobros, IEnumerable<ReferenciaSinResolver> referencias, string revisionIncompleta = null)
        {
            RevisionIncompleta = revisionIncompleta;
            Cobros = new List<PagoRegistrado>(cobros ?? new PagoRegistrado[0]);
            Referencias = new List<ReferenciaSinResolver>(referencias ?? new ReferenciaSinResolver[0]);
        }

        public bool HayCobroEnCurso
        {
            get
            {
                foreach (ReferenciaSinResolver referencia in Referencias)
                {
                    if (referencia.PuedeEstarEnCurso)
                    {
                        return true;
                    }
                }

                return false;
            }
        }

        /// <summary>Continuar no anula ni reconoce nada: solo vuelve a preguntar al servidor.</summary>
        public bool SoloComprobar
        {
            get { return HayCobroEnCurso || RevisionIncompleta != null; }
        }

        /// <summary>
        /// Quita los cobros que el operador ya reconoció y las referencias que este proceso descartó porque el servidor rechazó el
        /// intento (p. ej. cambió el plan). Devuelve null si no queda nada de lo que avisar.
        /// </summary>
        public AvisoCobroPrevio Sin(ICollection<long> cobrosReconocidos, Func<string, bool> referenciaDescartada)
        {
            List<PagoRegistrado> cobros = new List<PagoRegistrado>();
            foreach (PagoRegistrado cobro in Cobros)
            {
                if (!cobrosReconocidos.Contains(cobro.Id))
                {
                    cobros.Add(cobro);
                }
            }

            List<ReferenciaSinResolver> referencias = new List<ReferenciaSinResolver>();
            foreach (ReferenciaSinResolver referencia in Referencias)
            {
                if (!referenciaDescartada(referencia.ReferenciaOperacion))
                {
                    referencias.Add(referencia);
                }
            }

            return cobros.Count + referencias.Count > 0 ? new AvisoCobroPrevio(cobros, referencias) : null;
        }
    }

    /// <summary>
    /// Con el socio ya bloqueado apareció un cobro reciente que el operador no había visto (#107): no se registró nada.
    /// </summary>
    public sealed class CobroPrevioSinReconocerException : InvalidOperationException
    {
        public AvisoCobroPrevio Aviso { get; }

        public CobroPrevioSinReconocerException(AvisoCobroPrevio aviso)
            : base("Otro cobro reciente de este socio se registró antes que este. No se hizo ningún cargo nuevo.")
        {
            Aviso = aviso;
        }
    }

    /// <summary>
    /// La referencia es de otro intento y se acaba de emitir: otro puesto puede estar cobrando con ella (#107). No se anuló nada.
    /// </summary>
    public sealed class ReferenciaRecienEmitidaException : InvalidOperationException
    {
        public ReferenciaRecienEmitidaException()
            : base("Otro puesto puede estar cobrando a este socio ahora mismo. No se anuló nada: espera a que termine o pregunta.")
        {
        }
    }

    /// <summary>
    /// Máquina de estados pura y testeable en memoria para la interfaz de cobro (PagoButWindow).
    /// Distingue Selección, Resumen, En curso (controles bloqueados), Confirmado (muestra comprobante)
    /// y Resultado incierto (impide cobrar de nuevo; ofrece verificar por referencia).
    /// </summary>
    public sealed class CoordinadorEstadoCobro
    {
        public EstadoInterfazCobro EstadoActual { get; private set; }
        public ResumenCobro UltimoResumen { get; private set; }
        public InstantaneaPlanMostrado PlanMostradoPendiente { get; private set; }
        public string MedioPagoSeleccionado { get; private set; }
        public string ReferenciaIncierta { get; private set; }
        public ComprobanteInterno ComprobanteConfirmado { get; private set; }
        public bool EsReintentoConfirmado { get; private set; }
        public bool VerificadoNoExisteEnServidor { get; private set; }
        public string MensajeEstado { get; private set; }
        public string AvisoPlanModificado { get; private set; }

        /// <summary>Cobro o intento anterior pendiente de que el operador lo reconozca (#107). Mientras exista no se puede cobrar.</summary>
        public AvisoCobroPrevio AvisoCobroPrevio { get; private set; }

        public bool ControlesEdicionHabilitados
        {
            get { return EstadoActual == EstadoInterfazCobro.Seleccion && AvisoCobroPrevio == null; }
        }

        public bool PuedeConfirmarResumen
        {
            get { return EstadoActual == EstadoInterfazCobro.Resumen && AvisoCobroPrevio == null && UltimoResumen != null && !string.IsNullOrWhiteSpace(MedioPagoSeleccionado); }
        }

        public bool PuedeIniciarNuevoCobro
        {
            get { return AvisoCobroPrevio == null && string.IsNullOrWhiteSpace(ReferenciaIncierta) && (EstadoActual == EstadoInterfazCobro.Seleccion || EstadoActual == EstadoInterfazCobro.Resumen); }
        }

        public bool PuedeVerificarPendiente
        {
            get { return EstadoActual == EstadoInterfazCobro.ResultadoIncierto && !string.IsNullOrWhiteSpace(ReferenciaIncierta); }
        }

        public bool PuedeReintentarMismaReferencia
        {
            get { return EstadoActual == EstadoInterfazCobro.ResultadoIncierto && AvisoCobroPrevio == null && VerificadoNoExisteEnServidor && !string.IsNullOrWhiteSpace(ReferenciaIncierta); }
        }

        public bool PuedeAnularPendiente
        {
            get { return EstadoActual == EstadoInterfazCobro.ResultadoIncierto && !string.IsNullOrWhiteSpace(ReferenciaIncierta); }
        }

        /// <summary>
        /// Detiene el cobro hasta que el operador reconozca lo que ya consta en el servidor (#107). Desde un cobro en curso, aún sin
        /// enviar, vuelve al paso del que venía: el resumen o el reintento ya verificado de una referencia pendiente.
        /// </summary>
        public void MostrarCobroPrevio(AvisoCobroPrevio aviso)
        {
            if (aviso == null)
            {
                throw new ArgumentNullException(nameof(aviso));
            }

            if (EstadoActual == EstadoInterfazCobro.Confirmado)
            {
                throw new InvalidOperationException("El cobro ya quedó confirmado.");
            }

            if (EstadoActual == EstadoInterfazCobro.EnCurso)
            {
                if (string.IsNullOrWhiteSpace(ReferenciaIncierta))
                {
                    MensajeEstado = "Revisa el resumen antes de confirmar el cobro.";
                    EstadoActual = EstadoInterfazCobro.Resumen;
                }
                else
                {
                    RegistrarVerificacionNoEncontrado();
                }
            }

            AvisoCobroPrevio = aviso;
        }

        public void AceptarCobroPrevio()
        {
            AvisoCobroPrevio = null;
        }

        /// <summary>
        /// Tras anular en el servidor la referencia pendiente (o al recibir confirmación de referencia ya anulada
        /// durante un intento en curso), vuelve a Selección sin resumen previo para permitir un cobro nuevo
        /// (otro medio de pago u otro plan) con una referencia distinta.
        /// </summary>
        public void RegistrarAnulacion(string mensaje)
        {
            if (EstadoActual != EstadoInterfazCobro.EnCurso && EstadoActual != EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("Solo se puede registrar la anulación desde un cobro en curso o con resultado incierto.");
            }

            ReferenciaIncierta = null;
            PlanMostradoPendiente = null;
            UltimoResumen = null;
            MedioPagoSeleccionado = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = null;
            MensajeEstado = mensaje;
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }

        public CoordinadorEstadoCobro()
        {
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }

        public void MostrarResumen(ResumenCobro resumen, string medioPago)
        {
            if (EstadoActual == EstadoInterfazCobro.EnCurso)
            {
                throw new InvalidOperationException("No se puede cambiar el resumen mientras el cobro está en curso.");
            }

            if (EstadoActual == EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("Existe un cobro con resultado incierto pendiente de verificación; no se puede iniciar un nuevo cobro.");
            }

            if (resumen == null)
            {
                throw new ArgumentNullException(nameof(resumen));
            }

            string medioNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            UltimoResumen = resumen;
            PlanMostradoPendiente = resumen.CrearInstantaneaPlan();
            MedioPagoSeleccionado = medioNormalizado;
            AvisoPlanModificado = null;
            MensajeEstado = "Revisa el resumen antes de confirmar el cobro.";
            EstadoActual = EstadoInterfazCobro.Resumen;
        }

        public void VolverASeleccion()
        {
            if (EstadoActual == EstadoInterfazCobro.EnCurso)
            {
                throw new InvalidOperationException("No se puede editar mientras el cobro está en curso.");
            }

            if (EstadoActual == EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("No se puede volver a selección sin verificar la operación incierta.");
            }

            AvisoPlanModificado = null;
            MensajeEstado = null;
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }

        public void IniciarGuardado(string referenciaOperacion = null, string mensaje = null)
        {
            if (EstadoActual != EstadoInterfazCobro.Resumen && EstadoActual != EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("Solo se puede guardar desde Resumen o desde una verificación/reintento de ResultadoIncierto.");
            }

            if (!string.IsNullOrWhiteSpace(referenciaOperacion))
            {
                ReferenciaIncierta = CobroReferencia.Normalizar(referenciaOperacion);
            }

            MensajeEstado = string.IsNullOrWhiteSpace(mensaje) ? "Guardando cobro en el servidor..." : mensaje.Trim();
            EstadoActual = EstadoInterfazCobro.EnCurso;
        }

        public void RegistrarConfirmado(ComprobanteInterno comprobante, bool yaEstabaRegistrado)
        {
            if (comprobante == null)
            {
                throw new ArgumentNullException(nameof(comprobante));
            }

            ComprobanteConfirmado = comprobante;
            EsReintentoConfirmado = yaEstabaRegistrado;
            ReferenciaIncierta = null;
            PlanMostradoPendiente = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = null;
            MensajeEstado = yaEstabaRegistrado
                ? string.Format(CultureInfo.InvariantCulture, "Cobro ya registrado (Folio {0}). No se generó un cargo duplicado.", comprobante.Folio)
                : string.Format(CultureInfo.InvariantCulture, "Cobro confirmado (Folio {0}).", comprobante.Folio);
            EstadoActual = EstadoInterfazCobro.Confirmado;
        }

        public void RegistrarPlanModificado(string motivoCambio, ResumenCobro resumenActualizado)
        {
            ReferenciaIncierta = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = string.IsNullOrWhiteSpace(motivoCambio)
                ? "El plan cambió mientras se confirmaba el cobro. Revisa los nuevos datos y vuelve a confirmar."
                : motivoCambio.Trim();

            if (resumenActualizado != null)
            {
                UltimoResumen = resumenActualizado;
                PlanMostradoPendiente = resumenActualizado.CrearInstantaneaPlan();
                MensajeEstado = "El plan cambió en el servidor. Confirma nuevamente con los datos actualizados.";
                EstadoActual = EstadoInterfazCobro.Resumen;
            }
            else
            {
                UltimoResumen = null;
                PlanMostradoPendiente = null;
                MensajeEstado = "El plan dejó de estar activo. Selecciona otro plan disponible.";
                EstadoActual = EstadoInterfazCobro.Seleccion;
            }
        }

        public void RegistrarResultadoIncierto(
            string referenciaOperacion,
            string detalleError,
            bool verificadoNoExiste = false,
            InstantaneaPlanMostrado planMostrado = null,
            string medioPago = null)
        {
            ReferenciaIncierta = CobroReferencia.Normalizar(referenciaOperacion);
            if (planMostrado != null)
            {
                PlanMostradoPendiente = planMostrado;
            }

            if (!string.IsNullOrWhiteSpace(medioPago))
            {
                MedioPagoSeleccionado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            }

            VerificadoNoExisteEnServidor = verificadoNoExiste;
            MensajeEstado = string.IsNullOrWhiteSpace(detalleError)
                ? "No se recibió confirmación del servidor. Usa «Verificar» antes de reintentar con la misma referencia."
                : detalleError.Trim();
            EstadoActual = EstadoInterfazCobro.ResultadoIncierto;
        }

        public void RegistrarVerificacionNoEncontrado()
        {
            if (string.IsNullOrWhiteSpace(ReferenciaIncierta))
            {
                throw new InvalidOperationException("No existe una referencia pendiente para marcar como no encontrada.");
            }

            VerificadoNoExisteEnServidor = true;
            MensajeEstado = "La referencia aún no figura registrada tras la verificación confirmada. Puedes reintentar con la misma referencia (sin generar un nuevo folio).";
            EstadoActual = EstadoInterfazCobro.ResultadoIncierto;
        }

        public void RegistrarRechazoLimpio(string motivo)
        {
            ReferenciaIncierta = null;
            PlanMostradoPendiente = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = null;
            MensajeEstado = motivo;
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }
    }

    /// <summary>
    /// Solicitud inmutable y validada de cobro de membresía con socio, referencia única de operación,
    /// medio de pago opcional/obligatorio según migración 005 e instantánea del plan mostrado en el resumen.
    /// </summary>
    public sealed class SolicitudCobro
    {
        public long IdMiembro { get; }
        public long IdMembresia { get; }
        public DateTime FechaPago { get; }
        public decimal? Monto { get; }
        public string ReferenciaOperacion { get; }
        public string MedioPago { get; }
        public InstantaneaPlanMostrado PlanMostrado { get; }

        /// <summary>Periodos confirmados en el resumen. Sin resumen (asientos y llamadas anteriores a #60) es un solo periodo.</summary>
        public int Periodos
        {
            get { return PlanMostrado != null ? PlanMostrado.Periodos : PeriodosCobro.PorDefecto; }
        }

        public SolicitudCobro(
            long idMiembro,
            long idMembresia,
            string referenciaOperacion,
            DateTime? fechaPago = null,
            decimal? monto = null,
            string medioPago = null,
            InstantaneaPlanMostrado planMostrado = null)
        {
            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El socio del cobro debe ser un identificador válido mayor a cero.");
            }

            if (idMembresia <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMembresia), "El plan de membresía debe ser un identificador válido mayor a cero.");
            }

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            if (monto.HasValue)
            {
                CobroReferencia.ValidarFormatoMonto(monto.Value);
            }

            string medioPagoNormalizado = null;
            if (medioPago != null)
            {
                medioPagoNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            }

            if (planMostrado != null && monto.HasValue && monto.Value != planMostrado.Total)
            {
                throw new ArgumentException(
                    "El importe de la solicitud debe coincidir con el total mostrado en el resumen (precio del plan × periodos).",
                    nameof(monto));
            }

            IdMiembro = idMiembro;
            IdMembresia = idMembresia;
            FechaPago = fechaPago ?? DateTime.Now;
            Monto = monto;
            ReferenciaOperacion = referenciaNormalizada;
            MedioPago = medioPagoNormalizado;
            PlanMostrado = planMostrado;
        }

        /// <summary>
        /// Crea una solicitud de cobro confirmada a partir del resumen previo y con medio de pago obligatorio.
        /// </summary>
        public static SolicitudCobro CrearConfirmada(
            ResumenCobro resumen,
            string medioPago,
            string referenciaOperacion)
        {
            if (resumen == null)
            {
                throw new ArgumentNullException(nameof(resumen));
            }

            string medioNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            return new SolicitudCobro(
                resumen.IdMiembro,
                resumen.IdMembresia,
                referenciaOperacion,
                resumen.FechaPago,
                resumen.Monto,
                medioNormalizado,
                resumen.CrearInstantaneaPlan());
        }
    }

    /// <summary>
    /// Registro persistido en dbo.Pagos, incluyendo vinculación a socio, referencia única,
    /// medio de pago, folio de comprobante interno, operador e instantánea histórica del plan.
    /// </summary>
    public sealed class PagoRegistrado
    {
        public long Id { get; set; }
        public long? IdMiembro { get; set; }
        public long IdMembresia { get; set; }
        public DateTime Fecha { get; set; }
        public decimal Monto { get; set; }
        public string ReferenciaOperacion { get; set; }
        public string NombreSocioHistorico { get; set; }
        public string NombrePlanHistorico { get; set; }
        public decimal? PrecioPlanHistorico { get; set; }
        public int? DuracionPlanHistorico { get; set; }
        public string UnidadDuracionHistorico { get; set; }
        public string MedioPago { get; set; }
        public long? OperadorId { get; set; }
        public string OperadorUsuario { get; set; }
        public string OperadorNombreHistorico { get; set; }
        public DateTime? VigenciaInicioHistorico { get; set; }
        public DateTime? VigenciaFinHistorico { get; set; }
        public string FolioComprobante { get; set; }
        /// <summary>Periodos cobrados en el pago (migración 014); 1 en los pagos anteriores.</summary>
        public int Periodos { get; set; } = PeriodosCobro.PorDefecto;

        /// <summary>Cuándo se cobró de verdad. Solo lo informa ConsultarCobrosPrevios; Fecha es la del cobro, que un administrador puede cambiar.</summary>
        public DateTime? RegistradoUtc { get; set; }

        public bool VinculacionDesconocida
        {
            get { return !IdMiembro.HasValue; }
        }
    }

    /// <summary>
    /// Resultado de RegistrarPagoIdempotente distinguiendo un cobro nuevo de la recuperación
    /// idempotente de un pago ya confirmado.
    /// </summary>
    public sealed class ResultadoRegistroPago
    {
        public bool Exitoso { get; private set; }
        public bool FueReintentoIdempotente { get; private set; }
        public PagoRegistrado Pago { get; private set; }
        public DateTime? VigenciaInicio { get; private set; }
        public DateTime? VigenciaFin { get; private set; }
        public string MotivoFallo { get; private set; }

        public long IdPago
        {
            get { return Pago != null ? Pago.Id : 0L; }
        }

        public string ReferenciaOperacion
        {
            get { return Pago != null ? Pago.ReferenciaOperacion : null; }
        }

        public string FolioComprobante
        {
            get
            {
                if (Pago == null)
                {
                    return null;
                }

                if (!string.IsNullOrWhiteSpace(Pago.FolioComprobante))
                {
                    return Pago.FolioComprobante;
                }

                return !string.IsNullOrWhiteSpace(Pago.MedioPago) && Pago.Id > 0
                    ? Gym_System.Core.FolioComprobante.Formatear(Pago.Id)
                    : null;
            }
        }

        public ComprobanteInterno Comprobante
        {
            get { return Exitoso && Pago != null ? ComprobanteInterno.DesdePagoRegistrado(Pago, VigenciaInicio, VigenciaFin) : null; }
        }

        private ResultadoRegistroPago()
        {
        }

        public static ResultadoRegistroPago CrearNuevo(PagoRegistrado pago, DateTime? vigenciaInicio, DateTime? vigenciaFin)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = true,
                FueReintentoIdempotente = false,
                Pago = pago,
                VigenciaInicio = vigenciaInicio,
                VigenciaFin = vigenciaFin,
                MotivoFallo = null
            };
        }

        public static ResultadoRegistroPago CrearReintento(PagoRegistrado pago, DateTime? vigenciaInicio, DateTime? vigenciaFin)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = true,
                FueReintentoIdempotente = true,
                Pago = pago,
                VigenciaInicio = vigenciaInicio,
                VigenciaFin = vigenciaFin,
                MotivoFallo = null
            };
        }

        public static ResultadoRegistroPago CrearRechazado(string motivo)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = false,
                FueReintentoIdempotente = false,
                Pago = null,
                VigenciaInicio = null,
                VigenciaFin = null,
                MotivoFallo = motivo
            };
        }
    }

    /// <summary>
    /// Clave determinista de un intento de cobro pendiente (socio + plan + importe + fecha)
    /// para conservar la ReferenciaOperacion entre cierres/reaperturas de PagoButWindow.
    /// </summary>
    public sealed class ClaveOperacionCobro : IEquatable<ClaveOperacionCobro>
    {
        public long IdMiembro { get; }
        public long IdMembresia { get; }
        public decimal Monto { get; }
        public DateTime FechaPago { get; }

        public ClaveOperacionCobro(long idMiembro, long idMembresia, decimal monto, DateTime fechaPago)
        {
            IdMiembro = idMiembro;
            IdMembresia = idMembresia;
            Monto = decimal.Round(monto, 2);
            FechaPago = fechaPago;
        }

        public bool Equals(ClaveOperacionCobro other)
        {
            if (ReferenceEquals(other, null))
            {
                return false;
            }

            if (ReferenceEquals(this, other))
            {
                return true;
            }

            return IdMiembro == other.IdMiembro
                && IdMembresia == other.IdMembresia
                && Monto == other.Monto
                && FechaPago == other.FechaPago;
        }

        public override bool Equals(object obj)
        {
            return Equals(obj as ClaveOperacionCobro);
        }

        public override int GetHashCode()
        {
            unchecked
            {
                int hash = 17;
                hash = (hash * 31) + IdMiembro.GetHashCode();
                hash = (hash * 31) + IdMembresia.GetHashCode();
                hash = (hash * 31) + Monto.GetHashCode();
                hash = (hash * 31) + FechaPago.GetHashCode();
                return hash;
            }
        }
    }

    /// <summary>
    /// Registro thread-safe a nivel de aplicación para referencias GUID de cobros pendientes.
    /// Sobrevive al cierre y reapertura de PagoButWindow (por ejemplo tras bloqueo por inactividad).
    /// Vive en la memoria del proceso local: reiniciar la aplicación limpia las referencias pendientes no confirmadas. Lo que
    /// quedó en el servidor lo encuentra después Miembro_Conexion.ConsultarCobrosPrevios (#107).
    /// </summary>
    public sealed class RegistroReferenciasCobroPendientes
    {
        private static readonly RegistroReferenciasCobroPendientes _aplicacion = new RegistroReferenciasCobroPendientes();

        private readonly object _sync = new object();
        private readonly Func<string> _generadorReferencia;
        private readonly Dictionary<ClaveOperacionCobro, string> _pendientes = new Dictionary<ClaveOperacionCobro, string>();
        private readonly Dictionary<ClaveOperacionCobro, string> _mediosPagoPendientes = new Dictionary<ClaveOperacionCobro, string>();
        private readonly Dictionary<ClaveOperacionCobro, InstantaneaPlanMostrado> _planesMostradosPendientes = new Dictionary<ClaveOperacionCobro, InstantaneaPlanMostrado>();
        // Emitidas en el servidor pero descartadas aquí tras un rechazo sin cargo: nadie las reintentará, así que no son un cobro dudoso (#107).
        private readonly HashSet<string> _descartadas = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        // Cobros que el operador ya había reconocido al confirmar cada pendiente: al reintentarla no se vuelve a preguntar por ellos (#107).
        private readonly Dictionary<string, long[]> _cobrosReconocidos = new Dictionary<string, long[]>(StringComparer.OrdinalIgnoreCase);

        public static RegistroReferenciasCobroPendientes Aplicacion
        {
            get { return _aplicacion; }
        }

        public RegistroReferenciasCobroPendientes()
            : this(CobroReferencia.GenerarNueva)
        {
        }

        public RegistroReferenciasCobroPendientes(Func<string> generadorReferencia)
        {
            if (generadorReferencia == null)
            {
                throw new ArgumentNullException(nameof(generadorReferencia));
            }

            _generadorReferencia = generadorReferencia;
        }

        public int CantidadPendientes
        {
            get
            {
                lock (_sync)
                {
                    return _pendientes.Count;
                }
            }
        }

        public bool TryObtenerPendiente(ClaveOperacionCobro clave, out string referencia)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                return _pendientes.TryGetValue(clave, out referencia);
            }
        }

        public string ObtenerOCrear(ClaveOperacionCobro clave, out bool eraPendiente)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                string existente;
                if (_pendientes.TryGetValue(clave, out existente) && !string.IsNullOrWhiteSpace(existente))
                {
                    eraPendiente = true;
                    return existente;
                }

                string nueva = CobroReferencia.Normalizar(_generadorReferencia());
                _pendientes[clave] = nueva;
                eraPendiente = false;
                return nueva;
            }
        }

        /// <summary>
        /// Busca cualquier referencia pendiente del socio sin importar plan, importe ni fecha, para que
        /// PagoButWindow consulte siempre el servidor antes de generar un GUID nuevo aunque al reabrir
        /// el diálogo el selector de fecha o el plan hayan cambiado (p. ej. vuelva a DateTime.Today).
        /// </summary>
        public bool TryObtenerPendientePorSocio(long idMiembro, out ClaveOperacionCobro clave, out string referencia)
        {
            lock (_sync)
            {
                foreach (KeyValuePair<ClaveOperacionCobro, string> par in _pendientes)
                {
                    if (par.Key.IdMiembro == idMiembro && !string.IsNullOrWhiteSpace(par.Value))
                    {
                        clave = par.Key;
                        referencia = par.Value;
                        return true;
                    }
                }
            }

            clave = null;
            referencia = null;
            return false;
        }

        /// <summary>
        /// Obtiene o crea una referencia única garantizando que no se genere una nueva referencia
        /// mientras exista otra operación pendiente sin resolver para el mismo socio.
        /// </summary>
        public string ObtenerOCrearUnicaPorSocio(ClaveOperacionCobro clave, out bool eraPendiente)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                string existente;
                if (_pendientes.TryGetValue(clave, out existente) && !string.IsNullOrWhiteSpace(existente))
                {
                    eraPendiente = true;
                    return existente;
                }

                foreach (KeyValuePair<ClaveOperacionCobro, string> par in _pendientes)
                {
                    if (par.Key.IdMiembro == clave.IdMiembro && !string.IsNullOrWhiteSpace(par.Value))
                    {
                        throw new InvalidOperationException(
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "Existe una operación de cobro pendiente sin resolver para el socio #{0} (Ref: {1}). Verifica o reintenta esa referencia antes de iniciar un nuevo cobro.",
                                clave.IdMiembro,
                                par.Value));
                    }
                }

                string nueva = CobroReferencia.Normalizar(_generadorReferencia());
                _pendientes[clave] = nueva;
                eraPendiente = false;
                return nueva;
            }
        }

        public void GuardarMedioPagoPendiente(ClaveOperacionCobro clave, string medioPago)
        {
            if (clave == null || string.IsNullOrWhiteSpace(medioPago))
            {
                return;
            }

            string medioNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            lock (_sync)
            {
                if (_pendientes.ContainsKey(clave))
                {
                    _mediosPagoPendientes[clave] = medioNormalizado;
                }
            }
        }

        public bool TryObtenerMedioPagoPendiente(ClaveOperacionCobro clave, out string medioPago)
        {
            medioPago = null;
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                return _mediosPagoPendientes.TryGetValue(clave, out medioPago) && !string.IsNullOrWhiteSpace(medioPago);
            }
        }

        public void GuardarContextoPendiente(
            ClaveOperacionCobro clave,
            string medioPago,
            InstantaneaPlanMostrado planMostrado)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            string medioNormalizado = !string.IsNullOrWhiteSpace(medioPago)
                ? MedioPagoCatalogo.NormalizarYValidar(medioPago)
                : null;

            lock (_sync)
            {
                if (!_pendientes.ContainsKey(clave))
                {
                    return;
                }

                if (medioNormalizado != null)
                {
                    _mediosPagoPendientes[clave] = medioNormalizado;
                }

                if (planMostrado != null)
                {
                    _planesMostradosPendientes[clave] = planMostrado;
                }
            }
        }

        public bool TryObtenerPlanMostradoPendiente(ClaveOperacionCobro clave, out InstantaneaPlanMostrado planMostrado)
        {
            planMostrado = null;
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                return _planesMostradosPendientes.TryGetValue(clave, out planMostrado) && planMostrado != null;
            }
        }

        public void GuardarCobrosReconocidos(string referencia, ICollection<long> cobros)
        {
            long[] copia = new long[cobros.Count];
            cobros.CopyTo(copia, 0);
            lock (_sync)
            {
                _cobrosReconocidos[referencia] = copia;
            }
        }

        public IReadOnlyList<long> ObtenerCobrosReconocidos(string referencia)
        {
            lock (_sync)
            {
                long[] cobros;
                return _cobrosReconocidos.TryGetValue(referencia, out cobros) ? cobros : new long[0];
            }
        }

        public bool Confirmar(ClaveOperacionCobro clave)
        {
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                string referencia;
                if (_pendientes.TryGetValue(clave, out referencia))
                {
                    _cobrosReconocidos.Remove(referencia);
                }

                _mediosPagoPendientes.Remove(clave);
                _planesMostradosPendientes.Remove(clave);
                return _pendientes.Remove(clave);
            }
        }

        public bool FueDescartada(string referencia)
        {
            lock (_sync)
            {
                return _descartadas.Contains(referencia);
            }
        }

        public bool Descartar(ClaveOperacionCobro clave)
        {
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                string referencia;
                if (_pendientes.TryGetValue(clave, out referencia))
                {
                    _descartadas.Add(referencia);
                    _cobrosReconocidos.Remove(referencia);
                }

                _mediosPagoPendientes.Remove(clave);
                _planesMostradosPendientes.Remove(clave);
                return _pendientes.Remove(clave);
            }
        }

        public void LimpiarTodo()
        {
            lock (_sync)
            {
                _pendientes.Clear();
                _descartadas.Clear();
                _cobrosReconocidos.Clear();
                _mediosPagoPendientes.Clear();
                _planesMostradosPendientes.Clear();
            }
        }
    }

    /// <summary>
    /// Controla el ciclo de vida de la referencia única generada en la UI por intento de cobro,
    /// respaldado por un registro a nivel de aplicación (clave socio+plan+importe+fecha) para
    /// reutilizar la referencia pendiente al reabrir el diálogo tras un cierre o bloqueo por inactividad.
    /// </summary>
    public sealed class ControlReintentoCobro
    {
        private readonly RegistroReferenciasCobroPendientes _registro;
        private ClaveOperacionCobro _claveActiva;
        private string _referenciaActiva;

        public ControlReintentoCobro()
            : this(RegistroReferenciasCobroPendientes.Aplicacion)
        {
        }

        public ControlReintentoCobro(RegistroReferenciasCobroPendientes registro)
        {
            if (registro == null)
            {
                throw new ArgumentNullException(nameof(registro));
            }

            _registro = registro;
        }

        public ControlReintentoCobro(Func<string> generadorReferencia)
            : this(new RegistroReferenciasCobroPendientes(generadorReferencia))
        {
        }

        public string ReferenciaActiva
        {
            get { return _referenciaActiva; }
        }

        public bool TryObtenerReferenciaPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out string referencia)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            return _registro.TryObtenerPendiente(clave, out referencia);
        }

        public bool TryObtenerPendientePorSocio(long idMiembro, out ClaveOperacionCobro clave, out string referencia)
        {
            return _registro.TryObtenerPendientePorSocio(idMiembro, out clave, out referencia);
        }

        public bool FueDescartada(string referencia)
        {
            return _registro.FueDescartada(referencia);
        }

        public void GuardarCobrosReconocidos(string referencia, ICollection<long> cobros)
        {
            _registro.GuardarCobrosReconocidos(referencia, cobros);
        }

        public IReadOnlyList<long> ObtenerCobrosReconocidos(string referencia)
        {
            return _registro.ObtenerCobrosReconocidos(referencia);
        }

        public void GuardarMedioPagoPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, string medioPago)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.GuardarMedioPagoPendiente(clave, medioPago);
        }

        public bool TryObtenerMedioPagoPendiente(ClaveOperacionCobro clave, out string medioPago)
        {
            return _registro.TryObtenerMedioPagoPendiente(clave, out medioPago);
        }

        public void GuardarContextoPendiente(
            long idMiembro,
            long idMembresia,
            DateTime fechaPago,
            decimal monto,
            string medioPago,
            InstantaneaPlanMostrado planMostrado)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.GuardarContextoPendiente(clave, medioPago, planMostrado);
        }

        public bool TryObtenerPlanMostradoPendiente(ClaveOperacionCobro clave, out InstantaneaPlanMostrado planMostrado)
        {
            return _registro.TryObtenerPlanMostradoPendiente(clave, out planMostrado);
        }

        public string ObtenerOReutilizarReferenciaUnicaPorSocio(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out bool eraPendiente)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            string referencia = _registro.ObtenerOCrearUnicaPorSocio(clave, out eraPendiente);
            _claveActiva = clave;
            _referenciaActiva = referencia;
            return referencia;
        }

        public string ObtenerOReutilizarReferencia(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            bool eraPendiente;
            return ObtenerOReutilizarReferencia(idMiembro, idMembresia, fechaPago, monto, out eraPendiente);
        }

        public string ObtenerOReutilizarReferencia(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out bool eraPendiente)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            string referencia = _registro.ObtenerOCrear(clave, out eraPendiente);
            _claveActiva = clave;
            _referenciaActiva = referencia;
            return referencia;
        }

        public void ConfirmarCompletado()
        {
            if (_claveActiva != null)
            {
                _registro.Confirmar(_claveActiva);
            }

            _claveActiva = null;
            _referenciaActiva = null;
        }

        public void ConfirmarCompletado(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.Confirmar(clave);
            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }
        }

        public void DescartarPendiente()
        {
            if (_claveActiva != null)
            {
                _registro.Descartar(_claveActiva);
            }

            _claveActiva = null;
            _referenciaActiva = null;
        }

        public void DescartarPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.Descartar(clave);
            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }
        }

        public void Reiniciar()
        {
            DescartarPendiente();
        }

        /// <summary>
        /// Anula en el servidor la referencia pendiente del socio. Solo si la anulación se confirma
        /// (o ya estaba anulada) se libera la pendiente local; si el cobro ya existía, se marca como
        /// completado y se devuelve el pago. Ante cualquier excepción la pendiente se conserva.
        /// </summary>
        public ResultadoAnulacionReferencia AnularPendienteEnServidor(Miembro_Conexion conexion, long idMiembro, string motivo)
        {
            if (conexion == null)
            {
                throw new ArgumentNullException(nameof(conexion));
            }

            ClaveOperacionCobro clave;
            string referencia;
            if (!_registro.TryObtenerPendientePorSocio(idMiembro, out clave, out referencia))
            {
                throw new InvalidOperationException("No existe un cobro pendiente sin resolver para este socio.");
            }

            ResultadoAnulacionReferencia resultado = conexion.AnularReferenciaPendiente(idMiembro, referencia, motivo);
            if (resultado.LiberaReferencia)
            {
                _registro.Descartar(clave);
            }
            else
            {
                _registro.Confirmar(clave);
            }

            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }

            return resultado;
        }
    }

    public class Miembro_Conexion : IRepositorioMiembros
    {
        private const string MigracionReferenciasConSesion = "010_referencias_cobro_con_sesion.sql";
        private const string MigracionPeriodos = "014_periodos_por_pago.sql";

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        // Última referencia que ESTA instancia dejó emitida y confirmada. dbo.ReferenciasCobroEmitidas es append-only y la
        // transacción del cobro revalida la sesión, así que repetir la emisión justo antes de cobrar no aporta nada (#75).
        private volatile Tuple<long, string> _ultimaReferenciaEmitida;

        // 1 si la referencia r se emitió hace tan poco que otro puesto puede estar cobrando con ella (hora del servidor).
        private static readonly string CondicionRecienEmitida =
            "CASE WHEN r.FechaEmisionUtc > DATEADD(MINUTE, -" + AvisoCobroPrevio.MinutosEsperaReferencia.ToString(CultureInfo.InvariantCulture) + ", SYSUTCDATETIME()) THEN 1 ELSE 0 END";

        public ResultadoRegistroPago UltimoResultadoPago { get; private set; }

        /// <summary>
        /// <see cref="SesionOperador.Generacion"/> de quien confirmó la operación. Los cobros y las escrituras de socios de esta instancia la
        /// exigen: si al ejecutarse ya hay otra sesión o ninguna, se rechazan sin escribir nada (#120). Con null usan la actual.
        /// </summary>
        public long? SesionEsperada { get; set; }

        public Miembro_Conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        /// <summary>
        /// Constructor con cadena de conexión explícita (seam para pruebas con SQL aislado).
        /// </summary>
        public Miembro_Conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
        }

        /// <summary>
        /// Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir la conexión de cada escritura de socios, ya autorizada y antes
        /// de su transacción (p. ej. EXECUTE AS USER para validar el rol de mínimos privilegios en LocalDB).
        /// </summary>
        internal Miembro_Conexion(string customConnectionString, Action<SqlConnection> alAbrir)
            : this(customConnectionString)
        {
            alAbrirConexion = alAbrir;
        }

        // Va después del COMMIT: si el aviso falla, lo confirmado no puede presentarse como fallido.
        private static void AvisarCambioConfirmado()
        {
            try
            {
                NotificadorCambioMiembro.Notificar();
            }
            catch (Exception ex)
            {
                Trace.TraceWarning("No se pudo avisar del cambio de un socio ya guardado: " + ex.Message);
            }
        }

        public void InsertarMiembro(Miembros_agregar miembro)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.AltaSocio,
                "Registrar nuevo socio",
                SesionEsperada,
                out long generacionSesion);

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarEntidadParaAlta(miembro);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(miembro));
            }

            string estadoNormalizado = !string.IsNullOrWhiteSpace(miembro.Estado)
                ? miembro.Estado.Trim()
                : "Activo";

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    alAbrirConexion?.Invoke(connection);
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                        try
                        {
                            // La sesión se revalida antes de bloquear dbo.Miembros (orden canónico de bloqueos).
                            Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.AltaSocio, revertirSeguro);
                            Autorizacion.VerificarSesionServidorEnTransaccion(
                                connection, transaccion, operador, PermisoOperacion.AltaSocio, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                            const string query = @"
                        INSERT INTO dbo.Miembros
                          (nombre, telefono, direccion, edad,
                           estado, fechaRegistro, fechaInicio,
                           fechaFin, idMembresia, huella)
                        VALUES
                          (@nombre, @telefono, @direccion, @edad,
                           @estado, @fechaRegistro, @fechaInicio,
                           @fechaFin, @idMembresia, @huella);
                        SELECT CAST(SCOPE_IDENTITY() AS BIGINT);";

                            long nuevoId;
                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value = validacion.NombreNormalizado;
                                command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value = validacion.TelefonoNormalizado;
                                command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value = validacion.DireccionNormalizada;
                                command.Parameters.Add("@edad", SqlDbType.Int).Value = validacion.EdadValidada.Value;
                                command.Parameters.Add("@estado", SqlDbType.NVarChar, MiembrosValidador.EstadoLongitudMaxima).Value = estadoNormalizado;
                                command.Parameters.Add("@fechaRegistro", SqlDbType.DateTime).Value = miembro.FechaRegistro;
                                command.Parameters.Add("@fechaInicio", SqlDbType.DateTime).Value = miembro.FechaInicio.HasValue ? (object)miembro.FechaInicio.Value : DBNull.Value;
                                command.Parameters.Add("@fechaFin", SqlDbType.DateTime).Value = miembro.FechaFin.HasValue ? (object)miembro.FechaFin.Value : DBNull.Value;
                                command.Parameters.Add("@idMembresia", SqlDbType.BigInt).Value = miembro.IdMembresia.HasValue ? (object)miembro.IdMembresia.Value : DBNull.Value;
                                command.Parameters.Add("@huella", SqlDbType.NVarChar, -1).Value =
                                    !string.IsNullOrEmpty(miembro.TemplateHuella)
                                        ? (object)miembro.TemplateHuella
                                        : DBNull.Value;

                                object scalarResult = command.ExecuteScalar();
                                if (scalarResult == null || scalarResult == DBNull.Value)
                                {
                                    throw new InvalidOperationException("No se insertó ninguna fila.");
                                }

                                nuevoId = Convert.ToInt64(scalarResult);
                                if (nuevoId <= 0)
                                {
                                    throw new InvalidOperationException("No se obtuvo un identificador válido para el socio insertado.");
                                }
                            }

                            if (!string.IsNullOrEmpty(miembro.TemplateHuella) && miembro.VersionHuellasComparada.HasValue)
                            {
                                ExigirVersionHuellas(connection, transaccion, miembro.VersionHuellasComparada.Value);
                            }

                            // Auditoría atómica sin plantilla biométrica ni datos innecesarios
                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioCrear,
                                entidad: "Miembro",
                                entidadId: nuevoId,
                                motivo: null,
                                detalle: "SocioId=" + nuevoId + "; Estado=" + estadoNormalizado,
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            Autorizacion.ConfirmarConSesionContinuaVigente(
                                operador, generacionSesion, PermisoOperacion.AltaSocio, () => transaccion.Commit(), revertirSeguro);

                            miembro.id = nuevoId;
                            miembro.Nombre = validacion.NombreNormalizado;
                            miembro.Telefono = validacion.TelefonoNormalizado;
                            miembro.Direccion = validacion.DireccionNormalizada;
                            miembro.Edad = validacion.EdadValidada.Value;
                            miembro.Estado = estadoNormalizado;

                            AvisarCambioConfirmado();
                        }
                        catch
                        {
                            revertirSeguro();
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (EsquemaIncompletoException)
                {
                    throw;
                }
                catch (HuellasCambiaronException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al insertar miembro: " + ex.Message, ex);
                }
            }
        }

        /// <summary>
        /// Tras escribir UNA huella en esta transacción, exige que nadie haya cambiado otra desde la versión contra la que se
        /// comprobó que no estaba repetida. El trigger de dbo.Miembros (migración 011) ya bloqueó la fila de la versión, así que
        /// dos huellas nuevas no pueden confirmarse a la vez sin que la segunda se compare contra la primera.
        /// </summary>
        internal static void ExigirVersionHuellas(SqlConnection connection, SqlTransaction transaccion, long versionComparada)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT Version FROM dbo.VersionHuellas WHERE id = 1;", connection, transaccion))
            {
                object actual = cmd.ExecuteScalar();
                if (actual == null || actual == DBNull.Value || Convert.ToInt64(actual) != versionComparada + 1)
                {
                    throw new HuellasCambiaronException();
                }
            }
        }

        public void ActualizarMiembro(Miembros_agregar miembro)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Editar datos de socio",
                SesionEsperada,
                out long generacionSesion);

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarEntidadParaEdicion(miembro);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(miembro));
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    alAbrirConexion?.Invoke(connection);
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                        try
                        {
                            // La sesión se revalida antes de bloquear dbo.Miembros (orden canónico de bloqueos).
                            Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.EditarSocio, revertirSeguro);
                            Autorizacion.VerificarSesionServidorEnTransaccion(
                                connection, transaccion, operador, PermisoOperacion.EditarSocio, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                            const string query = @"
                        UPDATE dbo.Miembros
                        SET
                            nombre = @nombre,
                            edad = @edad,
                            direccion = @direccion,
                            telefono = @telefono
                        WHERE id = @id";

                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@id", SqlDbType.BigInt).Value = miembro.id;
                                command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value = validacion.NombreNormalizado;
                                command.Parameters.Add("@edad", SqlDbType.Int).Value = validacion.EdadValidada.Value;
                                command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value = validacion.DireccionNormalizada;
                                command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value = validacion.TelefonoNormalizado;

                                int rowsAffected = command.ExecuteNonQuery();
                                if (rowsAffected <= 0)
                                {
                                    throw new InvalidOperationException("No se actualizó el miembro.");
                                }
                            }

                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioEditar,
                                entidad: "Miembro",
                                entidadId: miembro.id,
                                motivo: null,
                                detalle: "SocioId=" + miembro.id + "; Campos=nombre,telefono,direccion,edad",
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            Autorizacion.ConfirmarConSesionContinuaVigente(
                                operador, generacionSesion, PermisoOperacion.EditarSocio, () => transaccion.Commit(), revertirSeguro);

                            miembro.Nombre = validacion.NombreNormalizado;
                            miembro.Telefono = validacion.TelefonoNormalizado;
                            miembro.Direccion = validacion.DireccionNormalizada;
                            miembro.Edad = validacion.EdadValidada.Value;

                            AvisarCambioConfirmado();
                        }
                        catch
                        {
                            revertirSeguro();
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (EsquemaIncompletoException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al actualizar el miembro: " + ex.Message, ex);
                }
            }
        }

        public void ActualizarMiembroCampos(MiembroEdicionSolicitud solicitud)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Editar campos de socio",
                SesionEsperada,
                out long generacionSesion);

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarSolicitudEdicionParcial(solicitud);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(solicitud));
            }

            if (!solicitud.TieneCambios)
            {
                return;
            }

            List<string> asignaciones = new List<string>();
            List<string> camposAudit = new List<string>();
            if (solicitud.ActualizarNombre)
            {
                asignaciones.Add("nombre = @nombre");
                camposAudit.Add("nombre");
            }
            if (solicitud.ActualizarTelefono)
            {
                asignaciones.Add("telefono = @telefono");
                camposAudit.Add("telefono");
            }
            if (solicitud.ActualizarDireccion)
            {
                asignaciones.Add("direccion = @direccion");
                camposAudit.Add("direccion");
            }
            if (solicitud.ActualizarEdad)
            {
                asignaciones.Add("edad = @edad");
                camposAudit.Add("edad");
            }

            string query = "UPDATE dbo.Miembros SET " + string.Join(", ", asignaciones) + " WHERE id = @id";

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    alAbrirConexion?.Invoke(connection);
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                        try
                        {
                            // La sesión se revalida antes de bloquear dbo.Miembros (orden canónico de bloqueos).
                            Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.EditarSocio, revertirSeguro);
                            Autorizacion.VerificarSesionServidorEnTransaccion(
                                connection, transaccion, operador, PermisoOperacion.EditarSocio, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@id", SqlDbType.BigInt).Value = solicitud.IdUsuario;

                                if (solicitud.ActualizarNombre)
                                {
                                    command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value =
                                        validacion.NombreNormalizado ?? string.Empty;
                                }
                                if (solicitud.ActualizarTelefono)
                                {
                                    command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value =
                                        validacion.TelefonoNormalizado != null ? (object)validacion.TelefonoNormalizado : DBNull.Value;
                                }
                                if (solicitud.ActualizarDireccion)
                                {
                                    command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value =
                                        validacion.DireccionNormalizada != null ? (object)validacion.DireccionNormalizada : DBNull.Value;
                                }
                                if (solicitud.ActualizarEdad)
                                {
                                    command.Parameters.Add("@edad", SqlDbType.Int).Value =
                                        validacion.EdadValidada.HasValue ? (object)validacion.EdadValidada.Value : DBNull.Value;
                                }

                                int rowsAffected = command.ExecuteNonQuery();
                                if (rowsAffected <= 0)
                                {
                                    throw new InvalidOperationException("No se actualizó el miembro.");
                                }
                            }

                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioEditar,
                                entidad: "Miembro",
                                entidadId: solicitud.IdUsuario,
                                motivo: null,
                                detalle: "SocioId=" + solicitud.IdUsuario + "; Campos=" + string.Join(",", camposAudit),
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            Autorizacion.ConfirmarConSesionContinuaVigente(
                                operador, generacionSesion, PermisoOperacion.EditarSocio, () => transaccion.Commit(), revertirSeguro);

                            AvisarCambioConfirmado();
                        }
                        catch
                        {
                            revertirSeguro();
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (EsquemaIncompletoException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al actualizar el miembro: " + ex.Message, ex);
                }
            }
        }

        public DataTable ObtenerMiembros()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar lista de socios");

            DataTable dt = new DataTable();

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                string query = @"
            SELECT 
                m.id, 
                m.nombre, 
                m.telefono, 
                m.direccion, 
                m.edad, 
                m.estado, 
                m.fechaRegistro, 
                m.fechaInicio, 
                m.fechaFin, 
                m.idMembresia,
                me.nombre AS NombreMembresia
            FROM Miembros m
            LEFT JOIN Membresias me ON m.idMembresia = me.id";

                using (SqlCommand cmd = new SqlCommand(query, connection))
                using (SqlDataAdapter adapter = new SqlDataAdapter(cmd))
                {
                    adapter.Fill(dt);
                }
            }

            return dt;
        }

        /// <summary>
        /// Identificadores de socios sin plantilla de huella registrada (solo lectura; no transfiere la plantilla).
        /// Alimenta el filtro "Sin huella" de la lista de miembros.
        /// </summary>
        public HashSet<long> ObtenerIdsSociosSinHuella()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar socios sin huella");

            HashSet<long> ids = new HashSet<long>();

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                using (SqlCommand cmd = new SqlCommand(
                    "SELECT id FROM Miembros WHERE huella IS NULL OR LEN(huella) = 0", connection))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        ids.Add(Convert.ToInt64(reader["id"]));
                    }
                }
            }

            return ids;
        }

        /// <summary>
        /// Socios cuyo vencimiento cae entre (hoy - diasPasados) y (hoy + diasFuturos), ambos inclusivos.
        /// Solo lectura y parametrizada; la usa el tablero de inicio ("Vencen esta semana").
        /// </summary>
        public DataTable ObtenerSociosPorVencer(DateTime hoy, int diasPasados, int diasFuturos, bool renovarSesion = true, long? sesionEsperada = null)
        {
            // Los refrescos automáticos (renovarSesion = false) validan sesión y permiso sin contar como actividad del operador.
            if (renovarSesion)
            {
                Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar socios por vencer");
            }
            else
            {
                Autorizacion.ValidarSinRenovar(PermisoOperacion.VerSocios, "Consultar socios por vencer", sesionEsperada);
            }

            DataTable dt = new DataTable();
            DateTime desde = hoy.Date.AddDays(-Math.Abs(diasPasados));
            DateTime hastaExclusivo = hoy.Date.AddDays(Math.Abs(diasFuturos) + 1);

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                const string query = @"
                    SELECT
                        m.id,
                        m.nombre,
                        m.fechaInicio,
                        m.fechaFin,
                        m.idMembresia,
                        me.nombre AS NombreMembresia,
                        me.precio AS PrecioMembresia
                    FROM Miembros m
                    LEFT JOIN Membresias me ON m.idMembresia = me.id
                    WHERE m.fechaFin >= @Desde AND m.fechaFin < @HastaExclusivo
                    ORDER BY m.fechaFin ASC, m.id ASC";

                using (SqlCommand cmd = new SqlCommand(query, connection))
                {
                    cmd.Parameters.Add("@Desde", SqlDbType.DateTime).Value = desde;
                    cmd.Parameters.Add("@HastaExclusivo", SqlDbType.DateTime).Value = hastaExclusivo;

                    using (SqlDataAdapter adapter = new SqlDataAdapter(cmd))
                    {
                        adapter.Fill(dt);
                    }
                }
            }

            return dt;
        }

        /// <summary>
        /// Resumen ligero de vigencia (id, nombre, fechaInicio, fechaFin, idMembresia) de hasta 50 socios, sin plantillas
        /// de huella (a diferencia de <see cref="ObtenerUsuarioPorId"/>, que hace SELECT *). Pensado para listas de recepción.
        /// </summary>
        public DataTable ObtenerResumenVigenciaPorIds(IEnumerable<long> ids, bool renovarSesion = true)
        {
            // Sin ids no hay nada que consultar: no se revalida al operador (ni se toca SQL) para nada.
            List<long> lista = (ids ?? new long[0]).Distinct().Take(50).ToList();
            DataTable dt = new DataTable();
            if (lista.Count == 0)
            {
                return dt;
            }

            if (renovarSesion)
            {
                Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar vigencia de socios");
            }
            else
            {
                Autorizacion.ValidarSinRenovar(PermisoOperacion.VerSocios, "Consultar vigencia de socios");
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            using (SqlCommand cmd = new SqlCommand())
            {
                cmd.Connection = connection;
                string[] parametros = new string[lista.Count];
                for (int i = 0; i < lista.Count; i++)
                {
                    parametros[i] = "@Id" + i.ToString(System.Globalization.CultureInfo.InvariantCulture);
                    cmd.Parameters.Add(parametros[i], SqlDbType.BigInt).Value = lista[i];
                }

                cmd.CommandText = "SELECT id, nombre, fechaInicio, fechaFin, idMembresia FROM Miembros WHERE id IN (" + string.Join(", ", parametros) + ")";
                using (SqlDataAdapter da = new SqlDataAdapter(cmd))
                {
                    da.Fill(dt);
                }
            }

            return dt;
        }

        public DataTable ObtenerUsuarioPorId(long idUsuario, bool renovarSesion = true)
        {
            // Las consultas automáticas (renovarSesion = false) validan sesión y permiso sin contar como actividad del operador.
            if (renovarSesion)
            {
                Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar detalle de socio");
            }
            else
            {
                Autorizacion.ValidarSinRenovar(PermisoOperacion.VerSocios, "Consultar detalle de socio");
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                string query = "SELECT * FROM Miembros WHERE id = @Id";
                SqlCommand cmd = new SqlCommand(query, connection);
                cmd.Parameters.AddWithValue("@Id", idUsuario);

                SqlDataAdapter da = new SqlDataAdapter(cmd);
                DataTable dt = new DataTable();
                da.Fill(dt);

                return dt;
            }
        }

        /// <summary>
        /// Borra al socio. Devuelve false si ya no existe y lanza <see cref="SocioNoEliminableException"/>, sin borrar nada, si tiene un
        /// cobro sin resolver o registros que quedarían sin titular: la misma regla que <see cref="LimpiezaSocios"/>.
        /// </summary>
        public bool EliminarUsuario(long idUsuario)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EliminarSocio,
                "Eliminar socio",
                SesionEsperada,
                out long generacionSesion);

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                alAbrirConexion?.Invoke(connection);
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // La sesión se revalida antes de bloquear dbo.Miembros (orden canónico de bloqueos).
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.EliminarSocio, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            connection, transaccion, operador, PermisoOperacion.EliminarSocio, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                        // Espera a cualquier cobro en curso; con el socio bloqueado, ninguno puede empezar hasta terminar aquí.
                        ImpedimentoLimpieza? impedimento = LimpiezaSocios.BloquearYObtenerImpedimento(connection, transaccion, idUsuario);
                        if (impedimento.HasValue && impedimento.Value != ImpedimentoLimpieza.Ninguno)
                        {
                            throw new SocioNoEliminableException(impedimento.Value);
                        }

                        string query = "DELETE FROM Miembros WHERE id = @id";
                        int rowsAffected;
                        using (SqlCommand cmd = new SqlCommand(query, connection, transaccion))
                        {
                            cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idUsuario;
                            rowsAffected = cmd.ExecuteNonQuery();
                        }

                        if (rowsAffected <= 0)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioEliminar,
                            entidad: "Miembro",
                            entidadId: idUsuario,
                            motivo: null,
                            detalle: "SocioId=" + idUsuario + "; Operacion=Baja",
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador, generacionSesion, PermisoOperacion.EliminarSocio, () => transaccion.Commit(), revertirSeguro);
                    }
                    catch (Exception ex)
                    {
                        revertirSeguro();
                        if (LimpiezaSocios.EsInterbloqueo(ex)) throw LimpiezaSocios.ErrorOtraOperacion(ex);
                        throw;
                    }

                    AvisarCambioConfirmado();
                    return true;
                }
            }
        }

        /// <summary>Día actual del gimnasio según el servidor: la fecha con la que cobra quien no puede elegir otra (#78).</summary>
        public DateTime ObtenerFechaDelDia()
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Consultar la fecha del día para cobrar", SesionEsperada);
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                return FechaCobro.LeerHoy(conn, null);
            }
        }

        /// <summary>
        /// Prepara el resumen previo al cobro consultando socio y plan activo en SQL Server y
        /// calculando la nueva vigencia con la misma lógica del servidor (VigenciaCalculador).
        /// Operación de solo lectura (no modifica tablas ni genera pagos).
        /// </summary>
        public ResumenCobro PrepararResumenCobro(long idMiembro, long idMembresia, DateTime fechaPago, int periodos = PeriodosCobro.PorDefecto)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Preparar resumen de cobro",
                SesionEsperada);

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El socio del cobro debe ser un identificador válido mayor a cero.");
            }

            if (idMembresia <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMembresia), "El plan de membresía debe ser un identificador válido mayor a cero.");
            }

            PeriodosCobro.Validar(periodos);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                ExigirEsquemaPeriodos(conn, null, periodos);

                DateTime? fechaInicioActual = null;
                DateTime? fechaFinActual = null;
                string nombreSocio = null;
                bool miembroExiste = false;

                const string queryMiembro = "SELECT FechaInicio, FechaFin, nombre FROM dbo.Miembros WHERE Id = @IdMiembro";
                using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, conn))
                {
                    cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            miembroExiste = true;
                            if (!reader.IsDBNull(0))
                                fechaInicioActual = reader.GetDateTime(0);
                            if (!reader.IsDBNull(1))
                                fechaFinActual = reader.GetDateTime(1);
                            if (!reader.IsDBNull(2))
                                nombreSocio = reader.GetString(2);
                        }
                    }
                }

                if (!miembroExiste)
                {
                    throw new InvalidOperationException("No se encontró el socio indicado.");
                }

                int duracion = 0;
                string unidadDuracion = "Meses";
                decimal precioMembresia = 0m;
                string nombreMembresia = null;
                bool membresiaExiste = false;

                const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM dbo.Membresias WHERE Id = @IdMembresia AND activa = 1";
                using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, conn))
                {
                    cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = idMembresia;
                    using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            membresiaExiste = true;
                            duracion = reader.GetInt32(0);
                            unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                            if (!reader.IsDBNull(2))
                                precioMembresia = reader.GetDecimal(2);
                            if (!reader.IsDBNull(3))
                                nombreMembresia = reader.GetString(3);
                        }
                    }
                }

                if (!membresiaExiste)
                {
                    throw new InvalidOperationException("El plan de membresía seleccionado no existe o fue retirado.");
                }

                if (duracion <= 0)
                {
                    throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                }

                string unidadNormalizada = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                var (nuevaInicio, nuevaFin) = VigenciaCalculador.CalcularVigenciaPeriodos(
                    fechaInicioActual,
                    fechaFinActual,
                    fechaPago,
                    duracion,
                    unidadNormalizada,
                    periodos);

                return new ResumenCobro(
                    idMiembro,
                    nombreSocio,
                    idMembresia,
                    nombreMembresia,
                    precioMembresia,
                    duracion,
                    unidadNormalizada,
                    fechaPago,
                    fechaInicioActual,
                    fechaFinActual,
                    nuevaInicio,
                    nuevaFin,
                    periodos);
            }
        }

        /// <summary>
        /// Registra un pago y actualiza la membresía del miembro de forma atómica, thread-safe e idempotente,
        /// vinculando el pago al socio con referencia única de operación, medio de pago, folio de comprobante
        /// e instantánea histórica del plan, incluyendo el registro de auditoría COBRO_PLAN dentro de la misma transacción SQL.
        /// Consulta la vigencia actual del miembro bajo la misma transacción (con bloqueo UPDLOCK/ROWLOCK)
        /// y calcula la nueva vigencia preservando días activos restantes mediante VigenciaCalculador.
        /// Si se suministra planMostrado y el plan cambió en el servidor, revierte y lanza PlanModificadoDuranteCobroException.
        /// Ante reintento con la misma referencia de operación (o violación del índice UNIQUE SQL),
        /// devuelve el pago existente sin duplicar el cobro ni volver a extender la vigencia.
        /// Los periodos que se cobran juntos van en planMostrado; monto es el total (precio × periodos). Un solo pago cubre todos (#60).
        /// Un cobro reciente del socio cuyo id no esté en cobrosReconocidos (los que el operador ya vio) revierte y lanza
        /// CobroPrevioSinReconocerException: cierra el hueco entre la comprobación de la ventana y el registro (#107). La comprobación no
        /// se puede desactivar: omitir el argumento equivale a no haber reconocido ninguno.
        /// </summary>
        public bool RegistrarPago(
            long idMiembro,
            long idMembresia,
            DateTime? fechaPago = null,
            decimal? monto = null,
            string referenciaOperacion = null,
            string medioPago = null,
            InstantaneaPlanMostrado planMostrado = null,
            ICollection<long> cobrosReconocidos = null)
        {
            long generacionSesion;
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Cobrar plan de membresía",
                SesionEsperada,
                out generacionSesion);

            string referenciaEfectiva = referenciaOperacion == null
                ? CobroReferencia.GenerarNueva()
                : referenciaOperacion;

            SolicitudCobro solicitud = new SolicitudCobro(
                idMiembro,
                idMembresia,
                referenciaEfectiva,
                fechaPago,
                monto,
                medioPago,
                planMostrado);

            ResultadoRegistroPago resultado = RegistrarPagoIdempotenteInterno(solicitud, operador, generacionSesion, cobrosReconocidos ?? new long[0]);
            UltimoResultadoPago = resultado;
            return resultado.Exitoso;
        }

        /// <summary>
        /// Ejecuta el cobro idempotente completo devolviendo el detalle del pago nuevo o recuperado. Solo para pruebas: no comprueba los
        /// cobros recientes del socio (#107). La aplicación cobra con <see cref="RegistrarPago"/>.
        /// </summary>
        internal ResultadoRegistroPago RegistrarPagoIdempotente(SolicitudCobro solicitud)
        {
            long generacionSesion;
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Cobrar plan de membresía",
                SesionEsperada,
                out generacionSesion);

            if (solicitud == null)
            {
                throw new ArgumentNullException(nameof(solicitud));
            }

            ResultadoRegistroPago resultado = RegistrarPagoIdempotenteInterno(solicitud, operador, generacionSesion, null);
            UltimoResultadoPago = resultado;
            return resultado;
        }

        private ResultadoRegistroPago RegistrarPagoIdempotenteInterno(SolicitudCobro solicitud, OperadorAutenticado operador, long generacionSesion, ICollection<long> cobrosReconocidos)
        {
            // Se decide antes de emitir para no dejar una referencia sin cobro, pero se rechaza dentro de la transacción: si la referencia
            // ya está pagada, se devuelve su pago aunque sea de otro día (#78).
            FechaCobroNoPermitidaException fechaRechazada = FechaCobro.EvaluarReferencia(
                connectionString, operador, solicitud.IdMiembro, solicitud.ReferenciaOperacion, solicitud.FechaPago);

            // Vincular la referencia al socio fuera de la transacción de pago (migración 007) para
            // que sobreviva a cualquier reversión/timeout e impida anulaciones cruzadas por otro socio.
            // La emisión valida la sesión en su propia transacción antes de insertar (#47).
            // Si la ventana ya la emitió con esta misma instancia, no se repite la transacción (#75).
            if (fechaRechazada == null && !YaEmitidaPorEstaInstancia(solicitud.IdMiembro, solicitud.ReferenciaOperacion))
            {
                AsegurarReferenciaEmitidaInterno(solicitud.IdMiembro, solicitud.ReferenciaOperacion, operador, generacionSesion, exigirSocioExistente: false);
            }

            bool violacionUnicidad = false;
            SqlException excepcionUnicidad = null;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // 0. Revalidar la sesión dentro de la transacción en el orden canónico (Operadores -> SesionesOperador -> Miembros)
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarPlan, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn,
                            transaccion,
                            operador,
                            PermisoOperacion.CobrarPlan,
                            generacionSesion,
                            renovarEnServidor: true,
                            alRevertirAntesDeCerrar: revertirSeguro);

                        DateTime fechaOperacion = solicitud.FechaPago;
                        bool tieneEsquema005 = TieneEsquemaComprobantes(conn, transaccion);

                        // 1. Consultar miembro bajo bloqueo transaccional (UPDLOCK) para serializar cobros sobre el mismo socio
                        DateTime? fechaInicioActual = null;
                        DateTime? fechaFinActual = null;
                        long? idMembresiaActual = null;
                        long? vigenciaPagoIdActual = null;
                        string nombreSocio = string.Empty;
                        bool miembroExiste = false;
                        bool guardaVigenciaPrevia = TieneVigenciaPrevia(conn, transaccion);

                        string queryMiembro = "SELECT FechaInicio, FechaFin, nombre, idMembresia, " + (guardaVigenciaPrevia ? "VigenciaPagoId" : "CAST(NULL AS BIGINT)") +
                            " FROM Miembros WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMiembro";
                        using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, conn, transaccion))
                        {
                            cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    miembroExiste = true;
                                    if (!reader.IsDBNull(0))
                                        fechaInicioActual = reader.GetDateTime(0);
                                    if (!reader.IsDBNull(1))
                                        fechaFinActual = reader.GetDateTime(1);
                                    if (!reader.IsDBNull(2))
                                        nombreSocio = reader.GetString(2);
                                    if (!reader.IsDBNull(3))
                                        idMembresiaActual = reader.GetInt64(3);
                                    if (!reader.IsDBNull(4))
                                        vigenciaPagoIdActual = reader.GetInt64(4);
                                }
                            }
                        }

                        // 2. Comprobar si esta ReferenciaOperacion ya fue confirmada previamente (reintento idempotente,
                        //    incluso si el socio fue dado de baja posteriormente o el plan cambió después de confirmarse)
                        PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(conn, transaccion, solicitud.ReferenciaOperacion, tieneEsquema005);
                        if (pagoExistente != null)
                        {
                            ValidarConsistenciaReintento(conn, transaccion, solicitud, pagoExistente, miembroExiste);
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearReintento(
                                pagoExistente,
                                pagoExistente.VigenciaInicioHistorico ?? fechaInicioActual,
                                pagoExistente.VigenciaFinHistorico ?? fechaFinActual);
                        }

                        if (ReferenciaEstaAnuladaInterno(conn, transaccion, solicitud.ReferenciaOperacion))
                        {
                            transaccion.Rollback();
                            throw CrearExcepcionReferenciaAnulada(solicitud.ReferenciaOperacion);
                        }

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearRechazado("No se encontró el socio indicado.");
                        }

                        if (fechaRechazada != null)
                        {
                            transaccion.Rollback();
                            throw FechaCobro.Denegar(fechaRechazada, "Cobrar plan de membresía", operador);
                        }

                        // Con el socio bloqueado ya no puede entrar otro cobro suyo: es la comprobación definitiva. Va después del
                        // reintento idempotente, que devuelve su pago sin pasar por aquí.
                        if (cobrosReconocidos != null)
                        {
                            bool tieneEmisiones = TieneTablaReferenciasEmitidas(conn, transaccion);
                            DateTime desde = LeerInicioVentanaCobros(conn, transaccion, solicitud.IdMiembro, solicitud.ReferenciaOperacion, tieneEmisiones);
                            AvisoCobroPrevio sinReconocer = new AvisoCobroPrevio(
                                LeerCobrosRecientes(conn, transaccion, solicitud.IdMiembro, solicitud.ReferenciaOperacion, desde, tieneEmisiones, tieneEsquema005),
                                null).Sin(cobrosReconocidos, referencia => false);
                            if (sinReconocer != null)
                            {
                                transaccion.Rollback();
                                throw new CobroPrevioSinReconocerException(sinReconocer);
                            }
                        }

                        ExigirEsquemaPeriodos(conn, transaccion, solicitud.Periodos);

                        string medioPagoFinal = null;
                        if (tieneEsquema005)
                        {
                            if (string.IsNullOrWhiteSpace(solicitud.MedioPago))
                            {
                                transaccion.Rollback();
                                throw new ArgumentException(
                                    "El medio de pago es obligatorio. Opciones permitidas: " + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ".",
                                    nameof(solicitud));
                            }

                            if (solicitud.PlanMostrado == null)
                            {
                                transaccion.Rollback();
                                throw new ArgumentException(
                                    "Se requiere la instantánea del resumen previo (PlanMostrado) antes de confirmar el cobro.",
                                    nameof(solicitud));
                            }

                            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
                            {
                                transaccion.Rollback();
                                throw new InvalidOperationException("El cobro requiere un operador autenticado válido.");
                            }

                            medioPagoFinal = MedioPagoCatalogo.NormalizarYValidar(solicitud.MedioPago);
                        }
                        else if (!string.IsNullOrWhiteSpace(solicitud.MedioPago))
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException(
                                "La base de datos requiere aplicar database/migrations/005_comprobantes.sql para registrar el medio de pago y emitir comprobantes internos.");
                        }

                        // 3. Consultar duración, unidad, precio y nombre de la membresía activa bajo la transacción
                        int duracion = 0;
                        string unidadDuracion = "Meses";
                        decimal precioMembresia = 0m;
                        string nombreMembresia = string.Empty;
                        bool membresiaExiste = false;

                        const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM Membresias WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMembresia AND activa = 1";
                        using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, conn, transaccion))
                        {
                            cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    membresiaExiste = true;
                                    duracion = reader.GetInt32(0);
                                    unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                                    if (!reader.IsDBNull(2))
                                        precioMembresia = reader.GetDecimal(2);
                                    if (!reader.IsDBNull(3))
                                        nombreMembresia = reader.GetString(3);
                                }
                            }
                        }

                        if (!membresiaExiste)
                        {
                            transaccion.Rollback();
                            if (solicitud.PlanMostrado != null)
                            {
                                throw new PlanModificadoDuranteCobroException(
                                    solicitud.IdMembresia,
                                    "El plan seleccionado fue retirado o dejó de estar activo mientras se confirmaba el cobro. Selecciona otro plan disponible y vuelve a confirmar.",
                                    null);
                            }

                            return ResultadoRegistroPago.CrearRechazado("El plan de membresía no existe o fue retirado.");
                        }

                        if (duracion <= 0)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                        }

                        string nombreSocioHistorico = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + solicitud.IdMiembro : nombreSocio.Trim();
                        string nombrePlanHistorico = string.IsNullOrWhiteSpace(nombreMembresia) ? "Plan #" + solicitud.IdMembresia : nombreMembresia.Trim();
                        string unidadDuracionHistorico = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                        int periodos = solicitud.Periodos;
                        // Con resumen, el importe de la solicitud ya es precio mostrado × periodos y 4b exige que ese precio siga vigente.
                        decimal montoFinal = solicitud.Monto ?? precioMembresia * periodos;
                        CobroReferencia.ValidarMonto(montoFinal);
                        CobroReferencia.ValidarMonto(precioMembresia);

                        // 4. Calcular vigencia atómicamente dentro de la transacción (un encadenamiento por periodo)
                        var (nuevaFechaInicio, nuevaFechaFin) = VigenciaCalculador.CalcularVigenciaPeriodos(
                            fechaInicioActual,
                            fechaFinActual,
                            fechaOperacion,
                            duracion,
                            unidadDuracionHistorico,
                            periodos);

                        // 4b. Si se mostró un resumen previo, comprobar que el plan y la vigencia no hayan cambiado
                        //     en el servidor antes de persistir el cobro. Si cambiaron, revertir y exigir reconfirmación.
                        if (solicitud.PlanMostrado != null)
                        {
                            string motivoCambio = EvaluarDiferenciasPlanMostrado(
                                solicitud.PlanMostrado,
                                nombrePlanHistorico,
                                precioMembresia,
                                duracion,
                                unidadDuracionHistorico,
                                nuevaFechaInicio,
                                nuevaFechaFin);

                            if (motivoCambio != null)
                            {
                                ResumenCobro resumenActualizado = new ResumenCobro(
                                    solicitud.IdMiembro,
                                    nombreSocioHistorico,
                                    solicitud.IdMembresia,
                                    nombrePlanHistorico,
                                    precioMembresia,
                                    duracion,
                                    unidadDuracionHistorico,
                                    fechaOperacion,
                                    fechaInicioActual,
                                    fechaFinActual,
                                    nuevaFechaInicio,
                                    nuevaFechaFin,
                                    periodos);

                                transaccion.Rollback();
                                throw new PlanModificadoDuranteCobroException(
                                    solicitud.IdMembresia,
                                    motivoCambio,
                                    resumenActualizado);
                            }
                        }

                        // 5. Insertar registro en dbo.Pagos con socio, referencia única y snapshots históricos (socio, plan, medio, operador, vigencia)
                        //    El índice UNIQUE UX_Pagos_ReferenciaOperacion en SQL Server es la garantía final contra duplicados.
                        //    Hora real (#135): si la fecha del cobro es hoy sin hora (00:00:00), guarda la hora actual del gimnasio sin alterar
                        //    la vigencia ya calculada ni inventar hora para fechas distintas de hoy.
                        DateTime fechaPagoGuardada = FechaCobro.CompletarHoraSiEsHoy(conn, transaccion, fechaOperacion);
                        long idPagoInsertado = 0L;
                        string folioComprobante = null;
                        long? operadorIdFinal = operador != null ? (long?)operador.Id : null;
                        string operadorUsuarioFinal = operador != null ? operador.Usuario : null;
                        string operadorNombreFinal = operador != null
                            ? (string.IsNullOrWhiteSpace(operador.NombreCompleto) ? operador.Usuario : operador.NombreCompleto.Trim())
                            : null;

                        bool tieneAplicaVigencia = TieneColumnaAplicaVigencia(conn, transaccion);

                        // Un solo periodo usa el mismo INSERT de siempre (valor por defecto 1), también en una base sin la 014.
                        string columnaPeriodos = periodos > 1 ? ", Periodos" : string.Empty;
                        string valorPeriodos = periodos > 1 ? ", @Periodos" : string.Empty;

                        // La vigencia que encontró este cobro, para poder deshacerlo (migración 018). La 018 exige las anteriores: basta añadirla al
                        // INSERT con AplicaVigencia.
                        string columnasPrevias = guardaVigenciaPrevia
                            ? ", VigenciaInicioPrevia, VigenciaFinPrevia, IdMembresiaPrevia, VigenciaPagoIdPrevio, VigenciaPreviaGuardada" : string.Empty;
                        string valoresPrevios = guardaVigenciaPrevia ? ", @InicioPrevio, @FinPrevio, @MembresiaPrevia, @PagoPrevio, 1" : string.Empty;

                        if (tieneEsquema005)
                        {
                            string insertPago005 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico,
                                     VigenciaInicioHistorico, VigenciaFinHistorico, AplicaVigencia" + columnaPeriodos + columnasPrevias + @")
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico,
                                     @VigenciaInicioHistorico, @VigenciaFinHistorico, 1" + valorPeriodos + valoresPrevios + ")"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico,
                                     VigenciaInicioHistorico, VigenciaFinHistorico" + columnaPeriodos + @")
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico,
                                     @VigenciaInicioHistorico, @VigenciaFinHistorico" + valorPeriodos + ")";

                            using (SqlCommand cmdPago = new SqlCommand(insertPago005, conn, transaccion))
                            {
                                cmdPago.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmdPago.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmdPago.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaPagoGuardada;

                                SqlParameter pMonto = cmdPago.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmdPago.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmdPago.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmdPago.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmdPago.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmdPago.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmdPago.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;
                                cmdPago.Parameters.Add("@MedioPago", SqlDbType.NVarChar, MedioPagoCatalogo.LongitudMaxima).Value = medioPagoFinal;
                                cmdPago.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = operadorIdFinal.HasValue ? (object)operadorIdFinal.Value : DBNull.Value;
                                cmdPago.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = !string.IsNullOrWhiteSpace(operadorUsuarioFinal) ? (object)operadorUsuarioFinal : DBNull.Value;
                                cmdPago.Parameters.Add("@OperadorNombreHistorico", SqlDbType.NVarChar, 120).Value = !string.IsNullOrWhiteSpace(operadorNombreFinal) ? (object)operadorNombreFinal : DBNull.Value;
                                cmdPago.Parameters.Add("@VigenciaInicioHistorico", SqlDbType.DateTime).Value = nuevaFechaInicio;
                                cmdPago.Parameters.Add("@VigenciaFinHistorico", SqlDbType.DateTime).Value = nuevaFechaFin;
                                if (periodos > 1)
                                {
                                    cmdPago.Parameters.Add("@Periodos", SqlDbType.Int).Value = periodos;
                                }

                                if (guardaVigenciaPrevia)
                                {
                                    cmdPago.Parameters.Add("@InicioPrevio", SqlDbType.DateTime).Value = (object)fechaInicioActual ?? DBNull.Value;
                                    cmdPago.Parameters.Add("@FinPrevio", SqlDbType.DateTime).Value = (object)fechaFinActual ?? DBNull.Value;
                                    cmdPago.Parameters.Add("@MembresiaPrevia", SqlDbType.BigInt).Value = (object)idMembresiaActual ?? DBNull.Value;
                                    cmdPago.Parameters.Add("@PagoPrevio", SqlDbType.BigInt).Value = (object)vigenciaPagoIdActual ?? DBNull.Value;
                                }

                                using (SqlDataReader reader = cmdPago.ExecuteReader())
                                {
                                    if (reader.Read())
                                    {
                                        idPagoInsertado = reader.GetInt64(0);
                                        folioComprobante = reader.IsDBNull(1) ? FolioComprobante.Formatear(idPagoInsertado) : reader.GetString(1);
                                    }
                                }
                            }
                        }
                        else
                        {
                            string insertPago003 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     AplicaVigencia)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     1)"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico)";

                            using (SqlCommand cmdPago = new SqlCommand(insertPago003, conn, transaccion))
                            {
                                cmdPago.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmdPago.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmdPago.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaPagoGuardada;

                                SqlParameter pMonto = cmdPago.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmdPago.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmdPago.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmdPago.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmdPago.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmdPago.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmdPago.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;

                                object insertedPago = cmdPago.ExecuteScalar();
                                idPagoInsertado = insertedPago != null && insertedPago != DBNull.Value ? Convert.ToInt64(insertedPago) : 0L;
                                folioComprobante = null;
                            }
                        }

                        if (idPagoInsertado <= 0)
                        {
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearRechazado("No se obtuvo un identificador válido para el pago insertado.");
                        }

                        // 6. Actualizar fechas, membresía, estado 'Activo' y, con la 018, qué pago dio esta vigencia
                        string updateMiembro = @"
                            UPDATE Miembros
                            SET FechaInicio = @Inicio,
                                FechaFin = @Fin,
                                IdMembresia = @IdMembresia,
                                Estado = 'Activo'" + (guardaVigenciaPrevia ? ", VigenciaPagoId = @IdPago" : string.Empty) + @"
                            WHERE Id = @IdMiembro";

                        using (SqlCommand cmdUpdate = new SqlCommand(updateMiembro, conn, transaccion))
                        {
                            cmdUpdate.Parameters.Add("@Inicio", SqlDbType.DateTime).Value = nuevaFechaInicio;
                            cmdUpdate.Parameters.Add("@Fin", SqlDbType.DateTime).Value = nuevaFechaFin;
                            cmdUpdate.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            cmdUpdate.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            if (guardaVigenciaPrevia)
                            {
                                cmdUpdate.Parameters.Add("@IdPago", SqlDbType.BigInt).Value = idPagoInsertado;
                            }

                            int rowsUpdated = cmdUpdate.ExecuteNonQuery();
                            if (rowsUpdated <= 0)
                            {
                                transaccion.Rollback();
                                return ResultadoRegistroPago.CrearRechazado("No se actualizó la vigencia del socio.");
                            }
                        }

                        // 7. Registrar auditoría COBRO_PLAN dentro de la misma transacción atómica
                        string sufijoComprobante = tieneEsquema005
                            ? string.Format(CultureInfo.InvariantCulture, "; MedioPago={0}; Folio={1}", medioPagoFinal, folioComprobante)
                            : string.Empty;
                        if (periodos > 1)
                        {
                            sufijoComprobante += string.Format(CultureInfo.InvariantCulture, "; Periodos={0}; PrecioPorPeriodo={1:0.00}", periodos, precioMembresia);
                        }

                        string detalleCobro = string.Format(
                            CultureInfo.InvariantCulture,
                            "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}; Ref={5}{6}",
                            solicitud.IdMiembro,
                            solicitud.IdMembresia,
                            nombrePlanHistorico,
                            montoFinal,
                            fechaPagoGuardada,
                            solicitud.ReferenciaOperacion,
                            sufijoComprobante);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroPlan,
                            entidad: "Pago",
                            entidadId: idPagoInsertado,
                            motivo: null,
                            detalle: detalleCobro,
                            resultado: ResultadoAuditoria.Exitoso,
                            fechaUtc: LeerHoraServidorUtc(conn, transaccion),
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);

                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador,
                            generacionSesion,
                            PermisoOperacion.CobrarPlan,
                            () => transaccion.Commit(),
                            revertirSeguro);

                        PagoRegistrado pagoRegistrado = new PagoRegistrado
                        {
                            Id = idPagoInsertado,
                            IdMiembro = solicitud.IdMiembro,
                            IdMembresia = solicitud.IdMembresia,
                            Fecha = fechaPagoGuardada,
                            Monto = montoFinal,
                            ReferenciaOperacion = solicitud.ReferenciaOperacion,
                            NombreSocioHistorico = nombreSocioHistorico,
                            NombrePlanHistorico = nombrePlanHistorico,
                            PrecioPlanHistorico = precioMembresia,
                            DuracionPlanHistorico = duracion,
                            UnidadDuracionHistorico = unidadDuracionHistorico,
                            MedioPago = medioPagoFinal,
                            OperadorId = tieneEsquema005 ? operadorIdFinal : null,
                            OperadorUsuario = tieneEsquema005 ? operadorUsuarioFinal : null,
                            OperadorNombreHistorico = tieneEsquema005 ? operadorNombreFinal : null,
                            VigenciaInicioHistorico = tieneEsquema005 ? (DateTime?)nuevaFechaInicio : null,
                            VigenciaFinHistorico = tieneEsquema005 ? (DateTime?)nuevaFechaFin : null,
                            FolioComprobante = folioComprobante,
                            Periodos = periodos
                        };

                        FechaCobro.Olvidar(solicitud.ReferenciaOperacion);
                        NotificadorCambioMiembro.Notificar();
                        return ResultadoRegistroPago.CrearNuevo(pagoRegistrado, nuevaFechaInicio, nuevaFechaFin);
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        try { transaccion.Rollback(); } catch { }
                        violacionUnicidad = true;
                        excepcionUnicidad = ex;
                    }
                    catch (Exception)
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }

            if (violacionUnicidad)
            {
                return RecuperarPagoTrasViolacionUnicidad(solicitud, excepcionUnicidad);
            }

            return ResultadoRegistroPago.CrearRechazado("No se pudo completar el registro del cobro.");
        }

        private static string EvaluarDiferenciasPlanMostrado(
            InstantaneaPlanMostrado mostrado,
            string nombreActual,
            decimal precioActual,
            int duracionActual,
            string unidadActual,
            DateTime vigenciaInicioActual,
            DateTime vigenciaFinActual)
        {
            List<string> cambios = new List<string>();

            if (precioActual != mostrado.PrecioPlan)
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "precio ({0:0.00} → {1:0.00})",
                    mostrado.PrecioPlan,
                    precioActual));
            }

            if (duracionActual != mostrado.DuracionPlan ||
                !string.Equals(unidadActual, mostrado.UnidadDuracion, StringComparison.OrdinalIgnoreCase))
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "duración ({0} {1} → {2} {3})",
                    mostrado.DuracionPlan,
                    mostrado.UnidadDuracion,
                    duracionActual,
                    unidadActual));
            }

            if (!string.Equals(nombreActual, mostrado.NombrePlan, StringComparison.Ordinal))
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "nombre ('{0}' → '{1}')",
                    mostrado.NombrePlan,
                    nombreActual));
            }

            if (mostrado.NuevaVigenciaFin.HasValue && vigenciaFinActual != mostrado.NuevaVigenciaFin.Value)
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "vigencia final ({0:dd/MM/yyyy} → {1:dd/MM/yyyy})",
                    mostrado.NuevaVigenciaFin.Value,
                    vigenciaFinActual));
            }
            else if (mostrado.NuevaVigenciaInicio.HasValue && vigenciaInicioActual != mostrado.NuevaVigenciaInicio.Value)
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "vigencia inicial ({0:dd/MM/yyyy} → {1:dd/MM/yyyy})",
                    mostrado.NuevaVigenciaInicio.Value,
                    vigenciaInicioActual));
            }

            if (cambios.Count == 0)
            {
                return null;
            }

            return "El plan o la vigencia cambiaron desde que se mostró el resumen: "
                + string.Join(", ", cambios)
                + ". No se realizó el cobro; revisa el resumen actualizado y vuelve a confirmar.";
        }

        /// <summary>
        /// Registra en el servidor (dbo.ReferenciasCobroEmitidas, migración 007) la titularidad de una
        /// referencia de cobro antes del primer intento, de modo que ningún otro socio pueda anularla ni
        /// apropiarse de ella si el intento se revierte o queda con resultado incierto.
        /// Con <paramref name="fechaPago"/> comprueba antes que el operador pueda cobrar con esa fecha (#78): si no, no emite nada, salvo que la referencia ya esté pagada.
        /// </summary>
        public string RegistrarReferenciaPendiente(long idMiembro, string referenciaOperacion, DateTime? fechaPago = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Registrar referencia pendiente de cobro",
                SesionEsperada);
            long generacionSesion = SesionEsperada ?? SesionOperador.ObtenerGeneracionSiCoincide(operador);
            if (generacionSesion <= 0)
            {
                Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarPlan);
            }

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            string referencia = CobroReferencia.Normalizar(referenciaOperacion);
            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
            {
                throw new InvalidOperationException("El registro de referencia requiere un operador autenticado válido.");
            }

            FechaCobroNoPermitidaException fechaRechazada = fechaPago.HasValue
                ? FechaCobro.EvaluarReferencia(connectionString, operador, idMiembro, referencia, fechaPago.Value)
                : null;
            if (fechaRechazada != null)
            {
                // Otro intento pudo confirmarla entretanto: ya no hay nada que emitir y el cobro devolverá ese pago. Si no se puede
                // comprobar, se propaga ese error y no un rechazo «sin cargo».
                if (VerificarPagoPendiente(idMiembro, referencia) != null)
                {
                    return referencia;
                }

                throw FechaCobro.Denegar(fechaRechazada, "Registrar referencia pendiente de cobro", operador);
            }

            AsegurarReferenciaEmitidaInterno(idMiembro, referencia, operador, generacionSesion, exigirSocioExistente: true);
            return referencia;
        }

        /// <summary>
        /// Emite la referencia en una transacción propia (independiente de la del cobro). El procedimiento valida el token de la
        /// sesión antes de insertar y obtiene de él el operador (#69), y se confirma con la misma comprobación final que los
        /// cobros: una sesión revocada o cerrada no deja filas en dbo.ReferenciasCobroEmitidas (#47). Si la referencia ya
        /// estaba emitida para el socio, no escribe nada.
        /// </summary>
        private void AsegurarReferenciaEmitidaInterno(
            long idMiembro,
            string referencia,
            OperadorAutenticado operador,
            long generacionSesion,
            bool exigirSocioExistente)
        {
            if (idMiembro <= 0 || string.IsNullOrWhiteSpace(referencia))
            {
                return;
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                if (!TieneTablaReferenciasEmitidas(conn, null))
                {
                    return;
                }

                ExigirProcedimientosReferenciaConSesion(conn, null, "no se registró la referencia ni ningún cobro");

                if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
                {
                    return;
                }

                // Delegar siempre al procedimiento en servidor para comprobar dbo.Pagos ANTES que
                // dbo.ReferenciasCobroEmitidas (#69 punto 2): así una emisión histórica contradictoria
                // nunca bloquea el reintento legítimo del socio que realmente pagó.
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarPlan, revertirSeguro);

                        string estado = null;
                        using (SqlCommand cmdProc = new SqlCommand("dbo.usp_ReferenciaCobro_Emitir", conn, transaccion))
                        {
                            cmdProc.CommandType = CommandType.StoredProcedure;
                            cmdProc.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, 64).Value = referencia;
                            cmdProc.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            cmdProc.Parameters.Add("@ExigirSocioExistente", SqlDbType.Bit).Value = exigirSocioExistente;
                            SqlParameter pEstado = cmdProc.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                            pEstado.Direction = ParameterDirection.Output;
                            Autorizacion.EjecutarConTokenSesion(cmdProc, operador, PermisoOperacion.CobrarPlan, generacionSesion, revertirSeguro);
                            estado = pEstado.Value as string;
                        }

                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador,
                            generacionSesion,
                            PermisoOperacion.CobrarPlan,
                            () => transaccion.Commit(),
                            revertirSeguro);

                        if (string.Equals(estado, "EMITIDA", StringComparison.Ordinal) || string.Equals(estado, "YA_EMITIDA", StringComparison.Ordinal))
                        {
                            _ultimaReferenciaEmitida = Tuple.Create(idMiembro, referencia);
                        }
                    }
                    catch (SqlException ex) when (ex.Number == 50075 || ex.Number == 50076)
                    {
                        revertirSeguro();
                        throw new ConflictoReferenciaOperacionException(referencia, ex.Message);
                    }
                    catch (SqlException ex) when (ex.Number == 50073 || ex.Number == 50074)
                    {
                        revertirSeguro();
                        throw new InvalidOperationException(ex.Message, ex);
                    }
                    catch (SqlException ex) when (ex.Number == 50072)
                    {
                        revertirSeguro();
                        throw new ArgumentException(ex.Message, ex);
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        revertirSeguro();
                        long? socioConcurrente = LeerSocioReferenciaEmitida(conn, null, referencia, conBloqueoActualizacion: false);
                        if (socioConcurrente.HasValue && socioConcurrente.Value != idMiembro)
                        {
                            throw new ConflictoReferenciaOperacionException(
                                referencia,
                                "La referencia de operación pertenece a otro socio.");
                        }
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }
            }
        }

        private bool YaEmitidaPorEstaInstancia(long idMiembro, string referencia)
        {
            Tuple<long, string> emitida = _ultimaReferenciaEmitida;
            return emitida != null && emitida.Item1 == idMiembro && string.Equals(emitida.Item2, referencia, StringComparison.Ordinal);
        }

        private static bool TieneTablaReferenciasEmitidas(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand(
                "SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NOT NULL THEN 1 ELSE 0 END;",
                conn,
                transaccion))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        /// <summary>
        /// Con la titularidad (007) en la base, los procedimientos deben ser los de la migración 010, que exigen el token de la
        /// sesión. Si faltan, son los anteriores o el rol no puede ejecutarlos, se falla cerrado: nunca se cobra sin vincular la
        /// referencia ni se llama a una versión que confíe en el operador declarado (#69).
        /// </summary>
        private static void ExigirProcedimientosReferenciaConSesion(SqlConnection conn, SqlTransaction transaccion, string consecuencia)
        {
            using (SqlCommand cmd = new SqlCommand(
                "SELECT COUNT(*) FROM sys.parameters WHERE name = N'@TokenSesion' AND object_id IN (" +
                "OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P'));",
                conn,
                transaccion))
            {
                if (Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 2)
                {
                    return;
                }
            }

            throw new EsquemaIncompletoException(
                MigracionReferenciasConSesion,
                "Esquema incompleto: los procedimientos de emisión y anulación de referencias de cobro no exigen la sesión del operador. " +
                "Aplica database/migrations/" + MigracionReferenciasConSesion + "; " + consecuencia + ".");
        }

        private static long? LeerSocioReferenciaEmitida(
            SqlConnection conn,
            SqlTransaction transaccion,
            string referencia,
            bool conBloqueoActualizacion)
        {
            string hint = conBloqueoActualizacion ? "UPDLOCK, HOLDLOCK" : "READCOMMITTEDLOCK";
            string sql = "SELECT IdMiembro FROM dbo.ReferenciasCobroEmitidas WITH (" + hint + ") WHERE ReferenciaOperacion = @Ref;";
            using (SqlCommand cmd = new SqlCommand(sql, conn, transaccion))
            {
                cmd.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                object res = cmd.ExecuteScalar();
                return res != null && res != DBNull.Value
                    ? (long?)Convert.ToInt64(res, CultureInfo.InvariantCulture)
                    : null;
            }
        }

        /// <summary>
        /// Anula definitivamente en el servidor la referencia de un cobro pendiente sin resolver
        /// (por ejemplo, el intento en efectivo se revirtió y el socio decide pagar con tarjeta o cancelar).
        /// En una sola transacción: revalida la sesión en el servidor, bloquea al socio (UPDLOCK, igual que RegistrarPago), busca el pago con
        /// UPDLOCK + HOLDLOCK (lectura bloqueante también bajo READ_COMMITTED_SNAPSHOT, que espera a un cobro
        /// en curso con esa referencia e impide que se inserte después), valida titularidad (auditoría
        /// COBRO_PLAN si IdMiembro es NULL y dbo.ReferenciasCobroEmitidas si no hay pago), y solo si corresponde
        /// al socio inserta la fila en dbo.ReferenciasCobroAnuladas y la auditoría COBRO_ANULAR_REFERENCIA.
        /// Si el pago ya existe, no anula y devuelve el pago para mostrar su comprobante.
        /// Como los cobros, solo confirma si la misma sesión sigue abierta y vigente al hacer COMMIT (#47).
        /// Con deOtroIntento (la referencia no es la pendiente de este programa) no anula una recién emitida y lanza
        /// ReferenciaRecienEmitidaException: otro puesto puede estar cobrando con ella (#107).
        /// </summary>
        public ResultadoAnulacionReferencia AnularReferenciaPendiente(long idMiembro, string referenciaOperacion, string motivo, bool deOtroIntento = false)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Anular cobro pendiente",
                SesionEsperada);
            long generacionSesion = SesionEsperada ?? SesionOperador.ObtenerGeneracionSiCoincide(operador);
            if (generacionSesion <= 0)
            {
                Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarPlan);
            }

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            string referencia = CobroReferencia.Normalizar(referenciaOperacion);
            string motivoLimpio = AuditoriaSanitizador.Sanitizar(motivo, 250) ?? string.Empty;
            if (motivoLimpio.Length < 3)
            {
                throw new ArgumentException("Indica el motivo de la anulación (mínimo 3 caracteres).", nameof(motivo));
            }

            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
            {
                throw new InvalidOperationException("La anulación requiere un operador autenticado válido.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // 0. Revalidar la sesión dentro de la transacción en el orden canónico (Operadores -> SesionesOperador -> Miembros)
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarPlan, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn,
                            transaccion,
                            operador,
                            PermisoOperacion.CobrarPlan,
                            generacionSesion,
                            renovarEnServidor: true,
                            alRevertirAntesDeCerrar: revertirSeguro);

                        if (!TieneEsquemaAnulaciones(conn, transaccion))
                        {
                            throw new InvalidOperationException(
                                "La base de datos requiere aplicar database/migrations/005_comprobantes.sql (dbo.ReferenciasCobroAnuladas) para anular cobros pendientes.");
                        }

                        // 1. Serializar con cualquier cobro del mismo socio (RegistrarPago toma el mismo UPDLOCK)
                        bool miembroExiste;
                        using (SqlCommand cmdLock = new SqlCommand("SELECT id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro;", conn, transaccion))
                        {
                            cmdLock.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            object resMiembro = cmdLock.ExecuteScalar();
                            miembroExiste = resMiembro != null && resMiembro != DBNull.Value;
                        }

                        // 2. Lectura bloqueante del pago por referencia (espera a un INSERT no confirmado y
                        //    mantiene el rango bloqueado hasta el COMMIT para que no se inserte después).
                        //    Se evalúa ANTES de exigir la migración 007: en una base con 005 sin 007, si el pago
                        //    ya existe se devuelve primero su comprobante al titular sin necesidad de anular nada.
                        bool pagoExiste;
                        using (SqlCommand cmdPago = new SqlCommand(
                            "SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref) THEN 1 ELSE 0 END;",
                            conn,
                            transaccion))
                        {
                            cmdPago.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                            pagoExiste = Convert.ToInt32(cmdPago.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
                        }

                        if (pagoExiste)
                        {
                            PagoRegistrado pago = LeerPagoPorReferenciaInterno(conn, transaccion, referencia, true);
                            bool socioCoincide = SocioCoincideConPago(conn, transaccion, pago, idMiembro, miembroExiste);
                            transaccion.Rollback();
                            if (!socioCoincide)
                            {
                                throw new ConflictoReferenciaOperacionException(
                                    referencia,
                                    "La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.");
                            }

                            return ResultadoAnulacionReferencia.Crear(EstadoAnulacionReferencia.YaRegistrado, referencia, null, pago);
                        }

                        // 3. Sin el esquema completo de titularidad (tabla de la 007 y procedimientos de la 010) no hay forma
                        //    de comprobar en el servidor que la referencia pertenece a este socio: fallar cerrado en lugar
                        //    de permitir anulaciones cruzadas en una actualización parcial (005 aplicada sin 007 o sin 010).
                        if (!TieneTablaReferenciasEmitidas(conn, transaccion))
                        {
                            transaccion.Rollback();
                            throw new EsquemaIncompletoException(
                                "007_anulacion_titularidad.sql",
                                "Esquema incompleto: la base de datos no tiene la migración 007 (dbo.ReferenciasCobroEmitidas). " +
                                "Aplica database/migrations/007_anulacion_titularidad.sql y las posteriores antes de anular cobros pendientes; no se anuló nada.");
                        }

                        ExigirProcedimientosReferenciaConSesion(conn, transaccion, "no se anuló nada");

                        if (deOtroIntento)
                        {
                            using (SqlCommand cmdReciente = new SqlCommand(
                                "SELECT " + CondicionRecienEmitida + " FROM dbo.ReferenciasCobroEmitidas AS r WHERE r.ReferenciaOperacion = @Ref;",
                                conn,
                                transaccion))
                            {
                                cmdReciente.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                                if (Convert.ToInt32(cmdReciente.ExecuteScalar(), CultureInfo.InvariantCulture) == 1)
                                {
                                    throw new ReferenciaRecienEmitidaException();
                                }
                            }
                        }

                        // 4. Registrar la anulación y su auditoría COBRO_ANULAR_REFERENCIA en servidor mediante el
                        //    procedimiento validado (WITH EXECUTE AS OWNER), que obtiene el operador del token de la sesión y
                        //    también refuerza titularidad y bloqueos.
                        long? idAnulacion = null;
                        string estadoProc = null;
                        try
                        {
                            using (SqlCommand cmdProc = new SqlCommand("dbo.usp_ReferenciaCobro_Anular", conn, transaccion))
                            {
                                cmdProc.CommandType = CommandType.StoredProcedure;
                                cmdProc.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, 64).Value = referencia;
                                cmdProc.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                                cmdProc.Parameters.Add("@Motivo", SqlDbType.NVarChar, 250).Value = motivoLimpio;
                                SqlParameter pIdAnul = cmdProc.Parameters.Add("@IdAnulacion", SqlDbType.BigInt);
                                pIdAnul.Direction = ParameterDirection.Output;
                                SqlParameter pEstado = cmdProc.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                                pEstado.Direction = ParameterDirection.Output;

                                Autorizacion.EjecutarConTokenSesion(cmdProc, operador, PermisoOperacion.CobrarPlan, generacionSesion, revertirSeguro);

                                if (pIdAnul.Value != null && pIdAnul.Value != DBNull.Value)
                                {
                                    idAnulacion = Convert.ToInt64(pIdAnul.Value, CultureInfo.InvariantCulture);
                                }

                                estadoProc = pEstado.Value != null && pEstado.Value != DBNull.Value
                                    ? Convert.ToString(pEstado.Value, CultureInfo.InvariantCulture)
                                    : null;
                            }
                        }
                        catch (SqlException ex) when (ex.Number == 50075 || ex.Number == 50076 || ex.Number == 50077)
                        {
                            transaccion.Rollback();
                            throw new ConflictoReferenciaOperacionException(referencia, ex.Message);
                        }
                        catch (SqlException ex) when (ex.Number == 50073)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException(ex.Message, ex);
                        }
                        catch (SqlException ex) when (ex.Number == 50072)
                        {
                            transaccion.Rollback();
                            throw new ArgumentException(ex.Message, ex);
                        }

                        if (string.Equals(estadoProc, "YA_ANULADA", StringComparison.Ordinal))
                        {
                            transaccion.Rollback();
                            return ResultadoAnulacionReferencia.Crear(EstadoAnulacionReferencia.YaAnulada, referencia, idAnulacion, null);
                        }

                        if (string.Equals(estadoProc, "YA_REGISTRADO", StringComparison.Ordinal))
                        {
                            PagoRegistrado pago = LeerPagoPorReferenciaInterno(conn, transaccion, referencia, true);
                            transaccion.Rollback();
                            return ResultadoAnulacionReferencia.Crear(EstadoAnulacionReferencia.YaRegistrado, referencia, null, pago);
                        }

                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador,
                            generacionSesion,
                            PermisoOperacion.CobrarPlan,
                            () => transaccion.Commit(),
                            revertirSeguro);
                        return ResultadoAnulacionReferencia.Crear(EstadoAnulacionReferencia.Anulada, referencia, idAnulacion, null);
                    }
                    catch (Exception)
                    {
                        try { if (transaccion.Connection != null) transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        private static bool TieneEsquemaAnulaciones(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL THEN 1 ELSE 0 END;", conn, transaccion))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        /// <summary>
        /// Lectura bloqueante (UPDLOCK + HOLDLOCK, válida bajo RCSI) de si la referencia fue anulada:
        /// espera a una anulación en curso y mantiene el rango bloqueado hasta el fin del cobro.
        /// </summary>
        private static bool ReferenciaEstaAnuladaInterno(SqlConnection conn, SqlTransaction transaccion, string referencia)
        {
            if (string.IsNullOrWhiteSpace(referencia) || !TieneEsquemaAnulaciones(conn, transaccion))
            {
                return false;
            }

            using (SqlCommand cmd = new SqlCommand(
                "SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref) THEN 1 ELSE 0 END;",
                conn,
                transaccion))
            {
                cmd.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        private static ReferenciaCobroAnuladaException CrearExcepcionReferenciaAnulada(string referencia)
        {
            return new ReferenciaCobroAnuladaException(
                referencia,
                string.Format(
                    CultureInfo.InvariantCulture,
                    "La referencia de operación {0} fue anulada y no puede cobrarse. Prepara un resumen nuevo para registrar el cobro.",
                    referencia));
        }

        private static bool TieneEsquemaComprobantes(SqlConnection conn, SqlTransaction transaccion)
        {
            const string sql = "SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NOT NULL THEN 1 ELSE 0 END;";
            using (SqlCommand cmd = new SqlCommand(sql, conn, transaccion))
            {
                object res = cmd.ExecuteScalar();
                return res != null && res != DBNull.Value && Convert.ToInt32(res, CultureInfo.InvariantCulture) == 1;
            }
        }

        private static bool TieneColumnaPeriodos(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'Periodos') IS NOT NULL THEN 1 ELSE 0 END;", conn, transaccion))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        private static bool TieneVigenciaPrevia(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT CASE WHEN COL_LENGTH(N'dbo.Miembros', N'VigenciaPagoId') IS NOT NULL THEN 1 ELSE 0 END;", conn, transaccion))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        /// <summary>Columna de lectura de los periodos: antes de la migración 014 todo pago es de un periodo.</summary>
        private static string ColumnaPeriodos(SqlConnection conn, SqlTransaction transaccion)
        {
            return TieneColumnaPeriodos(conn, transaccion) ? "p.Periodos" : "1 AS Periodos";
        }

        /// <summary>Sin la migración 014 se sigue cobrando un periodo; varios fallan cerrados, sin escribir nada.</summary>
        private static void ExigirEsquemaPeriodos(SqlConnection conn, SqlTransaction transaccion, int periodos)
        {
            if (periodos > 1 && !TieneColumnaPeriodos(conn, transaccion))
            {
                throw new EsquemaIncompletoException(
                    MigracionPeriodos,
                    "Para cobrar varios periodos juntos falta aplicar database/migrations/" + MigracionPeriodos +
                    " en la base de datos. No se registró ningún cobro; mientras tanto puedes cobrar un solo periodo.");
            }
        }

        private static bool TieneColumnaAplicaVigencia(SqlConnection conn, SqlTransaction transaccion)
        {
            const string sql = "SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'AplicaVigencia') IS NOT NULL THEN 1 ELSE 0 END;";
            using (SqlCommand cmd = new SqlCommand(sql, conn, transaccion))
            {
                object res = cmd.ExecuteScalar();
                return res != null && res != DBNull.Value && Convert.ToInt32(res, CultureInfo.InvariantCulture) == 1;
            }
        }

        /// <summary>
        /// Consulta un pago persistido por su ReferenciaOperacion única usando lectura bloqueante
        /// (WITH READCOMMITTEDLOCK) para no devolver vacío prematuramente bajo READ_COMMITTED_SNAPSHOT
        /// mientras una transacción concurrente con la misma referencia sigue en curso.
        /// </summary>
        public PagoRegistrado ObtenerPagoPorReferencia(string referenciaOperacion)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar cobro por referencia de operación",
                SesionEsperada);

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                return LeerPagoPorReferenciaInterno(conn, null, referenciaNormalizada, tieneEsquema005);
            }
        }

        /// <summary>
        /// Verifica de forma bloqueante si una operación de cobro pendiente de un socio ya quedó confirmada.
        /// Adquiere UPDLOCK sobre la fila del socio (esperando a cualquier transacción de cobro en curso
        /// incluso antes de insertar en dbo.Pagos) y lee dbo.Pagos con WITH (READCOMMITTEDLOCK), evitando
        /// lecturas vacías prematuras bajo READ_COMMITTED_SNAPSHOT (RCSI).
        /// Devuelve null si la referencia no tiene pago y lanza ConflictoReferenciaOperacionException si el pago
        /// no es demostrablemente del socio (misma regla que el reintento y la anulación, #35), de modo que
        /// nunca se muestre el comprobante de otro socio ni el de un pago con auditoría contradictoria.
        /// </summary>
        public PagoRegistrado VerificarPagoPendiente(long idMiembro, string referenciaOperacion)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Verificar cobro pendiente con lectura confirmada",
                SesionEsperada);

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        bool tieneEsquema005 = TieneEsquemaComprobantes(conn, transaccion);

                        // Espera a cualquier RegistrarPagoIdempotente en curso sobre este socio (incluso bajo RCSI).
                        bool miembroExiste;
                        const string lockMiembro = "SELECT Id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMiembro";
                        using (SqlCommand cmdLock = new SqlCommand(lockMiembro, conn, transaccion))
                        {
                            cmdLock.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            object resMiembro = cmdLock.ExecuteScalar();
                            miembroExiste = resMiembro != null && resMiembro != DBNull.Value;
                        }

                        PagoRegistrado pago = LeerPagoPorReferenciaInterno(conn, transaccion, referenciaNormalizada, tieneEsquema005);
                        if (pago != null && !SocioCoincideConPago(conn, transaccion, pago, idMiembro, miembroExiste))
                        {
                            throw new ConflictoReferenciaOperacionException(
                                referenciaNormalizada,
                                "No se pudo demostrar que el cobro registrado con esta referencia pertenezca al socio; no se muestra su comprobante. " +
                                "Pide a administración que revise la auditoría de ese pago.");
                        }

                        transaccion.Commit();
                        return pago;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Cobros recién registrados del socio y referencias emitidas sin pago ni anulación, desde cualquier puesto o proceso (#107).
        /// Es de solo lectura y no usa la memoria del programa, así que también encuentra lo que quedó de antes de un cierre inesperado.
        /// Con <paramref name="referenciaPropia"/> (reintento de una pendiente) la excluye y cuenta las horas desde su emisión.
        /// </summary>
        public AvisoCobroPrevio ConsultarCobrosPrevios(long idMiembro, string referenciaPropia = null)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Comprobar cobros recientes del socio",
                SesionEsperada);

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            string propia = referenciaPropia == null ? string.Empty : CobroReferencia.Normalizar(referenciaPropia);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                bool tieneEmisiones = TieneTablaReferenciasEmitidas(conn, null);

                // Espera a un cobro del socio que aún no confirma (mismo UPDLOCK que el cobro, también bajo RCSI) y lo suelta enseguida.
                using (SqlCommand cmdEspera = new SqlCommand("SELECT id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro;", conn))
                {
                    cmdEspera.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    cmdEspera.ExecuteScalar();
                }

                DateTime desde = LeerInicioVentanaCobros(conn, null, idMiembro, propia, tieneEmisiones);

                // Primero las referencias y después los pagos: una que se cobre entre las dos lecturas sale repetida, nunca se pierde.
                List<ReferenciaSinResolver> referencias = new List<ReferenciaSinResolver>();
                if (tieneEmisiones)
                {
                    string sqlReferencias = @"
                        SELECT r.ReferenciaOperacion, r.FechaEmisionUtc, r.OperadorUsuario, " + CondicionRecienEmitida + @"
                        FROM dbo.ReferenciasCobroEmitidas AS r
                        WHERE r.IdMiembro = @IdMiembro
                          AND r.FechaEmisionUtc >= @Desde
                          AND r.ReferenciaOperacion <> @Propia
                          AND NOT EXISTS (SELECT 1 FROM dbo.Pagos AS p WHERE p.ReferenciaOperacion = r.ReferenciaOperacion)
                          AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas AS a WHERE a.ReferenciaOperacion = r.ReferenciaOperacion)
                        ORDER BY r.FechaEmisionUtc DESC, r.id DESC;";
                    using (SqlCommand cmd = CrearConsultaCobrosPrevios(sqlReferencias, conn, null, idMiembro, desde, propia))
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            referencias.Add(new ReferenciaSinResolver
                            {
                                ReferenciaOperacion = reader.GetString(0),
                                EmitidaUtc = reader.GetDateTime(1),
                                OperadorUsuario = reader.GetString(2),
                                PuedeEstarEnCurso = reader.GetInt32(3) == 1
                            });
                        }
                    }
                }

                List<PagoRegistrado> cobros = LeerCobrosRecientes(conn, null, idMiembro, propia, desde, tieneEmisiones, tieneEsquema005);
                return new AvisoCobroPrevio(cobros, referencias);
            }
        }

        /// <summary>
        /// Desde cuándo un cobro es reciente, siempre con la hora del servidor. Con una referencia ya emitida se cuenta desde su
        /// emisión, para que un reintento tardío también vea lo que otro puesto cobró mientras estaba pendiente.
        /// </summary>
        private static DateTime LeerInicioVentanaCobros(SqlConnection conn, SqlTransaction transaccion, long idMiembro, string referenciaPropia, bool tieneEmisiones)
        {
            string referenciaTiempo = tieneEmisiones
                ? "COALESCE((SELECT FechaEmisionUtc FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = @Propia AND IdMiembro = @IdMiembro), SYSUTCDATETIME())"
                : "SYSUTCDATETIME()";
            string sql = "SELECT CONVERT(DATETIME2(0), DATEADD(HOUR, -" + AvisoCobroPrevio.HorasVentana.ToString(CultureInfo.InvariantCulture) + ", " + referenciaTiempo + "));";
            using (SqlCommand cmd = new SqlCommand(sql, conn, transaccion))
            {
                cmd.Parameters.Add("@Propia", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referenciaPropia;
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                return (DateTime)cmd.ExecuteScalar();
            }
        }

        private static DateTime LeerHoraServidorUtc(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT SYSUTCDATETIME();", conn, transaccion))
            {
                return (DateTime)cmd.ExecuteScalar();
            }
        }

        private static List<PagoRegistrado> LeerCobrosRecientes(
            SqlConnection conn,
            SqlTransaction transaccion,
            long idMiembro,
            string referenciaPropia,
            DateTime desde,
            bool tieneEmisiones,
            bool tieneEsquema005)
        {
            // dbo.Pagos.Fecha es la fecha que elige el operador; solo lleva hora si el cobro es del mismo día (#135). El momento real lo dan la emisión de la referencia, justo
            // antes de cobrar, y la auditoría COBRO_PLAN, que además descubre un reintento cobrado mucho después de emitirse. Basta con
            // que una de las dos sea reciente. Las auditorías de versiones anteriores llevan el reloj del puesto: una hora futura es un
            // reloj adelantado y cuenta como reciente, pero se muestra la de emisión.
            string emisiones = tieneEmisiones
                ? "LEFT JOIN dbo.ReferenciasCobroEmitidas AS e ON e.ReferenciaOperacion = p.ReferenciaOperacion"
                : "CROSS JOIN (SELECT CONVERT(DATETIME2(0), NULL) AS FechaEmisionUtc) AS e";
            string filtroDevoluciones = TieneTablaDevoluciones(conn, transaccion)
                ? "\n                  AND NOT EXISTS (SELECT 1 FROM dbo.PagosDevoluciones AS d WHERE d.PagoId = p.id)"
                : string.Empty;
            string sql = @"
                SELECT p.ReferenciaOperacion,
                       CASE WHEN e.FechaEmisionUtc IS NULL OR (a.FechaUtc >= e.FechaEmisionUtc AND a.FechaUtc <= CONVERT(DATETIME2(0), SYSUTCDATETIME()))
                            THEN a.FechaUtc ELSE e.FechaEmisionUtc END AS RegistradoUtc
                FROM dbo.Pagos AS p
                " + emisiones + @"
                LEFT JOIN (SELECT entidadId, MIN(fechaUtc) AS FechaUtc
                           FROM dbo.AuditoriaOperaciones
                           WHERE fechaUtc >= @Desde AND operacion = N'COBRO_PLAN' AND entidad = N'Pago'
                           GROUP BY entidadId) AS a ON a.entidadId = p.id
                WHERE p.IdMiembro = @IdMiembro
                  AND p.ReferenciaOperacion <> @Propia
                  AND (e.FechaEmisionUtc >= @Desde OR a.FechaUtc IS NOT NULL)" + filtroDevoluciones + @"
                ORDER BY p.id DESC;";
            List<KeyValuePair<string, DateTime>> encontrados = new List<KeyValuePair<string, DateTime>>();
            using (SqlCommand cmd = CrearConsultaCobrosPrevios(sql, conn, transaccion, idMiembro, desde, referenciaPropia))
            using (SqlDataReader reader = cmd.ExecuteReader())
            {
                while (reader.Read())
                {
                    encontrados.Add(new KeyValuePair<string, DateTime>(reader.GetString(0), reader.GetDateTime(1)));
                }
            }

            List<PagoRegistrado> cobros = new List<PagoRegistrado>();
            foreach (KeyValuePair<string, DateTime> encontrado in encontrados)
            {
                PagoRegistrado pago = LeerPagoPorReferenciaInterno(conn, transaccion, encontrado.Key, tieneEsquema005);
                if (pago != null)
                {
                    pago.RegistradoUtc = encontrado.Value;
                    cobros.Add(pago);
                }
            }

            return cobros;
        }

        private static SqlCommand CrearConsultaCobrosPrevios(string sql, SqlConnection conn, SqlTransaction transaccion, long idMiembro, DateTime desde, string referenciaPropia)
        {
            SqlCommand cmd = new SqlCommand(sql, conn, transaccion);
            cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
            cmd.Parameters.Add("@Desde", SqlDbType.DateTime2).Value = desde;
            cmd.Parameters.Add("@Propia", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referenciaPropia;
            return cmd;
        }

        /// <summary>
        /// Consulta el historial de pagos vinculados a un socio ordenados del más reciente al más antiguo.
        /// Reservado a administración (PermisoOperacion.VerReportesIngresos, igual que los reportes de #24).
        /// </summary>
        public List<PagoRegistrado> ObtenerPagosPorMiembro(long idMiembro)
        {
            Autorizacion.Exigir(
                PermisoOperacion.VerReportesIngresos,
                "Consultar historial de pagos del socio");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            List<PagoRegistrado> lista = new List<PagoRegistrado>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                string query = tieneEsquema005
                    ? @"
                    SELECT
                        p.id,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.Fecha,
                        p.Monto,
                        p.ReferenciaOperacion,
                        p.NombreSocioHistorico,
                        COALESCE(p.NombrePlanHistorico, m.nombre) AS NombrePlanHistorico,
                        p.PrecioPlanHistorico,
                        p.DuracionPlanHistorico,
                        p.UnidadDuracionHistorico,
                        p.MedioPago,
                        p.OperadorId,
                        p.OperadorUsuario,
                        p.OperadorNombreHistorico,
                        p.VigenciaInicioHistorico,
                        p.VigenciaFinHistorico,
                        p.FolioComprobante,
                        " + ColumnaPeriodos(conn, null) + @"
                    FROM dbo.Pagos AS p
                    LEFT JOIN dbo.Membresias AS m ON p.IdMembresia = m.id
                    WHERE p.IdMiembro = @IdMiembro
                    ORDER BY p.Fecha DESC, p.id DESC"
                    : @"
                    SELECT
                        p.id,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.Fecha,
                        p.Monto,
                        p.ReferenciaOperacion,
                        p.NombreSocioHistorico,
                        COALESCE(p.NombrePlanHistorico, m.nombre) AS NombrePlanHistorico,
                        p.PrecioPlanHistorico,
                        p.DuracionPlanHistorico,
                        p.UnidadDuracionHistorico
                    FROM dbo.Pagos AS p
                    LEFT JOIN dbo.Membresias AS m ON p.IdMembresia = m.id
                    WHERE p.IdMiembro = @IdMiembro
                    ORDER BY p.Fecha DESC, p.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(MapearPagoRegistrado(reader, tieneEsquema005));
                        }
                    }
                }
            }

            return lista;
        }

        /// <summary>
        /// Consulta en modo solo lectura los comprobantes internos de un socio para reconsulta/reimpresión
        /// desde recepción o administración sin generar cargos nuevos.
        /// Solo incluye pagos con medio de pago y folio emitido.
        /// </summary>
        public List<ComprobanteInterno> ObtenerComprobantesPorMiembro(long idMiembro)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobantes internos del socio",
                SesionEsperada);

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            List<ComprobanteInterno> lista = new List<ComprobanteInterno>();
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return lista;
                }

                bool tieneDevoluciones = TieneTablaDevoluciones(conn, null);
                string query = ConstruirSelectComprobante(true, ColumnaPeriodos(conn, null), tieneDevoluciones)
                    + " WHERE p.IdMiembro = @IdMiembro AND p.MedioPago IS NOT NULL AND p.FolioComprobante IS NOT NULL ORDER BY p.Fecha DESC, p.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(MapearComprobanteInterno(reader, true, tieneDevoluciones));
                        }
                    }
                }

                for (int i = 0; i < lista.Count; i++)
                {
                    CompletarNombreOperadorComprobante(conn, lista[i]);
                }
            }

            return lista;
        }

        /// <summary>
        /// Consulta en modo solo lectura un comprobante interno por el Id del pago (sin generar otro cargo).
        /// Devuelve null para pagos legados sin medio de pago/folio.
        /// </summary>
        public ComprobanteInterno ObtenerComprobantePorPagoId(long idPago)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobante interno por identificador de pago",
                SesionEsperada);

            if (idPago <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idPago), "El identificador del pago debe ser mayor a cero.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return null;
                }

                bool tieneDevoluciones = TieneTablaDevoluciones(conn, null);
                string query = ConstruirSelectComprobante(true, ColumnaPeriodos(conn, null), tieneDevoluciones)
                    + " WHERE p.id = @IdPago AND p.MedioPago IS NOT NULL AND p.FolioComprobante IS NOT NULL";

                ComprobanteInterno comprobante = null;
                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@IdPago", SqlDbType.BigInt).Value = idPago;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            comprobante = MapearComprobanteInterno(reader, true, tieneDevoluciones);
                        }
                    }
                }

                CompletarNombreOperadorComprobante(conn, comprobante);
                return comprobante;
            }
        }

        /// <summary>
        /// Consulta en modo solo lectura un comprobante interno por su ReferenciaOperacion única (sin generar otro cargo).
        /// Devuelve null para pagos legados sin medio de pago/folio.
        /// </summary>
        public ComprobanteInterno ObtenerComprobantePorReferencia(string referenciaOperacion)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobante interno por referencia de operación",
                SesionEsperada);

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return null;
                }

                bool tieneDevoluciones = TieneTablaDevoluciones(conn, null);
                string query = ConstruirSelectComprobante(true, ColumnaPeriodos(conn, null), tieneDevoluciones)
                    + " WHERE p.ReferenciaOperacion = @ReferenciaOperacion AND p.MedioPago IS NOT NULL AND p.FolioComprobante IS NOT NULL";

                ComprobanteInterno comprobante = null;
                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referenciaNormalizada;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            comprobante = MapearComprobanteInterno(reader, true, tieneDevoluciones);
                        }
                    }
                }

                CompletarNombreOperadorComprobante(conn, comprobante);
                return comprobante;
            }
        }

        /// <summary>
        /// Consulta en modo solo lectura un comprobante interno por su folio legible (ej. COMP-000001).
        /// </summary>
        public ComprobanteInterno ObtenerComprobantePorFolio(string folio)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobante interno por folio",
                SesionEsperada);

            if (string.IsNullOrWhiteSpace(folio))
            {
                throw new ArgumentException("El folio del comprobante es obligatorio.", nameof(folio));
            }

            string folioLimpio = folio.Trim().ToUpperInvariant();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return null;
                }

                bool tieneDevoluciones = TieneTablaDevoluciones(conn, null);
                string query = ConstruirSelectComprobante(true, ColumnaPeriodos(conn, null), tieneDevoluciones)
                    + " WHERE p.FolioComprobante = @Folio AND p.MedioPago IS NOT NULL";
                ComprobanteInterno comprobante = null;
                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Folio", SqlDbType.NVarChar, 32).Value = folioLimpio;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            comprobante = MapearComprobanteInterno(reader, true, tieneDevoluciones);
                        }
                    }
                }

                CompletarNombreOperadorComprobante(conn, comprobante);
                return comprobante;
            }
        }

        private static void CompletarNombreOperadorComprobante(SqlConnection conn, ComprobanteInterno comprobante)
        {
            if (conn == null || comprobante == null || !string.IsNullOrWhiteSpace(comprobante.OperadorNombre) || !comprobante.OperadorId.HasValue)
            {
                return;
            }

            OperadorAutenticado actual = SesionOperador.Actual;
            if (actual == null || !actual.TieneSesionServidor)
            {
                return;
            }

            byte[] token = actual.TokenSesionServidor;
            if (token == null || token.Length != 32)
            {
                return;
            }

            try
            {
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Pago_ObtenerNombreOperador", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = token;
                    cmd.Parameters.Add("@PagoId", SqlDbType.BigInt).Value = comprobante.IdPago;
                    SqlParameter pNombre = cmd.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120);
                    pNombre.Direction = ParameterDirection.Output;
                    cmd.ExecuteNonQuery();

                    string nombre = pNombre.Value != null && pNombre.Value != DBNull.Value
                        ? Convert.ToString(pNombre.Value, CultureInfo.InvariantCulture)
                        : null;
                    if (!string.IsNullOrWhiteSpace(nombre))
                    {
                        comprobante.OperadorNombre = nombre.Trim();
                    }
                }
            }
            catch (SqlException ex) when (ex.Number == 2812 || ex.Number == 229)
            {
                // Base sin migración 008 o sin EXECUTE: OperadorVisible conserva el respaldo con OperadorUsuario.
            }
            finally
            {
                Array.Clear(token, 0, token.Length);
            }
        }

        private static bool TieneTablaDevoluciones(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT CASE WHEN OBJECT_ID(N'dbo.PagosDevoluciones', N'U') IS NOT NULL THEN 1 ELSE 0 END;", conn, transaccion))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        private static string ConstruirSelectComprobante(bool tieneEsquema005, string columnaPeriodos, bool tieneDevoluciones = false)
        {
            if (tieneEsquema005)
            {
                string columnasDevolucion = tieneDevoluciones
                    ? ",\n                        d.FechaHora AS DevueltoEl,\n                        d.Folio AS FolioDevolucion,\n                        d.Motivo AS MotivoDevolucion,\n                        d.OperadorNombreHistorico AS DevueltoPor"
                    : string.Empty;
                string joinDevolucion = tieneDevoluciones
                    ? "\n                    LEFT JOIN dbo.PagosDevoluciones AS d ON d.PagoId = p.id"
                    : string.Empty;

                return @"
                    SELECT
                        p.id,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.Fecha,
                        p.Monto,
                        p.ReferenciaOperacion,
                        COALESCE(p.NombreSocioHistorico, mi.nombre, N'Socio desconocido') AS NombreSocio,
                        COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombrePlan,
                        COALESCE(p.DuracionPlanHistorico, me.duracion) AS DuracionPlan,
                        COALESCE(p.UnidadDuracionHistorico, me.unidadDuracion) AS UnidadDuracion,
                        p.MedioPago,
                        p.OperadorId,
                        p.OperadorUsuario AS OperadorUsuario,
                        p.OperadorNombreHistorico AS OperadorNombre,
                        p.VigenciaInicioHistorico,
                        p.VigenciaFinHistorico,
                        p.FolioComprobante,
                        p.PrecioPlanHistorico,
                        " + columnaPeriodos + columnasDevolucion + @"
                    FROM dbo.Pagos AS p
                    LEFT JOIN dbo.Miembros AS mi ON p.IdMiembro = mi.id
                    LEFT JOIN dbo.Membresias AS me ON p.IdMembresia = me.id" + joinDevolucion;
                // Sin JOIN a dbo.Operadores: el rol de la app no puede leer cuentas (#39); si OperadorNombreHistorico es NULL,
                // CompletarNombreOperadorComprobante resuelve el nombre vía dbo.usp_Pago_ObtenerNombreOperador (migración 008).
            }

            return @"
                SELECT
                    p.id,
                    p.IdMiembro,
                    p.IdMembresia,
                    p.Fecha,
                    p.Monto,
                    p.ReferenciaOperacion,
                    COALESCE(p.NombreSocioHistorico, mi.nombre, N'Socio desconocido') AS NombreSocio,
                    COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombrePlan,
                    COALESCE(p.DuracionPlanHistorico, me.duracion) AS DuracionPlan,
                    COALESCE(p.UnidadDuracionHistorico, me.unidadDuracion) AS UnidadDuracion
                FROM dbo.Pagos AS p
                LEFT JOIN dbo.Miembros AS mi ON p.IdMiembro = mi.id
                LEFT JOIN dbo.Membresias AS me ON p.IdMembresia = me.id";
        }

        private static ComprobanteInterno MapearComprobanteInterno(SqlDataReader reader, bool tieneEsquema005, bool tieneDevoluciones = false)
        {
            long idPago = reader.GetInt64(0);
            long? idMiembro = reader.IsDBNull(1) ? (long?)null : reader.GetInt64(1);
            long idMembresia = reader.GetInt64(2);
            DateTime fecha = reader.GetDateTime(3);
            decimal monto = reader.GetDecimal(4);
            string referencia = reader.IsDBNull(5) ? null : reader.GetString(5);
            string nombreSocio = reader.IsDBNull(6) ? "Socio desconocido" : reader.GetString(6);
            string nombrePlan = reader.IsDBNull(7) ? "Sin Membresía" : reader.GetString(7);
            int? duracion = reader.IsDBNull(8) ? (int?)null : reader.GetInt32(8);
            string unidad = reader.IsDBNull(9) ? null : reader.GetString(9);

            string medioPago = null;
            long? operadorId = null;
            string operadorUsuario = null;
            string operadorNombre = null;
            DateTime? vigInicio = null;
            DateTime? vigFin = null;
            string folio = null;
            decimal? precioPorPeriodo = null;
            int periodos = PeriodosCobro.PorDefecto;
            bool devuelto = false;
            DateTime? devueltoEl = null;
            string folioDevolucion = null;
            string motivoDevolucion = null;
            string devueltoPor = null;

            if (tieneEsquema005)
            {
                medioPago = reader.IsDBNull(10) ? null : reader.GetString(10);
                operadorId = reader.IsDBNull(11) ? (long?)null : reader.GetInt64(11);
                operadorUsuario = reader.IsDBNull(12) ? null : reader.GetString(12);
                operadorNombre = reader.IsDBNull(13) ? null : reader.GetString(13);
                vigInicio = reader.IsDBNull(14) ? (DateTime?)null : reader.GetDateTime(14);
                vigFin = reader.IsDBNull(15) ? (DateTime?)null : reader.GetDateTime(15);
                folio = reader.IsDBNull(16) ? null : reader.GetString(16);
                precioPorPeriodo = reader.IsDBNull(17) ? (decimal?)null : reader.GetDecimal(17);
                periodos = reader.GetInt32(18);

                if (tieneDevoluciones && !reader.IsDBNull(19))
                {
                    devuelto = true;
                    devueltoEl = reader.GetDateTime(19);
                    folioDevolucion = reader.IsDBNull(20) ? null : reader.GetString(20);
                    motivoDevolucion = reader.IsDBNull(21) ? null : reader.GetString(21);
                    devueltoPor = reader.IsDBNull(22) ? null : reader.GetString(22);
                }
            }

            return new ComprobanteInterno
            {
                IdPago = idPago,
                Folio = folio,
                ReferenciaOperacion = referencia,
                IdMiembro = idMiembro,
                NombreSocio = nombreSocio,
                IdMembresia = idMembresia,
                NombrePlan = nombrePlan,
                DuracionPlan = duracion,
                UnidadDuracion = unidad,
                Concepto = ComprobanteInterno.ConstruirConcepto(nombrePlan, duracion, unidad, periodos),
                Fecha = fecha,
                Monto = monto,
                Periodos = periodos,
                PrecioPorPeriodo = precioPorPeriodo,
                MedioPago = medioPago,
                OperadorId = operadorId,
                OperadorUsuario = operadorUsuario,
                OperadorNombre = operadorNombre,
                VigenciaInicio = vigInicio,
                VigenciaFin = vigFin,
                Devuelto = devuelto,
                DevueltoEl = devueltoEl,
                FolioDevolucion = folioDevolucion,
                MotivoDevolucion = motivoDevolucion,
                DevueltoPor = devueltoPor
            };
        }

        private ResultadoRegistroPago RecuperarPagoTrasViolacionUnicidad(SolicitudCobro solicitud, SqlException excepcionOriginal)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(conn, null, solicitud.ReferenciaOperacion, tieneEsquema005);
                if (pagoExistente == null)
                {
                    throw excepcionOriginal;
                }

                DateTime? fechaInicioActual = null;
                DateTime? fechaFinActual = null;
                bool miembroExiste = false;
                const string queryVigencia = "SELECT FechaInicio, FechaFin FROM dbo.Miembros WHERE Id = @IdMiembro";
                using (SqlCommand cmdVig = new SqlCommand(queryVigencia, conn))
                {
                    cmdVig.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                    using (SqlDataReader reader = cmdVig.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            miembroExiste = true;
                            if (!reader.IsDBNull(0))
                                fechaInicioActual = reader.GetDateTime(0);
                            if (!reader.IsDBNull(1))
                                fechaFinActual = reader.GetDateTime(1);
                        }
                    }
                }

                ValidarConsistenciaReintento(conn, null, solicitud, pagoExistente, miembroExiste);
                return ResultadoRegistroPago.CrearReintento(
                    pagoExistente,
                    pagoExistente.VigenciaInicioHistorico ?? fechaInicioActual,
                    pagoExistente.VigenciaFinHistorico ?? fechaFinActual);
            }
        }

        private static PagoRegistrado LeerPagoPorReferenciaInterno(
            SqlConnection conn,
            SqlTransaction transaccion,
            string referenciaNormalizada,
            bool tieneEsquema005 = false)
        {
            // WITH (READCOMMITTEDLOCK) fuerza lectura confirmada bloqueante incluso cuando la base
            // usa READ_COMMITTED_SNAPSHOT (RCSI), esperando a que termine cualquier inserción en curso
            // con la misma referencia antes de responder.
            string query = tieneEsquema005
                ? @"
                SELECT
                    p.id,
                    p.IdMiembro,
                    p.IdMembresia,
                    p.Fecha,
                    p.Monto,
                    p.ReferenciaOperacion,
                    p.NombreSocioHistorico,
                    p.NombrePlanHistorico,
                    p.PrecioPlanHistorico,
                    p.DuracionPlanHistorico,
                    p.UnidadDuracionHistorico,
                    p.MedioPago,
                    p.OperadorId,
                    p.OperadorUsuario,
                    p.OperadorNombreHistorico,
                    p.VigenciaInicioHistorico,
                    p.VigenciaFinHistorico,
                    p.FolioComprobante,
                    " + ColumnaPeriodos(conn, transaccion) + @"
                FROM dbo.Pagos AS p WITH (READCOMMITTEDLOCK)
                WHERE p.ReferenciaOperacion = @ReferenciaOperacion"
                : @"
                SELECT
                    p.id,
                    p.IdMiembro,
                    p.IdMembresia,
                    p.Fecha,
                    p.Monto,
                    p.ReferenciaOperacion,
                    p.NombreSocioHistorico,
                    p.NombrePlanHistorico,
                    p.PrecioPlanHistorico,
                    p.DuracionPlanHistorico,
                    p.UnidadDuracionHistorico
                FROM dbo.Pagos AS p WITH (READCOMMITTEDLOCK)
                WHERE p.ReferenciaOperacion = @ReferenciaOperacion";

            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referenciaNormalizada;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    if (reader.Read())
                    {
                        return MapearPagoRegistrado(reader, tieneEsquema005);
                    }
                }
            }

            return null;
        }

        private static PagoRegistrado MapearPagoRegistrado(SqlDataReader reader, bool tieneEsquema005 = false)
        {
            long id = reader.GetInt64(0);
            PagoRegistrado pago = new PagoRegistrado
            {
                Id = id,
                IdMiembro = reader.IsDBNull(1) ? (long?)null : reader.GetInt64(1),
                IdMembresia = reader.GetInt64(2),
                Fecha = reader.GetDateTime(3),
                Monto = reader.GetDecimal(4),
                ReferenciaOperacion = reader.IsDBNull(5) ? null : reader.GetString(5),
                NombreSocioHistorico = reader.IsDBNull(6) ? null : reader.GetString(6),
                NombrePlanHistorico = reader.IsDBNull(7) ? null : reader.GetString(7),
                PrecioPlanHistorico = reader.IsDBNull(8) ? (decimal?)null : reader.GetDecimal(8),
                DuracionPlanHistorico = reader.IsDBNull(9) ? (int?)null : reader.GetInt32(9),
                UnidadDuracionHistorico = reader.IsDBNull(10) ? null : reader.GetString(10),
                FolioComprobante = null
            };

            if (tieneEsquema005)
            {
                pago.MedioPago = reader.IsDBNull(11) ? null : reader.GetString(11);
                pago.OperadorId = reader.IsDBNull(12) ? (long?)null : reader.GetInt64(12);
                pago.OperadorUsuario = reader.IsDBNull(13) ? null : reader.GetString(13);
                pago.OperadorNombreHistorico = reader.IsDBNull(14) ? null : reader.GetString(14);
                pago.VigenciaInicioHistorico = reader.IsDBNull(15) ? (DateTime?)null : reader.GetDateTime(15);
                pago.VigenciaFinHistorico = reader.IsDBNull(16) ? (DateTime?)null : reader.GetDateTime(16);
                pago.FolioComprobante = reader.IsDBNull(17) ? null : reader.GetString(17);
                pago.Periodos = reader.GetInt32(18);
            }

            return pago;
        }

        private static bool SocioCoincideConPago(
            SqlConnection conn,
            SqlTransaction transaccion,
            PagoRegistrado pago,
            long idMiembroSolicitado,
            bool miembroExiste)
        {
            if (pago == null)
            {
                return false;
            }

            // Si el pago perdió su vínculo (IdMiembro NULL por ON DELETE SET NULL tras la baja del socio),
            // no basta con que el socio solicitado tampoco exista: se exige demostrar con la auditoría
            // inmutable COBRO_PLAN que el pago se registró para ese mismo socio. Así nunca se devuelve
            // como propio el pago de otro socio dado de baja.
            return pago.IdMiembro.HasValue
                ? pago.IdMiembro.Value == idMiembroSolicitado
                : !miembroExiste && SocioOriginalVerificadoPorAuditoria(conn, transaccion, pago.Id, idMiembroSolicitado, pago.ReferenciaOperacion);
        }

        private static void ValidarConsistenciaReintento(
            SqlConnection conn,
            SqlTransaction transaccion,
            SolicitudCobro solicitud,
            PagoRegistrado pagoExistente,
            bool miembroExiste)
        {
            bool socioCoincide = SocioCoincideConPago(conn, transaccion, pagoExistente, solicitud.IdMiembro, miembroExiste);
            bool planCoincide = pagoExistente.IdMembresia == solicitud.IdMembresia;
            bool montoCoincide = !solicitud.Monto.HasValue || pagoExistente.Monto == solicitud.Monto.Value;
            bool medioPagoCoincide = string.IsNullOrWhiteSpace(solicitud.MedioPago)
                || string.IsNullOrWhiteSpace(pagoExistente.MedioPago)
                || string.Equals(pagoExistente.MedioPago, solicitud.MedioPago, StringComparison.OrdinalIgnoreCase);

            // Con un plan de cortesía el importe no distingue el número de periodos: se compara siempre.
            bool periodosCoinciden = pagoExistente.Periodos == solicitud.Periodos;

            if (!socioCoincide || !planCoincide || !montoCoincide || !medioPagoCoincide || !periodosCoinciden)
            {
                throw new ConflictoReferenciaOperacionException(
                    solicitud.ReferenciaOperacion,
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "La referencia de operación '{0}' ya pertenece a otro cobro registrado (PagoId={1}, SocioId={2}, PlanId={3}, Monto={4:0.00}, Periodos={5}).",
                        solicitud.ReferenciaOperacion,
                        pagoExistente.Id,
                        pagoExistente.IdMiembro.HasValue ? pagoExistente.IdMiembro.Value.ToString(CultureInfo.InvariantCulture) : "Desconocido",
                        pagoExistente.IdMembresia,
                        pagoExistente.Monto,
                        pagoExistente.Periodos));
            }
        }

        private static bool SocioOriginalVerificadoPorAuditoria(
            SqlConnection conn,
            SqlTransaction transaccion,
            long idPago,
            long idMiembroSolicitado,
            string referenciaPago)
        {
            // Se leen TODOS los eventos COBRO_PLAN del pago, sin filtrar por resultado: un evento ERROR o
            // DENEGADO, o un segundo EXITOSO, sobre un pago confirmado es una contradicción y debe hacer
            // fallar la verificación (#35). El socio y la referencia se comprueban en
            // CobroAuditoriaTitularidad. El evento legítimo se inserta en la misma transacción que el
            // pago, que ya se leyó confirmado, así que no hace falta una lectura bloqueante adicional.
            // TOP (2) basta: dos eventos ya son una contradicción.
            const string query = @"
                SELECT TOP (2) resultado, detalle
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N'COBRO_PLAN'
                  AND entidad = N'Pago'
                  AND entidadId = @IdPago";

            List<EventoCobroPlanAuditado> eventos = new List<EventoCobroPlanAuditado>();
            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@IdPago", SqlDbType.BigInt).Value = idPago;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        eventos.Add(new EventoCobroPlanAuditado(
                            reader.IsDBNull(0) ? null : reader.GetString(0),
                            reader.IsDBNull(1) ? null : reader.GetString(1)));
                    }
                }
            }

            return CobroAuditoriaTitularidad.EsTitularVerificado(eventos, idMiembroSolicitado, referenciaPago);
        }

        private static bool EsErrorClaveDuplicada(SqlException ex)
        {
            if (ex == null)
            {
                return false;
            }

            if (ex.Number == 2601 || ex.Number == 2627)
            {
                return true;
            }

            foreach (SqlError error in ex.Errors)
            {
                if (error.Number == 2601 || error.Number == 2627)
                {
                    return true;
                }
            }

            return false;
        }

        public int ActualizarEstadosMasivo(DateTime? fechaReferencia = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Actualizar estados de vigencia masivo",
                SesionEsperada,
                out long generacionSesion);

            DateTime fecha = fechaReferencia ?? DateTime.Now;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // La sesión se revalida antes de bloquear dbo.Miembros (orden canónico de bloqueos).
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.EditarSocio, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn, transaccion, operador, PermisoOperacion.EditarSocio, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                        const string query = @"
                            UPDATE Miembros
                            SET estado = CASE
                                WHEN fechaInicio <= @fecha AND fechaFin >= @fecha THEN 'Activo'
                                ELSE 'Inactivo'
                            END
                            WHERE fechaInicio IS NOT NULL AND fechaFin IS NOT NULL";

                        int affected;
                        using (SqlCommand command = new SqlCommand(query, conn, transaccion))
                        {
                            command.Parameters.Add("@fecha", SqlDbType.DateTime).Value = fecha;
                            affected = command.ExecuteNonQuery();
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioActualizarEstadosMasivo,
                            entidad: "Miembro",
                            entidadId: null,
                            motivo: null,
                            detalle: string.Format(
                                CultureInfo.InvariantCulture,
                                "FilasActualizadas={0}; FechaReferencia={1:yyyy-MM-dd}; Operador={2}",
                                affected,
                                fecha,
                                operador.Usuario),
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador, generacionSesion, PermisoOperacion.EditarSocio, () => transaccion.Commit(), revertirSeguro);

                        AvisarCambioConfirmado();
                        return affected;
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }
            }
        }

        public List<Miembros_agregar> ObtenerTodosLosMiembros()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar vigencias de socios");

            List<Miembros_agregar> lista = new List<Miembros_agregar>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                string query = "SELECT id, fechaInicio, fechaFin FROM miembros";
                SqlCommand command = new SqlCommand(query, conn);
                SqlDataReader reader = command.ExecuteReader();

                while (reader.Read())
                {
                    lista.Add(new Miembros_agregar
                    {
                        id = Convert.ToInt64(reader["id"]),
                        FechaInicio = reader["fechaInicio"] != DBNull.Value ? (DateTime?)Convert.ToDateTime(reader["fechaInicio"]) : null,
                        FechaFin = reader["fechaFin"] != DBNull.Value ? (DateTime?)Convert.ToDateTime(reader["fechaFin"]) : null
                    });
                }
            }

            return lista;
        }

        public void ActualizarEstadoMiembro(long id, string nuevoEstado)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Actualizar estado de socio", SesionEsperada, out long generacionSesion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // La sesión se revalida antes de bloquear dbo.Miembros (orden canónico de bloqueos).
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.EditarSocio, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn, transaccion, operador, PermisoOperacion.EditarSocio, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                        string query = "UPDATE miembros SET estado = @estado WHERE id = @id";
                        SqlCommand command = new SqlCommand(query, conn, transaccion);
                        command.Parameters.AddWithValue("@estado", nuevoEstado);
                        command.Parameters.AddWithValue("@id", id);
                        command.ExecuteNonQuery();
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador, generacionSesion, PermisoOperacion.EditarSocio, () => transaccion.Commit(), revertirSeguro);
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }

                AvisarCambioConfirmado();
            }
        }

        /// <summary>
        /// Registra únicamente el asiento histórico de pago en dbo.Pagos (sin extender vigencia),
        /// exigiendo socio válido, referencia única de operación, instantánea histórica del plan,
        /// medio de pago y operador (cuando migración 005 está aplicada), con idempotencia por
        /// ReferenciaOperacion y auditoría atómica COBRO_PLAN.
        /// </summary>
        internal bool RegistrarPagoHistorial(
            long idMembresia,
            DateTime fechaPago,
            decimal monto,
            long? idMiembro = null,
            string referenciaOperacion = null,
            string medioPago = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Registrar historial de cobro de plan",
                SesionEsperada);
            long generacionSesion = SesionEsperada ?? SesionOperador.ObtenerGeneracionSiCoincide(operador);
            if (generacionSesion <= 0)
            {
                Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarPlan);
            }

            if (!idMiembro.HasValue || idMiembro.Value <= 0)
            {
                throw new ArgumentException(
                    "Cada cobro nuevo requiere un socio válido (idMiembro > 0).",
                    nameof(idMiembro));
            }

            string referenciaEfectiva = referenciaOperacion == null
                ? CobroReferencia.GenerarNueva()
                : referenciaOperacion;

            SolicitudCobro solicitud = new SolicitudCobro(
                idMiembro.Value,
                idMembresia,
                referenciaEfectiva,
                fechaPago,
                monto,
                medioPago);

            // Se decide antes de emitir para no dejar una referencia sin cobro, pero se rechaza dentro de la transacción: si la referencia
            // ya está pagada, se devuelve su pago aunque sea de otro día (#78).
            FechaCobroNoPermitidaException fechaRechazada = FechaCobro.EvaluarReferencia(
                connectionString, operador, solicitud.IdMiembro, solicitud.ReferenciaOperacion, solicitud.FechaPago);

            // Vincular la referencia al socio fuera de la transacción de pago (migración 007) para
            // que sobreviva a cualquier reversión/timeout e impida anulaciones cruzadas por otro socio.
            // La emisión valida la sesión en su propia transacción antes de insertar (#47).
            // Si la ventana ya la emitió con esta misma instancia, no se repite la transacción (#75).
            if (fechaRechazada == null && !YaEmitidaPorEstaInstancia(solicitud.IdMiembro, solicitud.ReferenciaOperacion))
            {
                AsegurarReferenciaEmitidaInterno(solicitud.IdMiembro, solicitud.ReferenciaOperacion, operador, generacionSesion, exigirSocioExistente: false);
            }

            bool violacionUnicidad = false;
            SqlException excepcionUnicidad = null;

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // Revalidar la sesión dentro de la transacción en el orden canónico (Operadores -> SesionesOperador -> Miembros)
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarPlan, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            connection,
                            transaccion,
                            operador,
                            PermisoOperacion.CobrarPlan,
                            generacionSesion,
                            renovarEnServidor: true,
                            alRevertirAntesDeCerrar: revertirSeguro);

                        bool tieneEsquema005 = TieneEsquemaComprobantes(connection, transaccion);

                        bool miembroExiste = false;
                        string nombreSocio = string.Empty;
                        const string queryMiembro = "SELECT nombre FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro";
                        using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, connection, transaccion))
                        {
                            cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    miembroExiste = true;
                                    if (!reader.IsDBNull(0))
                                        nombreSocio = reader.GetString(0);
                                }
                            }
                        }

                        PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(connection, transaccion, solicitud.ReferenciaOperacion, tieneEsquema005);
                        if (pagoExistente != null)
                        {
                            ValidarConsistenciaReintento(connection, transaccion, solicitud, pagoExistente, miembroExiste);
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearReintento(pagoExistente, null, null);
                            return true;
                        }

                        if (ReferenciaEstaAnuladaInterno(connection, transaccion, solicitud.ReferenciaOperacion))
                        {
                            transaccion.Rollback();
                            throw CrearExcepcionReferenciaAnulada(solicitud.ReferenciaOperacion);
                        }

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("No se encontró el socio indicado.");
                            return false;
                        }

                        if (fechaRechazada != null)
                        {
                            transaccion.Rollback();
                            throw FechaCobro.Denegar(fechaRechazada, "Registrar historial de cobro de plan", operador);
                        }

                        string medioPagoFinal = null;
                        if (tieneEsquema005)
                        {
                            if (string.IsNullOrWhiteSpace(solicitud.MedioPago))
                            {
                                transaccion.Rollback();
                                throw new ArgumentException(
                                    "El medio de pago es obligatorio. Opciones permitidas: " + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ".",
                                    nameof(medioPago));
                            }

                            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
                            {
                                transaccion.Rollback();
                                throw new InvalidOperationException("El cobro requiere un operador autenticado válido.");
                            }

                            medioPagoFinal = MedioPagoCatalogo.NormalizarYValidar(solicitud.MedioPago);
                        }
                        else if (!string.IsNullOrWhiteSpace(solicitud.MedioPago))
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException(
                                "La base de datos requiere aplicar database/migrations/005_comprobantes.sql para registrar el medio de pago.");
                        }

                        int duracion = 0;
                        string unidadDuracion = "Meses";
                        decimal precioMembresia = 0m;
                        string nombreMembresia = string.Empty;
                        bool membresiaExiste = false;

                        const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM dbo.Membresias WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMembresia AND activa = 1";
                        using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, connection, transaccion))
                        {
                            cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    membresiaExiste = true;
                                    duracion = reader.GetInt32(0);
                                    unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                                    if (!reader.IsDBNull(2))
                                        precioMembresia = reader.GetDecimal(2);
                                    if (!reader.IsDBNull(3))
                                        nombreMembresia = reader.GetString(3);
                                }
                            }
                        }

                        if (!membresiaExiste)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("El plan de membresía no existe o fue retirado.");
                            return false;
                        }

                        if (duracion <= 0)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                        }

                        string nombreSocioHistorico = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + solicitud.IdMiembro : nombreSocio.Trim();
                        string nombrePlanHistorico = string.IsNullOrWhiteSpace(nombreMembresia) ? "Plan #" + solicitud.IdMembresia : nombreMembresia.Trim();
                        string unidadDuracionHistorico = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                        decimal montoFinal = solicitud.Monto.Value;
                        CobroReferencia.ValidarMonto(montoFinal);
                        CobroReferencia.ValidarMonto(precioMembresia);

                        DateTime fechaPagoGuardada = FechaCobro.CompletarHoraSiEsHoy(connection, transaccion, solicitud.FechaPago);
                        long idPago = 0L;
                        string folioComprobante = null;
                        long? operadorIdFinal = operador != null ? (long?)operador.Id : null;
                        string operadorUsuarioFinal = operador != null ? operador.Usuario : null;
                        string operadorNombreFinal = operador != null
                            ? (string.IsNullOrWhiteSpace(operador.NombreCompleto) ? operador.Usuario : operador.NombreCompleto.Trim())
                            : null;

                        bool tieneAplicaVigencia = TieneColumnaAplicaVigencia(connection, transaccion);

                        if (tieneEsquema005)
                        {
                            string query005 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, AplicaVigencia)
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico, 0)"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico)";

                            using (SqlCommand cmd = new SqlCommand(query005, connection, transaccion))
                            {
                                cmd.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaPagoGuardada;

                                SqlParameter pMonto = cmd.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmd.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmd.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmd.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmd.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmd.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;
                                cmd.Parameters.Add("@MedioPago", SqlDbType.NVarChar, MedioPagoCatalogo.LongitudMaxima).Value = medioPagoFinal;
                                cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = operadorIdFinal.Value;
                                cmd.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = operadorUsuarioFinal;
                                cmd.Parameters.Add("@OperadorNombreHistorico", SqlDbType.NVarChar, 120).Value = operadorNombreFinal;

                                using (SqlDataReader reader = cmd.ExecuteReader())
                                {
                                    if (reader.Read())
                                    {
                                        idPago = reader.GetInt64(0);
                                        folioComprobante = reader.IsDBNull(1) ? null : reader.GetString(1);
                                    }
                                }
                            }
                        }
                        else
                        {
                            string query003 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     AplicaVigencia)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     0)"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico)";

                            using (SqlCommand cmd = new SqlCommand(query003, connection, transaccion))
                            {
                                cmd.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaPagoGuardada;

                                SqlParameter pMonto = cmd.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmd.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmd.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmd.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmd.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmd.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;

                                object inserted = cmd.ExecuteScalar();
                                idPago = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                            }
                        }

                        if (idPago <= 0)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("No se obtuvo un identificador válido para el pago insertado.");
                            return false;
                        }

                        string sufijoComp = tieneEsquema005
                            ? string.Format(CultureInfo.InvariantCulture, "; MedioPago={0}; Folio={1}", medioPagoFinal, folioComprobante)
                            : string.Empty;

                        string detalle = string.Format(
                            CultureInfo.InvariantCulture,
                            "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}; Ref={5}{6}",
                            solicitud.IdMiembro,
                            solicitud.IdMembresia,
                            nombrePlanHistorico,
                            montoFinal,
                            fechaPagoGuardada,
                            solicitud.ReferenciaOperacion,
                            sufijoComp);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroPlan,
                            entidad: "Pago",
                            entidadId: idPago,
                            motivo: null,
                            detalle: detalle,
                            resultado: ResultadoAuditoria.Exitoso,
                            fechaUtc: LeerHoraServidorUtc(connection, transaccion),
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador,
                            generacionSesion,
                            PermisoOperacion.CobrarPlan,
                            () => transaccion.Commit(),
                            revertirSeguro);

                        UltimoResultadoPago = ResultadoRegistroPago.CrearNuevo(
                            new PagoRegistrado
                            {
                                Id = idPago,
                                IdMiembro = solicitud.IdMiembro,
                                IdMembresia = solicitud.IdMembresia,
                                Fecha = fechaPagoGuardada,
                                Monto = montoFinal,
                                ReferenciaOperacion = solicitud.ReferenciaOperacion,
                                NombreSocioHistorico = nombreSocioHistorico,
                                NombrePlanHistorico = nombrePlanHistorico,
                                PrecioPlanHistorico = precioMembresia,
                                DuracionPlanHistorico = duracion,
                                UnidadDuracionHistorico = unidadDuracionHistorico,
                                MedioPago = medioPagoFinal,
                                OperadorId = tieneEsquema005 ? operadorIdFinal : null,
                                OperadorUsuario = tieneEsquema005 ? operadorUsuarioFinal : null,
                                OperadorNombreHistorico = tieneEsquema005 ? operadorNombreFinal : null,
                                FolioComprobante = folioComprobante
                            },
                            null,
                            null);

                        return true;
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        try { transaccion.Rollback(); } catch { }
                        violacionUnicidad = true;
                        excepcionUnicidad = ex;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }

            if (violacionUnicidad)
            {
                UltimoResultadoPago = RecuperarPagoTrasViolacionUnicidad(solicitud, excepcionUnicidad);
                return UltimoResultadoPago.Exitoso;
            }

            return false;
        }

        /// <summary>
        /// Obtiene la plantilla biométrica (XML) asociada a un miembro desde la base de datos.
        /// La huella se almacena como NVARCHAR(MAX) en formato XML serializado por el SDK DigitalPersona.
        /// </summary>
        /// <param name="idMiembro">Identificador único del miembro (columna id en tabla Miembros).</param>
        /// <returns>Cadena XML de la huella, o null si no se encuentra o es nula.</returns>
        public string ObtenerHuella(long idMiembro)
        {
            Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Consultar plantilla biométrica de socio");

            string plantillaHuella = null;
            string query = "SELECT huella FROM Miembros WHERE id = @id";

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                SqlCommand cmd = new SqlCommand(query, conn);
                cmd.Parameters.AddWithValue("@id", idMiembro);

                conn.Open();

                var result = cmd.ExecuteScalar();
                if (result != null && result != DBNull.Value)
                {
                    plantillaHuella = result.ToString();
                }
            }

            return plantillaHuella;
        }
    }
}
