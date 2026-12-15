# Decisión de acceso y registro de asistencia

Este documento describe cómo la vista de acceso decide si admite a una persona y cómo queda la asistencia (issue #9). El código está en [Asistencia.cs](../Gym_System.Core/Gym_System.Core/Asistencia.cs), la tabla en [004_asistencia.sql](../database/migrations/004_asistencia.sql) y las pruebas en [test-asistencia.ps1](../scripts/test-asistencia.ps1).

## 1. Tres pasos separados

1. **Identificación.** El lector y `BiometricCache` solo responden «quién es» (`IdMiembro`). Sin lector, recepción escribe el ID en «Entrada manual».
2. **Decisión.** `DecisionAcceso.Evaluar` es una función pura: recibe los datos del socio y la fecha del servidor y devuelve estado, motivo y siguiente paso. No consulta SQL ni guarda estado, así que se prueba en memoria.
3. **Registro.** Si la decisión es `Admitir`, `Asistencia_conexion` inserta una fila en `dbo.Asistencias`. Los pases de día con precio siguen en `dbo.Visitas`; las dos tablas no se mezclan.

`ServicioAsistencia` une los tres pasos y exige el permiso del operador en Core.

## 2. Regla de acceso

La vigencia se compara por **día calendario del gimnasio** (ver §8): la zona `ZonaHorariaGimnasio` si está configurada o, si no, la hora local del servidor SQL. Un plan con fecha de fin igual a hoy admite durante todo el día. El campo `estado` de `dbo.Miembros` no se usa porque un proceso masivo lo recalcula y puede estar desfasado. Las fechas son la fuente de verdad.

| Estado | Cuándo | Motivo que ve recepción | Siguiente paso |
| :--- | :--- | :--- | :--- |
| `Admitir` | `fechaInicio` ≤ hoy ≤ `fechaFin` | Plan vigente hasta dd/MM/aaaa | Permitir el paso |
| `Vencido` | `fechaFin` < hoy | El plan venció el dd/MM/aaaa | No admitir. Cobrar la renovación en Pagos y volver a pasar la huella; si procede, registrar una excepción con motivo |
| `SinPlan` | Sin plan asignado (`idMembresia` NULL, aunque quede una `fechaFin`) o sin `fechaFin` | No tiene plan asignado / sin vigencia registrada | No admitir. Ofrecer un plan o cobrar un pase de día |
| `PendienteInicio` | `fechaInicio` > hoy | El plan inicia el dd/MM/aaaa | No admitir hasta esa fecha; si procede, pase de día |
| `NoEncontrado` | El socio ya no existe (baja o eliminación) | Dado de baja o eliminado | No admitir. Verificar identidad; alta o pase de día |
| `NoIdentificado` | La huella no coincide con ningún socio o falló el lector | Huella no reconocida | No admitir. Repetir la lectura o usar la entrada manual tras verificar la identidad |
| `DatosNoDisponibles` | SQL no responde, tiempo de espera, permisos o cualquier fallo de lectura | No se pudo consultar la base de datos | No admitir automáticamente. Contingencia en papel ([OPERATIONS.md §6](OPERATIONS.md)) |

Solo `Admitir` permite el paso. Las excepciones a la regla siguen el flujo existente de **excepción de acceso** con motivo obligatorio.

## 3. Datos vigentes en cada acceso (sin caché)

Cada lectura, con huella o manual, abre una conexión y en **una sola transacción**:

1. Lee el socio con `UPDLOCK, HOLDLOCK, ROWLOCK` junto con `SYSDATETIME()` y `SYSUTCDATETIME()` del servidor.
2. Evalúa `DecisionAcceso`.
3. Si admite, busca una entrada del mismo socio dentro de la ventana con `UPDLOCK, HOLDLOCK` y solo inserta si no la hay.
4. En el flujo manual, inserta la auditoría `ASISTENCIA_MANUAL` en la misma transacción.

No hay caché de socios ni de decisiones. Una renovación cobrada en otro puesto o una baja hecha desde administración se reflejan en la siguiente lectura. Las pruebas lo comprueban con dos conexiones: un puesto cobra o da de baja y el otro vuelve a leer al mismo socio.

Topología supuesta: uno o varios puestos de recepción contra la misma instancia SQL Server, con el mismo calendario (§8). No se requiere coordinación entre procesos porque la garantía está en el servidor.

## 4. Asistencia y ventana anti-duplicado

`dbo.Asistencias` guarda por entrada:

- `FechaHora`, la hora local del gimnasio;
- `FechaUtc`;
- `FechaRegistroUtc`, cuándo se grabó la fila;
- `IdMiembro`, con FK `ON DELETE SET NULL`;
- `NombreSocioHistorico`;
- `Origen`: `HUELLA`, `MANUAL` o `CONTINGENCIA`;
- en `MANUAL` y `CONTINGENCIA`, `OperadorId`, `OperadorUsuario` y `Motivo`, obligatorios por `CK_Asistencias_ManualConOperador`.

- **Ventana por defecto: 5 minutos.** Se configura con `AsistenciaVentanaMinutos` en `appSettings` del `App.config` de `Sistema_Gimnasio` (entero de 1 a 120; un valor ausente o inválido usa 5):

  ```xml
  <appSettings>
    <add key="AsistenciaVentanaMinutos" value="5" />
  </appSettings>
  ```

- Las lecturas repetidas del mismo socio dentro de la ventana devuelven `Admitir` con «entrada ya registrada a las HH:mm:ss; no se duplica» y no crean filas.
- La garantía está en el servidor. El bloqueo `UPDLOCK/HOLDLOCK` sobre la fila del socio serializa dos lecturas simultáneas, aunque vengan de puestos distintos. Las pruebas lanzan 8 lecturas concurrentes desde conexiones distintas y exigen exactamente una fila.
- Un interbloqueo (error 1205) se reintenta hasta 3 veces. Cualquier otro fallo produce `DatosNoDisponibles`.
- La baja de un socio conserva su historial: `IdMiembro` pasa a `NULL` y queda `NombreSocioHistorico`.

## 5. Flujo manual sin lector

- Requiere sesión de operador con el permiso `RegistrarAsistenciaManual` (recepción y administración) y un motivo de al menos 5 caracteres.
- Usa la misma decisión que la huella. Si no admite, no registra asistencia.
- Cada intento queda auditado en la misma transacción: `EXITOSO` con `Resultado=REGISTRADA` o `DUPLICADA_EN_VENTANA`, o `DENEGADO` con `Resultado=NO_ADMITIDO`. Si la auditoría falla, la entrada se revierte y la vista muestra `DatosNoDisponibles`.
- Los permisos son: recepción y administración para la entrada manual; solo administración para la carga de contingencia (§6).
- Las entradas por huella no generan auditoría: la fila de asistencia, con el operador de la sesión, es el registro.

## 6. Carga posterior de la hoja de contingencia

`ServicioAsistencia.RegistrarCargaContingencia(idMiembro, horaReal, inicioCaida, finCaida, motivo, desambiguacion, desambiguacionInicio, desambiguacionFin)` solo lo puede usar administración (`CargarAsistenciaContingencia`) y exige `ZonaHorariaGimnasio` en el puesto y la misma zona fijada en el servidor (migración 006).

- **Hora real, sin ambigüedad.** La hora de papel se convierte a UTC con la regla de la zona en esa fecha. Una hora inexistente, cuando el reloj se adelanta, se rechaza. Una hora repetida, cuando el reloj se atrasa, exige `DesambiguacionHora.PrimeraOcurrencia` o `SegundaOcurrencia`. Los extremos de la caída se convierten con la ocurrencia indicada (por defecto, la interpretación más amplia: primera vez para el inicio, segunda para el fin).
- **Validación en UTC.** Todas las comparaciones se hacen después de convertir: la hora debe estar dentro de la caída y la caída debe durar 7 días como máximo. Una caída de la primera 01:50 a la segunda 01:10 del atraso del reloj es válida (08:50Z a 09:10Z en el Pacífico), aunque 01:10 parezca anterior en hora local. Con el instante exacto del servidor, sin tolerancia: ni la hora ni el fin pueden ser futuros, y la caída no puede tener más de 30 días.
- **Vigencia en la fecha de la hoja.** Primero se aplica el plan actual. Si no la cubre, se reconstruyen los periodos desde `dbo.Pagos` con la misma regla del cobro (`VigenciaHistorica`), **en el orden real de aplicación** (`dbo.Pagos.id`; la tabla no tiene `FechaRegistroUtc`). Ordenar por fecha podría confirmar una vigencia que nunca se aplicó: si un pago fechado antes se registró después de otro, el historial es inconsistente y la entrada queda «a revisar». Si nada la confirma, la entrada se registra con `RequiereRevision = 1` y queda «a revisar» en la auditoría. Un socio inexistente no se registra; solo se audita el intento.
- **Ventana anti-duplicado.** Se aplica alrededor de la hora declarada, así que las entradas reales de las 09:00 y las 10:00 del mismo socio se conservan las dos.
- **Solo en servidor.** La inserción y su auditoría las hace `dbo.usp_Asistencia_RegistrarContingencia` (`WITH EXECUTE AS OWNER`, versión de la migración 006). `TR_Asistencias_ContingenciaSoloPorProcedimiento` rechaza (error 50099) cualquier `INSERT` directo de una fila `CONTINGENCIA` hecho por el rol de la aplicación. El procedimiento:
  - abre **su propia transacción** con `SET XACT_ABORT ON`, o un punto de guardado si el llamador ya tiene una. La entrada y su auditoría se confirman juntas: si la auditoría falla, tampoco queda la entrada, aunque se llame directamente en autocommit con el login de la aplicación;
  - **no recibe el operador**: lo obtiene del token de la sesión que el servidor emitió al iniciar sesión (`dbo.SesionesOperador`, ver §7.1). Debe ser un administrador activo con la sesión abierta y no caducada (12 h). Una sesión de recepción no puede atribuir la carga a un administrador (error 50097);
  - **no recibe la hora local**: recibe instantes UTC y deriva `FechaHora` y los extremos de la caída con `AT TIME ZONE` y la zona de `dbo.ConfiguracionGimnasio`. Una UTC pasada no puede quedar con una hora local futura. Si la zona del puesto no coincide con la del servidor, rechaza la carga (error 50089).
- **Interfaz.** El resultado se presenta aparte, en tono neutro (`PresentacionCargaHistorica`): «Entrada histórica registrada», «a revisar», «ya registrada» o «no registrada». Nunca aparece como «ADMITIR».

El procedimiento operativo y la conciliación están en [OPERATIONS.md §6.4](OPERATIONS.md).

## 7. Permisos SQL

`rl_GymAppRuntime` tiene `SELECT, INSERT` en `dbo.Asistencias`, `DENY UPDATE, DELETE` y `EXECUTE` sobre `dbo.usp_Asistencia_RegistrarContingencia`. La asistencia es de solo inserción para la aplicación, y las filas `CONTINGENCIA` solo entran por el procedimiento. Los concede [Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql) y también la migración 004 si el rol ya existe.

Orden de despliegue en una base existente:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/004_asistencia.sql"
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/006_asistencia_endurecida.sql"
# Una vez, como DBA: la misma zona que ZonaHorariaGimnasio en App.config.
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -Q "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'Central Standard Time (Mexico)';"
# Si el rol se configuró antes, 004 y 006 ya conceden los permisos; re-ejecutar el script de privilegios es idempotente:
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -v AppSqlUser="GymAppRuntimeUser" -i "scripts/Configure-SqlLeastPrivilege.sql"
```

Reejecutar la 004 después de la 006 no devuelve el procedimiento a la versión anterior.

### 7.1. Sesiones de operador en el servidor (migración 006)

- Al iniciar sesión, después de verificar la contraseña, la aplicación llama a `dbo.usp_SesionOperador_Abrir` con el usuario y la prueba de la contraseña (el hash PBKDF2). El procedimiento la compara con `dbo.Operadores` y devuelve un token aleatorio de 32 bytes. En la tabla solo se guarda su SHA-256.
- Al cerrar sesión, al bloquearse por inactividad o al desactivar la cuenta, la aplicación cierra la sesión con `dbo.usp_SesionOperador_Cerrar`. Si no puede, la sesión caduca a las 12 h.
- `rl_GymAppRuntime` tiene `DENY` de lectura y escritura en `dbo.SesionesOperador` y solo `EXECUTE` de esos dos procedimientos. `dbo.ConfiguracionGimnasio` es de solo lectura para la aplicación; la zona la fija el DBA con `dbo.usp_Configuracion_FijarZonaHoraria`.
- Si la base aún no tiene la 006, el inicio de sesión funciona igual y la carga de contingencia no está disponible.
- **Límite conocido.** El rol de la aplicación sigue pudiendo leer `claveHash` y escribir en `dbo.Operadores` (gestión de cuentas desde la app). Quien use directamente el login SQL compartido fuera de la aplicación podría abrir una sesión con el hash leído. Cerrar ese hueco exige mover la verificación de credenciales y la gestión de cuentas a procedimientos firmados; queda como deuda aparte.

### 7.2. `FechaRegistroUtc` de filas antiguas

Una versión previa de la 004 podía asignar la hora de la migración a `FechaRegistroUtc` de las filas existentes. La 006 lo corrige de forma idempotente:

- `HUELLA` y `MANUAL` se graban en el mismo instante que su `FechaUtc`. Si difieren más de 60 s, se recupera `FechaUtc`.
- `CONTINGENCIA` se recupera de su auditoría `ASISTENCIA_CONTINGENCIA` con `Resultado=REGISTRADA` (hora de carga, al segundo).
- Una fila `CONTINGENCIA` sin esa auditoría **no es recuperable**: conserva el valor y debe revisarse a mano contra la hoja conciliada.

## 8. Calendario común

La zona horaria del gimnasio define el «día» de la regla y la `FechaHora` registrada.

- **`ZonaHorariaGimnasio`** (`appSettings`, identificador de zona de Windows): si está configurada, la hora del gimnasio se obtiene convirtiendo `SYSUTCDATETIME()` del servidor a esa zona. Así el reloj sigue siendo el del servidor y el calendario es el del gimnasio, aunque SQL esté en otra zona.
- **Vacío (por defecto):** se usa `SYSDATETIME()`, la hora local del servidor SQL.
- **Identificador inválido:** es un error de configuración y la vista muestra `DatosNoDisponibles`.
- **Recomendación:** misma zona de Windows y NTP en el servidor SQL y en todos los puestos, y el mismo valor de `ZonaHorariaGimnasio` en cada puesto ([OPERATIONS.md §6.6](OPERATIONS.md)).

## 9. Interfaz de recepción

`SistemaAcceso` muestra un recuadro de color: verde para admitir, rojo para no admitir y ámbar para datos no disponibles. Contiene el estado, el motivo, el siguiente paso y si la entrada se registró o ya existía.

- La consulta corre fuera del hilo de interfaz.
- Cada lectura recibe un número de solicitud (`CoordinadorSolicitudesAcceso`) y solo la última se muestra. Esto incluye la huella sin coincidencia, el error del lector y la **captura descartada** (incompleta o sin características extraíbles, `FingerprintManager.CapturaDescartada`), que muestran «NO ADMITIR: no identificado». Si el resultado de una persona anterior llega tarde, se descarta y no se pinta sobre el de quien está ahora en recepción.
- Si la caché biométrica no puede cargarse porque SQL no responde, o si SQL cae antes de abrir la vista, el recuadro muestra `DatosNoDisponibles` con la contingencia, no un error genérico.
- Si la sesión del operador expiró, la vista lo indica y no registra nada.
