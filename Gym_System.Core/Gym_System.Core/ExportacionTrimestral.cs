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
        }

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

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
        /// conservan los tres anteriores. Solo los publica, y los atribuye, la misma sesión que empezó la exportación. Dos puestos no pueden
        /// exportar a la vez en la misma carpeta.
        /// </summary>
        public ResultadoExportacion Exportar(string carpeta, int anio, int trimestre)
        {
            const PermisoOperacion permiso = PermisoOperacion.ExportarDatos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Exportar datos del trimestre");
            long generacionSesion = SesionOperador.ObtenerGeneracionSiCoincide(operador);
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
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT p.IdMiembro,
                           COALESCE(NULLIF(LTRIM(RTRIM(mi.nombre)), N''), NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), N'Socio desconocido'),
                           COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin membresía'),
                           p.Fecha, p.Monto, ISNULL(p.MedioPago, N''), ISNULL(p.FolioComprobante, N'')
                    FROM dbo.Pagos p
                    LEFT JOIN dbo.Miembros mi ON mi.id = p.IdMiembro
                    LEFT JOIN dbo.Membresias me ON me.id = p.IdMembresia
                    WHERE p.Fecha >= @Inicio AND p.Fecha < @Fin
                    ORDER BY 2, p.IdMiembro, p.Fecha, p.id;", conn))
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
                                Folio = r.GetString(6)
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
                Fila(resumen, Numero(primero.IdMiembro), Texto(primero.Miembro), g.Count().ToString(CultureInfo.InvariantCulture),
                    Importe(g.Sum(p => p.Monto)), Fecha(g.Max(p => p.Fecha)));
            }

            resultado.Pagos = pagos.Count;
            string[] nombres = NombresArchivos(anio, trimestre);
            StringBuilder[] contenidos = { detalle, resumen, visitas };

            string marca = "." + Guid.NewGuid().ToString("N");
            string[] destinos = nombres.Select(n => Path.Combine(carpeta, n)).ToArray();
            string[] temporales = destinos.Select(d => d + marca + ".tmp").ToArray();
            string[] anteriores = destinos.Select(d => d + marca + ".anterior").ToArray();
            try
            {
                // Primero los tres temporales y después los nombres definitivos: un disco lleno no deja un archivo a medias.
                for (int i = 0; i < temporales.Length; i++)
                {
                    File.WriteAllText(temporales[i], contenidos[i].ToString(), new UTF8Encoding(true));
                }

                string detalleAuditoria = string.Format(
                    CultureInfo.InvariantCulture, "Trimestre={0:0000}-T{1}; Pagos={2}; Visitas={3}", anio, trimestre, resultado.Pagos, resultado.Visitas);
                AuditarYPublicar(operador, generacionSesion, permiso, detalleAuditoria, confirmar => Publicar(temporales, destinos, anteriores, confirmar));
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
        /// Comprueba aquí y en el servidor que sigue vigente la sesión de quien empezó, registra la exportación a su nombre y publica. La
        /// transacción retiene la sesión: nadie puede cerrarla ni revocarla, tampoco desde otro puesto, hasta colocar el último archivo.
        /// </summary>
        private void AuditarYPublicar(
            OperadorAutenticado operador, long generacionSesion, PermisoOperacion permiso, string detalle, Action<Action> publicar)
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
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, permiso, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn, transaccion, operador, permiso, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);
                        Auditoria.RegistrarEnTransaccion(conn, transaccion, Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Configuracion,
                            OperacionAuditoria.ExportarCsv,
                            entidad: "Exportacion",
                            detalle: detalle,
                            operadorExplicito: operador));
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador, generacionSesion, permiso, () => publicar(transaccion.Commit), revertirSeguro);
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
        /// definitivo. Solo cambia nombres dentro de la carpeta. Si algo falla, incluida <paramref name="confirmar"/> (el COMMIT de la
        /// auditoría), devuelve los anteriores a su sitio.
        /// </summary>
        private static void Publicar(string[] temporales, string[] destinos, string[] anteriores, Action confirmar)
        {
            int publicados = 0;
            try
            {
                for (int i = 0; i < destinos.Length; i++)
                {
                    if (File.Exists(destinos[i])) File.Move(destinos[i], anteriores[i]);
                }

                for (; publicados < destinos.Length; publicados++)
                {
                    File.Move(temporales[publicados], destinos[publicados]);
                }

                confirmar();
            }
            catch (Exception original)
            {
                bool restaurados = true;
                for (int i = 0; i < destinos.Length; i++)
                {
                    try
                    {
                        if (i < publicados) File.Move(destinos[i], temporales[i]);
                        if (File.Exists(anteriores[i])) File.Move(anteriores[i], destinos[i]);
                    }
                    catch (Exception)
                    {
                        restaurados = false;
                    }
                }

                if (restaurados) throw;
                throw new IOException(
                    original.Message + " Algún archivo anterior no pudo volver a su nombre: sigue en la carpeta con la terminación «.anterior».", original);
            }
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
