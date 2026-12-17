/*
================================================================================
 Gym System - Migración 004: Registro de asistencia separado de Visitas
 Archivo: database/migrations/004_asistencia.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001, 002 y 003):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/004_asistencia.sql

 PROPÓSITO:
 - Crea dbo.Asistencias: una fila por entrada admitida, con FechaHora (local del gimnasio)
   y FechaUtc, FechaRegistroUtc (cuándo se grabó), IdMiembro, Origen (HUELLA / MANUAL /
   CONTINGENCIA) y operador y motivo obligatorios en MANUAL y CONTINGENCIA. Separada de dbo.Visitas (pases de día con precio).
 - FK_Asistencias_Miembro ON DELETE SET NULL + NombreSocioHistorico: la baja de un socio
   conserva su historial de asistencia.
 - Índice IX_Asistencias_IdMiembro_FechaUtc para la verificación de la ventana anti-duplicado
   (la garantiza la transacción de Asistencia_conexion con UPDLOCK/HOLDLOCK).
 - Las entradas CONTINGENCIA solo entran por dbo.usp_Asistencia_RegistrarContingencia
   (EXECUTE AS OWNER: valida y audita); TR_Asistencias_ContingenciaSoloPorProcedimiento
   rechaza su INSERT directo por el rol de la aplicación.
 - Si existe el rol rl_GymAppRuntime, concede SELECT/INSERT (+ EXECUTE del procedimiento) y deniega UPDATE/DELETE
   (también lo hace scripts/Configure-SqlLeastPrivilege.sql al re-ejecutarse).
 - Idempotente (se puede ejecutar varias veces) y atómica (XACT_ABORT + transacción).
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene dbo.Miembros, dbo.Operadores y dbo.AuditoriaOperaciones. Aplica antes las migraciones 001, 002 y 003.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @MiembrosAntes BIGINT;
SELECT @MiembrosAntes = COUNT_BIG(*) FROM dbo.Miembros;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Tabla dbo.Asistencias (lote compilado separado para no depender de su existencia al compilar)
    IF OBJECT_ID(N'dbo.Asistencias', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.Asistencias
            (
                id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
                IdMiembro BIGINT NULL,
                FechaHora DATETIME2(3) NOT NULL
                    CONSTRAINT DF_Asistencias_FechaHora DEFAULT (SYSDATETIME()),
                FechaUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_Asistencias_FechaUtc DEFAULT (SYSUTCDATETIME()),
                Origen NVARCHAR(20) NOT NULL,
                OperadorId BIGINT NULL,
                OperadorUsuario NVARCHAR(50) NULL,
                Motivo NVARCHAR(300) NULL,
                NombreSocioHistorico NVARCHAR(100) NOT NULL,
                FechaRegistroUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_Asistencias_FechaRegistroUtc DEFAULT (SYSUTCDATETIME()),
                RequiereRevision BIT NOT NULL
                    CONSTRAINT DF_Asistencias_RequiereRevision DEFAULT (0),
                CONSTRAINT CK_Asistencias_Origen
                    CHECK (Origen IN (N''HUELLA'', N''MANUAL'', N''CONTINGENCIA'')),
                CONSTRAINT CK_Asistencias_ManualConOperador
                    CHECK (
                        Origen = N''HUELLA''
                        OR (
                            OperadorId IS NOT NULL
                            AND OperadorUsuario IS NOT NULL
                            AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
                            AND Motivo IS NOT NULL
                            AND LEN(LTRIM(RTRIM(Motivo))) >= 5
                        )
                    ),
                CONSTRAINT CK_Asistencias_Nombre_NoVacio
                    CHECK (LEN(LTRIM(RTRIM(NombreSocioHistorico))) > 0),
                CONSTRAINT FK_Asistencias_Miembro
                    FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id) ON DELETE SET NULL,
                CONSTRAINT FK_Asistencias_Operador
                    FOREIGN KEY (OperadorId) REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END;

    -- 1b. Bases con una versión previa de la tabla: columna FechaRegistroUtc y CHECKs con origen CONTINGENCIA
    --     Las filas previas conservan su fecha: FechaRegistroUtc se deriva de su FechaUtc (no de la hora de migración).
    IF COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NULL
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias ADD FechaRegistroUtc DATETIME2(3) NULL;';
        EXEC sp_executesql N'UPDATE dbo.Asistencias SET FechaRegistroUtc = FechaUtc WHERE FechaRegistroUtc IS NULL;';
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias ALTER COLUMN FechaRegistroUtc DATETIME2(3) NOT NULL;';
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias ADD CONSTRAINT DF_Asistencias_FechaRegistroUtc DEFAULT (SYSUTCDATETIME()) FOR FechaRegistroUtc;';
    END;

    IF COL_LENGTH(N'dbo.Asistencias', N'RequiereRevision') IS NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias
            ADD RequiereRevision BIT NOT NULL
                CONSTRAINT DF_Asistencias_RequiereRevision DEFAULT (0);
        ';
    END;

    -- Origen debe admitir 'CONTINGENCIA' (12 caracteres): ampliar a NVARCHAR(20) quitando antes los CHECK que dependen de la columna.
    IF COL_LENGTH(N'dbo.Asistencias', N'Origen') IS NOT NULL AND COL_LENGTH(N'dbo.Asistencias', N'Origen') < 40
    BEGIN
        IF OBJECT_ID(N'dbo.CK_Asistencias_Origen', N'C') IS NOT NULL
            EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_Origen;';
        IF OBJECT_ID(N'dbo.CK_Asistencias_ManualConOperador', N'C') IS NOT NULL
            EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_ManualConOperador;';
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias ALTER COLUMN Origen NVARCHAR(20) NOT NULL;';
    END;

    IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_Origen' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias') AND definition NOT LIKE N'%CONTINGENCIA%')
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_Origen;';
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_Origen' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias'))
        AND COL_LENGTH(N'dbo.Asistencias', N'Origen') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias WITH CHECK ADD CONSTRAINT CK_Asistencias_Origen
                CHECK (Origen IN (N''HUELLA'', N''MANUAL'', N''CONTINGENCIA''));
        ';
    END;

    IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_ManualConOperador' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias') AND definition NOT LIKE N'%HUELLA%')
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT CK_Asistencias_ManualConOperador;';
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_ManualConOperador' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias'))
        AND COL_LENGTH(N'dbo.Asistencias', N'Motivo') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias WITH CHECK ADD CONSTRAINT CK_Asistencias_ManualConOperador
                CHECK (
                    Origen = N''HUELLA''
                    OR (
                        OperadorId IS NOT NULL
                        AND OperadorUsuario IS NOT NULL
                        AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
                        AND Motivo IS NOT NULL
                        AND LEN(LTRIM(RTRIM(Motivo))) >= 5
                    )
                );
        ';
    END;

    -- 2. Asegurar FK_Asistencias_Miembro con ON DELETE SET NULL (delete_referential_action = 2)
    DECLARE @DeleteAction TINYINT = NULL;
    SELECT @DeleteAction = fk.delete_referential_action
    FROM sys.foreign_keys AS fk
    WHERE fk.name = N'FK_Asistencias_Miembro'
      AND fk.parent_object_id = OBJECT_ID(N'dbo.Asistencias');

    IF @DeleteAction IS NOT NULL AND @DeleteAction <> 2
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Asistencias DROP CONSTRAINT FK_Asistencias_Miembro;';
        SET @DeleteAction = NULL;
    END;

    IF @DeleteAction IS NULL
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.Asistencias
            WITH CHECK ADD CONSTRAINT FK_Asistencias_Miembro
            FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id) ON DELETE SET NULL;
        ';
    END;

    -- 3. Índices
    IF NOT EXISTS (
        SELECT 1 FROM sys.indexes
        WHERE name = N'IX_Asistencias_IdMiembro_FechaUtc'
          AND object_id = OBJECT_ID(N'dbo.Asistencias')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE INDEX IX_Asistencias_IdMiembro_FechaUtc
                ON dbo.Asistencias (IdMiembro, FechaUtc DESC, id DESC);
        ';
    END;

    IF NOT EXISTS (
        SELECT 1 FROM sys.indexes
        WHERE name = N'IX_Asistencias_FechaHora'
          AND object_id = OBJECT_ID(N'dbo.Asistencias')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE INDEX IX_Asistencias_FechaHora
                ON dbo.Asistencias (FechaHora DESC, id DESC);
        ';
    END;

    -- 3b. Carga de contingencia solo por procedimiento (valida y audita); el trigger rechaza INSERT directos CONTINGENCIA
    EXEC sp_executesql N'CREATE OR ALTER TRIGGER dbo.TR_Asistencias_ContingenciaSoloPorProcedimiento
ON dbo.Asistencias
AFTER INSERT
AS
BEGIN
    -- Las filas CONTINGENCIA solo pueden entrar por dbo.usp_Asistencia_RegistrarContingencia
    -- (EXECUTE AS OWNER => USER_NAME() = dbo). Un INSERT directo del rol de la app se rechaza.
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE Origen = N''CONTINGENCIA'') AND USER_NAME() <> N''dbo''
    BEGIN
        THROW 50099, N''Las entradas CONTINGENCIA solo pueden registrarse mediante dbo.usp_Asistencia_RegistrarContingencia (valida y audita).'', 1;
    END;
END';

    -- Si la 006 ya se aplicó (dbo.SesionesOperador existe), su versión del procedimiento (transacción propia,
    -- operador por sesión y hora local derivada en servidor) se conserva: reejecutar la 004 no la degrada.
    IF OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RegistrarContingencia
    @IdMiembro BIGINT,
    @FechaHora DATETIME2(3),
    @FechaUtc DATETIME2(3),
    @InicioLocal DATETIME2(3),
    @FinLocal DATETIME2(3),
    @InicioUtc DATETIME2(3),
    @FinUtc DATETIME2(3),
    @VentanaSegundos INT,
    @OperadorId BIGINT,
    @Motivo NVARCHAR(300),
    @NombreSocio NVARCHAR(100),
    @Decision NVARCHAR(30),
    @RequiereRevision BIT,
    @AsistenciaId BIGINT OUTPUT,
    @YaRegistrada BIT OUTPUT,
    @FechaHoraExistente DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Única vía para registrar entradas CONTINGENCIA: valida en servidor e inserta la entrada y su auditoría
    -- en la transacción del llamador. El trigger TR_Asistencias_ContingenciaSoloPorProcedimiento rechaza
    -- cualquier INSERT directo de origen CONTINGENCIA hecho por el rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Usuario NVARCHAR(50);
    DECLARE @Rol NVARCHAR(20);
    DECLARE @MotivoLimpio NVARCHAR(300) = LTRIM(RTRIM(@Motivo));

    IF @MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 5
    BEGIN
        THROW 50090, N''La carga de contingencia exige un motivo de al menos 5 caracteres.'', 1;
    END;
    IF @FechaHora IS NULL OR @FechaUtc IS NULL OR @InicioUtc IS NULL OR @FinUtc IS NULL OR @InicioLocal IS NULL OR @FinLocal IS NULL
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

    SELECT @Usuario = usuario, @Rol = rol
    FROM dbo.Operadores
    WHERE id = @OperadorId AND activo = 1;

    IF @Usuario IS NULL OR @Rol <> N''admin''
    BEGIN
        THROW 50097, N''Solo un administrador activo puede cargar la hoja de contingencia.'', 1;
    END;
    IF NOT EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK) WHERE id = @IdMiembro)
    BEGIN
        THROW 50098, N''El socio indicado no existe.'', 1;
    END;

    SET @AsistenciaId = NULL;
    SET @YaRegistrada = 0;
    SET @FechaHoraExistente = NULL;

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
    END
    ELSE
    BEGIN
        INSERT INTO dbo.Asistencias
            (IdMiembro, FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, RequiereRevision)
        VALUES
            (@IdMiembro, @FechaHora, @FechaUtc, N''CONTINGENCIA'', @OperadorId, @Usuario, @MotivoLimpio, @NombreSocio, ISNULL(@RequiereRevision, 0));
        SET @AsistenciaId = CAST(SCOPE_IDENTITY() AS BIGINT);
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
              + N''; Caida='' + CONVERT(NVARCHAR(16), @InicioLocal, 120) + N''..'' + CONVERT(NVARCHAR(16), @FinLocal, 120), 500),
         N''EXITOSO'',
         CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));
END';

    -- 4. Permisos del rol de mínimos privilegios, si ya fue configurado (append-only + EXECUTE del procedimiento)
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT, INSERT ON dbo.Asistencias TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.Asistencias TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Asistencia_RegistrarContingencia TO [rl_GymAppRuntime];
        ';
    END;

    -- 5. Verificar que no se alteraron datos existentes
    DECLARE @MiembrosDespues BIGINT;
    SELECT @MiembrosDespues = COUNT_BIG(*) FROM dbo.Miembros;

    IF @MiembrosAntes <> @MiembrosDespues
    BEGIN
        THROW 50040, N'ERROR: Inconsistencia detectada en conteos tras la migración 004. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 004 aplicada correctamente en [' + @DbName + N'] (dbo.Asistencias lista).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
