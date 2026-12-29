# Cuentas de Operador, Permisos y Auditoría

Este documento detalla el modelo de identidad, control de acceso en capa Core, alta inicial del primer administrador, endurecimiento SQL de mínimos privilegios, riesgo residual documentado, bloqueo por inactividad y política de retención trimestral de auditoría del Sistema de Gimnasio.

---

## 1. Roles y Matriz de Permisos

Las restricciones se aplican directamente en `Gym_System.Core` mediante `Autorizacion.Exigir(PermisoOperacion, ...)` —no solo ocultando botones en la interfaz— y fallan de forma cerrada cuando no existe sesión autenticada, cuando la sesión venció por inactividad o cuando el rol/estado del operador fue revocado en la base de datos.

| Operación | Permiso Core | `recepcion` | `admin` |
| :--- | :--- | :---: | :---: |
| Consultar planes activos para cobro | `VerPlanesActivos` | Sí | Sí |
| Cobrar plan de membresía (`RegistrarPago`, `RegistrarPagoHistorial`, `PrepararResumenCobro` y consulta/reimpresión de comprobantes internos) | `CobrarPlan` | Sí | Sí |
| Cobrar visita / ver visitas | `CobrarVisita`, `VerVisitas` | Sí | Sí |
| Cobrar un plan o una visita con una fecha distinta a la de hoy; terminar un cobro pendiente con su fecha original no lo necesita ([COMPROBANTES.md](COMPROBANTES.md)) | `CobrarFechaDistinta` | No | Sí |
| Consultar, dar de alta y editar socios; registrar, reemplazar o quitar la huella de un socio existente (`HuellaMiembro_conexion.Guardar` y `Quitar`; ver [DATOS_BIOMETRICOS.md](DATOS_BIOMETRICOS.md)) | `VerSocios`, `AltaSocio`, `EditarSocio` | Sí | Sí |
| Operar acceso y registrar excepciones con motivo | `OperarAcceso`, `RegistrarExcepcionAcceso` | Sí | Sí |
| Eliminar socios (`EliminarUsuario`); se rechaza si hay un cobro sin resolver o registros sin nombre guardado ([CONFIGURACION.md](CONFIGURACION.md)) | `EliminarSocio` | No | Sí |
| Ver reportes de ingresos, tablero e historial financiero por socio (`Pagos_conexion`, `ObtenerPagosPorMiembro`) | `VerReportesIngresos` | No | Sí |
| Ver catálogo completo y crear/editar/retirar planes | `VerCatalogoPlanes`, `CrearPlan`, `EditarPlan`, `RetirarPlan` | No | Sí |
| Administrar usuarios, roles y restablecer contraseñas | `GestionarOperadores` | No | Sí |
| Consultar auditoría y archivar trimestres | `VerAuditoria`, `ArchivarAuditoria` | No | Sí |
| Abrir Configuración, cambiar el plazo de limpieza y exportar CSV ([CONFIGURACION.md](CONFIGURACION.md)) | `ConfigurarSistema`, `ExportarDatos` | No | Sí |
| Vender productos y consultar el historial de ventas y sus comprobantes ([VENTAS.md](VENTAS.md)) | `VenderProductos`, `VerVentas` | Sí | Sí |
| Crear, editar, retirar y reactivar categorías y productos; cancelar ventas ([VENTAS.md](VENTAS.md)) | `GestionarProductos`, `CancelarVenta` | No | Sí |

---

## 2. Esquema y Migración de Base de Datos

- **Instalación nueva:** Ejecutar [database/SistemaGimnasio.sql](../database/SistemaGimnasio.sql), que incluye `dbo.Operadores`, `dbo.AuditoriaOperaciones`, `dbo.AuditoriaArchivoTrimestral` y `dbo.ExcepcionesAcceso` (`FK_ExcepcionesAcceso_Miembro` con `ON DELETE SET NULL`).
- **Actualización de base existente:** Aplicar la migración idempotente y atómica [database/migrations/002_operadores_auditoria.sql](../database/migrations/002_operadores_auditoria.sql) después de [database/migrations/001_retiro_planes.sql](../database/migrations/001_retiro_planes.sql):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/002_operadores_auditoria.sql"
```

*(Use `-C` solo en instancia local con ODBC Driver 18 y certificado autofirmado; ver [OPERATIONS.md](OPERATIONS.md), sección 2.1).*

Si la aplicación intenta iniciar sesión contra una base sin la migración 002, muestra un aviso explícito indicando la aplicación de `database/migrations/002_operadores_auditoria.sql` y `scripts/Initialize-FirstAdmin.ps1`.

---

## 3. Alta del Primer Administrador (Sin Contraseña por Defecto en Git)

El repositorio **no** incluye cuentas administrativas ni credenciales preconfiguradas. Como el rol de la aplicación `[rl_GymAppRuntime]` tiene `DENY INSERT/UPDATE/DELETE` directos sobre `dbo.Operadores` y el alta desde la aplicación exige una sesión activa de administrador en el servidor (migración `006`), **el alta del primer administrador es una tarea exclusiva del DBA** (conectado con permisos `dbo`/`sysadmin`, no con el login de runtime) mediante el script interactivo [scripts/Initialize-FirstAdmin.ps1](../scripts/Initialize-FirstAdmin.ps1):

```powershell
# Simulación sin cambios en SQL Server
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Initialize-FirstAdmin.ps1 `
    -ServerInstance ".\SQLEXPRESS01" `
    -DatabaseName "SistemaGimnasio" `
    -Usuario "admin" `
    -NombreCompleto "Responsable del Gimnasio" `
    -WhatIf

# Alta interactiva real (solicita la contraseña de forma oculta con Read-Host -AsSecureString)
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Initialize-FirstAdmin.ps1 `
    -ServerInstance ".\SQLEXPRESS01" `
    -DatabaseName "SistemaGimnasio" `
    -Usuario "admin" `
    -NombreCompleto "Responsable del Gimnasio"
```

Reglas criptográficas y de arranque inicial:
- La credencial se captura únicamente de forma interactiva y oculta (`Read-Host -AsSecureString`).
- Se deriva en memoria con **PBKDF2-HMAC-SHA256** (`600,000` iteraciones conforme a OWASP, sal criptográfica aleatoria de 32 bytes) y solo se persisten el hash y la sal en `dbo.Operadores`.
- El inicio de sesión ejecuta derivación constante incluso ante usuarios inexistentes/inactivos, aplica límite progresivo anti fuerza bruta tras intentos fallidos consecutivos y **nunca** persiste el texto libre tecleado en el campo de usuario cuando la cuenta no existe (evitando registrar una contraseña pegada por error).
- El script falla de forma cerrada si ya existe un administrador activo (salvo uso explícito de `-AllowAdditionalAdmin` en recuperación autorizada).

---

## 4. Login SQL Dedicado con Mínimos Privilegios y Riesgo Residual

### 4.1. Endurecimiento de SQL Server (Recomendado para Producción)

Para impedir que la cuenta Windows del operador de recepción acceda directamente a tablas sensibles (`dbo.Operadores`, `dbo.AuditoriaOperaciones`) mediante SSMS u otras herramientas SQL:

1. **No otorgar** a la cuenta Windows del personal de recepción login directo a SQL Server ni membresía en `db_datareader`/`db_datawriter` en producción.
2. Crear un **login SQL dedicado exclusivamente a la aplicación** (p. ej. `GymAppRuntimeUser`, con contraseña robusta generada fuera de Git) y aplicar [scripts/Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C `
    -v AppSqlUser="GymAppRuntimeUser" `
    -i "scripts/Configure-SqlLeastPrivilege.sql"
```

Privilegios efectivos del rol `[rl_GymAppRuntime]`:
- `dbo.AuditoriaOperaciones`: **solo `SELECT, INSERT`** (`DENY UPDATE, DELETE`).
- `dbo.AuditoriaArchivoTrimestral`: **solo `SELECT, INSERT`** (`DENY UPDATE, DELETE`).
- `dbo.Pagos`, `dbo.Visitas`, `dbo.ExcepcionesAcceso`: **solo `SELECT, INSERT`** (`DENY UPDATE, DELETE`).
- `dbo.Membresias`: **solo `SELECT, INSERT, UPDATE`** (`DENY DELETE`).
- `dbo.Operadores`: **`DENY SELECT` sobre toda la tabla** (credenciales, usuarios, roles y estados) y **`DENY INSERT, UPDATE, DELETE` directos**; la lectura de cuentas pasa por `usp_Operador_ObtenerPorId` / `usp_Operador_Listar` con token (propia cuenta o admin) y `usp_Operador_HayRegistrados`. La obtención de sal no permite enumerar cuentas (sal falsa HMAC para inexistentes) y `usp_SesionOperador_Abrir` limita a 10 fallos por usuario en 15 min (50079). `dbo.SecretosServidor` e `dbo.IntentosLoginFallidos`: sin acceso directo. El login, obtención de sal, alta, edición de rol/estado, restablecimiento y cambio propio de contraseña se ejecutan mediante procedimientos `WITH EXECUTE AS OWNER` de la migración `006` (`usp_Operador_ObtenerParametrosClave`, `usp_SesionOperador_Abrir/Renovar/Cerrar/CerrarPorHash`, `usp_Operador_Crear`, `usp_Operador_ActualizarPerfil`, `usp_Operador_RestablecerClave`, `usp_Operador_CambiarClavePropia`). La migración `008` valida la sesión dentro de la transacción que escribe (`usp_SesionOperador_ValidarEnTransaccion`, con `DENY EXECUTE` para el rol) y guarda la cuenta real de los inicios de sesión rechazados en `dbo.AuditoriaLoginRechazado` (sin acceso para el rol); en `dbo.AuditoriaOperaciones` el rechazo es idéntico exista o no la cuenta.
- `dbo.SesionesOperador`: **`DENY SELECT, INSERT, UPDATE, DELETE`** (acceso exclusivo por procedimientos de sesión con expiración deslizante de 12 min: bloqueo local de 10 min + renovación cada 2 min). Las operaciones privilegiadas rechazan (50078) sesiones con cambio de clave pendiente.
- `dbo.ReferenciasCobroEmitidas` y `dbo.ReferenciasCobroAnuladas`: solo `SELECT` directo (`DENY INSERT, UPDATE, DELETE`). Las altas pasan por `usp_ReferenciaCobro_Emitir` y `usp_ReferenciaCobro_Anular` (migración `010`), que exigen el token de una sesión vigente y toman de él el operador; no aceptan un operador declarado. El trigger de base `TR_GymReferenciasCobro_ExigirSesion` impide reinstalar una versión que no lo exija.
- `dbo.Miembros`: `SELECT, INSERT, UPDATE, DELETE` (borrado controlado en Core solo para `admin`).
- `dbo.VersionHuellas` (migración `011`): solo `SELECT` (`DENY INSERT, UPDATE, DELETE`); la actualiza el trigger `TR_Miembros_VersionHuellas`.
- Base de datos: `DENY ALTER, ALTER ANY SCHEMA, ALTER ANY USER, ALTER ANY ROLE, CREATE TABLE, CREATE VIEW, CREATE PROCEDURE, CREATE FUNCTION, TAKE OWNERSHIP` (sin `DENY CONTROL` ni `DENY CONNECT` a nivel de base, y con revocación automática de `db_owner`, `db_ddladmin`, `db_securityadmin`, `db_datareader` y `db_datawriter`).

3. Proteger la cadena de conexión en `Sistema_Gimnasio.exe.config` y `BiometricApp.exe.config` mediante cifrado DPAPI/RSA (`aspnet_regiis -pef "connectionStrings"`) y permisos NTFS restrictivos (cuenta estándar de recepción sin privilegios de Administrador de Windows). En despliegues en red, configurar `Encrypt=True;TrustServerCertificate=False` con certificado del servidor (`Docs/DEPLOYMENT.md §5`); la aplicación rechaza conexiones de red sin cifrado TLS verificado.

### 4.2. Riesgo Residual Documentado (Arquitectura Cliente de Escritorio)

Dado que el sistema opera como aplicación de escritorio WPF (.NET Framework 4.8) conectada directamente por ADO.NET a SQL Server (sin servidor API intermedio):

- **Aislamiento de proceso local:** La aplicación comparte el equipo con el operador en turno y posee el login SQL dedicado `rl_GymAppRuntime`. Un usuario con privilegios de **Administrador local de Windows** (o acceso físico irrestricto al equipo/SQL local) podría depurar el proceso en memoria o descifrar la cadena local y ejecutar consultas SQL permitidas al login de la app.
- **Límite anti fuerza bruta:** `ControlIntentosLogin` aplica bloqueo progresivo (3 fallos → 5 s, 5 fallos → 30 s, 8+ fallos → 5 min) en la memoria del proceso local y, con la migración 006, el servidor persiste los fallos por HMAC del usuario (`dbo.IntentosLoginFallidos`) y pausa el usuario tras 10 fallos en 15 min en todos los puestos y reinicios (50079). Riesgo aceptado: alguien con acceso al login SQL puede pausar 15 min una cuenta concreta; el costo de PBKDF2-HMAC-SHA256 con 600,000 iteraciones sigue siendo el freno base.
- **Referencias pendientes de cobro en memoria del proceso (reinicio de la aplicación):** `RegistroReferenciasCobroPendientes.Aplicacion` conserva en memoria la referencia GUID pendiente por clave `(socio, plan, importe, fecha)` entre cierres y reaperturas de `PagoButWindow` (incluido el cierre automático por bloqueo por inactividad). Al reabrir, `PagoButWindow` localiza cualquier referencia pendiente **del socio** (sin depender de plan, importe ni fecha), restaura su plan y fecha y consulta siempre `VerificarPagoPendiente` antes de permitir un cobro nuevo. Un pago cuyo socio fue dado de baja (`IdMiembro` NULL) sólo se devuelve como reintento idempotente (o se muestra su comprobante al verificar o anular) si la auditoría `COBRO_PLAN` de ese pago tiene exactamente un evento, con resultado `EXITOSO`, del socio solicitado y de la misma referencia; si falta, hay varios o alguno es `ERROR`/`DENEGADO`, la comprobación falla cerrada y se lanza `ConflictoReferenciaOperacionException`, también para el socio original (administración debe revisar la auditoría de ese pago). **Cierre o reinicio de la aplicación (#107):** esa memoria se pierde, pero al abrir el cobro y al confirmarlo se consultan en el servidor los cobros de las últimas 12 horas y las referencias emitidas sin pago, y se avisa antes de permitir otro (ver [COMPROBANTES.md](COMPROBANTES.md), punto 6 de la sección 1). La consulta usa el `SELECT` que `rl_GymAppRuntime` ya tiene. **Riesgo residual:** el aviso no impide cobrar, solo exige reconocer lo anterior, y no cubre un cobro hecho más de 12 horas antes; en ese caso recepción debe comprobar la vigencia y el historial del socio.
- **Mitigaciones aplicadas en esta fase:**
  - En Core: identidades de sesión (`OperadorAutenticado`, `SesionOperador.Iniciar`) son `internal` para impedir suplantación desde código externo; `Autorizacion.Exigir` valida sesión vigente (expiración 10 min) y estado/rol vivo en `dbo.Operadores` en cada operación. Además, las transacciones de cobro (`Miembro_Conexion.RegistrarPagoIdempotente`, `RegistrarPagoHistorial`, `Visitas_conexion.InsertarVisita`), de emisión y anulación de referencias (`RegistrarReferenciaPendiente`, `AnularReferenciaPendiente`), de asistencia (`Asistencia_conexion`, incluida la carga de contingencia) y de alta, edición y baja de socios y planes (`Miembro_Conexion`, `Membresias_conexion`) revalidan el token en SQL al inicio de la transacción (`dbo.usp_SesionOperador_VerificarVigente`, en orden de bloqueo canónico `Operadores → SesionesOperador → Miembros → Membresias`) y mantienen el bloqueo local de confirmación hasta completar el `COMMIT`. La caducidad se compara con la hora leída después de esperar esos bloqueos (migración `010`), y si el procedimiento de verificación falta en la base, la operación falla con `EsquemaIncompletoException` sin escribir nada. Durante la confirmación, `SesionOperador.Cerrar()` espera a ese `COMMIT`, pero leer la sesión y registrar actividad no, así que un corte de SQL no congela la interfaz. Las lecturas automáticas (`Autorizacion.ValidarSinRenovar`, p. ej. huella) comprueban la vigencia sin renovar (`dbo.usp_SesionOperador_ConsultarVigencia`, sin deslizar `ExpiraUtc`).
  - En SQL: `DENY UPDATE, DELETE` sobre `dbo.AuditoriaOperaciones` y `dbo.AuditoriaArchivoTrimestral` impide borrar o alterar el rastro de auditoría incluso usando el login de la app.
  - En Windows: operar el puesto de recepción con cuenta estándar (no Administrador) y SQL Server en servicio dedicado o servidor separado en red local.
- **Deuda residual documentada (#47):**
  - **INSERT directo en `dbo.Pagos` y `dbo.Asistencias`:** `rl_GymAppRuntime` conserva `GRANT SELECT, INSERT` en ambas tablas (mientras Core revalida la sesión dentro de la transacción de escritura); migrar el alta ordinaria de pagos y asistencia a procedimientos `WITH EXECUTE AS OWNER` con `DENY INSERT` directo queda como deuda aparte por el alcance transversal sobre migraciones `004`/`005`/`007` y suites existentes.
  - **Rechazos de inicio de sesión históricos previos a la migración 008:** `dbo.AuditoriaOperaciones` es estrictamente append-only y no muta filas emitidas por `006`; mientras `rl_GymAppRuntime` conserve `SELECT` directo sobre la tabla, las filas `SESION_LOGIN / DENEGADO` anteriores a `008` siguen legibles (restringirlas exigirá sustituir el `SELECT` directo de todos los lectores por una vista o procedimiento redactado).
  - **Auditoría escrita por la aplicación:** el rol conserva `INSERT` en `dbo.AuditoriaOperaciones`, así que quien use el login SQL directamente puede añadir eventos `COBRO_PLAN`. Para un pago cuyo socio fue dado de baja, un evento añadido deja más de uno y la titularidad falla cerrada; si ese pago no tenía ninguno, un evento falso podría atribuirlo a otro socio y, al reejecutar la 007, retirar su emisión. Se cierra junto con el `INSERT` directo de `dbo.Pagos`.
  - **Cierre de sesión durante un `COMMIT` detenido:** si SQL se corta justo al confirmar, `SesionOperador.Cerrar()` (botón o bloqueo por inactividad) espera a que termine ese `COMMIT`, como máximo el `Connect Timeout` de la cadena (15 s por defecto). Es deliberado: cerrar antes permitiría confirmar una operación con la sesión ya cerrada.
  - **Enumeración residual por cambios en la distribución de iteraciones:** las iteraciones ficticias de una cuenta inexistente se calculan con las cuentas activas de ese momento. Si esa distribución cambia (se da de alta o de baja una cuenta, o se cambian sus iteraciones), un usuario inexistente puede devolver otro valor, mientras que el de una cuenta real no cambia; quien consulte el mismo usuario antes y después podría distinguirlos. No ocurre si todas las cuentas activas comparten el mismo número de iteraciones, que es lo que genera la app (600 000).
- **Evolución futura (fuera de alcance del piloto):** Si el gimnasio requiere aislamiento criptográfico total entre el puesto de recepción y SQL Server ante amenazas con privilegios de administrador local, deberá introducirse un servicio backend intermedio que custodie las credenciales SQL y emita tokens de sesión firmados.

---

## 5. Inicio de Sesión, Bloqueo por Inactividad, Revocación y Concurrencia

- **Pantalla de acceso obligatoria:** `App.xaml.cs` abre `LoginWindow` antes de construir `MainWindow`.
- **Bloqueo automático por inactividad (10 minutos) en UI y Core** (el mismo flujo se dispara si el servidor rechaza la renovación de la sesión o se alcanza el tope de 12 h, con su propio mensaje):
  - `MonitorInactividad` supervisa actividad de teclado y ratón; si la sesión ya venció antes del siguiente tick, **no** renueva el reloj y dispara el bloqueo inmediato.
  - Al bloquear, `MainWindow` oculta todo, cierra la sesión y después cierra **todas** las ventanas auxiliares abiertas (`SistemaAcceso`, `AuditoriaWindow`, `UsuariosWindow`, `CambiarClaveWindow`, `PagoButWindow`), sin esperar a ningún mensaje ni a SQL (#122, #125): la revocación y la auditoría siguen en segundo plano, a nombre de quien tenía la sesión, y al salir de la aplicación se les dan 5 s como máximo. La revocación que no se complete queda pendiente; un cobro que termina después no muestra nada y, si quedó sin resolver, aparece al reabrirlo. Audita `SESION_BLOQUEO_INACTIVIDAD` y exige reautenticación.
  - Además, `Autorizacion.Exigir` verifica la caducidad de 10 minutos directamente en Core: una sesión vencida nunca puede ejecutar operaciones aunque un evento de UI falle.
  - **Operaciones en segundo plano (#120):** el cobro, la limpieza de socios y la exportación indican en qué sesión se confirmaron (`sesionEsperada`). Si al ejecutarse ya entró otro operador, o el mismo de nuevo, se rechazan: no se hacen en la sesión del momento. Igual la entrada manual, la de contingencia y la de tras un cobro (#122, [ASISTENCIA.md §9](ASISTENCIA.md)).
  - **Preguntas abiertas (#118, #122):** al bloquear, los cuadros de mensaje de la aplicación se cierran: las preguntas se responden «No» o «Cancelar», nunca «Sí», y lo que las sigue se ejecuta sin sesión, antes de que entre nadie (#125). Los diálogos del sistema (imprimir, elegir carpeta) no se cierran, pero aceptar el de imprimir solo vale en la sesión que lo pidió: si cambió, el comprobante no se imprime y a quien entró no se le muestra nada. Además, quitar huella, guardar una huella que cambió en otro puesto, retirar un plan y eliminar a un socio solo valen en la sesión en que se preguntaron: si cambió, «Sí» no hace nada y se avisa. Cobrar o cancelar una venta y retirar un producto o una categoría siguen la misma regla, sin aviso.
- **Revocación inmediata de rol o cuenta:** `Autorizacion.Exigir` consulta el estado/rol vigente del operador en `dbo.Operadores`; una cuenta desactivada o degradada de `admin` a `recepcion` pierde privilegios en la operación inmediata siguiente sin esperar cierre de sesión.
- **Protección concurrente del último administrador:** `Operadores_conexion.ActualizarPerfilConProteccionUltimoAdmin` bloquea las filas de administradores activos dentro de una transacción (`UPDLOCK, HOLDLOCK`) para impedir que dos administradores se degraden o desactiven simultáneamente dejando la base sin `admin`.

---

## 6. Auditoría Atómica y Retención Trimestral (Append-Only)

- **Atomicidad:** Todas las escrituras auditadas (cobros de plan y visita, alta/edición/retiro de planes, alta/edición/eliminación de socios, excepciones de acceso y alta/edición/restablecimiento de operadores) insertan el registro de auditoría dentro de la **misma conexión y transacción SQL** que la operación de negocio. Si falla la auditoría, se revierte toda la operación (cero operaciones confirmadas sin auditoría y cero cobros duplicados por fallo post-commit).
- **Sin huellas ni PII innecesaria:** `AuditoriaSanitizador` depura fragmentos XML biométricos (`<Fmd>`, `<Fid>`, `<Huella>`), bloques base64 extensos y patrones de credenciales. Las excepciones de acceso no copian texto libre de referencia de socio a `dbo.AuditoriaOperaciones` (solo `Decision` y `SocioId` si existe). Registrar o reemplazar la huella de un socio existente se audita como `SOCIO_REGISTRAR_HUELLA` o `SOCIO_REEMPLAZAR_HUELLA`, solo con el `SocioId`.
- **Retención trimestral sin borrado ni mutación:** `dbo.AuditoriaOperaciones` no se actualiza ni se elimina nunca. Al revisar un trimestre calendario (`YYYY-Q1` a `YYYY-Q4`), un administrador registra una entrada inmutable en `dbo.AuditoriaArchivoTrimestral` y un evento `AUDITORIA_ARCHIVAR_TRIMESTRE`.

---

## 7. Verificación Automatizada

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-operadores-auditoria.ps1
```
