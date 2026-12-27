/*
================================================================================
 Gym System - Migración 007: Titularidad de referencias de cobro emitidas
 Archivo: database/migrations/007_anulacion_titularidad.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/007_anulacion_titularidad.sql

 PROPÓSITO:
 - Crea dbo.ReferenciasCobroEmitidas (append-only, UNIQUE en ReferenciaOperacion)
   para vincular cada referencia de cobro pendiente al socio titular en el
   servidor antes del primer intento de cobro.
 - Impide que una anulación enviada con el id de otro socio (o con una
   referencia no vinculada a ese socio) anule la referencia de A, bloquee su
   reintento legítimo o atribuya la anulación al socio equivocado en auditoría.
 - Refuerza la titularidad en el servidor (no solo en la aplicación): clave única
   UX_ReferenciasCobroEmitidas_ReferenciaMiembro (ReferenciaOperacion, IdMiembro) y
   FK_ReferenciaAnulada_Emision (ReferenciaOperacion, IdMiembro) en
   dbo.ReferenciasCobroAnuladas, más CK_ReferenciasCobroAnuladas_IdMiembroAlta
   (IdMiembro obligatorio y > 0).
 - Altas únicamente por procedimiento almacenado WITH EXECUTE AS OWNER:
   dbo.usp_ReferenciaCobro_Emitir y dbo.usp_ReferenciaCobro_Anular validan en el
   servidor socio existente, operador activo y autorizado, inexistencia de pago
   previo (o conflicto de titularidad), emisión del mismo socio y registro atómico
   de auditoría COBRO_ANULAR_REFERENCIA. Para [rl_GymAppRuntime] se aplica
   DENY INSERT, UPDATE, DELETE directo en ambas tablas y GRANT EXECUTE únicamente
   sobre los procedimientos.
 - Anulaciones previas a la 007 (creadas por la 005): se completa su emisión con el
   mismo socio y operador de la anulación (backfill) SOLO cuando la referencia no
   existe ya pagada en dbo.Pagos, evitando atribuir a otro socio una referencia ya
   cobrada. Las filas históricas que no pueden vincularse (sin socio, ya pagadas o
   en conflicto con una emisión de otro socio) quedan exentas creando las
   restricciones WITH NOCHECK (todo INSERT nuevo se valida igual) y se informa el
   conteo.
 - Al reaplicarse retira únicamente las emisiones positivamente contradichas por un pago
   (otro socio en dbo.Pagos o en su único COBRO_PLAN EXITOSO); la falta de prueba o una
   auditoría contradictoria no borra ninguna emisión.
 - Transaccional, idempotente (también sobre una 007 anterior sin procedimientos ni
   restricciones) y conserva intactos los pagos y anulaciones previas.
 (Nota: la migración 006 corresponde a asistencia/sesiones.)
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Membresias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las tablas requeridas (incluyendo dbo.ReferenciasCobroAnuladas de migración 005). Aplica primero las migraciones 001 a 005.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @PagosAntes BIGINT;
DECLARE @TotalPagosAntes DECIMAL(18,2);
DECLARE @AnuladasAntes BIGINT;

SELECT @PagosAntes = COUNT_BIG(*), @TotalPagosAntes = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;
SELECT @AnuladasAntes = COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Registro append-only de titularidad de referencias emitidas antes del intento de cobro
    IF OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.ReferenciasCobroEmitidas
            (
                id BIGINT IDENTITY(1,1) NOT NULL
                    CONSTRAINT PK_ReferenciasCobroEmitidas PRIMARY KEY,
                ReferenciaOperacion NVARCHAR(64) NOT NULL,
                IdMiembro BIGINT NOT NULL,
                OperadorId BIGINT NOT NULL,
                OperadorUsuario NVARCHAR(50) NOT NULL,
                FechaEmisionUtc DATETIME2(0) NOT NULL
                    CONSTRAINT DF_ReferenciasCobroEmitidas_FechaUtc DEFAULT (SYSUTCDATETIME()),
                CONSTRAINT UX_ReferenciasCobroEmitidas_Referencia UNIQUE (ReferenciaOperacion),
                CONSTRAINT CK_ReferenciasCobroEmitidas_Referencia CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),
                CONSTRAINT CK_ReferenciasCobroEmitidas_IdMiembro CHECK (IdMiembro > 0),
                CONSTRAINT CK_ReferenciasCobroEmitidas_Operador CHECK (LEN(LTRIM(RTRIM(OperadorUsuario))) > 0),
                CONSTRAINT FK_ReferenciaEmitida_Operador FOREIGN KEY (OperadorId)
                    REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_ReferenciasCobroEmitidas_IdMiembro'
          AND object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE NONCLUSTERED INDEX IX_ReferenciasCobroEmitidas_IdMiembro
                ON dbo.ReferenciasCobroEmitidas (IdMiembro, FechaEmisionUtc DESC, id DESC);
        ';
    END;

    -- 2. Clave única (referencia + socio) para que las anulaciones referencien la emisión exacta
    IF NOT EXISTS (
        SELECT 1
        FROM sys.key_constraints
        WHERE name = N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro'
          AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas')
    )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.ReferenciasCobroEmitidas
                ADD CONSTRAINT UX_ReferenciasCobroEmitidas_ReferenciaMiembro UNIQUE (ReferenciaOperacion, IdMiembro);
        ';
    END;

    -- 3. Backfill: emisión de las anulaciones creadas por la 005 antes de la 007 (mismo socio y operador).
    --    La referencia ya está anulada definitivamente, así que esta emisión no abre ninguna anulación ni cobro nuevo.
    --    Se excluyen referencias ya pagadas en dbo.Pagos para no atribuir jamás a otro socio una referencia ya cobrada.
    DECLARE @EmisionesCompletadas INT = 0;
    EXEC sp_executesql N'
        INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario, FechaEmisionUtc)
        SELECT a.ReferenciaOperacion, a.IdMiembro, a.OperadorId, a.OperadorUsuario, a.FechaAnulacionUtc
        FROM dbo.ReferenciasCobroAnuladas AS a
        WHERE a.IdMiembro IS NOT NULL
          AND a.IdMiembro > 0
          AND NOT EXISTS (
              SELECT 1 FROM dbo.ReferenciasCobroEmitidas AS e WITH (UPDLOCK, HOLDLOCK)
              WHERE e.ReferenciaOperacion = a.ReferenciaOperacion
          )
          AND NOT EXISTS (
              SELECT 1 FROM dbo.Pagos AS p WITH (UPDLOCK, HOLDLOCK)
              WHERE p.ReferenciaOperacion = a.ReferenciaOperacion
          );
        SET @Filas = @@ROWCOUNT;',
        N'@Filas INT OUTPUT',
        @Filas = @EmisionesCompletadas OUTPUT;

    -- 3b. Antes de cualquier reparación, fallar si alguien desactivó explícitamente las restricciones.
    IF EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND is_disabled = 1)
        OR EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 1)
    BEGIN
        THROW 50071, N'ERROR: FK_ReferenciaAnulada_Emision o CK_ReferenciasCobroAnuladas_IdMiembroAlta está deshabilitada. Reactívala (ALTER TABLE dbo.ReferenciasCobroAnuladas CHECK CONSTRAINT ...) y reintenta.', 1;
    END;

    -- 3c. Forma canónica de la referencia: dbo.Pagos conserva los espacios internos repetidos que admite
    --     CobroReferencia.Normalizar, pero el detalle de auditoría los guarda reducidos a uno. Misma regla que
    --     AuditoriaSanitizador.ColapsarEspacios en Core.
    EXEC sp_executesql N'CREATE OR ALTER FUNCTION dbo.fn_ReferenciaCobro_Canonica (@Referencia NVARCHAR(64))
RETURNS NVARCHAR(128)
AS
BEGIN
    -- Todo espacio Unicode (y los controles habituales) pasa a N'' '' y cada tramo se reduce a uno solo.
    DECLARE @Espacios NVARCHAR(40) =
            NCHAR(0x0009) + NCHAR(0x000A) + NCHAR(0x000B) + NCHAR(0x000C) + NCHAR(0x000D) + NCHAR(0x0001)
            + NCHAR(0x0085) + NCHAR(0x00A0) + NCHAR(0x1680) + NCHAR(0x2000) + NCHAR(0x2001) + NCHAR(0x2002)
            + NCHAR(0x2003) + NCHAR(0x2004) + NCHAR(0x2005) + NCHAR(0x2006) + NCHAR(0x2007) + NCHAR(0x2008)
            + NCHAR(0x2009) + NCHAR(0x200A) + NCHAR(0x2028) + NCHAR(0x2029) + NCHAR(0x202F) + NCHAR(0x205F)
            + NCHAR(0x3000);
    DECLARE @Marca NCHAR(1) = NCHAR(0x0001);
    DECLARE @Texto NVARCHAR(200) = TRANSLATE(
        @Referencia COLLATE Latin1_General_100_BIN2,
        @Espacios,
        REPLICATE(N'' '', DATALENGTH(@Espacios) / 2));

    SET @Texto = REPLACE(@Texto COLLATE Latin1_General_100_BIN2, N'' '', N'' '' + @Marca);
    SET @Texto = REPLACE(@Texto COLLATE Latin1_General_100_BIN2, @Marca + N'' '', N'''');
    SET @Texto = REPLACE(@Texto COLLATE Latin1_General_100_BIN2, @Marca, N'''');
    RETURN LTRIM(RTRIM(@Texto));
END';

    -- 3d. Reparación al reaplicar la 007 sobre una versión anterior (#69 punto 2): retirar solo las emisiones
    --     POSITIVAMENTE contradichas por un pago existente en dbo.Pagos:
    --     - el pago conserva su socio y es otro, o
    --     - el pago es huérfano (IdMiembro NULL tras la baja) y su único COBRO_PLAN EXITOSO nombra a otro socio
    --       con la misma referencia.
    --     Que falte auditoría, que haya eventos ERROR/DENEGADO o varios EXITOSO no demuestra otro titular: la
    --     emisión se conserva junto con el vínculo de su anulación (los procedimientos ya fallan cerrado en esos casos).
    DECLARE @EmisionesReparadas INT = 0;
    IF OBJECT_ID(N'tempdb..#EmisionesContradichas', N'U') IS NOT NULL
        DROP TABLE #EmisionesContradichas;
    CREATE TABLE #EmisionesContradichas (id BIGINT NOT NULL PRIMARY KEY);

    EXEC sp_executesql N'
        INSERT INTO #EmisionesContradichas (id)
        SELECT e.id
        FROM dbo.ReferenciasCobroEmitidas AS e WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN dbo.Pagos AS p WITH (UPDLOCK, HOLDLOCK)
            ON p.ReferenciaOperacion = e.ReferenciaOperacion
        WHERE p.IdMiembro <> e.IdMiembro
           OR (
               p.IdMiembro IS NULL
               AND (SELECT COUNT_BIG(*)
                    FROM dbo.AuditoriaOperaciones AS au
                    WHERE au.operacion = N''COBRO_PLAN''
                      AND au.entidad = N''Pago''
                      AND au.entidadId = p.id
                      AND au.resultado = N''EXITOSO'') = 1
               AND EXISTS (
                   SELECT 1
                   FROM dbo.AuditoriaOperaciones AS au
                   WHERE au.operacion = N''COBRO_PLAN''
                     AND au.entidad = N''Pago''
                     AND au.entidadId = p.id
                     AND au.resultado = N''EXITOSO''
                     AND au.detalle LIKE N''SocioId=[1-9]%;%''
                     AND au.detalle NOT LIKE N''SocioId='' + CAST(e.IdMiembro AS NVARCHAR(20)) + N'';%''
                     AND CHARINDEX(
                             N''; Ref='' + dbo.fn_ReferenciaCobro_Canonica(p.ReferenciaOperacion) + N'';'' COLLATE Latin1_General_100_BIN2,
                             au.detalle + N'';'') > 0
               )
           );';

    IF EXISTS (SELECT 1 FROM #EmisionesContradichas)
    BEGIN
        IF EXISTS (
            SELECT 1
            FROM sys.foreign_keys
            WHERE name = N'FK_ReferenciaAnulada_Emision'
              AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas')
        )
        BEGIN
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas DROP CONSTRAINT FK_ReferenciaAnulada_Emision;';
        END;

        EXEC sp_executesql N'
            DELETE e
            FROM dbo.ReferenciasCobroEmitidas AS e
            INNER JOIN #EmisionesContradichas AS c ON c.id = e.id;
            SET @Filas = @@ROWCOUNT;',
            N'@Filas INT OUTPUT',
            @Filas = @EmisionesReparadas OUTPUT;
    END;

    DROP TABLE #EmisionesContradichas;

    -- 4. Restricciones en servidor sobre dbo.ReferenciasCobroAnuladas: socio obligatorio y vínculo con su emisión.
    --    Las filas históricas que no pueden vincularse (IdMiembro NULL, referencia ya pagada o emisión de otro socio)
    --    quedan exentas creando la restricción WITH NOCHECK; cualquier INSERT nuevo se valida igualmente (error 547).
    DECLARE @AnuladasSinSocio INT;
    DECLARE @AnuladasSinEmision INT;
    DECLARE @AnuladasYaPagadas INT;
    EXEC sp_executesql N'
        SELECT @SinSocio = COUNT(*) FROM dbo.ReferenciasCobroAnuladas WHERE IdMiembro IS NULL OR IdMiembro <= 0;
        SELECT @YaPagadas = COUNT(*)
        FROM dbo.ReferenciasCobroAnuladas AS a
        WHERE EXISTS (
            SELECT 1 FROM dbo.Pagos AS p
            WHERE p.ReferenciaOperacion = a.ReferenciaOperacion
        );
        SELECT @SinEmision = COUNT(*)
        FROM dbo.ReferenciasCobroAnuladas AS a
        WHERE a.IdMiembro IS NOT NULL
          AND NOT EXISTS (
              SELECT 1 FROM dbo.ReferenciasCobroEmitidas AS e
              WHERE e.ReferenciaOperacion = a.ReferenciaOperacion AND e.IdMiembro = a.IdMiembro
          );',
        N'@SinSocio INT OUTPUT, @SinEmision INT OUTPUT, @YaPagadas INT OUTPUT',
        @SinSocio = @AnuladasSinSocio OUTPUT,
        @SinEmision = @AnuladasSinEmision OUTPUT,
        @YaPagadas = @AnuladasYaPagadas OUTPUT;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta'
          AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas')
    )
    BEGIN
        IF @AnuladasSinSocio = 0
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH CHECK
                ADD CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta CHECK (IdMiembro IS NOT NULL AND IdMiembro > 0);';
        ELSE
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH NOCHECK
                ADD CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta CHECK (IdMiembro IS NOT NULL AND IdMiembro > 0);';
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.foreign_keys
        WHERE name = N'FK_ReferenciaAnulada_Emision'
          AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas')
    )
    BEGIN
        IF @AnuladasSinEmision = 0
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH CHECK
                ADD CONSTRAINT FK_ReferenciaAnulada_Emision FOREIGN KEY (ReferenciaOperacion, IdMiembro)
                    REFERENCES dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro)
                    ON DELETE NO ACTION ON UPDATE NO ACTION;';
        ELSE
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH NOCHECK
                ADD CONSTRAINT FK_ReferenciaAnulada_Emision FOREIGN KEY (ReferenciaOperacion, IdMiembro)
                    REFERENCES dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro)
                    ON DELETE NO ACTION ON UPDATE NO ACTION;';
    END;

    -- Una restricción deshabilitada no protege: fallar si alguien la desactivó (NOCHECK CONSTRAINT)
    IF EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND is_disabled = 1)
        OR EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 1)
    BEGIN
        THROW 50071, N'ERROR: FK_ReferenciaAnulada_Emision o CK_ReferenciasCobroAnuladas_IdMiembroAlta está deshabilitada. Reactívala (ALTER TABLE dbo.ReferenciasCobroAnuladas CHECK CONSTRAINT ...) y reintenta.', 1;
    END;

    -- 5. Procedimientos almacenados con validación en servidor (únicas vías de alta para rl_GymAppRuntime)
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_ReferenciaCobro_Emitir
    @ReferenciaOperacion NVARCHAR(64),
    @IdMiembro BIGINT,
    @OperadorId BIGINT,
    @OperadorUsuario NVARCHAR(50),
    @ExigirSocioExistente BIT = 1,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    IF @Ref IS NULL OR LEN(@Ref) = 0
    BEGIN
        THROW 50072, N''La referencia de operación es obligatoria.'', 1;
    END;

    IF @IdMiembro IS NULL OR @IdMiembro <= 0
    BEGIN
        THROW 50072, N''El identificador del socio debe ser mayor a cero.'', 1;
    END;

    DECLARE @OpUsuarioSolicitado NVARCHAR(50) = LOWER(LTRIM(RTRIM(@OperadorUsuario)));
    DECLARE @OpUsuarioReal NVARCHAR(50) = NULL;
    DECLARE @OpRol NVARCHAR(20) = NULL;
    DECLARE @OpActivo BIT = NULL;

    SELECT @OpUsuarioReal = usuario, @OpRol = rol, @OpActivo = activo
    FROM dbo.Operadores
    WHERE id = @OperadorId;

    IF @OpUsuarioReal IS NULL
        OR @OpActivo <> 1
        OR @OpRol NOT IN (N''admin'', N''recepcion'')
        OR @OpUsuarioSolicitado IS NULL
        OR LEN(@OpUsuarioSolicitado) = 0
        OR LOWER(@OpUsuarioReal) <> @OpUsuarioSolicitado
    BEGIN
        THROW 50073, N''Operador no válido o inactivo para registrar referencias de cobro.'', 1;
    END;

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_RefCobroEmitir;

    BEGIN TRY
        -- Orden consistente de bloqueos (Miembros -> Pagos -> ReferenciasCobroAnuladas -> ReferenciasCobroEmitidas)
        DECLARE @MiembroExiste BIT = 0;
        IF EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro)
            SET @MiembroExiste = 1;

        DECLARE @PagoId BIGINT = NULL;
        DECLARE @PagoMiembroId BIGINT = NULL;
        DECLARE @PagoRef NVARCHAR(64) = NULL;
        SELECT TOP (1) @PagoId = id, @PagoMiembroId = IdMiembro, @PagoRef = ReferenciaOperacion
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @PagoId IS NOT NULL
        BEGIN
            IF @PagoMiembroId IS NOT NULL
            BEGIN
                IF @PagoMiembroId <> @IdMiembro
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio.'', 1;
                END;
            END
            ELSE
            BEGIN
                IF @MiembroExiste = 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio.'', 1;
                END;

                DECLARE @PatronSocioPago NVARCHAR(60) = N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20)) + N'';%'';
                DECLARE @SegmentoRefPago NVARCHAR(140) = N''; Ref='' + dbo.fn_ReferenciaCobro_Canonica(@PagoRef) + N'';'';
                DECLARE @TotalAuditPago BIGINT = 0;
                DECLARE @CoincidenAuditPago BIGINT = 0;
                SELECT
                    @TotalAuditPago = COUNT_BIG(*),
                    @CoincidenAuditPago = ISNULL(SUM(CASE
                        WHEN resultado = N''EXITOSO''
                         AND detalle LIKE @PatronSocioPago
                         AND CHARINDEX(@SegmentoRefPago COLLATE Latin1_General_100_BIN2, detalle + N'';'') > 0
                        THEN CAST(1 AS BIGINT)
                        ELSE CAST(0 AS BIGINT)
                    END), 0)
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N''COBRO_PLAN''
                  AND entidad = N''Pago''
                  AND entidadId = @PagoId;

                IF @TotalAuditPago <> 1 OR @CoincidenAuditPago <> 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio.'', 1;
                END;
            END;

            SET @Estado = N''YA_PAGADA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        DECLARE @AnulId BIGINT = NULL;
        DECLARE @AnulMiembroId BIGINT = NULL;
        SELECT TOP (1) @AnulId = id, @AnulMiembroId = IdMiembro
        FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @AnulId IS NOT NULL
        BEGIN
            IF @AnulMiembroId IS NULL OR @AnulMiembroId <> @IdMiembro
            BEGIN
                THROW 50076, N''La referencia de operación fue anulada para otro socio.'', 1;
            END;

            SET @Estado = N''YA_ANULADA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        DECLARE @EmitidoMiembroId BIGINT = NULL;
        SELECT TOP (1) @EmitidoMiembroId = IdMiembro
        FROM dbo.ReferenciasCobroEmitidas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @EmitidoMiembroId IS NOT NULL
        BEGIN
            IF @EmitidoMiembroId <> @IdMiembro
            BEGIN
                THROW 50075, N''La referencia de operación pertenece a otro socio.'', 1;
            END;

            SET @Estado = N''YA_EMITIDA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        IF @MiembroExiste = 0
        BEGIN
            IF ISNULL(@ExigirSocioExistente, 1) = 1
            BEGIN
                THROW 50074, N''No se encontró el socio indicado para registrar la referencia de cobro.'', 1;
            END;

            SET @Estado = N''SOCIO_NO_EXISTE'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
        VALUES (@Ref, @IdMiembro, @OperadorId, @OpUsuarioReal);

        SET @Estado = N''EMITIDA'';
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
            ROLLBACK TRANSACTION sp_RefCobroEmitir;
        END;
        SET @Estado = NULL;
        THROW;
    END CATCH;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_ReferenciaCobro_Anular
    @ReferenciaOperacion NVARCHAR(64),
    @IdMiembro BIGINT,
    @Motivo NVARCHAR(250),
    @OperadorId BIGINT,
    @OperadorUsuario NVARCHAR(50),
    @IdAnulacion BIGINT = NULL OUTPUT,
    @Estado NVARCHAR(30) = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @IdAnulacion = NULL;
    SET @Estado = NULL;

    DECLARE @Ref NVARCHAR(64) = LTRIM(RTRIM(@ReferenciaOperacion));
    IF @Ref IS NULL OR LEN(@Ref) = 0
    BEGIN
        THROW 50072, N''La referencia de operación es obligatoria.'', 1;
    END;

    IF @IdMiembro IS NULL OR @IdMiembro <= 0
    BEGIN
        THROW 50072, N''El identificador del socio debe ser mayor a cero.'', 1;
    END;

    DECLARE @MotivoLimpio NVARCHAR(250) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(ISNULL(@Motivo, N''''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), NCHAR(9), N'' '')));
    IF LEN(@MotivoLimpio) < 3
    BEGIN
        THROW 50072, N''Indica el motivo de la anulación (mínimo 3 caracteres).'', 1;
    END;

    DECLARE @OpUsuarioSolicitado NVARCHAR(50) = LOWER(LTRIM(RTRIM(@OperadorUsuario)));
    DECLARE @OpUsuarioReal NVARCHAR(50) = NULL;
    DECLARE @OpRol NVARCHAR(20) = NULL;
    DECLARE @OpActivo BIT = NULL;

    SELECT @OpUsuarioReal = usuario, @OpRol = rol, @OpActivo = activo
    FROM dbo.Operadores
    WHERE id = @OperadorId;

    IF @OpUsuarioReal IS NULL
        OR @OpActivo <> 1
        OR @OpRol NOT IN (N''admin'', N''recepcion'')
        OR @OpUsuarioSolicitado IS NULL
        OR LEN(@OpUsuarioSolicitado) = 0
        OR LOWER(@OpUsuarioReal) <> @OpUsuarioSolicitado
    BEGIN
        THROW 50073, N''Operador no válido o inactivo para anular referencias de cobro.'', 1;
    END;

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_RefCobroAnular;

    BEGIN TRY
        -- 1. Serializar con cualquier cobro del mismo socio
        DECLARE @MiembroExiste BIT = 0;
        IF EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro)
            SET @MiembroExiste = 1;

        -- 2. Nunca anular una referencia ya pagada (lectura bloqueante válida bajo RCSI)
        DECLARE @PagoId BIGINT = NULL;
        DECLARE @PagoMiembroId BIGINT = NULL;
        DECLARE @PagoRef NVARCHAR(64) = NULL;
        SELECT TOP (1) @PagoId = id, @PagoMiembroId = IdMiembro, @PagoRef = ReferenciaOperacion
        FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @PagoId IS NOT NULL
        BEGIN
            IF @PagoMiembroId IS NOT NULL
            BEGIN
                IF @PagoMiembroId <> @IdMiembro
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.'', 1;
                END;
            END
            ELSE
            BEGIN
                IF @MiembroExiste = 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.'', 1;
                END;

                DECLARE @PatronSocioPago NVARCHAR(60) = N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20)) + N'';%'';
                DECLARE @SegmentoRefPago NVARCHAR(140) = N''; Ref='' + dbo.fn_ReferenciaCobro_Canonica(@PagoRef) + N'';'';
                DECLARE @TotalAuditPago BIGINT = 0;
                DECLARE @CoincidenAuditPago BIGINT = 0;
                SELECT
                    @TotalAuditPago = COUNT_BIG(*),
                    @CoincidenAuditPago = ISNULL(SUM(CASE
                        WHEN resultado = N''EXITOSO''
                         AND detalle LIKE @PatronSocioPago
                         AND CHARINDEX(@SegmentoRefPago COLLATE Latin1_General_100_BIN2, detalle + N'';'') > 0
                        THEN CAST(1 AS BIGINT)
                        ELSE CAST(0 AS BIGINT)
                    END), 0)
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N''COBRO_PLAN''
                  AND entidad = N''Pago''
                  AND entidadId = @PagoId;

                IF @TotalAuditPago <> 1 OR @CoincidenAuditPago <> 1
                BEGIN
                    THROW 50075, N''La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.'', 1;
                END;
            END;

            SET @Estado = N''YA_REGISTRADO'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        -- 3. ¿Ya anulada? (idempotente solo para el mismo socio)
        DECLARE @IdAnulPrev BIGINT = NULL;
        DECLARE @SocioAnulPrev BIGINT = NULL;
        SELECT TOP (1) @IdAnulPrev = id, @SocioAnulPrev = IdMiembro
        FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @IdAnulPrev IS NOT NULL
        BEGIN
            IF @SocioAnulPrev IS NULL OR @SocioAnulPrev <> @IdMiembro
            BEGIN
                THROW 50076, N''La referencia de operación fue anulada para otro socio.'', 1;
            END;

            SET @IdAnulacion = @IdAnulPrev;
            SET @Estado = N''YA_ANULADA'';
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        -- 4. Titularidad en servidor: exigir emisión previa vinculada exactamente a este socio
        DECLARE @SocioEmitido BIGINT = NULL;
        SELECT TOP (1) @SocioEmitido = IdMiembro
        FROM dbo.ReferenciasCobroEmitidas WITH (UPDLOCK, HOLDLOCK)
        WHERE ReferenciaOperacion = @Ref;

        IF @SocioEmitido IS NULL
        BEGIN
            THROW 50077, N''La referencia de operación no está vinculada a este socio en el servidor y no puede anularse.'', 1;
        END;

        IF @SocioEmitido <> @IdMiembro
        BEGIN
            THROW 50075, N''La referencia de operación pertenece a otro socio; no se anuló.'', 1;
        END;

        -- 5. Registrar anulación y auditoría COBRO_ANULAR_REFERENCIA en la misma transacción
        INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
        VALUES (@Ref, @IdMiembro, @MotivoLimpio, @OperadorId, @OpUsuarioReal);

        SET @IdAnulacion = CAST(SCOPE_IDENTITY() AS BIGINT);

        DECLARE @AhoraUtc DATETIME2(0) = CAST(SYSUTCDATETIME() AS DATETIME2(0));
        DECLARE @Detalle NVARCHAR(500) = LEFT(N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20)) + N''; Ref='' + @Ref, 500);
        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (@AhoraUtc, @OperadorId, @OpUsuarioReal, @OpRol, N''COBRO'', N''COBRO_ANULAR_REFERENCIA'', N''ReferenciaCobro'', @IdAnulacion,
             @MotivoLimpio, @Detalle, N''EXITOSO'',
             CAST(YEAR(@AhoraUtc) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraUtc) AS NCHAR(1)));

        SET @Estado = N''ANULADA'';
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
            ROLLBACK TRANSACTION sp_RefCobroAnular;
        END;
        SET @IdAnulacion = NULL;
        SET @Estado = NULL;
        THROW;
    END CATCH;
END';

    -- 6. Si el rol de mínimos privilegios ya existe, denegar INSERT/UPDATE/DELETE directos en
    --    dbo.ReferenciasCobroEmitidas y dbo.ReferenciasCobroAnuladas (altas solo por procedimiento)
    --    y reafirmar permisos append-only en dbo.Pagos.
    IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];
            REVOKE INSERT ON dbo.ReferenciasCobroEmitidas FROM [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];

            GRANT SELECT ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            REVOKE INSERT ON dbo.ReferenciasCobroAnuladas FROM [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];

            GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Emitir TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Anular TO [rl_GymAppRuntime];

            GRANT SELECT, INSERT ON dbo.Pagos TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.Pagos TO [rl_GymAppRuntime];
        ';
    END;

    -- 7. Verificar conservación exacta de pagos y anulaciones previas
    DECLARE @PagosDespues BIGINT;
    DECLARE @TotalPagosDespues DECIMAL(18,2);
    DECLARE @AnuladasDespues BIGINT;

    SELECT @PagosDespues = COUNT_BIG(*), @TotalPagosDespues = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;
    SELECT @AnuladasDespues = COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;

    IF @PagosAntes <> @PagosDespues
        OR @TotalPagosAntes <> @TotalPagosDespues
        OR @AnuladasAntes <> @AnuladasDespues
    BEGIN
        THROW 50070, N'ERROR: Inconsistencia detectada en conteos o totales tras la migración 007. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 007 (titularidad de referencias de cobro emitidas y procedimientos validados) aplicada correctamente en [' + @DbName + N'].';
    PRINT N'     Pagos=' + CAST(@PagosDespues AS NVARCHAR(20))
        + N', TotalPagos=' + CAST(@TotalPagosDespues AS NVARCHAR(30))
        + N', Anuladas=' + CAST(@AnuladasDespues AS NVARCHAR(20))
        + N', EmisionesCompletadas=' + CAST(@EmisionesCompletadas AS NVARCHAR(20))
        + N', EmisionesReparadas=' + CAST(@EmisionesReparadas AS NVARCHAR(20));
    IF @AnuladasSinSocio > 0 OR @AnuladasSinEmision > 0 OR @AnuladasYaPagadas > 0
        PRINT N'AVISO: anulaciones históricas sin vínculo con su emisión (exentas, WITH NOCHECK): SinSocio='
            + CAST(@AnuladasSinSocio AS NVARCHAR(20))
            + N', SinEmisionCoincidente=' + CAST(@AnuladasSinEmision AS NVARCHAR(20))
            + N', YaPagadas=' + CAST(@AnuladasYaPagadas AS NVARCHAR(20))
            + N'. Toda anulación nueva entra únicamente por dbo.usp_ReferenciaCobro_Anular y se valida contra su emisión.';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
