# Guía de Resolución de Problemas (Troubleshooting) — Sistema Gimnasio

> [!NOTE]
> **Documento Operativo — Fase 4.** Esta guía proporciona árboles de decisión, diagnósticos técnicos y pasos de mitigación paso a paso para los incidentes más comunes en despliegues productivos y estaciones de desarrollo.

---

## Matriz Rápida de Diagnóstico

| Categoría | Síntoma Principal | Causa Frecuente | Solución Rápida |
| :--- | :--- | :--- | :--- |
| **Base de Datos** | Error 26 / 40 al iniciar la app | Servicio SQL detenido o protocolo TCP inactivo | Iniciar servicio `MSSQL$SQLEXPRESS01` y habilitar TCP/IP. |
| **Base de Datos** | Error 18456 (*Login failed*) | Cuenta de operación sin login o sin permisos en `SistemaGimnasio` | Asignar **solo** el rol `[rl_GymAppRuntime]` con `scripts/Configure-SqlLeastPrivilege.sql` (nunca `db_datawriter`). |
| **Base de Datos** | «A la base de datos le faltan migraciones» al iniciar sesión | Se actualizó la aplicación sin actualizar la base | Aplicar las migraciones indicadas; ver sección 1.4. |
| **Instalación** | `Install-Gym.ps1` termina con código 1 o 2 | Paquete alterado, SDK ausente, migración fallida o diagnóstico con errores | Ver sección 6 y `estado\registro-puesto-*.json`. |
| **Hardware** | Lector no enciende luz roja | Falta driver RTE del fabricante o cable USB suelto | Instalar DigitalPersona RTE y conectar a puerto USB directo. |
| **Cobro** | «Este socio ya tiene un cobro reciente» o «Quedó un cobro sin terminar» al cobrar (o «Otro puesto puede estar cobrando a este socio», durante los 5 primeros minutos) | Se cobró a ese socio en las últimas 12 horas, o un intento se cortó (p. ej. la aplicación se cerró durante el cobro) | Comparar folio, hora, plan e importe. Si es el mismo cobro, «No cobrar». Si es otro, continuar. Si puede haber otro puesto cobrando, esperar o preguntar y «Volver a comprobar» ([COMPROBANTES.md](COMPROBANTES.md), punto 6). |
| **Hardware** | Error `DP_DEVICE_FAILURE` | Fluctuación de voltaje USB o desconexión en caliente | Desconectar y reconectar lector; el software recupera sin reiniciar. |
| **Biometría** | Huella no reconocida | Prisma sucio, dedo muy reseco o enrolamiento deficiente | Limpiar prisma con microfibra; re-enrolar con 4 tomas consistentes. |
| **Biometría** | Socio reconocido pero no ingresa | Membresía vencida o estado `Inactivo` | Registrar pago en módulo de cobranza para renovar vigencia. |
| **Caché / Datos**| Pago no se refleja en la puerta | Caché en estado de cooldown por microcorte SQL | Esperar expiración de cooldown (5s) o reabrir ventana de acceso. |
| **Build** | Faltan DLLs de DigitalPersona | Referencias no resuelven a la carpeta `libs/` | Ejecutar `scripts/verify-reproducibility.ps1` y compilar con MSBuild. |
| **Build** | Paquetes NuGet faltantes | `packages/` no restaurado tras clonar el repo | Ejecutar `msbuild /t:restore /p:RestorePackagesConfig=true`. |

---

## 1. Conectividad con Base de Datos (`GymDbConnection`)

### 1.1. Error 26 / Error 40: "Error al abrir la conexión con el servidor"
```text
System.Data.SqlClient.SqlException (0x80131904): Error relacionado con la red o específico de la instancia
a la que se hace referencia al conectarse a SQL Server. No se encontró el servidor o este no estaba accesible.
Error: 26 - Error al localizar el servidor/instancia especificado.
```

#### Causas Principales
1. El servicio de SQL Server está detenido.
2. La instancia indicada en `App.config` no coincide con la instalada en el equipo (por ejemplo, `.\SQLEXPRESS01` vs `.\SQLEXPRESS`).
3. El servicio **SQL Server Browser** está detenido en conexiones remotas.

#### Diagnóstico y Pasos de Mitigación
1. **Comprobar el estado del servicio SQL en PowerShell (como Administrador):**
   ```powershell
   Get-Service -Name "MSSQL*"
   ```
   Si el servicio figura como `Stopped`, inícielo:
   ```powershell
   Start-Service -Name 'MSSQL$SQLEXPRESS01'  # O el nombre de su instancia local
   ```
2. **Verificar la cadena en los archivos de configuración:**
   Abra [Sistema_Gimnasio/App.config](../Sistema_Gimnasio/App.config) y [BiometricApp/BiometricApp/BiometricApp/App.config](../BiometricApp/BiometricApp/BiometricApp/App.config) y asegúrese de que el parámetro `Data Source=` apunte a la instancia correcta:
   ```xml
   <connectionStrings>
       <add name="GymDbConnection"
            connectionString="Data Source=.\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True"
            providerName="System.Data.SqlClient" />
   </connectionStrings>
   ```
3. **Probar conectividad directa con `sqlcmd`:**
   ```powershell
   sqlcmd -S .\SQLEXPRESS01 -E -C -Q "SELECT @@SERVERNAME, DB_NAME(DB_ID('SistemaGimnasio'));"
   ```
   Si este comando tiene éxito, la base de datos está en línea y accesible. *(Con ODBC Driver 18 contra una instancia local con certificado autofirmado, `-C` evita el error `SSL Provider: The certificate chain was issued by an authority that is not trusted`; úselo solo en instancias locales y omítalo si un `sqlcmd` antiguo no lo admite. Detalle de compatibilidad y paso de rutas mediante `$env:...` en PowerShell 5.1 en [OPERATIONS.md](OPERATIONS.md), sección 2.1).*

---

### 1.2. Error 18456: "Error de inicio de sesión del usuario"
```text
System.Data.SqlClient.SqlException: Error de inicio de sesión del usuario 'DOMINIO\usuario' (0x80131904).
```

#### Causa
El usuario de Windows que inició sesión en el equipo no cuenta con un Login en SQL Server o carece de permisos sobre la base de datos `SistemaGimnasio`.

#### Solución
No conceda `db_datareader` ni `db_datawriter`: con esos roles la cuenta podría alterar `dbo.AuditoriaOperaciones`, `dbo.Operadores` o `dbo.Pagos` desde SSMS. Con una cuenta administradora, cree el login (Windows o SQL) si no existe y asígnele **solo** el rol granular `[rl_GymAppRuntime]`:
```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -v AppSqlUser="DOMINIO\usuario" -i "scripts/Configure-SqlLeastPrivilege.sql"
```
También puede hacerlo `Install-Gym.ps1 -AppSqlUser "DOMINIO\usuario"` (ver [DEPLOYMENT.md](DEPLOYMENT.md), secciones 4.3 y 10.4). El diagnóstico `Install-Gym.ps1 -DiagnoseOnly` avisa si falta el rol.

---

### 1.3. Desincronización entre `App.config`
Si `Sistema_Gimnasio` se conecta con éxito pero las pruebas biométricas standalone fallan, verifique la paridad de ambos archivos `App.config`:
```powershell
powershell -ExecutionPolicy Bypass -File scripts/verify-reproducibility.ps1
```
*El Check A del script validará de forma inmediata si ambas cadenas son idénticas caracter por caracter.*

### 1.4. Aviso «A la base de datos le faltan migraciones»

Al iniciar sesión la aplicación compara la base con las migraciones que necesita y, si falta alguna, muestra un aviso con sus números y lo que no funcionará sin ellas. El aviso no impide trabajar con lo demás y se puede ocultar hasta el próximo inicio de sesión. Suele aparecer al actualizar el código o la aplicación sin usar `Install-Gym.ps1`, que aplica las migraciones por sí mismo.

Todos los pasos los hace el DBA, en PowerShell y **desde la carpeta del paquete instalado** (la que contiene `database` y `scripts`).

1. **Cierre la aplicación en todos los puestos y haga un respaldo comprobado.** Use la carpeta habitual de respaldos:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Backup-Database.ps1 -ServerInstance .\SQLEXPRESS01 -BackupDirectory "D:\Backups\Gym" -SkipRetention -RequireRestrictedAcl
   ```

   Siga solo si muestra `BACKUP_VERIFIED=OK` y `[VERIFICADO]`, y anote el archivo. Si falla, no toque la base ([OPERATIONS.md](OPERATIONS.md), sección 1). Si dice que la carpeta concede permisos a otros usuarios, protéjala antes: la copia contiene las huellas de los socios.
2. **Solo si el aviso pide la reparación**, ejecútela. No toca datos y puede repetirse:

   ```powershell
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "scripts/Reparar-ProcedimientosSesion.sql"
   ```

   Termina con una línea `SIGUIENTE PASO`. Inicie sesión y mire si el aviso sigue:
   - **El aviso desaparece y el script no pide migraciones:** ha terminado. No haga el paso 3.
   - **El aviso sigue, o el script pide migraciones,** y no mostró ningún `AVISO`: haga el paso 3 con los números que indicaba el aviso.
   - **El aviso sigue, o el script pide migraciones,** y mostró `AVISO` por una definición que no conoce: **pare y consulte a soporte.** Puede ser una corrección hecha para este gimnasio, y el paso 3 la reemplazaría.
   - **Responde que la base no tiene las migraciones 001 a 008:** haga el paso 3.
3. **Aplique las migraciones.** Antes, tenga en cuenta lo que cambian aunque ya estuvieran aplicadas:
   - **Procedimientos:** vuelven a la definición oficial. Se pierde cualquier cambio hecho a mano en ellos; si este gimnasio tiene alguno, consulte antes a soporte.
   - **Datos:** la 003 completa el nombre del socio en pagos que no lo tengan; la 006 marca qué pagos antiguos dieron vigencia (`AplicaVigencia`) y, solo si el DBA fijó su marca, corrige la fecha de registro de entradas antiguas; la 007 añade las emisiones que falten a cobros anulados y elimina las que contradicen un pago. No borran socios, pagos, visitas ni entradas. Para deshacerlo hace falta el respaldo del paso 1.

   Copie el bloque entero, ponga en `$desde` y `$hasta` el primer y el último número que indica el aviso, y péguelo:

   ```powershell
   & {
     $desde = 6
     $hasta = 15
     $servidor = '.\SQLEXPRESS01'
     $base = 'SistemaGimnasio'
     $carpeta = Join-Path (Get-Location).ProviderPath 'database\migrations'
     if (-not (Test-Path -LiteralPath $carpeta -PathType Container)) { throw "No se hizo nada: no existe $carpeta. Entre con cd en la carpeta del paquete y repita." }
     if ($desde -gt $hasta) { throw "No se hizo nada: revise los valores de desde y hasta." }
     $archivos = @(Get-ChildItem -LiteralPath $carpeta -Filter *.sql -File | Where-Object { $_.Name -match '^\d{3}_' -and [int]$_.Name.Substring(0, 3) -ge $desde } | Sort-Object Name)
     $faltan = @($desde..$hasta | ForEach-Object { '{0:000}' -f $_ } | Where-Object { $n = $_; @($archivos | Where-Object { $_.Name.StartsWith($n) }).Count -ne 1 })
     if ($faltan.Count -gt 0) { throw "No se hizo nada: faltan o sobran archivos de las migraciones $($faltan -join ', '). Use el paquete completo." }
     if (-not (Get-Command sqlcmd -CommandType Application -ErrorAction SilentlyContinue)) { throw "No se hizo nada: no se encuentra sqlcmd en este equipo." }
     foreach ($vuelta in 1..3) {
       $fallos = @()
       foreach ($f in $archivos) {
         $global:LASTEXITCODE = -1
         sqlcmd -S $servidor -E -d $base -b -C -i $f.FullName
         if ($LASTEXITCODE -ne 0) { $fallos += $f.Name }
       }
       if ($fallos.Count -eq 0) { Write-Host "Migraciones completas: $($archivos.Count) aplicadas."; return }
       Write-Warning "Vuelta $vuelta de 3: fallaron $($fallos -join ', ')"
     }
     throw "Las migraciones NO se completaron. No abra la aplicación y siga la guía."
   }
   ```

   **Es normal que las dos primeras vueltas muestren errores** (por ejemplo, `15151`): si se borró un procedimiento, una migración puede depender de otra posterior que lo repone. Cada una se aplica entera o no cambia nada. Solo cuenta el final:
   - **«Migraciones completas»:** siga con el paso 4.
   - **«No se hizo nada»:** corrija lo que dice el mensaje y repita.
   - **«NO se completaron»:** no abra la aplicación. Si el error es de conexión o el `50141` (ver abajo), corrija la causa y repita este paso. Con cualquier otro, restaure el respaldo del paso 1 ([OPERATIONS.md](OPERATIONS.md), sección 2.2) o consulte a soporte.
4. Inicie sesión: el aviso debe desaparecer.

> [!IMPORTANT]
> Si el paso 3 se interrumpe, **repítalo con los mismos números hasta ver «Migraciones completas», aunque el aviso ya no aparezca**. En una base incompleta, la 006 instala procedimientos que la 008 y la 010 sustituyen después. La aplicación comprueba que los objetos existen, no su versión, así que puede no avisar de un proceso a medias.

Si el aviso dice «incompleta», la migración está aplicada pero una de sus protecciones falta o no está activa: en la 011, el trigger `TR_Miembros_VersionHuellas`; en la 014, las restricciones `CK_Pagos_Periodos_Rango` y `CK_Pagos_Periodos_Coherente`, que también cuentan como inactivas si se reactivaron sin validar los pagos existentes. Aplíquelas de nuevo desde la indicada; si es la 011, reinicie además la aplicación en todos los puestos. Si la 014 falla con el error `50141`, hay pagos incoherentes guardados mientras faltaba esa protección: el mensaje dice cuántos y el id del primero, y no se cambia nada hasta que se corrijan. Si dice «sin permiso», los objetos existen pero la cuenta de la aplicación no puede usarlos: haga lo mismo desde la primera indicada y ejecute después `scripts/Configure-SqlLeastPrivilege.sql`. Si la comprobación no puede hacerse (por ejemplo, por un corte de red), no se muestra ningún aviso y el inicio de sesión continúa.

**Qué hace la reparación.** Las migraciones deducen qué versión hay instalada a partir de `usp_SesionOperador_ValidarEnTransaccion`, `usp_SesionOperador_Abrir` y `usp_Asistencia_RegistrarContingencia`. Si se borra uno en una base que ya tiene la 008, fallan sin reponerlo. `scripts/Reparar-ProcedimientosSesion.sql` crea los que faltan, con sus permisos. Uno que ya existe solo lo sustituye si es exactamente la versión anterior de una migración; si no lo reconoce, muestra `AVISO` y no lo toca. Además comprueba si un intento anterior dejó otros procedimientos en la versión de la 006: el aviso no lo detecta, así que en ese caso pide hacer el paso 3 aunque el aviso desaparezca.

**Lo que el aviso no detecta:**
- La versión de un procedimiento, salvo la 016 ejecutada sin la 017 después, que sí se avisa como falta de la 017. La cuenta de la aplicación (`rl_GymAppRuntime`) solo puede saber si existe, no si es una definición anterior. Es una limitación aceptada: por eso, si empieza a aplicar migraciones, hay que completarlas.
- La falta de la 015, porque esa cuenta tampoco ve los índices de `dbo.SesionesOperador`. Todo funciona sin ella, pero dos cambios de contraseña, restablecimientos o bajas de cuenta a la vez pueden interbloquearse (error `1205`): uno se revierte entero y hay que repetirlo.

---

## 2. Detección y Fallos del Lector DigitalPersona U.are.U 4500

### 2.1. El Lector no Enciende la Luz Roja y la App no Detecta Hardware
```text
Mensaje en UI: "Lector no conectado" o "No se encontraron lectores de huella compatibles."
```
En la recepción, pase el ratón sobre «Lector no detectado» en la cabecera para ver el motivo completo (por ejemplo, `Unable to load DLL`).

#### Árbol de Diagnóstico
```mermaid
flowchart TD
    A["Lector no detectado"] --> B{"¿Figura en Administrador de Dispositivos?"}
    B -- No --> C["Revisar conexión física USB.\nConectar a puerto USB 2.0/3.0 directo sin HUB pasivo."]
    B -- Sí, pero con signo amarillo --> D["Falta driver de DigitalPersona.\nInstalar paquete oficial DigitalPersona RTE (x86/x64)."]
    B -- Sí, correcto sin alertas --> E{"¿Lanza DllNotFoundException al abrir la app?"}
    E -- Sí --> F["Las DLLs nativas C++ no están en System32/SysWOW64.\nReinstalar DigitalPersona RTE con permisos de Admin."]
    E -- No --> G["El puerto USB fue bloqueado o tomado exclusivamente por otra app.\nCerrar software competidor o reiniciar servicio."]
```

1. **Inspección en Administrador de Dispositivos (`devmgmt.msc`):**
   - Busque el dispositivo con Hardware ID `USB\VID_05BA&PID_000A`.
   - Si figura bajo *Otros dispositivos* como dispositivo desconocido, instale el instalador oficial de HID Global / DigitalPersona RTE.
2. **Puertos USB con Ahorro de Energía:**
   - En laptops o terminales todo en uno, Windows puede suspender la alimentación del puerto USB.
   - En `devmgmt.msc` > *Controladoras de bus serie universal* > *Concentrador raíz USB* > Propiedades > *Administración de energía*, desmarque la opción *"Permitir que el equipo apague este dispositivo para ahorrar energía"*.

---

### 2.2. Códigos de Error del SDK: `DP_DEVICE_FAILURE` y `DP_INVALID_DEVICE`
- **`DP_DEVICE_FAILURE`:** El hardware experimentó un fallo interno de comunicación, habitualmente provocado por una caída súbita de voltaje en el bus USB.
- **`DP_INVALID_DEVICE`:** El lector fue desconectado físicamente mientras una sesión asíncrona de captura (`CaptureAsync`) estaba en progreso.

#### Comportamiento Defensivo del Sistema (Fase 3):
En la Fase 3 se incorporó tolerancia a desconexión en [FingerprintManager.cs](../BiometricApp/BiometricApp/BiometricApp/FingerprintManager.cs):
- La aplicación **no se bloquea ni se cierra**.
- Se atrapa la excepción de hardware de forma segura.
- Se cancela la captura en curso y se liberan los bitmaps GDI+ pendientes sin fugas de memoria.
- Para restablecer el lector: simplemente desconecte y vuelva a conectar el cable USB; la recepción lo vuelve a buscar sola (a los 2, 4, 8… y después cada 30 segundos) y reanuda la lectura. En un alta o en la huella de un socio, pulse el botón de repetir la captura. Si el lector no estaba conectado al abrir la recepción, ciérrela y vuelva a abrirla.

---

## 3. Reconocimiento de Huellas y Rechazo Falso (FRR)

### 3.1. Dedo Colocado pero Mensaje "Huella no reconocida"

#### Causas Físicas y Ambientales
1. **Prisma Sucio o Manchado:** Residuos de grasa de usuarios previos dispersan la luz del LED interno, provocando una imagen borrosa sin crestas nítidas.
   - *Solución:* Limpie el prisma con un paño de microfibra y alcohol isopropílico al 70%.
2. **Luz Solar Incidente:** Si el sensor recibe luz solar directa, los rayos infrarrojos saturan el sensor óptico CMOS.
   - *Solución:* Reubique el sensor o coloque una pantalla que bloquee la luz solar directa.
3. **Piel Excesivamente Reseca (Efecto Tiza/Magnesio):** En gimnasios de levantamiento de pesas o calistenia, los usuarios con magnesio o piel muy seca producen capturas de bajo contraste.
   - *Solución:* Pida al socio que frote la yema de su dedo contra su frente o dorso para aportar una pequeña capa de lípidos naturales antes de posar el dedo.

#### Causas de Software y Datos
1. **Mala Calidad del Enrolamiento Original:**
   - Si durante el alta del socio en [frmDBEnrollment.cs](../BiometricApp/BiometricApp/BiometricApp/frmDBEnrollment.cs) el operador aceptó lecturas descentradas o apresuradas, la plantilla FMD consolidada tendrá pocas minucias.
   - *Solución:* Ingrese a **Miembros** > Seleccione al socio > en la fila **Huella** de su ficha pulse **Reemplazar** ([FormHuella.cs](../Sistema_Gimnasio/FormHuella.cs)), confirme y ejecute con calma las 4 lecturas requeridas. La huella anterior sigue funcionando hasta que se guarda la nueva.
2. **Socio Identificado pero Acceso Denegado:**
   - La pantalla muestra el nombre del socio pero indica "Acceso Denegado / Membresía Vencida".
   - *Explicación:* El reconocimiento biométrico 1:N fue **100% exitoso**, pero la regla de negocio evaluó que `estado != 'Activo'` o `fechaFin < DateTime.Now`.
   - *Solución:* Diríjase al módulo de cobranza ([PagoButWindow.xaml.cs](../Sistema_Gimnasio/PagoButWindow.xaml.cs)) y registre la renovación del plan.

---

## 4. Desincronización de Datos y Comportamiento de `BiometricCache`

### 4.1. El Socio Renovó su Pago pero el Lector Sigue Reportándolo como Vencido
En la Fase 3, la caché biométrica in-memory almacena un snapshot inmutable para máxima velocidad.

#### Ciclo de Actualización Normal
Cuando se registra un pago en `PagoButWindow.xaml.cs` o se edita un miembro en `FormEditar.cs`:
1. La capa de negocio invoca el contrato neutro [NotificadorCambioMiembro](../Gym_System.Core/Gym_System.Core/NotificadorCambioMiembro.cs).
2. [App.xaml.cs](../Sistema_Gimnasio/App.xaml.cs) dispara `BiometricCache.Invalidar()`.
3. La caché incrementa su contador interno de versión (`_version++`) y marca `_necesitaRecarga = true`.
4. En el siguiente escaneo físico en la puerta, la caché detecta el cambio de versión y recarga el registro desde la base de datos de manera atómica.

Los cambios de huella hechos en **otro puesto** llegan por la base: cada lectura compara `dbo.VersionHuellas` (migración 011) y recarga si cambió. Si no puede consultarla en unos 3 segundos, no identifica a nadie y muestra «datos no disponibles». Cuando toca recargar las plantillas, se suman hasta 3 segundos para conectar, 3 para la versión y 10 para la consulta de plantillas: con la base muy lenta el aviso puede tardar unos 16 segundos. Los 10 segundos no son un tope del total; tarda más si hay que repetir la carga porque las huellas cambian mientras se leen o si espera a otra recarga en curso.

#### Al registrar una huella aparece «ya está registrada con otro socio»
El dedo coincide con la huella de otro socio. Use otro dedo. Si el socio tiene un registro duplicado, administración debe revisar y eliminar el sobrante; la pantalla no indica de quién es.

#### Al registrar una huella aparece «No se puede leer la huella guardada de: miembro #…»
La huella guardada de ese socio está dañada. Sin compararla no se puede descartar que la nueva sea la misma, así que no se guarda ninguna otra. Reemplace la huella de ese socio desde su ficha y repita el registro.

#### Al registrar una huella aparece «No se pudo completar la comparación con la huella de: miembro #…» o «Repite la captura»
Las huellas guardadas se leen bien, pero falló la comparación con la recién capturada. No significa que el registro del socio esté dañado: repita la captura. Si vuelve a pasar con varias capturas, avise a administración con el número de socio que muestra el aviso.

#### Al registrar una huella aparece «El lector sigue ocupado»
El lector rechazó varios intentos seguidos de pedir la captura.

1. **Si la captura se queda siempre en 1/4** con el lector U.are.U 4500, la causa puede ser la propia aplicación: en las versiones anteriores al arreglo de la issue #91, tras el primer toque trataba su propia captura como si fuera de otro programa. Desconectar el lector o cerrar programas no lo resuelve; actualice la aplicación.
2. En una versión con ese arreglo, el aviso indica que el lector está ocupado de verdad: otro programa lo usa o el dispositivo no quedó libre. Cierre otros programas que lo usen o desconéctelo y vuelva a conectarlo, y repita la captura.

Al repetir la captura, o al volver a la recepción después de un alta, espere un par de segundos antes de poner el dedo: la aplicación cierra la captura anterior y vuelve a abrir el lector, y un toque en ese intervalo no cuenta.

Si en cambio aparece «El lector no terminó de cerrarse» o «El lector no terminó de abrirse», el dispositivo o su controlador no responden: desconéctelo y vuelva a conectarlo.

- **En la recepción** no hay que hacer nada más: en cuanto el controlador responde, vuelve a leer sola (puede tardar hasta unos 30 segundos).
- **En un alta o en la huella de un socio**, si aparece «El lector está tardando en abrirse», no hace falta pulsar nada: la captura empieza sola cuando el lector se abre y el aviso cambia a «Coloque su dedo (1/4)». Con cualquier otro aviso del lector, pulse «Repetir captura».
- **Si un minuto después de reconectarlo sigue igual**, el controlador se quedó bloqueado y la aplicación no puede recuperarlo sin riesgo: ciérrela y vuelva a abrirla. Si tampoco basta, reinicie el equipo. Mientras tanto puede registrar las entradas a mano.

#### Al registrar una huella aparece «No se pueden leer las huellas guardadas de: miembro #…, #…»
Hay varias huellas guardadas que no se pueden leer. Ni repetir la captura ni reemplazarlas una a una desde la ficha funciona: cada reemplazo se detiene en las demás. Administración debe:
1. Probar el registro en otro puesto. Si allí funciona, falta o está dañado el runtime de DigitalPersona en este equipo: reinstálelo (sección 2).
2. Si falla en todos los puestos, los registros están dañados en la base. Haga un respaldo y recupere esas huellas de uno anterior; si no es posible, quien administra SQL Server deja en `NULL` la columna `huella` de los socios que indica el aviso (y solo de esos). El aviso muestra cinco como máximo: si dice «y otros», repita hasta que desaparezca.
3. Registre de nuevo la huella de esos socios desde su ficha.

#### Diagnóstico ante Retrasos
- **¿Ocurrió un error transitorio de red SQL?**
  Si la base de datos se reinició o tuvo un microcorte justo al momento de la verificación, `BiometricCache` entra en estado de enfriamiento (`EnCooldown = true`) durante 5 segundos para proteger el hilo del hardware contra bloqueos y saturación de conexiones.
- **Acción:** Espere 5 segundos a que expire el cooldown de protección y repita el escaneo. La caché completará la recarga automáticamente.
- Alternativamente, cierre y vuelva a abrir la ventana de [SistemaAcceso.xaml](../Sistema_Gimnasio/SistemaAcceso.xaml.cs) para forzar un ciclo limpio de inicialización.

---

## 5. Problemas de Compilación y Entorno de Desarrollo

### 5.1. Error MSB3245: "No se pudo resolver esta referencia: DPUruNet..."
```text
warning MSB3245: No se pudo resolver esta referencia. No se encuentra el ensamblado "DPUruNet".
error CS0246: El nombre del tipo o del espacio de nombres 'DPUruNet' no se encontró
```

#### Causa
Los archivos de proyecto `.csproj` buscan los ensamblados del SDK en la ruta relativa `libs/`. Si las DLLs fueron eliminadas o movidas, el compilador fallará.

#### Mitigación
1. Verifique que los 4 archivos existan físicamente en la carpeta `libs/`:
   - `libs/DPUruNet.dll`
   - `libs/DPCtlUruNet.dll`
   - `libs/DPXUru.dll`
   - `libs/DPCtlXUru.dll`
2. Ejecute el script de validación estática:
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/verify-reproducibility.ps1
   ```
   *El Check C validará la presencia de las referencias y de los archivos en disco.*

---

### 5.2. Paquetes NuGet Faltantes al Clonar el Repositorio
```text
error CS0246: El nombre del tipo o del espacio de nombres 'MahApps' no se encontró
error CS0246: El nombre del tipo o del espacio de nombres 'NodaTime' no se encontró
```

#### Mitigación
Restaure los paquetes NuGet con MSBuild indicando explícitamente la directiva `RestorePackagesConfig`:
```powershell
msbuild Sistema_Gimnasio.sln /t:restore /p:RestorePackagesConfig=true
```

---

### 5.3. Invocación Correcta de MSBuild en Windows
Si el comando genérico `msbuild` no se reconoce en su terminal, utilice la ruta canónica de Visual Studio 2022 / 2026:
```powershell
& "C:\Program Files\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\MSBuild.exe" Sistema_Gimnasio.sln /p:Configuration=Debug
```
*O en instalaciones con Build Tools:*
```powershell
& "C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\MSBuild.exe" Sistema_Gimnasio.sln /p:Configuration=Debug
```

---

## 6. Instalación, Actualización y Reversión (`Install-Gym.ps1`)

Cada ejecución de [scripts/Install-Gym.ps1](../scripts/Install-Gym.ps1) deja dos archivos:

- `<InstallRoot>\logs\install-<fechaUTC>.log`: transcripción completa de la ejecución.
- `<InstallRoot>\estado\registro-puesto-<fechaUTC>.json`: verificación inicial, con cada comprobación marcada como `OK`, `AVISO` o `ERROR`.

El estado de la instalación (versión activa, versión previa, respaldo previo a la migración e historial) está en `<InstallRoot>\estado\instalacion.json`.

### 6.1. Códigos de salida

| Código | Significado | Qué hacer |
| :--- | :--- | :--- |
| `0` | Operación completada; el diagnóstico no tiene errores. | Nada. Los `AVISO` (p. ej. el lector desconectado) no bloquean la operación. |
| `1` | Operación cancelada o fallida (falla cerrada). | Lea el mensaje `[ERROR]` y la transcripción. La versión activa no cambió. |
| `2` | Operación completada, pero el diagnóstico tiene errores. | Revise las comprobaciones `ERROR` del registro del puesto antes de operar. |

### 6.2. Mensajes frecuentes

| Mensaje | Causa | Solución |
| :--- | :--- | :--- |
| `Paquete alterado o incompleto ... SHA-256 no coincide` / `Falta el archivo de verificación SHA-256` | Falta el `.zip.sha256`, el `.zip` se dañó o hay archivos alterados/ocultos no declarados en el manifiesto. | Descargue juntos el `.zip` y el `.zip.sha256` desde la CI sin añadir ni modificar archivos. |
| `Validación del SDK DigitalPersona fallida` | Faltan DLL o su versión de ensamblado / SHA-256 no coincide exactamente con `manifest.json`. | Obtenga las DLL oficiales exactas (`vendor-sdk\LEEME.txt`) y repita con `-VendorSdkPath`. |
| `La base [SistemaGimnasio] no existe` | La instancia es incorrecta o es la primera instalación. | Verifique `-ServerInstance`. Si es la primera instalación, use `-InitializeDatabase`. |
| `Se requiere -BackupDirectory` / `En modo red ... ruta UNC compartida` | Falta `-BackupDirectory` o se indicó una ruta local en modo red. | En monopuesto use una carpeta NTFS restringida; en modo red use una ruta UNC compartida (`\\servidor\recurso\...`) accesible por SQL y el puesto. |
| `ERROR DE SEGURIDAD DE DESTINO` / `No se pudo asegurar la ACL restringida` | `InstallRoot` o `-BackupDirectory` tiene permisos amplios (`Everyone`, `Users`, herencia) o falta elevación de Administrador. | Ejecute como Administrador y restrinja las ACL NTFS de `-BackupDirectory` (`-BackupAllowedPrincipals`). |
| `La cadena GymDbConnection ... apunta a la instancia/base ... distinta` | `Sistema_Gimnasio.exe.config` y `-ServerInstance` apuntan a instancias o bases distintas. | Corrija `-ServerInstance` o la configuración de la app antes de actualizar. |
| `Backup-Database.ps1 terminó con código ...` | El respaldo, la ACL (`-AllowedAclPrincipals`) o `RESTORE VERIFYONLY` falló; consulte [OPERATIONS.md](OPERATIONS.md). | Corrija los permisos o el espacio de `-BackupDirectory`. No se migró nada. |
| `Migración fallida` / `Activación fallida; la base y las carpetas fueron compensadas` | Una migración falló o un archivo en `app\` estaba bloqueado al renombrar. | Cierre la aplicación/procesos que usen `app\`, revise la transcripción y reintente; base y app siguen alineadas en la versión previa. |
| `No se encontró sqlcmd.exe` | Faltan las herramientas de línea de comandos de SQL Server. | Instálelas o indique `-SqlcmdPath`. |
| `No hay versión previa conservada` / `No hay un respaldo previo a la migración registrado` | Se pidió `-Rollback` sin `app.anterior` o sin registro de respaldo correspondiente a la versión activa. | Reinstale la versión deseada con su paquete (o use `-SkipDatabase` solo si busca revertir explícitamente solo los binarios). |
| `RESTORE HEADERONLY indica ... restauración rechazada` / `está ONLINE con FamilyGUID ... distinto` | El `.bak` corresponde a otra instancia SQL (`@@SERVERNAME`) u otra base (`FamilyGUID`/`BindingID`). | Verifique `-ServerInstance` y que el respaldo corresponda a la base destino. |
| `Compensación incompleta ... ejecute Install-Gym.ps1 -RecoverOnly` | Falló una operación y también su compensación (p. ej. no se pudo devolver una carpeta a `app`). `operacionEnCurso` se conserva con fase `compensacion_incompleta` y el detalle. | Corrija la causa (cierre procesos, libere archivos, revise permisos) y ejecute `-RecoverOnly`. |
| `La cuenta del servicio SQL Server no pudo escribir la sonda de respaldo` / `no ven el mismo directorio de respaldos` | La cuenta del **servicio** SQL Server no puede escribir en `-BackupDirectory`, o el servicio y el puesto no ven la misma carpeta. | Conceda escritura a la cuenta del servicio en la carpeta (y en el recurso compartido en modo red) y use la misma ruta UNC en ambos lados. |
| `afecta a la base ... con -SkipDatabase no se puede recuperar` | Se pidió `-RecoverOnly -SkipDatabase` con una operación pendiente que modifica SQL. | Ejecute `-RecoverOnly` sin `-SkipDatabase`. |
| `Compensación incompleta ... la base ... no se restaura ni se elimina` | La base cambió después de empezar la operación pendiente, o no se puede comprobar (permisos, base no disponible, operación de un instalador anterior). El mensaje dice qué encontró. | Lo habitual es conservar la base: `-RecoverOnly -SkipDatabase` y después instale un paquete igual o más reciente que el de los demás puestos ([DEPLOYMENT.md](DEPLOYMENT.md), sección 10.6). |
| `revertir a ... descartaría esos cambios` | Se pidió `-Rollback` y la base cambió después de la actualización. No se cambió nada. | Siga con la versión actual o instale una corregida. Para perder esos datos a sabiendas, cierre la aplicación en todos los puestos y repita con `-ConfirmarPerdidaDatos` y el código que muestra el mensaje; quedan en el respaldo de seguridad. |
| `cambió mientras se respaldaba` / `cambió después de comprobar qué se perdería` | Alguien trabajó en la aplicación durante la operación. Se canceló sin cambios. | Cierre la aplicación en todos los puestos y repita. |
| `la base pudo quedar cerrada a la aplicación (RESTRICTED_USER)` | El instalador se detuvo y no pudo reabrir la base. | Compruebe que es la base de esa operación, ejecute el comando `ALTER DATABASE ... SET MULTI_USER` que muestra el mensaje y después `-RecoverOnly`. |
| `La base ... está OFFLINE y no se da por reabierta` | Al cerrar o completar una operación pendiente, la base no estaba en línea y no se pudo comprobar su identidad. La operación se conserva. | Compruebe que es la base correcta, ejecute el comando `SET ONLINE` que muestra el mensaje y repita `-RecoverOnly`: el instalador la comprueba y la reabre. |
| `No se encuentra la base ... y no se da por reabierta` | Alguien renombró, separó o eliminó la base con una operación pendiente. La operación se conserva. | Localice la base, devuélvale su nombre y repita `-RecoverOnly`. Solo si ya no existe, siga lo que indica el mensaje. |
| `Se perdió el bloqueo de migración` | Se cortó la conexión con SQL Server durante la operación; el instalador no sigue migrando sin el bloqueo. | Compruebe la red y el servicio SQL. Si quedó una operación pendiente, ejecute `-RecoverOnly`; después repita la instalación. |

### 6.3. Diagnóstico del puesto (`-DiagnoseOnly`)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -DiagnoseOnly
```

| Comprobación con `ERROR`/`AVISO` | Interpretación |
| :--- | :--- |
| `.NET Framework 4.8` | Instale .NET Framework 4.8 desde el canal oficial de Microsoft. |
| `SDK fabricante ... Versión de ensamblado distinta` | Las DLL no corresponden a la versión del SDK con la que se compiló. Use las indicadas en `manifest.json`. |
| `Lector U.are.U 4500` en `AVISO` | El lector no está conectado o no se reconoce; ver sección 2.1 (`USB\VID_05BA&PID_000A`). |
| `RTE/driver DigitalPersona` en `AVISO` | Falta el RTE del fabricante; ver [DEPLOYMENT.md](DEPLOYMENT.md), sección 6. |
| `Compatibilidad lector/arquitectura` en `AVISO` | No hay bibliotecas nativas (`dpfpdd.dll`, `dpfj.dll`) para los bits del proceso. `AnyCPU-32BitPreferred` o `x86` usan las de 32 bits (`SysWOW64` en Windows x64). En Windows x64 instale el RTE x64, que trae las de 64 y las de 32 bits. |
| `Conexión SQL con la cadena de la aplicación` | Ver secciones 1.1 y 1.2. La prueba usa exactamente la cadena de `Sistema_Gimnasio.exe.config`. |
| `El paquete es anterior a la base` | La base ya tiene migraciones más recientes que las del paquete. Instale un paquete igual o más reciente, o use `-Rollback`. No se cambió nada. |
| `Otro puesto está instalando, actualizando o revirtiendo la base` | Hay otra operación del instalador en curso sobre la misma base. Espere a que termine y vuelva a intentarlo. No se cambió nada. |
| Error SQL `50110` | Un paquete o script anterior intentó reinstalar los procedimientos de cobro sin sesión y la base lo rechazó. Use un paquete igual o más reciente. |
| Error SQL `50158` o «la aplicación de este puesto es de una versión anterior» al vender | La base tiene la 017 y la aplicación de ese puesto es anterior. No se cobró nada. Actualice la aplicación. |
| `Migraciones detectadas` | La base no tiene 001..005, la 010 (sin ella no se puede cobrar ni anular), la 011 (sin ella no se pueden registrar huellas), la 013 (Configuración y limpieza), la 014 (sin ella solo se puede cobrar un periodo por pago), la 016 (sin ella no se pueden vender productos) o la 017 (sin ella Ventas no cobra; también falta si se volvió a ejecutar la 016 sin la 017 después). La 014 tampoco cuenta si `CK_Pagos_Periodos_Rango` o `CK_Pagos_Periodos_Coherente` falta, está deshabilitada o se reactivó sin validar. Reinstale con el paquete o aplique `database/migrations` como indica la sección 1.4. La 015 es opcional: se muestra si está, si falta (`AVISO`) o si la cuenta no puede comprobarla, y no cambia este resultado. |
| `Aviso de cambios de huella entre puestos` | El trigger `TR_Miembros_VersionHuellas` falta o está deshabilitado y otros puestos seguirían aceptando huellas retiradas. Reaplique `database/migrations/011_version_huellas.sql` y reinicie la aplicación en todos los puestos. |
| `Privilegios de la cuenta que ejecuta el diagnóstico` en `AVISO` | Es lo esperado al instalar como DBA. La recepción **nunca** debe operar con esa cuenta. |

### 6.4. Reversión (`-Rollback`) y recuperación tras interrupción (`-RecoverOnly`)

- Cierre la aplicación en todos los puestos antes de revertir: la restauración usa `SINGLE_USER WITH ROLLBACK IMMEDIATE` y desconecta las sesiones abiertas.
- Antes de ejecutar `RESTORE`, `Install-Gym.ps1` persiste el respaldo de seguridad (`ultimoRespaldoSeguridadReversion`, creado con `-SkipRetention`) y `operacionEnCurso` en `estado\instalacion.json`.
- Si falla la activación de carpetas (p. ej. archivo bloqueado), el script compensa automáticamente re-restaurando el respaldo de seguridad y conservando `app` y `app.anterior` en la versión previa.
- Si el proceso o la red se interrumpen en cualquier punto, `operacionEnCurso` conserva la última fase registrada (`preparado`, `migrando`/`restaurando_base`, `base_migrada`/`base_restaurada`, `activando_app` con cada renombrado, `app_activada`). Al ejecutar `Install-Gym.ps1 -RecoverOnly` (o al repetir `-Rollback`/actualización), el instalador decide por esa fase y por la **versión real de `app`** (sus binarios comparados con el manifiesto): si la base y `app` ya están en la versión de destino, **completa** la operación; si no, deshace los renombrados, comprueba que `app` es la versión de origen y **re-restaura el respaldo registrado** (aunque la base haya quedado en `SINGLE_USER` o `RESTORING`), devolviéndola a `ONLINE` y `MULTI_USER`.
- `-RecoverOnly -SkipDatabase` no limpia una operación pendiente que afecte a SQL: falla y la conserva, salvo que una recuperación previa se detuviera para no perder datos o porque el respaldo no se podía usar.
- Los movimientos registrados después de la actualización solo quedan en el respaldo de seguridad (`ultimoRespaldoSeguridadReversion` en `instalacion.json`). Para recuperarlos, use un simulacro aislado ([scripts/restore-drill.sql](../scripts/restore-drill.sql)) y no restaure sobre producción.
