using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;

namespace Gym_System.Core
{
    public sealed class CategoriaProducto
    {
        public long Id { get; set; }
        public string Nombre { get; set; }
        public bool Activa { get; set; }
        public int ProductosActivos { get; set; }

        public string EstadoTexto { get { return Activa ? "Activa" : "Retirada"; } }
    }

    public sealed class Producto
    {
        public long Id { get; set; }
        public long CategoriaId { get; set; }
        public string Categoria { get; set; }
        public bool CategoriaActiva { get; set; }
        public string Nombre { get; set; }
        public decimal Precio { get; set; }
        public bool Activo { get; set; }

        /// <summary>Se puede vender: el producto y su categoría están activos.</summary>
        public bool Disponible { get { return Activo && CategoriaActiva; } }

        public string EstadoTexto { get { return Activo ? (CategoriaActiva ? "Activo" : "Categoría retirada") : "Retirado"; } }
    }

    /// <summary>Un producto de la venta en curso, con el precio que el operador está viendo.</summary>
    public sealed class RenglonSolicitud
    {
        public long ProductoId { get; set; }
        public int Cantidad { get; set; }
        public decimal PrecioVisto { get; set; }
    }

    public sealed class SolicitudVenta
    {
        /// <summary>
        /// Identifica el intento de venta. Reintentar con la misma referencia (p. ej. tras un corte de red) devuelve la venta ya
        /// registrada en vez de cobrar otra vez. Se genera con <see cref="CobroReferencia.GenerarNueva"/> al empezar la venta y se
        /// anuncia al servidor con <see cref="Ventas_conexion.EmitirReferencia"/> antes de cobrarla.
        /// </summary>
        public string ReferenciaOperacion { get; set; }
        public string MedioPago { get; set; }
        public List<RenglonSolicitud> Renglones { get; set; } = new List<RenglonSolicitud>();

        public decimal TotalEsperado { get { return Renglones.Sum(r => r.PrecioVisto * r.Cantidad); } }

        internal bool MismosProductos(ICollection<RenglonVenta> otros)
        {
            return otros.Count == Renglones.Count && Renglones.All(r => otros.Any(o => o.ProductoId == r.ProductoId && o.Cantidad == r.Cantidad));
        }
    }

    public sealed class RenglonVenta
    {
        public int Renglon { get; set; }
        public long ProductoId { get; set; }
        public string Nombre { get; set; }
        public string Categoria { get; set; }
        public decimal PrecioUnitario { get; set; }
        public int Cantidad { get; set; }
        public decimal Importe { get; set; }
    }

    /// <summary>Venta registrada: comprobante interno (no fiscal) y fila del historial.</summary>
    public sealed class Venta
    {
        public const string LeyendaNoFiscal = "Comprobante interno sin validez fiscal.";

        public long Id { get; set; }
        public string Folio { get; set; }
        public DateTime FechaHora { get; set; }
        public decimal Total { get; set; }
        public string MedioPago { get; set; }
        public string OperadorUsuario { get; set; }
        public string OperadorNombre { get; set; }
        public string ReferenciaOperacion { get; set; }
        public List<RenglonVenta> Renglones { get; set; } = new List<RenglonVenta>();

        public bool Cancelada { get; set; }
        public DateTime? CanceladaEl { get; set; }
        public string MotivoCancelacion { get; set; }
        public string CanceladaPor { get; set; }

        /// <summary>En <see cref="Ventas_conexion.RegistrarVenta"/>: la referencia ya tenía esta venta (reintento), no se cobró otra vez.</summary>
        public bool EraExistente { get; set; }

        public int Piezas { get { return Renglones.Sum(r => r.Cantidad); } }

        public string ProductosTexto
        {
            get
            {
                if (Renglones.Count == 0) return string.Empty;
                string primero = Renglones[0].Cantidad > 1
                    ? Renglones[0].Nombre + " ×" + Renglones[0].Cantidad.ToString(CultureInfo.InvariantCulture)
                    : Renglones[0].Nombre;
                return Renglones.Count == 1 ? primero : primero + " y " + (Renglones.Count - 1).ToString(CultureInfo.InvariantCulture) + " más";
            }
        }

        public string EstadoTexto { get { return Cancelada ? "Cancelada" : "Pagada"; } }

        public string OperadorVisible
        {
            get
            {
                if (!string.IsNullOrWhiteSpace(OperadorNombre) && !string.Equals(OperadorNombre, OperadorUsuario, StringComparison.Ordinal))
                    return OperadorNombre + " (" + OperadorUsuario + ")";
                return OperadorUsuario ?? string.Empty;
            }
        }
    }

    /// <summary>
    /// Venta anunciada en el servidor que no consta como registrada ni anulada: el intento puede seguir en curso, o la aplicación se cerró
    /// sin saber su resultado (#129).
    /// </summary>
    public sealed class IntentoVenta
    {
        public string ReferenciaOperacion { get; set; }
        public string OperadorUsuario { get; set; }
        public string Puesto { get; set; }
        public string MedioPago { get; set; }

        /// <summary>Hora de este equipo.</summary>
        public DateTime EmitidoEl { get; set; }

        public bool EsDeEstePuesto { get; set; }

        /// <summary>Se anunció hace menos de <see cref="AvisoCobroPrevio.MinutosEsperaReferencia"/> minutos, según el servidor.</summary>
        public bool EsReciente { get; set; }

        public List<RenglonVenta> Renglones { get; } = new List<RenglonVenta>();

        /// <summary>
        /// Hay que verificarlo o anularlo antes de cobrar <paramref name="solicitud"/>. Uno de este puesto, siempre: aquí no hay otra venta en
        /// marcha. Uno de otro puesto, solo si es la misma venta y ya pasó el margen: antes puede estar cobrándola ahora mismo.
        /// </summary>
        public bool ImpideCobrar(SolicitudVenta solicitud)
        {
            return EsDeEstePuesto || (!EsReciente && EsLaMismaVenta(solicitud));
        }

        /// <summary>Mismos productos y cantidades. El medio de pago y el precio pueden ser otros al repetirla.</summary>
        public bool EsLaMismaVenta(SolicitudVenta solicitud)
        {
            return solicitud.MismosProductos(Renglones);
        }

        /// <summary>El mismo intento, para reintentarlo con su referencia sin riesgo de cobrarlo dos veces.</summary>
        public SolicitudVenta CrearSolicitud()
        {
            return new SolicitudVenta
            {
                ReferenciaOperacion = ReferenciaOperacion,
                MedioPago = MedioPago,
                Renglones = Renglones.Select(r => new RenglonSolicitud { ProductoId = r.ProductoId, Cantidad = r.Cantidad, PrecioVisto = r.PrecioUnitario }).ToList()
            };
        }
    }

    /// <summary>Lo que ya consta en el servidor antes de confirmar una venta (#129).</summary>
    public sealed class RevisionVenta
    {
        /// <summary>Última venta igual anunciada al revisar: <see cref="Ventas_conexion.EmitirReferencia"/> rechaza la venta si después apareció otra igual.</summary>
        public long UltimaEmision { get; set; }

        /// <summary>Ver <see cref="Ventas_conexion.ListarIntentosSinResolver"/>.</summary>
        public List<IntentoVenta> Intentos { get; set; }

        /// <summary>Ver <see cref="Ventas_conexion.ListarVentasIgualesRecientes"/>.</summary>
        public List<Venta> Iguales { get; set; }
    }

    /// <summary>
    /// Identificador de esta instalación, guardado en la carpeta de datos local de la cuenta de Windows. El nombre del equipo no sirve: puede
    /// repetirse o cambiar. Si no se puede guardar o se pierde, los intentos anteriores pasan a ser de otro puesto: se resuelven igual, pasado
    /// el margen.
    /// </summary>
    internal static class IdentificadorPuesto
    {
        private static readonly Lazy<Guid> _actual = new Lazy<Guid>(() =>
            Obtener(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SistemaGimnasio")));

        public static Guid Actual { get { return _actual.Value; } }

        internal static Guid Obtener(string carpeta)
        {
            string ruta = Path.Combine(carpeta, "puesto.txt");
            Guid nuevo = Guid.NewGuid();
            for (int intento = 1; ; intento++)
            {
                try
                {
                    Directory.CreateDirectory(carpeta);
                    // Se lee y, si está vacío o dañado, se escribe sin soltarlo: de varias instancias que arrancan a la vez, solo escribe la
                    // primera; las demás esperan y usan el suyo.
                    using (FileStream archivo = new FileStream(ruta, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                    {
                        Guid? guardado = Leer(archivo);
                        if (guardado.HasValue) return guardado.Value;

                        byte[] contenido = Encoding.ASCII.GetBytes(nuevo.ToString("D"));
                        archivo.SetLength(0);
                        archivo.Write(contenido, 0, contenido.Length);
                    }

                    return nuevo;
                }
                catch (IOException) when (intento < 40)
                {
                    // Lo tiene otra instancia. Hasta 1 s, por si algo ajeno lo retiene.
                    Thread.Sleep(25);
                }
                catch (Exception ex) when (ex is IOException || ex is UnauthorizedAccessException)
                {
                    // Sin permiso para escribirlo (por ejemplo, de solo lectura), el que ya tiene sigue valiendo.
                    try
                    {
                        using (FileStream archivo = new FileStream(ruta, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                        {
                            return Leer(archivo) ?? nuevo;
                        }
                    }
                    catch (Exception otra) when (otra is IOException || otra is UnauthorizedAccessException)
                    {
                        return nuevo;
                    }
                }
            }
        }

        private static Guid? Leer(FileStream archivo)
        {
            byte[] contenido = new byte[64];
            int leidos = archivo.Read(contenido, 0, contenido.Length);
            Guid guardado;
            return Guid.TryParse(Encoding.ASCII.GetString(contenido, 0, leidos).Trim(), out guardado) && guardado != Guid.Empty ? guardado : (Guid?)null;
        }
    }

    /// <summary>Error de negocio de ventas o del catálogo: el mensaje es para el operador y no se guardó nada.</summary>
    public class VentasException : InvalidOperationException
    {
        /// <summary>Al anunciar la venta: apareció otra igual después de revisarla. No se anunció ni se cobró.</summary>
        public const int OtraIgual = 50159;

        public int Numero { get; }

        public VentasException(int numero, string mensaje) : base(mensaje)
        {
            Numero = numero;
        }
    }

    /// <summary>
    /// Un precio cambió o un producto se retiró desde que se mostró la venta (50152). No se cobró nada: hay que recargar el
    /// catálogo, revisar el total y volver a confirmar.
    /// </summary>
    public sealed class CatalogoCambiadoException : VentasException
    {
        public CatalogoCambiadoException(string mensaje) : base(50152, mensaje)
        {
        }
    }

    /// <summary>
    /// La venta quedó registrada (SQL confirmó el COMMIT), pero falló la lectura de su comprobante. No hay que volver a cobrarla:
    /// se consulta con <see cref="Ventas_conexion.ObtenerVenta"/>.
    /// </summary>
    public sealed class VentaSinComprobanteException : Exception
    {
        public long VentaId { get; }

        public VentaSinComprobanteException(long ventaId, Exception causa)
            : base("La venta quedó registrada, pero no se pudo leer su comprobante." + (causa != null ? " Detalle: " + causa.Message : string.Empty), causa)
        {
            VentaId = ventaId;
        }
    }

    /// <summary>
    /// Ventas de productos del gimnasio (migraciones 016 y 017): catálogo, venta, historial, comprobante y cancelación.
    /// Toda escritura pasa por un procedimiento que valida el token de la sesión; el servidor calcula el total, comprueba los
    /// precios y guarda la hora. Recepción vende y consulta; solo administración cambia el catálogo y cancela.
    /// </summary>
    public sealed class Ventas_conexion
    {
        public const string Migracion = "016_ventas_productos.sql";
        public const string MigracionReferencias = "017_ventas_referencias_emitidas.sql";
        public const int MaximoRenglones = 50;
        public const int CantidadMaxima = 999;
        public const int NombreCategoriaLongitudMaxima = 60;
        public const int NombreProductoLongitudMaxima = 100;
        public const int MotivoLongitudMaxima = 250;
        public const decimal PrecioMaximo = 999999.99m;

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;
        private readonly Guid puestoId;

        public Ventas_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
            puestoId = IdentificadorPuesto.Actual;
        }

        /// <summary>Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir la conexión (p. ej. EXECUTE AS LOGIN).</summary>
        internal Ventas_conexion(string customConnectionString, Action<SqlConnection> alAbrir = null, Guid? puesto = null)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
            puestoId = puesto ?? IdentificadorPuesto.Actual;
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

        // ---------- Catálogo ----------

        /// <param name="incluirRetiradas">Con true (solo administración) también las retiradas.</param>
        public List<CategoriaProducto> ListarCategorias(bool incluirRetiradas = false)
        {
            Autorizacion.Exigir(incluirRetiradas ? PermisoOperacion.GestionarProductos : PermisoOperacion.VenderProductos, "Consultar categorías de productos");

            List<CategoriaProducto> lista = new List<CategoriaProducto>();
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(@"
                SELECT c.id, c.Nombre, c.Activa,
                       (SELECT COUNT(*) FROM dbo.Productos p WHERE p.CategoriaId = c.id AND p.Activo = 1) AS ProductosActivos
                FROM dbo.CategoriasProducto c
                WHERE @Todas = 1 OR c.Activa = 1
                ORDER BY c.Activa DESC, c.Nombre, c.id;", conn))
            {
                cmd.Parameters.Add("@Todas", SqlDbType.Bit).Value = incluirRetiradas;
                using (SqlDataReader r = Ejecutar(cmd))
                {
                    while (r.Read())
                    {
                        lista.Add(new CategoriaProducto
                        {
                            Id = r.GetInt64(0),
                            Nombre = r.GetString(1),
                            Activa = r.GetBoolean(2),
                            ProductosActivos = r.GetInt32(3)
                        });
                    }
                }
            }

            return lista;
        }

        /// <param name="incluirRetirados">Con false, solo lo que se puede vender; con true (solo administración), todo el catálogo.</param>
        public List<Producto> ListarProductos(bool incluirRetirados = false)
        {
            Autorizacion.Exigir(incluirRetirados ? PermisoOperacion.GestionarProductos : PermisoOperacion.VenderProductos, "Consultar productos");

            List<Producto> lista = new List<Producto>();
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(@"
                SELECT p.id, p.CategoriaId, c.Nombre, c.Activa, p.Nombre, p.Precio, p.Activo
                FROM dbo.Productos p
                INNER JOIN dbo.CategoriasProducto c ON c.id = p.CategoriaId
                WHERE @Todos = 1 OR (p.Activo = 1 AND c.Activa = 1)
                ORDER BY c.Nombre, p.Nombre, p.id;", conn))
            {
                cmd.Parameters.Add("@Todos", SqlDbType.Bit).Value = incluirRetirados;
                using (SqlDataReader r = Ejecutar(cmd))
                {
                    while (r.Read())
                    {
                        lista.Add(new Producto
                        {
                            Id = r.GetInt64(0),
                            CategoriaId = r.GetInt64(1),
                            Categoria = r.GetString(2),
                            CategoriaActiva = r.GetBoolean(3),
                            Nombre = r.GetString(4),
                            Precio = r.GetDecimal(5),
                            Activo = r.GetBoolean(6)
                        });
                    }
                }
            }

            return lista;
        }

        /// <summary>Alta (<paramref name="id"/> null) o cambio de nombre de una categoría. Devuelve su id.</summary>
        public long GuardarCategoria(long? id, string nombre, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.GestionarProductos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, id.HasValue ? "Editar categoría de productos" : "Crear categoría de productos", sesionEsperada);
            string limpio = LimpiarNombre(nombre, NombreCategoriaLongitudMaxima, "de la categoría");

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_CategoriaProducto_Guardar", conn))
            {
                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id.HasValue ? (object)id.Value : DBNull.Value;
                cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, NombreCategoriaLongitudMaxima).Value = limpio;
                SqlParameter resultado = cmd.Parameters.Add("@IdResultado", SqlDbType.BigInt);
                resultado.Direction = ParameterDirection.Output;
                EjecutarProcedimiento(cmd, operador, permiso);
                return Convert.ToInt64(resultado.Value, CultureInfo.InvariantCulture);
            }
        }

        /// <summary>Retira o reactiva una categoría. No se puede retirar mientras tenga productos activos.</summary>
        public void CambiarEstadoCategoria(long id, bool activa, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.GestionarProductos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, activa ? "Reactivar categoría de productos" : "Retirar categoría de productos", sesionEsperada);

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_CategoriaProducto_CambiarEstado", conn))
            {
                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                cmd.Parameters.Add("@Activa", SqlDbType.Bit).Value = activa;
                EjecutarProcedimiento(cmd, operador, permiso);
            }
        }

        /// <summary>Alta (<paramref name="id"/> null) o edición de un producto. Las ventas anteriores no cambian. Devuelve su id.</summary>
        public long GuardarProducto(long? id, long categoriaId, string nombre, decimal precio, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.GestionarProductos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, id.HasValue ? "Editar producto" : "Crear producto", sesionEsperada);
            string limpio = LimpiarNombre(nombre, NombreProductoLongitudMaxima, "del producto");
            ValidarPrecio(precio);

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_Producto_Guardar", conn))
            {
                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id.HasValue ? (object)id.Value : DBNull.Value;
                cmd.Parameters.Add("@CategoriaId", SqlDbType.BigInt).Value = categoriaId;
                cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, NombreProductoLongitudMaxima).Value = limpio;
                AgregarImporte(cmd, "@Precio", precio);
                SqlParameter resultado = cmd.Parameters.Add("@IdResultado", SqlDbType.BigInt);
                resultado.Direction = ParameterDirection.Output;
                EjecutarProcedimiento(cmd, operador, permiso);
                return Convert.ToInt64(resultado.Value, CultureInfo.InvariantCulture);
            }
        }

        /// <summary>Retira o reactiva un producto. Retirado no se puede vender, pero sigue en las ventas anteriores.</summary>
        public void CambiarEstadoProducto(long id, bool activo, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.GestionarProductos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, activo ? "Reactivar producto" : "Retirar producto", sesionEsperada);

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_Producto_CambiarEstado", conn))
            {
                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                cmd.Parameters.Add("@Activo", SqlDbType.Bit).Value = activo;
                EjecutarProcedimiento(cmd, operador, permiso);
            }
        }

        // ---------- Venta ----------

        /// <summary>
        /// Todo lo que hay que mostrar al operador antes de confirmar la venta. En este orden: lo que aparezca entre dos consultas se ve en la
        /// siguiente o hace que <see cref="EmitirReferencia"/> la rechace.
        /// </summary>
        public RevisionVenta RevisarVenta(SolicitudVenta solicitud, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.VenderProductos, "Revisar venta", sesionEsperada);
            if (solicitud == null) throw new ArgumentNullException(nameof(solicitud));

            RevisionVenta revision = new RevisionVenta();
            using (SqlConnection conn = Abrir())
            // Solo entre las iguales, que se confirman en orden: una sin confirmar tiene un id mayor. Mismo texto que ContenidoHash en
            // usp_Venta_EmitirReferencia; si no coincidiera, se rechazaría de más, nunca de menos.
            using (SqlCommand cmd = new SqlCommand("SELECT ISNULL(MAX(id), 0) FROM dbo.VentasReferenciasEmitidas WITH (READPAST) WHERE ContenidoHash = HASHBYTES('SHA2_256', @Contenido);", conn))
            {
                cmd.Parameters.Add("@Contenido", SqlDbType.NVarChar, 4000).Value = string.Join(",", solicitud.Renglones.OrderBy(r => r.ProductoId)
                    .Select(r => r.ProductoId.ToString(CultureInfo.InvariantCulture) + ":" + r.Cantidad.ToString(CultureInfo.InvariantCulture)));
                using (SqlDataReader r = Ejecutar(cmd, MigracionReferencias))
                {
                    r.Read();
                    revision.UltimaEmision = r.GetInt64(0);
                }
            }

            revision.Intentos = ListarIntentosSinResolver(sesionEsperada);
            revision.Iguales = ListarVentasIgualesRecientes(solicitud, sesionEsperada);
            return revision;
        }

        /// <summary>
        /// Anuncia la venta en el servidor, sin cobrarla: referencia, operador, hora, puesto y productos. Hay que hacerlo antes de
        /// <see cref="RegistrarVenta"/>, que rechaza una referencia sin emitir. Si falla no se ha enviado ningún cobro. Si apareció otra venta igual
        /// después de revisarla, lanza <see cref="VentasException"/> con <see cref="VentasException.OtraIgual"/>.
        /// </summary>
        /// <param name="ultimaEmisionVista"><see cref="RevisionVenta.UltimaEmision"/> de lo que se mostró al operador.</param>
        /// <param name="sesionEsperada">Sesión en la que el operador confirmó la venta: si ya es otra, no se emite (#120).</param>
        public void EmitirReferencia(SolicitudVenta solicitud, long ultimaEmisionVista, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.VenderProductos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Vender productos", sesionEsperada);

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_Venta_EmitirReferencia", conn))
            {
                AgregarSolicitud(cmd, solicitud);
                cmd.Parameters.Add("@PuestoId", SqlDbType.UniqueIdentifier).Value = puestoId;
                cmd.Parameters.Add("@UltimaEmisionVista", SqlDbType.BigInt).Value = ultimaEmisionVista;
                EjecutarProcedimiento(cmd, operador, permiso, MigracionReferencias);
            }
        }

        /// <summary>
        /// Ventas de cualquier puesto anunciadas en las últimas <see cref="AvisoCobroPrevio.HorasVentana"/> horas que no constan como registradas
        /// ni anuladas, la más antigua primero. Más atrás ninguna puede seguir viva: usp_Venta_Registrar las rechaza con el mismo límite.
        /// No espera a las ventas en curso: las incluye.
        /// </summary>
        public List<IntentoVenta> ListarIntentosSinResolver(long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.VenderProductos, "Comprobar ventas sin terminar", sesionEsperada);

            List<IntentoVenta> lista = new List<IntentoVenta>();
            using (SqlConnection conn = Abrir())
            // READPAST: una emisión sin confirmar aún no ha enviado su cobro, y una venta sin confirmar sigue sin resolver.
            using (SqlCommand cmd = new SqlCommand(@"
                SELECT e.ReferenciaOperacion, e.OperadorUsuario, e.Puesto, e.MedioPago, e.EmitidaUtc,
                       CAST(CASE WHEN e.PuestoId = @PuestoId THEN 1 ELSE 0 END AS BIT),
                       CAST(CASE WHEN e.EmitidaUtc > DATEADD(MINUTE, -@Margen, SYSUTCDATETIME()) THEN 1 ELSE 0 END AS BIT),
                       x.r.value('@n', 'INT'), x.r.value('@p', 'BIGINT'), x.r.value('@c', 'INT'), x.r.value('@precio', 'DECIMAL(10,2)'),
                       ISNULL(p.Nombre, N'Producto desconocido'), ISNULL(c.Nombre, N'')
                FROM dbo.VentasReferenciasEmitidas e WITH (READPAST)
                CROSS APPLY e.Renglones.nodes('/r') AS x(r)
                LEFT JOIN dbo.Productos p ON p.id = x.r.value('@p', 'BIGINT')
                LEFT JOIN dbo.CategoriasProducto c ON c.id = p.CategoriaId
                WHERE e.EmitidaUtc > DATEADD(HOUR, -@Horas, SYSUTCDATETIME())
                  AND NOT EXISTS (SELECT 1 FROM dbo.Ventas v WITH (READPAST) WHERE v.ReferenciaOperacion = e.ReferenciaOperacion)
                  AND NOT EXISTS (SELECT 1 FROM dbo.VentasReferenciasAnuladas a WITH (READPAST) WHERE a.ReferenciaOperacion = e.ReferenciaOperacion)
                ORDER BY e.id, 8;", conn))
            {
                cmd.Parameters.Add("@PuestoId", SqlDbType.UniqueIdentifier).Value = puestoId;
                cmd.Parameters.Add("@Margen", SqlDbType.Int).Value = AvisoCobroPrevio.MinutosEsperaReferencia;
                cmd.Parameters.Add("@Horas", SqlDbType.Int).Value = AvisoCobroPrevio.HorasVentana;
                using (SqlDataReader r = Ejecutar(cmd, MigracionReferencias))
                {
                    while (r.Read())
                    {
                        string referencia = r.GetString(0);
                        IntentoVenta intento = lista.LastOrDefault();
                        if (intento == null || intento.ReferenciaOperacion != referencia)
                        {
                            intento = new IntentoVenta
                            {
                                ReferenciaOperacion = referencia,
                                OperadorUsuario = r.GetString(1),
                                Puesto = r.GetString(2),
                                MedioPago = r.GetString(3),
                                EmitidoEl = DateTime.SpecifyKind(r.GetDateTime(4), DateTimeKind.Utc).ToLocalTime(),
                                EsDeEstePuesto = r.GetBoolean(5),
                                EsReciente = r.GetBoolean(6)
                            };
                            lista.Add(intento);
                        }

                        decimal precio = r.IsDBNull(10) ? 0m : r.GetDecimal(10);
                        int cantidad = r.GetInt32(9);
                        intento.Renglones.Add(new RenglonVenta
                        {
                            Renglon = r.GetInt32(7),
                            ProductoId = r.GetInt64(8),
                            Cantidad = cantidad,
                            PrecioUnitario = precio,
                            Importe = precio * cantidad,
                            Nombre = r.GetString(11),
                            Categoria = r.GetString(12)
                        });
                    }
                }
            }

            return lista;
        }

        /// <summary>
        /// Registra la venta, anunciada antes con <see cref="EmitirReferencia"/>, y devuelve su comprobante. El servidor pone la
        /// hora, calcula el total con los precios vigentes y
        /// rechaza con <see cref="CatalogoCambiadoException"/> si alguno cambió desde que se mostró. Con la misma referencia que una
        /// venta ya registrada devuelve esa venta (<see cref="Venta.EraExistente"/>) sin cobrar otra vez. Si se registró pero no se
        /// puede leer su comprobante, lanza <see cref="VentaSinComprobanteException"/>.
        /// </summary>
        /// <param name="sesionEsperada">Sesión en la que el operador confirmó la venta: si ya es otra, no se registra (#120).</param>
        public Venta RegistrarVenta(SolicitudVenta solicitud, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.VenderProductos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Vender productos", sesionEsperada);

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_Venta_Registrar", conn))
            {
                AgregarSolicitud(cmd, solicitud);
                AgregarImporte(cmd, "@TotalEsperado", solicitud.TotalEsperado);
                SqlParameter id = cmd.Parameters.Add("@VentaId", SqlDbType.BigInt);
                id.Direction = ParameterDirection.Output;
                SqlParameter estado = cmd.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                estado.Direction = ParameterDirection.Output;
                EjecutarProcedimiento(cmd, operador, permiso);

                if (id.Value == null || id.Value == DBNull.Value)
                {
                    throw new InvalidOperationException("SQL Server no confirmó la venta. Revisa el historial antes de volver a cobrar.");
                }

                long ventaId = Convert.ToInt64(id.Value, CultureInfo.InvariantCulture);
                Venta venta = LeerVentaRegistrada(conn, ventaId);
                venta.EraExistente = string.Equals(estado.Value as string, "YA_REGISTRADA", StringComparison.Ordinal);
                return venta;
            }
        }

        /// <summary>Valida la venta y añade lo que comparten emitirla y registrarla.</summary>
        private static void AgregarSolicitud(SqlCommand cmd, SolicitudVenta solicitud)
        {
            if (solicitud == null) throw new ArgumentNullException(nameof(solicitud));

            string referencia = NormalizarReferencia(solicitud.ReferenciaOperacion);

            string medio = MedioPagoCatalogo.NormalizarYValidar(solicitud.MedioPago);
            List<RenglonSolicitud> renglones = solicitud.Renglones ?? new List<RenglonSolicitud>();
            if (renglones.Count == 0 || renglones.Count > MaximoRenglones)
            {
                throw new ArgumentException("La venta debe tener entre 1 y " + MaximoRenglones.ToString(CultureInfo.InvariantCulture) + " productos distintos.", nameof(solicitud));
            }

            if (renglones.Any(r => r == null || r.ProductoId <= 0 || r.Cantidad < 1 || r.Cantidad > CantidadMaxima || r.PrecioVisto < 0))
            {
                throw new ArgumentException("Cada producto de la venta debe tener una cantidad de 1 a " + CantidadMaxima.ToString(CultureInfo.InvariantCulture) + ".", nameof(solicitud));
            }

            if (renglones.Select(r => r.ProductoId).Distinct().Count() != renglones.Count)
            {
                throw new ArgumentException("Un producto aparece dos veces en la venta.", nameof(solicitud));
            }

            if (solicitud.TotalEsperado > CobroReferencia.MontoMaximo)
            {
                throw new ArgumentException("El total de la venta es demasiado alto.", nameof(solicitud));
            }

            cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referencia;
            cmd.Parameters.Add("@MedioPago", SqlDbType.NVarChar, MedioPagoCatalogo.LongitudMaxima).Value = medio;
            cmd.Parameters.Add("@Renglones", SqlDbType.Xml).Value = RenglonesXml(renglones);
        }

        /// <summary>
        /// Venta registrada con esa referencia, de cualquier operador. Null: ahora mismo no hay ninguna, pero un intento que siga en curso
        /// aún puede registrarla; para abandonarlo hay que anularlo con <see cref="AnularReferencia"/>. Si está registrada y no se puede leer
        /// su comprobante, lanza <see cref="VentaSinComprobanteException"/>.
        /// </summary>
        public Venta BuscarVentaPorReferencia(string referencia, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.VenderProductos, "Verificar venta de productos", sesionEsperada);
            string normalizada = NormalizarReferencia(referencia);
            using (SqlConnection conn = Abrir())
            // El mismo bloqueo que toma el registro: si ya lo tiene un intento en curso, se espera a su resultado.
            using (SqlCommand cmd = new SqlCommand("SELECT id FROM dbo.Ventas WITH (FORCESEEK (UX_Ventas_ReferenciaOperacion (ReferenciaOperacion)), UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Referencia;", conn))
            {
                cmd.Parameters.Add("@Referencia", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = normalizada;
                object id = cmd.ExecuteScalar();
                return id == null || id == DBNull.Value ? null : LeerVentaRegistrada(conn, Convert.ToInt64(id, CultureInfo.InvariantCulture));
            }
        }

        /// <summary>
        /// Anula un intento de venta de resultado desconocido, para poder abandonarlo. Null: quedó anulado y, aunque siga en curso en el
        /// servidor, ya no se registrará. Si ya estaba registrado no anula nada y devuelve esa venta (o lanza
        /// <see cref="VentaSinComprobanteException"/> si no se puede leer su comprobante). El servidor no anula la que otro puesto anunció hace menos
        /// de <see cref="AvisoCobroPrevio.MinutosEsperaReferencia"/> minutos.
        /// </summary>
        public Venta AnularReferencia(string referencia, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.VenderProductos;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Anular intento de venta", sesionEsperada);
            string normalizada = NormalizarReferencia(referencia);
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_Venta_AnularReferencia", conn))
            {
                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = normalizada;
                cmd.Parameters.Add("@PuestoId", SqlDbType.UniqueIdentifier).Value = puestoId;
                SqlParameter id = cmd.Parameters.Add("@VentaId", SqlDbType.BigInt);
                id.Direction = ParameterDirection.Output;
                SqlParameter estado = cmd.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                estado.Direction = ParameterDirection.Output;
                EjecutarProcedimiento(cmd, operador, permiso);

                switch (estado.Value as string)
                {
                    case "ANULADA":
                    case "YA_ANULADA":
                        return null;
                    case "YA_REGISTRADA":
                        return LeerVentaRegistrada(conn, Convert.ToInt64(id.Value, CultureInfo.InvariantCulture));
                    default:
                        throw new InvalidOperationException("SQL Server no confirmó la anulación del intento de venta.");
                }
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

        /// <summary>
        /// Ventas sin cancelar con los mismos productos y cantidades registradas en las últimas <see cref="AvisoCobroPrevio.HorasVentana"/>
        /// horas, la más reciente primero. Para avisar antes de capturar otra vez una venta que SQL confirmó y la aplicación se cerró
        /// antes de saberlo. No compara el medio de pago ni el precio: al repetirla pueden ser otros.
        /// </summary>
        public List<Venta> ListarVentasIgualesRecientes(SolicitudVenta solicitud, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.VenderProductos, "Comprobar ventas recientes", sesionEsperada);
            if (solicitud == null) throw new ArgumentNullException(nameof(solicitud));

            List<Venta> lista = new List<Venta>();
            using (SqlConnection conn = Abrir())
            // FechaHora solo acota la búsqueda por su índice, con margen de un día: la zona del gimnasio puede no ser la del servidor.
            using (SqlCommand cmd = new SqlCommand(ConsultaVentas(@"v.FechaHora > DATEADD(HOUR, -24 - @Horas, SYSDATETIME())
                    AND v.RegistradoUtc > DATEADD(HOUR, -@Horas, SYSUTCDATETIME())
                    AND NOT EXISTS (SELECT 1 FROM dbo.VentasCanceladas x WHERE x.VentaId = v.id)"), conn))
            {
                cmd.Parameters.Add("@Horas", SqlDbType.Int).Value = AvisoCobroPrevio.HorasVentana;
                LeerVentas(cmd, lista, new Dictionary<long, Venta>());
            }

            return lista.Where(v => solicitud.MismosProductos(v.Renglones)).ToList();
        }

        // ---------- Historial, comprobante y cancelación ----------

        /// <summary>Ventas cuya fecha (día de la venta) está entre <paramref name="desde"/> y <paramref name="hasta"/>, ambos inclusive.</summary>
        public List<Venta> ListarVentas(DateTime desde, DateTime hasta, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.VerVentas, "Consultar ventas de productos", sesionEsperada);
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(desde, hasta);

            Dictionary<long, Venta> porId = new Dictionary<long, Venta>();
            List<Venta> lista = new List<Venta>();
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(ConsultaVentas("v.FechaHora >= @Desde AND v.FechaHora < @Hasta"), conn))
            {
                cmd.Parameters.Add("@Desde", SqlDbType.DateTime).Value = rango.Inicio;
                cmd.Parameters.Add("@Hasta", SqlDbType.DateTime).Value = rango.FinExclusivo;
                LeerVentas(cmd, lista, porId);
            }

            return lista;
        }

        /// <summary>Comprobante de una venta (reimpresión). Null si no existe.</summary>
        public Venta ObtenerVenta(long ventaId)
        {
            Autorizacion.Exigir(PermisoOperacion.VerVentas, "Consultar comprobante de venta");
            using (SqlConnection conn = Abrir())
            {
                return LeerVenta(conn, ventaId);
            }
        }

        /// <summary>
        /// Cancela la venta completa; el motivo es opcional. La venta se conserva y su total se resta de los ingresos del día de
        /// la cancelación. Devuelve false si ya estaba cancelada.
        /// </summary>
        public bool CancelarVenta(long ventaId, string motivo, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.CancelarVenta;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Cancelar venta de productos", sesionEsperada);
            string limpio = string.IsNullOrWhiteSpace(motivo) ? null : AuditoriaSanitizador.ColapsarEspacios(motivo);
            if (limpio != null && limpio.Length > MotivoLongitudMaxima)
            {
                throw new ArgumentException("El motivo admite hasta " + MotivoLongitudMaxima.ToString(CultureInfo.InvariantCulture) + " caracteres.", nameof(motivo));
            }

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_Venta_Cancelar", conn))
            {
                cmd.Parameters.Add("@VentaId", SqlDbType.BigInt).Value = ventaId;
                cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, MotivoLongitudMaxima).Value = (object)limpio ?? DBNull.Value;
                SqlParameter estado = cmd.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                estado.Direction = ParameterDirection.Output;
                EjecutarProcedimiento(cmd, operador, permiso);
                return string.Equals(estado.Value as string, "CANCELADA", StringComparison.Ordinal);
            }
        }

        // ---------- Apoyo ----------

        private static string ConsultaVentas(string filtro)
        {
            return @"
                SELECT v.id, v.Folio, v.FechaHora, v.Total, v.MedioPago, v.OperadorUsuario, v.OperadorNombreHistorico, v.ReferenciaOperacion,
                       c.FechaHora, c.Motivo, c.OperadorNombreHistorico
                FROM dbo.Ventas v
                LEFT JOIN dbo.VentasCanceladas c ON c.VentaId = v.id
                WHERE " + filtro + @"
                ORDER BY v.FechaHora DESC, v.id DESC;
                SELECT d.VentaId, d.Renglon, d.ProductoId, d.NombreHistorico, d.CategoriaHistorica, d.PrecioUnitario, d.Cantidad, d.Importe
                FROM dbo.VentasDetalle d
                INNER JOIN dbo.Ventas v ON v.id = d.VentaId
                WHERE " + filtro + @"
                ORDER BY d.VentaId, d.Renglon;";
        }

        // La venta existe: si algo falla al leerla, no debe confundirse con que no se registró.
        private static Venta LeerVentaRegistrada(SqlConnection conn, long ventaId)
        {
            Venta venta;
            try
            {
                venta = LeerVenta(conn, ventaId);
            }
            catch (Exception ex)
            {
                throw new VentaSinComprobanteException(ventaId, ex);
            }

            if (venta == null) throw new VentaSinComprobanteException(ventaId, null);
            return venta;
        }

        private static Venta LeerVenta(SqlConnection conn, long ventaId)
        {
            List<Venta> lista = new List<Venta>();
            using (SqlCommand cmd = new SqlCommand(ConsultaVentas("v.id = @Id"), conn))
            {
                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = ventaId;
                LeerVentas(cmd, lista, new Dictionary<long, Venta>());
            }

            return lista.FirstOrDefault();
        }

        private static void LeerVentas(SqlCommand cmd, List<Venta> lista, Dictionary<long, Venta> porId)
        {
            using (SqlDataReader r = Ejecutar(cmd))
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
                    lista.Add(v);
                    porId[v.Id] = v;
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

        internal static string RenglonesXml(IList<RenglonSolicitud> renglones)
        {
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < renglones.Count; i++)
            {
                sb.Append("<r n=\"").Append((i + 1).ToString(CultureInfo.InvariantCulture))
                  .Append("\" p=\"").Append(renglones[i].ProductoId.ToString(CultureInfo.InvariantCulture))
                  .Append("\" c=\"").Append(renglones[i].Cantidad.ToString(CultureInfo.InvariantCulture))
                  .Append("\" precio=\"").Append(renglones[i].PrecioVisto.ToString("0.00", CultureInfo.InvariantCulture))
                  .Append("\"/>");
            }

            return sb.ToString();
        }

        private static string LimpiarNombre(string nombre, int maximo, string de)
        {
            string limpio = AuditoriaSanitizador.ColapsarEspacios(nombre);
            if (limpio.Length < 2)
            {
                throw new ArgumentException("El nombre " + de + " debe tener al menos 2 caracteres.");
            }

            if (limpio.Length > maximo)
            {
                throw new ArgumentException("El nombre " + de + " admite hasta " + maximo.ToString(CultureInfo.InvariantCulture) + " caracteres.");
            }

            return limpio;
        }

        private static void ValidarPrecio(decimal precio)
        {
            if (precio < 0 || precio > PrecioMaximo || decimal.Round(precio, 2) != precio)
            {
                throw new ArgumentException("El precio debe estar entre $0.00 y " + PrecioMaximo.ToString("C2", CultureInfo.GetCultureInfo("es-MX")) + ", con dos decimales como máximo.");
            }
        }

        private static void AgregarImporte(SqlCommand cmd, string nombre, decimal valor)
        {
            SqlParameter p = cmd.Parameters.Add(nombre, SqlDbType.Decimal);
            p.Precision = 10;
            p.Scale = 2;
            p.Value = valor;
        }

        private static SqlCommand Procedimiento(string nombre, SqlConnection conn)
        {
            return new SqlCommand(nombre, conn) { CommandType = CommandType.StoredProcedure };
        }

        private static SqlDataReader Ejecutar(SqlCommand cmd, string migracion = Migracion)
        {
            try
            {
                return cmd.ExecuteReader();
            }
            catch (SqlException ex) when (ex.Number == 208)
            {
                throw FaltaMigracion(migracion);
            }
        }

        private static void EjecutarProcedimiento(SqlCommand cmd, OperadorAutenticado operador, PermisoOperacion permiso, string migracion = Migracion)
        {
            try
            {
                // El procedimiento confirma por sí mismo: la sesión se comprueba justo antes (#132).
                long generacionSesion = SesionOperador.ObtenerGeneracionSiCoincide(operador);
                Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, permiso);
                Autorizacion.EjecutarConTokenSesion(cmd, operador, permiso, generacionSesion);
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                throw FaltaMigracion(migracion);
            }
            catch (SqlException ex) when (ex.Number == 8144 || ex.Number == 8145)
            {
                // El procedimiento es el de la 016: se volvió a ejecutar sin la 017 después.
                throw FaltaMigracion(MigracionReferencias);
            }
            catch (SqlException ex) when (ex.Number == 50152)
            {
                throw new CatalogoCambiadoException(ex.Message);
            }
            // 50160 (el servidor dejó de esperar un bloqueo) queda fuera: no es un rechazo y la venta sigue pendiente de verificar.
            catch (SqlException ex) when (ex.Number >= 50150 && ex.Number <= 50169 && ex.Number != 50160)
            {
                throw new VentasException(ex.Number, ex.Message);
            }
        }

        private static EsquemaIncompletoException FaltaMigracion(string migracion)
        {
            return new EsquemaIncompletoException(migracion, migracion == Migracion
                ? "Falta la migración " + migracion + " en la base de datos: las ventas de productos no están disponibles. No se cambió nada."
                : "Falta la migración " + migracion + " en la base de datos, o hay que volver a aplicarla: sin ella una venta podría cobrarse dos veces, así que no se puede cobrar. El historial y el catálogo siguen disponibles. Avisa al responsable del sistema.");
        }
    }
}
