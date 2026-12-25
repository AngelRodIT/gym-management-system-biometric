using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    public static class DecisionAccesoExcepcion
    {
        public const string Permitido = "PERMITIDO";
        public const string Denegado = "DENEGADO";

        public static string NormalizarYValidar(string decision)
        {
            if (string.IsNullOrWhiteSpace(decision))
            {
                throw new ArgumentException("Selecciona una decisión de acceso (PERMITIDO o DENEGADO).", nameof(decision));
            }

            string normalizada = decision.Trim().ToUpperInvariant();
            if (normalizada != Permitido && normalizada != Denegado)
            {
                throw new ArgumentException("Decisión de acceso no válida. Usa PERMITIDO o DENEGADO.", nameof(decision));
            }

            return normalizada;
        }
    }

    public sealed class ExcepcionAccesoRegistro
    {
        public long Id { get; set; }
        public DateTime FechaUtc { get; set; }
        public long? MiembroId { get; set; }
        public string SocioReferencia { get; set; }
        public string Decision { get; set; }
        public string Motivo { get; set; }
        public long OperadorId { get; set; }
        public string OperadorUsuario { get; set; }
    }

    internal interface IRepositorioExcepcionesAcceso
    {
        long Insertar(ExcepcionAccesoRegistro registro, EventoAuditoria eventoAuditoria = null);
        List<ExcepcionAccesoRegistro> ObtenerRecientes(int limite);
    }

    /// <summary>
    /// Persistencia SQL Server de excepciones de acceso con motivo registrado (dbo.ExcepcionesAcceso)
    /// y auditoría atómica dentro de la misma transacción.
    /// Es internal para exigir el paso por ServicioExcepcionesAcceso (permiso + sanitización + auditoría).
    /// </summary>
    internal sealed class ExcepcionesAcceso_conexion : IRepositorioExcepcionesAcceso
    {
        private readonly string connectionString;

        public ExcepcionesAcceso_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        public ExcepcionesAcceso_conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
        }

        public long Insertar(ExcepcionAccesoRegistro registro, EventoAuditoria eventoAuditoria = null)
        {
            Autorizacion.Exigir(PermisoOperacion.RegistrarExcepcionAcceso, "Registrar excepción de acceso");

            if (registro == null)
            {
                throw new ArgumentNullException(nameof(registro));
            }

            if (eventoAuditoria == null)
            {
                throw new ArgumentNullException(nameof(eventoAuditoria), "Registrar excepción de acceso exige evento de auditoría atómico.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    try
                    {
                        const string query = @"
                            INSERT INTO dbo.ExcepcionesAcceso
                            (
                                fechaUtc,
                                miembroId,
                                socioReferencia,
                                decision,
                                motivo,
                                operadorId,
                                operadorUsuario
                            )
                            OUTPUT INSERTED.id
                            VALUES
                            (
                                @FechaUtc,
                                @MiembroId,
                                -- Sin texto se guarda el nombre: el registro sigue identificado si después se borra al socio.
                                COALESCE(@SocioReferencia, (SELECT m.nombre FROM dbo.Miembros m WHERE m.id = @MiembroId)),
                                @Decision,
                                @Motivo,
                                @OperadorId,
                                @OperadorUsuario
                            )";

                        long nuevoId;
                        using (SqlCommand cmd = new SqlCommand(query, conn, tx))
                        {
                            cmd.Parameters.Add("@FechaUtc", SqlDbType.DateTime2).Value = registro.FechaUtc;
                            cmd.Parameters.Add("@MiembroId", SqlDbType.BigInt).Value =
                                registro.MiembroId.HasValue ? (object)registro.MiembroId.Value : DBNull.Value;
                            cmd.Parameters.Add("@SocioReferencia", SqlDbType.NVarChar, 100).Value =
                                string.IsNullOrWhiteSpace(registro.SocioReferencia) ? (object)DBNull.Value : registro.SocioReferencia;
                            cmd.Parameters.Add("@Decision", SqlDbType.NVarChar, 20).Value = registro.Decision;
                            cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudMotivo).Value = registro.Motivo;
                            cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = registro.OperadorId;
                            cmd.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = registro.OperadorUsuario;

                            object inserted = cmd.ExecuteScalar();
                            nuevoId = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                        }

                        if (nuevoId <= 0)
                        {
                            tx.Rollback();
                            throw new InvalidOperationException("No se pudo persistir la excepción de acceso.");
                        }

                        if (eventoAuditoria != null)
                        {
                            eventoAuditoria.EntidadId = nuevoId;
                            Auditoria.RegistrarEnTransaccion(conn, tx, eventoAuditoria);
                        }

                        tx.Commit();
                        return nuevoId;
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        public List<ExcepcionAccesoRegistro> ObtenerRecientes(int limite)
        {
            Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Consultar excepciones de acceso recientes");

            List<ExcepcionAccesoRegistro> lista = new List<ExcepcionAccesoRegistro>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT TOP (@Limite)
                        id,
                        fechaUtc,
                        miembroId,
                        socioReferencia,
                        decision,
                        motivo,
                        operadorId,
                        operadorUsuario
                    FROM dbo.ExcepcionesAcceso
                    ORDER BY fechaUtc DESC, id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Limite", SqlDbType.Int).Value = limite;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(new ExcepcionAccesoRegistro
                            {
                                Id = reader.GetInt64(0),
                                FechaUtc = DateTime.SpecifyKind(reader.GetDateTime(1), DateTimeKind.Utc),
                                MiembroId = reader.IsDBNull(2) ? (long?)null : reader.GetInt64(2),
                                SocioReferencia = reader.IsDBNull(3) ? null : reader.GetString(3),
                                Decision = reader.GetString(4),
                                Motivo = reader.GetString(5),
                                OperadorId = reader.GetInt64(6),
                                OperadorUsuario = reader.GetString(7)
                            });
                        }
                    }
                }
            }

            return lista;
        }
    }

    /// <summary>
    /// Servicio Core para registrar excepciones de acceso con motivo obligatorio,
    /// verificación de permisos y auditoría atómica libre de huellas biométricas y texto libre de socio.
    /// </summary>
    public sealed class ServicioExcepcionesAcceso
    {
        public const int LongitudMinimaMotivo = 5;

        private readonly IRepositorioExcepcionesAcceso _repositorio;
        private readonly bool _esRepositorioSql;

        public ServicioExcepcionesAcceso()
            : this(new ExcepcionesAcceso_conexion())
        {
        }

        internal ServicioExcepcionesAcceso(IRepositorioExcepcionesAcceso repositorio)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            _repositorio = repositorio;
            _esRepositorioSql = repositorio is ExcepcionesAcceso_conexion;
        }

        public ExcepcionAccesoRegistro RegistrarExcepcion(
            long? miembroId,
            string socioReferencia,
            string decision,
            string motivo,
            DateTime? ahoraUtc = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.RegistrarExcepcionAcceso,
                "Registrar excepción de acceso");

            if (miembroId.HasValue && miembroId.Value <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(miembroId), "El ID de socio debe ser mayor a cero.");
            }

            string decisionNorm = DecisionAccesoExcepcion.NormalizarYValidar(decision);
            string motivoLimpio = AuditoriaSanitizador.Sanitizar(motivo, AuditoriaSanitizador.MaxLongitudMotivo);

            if (string.IsNullOrWhiteSpace(motivoLimpio) || motivoLimpio.Length < LongitudMinimaMotivo)
            {
                throw new ArgumentException(
                    "Debes registrar un motivo claro de al menos " + LongitudMinimaMotivo + " caracteres.",
                    nameof(motivo));
            }

            string referenciaLimpia = AuditoriaSanitizador.Sanitizar(socioReferencia, 100);
            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

            ExcepcionAccesoRegistro registro = new ExcepcionAccesoRegistro
            {
                FechaUtc = marcaUtc,
                MiembroId = miembroId,
                SocioReferencia = referenciaLimpia,
                Decision = decisionNorm,
                Motivo = motivoLimpio,
                OperadorId = operador.Id,
                OperadorUsuario = operador.Usuario
            };

            // No copiar texto libre de nombre/referencia a dbo.AuditoriaOperaciones (minimización de datos).
            string detalleAuditoria = "Decision=" + decisionNorm +
                (miembroId.HasValue ? "; SocioId=" + miembroId.Value : string.Empty);

            EventoAuditoria eventoAuditoria = Auditoria.ConstruirEvento(
                CategoriaAuditoria.Acceso,
                OperacionAuditoria.AccesoExcepcion,
                entidad: "ExcepcionAcceso",
                entidadId: null,
                motivo: motivoLimpio,
                detalle: detalleAuditoria,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: operador);

            registro.Id = _repositorio.Insertar(registro, eventoAuditoria);

            if (!_esRepositorioSql)
            {
                Auditoria.RegistrarInterno(
                    eventoAuditoria.Categoria,
                    eventoAuditoria.Operacion,
                    eventoAuditoria.Entidad,
                    registro.Id,
                    eventoAuditoria.Motivo,
                    eventoAuditoria.Detalle,
                    eventoAuditoria.Resultado,
                    eventoAuditoria.FechaUtc,
                    operador);
            }

            return registro;
        }

        public List<ExcepcionAccesoRegistro> ObtenerRecientes(int limite = 50)
        {
            Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Consultar excepciones de acceso recientes");

            if (limite <= 0 || limite > 500)
            {
                throw new ArgumentOutOfRangeException(nameof(limite), "El límite debe estar entre 1 y 500.");
            }

            return _repositorio.ObtenerRecientes(limite);
        }
    }
}
