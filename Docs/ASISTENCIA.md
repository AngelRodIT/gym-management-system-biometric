# Decisión de acceso y registro de asistencia

Este documento describe cómo la vista de acceso decide si admite a una persona y cómo queda la asistencia (issue #9). El código está en [Asistencia.cs](../Gym_System.Core/Gym_System.Core/Asistencia.cs), la tabla en [004_asistencia.sql](../database/migrations/004_asistencia.sql) y las pruebas en [test-asistencia.ps1](../scripts/test-asistencia.ps1).

## 1. Tres pasos separados

1. **Identificación.** El lector y `BiometricCache` solo responden «quién es» (`IdMiembro`). Sin lector, recepción escribe el ID en «Entrada manual».
2. **Decisión.** `DecisionAcceso.Evaluar` es una función pura: recibe los datos del socio y la fecha del servidor y devuelve estado, motivo y siguiente paso. No consulta SQL ni guarda estado, así que se prueba en memoria.
3. **Registro.** Si la decisión es `Admitir`, `Asistencia_conexion` inserta una fila en `dbo.Asistencias`. Los pases de día con precio siguen en `dbo.Visitas`; las dos tablas no se mezclan.

`ServicioAsistencia` une los tres pasos y exige el permiso del operador en Core.

## 2. Regla de acceso

La vigencia se compara por **día calendario del servidor SQL**. Un plan con fecha de fin igual a hoy admite durante todo el día. El campo `estado` de `dbo.Miembros` no se usa porque un proceso masivo lo recalcula y puede estar desfasado. Las fechas son la fuente de verdad.

| Estado | Cuándo | Motivo que ve recepción | Siguiente paso |
| :--- | :--- | :--- | :--- |
| `Admitir` | `fechaInicio` ≤ hoy ≤ `fechaFin` | Plan vigente hasta dd/MM/aaaa | Permitir el paso |
| `Vencido` | `fechaFin` < hoy | El plan venció el dd/MM/aaaa | No admitir. Cobrar la renovación en Pagos y volver a pasar la huella; si procede, registrar una excepción con motivo |
| `SinPlan` | Sin `fechaFin` (con o sin plan asignado) | No tiene plan contratado / sin vigencia registrada | No admitir. Ofrecer un plan o cobrar un pase de día |
| `PendienteInicio` | `fechaInicio` > hoy | El plan inicia el dd/MM/aaaa | No admitir hasta esa fecha; si procede, pase de día |
| `NoEncontrado` | El socio ya no existe (baja o eliminación) | Dado de baja o eliminado | No admitir. Verificar identidad; alta o pase de día |
| `DatosNoDisponibles` | SQL no responde, tiempo de espera, permisos o cualquier fallo de lectura | No se pudo consultar la base de datos | No admitir automáticamente. Contingencia en papel ([OPERATIONS.md §6](OPERATIONS.md)) |

Solo `Admitir` permite el paso. Las excepciones a la regla siguen el flujo existente de **excepción de acceso** con motivo obligatorio.

## 3. Datos vigentes en cada acceso (sin caché)

Cada lectura, con huella o manual, abre una conexión y en **una sola transacción**:

1. Lee el socio con `UPDLOCK, HOLDLOCK, ROWLOCK` junto con `SYSDATETIME()` y `SYSUTCDATETIME()` del servidor.
2. Evalúa `DecisionAcceso`.
3. Si admite, busca una entrada del mismo socio dentro de la ventana con `UPDLOCK, HOLDLOCK` y solo inserta si no la hay.
4. En el flujo manual, inserta la auditoría `ASISTENCIA_MANUAL` en la misma transacción.

No hay caché de socios ni de decisiones. Una renovación cobrada en otro puesto o una baja hecha desde administración se reflejan en la siguiente lectura. Las pruebas lo comprueban con dos conexiones: un puesto cobra o da de baja y el otro vuelve a leer al mismo socio.

Topología supuesta: uno o varios puestos de recepción contra la misma instancia SQL Server. No se requiere coordinación entre procesos porque la garantía está en el servidor.

## 4. Asistencia y ventana anti-duplicado

`dbo.Asistencias` guarda por entrada: `FechaHora` (hora local del servidor), `FechaUtc`, `IdMiembro` (FK `ON DELETE SET NULL`), `NombreSocioHistorico`, `Origen` (`HUELLA` o `MANUAL`) y, en el manual, `OperadorId`, `OperadorUsuario` y `Motivo`, que son obligatorios por `CK_Asistencias_ManualConOperador`.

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
- Las entradas por huella no generan auditoría: la fila de asistencia, con el operador de la sesión, es el registro.

## 6. Permisos SQL

`rl_GymAppRuntime` tiene `SELECT, INSERT` en `dbo.Asistencias` y `DENY UPDATE, DELETE`: la asistencia es de solo inserción para la aplicación. Los concede [Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql) y también la migración 004 si el rol ya existe.

Orden de despliegue en una base existente:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/004_asistencia.sql"
# Si el rol se configuró antes, 004 ya concede los permisos; re-ejecutar el script de privilegios es idempotente:
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -v AppSqlUser="GymAppRuntimeUser" -i "scripts/Configure-SqlLeastPrivilege.sql"
```

## 7. Interfaz de recepción

`SistemaAcceso` muestra un recuadro de color: verde para admitir, rojo para no admitir y ámbar para datos no disponibles. Contiene el estado, el motivo, el siguiente paso y si la entrada se registró o ya existía. La consulta corre fuera del hilo de interfaz. Si la sesión del operador expiró, la vista lo indica y no registra nada.
