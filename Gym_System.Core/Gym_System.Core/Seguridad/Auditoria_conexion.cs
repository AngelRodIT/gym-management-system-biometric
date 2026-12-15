using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// Persistencia SQL Server estrictamente append-only para dbo.AuditoriaOperaciones y dbo.AuditoriaArchivoTrimestral.
    /// Es internal para impedir consultas o inserciones eludiendo la autorización de Auditoria.
    /// No ejecuta UPDATE ni DELETE sobre ninguna tabla de auditoría.
    /// </summary>
    internal sealed class Auditoria_conexion : IRepositorioAuditoria
    {
        private readonly string connectionString;

        public Auditoria_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            connectionString = settings.ConnectionString;
        }

        public Auditoria_conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            connectionString = customConnectionString;
        }

        public long Insertar(EventoAuditoria evento)
        {
            if (evento == null)
            {
                throw new ArgumentNullException(nameof(evento));
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                return InsertarInterno(conn, null, evento);
            }
        }

        internal static long InsertarEnTransaccion(SqlConnection conn, SqlTransaction tx, EventoAuditoria evento)
        {
            if (conn == null)
            {
                throw new ArgumentNullException(nameof(conn));
            }

            if (tx == null)
            {
                throw new ArgumentNullException(nameof(tx));
            }

            if (evento == null)
            {
                throw new ArgumentNullException(nameof(evento));
            }

            return InsertarInterno(conn, tx, evento);
        }

        private static long InsertarInterno(SqlConnection conn, SqlTransaction tx, EventoAuditoria evento)
        {
            const string query = @"
                INSERT INTO dbo.AuditoriaOperaciones
                (
                    fechaUtc,
                    operadorId,
                    operadorUsuario,
                    operadorRol,
                    categoria,
                    operacion,
                    entidad,
                    entidadId,
                    motivo,
                    detalle,
                    resultado,
                    trimestre
                )
                OUTPUT INSERTED.id
                VALUES
                (
                    @FechaUtc,
                    @OperadorId,
                    @OperadorUsuario,
                    @OperadorRol,
                    @Categoria,
                    @Operacion,
                    @Entidad,
                    @EntidadId,
                    @Motivo,
                    @Detalle,
                    @Resultado,
                    @Trimestre
                )";

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@FechaUtc", SqlDbType.DateTime2).Value = evento.FechaUtc;
                cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value =
                    evento.OperadorId.HasValue ? (object)evento.OperadorId.Value : DBNull.Value;
                cmd.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = evento.OperadorUsuario ?? "sistema";
                cmd.Parameters.Add("@OperadorRol", SqlDbType.NVarChar, 20).Value = evento.OperadorRol ?? RolOperador.Sistema;
                cmd.Parameters.Add("@Categoria", SqlDbType.NVarChar, 30).Value = evento.Categoria;
                cmd.Parameters.Add("@Operacion", SqlDbType.NVarChar, 60).Value = evento.Operacion;
                cmd.Parameters.Add("@Entidad", SqlDbType.NVarChar, 40).Value =
                    string.IsNullOrWhiteSpace(evento.Entidad) ? (object)DBNull.Value : evento.Entidad;
                cmd.Parameters.Add("@EntidadId", SqlDbType.BigInt).Value =
                    evento.EntidadId.HasValue ? (object)evento.EntidadId.Value : DBNull.Value;
                cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudMotivo).Value =
                    string.IsNullOrWhiteSpace(evento.Motivo) ? (object)DBNull.Value : evento.Motivo;
                cmd.Parameters.Add("@Detalle", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudDetalle).Value =
                    string.IsNullOrWhiteSpace(evento.Detalle) ? (object)DBNull.Value : evento.Detalle;
                cmd.Parameters.Add("@Resultado", SqlDbType.NVarChar, 20).Value = evento.Resultado ?? ResultadoAuditoria.Exitoso;
                cmd.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value =
                    string.IsNullOrWhiteSpace(evento.Trimestre) ? Auditoria.CalcularTrimestre(evento.FechaUtc) : evento.Trimestre;

                object inserted = cmd.ExecuteScalar();
                return inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
            }
        }

        public List<EventoAuditoria> Consultar(
            DateTime? desdeUtc,
            DateTime? hastaUtc,
            string categoria,
            string trimestre,
            bool incluirArchivados,
            int limite)
        {
            Autorizacion.Exigir(PermisoOperacion.VerAuditoria, "Consultar auditoría de operaciones");

            List<EventoAuditoria> eventos = new List<EventoAuditoria>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT TOP (@Limite)
                        o.id,
                        o.fechaUtc,
                        o.operadorId,
                        o.operadorUsuario,
                        o.operadorRol,
                        o.categoria,
                        o.operacion,
                        o.entidad,
                        o.entidadId,
                        o.motivo,
                        o.detalle,
                        o.resultado,
                        o.trimestre,
                        a.archivadoUtc,
                        a.archivadoPorOperadorId
                    FROM dbo.AuditoriaOperaciones AS o
                    LEFT JOIN dbo.AuditoriaArchivoTrimestral AS a
                        ON a.trimestre = o.trimestre
                    WHERE (@DesdeUtc IS NULL OR o.fechaUtc >= @DesdeUtc)
                      AND (@HastaUtc IS NULL OR o.fechaUtc < @HastaUtc)
                      AND (@Categoria IS NULL OR o.categoria = @Categoria)
                      AND (@Trimestre IS NULL OR o.trimestre = @Trimestre)
                      AND (@IncluirArchivados = 1 OR a.archivadoUtc IS NULL)
                    ORDER BY o.fechaUtc DESC, o.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Limite", SqlDbType.Int).Value = limite;
                    cmd.Parameters.Add("@DesdeUtc", SqlDbType.DateTime2).Value =
                        desdeUtc.HasValue ? (object)desdeUtc.Value : DBNull.Value;
                    cmd.Parameters.Add("@HastaUtc", SqlDbType.DateTime2).Value =
                        hastaUtc.HasValue ? (object)hastaUtc.Value : DBNull.Value;
                    cmd.Parameters.Add("@Categoria", SqlDbType.NVarChar, 30).Value =
                        string.IsNullOrWhiteSpace(categoria) ? (object)DBNull.Value : categoria;
                    cmd.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value =
                        string.IsNullOrWhiteSpace(trimestre) ? (object)DBNull.Value : trimestre;
                    cmd.Parameters.Add("@IncluirArchivados", SqlDbType.Bit).Value = incluirArchivados;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            eventos.Add(new EventoAuditoria
                            {
                                Id = reader.GetInt64(0),
                                FechaUtc = DateTime.SpecifyKind(reader.GetDateTime(1), DateTimeKind.Utc),
                                OperadorId = reader.IsDBNull(2) ? (long?)null : reader.GetInt64(2),
                                OperadorUsuario = reader.GetString(3),
                                OperadorRol = reader.GetString(4),
                                Categoria = reader.GetString(5),
                                Operacion = reader.GetString(6),
                                Entidad = reader.IsDBNull(7) ? null : reader.GetString(7),
                                EntidadId = reader.IsDBNull(8) ? (long?)null : reader.GetInt64(8),
                                Motivo = reader.IsDBNull(9) ? null : reader.GetString(9),
                                Detalle = reader.IsDBNull(10) ? null : reader.GetString(10),
                                Resultado = reader.GetString(11),
                                Trimestre = reader.GetString(12),
                                ArchivadoUtc = reader.IsDBNull(13)
                                    ? (DateTime?)null
                                    : DateTime.SpecifyKind(reader.GetDateTime(13), DateTimeKind.Utc),
                                ArchivadoPorOperadorId = reader.IsDBNull(14) ? (long?)null : reader.GetInt64(14)
                            });
                        }
                    }
                }
            }

            return eventos;
        }

        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral()
        {
            Autorizacion.Exigir(PermisoOperacion.VerAuditoria, "Consultar resumen trimestral de auditoría");

            List<ResumenTrimestreAuditoria> resumen = new List<ResumenTrimestreAuditoria>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT
                        o.trimestre,
                        COUNT_BIG(*) AS totalEventos,
                        SUM(CASE WHEN a.archivadoUtc IS NULL THEN 1 ELSE 0 END) AS pendientesArchivo,
                        SUM(CASE WHEN a.archivadoUtc IS NOT NULL THEN 1 ELSE 0 END) AS archivados,
                        MAX(a.archivadoUtc) AS ultimaFechaArchivadoUtc
                    FROM dbo.AuditoriaOperaciones AS o
                    LEFT JOIN dbo.AuditoriaArchivoTrimestral AS a
                        ON a.trimestre = o.trimestre
                    GROUP BY o.trimestre
                    ORDER BY o.trimestre DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        resumen.Add(new ResumenTrimestreAuditoria
                        {
                            Trimestre = reader.GetString(0),
                            TotalEventos = reader.GetInt64(1),
                            EventosPendientesArchivo = Convert.ToInt64(reader.GetValue(2)),
                            EventosArchivados = Convert.ToInt64(reader.GetValue(3)),
                            UltimaFechaArchivadoUtc = reader.IsDBNull(4)
                                ? (DateTime?)null
                                : DateTime.SpecifyKind(reader.GetDateTime(4), DateTimeKind.Utc)
                        });
                    }
                }
            }

            return resumen;
        }

        /// <summary>
        /// Inserta un registro inmutable en dbo.AuditoriaArchivoTrimestral y su evento de auditoría dentro de una misma transacción.
        /// Nunca ejecuta UPDATE ni DELETE sobre dbo.AuditoriaOperaciones.
        /// </summary>
        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc, EventoAuditoria eventoArchivo)
        {
            Autorizacion.Exigir(PermisoOperacion.ArchivarAuditoria, "Archivar trimestre de auditoría");
            if (eventoArchivo == null)
            {
                throw new ArgumentNullException(nameof(eventoArchivo), "El archivo trimestral exige evento de auditoría atómico.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    try
                    {
                        const string queryExiste = @"
                            SELECT COUNT(*)
                            FROM dbo.AuditoriaArchivoTrimestral WITH (UPDLOCK, HOLDLOCK)
                            WHERE trimestre = @Trimestre";

                        int yaArchivado;
                        using (SqlCommand cmdExiste = new SqlCommand(queryExiste, conn, tx))
                        {
                            cmdExiste.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value = trimestre;
                            yaArchivado = Convert.ToInt32(cmdExiste.ExecuteScalar());
                        }

                        if (yaArchivado > 0)
                        {
                            tx.Rollback();
                            return 0;
                        }

                        const string queryContar = @"
                            SELECT COUNT_BIG(*)
                            FROM dbo.AuditoriaOperaciones
                            WHERE trimestre = @Trimestre";

                        long totalEventos;
                        using (SqlCommand cmdContar = new SqlCommand(queryContar, conn, tx))
                        {
                            cmdContar.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value = trimestre;
                            totalEventos = Convert.ToInt64(cmdContar.ExecuteScalar());
                        }

                        if (totalEventos <= 0)
                        {
                            tx.Rollback();
                            return 0;
                        }

                        const string queryInsertArchivo = @"
                            INSERT INTO dbo.AuditoriaArchivoTrimestral
                            (
                                trimestre,
                                archivadoUtc,
                                archivadoPorOperadorId,
                                totalEventosAlArchivar,
                                observacion
                            )
                            VALUES
                            (
                                @Trimestre,
                                @ArchivadoUtc,
                                @AdminId,
                                @TotalEventos,
                                @Observacion
                            )";

                        using (SqlCommand cmdArchivo = new SqlCommand(queryInsertArchivo, conn, tx))
                        {
                            cmdArchivo.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value = trimestre;
                            cmdArchivo.Parameters.Add("@ArchivadoUtc", SqlDbType.DateTime2).Value = archivadoUtc;
                            cmdArchivo.Parameters.Add("@AdminId", SqlDbType.BigInt).Value = adminOperadorId;
                            cmdArchivo.Parameters.Add("@TotalEventos", SqlDbType.BigInt).Value = totalEventos;
                            cmdArchivo.Parameters.Add("@Observacion", SqlDbType.NVarChar, 300).Value =
                                "Revisión y archivado trimestral sin borrado automático";
                            cmdArchivo.ExecuteNonQuery();
                        }

                        if (eventoArchivo != null)
                        {
                            eventoArchivo.Detalle = AuditoriaSanitizador.Sanitizar(
                                "Trimestre=" + trimestre + "; EventosArchivados=" + totalEventos,
                                AuditoriaSanitizador.MaxLongitudDetalle);
                            InsertarInterno(conn, tx, eventoArchivo);
                        }

                        tx.Commit();
                        return totalEventos > int.MaxValue ? int.MaxValue : (int)totalEventos;
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }
    }
}
