/*
================================================================================
 Gym System - Endurecimiento de privilegios mínimos SQL para el login de la app
 Archivo: scripts/Configure-SqlLeastPrivilege.sql
 NO SE EJECUTA POR DEFECTO — Requiere $(AppSqlUser) explícito y falla cerrado.

 USO VÍA SQLCMD (ejecutar como DBA tras crear el LOGIN SQL dedicado de la app; -C solo en instancia local con ODBC 18):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -v AppSqlUser="GymAppRuntimeUser" -i scripts/Configure-SqlLeastPrivilege.sql

 PROPÓSITO:
 - Configura un rol de base de datos dedicado [rl_GymAppRuntime] con privilegios
   mínimos por tabla para el login SQL propio de la aplicación.
 - Impide UPDATE y DELETE sobre dbo.AuditoriaOperaciones y dbo.AuditoriaArchivoTrimestral
   (auditoría estrictamente append-only en SQL Server).
 - Impide DELETE sobre dbo.Membresias (retiro lógico).
 - dbo.Operadores: DENY SELECT sobre toda la tabla (usuarios, roles, estados y credenciales) y
   DENY INSERT/UPDATE/DELETE directos; lectura de cuentas solo por procedimiento con token admin.
   dbo.SecretosServidor e dbo.IntentosLoginFallidos (006): sin acceso directo. Alta, edición de rol/estado, restablecimiento, cambio propio y obtención de sal pasan
   por procedimientos WITH EXECUTE AS OWNER (migración 006). El primer admin se da de alta solo
   como DBA mediante scripts/Initialize-FirstAdmin.ps1.
 - dbo.Asistencias (migración 004) es append-only: SELECT/INSERT y DENY UPDATE, DELETE.
   (Deuda documentada #47: las altas ordinarias de asistencia validan la sesión dentro de la transacción en Core
   vía dbo.usp_SesionOperador_VerificarVigente y bloquean la sesión hasta el COMMIT; retirar el INSERT directo
   de rl_GymAppRuntime mediante procedimiento almacenado queda pendiente como evolución aparte).
 - dbo.Pagos (incluye medio de pago y comprobante interno de migración 005) es append-only: SELECT/INSERT y DENY UPDATE, DELETE.
   El permiso es por tabla: cubre también la columna Periodos de la migración 014, sin permisos nuevos.
   (Deuda documentada #47: los cobros en Core revalidan la sesión en la misma transacción vía
   dbo.usp_SesionOperador_VerificarVigente y mantienen el bloqueo hasta el COMMIT; sustituir el INSERT directo
   de rl_GymAppRuntime por un procedimiento de cobro con token queda documentado como deuda aparte).
 - dbo.ReferenciasCobroAnuladas (migración 005/007): solo SELECT directo y DENY INSERT, UPDATE, DELETE;
   las altas pasan únicamente por dbo.usp_ReferenciaCobro_Anular (WITH EXECUTE AS OWNER), acotadas también por FK_ReferenciaAnulada_Emision.
 - dbo.ReferenciasCobroEmitidas (migración 007): solo SELECT directo y DENY INSERT, UPDATE, DELETE;
   las altas pasan únicamente por dbo.usp_ReferenciaCobro_Emitir (WITH EXECUTE AS OWNER).
   Ambos procedimientos (migración 010) exigen el token de una sesión vigente y obtienen de él el operador; el
   EXECUTE no se concede sobre una versión anterior que no lo exija.
 - dbo.VersionHuellas (migración 011): solo SELECT; la actualiza el trigger TR_Miembros_VersionHuellas.
 - Ventas de productos (migraciones 016 y 017): dbo.CategoriasProducto, dbo.Productos, dbo.Ventas, dbo.VentasDetalle,
   dbo.VentasCanceladas, dbo.VentasReferenciasAnuladas y dbo.VentasReferenciasEmitidas solo SELECT y DENY INSERT, UPDATE, DELETE;
   se escriben únicamente por sus procedimientos con token (catálogo y cancelación exigen administrador). dbo.vw_Ingresos: SELECT.
 - Visitas (migraciones 018 y 019): dbo.VisitasReferencias solo SELECT y DENY INSERT, UPDATE, DELETE; la escriben sus tres procedimientos con
   token (019 actualiza dbo.usp_Visita_Registrar con la hora real del gimnasio). dbo.fn_DiaGimnasio: EXECUTE, porque da el día de registro de cada fila nueva de dbo.Pagos y dbo.Visitas.
 - Devoluciones (migración 020): dbo.PagosDevoluciones solo SELECT y DENY INSERT, UPDATE, DELETE; la escribe dbo.usp_Pago_Devolver
   (solo administración, con token) y las ventas se devuelven por dbo.usp_Venta_Cancelar.
 - dbo.SesionesOperador (migración 006): sin acceso directo; solo EXECUTE de los procedimientos de sesión y operadores.
   dbo.ConfiguracionGimnasio: solo SELECT (la zona horaria y la reparación de 004 son solo DBA).
 - dbo.AuditoriaLoginRechazado (migración 008): sin acceso directo (cuenta real de los logins rechazados, solo DBA);
   DENY EXECUTE sobre dbo.usp_SesionOperador_ValidarEnTransaccion (solo la invocan los procedimientos de la app).
 - Retira db_owner / db_datawriter genéricos si el usuario los tenía y deniega DDL.
 - La cuenta Windows del puesto de recepción NO debe recibir login directo a SQL
   en producción; solo la aplicación usa este login SQL dedicado (ver Docs/OPERADORES_SEGURIDAD.md).
================================================================================
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @AppSqlUser SYSNAME = N'$(AppSqlUser)';

IF @AppSqlUser IS NULL
    OR LTRIM(RTRIM(@AppSqlUser)) = N''
    OR @AppSqlUser = N'$' + N'(AppSqlUser)'
BEGIN
    RAISERROR(N'ERROR: Debes suministrar -v AppSqlUser="<NombreUsuarioSql>". Script abortado de forma cerrada.', 16, 1);
    RETURN;
END;

IF OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ExcepcionesAcceso', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: Aplica primero database/migrations/002_operadores_auditoria.sql antes de configurar privilegios mínimos.', 16, 1);
    RETURN;
END;

IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @AppSqlUser)
BEGIN
    RAISERROR(N'ERROR: El LOGIN [%s] no existe en el servidor SQL. Créalo primero en master con contraseña segura fuera de Git.', 16, 1, @AppSqlUser);
    RETURN;
END;

DECLARE @QuotedUser NVARCHAR(258) = QUOTENAME(@AppSqlUser);
DECLARE @Sql NVARCHAR(MAX);

BEGIN TRY
    BEGIN TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = @AppSqlUser)
    BEGIN
        SET @Sql = N'CREATE USER ' + @QuotedUser + N' FOR LOGIN ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
    BEGIN
        CREATE ROLE [rl_GymAppRuntime];
    END;

    -- Retirar membresías amplias si existieran
    IF IS_ROLEMEMBER(N'db_owner', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_owner] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_ddladmin', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_ddladmin] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_securityadmin', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_securityadmin] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_datawriter', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_datawriter] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;
    IF IS_ROLEMEMBER(N'db_datareader', @AppSqlUser) = 1
    BEGIN
        SET @Sql = N'ALTER ROLE [db_datareader] DROP MEMBER ' + @QuotedUser + N';';
        EXEC sp_executesql @Sql;
    END;

    -- Permisos granulares por tabla para el rol de runtime de la app
    GRANT SELECT, INSERT, UPDATE, DELETE ON dbo.Miembros TO [rl_GymAppRuntime];
    GRANT SELECT, INSERT, UPDATE ON dbo.Membresias TO [rl_GymAppRuntime];
    DENY DELETE ON dbo.Membresias TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT ON dbo.Pagos TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.Pagos TO [rl_GymAppRuntime];

    -- Referencias de cobro anuladas (migración 005/007): solo lectura directa; altas por procedimiento validado
    IF OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT SELECT ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            REVOKE INSERT ON dbo.ReferenciasCobroAnuladas FROM [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];';
    END;

    -- Referencias de cobro emitidas / titularidad (migración 007): solo lectura directa; altas por procedimiento validado
    IF OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT SELECT ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];
            REVOKE INSERT ON dbo.ReferenciasCobroEmitidas FROM [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];';
    END;

    -- Emisión y anulación (migración 010): EXECUTE solo si el procedimiento exige el token de la sesión. La versión anterior
    -- aceptaba el operador como parámetro; mientras siga instalada se retira el permiso (la 010 lo vuelve a conceder).
    IF OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P') IS NOT NULL
    BEGIN
        IF EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir') AND name = N'@TokenSesion')
            EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Emitir TO [rl_GymAppRuntime];';
        ELSE
        BEGIN
            EXEC sp_executesql N'REVOKE EXECUTE ON dbo.usp_ReferenciaCobro_Emitir FROM [rl_GymAppRuntime];';
            PRINT N'AVISO: dbo.usp_ReferenciaCobro_Emitir no exige la sesión del operador; aplica database/migrations/010_referencias_cobro_con_sesion.sql.';
        END;
    END;

    IF OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P') IS NOT NULL
    BEGIN
        IF EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular') AND name = N'@TokenSesion')
            EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Anular TO [rl_GymAppRuntime];';
        ELSE
        BEGIN
            EXEC sp_executesql N'REVOKE EXECUTE ON dbo.usp_ReferenciaCobro_Anular FROM [rl_GymAppRuntime];';
            PRINT N'AVISO: dbo.usp_ReferenciaCobro_Anular no exige la sesión del operador; aplica database/migrations/010_referencias_cobro_con_sesion.sql.';
        END;
    END;

    GRANT SELECT, INSERT ON dbo.Visitas TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.Visitas TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT ON dbo.ExcepcionesAcceso TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.ExcepcionesAcceso TO [rl_GymAppRuntime];

    -- Asistencia (migración 004): append-only, la app solo inserta y consulta entradas
    IF OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT, INSERT ON dbo.Asistencias TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.Asistencias TO [rl_GymAppRuntime];
        ';
        -- Las entradas CONTINGENCIA solo entran por este procedimiento (valida y audita); el INSERT directo lo rechaza un trigger.
        IF OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NOT NULL
        BEGIN
            EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_Asistencia_RegistrarContingencia TO [rl_GymAppRuntime];';
        END;
    END
    ELSE
    BEGIN
        PRINT N'AVISO: dbo.Asistencias no existe todavía; aplica database/migrations/004_asistencia.sql (concede los permisos del rol) o re-ejecuta este script después.';
    END;

    -- Migración 011: versión de las huellas; la mantiene un trigger, la aplicación solo la lee.
    IF OBJECT_ID(N'dbo.VersionHuellas', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT SELECT ON dbo.VersionHuellas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VersionHuellas TO [rl_GymAppRuntime];';
    END;

    -- Migración 006: sesiones de operador y gestión de cuentas solo por procedimiento; configuración de solo lectura.
    IF OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.SesionesOperador TO [rl_GymAppRuntime];
            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.SecretosServidor TO [rl_GymAppRuntime];
            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.IntentosLoginFallidos TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.fn_Operador_HmacUsuario TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.ConfiguracionGimnasio TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.ConfiguracionGimnasio TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_ObtenerParametrosClave TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Abrir TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Renovar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Cerrar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_CerrarPorHash TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_Crear TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_ActualizarPerfil TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_RestablecerClave TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_CambiarClavePropia TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_HayRegistrados TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_ObtenerPorId TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_Listar TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.usp_Configuracion_FijarZonaHoraria TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.usp_Asistencia_RepararFechaRegistroUtc TO [rl_GymAppRuntime];
        ';
    END;

    -- Migración 008 (#47/#68): detalle forense de logins rechazados solo para el DBA; validación interna denegada;
    -- verificación de vigencia en transacción, consulta de vigencia sin renovar y nombre de operador para comprobantes permitidos.
    IF OBJECT_ID(N'dbo.AuditoriaLoginRechazado', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'DENY SELECT, INSERT, UPDATE, DELETE ON dbo.AuditoriaLoginRechazado TO [rl_GymAppRuntime];';
    END;
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'DENY EXECUTE ON dbo.usp_SesionOperador_ValidarEnTransaccion TO [rl_GymAppRuntime];';
    END;
    IF OBJECT_ID(N'dbo.usp_SesionOperador_VerificarVigente', N'P') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_SesionOperador_VerificarVigente TO [rl_GymAppRuntime];';
    END;
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ConsultarVigencia', N'P') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_SesionOperador_ConsultarVigencia TO [rl_GymAppRuntime];';
    END;
    IF OBJECT_ID(N'dbo.usp_Pago_ObtenerNombreOperador', N'P') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_Pago_ObtenerNombreOperador TO [rl_GymAppRuntime];';
    END;

    -- Migración 013: plazo de limpieza y respaldo previo; ambos exigen el token de un administrador.
    IF OBJECT_ID(N'dbo.usp_Configuracion_FijarMesesLimpieza', N'P') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_Configuracion_FijarMesesLimpieza TO [rl_GymAppRuntime];';
    END;
    IF OBJECT_ID(N'dbo.usp_Limpieza_Respaldar', N'P') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'GRANT EXECUTE ON dbo.usp_Limpieza_Respaldar TO [rl_GymAppRuntime];';
    END;

    -- Migración 016: ventas de productos. Catálogo, ventas y cancelaciones solo se leen; se escriben por procedimiento con token.
    IF OBJECT_ID(N'dbo.Ventas', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.CategoriasProducto TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.CategoriasProducto TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.Productos TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.Productos TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.Ventas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.Ventas TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.VentasDetalle TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasDetalle TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.VentasCanceladas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasCanceladas TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.vw_Ingresos TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_CategoriaProducto_Guardar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_CategoriaProducto_CambiarEstado TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Producto_Guardar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Producto_CambiarEstado TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_Registrar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_Cancelar TO [rl_GymAppRuntime];
        ';
    END;

    -- La 016 de pruebas anterior no tenía la anulación de intentos: volver a aplicar la 016 la añade.
    IF OBJECT_ID(N'dbo.VentasReferenciasAnuladas', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.VentasReferenciasAnuladas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasReferenciasAnuladas TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_AnularReferencia TO [rl_GymAppRuntime];
        ';
    END;

    -- Migración 017: referencias de venta emitidas antes de cobrar.
    IF OBJECT_ID(N'dbo.VentasReferenciasEmitidas', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.VentasReferenciasEmitidas TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VentasReferenciasEmitidas TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Venta_EmitirReferencia TO [rl_GymAppRuntime];
        ';
    END;

    -- Migración 018: intentos de visita. Sin EXECUTE en la función, el rol no podría insertar en dbo.Pagos ni en dbo.Visitas.
    IF OBJECT_ID(N'dbo.VisitasReferencias', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT EXECUTE ON dbo.fn_DiaGimnasio TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.VisitasReferencias TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.VisitasReferencias TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Visita_EmitirReferencia TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Visita_Registrar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Visita_AnularReferencia TO [rl_GymAppRuntime];
        ';
    END;

    -- Migración 020: devoluciones de membresías y ventas.
    IF OBJECT_ID(N'dbo.PagosDevoluciones', N'U') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.PagosDevoluciones TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.PagosDevoluciones TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Pago_Devolver TO [rl_GymAppRuntime];
        ';
    END;

    -- dbo.Operadores: prohibida toda lectura directa (usuarios, roles, estados y credenciales) y toda escritura directa.
    -- Cuentas solo por procedimiento con token (migración 006). El primer administrador lo da de alta el DBA
    -- (scripts/Initialize-FirstAdmin.ps1).
    REVOKE SELECT ON dbo.Operadores FROM [rl_GymAppRuntime];
    DENY SELECT ON dbo.Operadores TO [rl_GymAppRuntime];
    REVOKE INSERT, UPDATE ON dbo.Operadores FROM [rl_GymAppRuntime];
    DENY INSERT, UPDATE ON dbo.Operadores TO [rl_GymAppRuntime];
    DENY DELETE ON dbo.Operadores TO [rl_GymAppRuntime];

    -- Auditoría estrictamente append-only: NUNCA UPDATE ni DELETE desde la app
    GRANT SELECT, INSERT ON dbo.AuditoriaOperaciones TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.AuditoriaOperaciones TO [rl_GymAppRuntime];

    GRANT SELECT, INSERT ON dbo.AuditoriaArchivoTrimestral TO [rl_GymAppRuntime];
    DENY UPDATE, DELETE ON dbo.AuditoriaArchivoTrimestral TO [rl_GymAppRuntime];

    -- Garantizar que el usuario conserve CONNECT y limpiar cualquier DENY previo de CONTROL a nivel de base
    -- (DENY CONTROL en base de datos implica DENY CONNECT/SELECT/INSERT/UPDATE/DELETE y bloquearía la app).
    REVOKE CONTROL FROM [rl_GymAppRuntime];
    SET @Sql = N'REVOKE CONTROL FROM ' + @QuotedUser + N'; GRANT CONNECT TO ' + @QuotedUser + N';';
    EXEC sp_executesql @Sql;

    -- Denegar permisos DDL y de toma de propiedad válidos a nivel de base de datos sin implicar CONNECT ni DML
    -- (Nota: DROP no es un permiso de BD válido en SQL Server; ALTER/CREATE/TAKE OWNERSHIP cubren DDL sin afectar CONNECT/SELECT/INSERT/UPDATE)
    DENY ALTER,
         ALTER ANY SCHEMA,
         ALTER ANY USER,
         ALTER ANY ROLE,
         CREATE TABLE,
         CREATE VIEW,
         CREATE PROCEDURE,
         CREATE FUNCTION,
         TAKE OWNERSHIP
    TO [rl_GymAppRuntime];

    SET @Sql = N'ALTER ROLE [rl_GymAppRuntime] ADD MEMBER ' + @QuotedUser + N';';
    EXEC sp_executesql @Sql;

    COMMIT TRANSACTION;

    PRINT N'OK: Privilegios mínimos aplicados para [' + @AppSqlUser + N'] mediante rol [rl_GymAppRuntime].';
    PRINT N'     Auditoría protegida con DENY UPDATE, DELETE en dbo.AuditoriaOperaciones y dbo.AuditoriaArchivoTrimestral.';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
