using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;

namespace Gym_System.Core
{
    public sealed class ResultadoExportacion
    {
        public List<string> Archivos { get; } = new List<string>();
        public int Pagos { get; set; }
        public int Visitas { get; set; }
        /// <summary>Los archivos se guardaron, pero hay algo que decirle al usuario; <c>null</c> si todo quedó completo.</summary>
        public string Aviso { get; set; }
    }

    /// <summary>
    /// Falló la publicación y la carpeta no quedó como estaba, o no se pudo comprobar. El mensaje dice qué archivos revisar.
    /// </summary>
    public sealed class ExportacionIncompletaException : IOException
    {
        /// <summary>Lo mismo que dice el mensaje, en el formato del detalle de auditoría.</summary>
        internal string EstadoAuditoria { get; }

        internal ExportacionIncompletaException(string mensaje, string estadoAuditoria, Exception causa) : base(mensaje, causa)
        {
            EstadoAuditoria = estadoAuditoria;
        }
    }

    /// <summary>
    /// CSV de un trimestre natural: pagos por miembro, su resumen y las visitas. Solo lee, y nunca incluye teléfono, dirección, edad ni huella.
    /// </summary>
    public sealed class ExportacionTrimestral
    {
        private sealed class Pago
        {
            public long? IdMiembro;
            public string Miembro;
            public string Plan;
            public DateTime Fecha;
            public decimal Monto;
            public string Medio;
            public string Folio;
            public bool EsDevolucion;
        }

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        /// <summary>Seam de pruebas: mueve un archivo (origen, destino) al publicar o al devolver los anteriores.</summary>
        internal Action<string, string> MoverArchivo { get; set; } = File.Move;

        /// <summary>Seam de pruebas: lista la carpeta. A diferencia de File.Exists, falla si la red está cortada en vez de decir que no hay nada.</summary>
        internal Func<string, string[]> ListarArchivos { get; set; } = Directory.GetFiles;

        public ExportacionTrimestral()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        /// <summary>Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir cada conexión (p. ej. EXECUTE AS).</summary>
        internal ExportacionTrimestral(string customConnectionString, Action<SqlConnection> alAbrir = null)
        {
            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        public static string[] NombresArchivos(int anio, int trimestre)
        {
            string sufijo = string.Format(CultureInfo.InvariantCulture, "_{0:0000}-T{1}.csv", anio, trimestre);
            return new[] { "Pagos_por_miembro" + sufijo, "Resumen_por_miembro" + sufijo, "Visitas" + sufijo };
        }

        /// <summary>Año del primer pago o visita, para ofrecer solo años con datos.</summary>
        public int ObtenerPrimerAnio()
        {
            Autorizacion.Exigir(PermisoOperacion.ExportarDatos, "Consultar periodos para exportar");
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(
                    "SELECT YEAR(MIN(f)) FROM (SELECT MIN(Fecha) AS f FROM dbo.Pagos UNION ALL SELECT MIN(fecha) FROM dbo.Visitas) AS t;", conn))
                {
                    object valor = cmd.ExecuteScalar();
                    int anio = valor == null || valor == DBNull.Value ? DateTime.Today.Year : Convert.ToInt32(valor, CultureInfo.InvariantCulture);
                    return Math.Min(anio, DateTime.Today.Year);
                }
            }
        }

        /// <summary>
        /// Escribe los tres archivos en <paramref name="carpeta"/>, reemplazando los del mismo trimestre: o se reemplazan los tres o se
        /// conservan los tres anteriores; si eso no se cumple o no se puede comprobar, <see cref="ExportacionIncompletaException"/> dice qué revisar. Solo los autoriza,
        /// y se le atribuyen, la misma sesión que empezó la exportación. Dos puestos no pueden exportar a la vez en la misma carpeta.
        /// <para>
        /// Orden (#101): escribe los temporales, confirma en SQL la autorización (EXPORTAR_CSV_AUTORIZAR), publica sin ninguna transacción
        /// abierta y registra el resultado (EXPORTAR_CSV, EXITOSO o ERROR). Ningún archivo definitivo existe sin su autorización confirmada;
        /// una autorización sin resultado indica que el programa terminó, o se perdió la conexión, antes de anotarlo.
        /// </para>
        /// Con <paramref name="sesionEsperada"/> solo la empieza la sesión que la pidió (#120).
        /// </summary>
        public ResultadoExportacion Exportar(string carpeta, int anio, int trimestre, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.ExportarDatos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Exportar datos del trimestre", sesionEsperada);
            long generacionSesion = sesionEsperada ?? SesionOperador.ObtenerGeneracionSiCoincide(operador);
            if (trimestre < 1 || trimestre > 4) throw new ArgumentOutOfRangeException(nameof(trimestre));
            if (anio < 1753 || anio > 9998) throw new ArgumentOutOfRangeException(nameof(anio));
            if (string.IsNullOrWhiteSpace(carpeta) || !Directory.Exists(carpeta))
            {
                throw new DirectoryNotFoundException("La carpeta elegida no existe.");
            }

            using (BloquearCarpeta(carpeta))
            {
                return ExportarEnCarpeta(carpeta, anio, trimestre, operador, generacionSesion, permiso);
            }
        }

        private static FileStream BloquearCarpeta(string carpeta)
        {
            try
            {
                // Se borra solo al cerrarse, también si el programa termina de golpe.
                return new FileStream(
                    Path.Combine(carpeta, "Exportacion_en_curso.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None, 1, FileOptions.DeleteOnClose);
            }
            catch (IOException ex) when ((ex.HResult & 0xFFFF) == 32) // ERROR_SHARING_VIOLATION
            {
                throw new InvalidOperationException(
                    "Otro puesto está exportando en esta misma carpeta. Espera a que termine e inténtalo de nuevo.", ex);
            }
        }

        private ResultadoExportacion ExportarEnCarpeta(
            string carpeta, int anio, int trimestre, OperadorAutenticado operador, long generacionSesion, PermisoOperacion permiso)
        {
            DateTime inicio = new DateTime(anio, (trimestre - 1) * 3 + 1, 1);
            DateTime fin = inicio.AddMonths(3);

            List<Pago> pagos = new List<Pago>();
            StringBuilder visitas = Encabezado("Fecha", "Nombre", "Precio");
            ResultadoExportacion resultado = new ResultadoExportacion();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                const string devolucionesExport = @"
                    UNION ALL
                    SELECT p.IdMiembro,
                           COALESCE(NULLIF(LTRIM(RTRIM(mi.nombre)), N''), NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), N'Socio desconocido') AS Miembro,
                           N'Devolución · ' + COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin membresía') AS NombrePlan,
                           d.FechaHora AS Fecha, -d.Importe AS Monto, d.MedioPago AS Medio, d.Folio AS Folio, CAST(1 AS BIT) AS EsDevolucion, d.id AS OrdenId
                    FROM dbo.PagosDevoluciones d
                    INNER JOIN dbo.Pagos p ON p.id = d.PagoId
                    LEFT JOIN dbo.Miembros mi ON mi.id = p.IdMiembro
                    LEFT JOIN dbo.Membresias me ON me.id = p.IdMembresia
                    WHERE d.FechaHora >= @Inicio AND d.FechaHora < @Fin";

                using (SqlCommand cmd = new SqlCommand(Pagos_conexion.ConDevoluciones(@"
                    SELECT IdMiembro, Miembro, NombrePlan, Fecha, Monto, Medio, Folio, EsDevolucion
                    FROM (
                        SELECT p.IdMiembro,
                               COALESCE(NULLIF(LTRIM(RTRIM(mi.nombre)), N''), NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), N'Socio desconocido') AS Miembro,
                               COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin membresía') AS NombrePlan,
                               p.Fecha, p.Monto, ISNULL(p.MedioPago, N'') AS Medio, ISNULL(p.FolioComprobante, N'') AS Folio, CAST(0 AS BIT) AS EsDevolucion, p.id AS OrdenId
                        FROM dbo.Pagos p
                        LEFT JOIN dbo.Miembros mi ON mi.id = p.IdMiembro
                        LEFT JOIN dbo.Membresias me ON me.id = p.IdMembresia
                        WHERE p.Fecha >= @Inicio AND p.Fecha < @Fin
                        {Devoluciones}
                    ) AS Movs
                    ORDER BY Miembro, IdMiembro, Fecha, EsDevolucion, OrdenId;", "{Devoluciones}", devolucionesExport), conn))
                {
                    Rango(cmd, inicio, fin);
                    using (SqlDataReader r = cmd.ExecuteReader())
                    {
                        while (r.Read())
                        {
                            pagos.Add(new Pago
                            {
                                IdMiembro = r.IsDBNull(0) ? (long?)null : r.GetInt64(0),
                                Miembro = r.GetString(1),
                                Plan = r.GetString(2),
                                Fecha = r.GetDateTime(3),
                                Monto = r.GetDecimal(4),
                                Medio = r.GetString(5),
                                Folio = r.GetString(6),
                                EsDevolucion = r.GetBoolean(7)
                            });
                        }
                    }
                }

                using (SqlCommand cmd = new SqlCommand(
                    "SELECT fecha, nombre, precio FROM dbo.Visitas WHERE fecha >= @Inicio AND fecha < @Fin ORDER BY fecha, id;", conn))
                {
                    Rango(cmd, inicio, fin);
                    using (SqlDataReader r = cmd.ExecuteReader())
                    {
                        while (r.Read())
                        {
                            Fila(visitas, Fecha(r.GetDateTime(0)), Texto(r.GetString(1)), Importe(r.GetDecimal(2)));
                            resultado.Visitas++;
                        }
                    }
                }
            }

            StringBuilder detalle = Encabezado("Número", "Miembro", "Plan", "Fecha", "Monto", "Medio de pago", "Folio");
            foreach (Pago p in pagos)
            {
                Fila(detalle, Numero(p.IdMiembro), Texto(p.Miembro), Texto(p.Plan), Fecha(p.Fecha), Importe(p.Monto), Texto(p.Medio), Texto(p.Folio));
            }

            // Un socio borrado ya no tiene número: sus pagos se agrupan por el nombre que guardaron.
            StringBuilder resumen = Encabezado("Número", "Miembro", "Pagos", "Total", "Último pago");
            foreach (var g in pagos.GroupBy(p => p.IdMiembro.HasValue ? "#" + p.IdMiembro.Value : "=" + p.Miembro.ToUpperInvariant()))
            {
                Pago primero = g.First();
                int cantidadPagos = g.Count(p => !p.EsDevolucion);
                DateTime ultimoPago = g.Any(p => !p.EsDevolucion) ? g.Where(p => !p.EsDevolucion).Max(p => p.Fecha) : g.Max(p => p.Fecha);
                Fila(resumen, Numero(primero.IdMiembro), Texto(primero.Miembro), cantidadPagos.ToString(CultureInfo.InvariantCulture),
                    Importe(g.Sum(p => p.Monto)), Fecha(ultimoPago));
            }

            resultado.Pagos = pagos.Count;
            string[] nombres = NombresArchivos(anio, trimestre);
            StringBuilder[] contenidos = { detalle, resumen, visitas };

            string marca = Guid.NewGuid().ToString("N");
            string[] destinos = nombres.Select(n => Path.Combine(carpeta, n)).ToArray();
            string[] temporales = destinos.Select(d => d + "." + marca + ".tmp").ToArray();
            string[] anteriores = destinos.Select(d => d + "." + marca + ".anterior").ToArray();
            try
            {
                // Primero los tres temporales y después los nombres definitivos: un disco lleno no deja un archivo a medias.
                for (int i = 0; i < temporales.Length; i++)
                {
                    File.WriteAllText(temporales[i], contenidos[i].ToString(), new UTF8Encoding(true));
                }

                // El mismo identificador une los dos eventos y aparece en el nombre de los archivos «.anterior».
                string detalleAuditoria = string.Format(
                    CultureInfo.InvariantCulture, "Trimestre={0:0000}-T{1}; Pagos={2}; Visitas={3}; Exportacion={4}",
                    anio, trimestre, resultado.Pagos, resultado.Visitas, marca);
                Autorizar(operador, generacionSesion, permiso, detalleAuditoria + "; Estado=Autorizada, sin publicar todavía");
                try
                {
                    Publicar(temporales, destinos, anteriores);
                }
                catch (Exception ex)
                {
                    ExportacionIncompletaException incompleta = ex as ExportacionIncompletaException;
                    string estado = incompleta != null ? incompleta.EstadoAuditoria : "No publicada, la carpeta quedó como estaba";
                    if (RegistrarResultado(operador, ResultadoAuditoria.Error, detalleAuditoria + "; Estado=" + estado)) throw;

                    string mensaje = ex.Message + " Tampoco se pudo confirmar que el fallo quedara anotado en la auditoría.";
                    if (incompleta != null) throw new ExportacionIncompletaException(mensaje, estado, ex);
                    throw new IOException(mensaje, ex);
                }

                if (!RegistrarResultado(operador, ResultadoAuditoria.Exitoso, detalleAuditoria))
                {
                    resultado.Aviso = "Los tres archivos se guardaron, pero no se pudo confirmar que el resultado quedara anotado en la auditoría.";
                }
            }
            finally
            {
                BorrarSiSePuede(temporales);
            }

            BorrarSiSePuede(anteriores);
            resultado.Archivos.AddRange(destinos);
            return resultado;
        }

        /// <summary>
        /// Comprueba aquí y en el servidor que sigue vigente la sesión de quien empezó y confirma la autorización a su nombre. Al volver no
        /// queda ninguna transacción abierta. Desde ese momento la publicación está autorizada: cerrar o revocar la sesión después no la
        /// detiene (decisión de #101), porque impedirlo obligaría a retener la sesión en SQL mientras se mueven los archivos.
        /// </summary>
        private void Autorizar(OperadorAutenticado operador, long generacionSesion, PermisoOperacion permiso, string detalle)
        {
            EnTransaccion((conn, transaccion, revertirSeguro) =>
            {
                Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, permiso, revertirSeguro);
                Autorizacion.VerificarSesionServidorEnTransaccion(
                    conn, transaccion, operador, permiso, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);
                Auditoria.RegistrarEnTransaccion(
                    conn, transaccion, Evento(OperacionAuditoria.ExportarCsvAutorizar, operador, ResultadoAuditoria.Exitoso, detalle));
                Autorizacion.ConfirmarConSesionContinuaVigente(operador, generacionSesion, permiso, transaccion.Commit, revertirSeguro);
            });
        }

        /// <summary>
        /// Anota cómo terminó una exportación ya autorizada, a nombre de quien la inició aunque su sesión haya terminado. Devuelve
        /// <c>false</c> si no pudo confirmarlo (el COMMIT pudo completarse y perderse la respuesta): los archivos ya no cambian por eso, y quien llama avisa al usuario.
        /// </summary>
        private bool RegistrarResultado(OperadorAutenticado operador, string resultado, string detalle)
        {
            try
            {
                EnTransaccion((conn, transaccion, revertirSeguro) =>
                {
                    Auditoria.RegistrarEnTransaccion(conn, transaccion, Evento(OperacionAuditoria.ExportarCsv, operador, resultado, detalle));
                    transaccion.Commit();
                });
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        private static EventoAuditoria Evento(string operacion, OperadorAutenticado operador, string resultado, string detalle)
        {
            return Auditoria.ConstruirEvento(
                CategoriaAuditoria.Configuracion, operacion, entidad: "Exportacion", detalle: detalle, resultado: resultado, operadorExplicito: operador);
        }

        private void EnTransaccion(Action<SqlConnection, SqlTransaction, Action> accion)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        accion(conn, transaccion, revertirSeguro);
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Aparta los archivos anteriores (falla aquí, sin tocar su contenido, si alguno está abierto en Excel) y da a los nuevos su nombre
        /// definitivo. Solo cambia nombres dentro de la carpeta. Si algo falla, devuelve los anteriores a su sitio y lo comprueba; si no
        /// quedaron así o no puede comprobarlo, lanza <see cref="ExportacionIncompletaException"/>.
        /// </summary>
        private void Publicar(string[] temporales, string[] destinos, string[] anteriores)
        {
            string carpeta = Path.GetDirectoryName(destinos[0]);
            HashSet<string> alEmpezar = NombresEn(carpeta);
            bool[] habia = destinos.Select(d => alEmpezar.Contains(Path.GetFileName(d))).ToArray();
            int apartando = 0, colocando = -1;
            try
            {
                for (; apartando < destinos.Length; apartando++)
                {
                    if (habia[apartando]) MoverArchivo(destinos[apartando], anteriores[apartando]);
                }

                for (colocando = 0; colocando < destinos.Length; colocando++)
                {
                    MoverArchivo(temporales[colocando], destinos[colocando]);
                }
            }
            catch (Exception original)
            {
                // En una carpeta de red un movimiento puede completarse y aun así devolver un error: se intenta deshacer también el que falló.
                // Es seguro: File.Move nunca sobrescribe, y solo se intenta colocar un archivo nuevo cuando el anterior ya está apartado.
                for (int i = 0; i < destinos.Length; i++)
                {
                    if (i <= colocando) IntentarMover(destinos[i], temporales[i]);
                    if (habia[i] && i <= apartando) IntentarMover(anteriores[i], destinos[i]);
                }

                ExigirComoEstaba(carpeta, destinos, anteriores, habia, original);
                throw;
            }
        }

        private void IntentarMover(string origen, string destino)
        {
            // El resultado no se deduce del error: ExigirComoEstaba mira cómo quedó la carpeta.
            try { MoverArchivo(origen, destino); } catch (Exception) { }
        }

        private HashSet<string> NombresEn(string carpeta)
        {
            return new HashSet<string>(ListarArchivos(carpeta).Select(Path.GetFileName), StringComparer.OrdinalIgnoreCase);
        }

        /// <summary>
        /// Vuelve sin más solo si comprueba que la carpeta quedó como estaba: cada CSV que había está en su sitio sin copia «.anterior» (el
        /// nuevo solo pudo ocupar su nombre con el anterior apartado), y no hay ninguno que no estuviera.
        /// </summary>
        private void ExigirComoEstaba(string carpeta, string[] destinos, string[] anteriores, bool[] habia, Exception original)
        {
            string[] csv = destinos.Select(Path.GetFileName).ToArray();
            string[] previos = anteriores.Select(Path.GetFileName).ToArray();
            HashSet<string> ahora;
            try
            {
                ahora = NombresEn(carpeta);
            }
            catch (Exception)
            {
                throw new ExportacionIncompletaException(
                    original.Message + " No se pudo comprobar cómo quedó la carpeta. Cuando vuelva a estar disponible, revisa " +
                    string.Join("; ", csv.Select((n, i) => "«" + n + "»" + (habia[i] ? " y su versión anterior, «" + previos[i] + "»" : string.Empty))) + ".",
                    "Sin comprobar; Revisar=" + string.Join(", ", csv) + " y sus .anterior",
                    original);
            }

            int[] cambiados = Enumerable.Range(0, csv.Length).Where(i => ahora.Contains(csv[i]) != habia[i] || ahora.Contains(previos[i])).ToArray();
            if (cambiados.Length == 0) return;

            throw new ExportacionIncompletaException(
                original.Message + " No se pudo dejar la carpeta como estaba: " +
                string.Join("; ", cambiados.Select(i => "«" + csv[i] + "» " + (ahora.Contains(csv[i]) ? "quedó con los datos nuevos" : "no quedó en la carpeta") +
                    (ahora.Contains(previos[i]) ? " y el anterior se llama «" + previos[i] + "»" : string.Empty))) +
                ". Revísala antes de usar esos archivos.",
                "Incompleta; Revisar=" + string.Join(", ", cambiados.Select(i => csv[i])) + " y sus .anterior",
                original);
        }

        private static void BorrarSiSePuede(IEnumerable<string> archivos)
        {
            foreach (string archivo in archivos)
            {
                try { File.Delete(archivo); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }

        private static void Rango(SqlCommand cmd, DateTime inicio, DateTime fin)
        {
            cmd.Parameters.Add("@Inicio", SqlDbType.DateTime).Value = inicio;
            cmd.Parameters.Add("@Fin", SqlDbType.DateTime).Value = fin;
        }

        private static StringBuilder Encabezado(params string[] columnas)
        {
            StringBuilder sb = new StringBuilder();
            Fila(sb, columnas);
            return sb;
        }

        private static void Fila(StringBuilder sb, params string[] campos)
        {
            sb.Append(string.Join(",", campos)).Append("\r\n");
        }

        private static string Numero(long? id) => id.HasValue ? id.Value.ToString(CultureInfo.InvariantCulture) : string.Empty;

        private static string Fecha(DateTime fecha) => fecha.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

        private static string Importe(decimal importe) => importe.ToString("0.00", CultureInfo.InvariantCulture);

        /// <summary>Entrecomilla y neutraliza lo que Excel ejecutaría como fórmula.</summary>
        internal static string Texto(string valor)
        {
            string limpio = (valor ?? string.Empty).Replace("\r", " ").Replace("\n", " ").Replace("\t", " ").Trim();
            if (limpio.Length > 0 && "=+-@".IndexOf(limpio[0]) >= 0) limpio = "'" + limpio;
            return "\"" + limpio.Replace("\"", "\"\"") + "\"";
        }
    }
}
