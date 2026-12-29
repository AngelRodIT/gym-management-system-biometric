namespace Gym_System.Core
{
    /// <summary>
    /// Matriz de permisos operativos verificados en la capa Core.
    /// </summary>
    public enum PermisoOperacion
    {
        // Cobros (recepción y administración)
        CobrarPlan = 1,
        CobrarVisita = 2,
        VerVisitas = 3,
        // Solo administración: registrar un cobro (plan o visita) con una fecha distinta a la del día (#78)
        CobrarFechaDistinta = 4,

        // Socios (recepción: consulta, alta y edición; administración: también baja)
        VerSocios = 10,
        AltaSocio = 11,
        EditarSocio = 12,
        EliminarSocio = 13,

        // Acceso (recepción y administración)
        OperarAcceso = 20,
        RegistrarExcepcionAcceso = 21,
        RegistrarAsistenciaManual = 22,

        // Carga posterior de la hoja de contingencia de asistencia (solo administración)
        CargarAsistenciaContingencia = 23,

        // Planes (recepción solo lee planes activos para cobrar; administración gestiona el catálogo)
        VerPlanesActivos = 30,
        VerCatalogoPlanes = 31,
        CrearPlan = 32,
        EditarPlan = 33,
        RetirarPlan = 34,

        // Reportes de ingresos (solo administración)
        VerReportesIngresos = 40,

        // Administración de operadores y auditoría (solo administración)
        GestionarOperadores = 50,
        VerAuditoria = 51,
        ArchivarAuditoria = 52,

        // Configuración y extracción de datos (solo administración)
        ConfigurarSistema = 60,
        ExportarDatos = 61,

        // Ventas de productos (migración 016): recepción vende y consulta; administración además gestiona el catálogo y cancela
        VenderProductos = 70,
        VerVentas = 71,
        GestionarProductos = 72,
        CancelarVenta = 73,

        // Devoluciones de membresías y ventas desde Configuración (migración 020, solo administración)
        DevolverCobros = 74
    }
}
