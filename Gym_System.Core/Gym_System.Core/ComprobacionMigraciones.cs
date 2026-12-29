using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Linq;
using System.Text;

namespace Gym_System.Core
{
    public enum EstadoMigracion
    {
        Aplicada,

        /// <summary>Lo que instala no existe en la base.</summary>
        Falta,

        /// <summary>Lo que instala existe, pero la cuenta SQL de la aplicación no puede usarlo.</summary>
        SinAcceso,

        /// <summary>Está aplicada, pero una de sus protecciones se quitó o se deshabilitó. Volver a aplicarla la repone.</summary>
        Incompleta,

        /// <summary>No hay forma de saberlo con los permisos de la aplicación. No se avisa.</summary>
        NoComprobable
    }

    /// <summary>Resultado de comparar la base con las migraciones que necesita esta versión de la aplicación.</summary>
    public sealed class ResultadoMigraciones
    {
        private readonly List<KeyValuePair<ComprobacionMigraciones.Migracion, EstadoMigracion>> _estados;

        internal ResultadoMigraciones(IEnumerable<KeyValuePair<ComprobacionMigraciones.Migracion, EstadoMigracion>> estados, bool requiereReparacion)
        {
            _estados = estados.ToList();
            RequiereReparacion = requiereReparacion;
        }

        /// <summary>
        /// Falta un procedimiento que las migraciones, con la 008 ya aplicada, no pueden reponer por sí solas (#108): antes hay que
        /// ejecutar scripts/Reparar-ProcedimientosSesion.sql, que puede bastar.
        /// </summary>
        public bool RequiereReparacion { get; }

        /// <summary>Números («011») de las migraciones que faltan, en orden.</summary>
        public IList<string> Faltan { get { return Numeros(EstadoMigracion.Falta); } }

        /// <summary>Números de las migraciones cuyos objetos existen sin permiso para la aplicación.</summary>
        public IList<string> SinAcceso { get { return Numeros(EstadoMigracion.SinAcceso); } }

        /// <summary>Números de las migraciones aplicadas a las que les falta una protección.</summary>
        public IList<string> Incompletas { get { return Numeros(EstadoMigracion.Incompleta); } }

        internal IList<string> NoComprobables { get { return Numeros(EstadoMigracion.NoComprobable); } }

        public bool HayAviso { get { return Faltan.Count + SinAcceso.Count + Incompletas.Count > 0; } }

        public string Titulo
        {
            get
            {
                if (Faltan.Count == 1) return "A la base de datos le falta la migración " + Faltan[0] + ".";
                if (Faltan.Count > 1) return "A la base de datos le faltan " + Faltan.Count + " migraciones: " + string.Join(", ", Faltan) + ".";
                if (Incompletas.Count > 0) return "En la base de datos está incompleta la migración " + string.Join(", ", Incompletas) + ".";
                return SinAcceso.Count > 0 ? "La aplicación no tiene permiso para usar una parte de la base de datos." : string.Empty;
            }
        }

        /// <summary>Una línea por migración con lo que deja de funcionar, y a quién avisar.</summary>
        public string Detalle
        {
            get
            {
                if (!HayAviso) return string.Empty;

                StringBuilder texto = new StringBuilder();
                foreach (KeyValuePair<ComprobacionMigraciones.Migracion, EstadoMigracion> par in _estados)
                {
                    if (par.Value == EstadoMigracion.Falta)
                    {
                        texto.Append("• ").Append(par.Key.Numero).Append(" · ").AppendLine(par.Key.Consecuencia);
                    }
                    else if (par.Value == EstadoMigracion.SinAcceso)
                    {
                        texto.Append("• ").Append(par.Key.Numero).Append(" (sin permiso) · ").AppendLine(par.Key.Consecuencia);
                    }
                    else if (par.Value == EstadoMigracion.Incompleta)
                    {
                        texto.Append("• ").Append(par.Key.Numero).Append(" (incompleta) · ").AppendLine(par.Key.ConsecuenciaIncompleta);
                    }
                }

                texto.Append("Lo demás sigue funcionando. Avisa al responsable del sistema: ").Append(Solucion);
                return texto.ToString();
            }
        }

        /// <summary>
        /// Siempre desde la primera afectada hasta la última del catálogo, no solo hasta la última que falta: en una base incompleta,
        /// la 006 instala procedimientos que la 008 y la 010 sustituyen después. Esta comprobación mira que existan, no su versión:
        /// a la mitad del proceso podría no quedar nada que avisar, y por eso se dice qué hacer si se interrumpe.
        /// </summary>
        public string Solucion
        {
            get
            {
                if (!HayAviso) return string.Empty;
                string primera = Faltan.Concat(SinAcceso).Concat(Incompletas).OrderBy(n => n, StringComparer.Ordinal).First();
                string ultima = _estados[_estados.Count - 1].Key.Numero;
                return "debe respaldar la base" +
                    (RequiereReparacion ? " y ejecutar scripts/Reparar-ProcedimientosSesion.sql. Si con eso el aviso desaparece y el script no pide más, ha terminado; si el script mostró AVISO, debe parar y consultar a soporte; en otro caso, debe aplicar " : " y aplicar ") +
                    (primera == ultima ? "la migración " + ultima : "en orden, sin detenerse, las migraciones " + primera + " a " + ultima) +
                    " (carpeta database/migrations; pasos en docs/TROUBLESHOOTING.md, 1.4)" +
                    (SinAcceso.Count > 0 ? " y después scripts/Configure-SqlLeastPrivilege.sql, que devuelve los permisos" : string.Empty) +
                    ". Si se interrumpe, debe repetir desde la " + primera + " aunque este aviso ya no aparezca.";
            }
        }

        private IList<string> Numeros(EstadoMigracion estado)
        {
            return _estados.Where(p => p.Value == estado).Select(p => p.Key.Numero).ToList();
        }
    }

    /// <summary>
    /// Comprueba, solo leyendo metadatos, si la base tiene las migraciones que necesita la aplicación (#92).
    /// <para>
    /// Reconoce cada migración por los objetos que crea, con el mismo criterio que el diagnóstico de
    /// scripts/GymPackage.Common.psm1. Con rl_GymAppRuntime, OBJECT_ID devuelve NULL tanto si el objeto no existe como si la
    /// cuenta no tiene permiso sobre él; por eso lo que no se ve se confirma aparte (<see cref="Sondear"/>) antes de darlo por ausente.
    /// </para>
    /// <para>Al añadir una migración, añádela también a <see cref="Catalogo"/>: scripts/test-migraciones.ps1 falla si no está.</para>
    /// </summary>
    public sealed class ComprobacionMigraciones
    {
        private const int TimeoutSegundos = 10;

        internal enum TipoMarca { Tabla, Procedimiento, Columna, Parametro, Indice, Restriccion, Trigger }

        internal sealed class Marca
        {
            public TipoMarca Tipo;
            public string Objeto;
            public string Elemento;

            /// <summary>La aplicación no usa el objeto directamente: que exista sin permiso es lo correcto.</summary>
            public bool BastaConQueExista;

            /// <summary>
            /// Protección que actúa sola (un trigger, una restricción): debe existir, estar habilitada y, si es una restricción, validada contra todas las filas. Si no, la migración se
            /// aplicó pero está <see cref="EstadoMigracion.Incompleta"/>.
            /// </summary>
            public bool EsProteccion;

            public bool EsProcedimiento { get { return Tipo == TipoMarca.Procedimiento || Tipo == TipoMarca.Parametro; } }
        }

        internal sealed class Migracion
        {
            public Migracion(string archivo, string consecuencia, params Marca[] marcas)
            {
                Archivo = archivo;
                Consecuencia = consecuencia;
                Marcas = marcas;
            }

            public string Archivo { get; }
            public string Consecuencia { get; }

            /// <summary>Lo que ocurre si existe todo salvo una protección activa.</summary>
            public string ConsecuenciaIncompleta { get; set; }
            public Marca[] Marcas { get; }
            public string Numero { get { return Archivo.Substring(0, 3); } }
        }

        internal static readonly Migracion[] Catalogo =
        {
            new Migracion("001_retiro_planes.sql",
                "Membresías: no se pueden consultar, retirar ni cobrar los planes.",
                Columna("Membresias", "activa")),
            // El rol de la aplicación tiene prohibido leer Operadores: basta con que exista.
            new Migracion("002_operadores_auditoria.sql",
                "Operadores: no se puede iniciar sesión ni queda registro de quién hizo cada operación.",
                new Marca { Tipo = TipoMarca.Tabla, Objeto = "Operadores", BastaConQueExista = true }, Tabla("AuditoriaOperaciones")),
            new Migracion("003_cobro_idempotente.sql",
                "Cobros: no se pueden cobrar membresías.",
                Columna("Pagos", "ReferenciaOperacion")),
            new Migracion("004_asistencia.sql",
                "Acceso: no se pueden registrar las entradas de los socios.",
                Tabla("Asistencias"), Procedimiento("usp_Asistencia_RegistrarContingencia")),
            new Migracion("005_comprobantes.sql",
                "Comprobantes: no se pueden cobrar membresías con comprobante ni anular cobros pendientes.",
                Columna("Pagos", "MedioPago"), Columna("Pagos", "FolioComprobante"), Tabla("ReferenciasCobroAnuladas")),
            new Migracion("006_asistencia_endurecida.sql",
                "Sesiones: no funciona el inicio de sesión o la administración de usuarios.",
                // Todos los que llama Operadores_conexion: el inicio de sesión empieza por HayRegistrados, no por Abrir.
                Procedimiento("usp_Operador_HayRegistrados"), Procedimiento("usp_Operador_ObtenerParametrosClave"),
                Procedimiento("usp_SesionOperador_Abrir"), Procedimiento("usp_SesionOperador_Renovar"),
                Procedimiento("usp_SesionOperador_Cerrar"), Procedimiento("usp_SesionOperador_CerrarPorHash"),
                Procedimiento("usp_Operador_ObtenerPorId"), Procedimiento("usp_Operador_CambiarClavePropia"),
                Procedimiento("usp_Operador_Listar"), Procedimiento("usp_Operador_Crear"),
                Procedimiento("usp_Operador_ActualizarPerfil"), Procedimiento("usp_Operador_RestablecerClave"),
                Tabla("ConfiguracionGimnasio"), Columna("Pagos", "AplicaVigencia")),
            new Migracion("007_anulacion_titularidad.sql",
                "Cobros: no se pueden cobrar membresías ni anular cobros pendientes.",
                Tabla("ReferenciasCobroEmitidas")),
            new Migracion("008_sesiones_autorizacion_transaccional.sql",
                "Sesiones: no se pueden guardar cobros, visitas, entradas ni huellas.",
                Procedimiento("usp_SesionOperador_VerificarVigente"), Procedimiento("usp_SesionOperador_ConsultarVigencia"),
                Procedimiento("usp_Pago_ObtenerNombreOperador"),
                // Interno: lo llaman otros procedimientos y el rol de la aplicación tiene prohibido ejecutarlo.
                new Marca { Tipo = TipoMarca.Procedimiento, Objeto = "usp_SesionOperador_ValidarEnTransaccion", BastaConQueExista = true }),
            new Migracion("009_auditoria_rechazo_huella.sql",
                "Acceso: todo funciona, pero rechazar una entrada por huella puede tardar más.",
                new Marca { Tipo = TipoMarca.Indice, Objeto = "AuditoriaOperaciones", Elemento = "IX_AuditoriaOperaciones_RechazoHuella" }),
            new Migracion("010_referencias_cobro_con_sesion.sql",
                "Cobros: no se pueden cobrar membresías ni anular cobros pendientes.",
                Parametro("usp_ReferenciaCobro_Emitir", "@TokenSesion"), Parametro("usp_ReferenciaCobro_Anular", "@TokenSesion")),
            new Migracion("011_version_huellas.sql",
                "Huellas: no se pueden registrar ni reemplazar huellas.",
                Tabla("VersionHuellas"),
                new Marca { Tipo = TipoMarca.Trigger, Objeto = "Miembros", Elemento = "TR_Miembros_VersionHuellas", EsProteccion = true })
            {
                ConsecuenciaIncompleta = "Huellas: otros puestos pueden seguir aceptando una huella retirada o reemplazada."
            },
            new Migracion("012_importes_no_negativos.sql",
                "Importes: todo funciona, pero la base no rechaza un importe negativo guardado por error.",
                Restriccion("Membresias", "CK_Membresias_Precio_NoNegativo"), Restriccion("Pagos", "CK_Pagos_Monto_NoNegativo"),
                Restriccion("Pagos", "CK_Pagos_PrecioPlanHistorico_NoNegativo"), Restriccion("Visitas", "CK_Visitas_Precio_NoNegativo")),
            new Migracion("013_configuracion_limpieza.sql",
                "Configuración: no se puede cambiar el plazo de limpieza ni borrar socios vencidos; Inicio y Pagos pueden ir más lentos.",
                Procedimiento("usp_Configuracion_FijarMesesLimpieza"), Procedimiento("usp_Limpieza_Respaldar")),
            new Migracion("014_periodos_por_pago.sql",
                "Cobros: solo se puede cobrar un periodo por pago; con 2, 3 o 6 el cobro se rechaza.",
                Columna("Pagos", "Periodos"),
                new Marca { Tipo = TipoMarca.Restriccion, Objeto = "Pagos", Elemento = "CK_Pagos_Periodos_Rango", EsProteccion = true },
                new Marca { Tipo = TipoMarca.Restriccion, Objeto = "Pagos", Elemento = "CK_Pagos_Periodos_Coherente", EsProteccion = true })
            {
                ConsecuenciaIncompleta = "Cobros: todo funciona, pero la base no garantiza que cuadren los periodos y el importe de los pagos."
            },
            // El rol de la aplicación no ve los índices de esta tabla: con él no se avisa. Solo se detecta con una cuenta administradora.
            new Migracion("015_indice_sesiones_operador.sql",
                "Operadores: todo funciona, pero dos cambios de contraseña o bajas de cuenta a la vez pueden fallar y hay que repetir uno.",
                new Marca { Tipo = TipoMarca.Indice, Objeto = "SesionesOperador", Elemento = "IX_SesionesOperador_OperadorId" }),
            new Migracion("016_ventas_productos.sql",
                "Ventas: no se pueden vender productos ni administrar su catálogo.",
                Tabla("Ventas"), Tabla("VentasDetalle"), Tabla("VentasCanceladas"), Tabla("VentasReferenciasAnuladas"), Tabla("Productos"), Tabla("CategoriasProducto"),
                Procedimiento("usp_Venta_Registrar"), Procedimiento("usp_Venta_Cancelar"), Procedimiento("usp_Venta_AnularReferencia"),
                Procedimiento("usp_Producto_Guardar"), Procedimiento("usp_Producto_CambiarEstado"),
                Procedimiento("usp_CategoriaProducto_Guardar"), Procedimiento("usp_CategoriaProducto_CambiarEstado")),
            new Migracion("017_ventas_referencias_emitidas.sql",
                "Ventas: no se pueden cobrar productos o falta parte de la protección contra cobros dobles; el historial y el catálogo siguen disponibles.",
                // Volver a ejecutar la 016 sin la 017 después devuelve la versión anterior de la anulación, sin @PuestoId, y la del registro.
                Tabla("VentasReferenciasEmitidas"), Parametro("usp_Venta_EmitirReferencia", "@PuestoId"), Parametro("usp_Venta_AnularReferencia", "@PuestoId")),
            new Migracion("018_datos_cobro_caja.sql",
                "Visitas y cobros: se cobra igual, pero las visitas sin medio de pago, operador ni protección contra cobros dobles, y las membresías sin lo necesario para deshacer un cobro.",
                Columna("Pagos", "VigenciaPreviaGuardada"), Columna("Miembros", "VigenciaPagoId"), Columna("Visitas", "MedioPago"), Tabla("VisitasReferencias"),
                Procedimiento("usp_Visita_EmitirReferencia"), Procedimiento("usp_Visita_Registrar"), Procedimiento("usp_Visita_AnularReferencia"),
                new Marca { Tipo = TipoMarca.Trigger, Objeto = "Miembros", Elemento = "TR_Miembros_VigenciaPago", EsProteccion = true })
            {
                ConsecuenciaIncompleta = "Cobros: todo funciona, pero la base no garantiza qué pago dio la vigencia de cada socio."
            },
            new Migracion("019_hora_cobro.sql",
                "Visitas: se cobran igual, pero los pases de día de hoy se guardan sin hora (00:00).",
                // Volver a ejecutar la 018 sin la 019 después devuelve la versión anterior de usp_Visita_Registrar, sin @FechaGuardada.
                Parametro("usp_Visita_Registrar", "@FechaGuardada")),
            new Migracion("020_devoluciones_membresias_ventas.sql",
                "Devoluciones: no se pueden devolver cobros de membresía desde Configuración ni aplicar el plazo de 7 días y reintento idempotente a las devoluciones de ventas.",
                Tabla("PagosDevoluciones"), Procedimiento("usp_Pago_Devolver"),
                Columna("VentasCanceladas", "ReferenciaOperacion"), Parametro("usp_Venta_Cancelar", "@ReferenciaOperacion"))
        };

        /// <summary>
        /// Las migraciones deducen de ellos la versión instalada: si falta uno con la 008 aplicada, fallan sin reponerlo (#108).
        /// Son los que repone scripts/Reparar-ProcedimientosSesion.sql.
        /// </summary>
        private static readonly string[] ProcedimientosReparables =
        {
            "usp_SesionOperador_ValidarEnTransaccion", "usp_SesionOperador_Abrir", "usp_Asistencia_RegistrarContingencia"
        };

        private enum Existencia { Accesible, SinPermiso, NoExiste, Desconocida }

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        public ComprobacionMigraciones()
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
        internal ComprobacionMigraciones(string customConnectionString, Action<SqlConnection> alAbrir = null)
        {
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        /// <summary>
        /// Hace la comprobación. Lanza la excepción de SQL si no puede completarla: quien llama decide, y nunca debe impedir
        /// por ello el inicio de sesión. Consulta el servidor: no llamar desde el hilo de la interfaz.
        /// </summary>
        public ResultadoMigraciones Comprobar()
        {
            Marca[] marcas = Catalogo.SelectMany(m => m.Marcas).ToArray();
            Dictionary<Marca, EstadoMigracion> estados = new Dictionary<Marca, EstadoMigracion>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);

                List<Marca> noVisibles = new List<Marca>();
                using (SqlCommand cmd = new SqlCommand(CrearConsulta(marcas), conn) { CommandTimeout = TimeoutSegundos })
                using (SqlDataReader lector = cmd.ExecuteReader())
                {
                    while (lector.Read())
                    {
                        Marca marca = marcas[lector.GetInt32(0)];
                        if (lector.GetInt32(1) == 0) noVisibles.Add(marca);
                        else estados[marca] = lector.GetInt32(2) == 1 ? EstadoMigracion.Aplicada
                            : marca.EsProteccion ? EstadoMigracion.Incompleta : EstadoMigracion.Falta;
                    }
                }

                // Con todo aplicado no queda casi nada por confirmar: el caso normal son dos o tres consultas cortas.
                foreach (IGrouping<string, Marca> grupo in noVisibles.GroupBy(m => m.Objeto))
                {
                    Existencia existencia = Sondear(conn, grupo.First());
                    foreach (Marca marca in grupo) estados[marca] = Interpretar(marca, existencia);
                }
            }

            // La 008 y la 010, que la exige, son atómicas: si existe algo de lo que instalan, la 008 se aplicó.
            bool aplicada008 = Catalogo.Where(m => m.Numero == "008" || m.Numero == "010").SelectMany(m => m.Marcas).Any(x => estados[x] != EstadoMigracion.Falta);
            return new ResultadoMigraciones(Catalogo.Select(m =>
                new KeyValuePair<Migracion, EstadoMigracion>(m, Resumir(m.Marcas.Select(x => estados[x]).ToList()))),
                aplicada008 && marcas.Any(x => ProcedimientosReparables.Contains(x.Objeto) && estados[x] == EstadoMigracion.Falta));
        }

        private static EstadoMigracion Resumir(ICollection<EstadoMigracion> marcas)
        {
            if (marcas.Contains(EstadoMigracion.Falta)) return EstadoMigracion.Falta;
            if (marcas.Contains(EstadoMigracion.SinAcceso)) return EstadoMigracion.SinAcceso;
            if (marcas.Contains(EstadoMigracion.Incompleta)) return EstadoMigracion.Incompleta;
            return marcas.Contains(EstadoMigracion.NoComprobable) ? EstadoMigracion.NoComprobable : EstadoMigracion.Aplicada;
        }

        private static EstadoMigracion Interpretar(Marca marca, Existencia existencia)
        {
            bool esElObjeto = marca.Elemento == null;
            switch (existencia)
            {
                case Existencia.NoExiste:
                    return EstadoMigracion.Falta;
                case Existencia.Accesible:
                    return esElObjeto ? EstadoMigracion.Aplicada : EstadoMigracion.NoComprobable;
                case Existencia.SinPermiso:
                    if (marca.BastaConQueExista) return EstadoMigracion.Aplicada;
                    // Un índice, una restricción o un trigger actúan sin permiso de nadie: no poder verlos no impide nada.
                    return marca.Tipo == TipoMarca.Indice || marca.Tipo == TipoMarca.Restriccion || marca.Tipo == TipoMarca.Trigger
                        ? EstadoMigracion.NoComprobable
                        : EstadoMigracion.SinAcceso;
                default:
                    return EstadoMigracion.NoComprobable;
            }
        }

        /// <summary>
        /// Distingue «no existe» de «sin permiso», que los metadatos no separan. sp_describe_first_result_set solo analiza la
        /// instrucción, sin ejecutarla, y devuelve el error que daría: 208/2812 si no existe y 229 si falta el permiso.
        /// </summary>
        private static Existencia Sondear(SqlConnection conn, Marca marca)
        {
            string instruccion = marca.EsProcedimiento ? "EXEC dbo." + marca.Objeto + ";" : "SELECT 1 AS x FROM dbo." + marca.Objeto + ";";
            using (SqlCommand cmd = new SqlCommand("sys.sp_describe_first_result_set", conn) { CommandTimeout = TimeoutSegundos })
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.Add("@tsql", SqlDbType.NVarChar, -1).Value = instruccion;
                try
                {
                    cmd.ExecuteNonQuery();
                    return Existencia.Accesible;
                }
                catch (SqlException ex)
                {
                    int[] numeros = ex.Errors.Cast<SqlError>().Select(e => e.Number).ToArray();
                    if (numeros.Contains(229)) return Existencia.SinPermiso;
                    if (numeros.Contains(208) || numeros.Contains(2812)) return Existencia.NoExiste;
                    if (conn.State != ConnectionState.Open) throw;
                    return Existencia.Desconocida;
                }
            }
        }

        // Los nombres salen del catálogo de arriba, nunca de datos de entrada.
        private static string CrearConsulta(Marca[] marcas)
        {
            StringBuilder sql = new StringBuilder();
            for (int i = 0; i < marcas.Length; i++)
            {
                Marca m = marcas[i];
                string id = "OBJECT_ID(N'dbo." + m.Objeto + "', N'" + (m.EsProcedimiento ? "P" : "U") + "')";
                string presente;
                switch (m.Tipo)
                {
                    case TipoMarca.Columna:
                        presente = "COL_LENGTH(N'dbo." + m.Objeto + "', N'" + m.Elemento + "') IS NOT NULL";
                        break;
                    case TipoMarca.Parametro:
                        presente = "EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = " + id + " AND name = N'" + m.Elemento + "')";
                        break;
                    case TipoMarca.Indice:
                        presente = "EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = " + id + " AND name = N'" + m.Elemento + "')";
                        break;
                    case TipoMarca.Restriccion:
                        presente = "EXISTS (SELECT 1 FROM sys.check_constraints WHERE parent_object_id = " + id + " AND name = N'" + m.Elemento + "'" +
                            (m.EsProteccion ? " AND is_disabled = 0 AND is_not_trusted = 0" : string.Empty) + ")";
                        break;
                    case TipoMarca.Trigger:
                        // Se ve siempre que se ve su tabla; si la tabla no se ve, no se afirma nada.
                        presente = "EXISTS (SELECT 1 FROM sys.triggers WHERE parent_id = " + id + " AND name = N'" + m.Elemento + "' AND is_disabled = 0)";
                        break;
                    default:
                        presente = id + " IS NOT NULL";
                        break;
                }

                if (i > 0) sql.AppendLine(" UNION ALL");
                sql.Append("SELECT ").Append(i)
                    .Append(", CASE WHEN ").Append(id).Append(" IS NOT NULL THEN 1 ELSE 0 END")
                    .Append(", CASE WHEN ").Append(presente).Append(" THEN 1 ELSE 0 END");
            }

            return sql.Append(";").ToString();
        }

        private static Marca Tabla(string tabla) { return new Marca { Tipo = TipoMarca.Tabla, Objeto = tabla }; }

        private static Marca Procedimiento(string nombre) { return new Marca { Tipo = TipoMarca.Procedimiento, Objeto = nombre }; }

        private static Marca Columna(string tabla, string columna) { return new Marca { Tipo = TipoMarca.Columna, Objeto = tabla, Elemento = columna }; }

        private static Marca Parametro(string procedimiento, string parametro) { return new Marca { Tipo = TipoMarca.Parametro, Objeto = procedimiento, Elemento = parametro }; }

        private static Marca Restriccion(string tabla, string restriccion) { return new Marca { Tipo = TipoMarca.Restriccion, Objeto = tabla, Elemento = restriccion }; }
    }
}
