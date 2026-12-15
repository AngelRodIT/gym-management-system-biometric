/*
================================================================================
 Gym System - Migración 006: Asistencia endurecida (deuda de #36, issue #39)
 Archivo: database/migrations/006_asistencia_endurecida.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001, 002, 003 y 004; la 005 es independiente):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/006_asistencia_endurecida.sql
 Después, UNA VEZ y como DBA (no lo puede hacer el login de la aplicación):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -Q "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'Central Standard Time (Mexico)';"
   (el mismo identificador de Windows que ZonaHorariaGimnasio en App.config).

 PROPÓSITO:
 - dbo.SesionesOperador: sesiones de operador emitidas por el servidor. Al iniciar sesión, la app llama a
   dbo.usp_SesionOperador_Abrir con la prueba de la contraseña (hash PBKDF2 derivado); el procedimiento la
   compara con dbo.Operadores y devuelve un token aleatorio de 32 bytes (se guarda solo su SHA-256).
   El rol de la app no puede leer ni escribir la tabla: solo abrir y cerrar sesiones por procedimiento.
 - dbo.ConfiguracionGimnasio: zona horaria del gimnasio fijada por el DBA (solo lectura para la app).
 - dbo.usp_Asistencia_RegistrarContingencia (reemplaza la versión de la 004):
   1) transacción propia con SET XACT_ABORT ON (o SAVE TRANSACTION si el llamador ya abrió una): si la
      auditoría falla, no queda la asistencia, también en una llamada directa en autocommit;
   2) el operador ya no es un parámetro: se obtiene del token de sesión (admin activo, sesión abierta y vigente);
   3) la hora local ya no es un parámetro: se deriva en el servidor de la UTC con la zona del gimnasio.
 - Repara FechaRegistroUtc si una versión previa de la 004 le asignó la hora de migración (ver §5).
 - Si existe rl_GymAppRuntime, ajusta sus permisos (también lo hace scripts/Configure-SqlLeastPrivilege.sql).
 - Idempotente y atómica (XACT_ABORT + transacción).
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Asistencias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    OR COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene dbo.Asistencias con FechaRegistroUtc. Aplica antes las migraciones 001 a 004.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @AsistenciasAntes BIGINT;
SELECT @AsistenciasAntes = COUNT_BIG(*) FROM dbo.Asistencias;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Sesiones de operador emitidas por el servidor
    IF OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.SesionesOperador
            (
                id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
                OperadorId BIGINT NOT NULL,
                TokenHash VARBINARY(32) NOT NULL,
                EmitidaUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_SesionesOperador_EmitidaUtc DEFAULT (SYSUTCDATETIME()),
                ExpiraUtc DATETIME2(3) NOT NULL,
                CerradaUtc DATETIME2(3) NULL,
                CONSTRAINT UQ_SesionesOperador_TokenHash UNIQUE (TokenHash),
                CONSTRAINT CK_SesionesOperador_Expira CHECK (ExpiraUtc > EmitidaUtc),
                CONSTRAINT FK_SesionesOperador_Operador
                    FOREIGN KEY (OperadorId) REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END;

    -- 2. Configuración del gimnasio que solo fija el DBA (la app solo la lee)
    IF OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.ConfiguracionGimnasio
            (
                Clave NVARCHAR(64) NOT NULL PRIMARY KEY,
                Valor NVARCHAR(256) NOT NULL,
                ActualizadoUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_ConfiguracionGimnasio_ActualizadoUtc DEFAULT (SYSUTCDATETIME())
            );
        ';
    END;

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Configuracion_FijarZonaHoraria
    @Zona NVARCHAR(128)
AS
BEGIN
    -- Solo DBA: no se concede EXECUTE al rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @ZonaLimpia NVARCHAR(128) = LTRIM(RTRIM(@Zona));
    IF @ZonaLimpia IS NULL OR NOT EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @ZonaLimpia)
    BEGIN
        THROW 50088, N''La zona horaria no existe en sys.time_zone_info (usa el identificador de Windows, p. ej. «Central Standard Time (Mexico)»).'', 1;
    END;
    MERGE dbo.ConfiguracionGimnasio WITH (HOLDLOCK) AS t
    USING (SELECT N''ZonaHorariaGimnasio'' AS Clave, @ZonaLimpia AS Valor) AS s
    ON t.Clave = s.Clave
    WHEN MATCHED THEN UPDATE SET Valor = s.Valor, ActualizadoUtc = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN INSERT (Clave, Valor) VALUES (s.Clave, s.Valor);
END';

    -- 3. Abrir y cerrar sesiones (únicas vías del rol de la app sobre dbo.SesionesOperador)
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Abrir
    @Usuario NVARCHAR(50),
    @ClaveHash NVARCHAR(256),
    @TokenSesion VARBINARY(32) OUTPUT,
    @OperadorId BIGINT OUTPUT,
    @Rol NVARCHAR(20) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- La sesión se emite solo con la prueba de la contraseña (hash PBKDF2 derivado por la app) que coincide
    -- con dbo.Operadores. La identidad que usan los procedimientos sale de esta sesión, no de un parámetro.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @TokenSesion = NULL;
    SET @OperadorId = NULL;
    SET @Rol = NULL;

    DECLARE @Id BIGINT, @RolActual NVARCHAR(20), @Hash NVARCHAR(256);
    SELECT @Id = id, @RolActual = rol, @Hash = claveHash
    FROM dbo.Operadores
    WHERE usuario = LOWER(LTRIM(RTRIM(@Usuario))) AND activo = 1;

    IF @Id IS NULL OR @ClaveHash IS NULL OR LEN(@ClaveHash) = 0
        OR CONVERT(VARBINARY(512), @Hash) <> CONVERT(VARBINARY(512), @ClaveHash)
    BEGIN
        THROW 50080, N''Credenciales no válidas para abrir la sesión de operador en el servidor.'', 1;
    END;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Token VARBINARY(32) = CRYPT_GEN_RANDOM(32);

    INSERT INTO dbo.SesionesOperador (OperadorId, TokenHash, EmitidaUtc, ExpiraUtc)
    VALUES (@Id, HASHBYTES(''SHA2_256'', @Token), @Ahora, DATEADD(HOUR, 12, @Ahora));

    SET @TokenSesion = @Token;
    SET @OperadorId = @Id;
    SET @Rol = @RolActual;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Cerrar
    @TokenSesion VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;
    UPDATE dbo.SesionesOperador
    SET CerradaUtc = SYSUTCDATETIME()
    WHERE TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion) AND CerradaUtc IS NULL;
END';

    -- 4. Carga de contingencia: transacción propia, identidad por sesión y hora local derivada en el servidor
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RegistrarContingencia
    @TokenSesion VARBINARY(32),
    @IdMiembro BIGINT,
    @FechaUtc DATETIME2(3),
    @InicioUtc DATETIME2(3),
    @FinUtc DATETIME2(3),
    @ZonaHorariaPuesto NVARCHAR(128),
    @VentanaSegundos INT,
    @Motivo NVARCHAR(300),
    @NombreSocio NVARCHAR(100),
    @Decision NVARCHAR(30),
    @RequiereRevision BIT,
    @AsistenciaId BIGINT OUTPUT,
    @YaRegistrada BIT OUTPUT,
    @FechaHoraExistente DATETIME2(3) OUTPUT,
    @FechaHoraRegistrada DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Única vía para registrar entradas CONTINGENCIA (el trigger TR_Asistencias_ContingenciaSoloPorProcedimiento
    -- rechaza el INSERT directo). La entrada y su auditoría se confirman juntas o no se confirma ninguna.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @MotivoLimpio NVARCHAR(300) = LTRIM(RTRIM(@Motivo));
    DECLARE @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20);
    DECLARE @Zona NVARCHAR(128);
    DECLARE @FechaHora DATETIME2(3), @InicioLocal DATETIME2(3), @FinLocal DATETIME2(3);

    SET @AsistenciaId = NULL;
    SET @YaRegistrada = 0;
    SET @FechaHoraExistente = NULL;
    SET @FechaHoraRegistrada = NULL;

    IF @MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 5
    BEGIN
        THROW 50090, N''La carga de contingencia exige un motivo de al menos 5 caracteres.'', 1;
    END;
    IF @FechaUtc IS NULL OR @InicioUtc IS NULL OR @FinUtc IS NULL
    BEGIN
        THROW 50091, N''Faltan la hora declarada o el periodo de caída.'', 1;
    END;
    IF @FinUtc <= @InicioUtc OR DATEDIFF(MINUTE, @InicioUtc, @FinUtc) > 7 * 24 * 60
    BEGIN
        THROW 50092, N''El periodo de caída no es válido (fin posterior al inicio, máximo 7 días).'', 1;
    END;
    IF @FechaUtc < @InicioUtc OR @FechaUtc > @FinUtc
    BEGIN
        THROW 50093, N''La hora declarada está fuera del periodo de caída.'', 1;
    END;
    IF @FechaUtc > @Ahora OR @FinUtc > @Ahora
    BEGIN
        THROW 50094, N''La hora declarada y el fin de la caída no pueden ser futuros.'', 1;
    END;
    IF @InicioUtc < DATEADD(DAY, -30, @Ahora)
    BEGIN
        THROW 50095, N''La caída es anterior al límite de carga posterior (30 días).'', 1;
    END;
    IF @VentanaSegundos IS NULL OR @VentanaSegundos < 60 OR @VentanaSegundos > 7200
    BEGIN
        THROW 50096, N''Ventana anti-duplicado fuera de rango (1 a 120 minutos).'', 1;
    END;

    -- Identidad: la de la sesión emitida por el servidor, nunca un Id declarado por el llamador.
    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @OperadorId = o.id, @Usuario = o.usuario, @Rol = o.rol
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND o.activo = 1;
    END;
    IF @OperadorId IS NULL OR @Rol <> N''admin''
    BEGIN
        THROW 50097, N''Solo un administrador activo con una sesión abierta en el servidor puede cargar la hoja de contingencia.'', 1;
    END;

    -- Hora local derivada de la UTC con la zona que fijó el DBA (no se acepta una hora local del llamador).
    SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'';
    IF @Zona IS NULL
    BEGIN
        THROW 50089, N''Falta la zona horaria del gimnasio en el servidor: el DBA debe ejecutar dbo.usp_Configuracion_FijarZonaHoraria (Docs/OPERATIONS.md §6.6).'', 1;
    END;
    IF @ZonaHorariaPuesto IS NULL OR @ZonaHorariaPuesto <> @Zona
    BEGIN
        THROW 50089, N''La zona horaria del puesto (ZonaHorariaGimnasio) no coincide con la del servidor; corrige App.config o la configuración del servidor.'', 1;
    END;
    SET @FechaHora = CONVERT(DATETIME2(3), (CAST(@FechaUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
    SET @InicioLocal = CONVERT(DATETIME2(3), (CAST(@InicioUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
    SET @FinLocal = CONVERT(DATETIME2(3), (CAST(@FinUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));

    -- Transacción propia (autocommit) o punto de guardado (transacción del llamador).
    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_AsistenciaContingencia;

    BEGIN TRY
        IF NOT EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK) WHERE id = @IdMiembro)
        BEGIN
            THROW 50098, N''El socio indicado no existe.'', 1;
        END;

        -- Ventana anti-duplicado alrededor de la hora declarada (antes y después).
        SELECT TOP (1) @AsistenciaId = id, @FechaHoraExistente = FechaHora
        FROM dbo.Asistencias WITH (UPDLOCK, HOLDLOCK)
        WHERE IdMiembro = @IdMiembro
          AND FechaUtc > DATEADD(SECOND, -@VentanaSegundos, @FechaUtc)
          AND FechaUtc < DATEADD(SECOND, @VentanaSegundos, @FechaUtc)
        ORDER BY FechaUtc DESC, id DESC;

        IF @AsistenciaId IS NOT NULL
        BEGIN
            SET @YaRegistrada = 1;
            SET @FechaHoraRegistrada = @FechaHoraExistente;
        END
        ELSE
        BEGIN
            INSERT INTO dbo.Asistencias
                (IdMiembro, FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, RequiereRevision)
            VALUES
                (@IdMiembro, @FechaHora, @FechaUtc, N''CONTINGENCIA'', @OperadorId, @Usuario, @MotivoLimpio, @NombreSocio, ISNULL(@RequiereRevision, 0));
            SET @AsistenciaId = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @FechaHoraRegistrada = @FechaHora;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@Ahora, @OperadorId, @Usuario, @Rol, N''ACCESO'', N''ASISTENCIA_CONTINGENCIA'', N''Asistencia'', @AsistenciaId, @MotivoLimpio,
             LEFT(N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20))
                  + N''; Decision='' + ISNULL(@Decision, N''?'')
                  + N''; Resultado='' + CASE WHEN @YaRegistrada = 1 THEN N''DUPLICADA_EN_VENTANA'' ELSE N''REGISTRADA'' END
                  + N''; Revision='' + CASE WHEN @YaRegistrada = 0 AND @RequiereRevision = 1 THEN N''A_REVISAR'' ELSE N''NO'' END
                  + N''; HoraDeclarada='' + CONVERT(NVARCHAR(16), @FechaHora, 120)
                  + N''; Caida='' + CONVERT(NVARCHAR(16), @InicioLocal, 120) + N''..'' + CONVERT(NVARCHAR(16), @FinLocal, 120)
                  + N''; Zona='' + @Zona, 500),
             N''EXITOSO'',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_AsistenciaContingencia;
        END;
        SET @AsistenciaId = NULL;
        SET @YaRegistrada = 0;
        SET @FechaHoraRegistrada = NULL;
        THROW;
    END CATCH;
END';

    -- 5. FechaRegistroUtc: una versión previa de la 004 pudo asignar la hora de la migración a las filas existentes.
    --    HUELLA y MANUAL se graban en el mismo instante de su FechaUtc (misma transacción): si difieren más de 60 s,
    --    el valor es la hora de migración y se recupera FechaUtc. CONTINGENCIA se recupera de su auditoría
    --    (ASISTENCIA_CONTINGENCIA REGISTRADA con entidadId = id, hora de carga al segundo). Una fila CONTINGENCIA
    --    sin esa auditoría no es recuperable y conserva su valor (Docs/ASISTENCIA.md).
    UPDATE dbo.Asistencias
    SET FechaRegistroUtc = FechaUtc
    WHERE Origen IN (N'HUELLA', N'MANUAL')
      AND ABS(DATEDIFF(SECOND, FechaUtc, FechaRegistroUtc)) > 60;

    UPDATE a
    SET FechaRegistroUtc = CAST(au.fechaUtc AS DATETIME2(3))
    FROM dbo.Asistencias AS a
    CROSS APPLY (
        SELECT TOP (1) x.fechaUtc
        FROM dbo.AuditoriaOperaciones AS x
        WHERE x.operacion = N'ASISTENCIA_CONTINGENCIA'
          AND x.entidad = N'Asistencia'
          AND x.entidadId = a.id
          AND x.detalle LIKE N'%Resultado=REGISTRADA%'
        ORDER BY x.id ASC
    ) AS au
    WHERE a.Origen = N'CONTINGENCIA'
      AND ABS(DATEDIFF(SECOND, CAST(au.fechaUtc AS DATETIME2(3)), a.FechaRegistroUtc)) > 60;

    -- 6. Permisos del rol de mínimos privilegios, si ya fue configurado
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.SesionesOperador TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.ConfiguracionGimnasio TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.ConfiguracionGimnasio TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Abrir TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Cerrar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Asistencia_RegistrarContingencia TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.usp_Configuracion_FijarZonaHoraria TO [rl_GymAppRuntime];
        ';
    END;

    -- 7. Verificar que no se perdieron ni crearon entradas
    IF (SELECT COUNT_BIG(*) FROM dbo.Asistencias) <> @AsistenciasAntes
    BEGIN
        THROW 50060, N'ERROR: Inconsistencia en el conteo de dbo.Asistencias tras la migración 006. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 006 aplicada correctamente en [' + @DbName + N'] (sesiones de operador y contingencia endurecida).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
