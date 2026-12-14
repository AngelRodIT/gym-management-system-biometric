using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// Persistencia SQL Server para dbo.AuditoriaOperaciones.
    /// Aplica política de retención trimestral sin borrado automático (solo inserción, consulta y marcado de archivo).
    /// </summary>
    public sealed class Auditoria_conexion : IRepositorioAuditoria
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

                using (SqlCommand cmd = new SqlCommand(query, conn))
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
        }

        public List<EventoAuditoria> Consultar(
            DateTime? desdeUtc,
            DateTime? hastaUtc,
            string categoria,
            string trimestre,
            bool incluirArchivados,
            int limite)
        {
            List<EventoAuditoria> eventos = new List<EventoAuditoria>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT TOP (@Limite)
                        id,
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
                        trimestre,
                        archivadoUtc,
                        archivadoPorOperadorId
                    FROM dbo.AuditoriaOperaciones
                    WHERE (@DesdeUtc IS NULL OR fechaUtc >= @DesdeUtc)
                      AND (@HastaUtc IS NULL OR fechaUtc < @HastaUtc)
                      AND (@Categoria IS NULL OR categoria = @Categoria)
                      AND (@Trimestre IS NULL OR trimestre = @Trimestre)
                      AND (@IncluirArchivados = 1 OR archivadoUtc IS NULL)
                    ORDER BY fechaUtc DESC, id DESC";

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
            List<ResumenTrimestreAuditoria> resumen = new List<ResumenTrimestreAuditoria>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT
                        trimestre,
                        COUNT_BIG(*) AS totalEventos,
                        SUM(CASE WHEN archivadoUtc IS NULL THEN 1 ELSE 0 END) AS pendientesArchivo,
                        SUM(CASE WHEN archivadoUtc IS NOT NULL THEN 1 ELSE 0 END) AS archivados,
                        MAX(archivadoUtc) AS ultimaFechaArchivadoUtc
                    FROM dbo.AuditoriaOperaciones
                    GROUP BY trimestre
                    ORDER BY trimestre DESC";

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

        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    UPDATE dbo.AuditoriaOperaciones
                    SET archivadoUtc = @ArchivadoUtc,
                        archivadoPorOperadorId = @AdminId
                    WHERE trimestre = @Trimestre
                      AND archivadoUtc IS NULL";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@ArchivadoUtc", SqlDbType.DateTime2).Value = archivadoUtc;
                    cmd.Parameters.Add("@AdminId", SqlDbType.BigInt).Value = adminOperadorId;
                    cmd.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value = trimestre;

                    return cmd.ExecuteNonQuery();
                }
            }
        }
    }
}
