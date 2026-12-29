using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;

namespace Gym_System.Core
{
    /// <summary>Error de negocio al devolver una membresía o una venta: el mensaje es para el operador y no se guardó nada.</summary>
    public sealed class DevolucionException : InvalidOperationException
    {
        public const int DatosInvalidos = 50180;
        public const int NoEncontrado = 50181;
        public const int YaDevuelto = 50182;
        public const int SinMedioPago = 50183;
        public const int PlazoVencido = 50184;
        public const int CobroPosterior = 50185;
        public const int RequiereConfirmacionVigencia = 50186;
        /// <summary>No llega como DevolucionException, sino como SqlException: el resultado queda incierto.</summary>
        public const int BloqueoAgotado = 50160;
        public const int VentaPlazoVencido = 50162;
        public const int VentaReferenciaConflicto = 50163;
        public const int VentaYaDevuelta = 50164;

        public int Numero { get; }

        public DevolucionException(int numero, string mensaje) : base(mensaje)
        {
            Numero = numero;
        }
    }

    /// <summary>Cobro de membresía listado en Configuración -> Devoluciones, con su estado de elegibilidad y devolución.</summary>
    public sealed class PagoParaDevolucion
    {
        public long IdPago { get; set; }
        public string Folio { get; set; }
        public long? IdMiembro { get; set; }
        public string NombreSocio { get; set; }
        public long IdMembresia { get; set; }
        public string NombrePlan { get; set; }
        public DateTime Fecha { get; set; }
        public DateTime? DiaRegistro { get; set; }
        public decimal Monto { get; set; }
        public string MedioPago { get; set; }
        public string OperadorUsuario { get; set; }
        public string OperadorNombre { get; set; }
        public bool AplicaVigencia { get; set; }
        public bool VigenciaPreviaGuardada { get; set; }
        public DateTime? VigenciaInicioPrevia { get; set; }
        public DateTime? VigenciaFinPrevia { get; set; }
        public DateTime? VigenciaActualSocioFin { get; set; }
        public bool EsVigenciaActualDelSocio { get; set; }
        public bool TieneCobroPosterior { get; set; }
        public bool MiembroExiste { get; set; }
        public int DiasTranscurridos { get; set; }

        public bool Devuelto { get; set; }
        public long? DevolucionId { get; set; }
        public string FolioDevolucion { get; set; }
        public DateTime? DevueltoEl { get; set; }
        public string MotivoDevolucion { get; set; }
        public string DevueltoPor { get; set; }
        public bool? VigenciaRestaurada { get; set; }
        public string VigenciaDetalle { get; set; }

        public string FolioVisible
        {
            get { return !string.IsNullOrWhiteSpace(Folio) ? Folio : "#" + IdPago.ToString(CultureInfo.InvariantCulture); }
        }

        public string MedioPagoVisible
        {
            get { return !string.IsNullOrWhiteSpace(MedioPago) ? MedioPago : "Sin registrar"; }
        }

        public bool RequiereConfirmacionSinRestaurar
        {
            get
            {
                return !Devuelto
                    && AplicaVigencia
                    && MiembroExiste
                    && !TieneCobroPosterior
                    && (!VigenciaPreviaGuardada || !EsVigenciaActualDelSocio);
            }
        }

        public bool PuedeDevolverse
        {
            get
            {
                return !Devuelto
                    && !string.IsNullOrWhiteSpace(MedioPago)
                    && DiasTranscurridos <= Devoluciones_conexion.PlazoMaximoDias
                    && !TieneCobroPosterior;
            }
        }

        public string EstadoTexto
        {
            get
            {
                if (Devuelto) return "Devuelto";
                if (string.IsNullOrWhiteSpace(MedioPago)) return "Sin medio de pago";
                if (DiasTranscurridos > Devoluciones_conexion.PlazoMaximoDias) return "Fuera de plazo (> 7 días)";
                if (TieneCobroPosterior) return "Con cobro posterior";
                if (RequiereConfirmacionSinRestaurar) return "Sin vigencia previa";
                return "Devolvible";
            }
        }

        public string EfectoVigenciaTexto
        {
            get
            {
                if (Devuelto) return !string.IsNullOrWhiteSpace(VigenciaDetalle) ? VigenciaDetalle : (VigenciaRestaurada == true ? "Vigencia restaurada" : "Vigencia sin cambios");
                if (!AplicaVigencia) return "No cambia la vigencia (pago histórico)";
                if (!MiembroExiste) return "Socio eliminado (solo se devuelve el importe)";
                if (TieneCobroPosterior) return "Bloqueado: hay un cobro posterior vigente";
                if (VigenciaPreviaGuardada && EsVigenciaActualDelSocio)
                {
                    return VigenciaFinPrevia.HasValue
                        ? "Volverá al " + VigenciaFinPrevia.Value.ToString("dd/MM/yyyy", CultureInfo.InvariantCulture)
                        : "Volverá a quedar sin vigencia (Inactivo)";
                }

                return VigenciaPreviaGuardada
                    ? "Vigencia cambiada fuera de la app (requiere confirmación)"
                    : "Sin vigencia previa registrada (requiere confirmación)";
            }
        }
    }

    /// <summary>Venta de productos listada en Configuración -> Devoluciones, con su plazo evaluado en el servidor.</summary>
    public sealed class VentaParaDevolucion
    {
        public Venta Venta { get; set; }
        public int DiasTranscurridos { get; set; }

        public long Id { get { return Venta.Id; } }
        public string Folio { get { return Venta.Folio; } }
        public DateTime FechaHora { get { return Venta.FechaHora; } }
        public string ProductosTexto { get { return Venta.ProductosTexto; } }
        public string MedioPago { get { return Venta.MedioPago; } }
        public string OperadorVisible { get { return Venta.OperadorVisible; } }
        public decimal Total { get { return Venta.Total; } }
        public bool Cancelada { get { return Venta.Cancelada; } }
        public DateTime? CanceladaEl { get { return Venta.CanceladaEl; } }
        public string CanceladaPor { get { return Venta.CanceladaPor; } }
        public string MotivoCancelacion { get { return Venta.MotivoCancelacion; } }

        public bool PuedeDevolverse
        {
            get { return !Venta.Cancelada && DiasTranscurridos <= Devoluciones_conexion.PlazoMaximoDias; }
        }

        public string EstadoTexto
        {
            get
            {
                if (Venta.Cancelada) return "Devuelta";
                if (DiasTranscurridos > Devoluciones_conexion.PlazoMaximoDias) return "Fuera de plazo (> 7 días)";
                return "Devolvible";
            }
        }
    }

    public sealed class ResultadoDevolucionPago
    {
        public long DevolucionId { get; set; }
        public string FolioDevolucion { get; set; }
        public long PagoId { get; set; }
        public decimal Importe { get; set; }
        public string MedioPago { get; set; }
        public bool EraExistente { get; set; }
        public bool VigenciaRestaurada { get; set; }
        public string VigenciaDetalle { get; set; }
    }

    public sealed class ResultadoDevolucionVenta
    {
        public long VentaId { get; set; }
        public string FolioVenta { get; set; }
        public decimal Importe { get; set; }
        public string MedioPago { get; set; }
        public bool EraExistente { get; set; }
    }

    /// <summary>
    /// Devoluciones de membresías y ventas desde Configuración (migración 020, #139).
    /// Solo administración. Las ventas reutilizan dbo.usp_Venta_Cancelar; las membresías usan dbo.usp_Pago_Devolver.
    /// Toda escritura valida el token de sesión en el servidor, conserva el movimiento original y queda auditada.
    /// </summary>
    public sealed class Devoluciones_conexion
    {
        public const string Migracion = "020_devoluciones_membresias_ventas.sql";
        public const int PlazoMaximoDias = 7;
        public const int MotivoLongitudMinima = 3;
        public const int MotivoLongitudMaxima = 250;

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        public Devoluciones_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        /// <summary>Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir la conexión (p. ej. EXECUTE AS LOGIN).</summary>
        internal Devoluciones_conexion(string customConnectionString, Action<SqlConnection> alAbrir = null)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        private SqlConnection Abrir()
        {
            SqlConnection conn = new SqlConnection(connectionString);
            try
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                return conn;
            }
            catch
            {
                conn.Dispose();
                throw;
            }
        }

        /// <summary>
        /// Lista cobros de membresía del periodo (por fecha de cobro o por día de registro), con su estado de devolución y el efecto
        /// exacto sobre la vigencia calculado en el servidor.
        /// </summary>
        public List<PagoParaDevolucion> ListarPagos(DateTime desde, DateTime hasta, string filtroTexto = null, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.DevolverCobros, "Consultar cobros de membresía para devolución", sesionEsperada);
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(desde, hasta);

            List<PagoParaDevolucion> lista = new List<PagoParaDevolucion>();
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(@"
                DECLARE @Hoy DATE = dbo.fn_DiaGimnasio();
                SELECT
                    p.id,
                    p.FolioComprobante,
                    p.IdMiembro,
                    COALESCE(NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), NULLIF(LTRIM(RTRIM(mi.nombre)), N''), N'Socio desconocido') AS NombreSocio,
                    p.IdMembresia,
                    COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombrePlan,
                    p.Fecha,
                    p.DiaRegistro,
                    p.Monto,
                    p.MedioPago,
                    p.OperadorUsuario,
                    p.OperadorNombreHistorico,
                    ISNULL(p.AplicaVigencia, 1) AS AplicaVigencia,
                    p.VigenciaPreviaGuardada,
                    p.VigenciaInicioPrevia,
                    p.VigenciaFinPrevia,
                    mi.fechaFin AS VigenciaActualSocioFin,
                    CAST(CASE WHEN mi.id IS NOT NULL AND mi.VigenciaPagoId = p.id THEN 1 ELSE 0 END AS BIT) AS EsVigenciaActual,
                    CAST(CASE WHEN mi.id IS NOT NULL AND EXISTS (
                        SELECT 1
                        FROM dbo.Pagos AS p2
                        WHERE p2.IdMiembro = p.IdMiembro
                          AND p2.id > p.id
                          AND ISNULL(p2.AplicaVigencia, 1) = 1
                          AND NOT EXISTS (SELECT 1 FROM dbo.PagosDevoluciones AS d2 WHERE d2.PagoId = p2.id)
                    ) THEN 1 ELSE 0 END AS BIT) AS TieneCobroPosterior,
                    CAST(CASE WHEN mi.id IS NOT NULL THEN 1 ELSE 0 END AS BIT) AS MiembroExiste,
                    DATEDIFF(DAY, COALESCE(p.DiaRegistro, CONVERT(DATE, p.Fecha)), @Hoy) AS DiasTranscurridos,
                    d.id AS DevolucionId,
                    d.Folio AS FolioDevolucion,
                    d.FechaHora AS DevueltoEl,
                    d.Motivo AS MotivoDevolucion,
                    d.OperadorNombreHistorico AS DevueltoPor,
                    d.VigenciaRestaurada,
                    d.VigenciaDetalle
                FROM dbo.Pagos AS p
                LEFT JOIN dbo.PagosDevoluciones AS d ON d.PagoId = p.id
                LEFT JOIN dbo.Miembros AS mi ON mi.id = p.IdMiembro
                LEFT JOIN dbo.Membresias AS me ON me.id = p.IdMembresia
                WHERE (p.Fecha >= @Desde AND p.Fecha < @HastaExclusivo)
                   OR (p.DiaRegistro IS NOT NULL AND p.DiaRegistro >= @DesdeDia AND p.DiaRegistro <= @HastaDia)
                ORDER BY COALESCE(p.RegistradoUtc, CAST(p.Fecha AS DATETIME2(3))) DESC, p.id DESC;", conn))
            {
                cmd.Parameters.Add("@Desde", SqlDbType.DateTime).Value = rango.Inicio;
                cmd.Parameters.Add("@HastaExclusivo", SqlDbType.DateTime).Value = rango.FinExclusivo;
                cmd.Parameters.Add("@DesdeDia", SqlDbType.Date).Value = rango.Inicio.Date;
                cmd.Parameters.Add("@HastaDia", SqlDbType.Date).Value = rango.FinInclusivo.Date;

                using (SqlDataReader r = EjecutarLector(cmd))
                {
                    while (r.Read())
                    {
                        lista.Add(new PagoParaDevolucion
                        {
                            IdPago = r.GetInt64(0),
                            Folio = r.IsDBNull(1) ? null : r.GetString(1),
                            IdMiembro = r.IsDBNull(2) ? (long?)null : r.GetInt64(2),
                            NombreSocio = r.GetString(3),
                            IdMembresia = r.GetInt64(4),
                            NombrePlan = r.GetString(5),
                            Fecha = r.GetDateTime(6),
                            DiaRegistro = r.IsDBNull(7) ? (DateTime?)null : r.GetDateTime(7),
                            Monto = r.GetDecimal(8),
                            MedioPago = r.IsDBNull(9) ? null : r.GetString(9),
                            OperadorUsuario = r.IsDBNull(10) ? null : r.GetString(10),
                            OperadorNombre = r.IsDBNull(11) ? null : r.GetString(11),
                            AplicaVigencia = r.GetBoolean(12),
                            VigenciaPreviaGuardada = r.GetBoolean(13),
                            VigenciaInicioPrevia = r.IsDBNull(14) ? (DateTime?)null : r.GetDateTime(14),
                            VigenciaFinPrevia = r.IsDBNull(15) ? (DateTime?)null : r.GetDateTime(15),
                            VigenciaActualSocioFin = r.IsDBNull(16) ? (DateTime?)null : r.GetDateTime(16),
                            EsVigenciaActualDelSocio = r.GetBoolean(17),
                            TieneCobroPosterior = r.GetBoolean(18),
                            MiembroExiste = r.GetBoolean(19),
                            DiasTranscurridos = r.GetInt32(20),
                            Devuelto = !r.IsDBNull(21),
                            DevolucionId = r.IsDBNull(21) ? (long?)null : r.GetInt64(21),
                            FolioDevolucion = r.IsDBNull(22) ? null : r.GetString(22),
                            DevueltoEl = r.IsDBNull(23) ? (DateTime?)null : r.GetDateTime(23),
                            MotivoDevolucion = r.IsDBNull(24) ? null : r.GetString(24),
                            DevueltoPor = r.IsDBNull(25) ? null : r.GetString(25),
                            VigenciaRestaurada = r.IsDBNull(26) ? (bool?)null : r.GetBoolean(26),
                            VigenciaDetalle = r.IsDBNull(27) ? null : r.GetString(27)
                        });
                    }
                }
            }

            if (!string.IsNullOrWhiteSpace(filtroTexto))
            {
                CompareInfo cmp = CultureInfo.GetCultureInfo("es-MX").CompareInfo;
                string texto = filtroTexto.Trim();
                lista = lista.Where(p =>
                    cmp.IndexOf(p.FolioVisible ?? string.Empty, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0 ||
                    cmp.IndexOf(p.NombreSocio ?? string.Empty, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0 ||
                    cmp.IndexOf(p.NombrePlan ?? string.Empty, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0 ||
                    cmp.IndexOf(p.FolioDevolucion ?? string.Empty, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0).ToList();
            }

            return lista;
        }

        /// <summary>
        /// Lista ventas de productos del periodo con los días transcurridos calculados en el servidor (reutilizando dbo.Ventas y
        /// dbo.VentasCanceladas).
        /// </summary>
        public List<VentaParaDevolucion> ListarVentas(DateTime desde, DateTime hasta, string filtroTexto = null, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.DevolverCobros, "Consultar ventas para devolución", sesionEsperada);
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(desde, hasta);

            Dictionary<long, Venta> porId = new Dictionary<long, Venta>();
            List<VentaParaDevolucion> lista = new List<VentaParaDevolucion>();
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(@"
                DECLARE @Hoy DATE = dbo.fn_DiaGimnasio();
                SELECT v.id, v.Folio, v.FechaHora, v.Total, v.MedioPago, v.OperadorUsuario, v.OperadorNombreHistorico, v.ReferenciaOperacion,
                       c.FechaHora, c.Motivo, c.OperadorNombreHistorico,
                       DATEDIFF(DAY, CONVERT(DATE, v.FechaHora), @Hoy) AS DiasTranscurridos
                FROM dbo.Ventas v
                LEFT JOIN dbo.VentasCanceladas c ON c.VentaId = v.id
                WHERE v.FechaHora >= @Desde AND v.FechaHora < @Hasta
                ORDER BY v.FechaHora DESC, v.id DESC;
                SELECT d.VentaId, d.Renglon, d.ProductoId, d.NombreHistorico, d.CategoriaHistorica, d.PrecioUnitario, d.Cantidad, d.Importe
                FROM dbo.VentasDetalle d
                INNER JOIN dbo.Ventas v ON v.id = d.VentaId
                WHERE v.FechaHora >= @Desde AND v.FechaHora < @Hasta
                ORDER BY d.VentaId, d.Renglon;", conn))
            {
                cmd.Parameters.Add("@Desde", SqlDbType.DateTime).Value = rango.Inicio;
                cmd.Parameters.Add("@Hasta", SqlDbType.DateTime).Value = rango.FinExclusivo;

                using (SqlDataReader r = EjecutarLector(cmd))
                {
                    while (r.Read())
                    {
                        Venta v = new Venta
                        {
                            Id = r.GetInt64(0),
                            Folio = r.GetString(1),
                            FechaHora = r.GetDateTime(2),
                            Total = r.GetDecimal(3),
                            MedioPago = r.GetString(4),
                            OperadorUsuario = r.GetString(5),
                            OperadorNombre = r.GetString(6),
                            ReferenciaOperacion = r.GetString(7),
                            Cancelada = !r.IsDBNull(8),
                            CanceladaEl = r.IsDBNull(8) ? (DateTime?)null : r.GetDateTime(8),
                            MotivoCancelacion = r.IsDBNull(9) ? null : r.GetString(9),
                            CanceladaPor = r.IsDBNull(10) ? null : r.GetString(10)
                        };
                        porId[v.Id] = v;
                        lista.Add(new VentaParaDevolucion
                        {
                            Venta = v,
                            DiasTranscurridos = r.GetInt32(11)
                        });
                    }

                    r.NextResult();
                    while (r.Read())
                    {
                        Venta v;
                        if (!porId.TryGetValue(r.GetInt64(0), out v)) continue;
                        v.Renglones.Add(new RenglonVenta
                        {
                            Renglon = r.GetInt32(1),
                            ProductoId = r.GetInt64(2),
                            Nombre = r.GetString(3),
                            Categoria = r.GetString(4),
                            PrecioUnitario = r.GetDecimal(5),
                            Cantidad = r.GetInt32(6),
                            Importe = r.GetDecimal(7)
                        });
                    }
                }
            }

            if (!string.IsNullOrWhiteSpace(filtroTexto))
            {
                CompareInfo cmp = CultureInfo.GetCultureInfo("es-MX").CompareInfo;
                string texto = filtroTexto.Trim();
                lista = lista.Where(v =>
                    cmp.IndexOf(v.Folio ?? string.Empty, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0 ||
                    cmp.IndexOf(v.ProductosTexto ?? string.Empty, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0 ||
                    cmp.IndexOf(v.OperadorVisible ?? string.Empty, texto, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0).ToList();
            }

            return lista;
        }

        /// <summary>
        /// Devuelve un cobro de membresía completo por el mismo medio de pago (solo administración).
        /// Reintentar con la misma <paramref name="referenciaOperacion"/> devuelve el registro existente (<see cref="ResultadoDevolucionPago.EraExistente"/>).
        /// </summary>
        public ResultadoDevolucionPago DevolverPago(
            long pagoId,
            string motivo,
            string referenciaOperacion,
            bool confirmarSinRestaurarVigencia = false,
            long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.DevolverCobros;
            long generacion;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Devolver cobro de membresía", sesionEsperada, out generacion);

            if (pagoId <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(pagoId), "Selecciona un cobro de membresía válido.");
            }

            string refLimpia = NormalizarReferencia(referenciaOperacion);
            string motivoLimpio = ValidarMotivo(motivo);

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand("dbo.usp_Pago_Devolver", conn) { CommandType = CommandType.StoredProcedure })
            {
                cmd.Parameters.Add("@PagoId", SqlDbType.BigInt).Value = pagoId;
                cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, MotivoLongitudMaxima).Value = motivoLimpio;
                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = refLimpia;
                cmd.Parameters.Add("@ConfirmarSinRestaurarVigencia", SqlDbType.Bit).Value = confirmarSinRestaurarVigencia;

                SqlParameter pDevId = cmd.Parameters.Add("@DevolucionId", SqlDbType.BigInt);
                pDevId.Direction = ParameterDirection.Output;
                SqlParameter pEstado = cmd.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                pEstado.Direction = ParameterDirection.Output;
                SqlParameter pVigencia = cmd.Parameters.Add("@VigenciaRestaurada", SqlDbType.Bit);
                pVigencia.Direction = ParameterDirection.Output;

                EjecutarProcedimiento(cmd, operador, permiso, generacion);

                if (pDevId.Value == null || pDevId.Value == DBNull.Value)
                {
                    throw new InvalidOperationException("SQL Server no confirmó la devolución del cobro. Verifica su estado antes de repetir.");
                }

                long devId = Convert.ToInt64(pDevId.Value, CultureInfo.InvariantCulture);
                bool eraExistente = string.Equals(pEstado.Value as string, "YA_DEVUELTO", StringComparison.Ordinal);
                bool vigenciaRestaurada = pVigencia.Value != null && pVigencia.Value != DBNull.Value && Convert.ToBoolean(pVigencia.Value, CultureInfo.InvariantCulture);

                ResultadoDevolucionPago resultado = new ResultadoDevolucionPago
                {
                    DevolucionId = devId,
                    PagoId = pagoId,
                    EraExistente = eraExistente,
                    VigenciaRestaurada = vigenciaRestaurada
                };

                using (SqlCommand leer = new SqlCommand(
                    "SELECT Folio, Importe, MedioPago, VigenciaDetalle FROM dbo.PagosDevoluciones WHERE id = @Id;", conn))
                {
                    leer.Parameters.Add("@Id", SqlDbType.BigInt).Value = devId;
                    using (SqlDataReader r = leer.ExecuteReader())
                    {
                        if (r.Read())
                        {
                            resultado.FolioDevolucion = r.GetString(0);
                            resultado.Importe = r.GetDecimal(1);
                            resultado.MedioPago = r.GetString(2);
                            resultado.VigenciaDetalle = r.IsDBNull(3) ? null : r.GetString(3);
                        }
                    }
                }

                if (vigenciaRestaurada && !eraExistente)
                {
                    try { NotificadorCambioMiembro.Notificar(); }
                    catch (Exception) { /* La devolución ya quedó confirmada en SQL; no ocultarla por un fallo de caché local. */ }
                }

                return resultado;
            }
        }

        /// <summary>
        /// Devuelve una venta de productos completa por el mismo medio de pago reutilizando <c>dbo.usp_Venta_Cancelar</c>
        /// (solo administración). Exige motivo obligatorio, plazo de 7 días y referencia de operación para reintento idempotente.
        /// </summary>
        public ResultadoDevolucionVenta DevolverVenta(
            long ventaId,
            string motivo,
            string referenciaOperacion,
            long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.CancelarVenta;
            long generacion;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Devolver venta de productos", sesionEsperada, out generacion);

            if (ventaId <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(ventaId), "Selecciona una venta válida.");
            }

            string refLimpia = NormalizarReferencia(referenciaOperacion);
            string motivoLimpio = ValidarMotivo(motivo);

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand("dbo.usp_Venta_Cancelar", conn) { CommandType = CommandType.StoredProcedure })
            {
                cmd.Parameters.Add("@VentaId", SqlDbType.BigInt).Value = ventaId;
                cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, MotivoLongitudMaxima).Value = motivoLimpio;
                SqlParameter pEstado = cmd.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                pEstado.Direction = ParameterDirection.Output;
                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = refLimpia;
                cmd.Parameters.Add("@ExigirMotivo", SqlDbType.Bit).Value = true;

                EjecutarProcedimiento(cmd, operador, permiso, generacion);

                string estado = pEstado.Value as string;
                if (!string.Equals(estado, "CANCELADA", StringComparison.Ordinal) &&
                    !string.Equals(estado, "YA_CANCELADA", StringComparison.Ordinal))
                {
                    throw new InvalidOperationException("SQL Server no confirmó la devolución de la venta. Verifica su estado antes de repetir.");
                }

                ResultadoDevolucionVenta resultado = new ResultadoDevolucionVenta
                {
                    VentaId = ventaId,
                    EraExistente = string.Equals(estado, "YA_CANCELADA", StringComparison.Ordinal)
                };

                using (SqlCommand leer = new SqlCommand("SELECT Folio, Total, MedioPago FROM dbo.Ventas WHERE id = @Id;", conn))
                {
                    leer.Parameters.Add("@Id", SqlDbType.BigInt).Value = ventaId;
                    using (SqlDataReader r = leer.ExecuteReader())
                    {
                        if (r.Read())
                        {
                            resultado.FolioVenta = r.GetString(0);
                            resultado.Importe = r.GetDecimal(1);
                            resultado.MedioPago = r.GetString(2);
                        }
                    }
                }

                return resultado;
            }
        }

        private static string NormalizarReferencia(string referencia)
        {
            string normalizada = CobroReferencia.Normalizar(referencia);
            if (string.IsNullOrEmpty(normalizada))
            {
                throw new ArgumentException("La referencia de operación es obligatoria.", nameof(referencia));
            }

            return normalizada;
        }

        private static string ValidarMotivo(string motivo)
        {
            string limpio = string.IsNullOrWhiteSpace(motivo) ? string.Empty : AuditoriaSanitizador.ColapsarEspacios(motivo);
            if (limpio.Length < MotivoLongitudMinima)
            {
                throw new ArgumentException("Escribe el motivo de la devolución (al menos " + MotivoLongitudMinima.ToString(CultureInfo.InvariantCulture) + " caracteres).", nameof(motivo));
            }

            if (limpio.Length > MotivoLongitudMaxima)
            {
                throw new ArgumentException("El motivo admite hasta " + MotivoLongitudMaxima.ToString(CultureInfo.InvariantCulture) + " caracteres.", nameof(motivo));
            }

            return limpio;
        }

        private static SqlDataReader EjecutarLector(SqlCommand cmd)
        {
            try
            {
                return cmd.ExecuteReader();
            }
            catch (SqlException ex) when (ex.Number == 208 || ex.Number == 207 || ex.Number == 4121)
            {
                throw FaltaMigracion();
            }
        }

        private static void EjecutarProcedimiento(SqlCommand cmd, OperadorAutenticado operador, PermisoOperacion permiso, long generacion)
        {
            try
            {
                Autorizacion.EjecutarConTokenSesion(cmd, operador, permiso, generacion);
            }
            catch (SqlException ex) when (ex.Number == 2812 || ex.Number == 8144 || ex.Number == 8145)
            {
                throw FaltaMigracion();
            }
            // 50160 (el servidor dejó de esperar un bloqueo) queda fuera: no es un rechazo y la devolución sigue pendiente de verificar.
            catch (SqlException ex) when (ex.Number != DevolucionException.BloqueoAgotado &&
                ((ex.Number >= 50150 && ex.Number <= 50169) || (ex.Number >= 50180 && ex.Number <= 50189)))
            {
                throw new DevolucionException(ex.Number, ex.Message);
            }
        }

        private static EsquemaIncompletoException FaltaMigracion()
        {
            return new EsquemaIncompletoException(
                Migracion,
                "Falta la migración " + Migracion + " en la base de datos (o requiere volverse a aplicar): las devoluciones no están disponibles. No se cambió nada.");
        }
    }
}
