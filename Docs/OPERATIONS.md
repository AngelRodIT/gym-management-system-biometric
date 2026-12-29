# Manual de Operación, Respaldos y Mantenimiento — Sistema Gimnasio

> [!NOTE]
> **Documento Operativo — Fase 4.** Esta guía define las políticas de respaldos, procedimientos de restauración, mantenimiento preventivo de la base de datos y mejores prácticas para la conservación del hardware biométrico y la caché en memoria.

---

## 1. Estrategia Integral de Respaldos (Backups)

La continuidad operativa del gimnasio y la integridad de su información contable y biométrica dependen de una disciplina estricta de copias de seguridad.

### 1.1. Modelo de Recuperación de SQL Server: `SIMPLE` Recomendado

En Microsoft SQL Server, el modelo de recuperación (*Recovery Model*) define cómo se gestiona el registro de transacciones (*Transaction Log* o archivo `.ldf`):

- **Modelo `FULL` (Completo):** Mantiene todas las transacciones en el log hasta que se realice un respaldo explícito del log de transacciones. En una estación de trabajo de gimnasio que no cuenta con un DBA dedicado ejecutando respaldos de log cada 15 minutos, el archivo `.ldf` crecerá indefinidamente hasta agotar el espacio en disco y detener el servicio.
- **Modelo `SIMPLE` (Simple) [RECOMENDADO]:** Reutiliza automáticamente el espacio del log de transacciones tras cada punto de control (*checkpoint*), manteniendo el archivo `.ldf` en un tamaño reducido y predecible. Permite restaurar al momento del último respaldo completo o diferencial.

Para verificar y configurar el modelo de recuperación en la base de datos `SistemaGimnasio`:
```sql
USE master;
GO
ALTER DATABASE [SistemaGimnasio] SET RECOVERY SIMPLE;
GO
```

### 1.2. Esquema de Respaldos y Frecuencia

| Tipo de Respaldo | Frecuencia | Momento Sugerido | Propósito |
| :--- | :--- | :--- | :--- |
| **Completo (Full)** | Diario | Al cierre de caja / fin de jornada | Copia integral de todas las tablas, esquemas e índices. |
| **Diferencial (Opcional)**| Cada 4 a 6 horas | Durante el cambio de turno | Registra únicamente los cambios desde el último respaldo completo. |

### 1.3. Script Seguro de Respaldo Parametrizado

El repositorio incluye el script seguro de respaldo en:
[scripts/backup-database.sql](../scripts/backup-database.sql)

**Características de Seguridad y Guardrails:**
- **No se ejecuta por defecto:** Requiere obligatoriamente el parámetro `$(BackupFolder)` y falla cerrado si este no se suministra o si la base `[SistemaGimnasio]` no existe o no está `ONLINE`.
- **Sin rutas hardcodeadas:** No asume rutas por defecto en `Program Files` ni carpetas de usuarios específicos.
- **No sobreescritura accidental:** Emplea `NOFORMAT, NOINIT` y genera nombres de archivo únicos con marca de tiempo ISO y sufijo GUID para evitar sobrescribir respaldos existentes.
- **Integridad verificada con propagación estricta de errores:** Ejecuta `BACKUP DATABASE ... WITH CHECKSUM` y a continuación `RESTORE VERIFYONLY ... WITH CHECKSUM` dentro de `TRY/CATCH` con `THROW`, emitiendo los marcadores `BACKUP_FILE=...` y `BACKUP_VERIFIED=OK` únicamente si ambas operaciones concluyen sin error.

**Ejecución Segura vía SQLCMD (Windows PowerShell; requiere `-b` y carpeta explícita):**
```powershell
$env:BackupFolder = "D:\Backups\Gym"
sqlcmd -S .\SQLEXPRESS01 -E -b -C -f 65001 -i "scripts/backup-database.sql"
```

> [!WARNING]
> Use siempre el modificador `-b` en `sqlcmd` para que cualquier error SQL o variable faltante aborte la ejecución con código de salida distinto de cero (`ERRORLEVEL = 1`). La ejecución sin definir `BackupFolder` (como variable de entorno `$env:BackupFolder` o mediante `-v`) fallará de manera cerrada con un error crítico para evitar la creación de archivos en ubicaciones no deseadas. En Windows PowerShell 5.1 se recomienda pasar la ruta por `$env:BackupFolder` en lugar de `-v BackupFolder="D:\..."`, porque las rutas con letra de unidad (`:`) en `-v` fallan con `Invalid argument`. Consulte la nota de compatibilidad de `-C` y `-f 65001` en la sección 2.1 si utiliza otra versión de `sqlcmd`.

### 1.4. Automatización con PowerShell, Verificación Previa y Gestión de Retención

Para programar respaldos diarios desatendidos con verificación obligatoria antes de depurar copias obsoletas, utilice el script:
[scripts/Backup-Database.ps1](../scripts/Backup-Database.ps1)

**Regla de Seguridad (Fallo Cerrado antes de Retención):**
La política de retención **nunca se ejecuta** salvo que se cumplan todas las condiciones siguientes:
1. `sqlcmd.exe` existe en el sistema (PATH, rutas estándar de SQL Server o `-SqlcmdPath`). Si falta `sqlcmd.exe`, la tarea falla con código distinto de cero y conserva todas las copias anteriores.
2. `sqlcmd.exe` se invoca con `-b` y finaliza con código de salida `0`.
3. La salida confirma `BACKUP_VERIFIED=OK` y `BACKUP_FILE=<ruta>` emitidos tras `RESTORE VERIFYONLY ... WITH CHECKSUM`.
4. El archivo `.bak` reportado existe físicamente dentro de `-BackupDirectory` con tamaño mayor a `0` bytes.
5. El archivo recién generado se excluye explícitamente de la depuración por antigüedad.

**Uso:**
```powershell
# Simulación segura (WhatIf no crea directorios, no ejecuta sqlcmd, no escribe bitácora ni elimina .bak):
powershell -ExecutionPolicy Bypass -File scripts/Backup-Database.ps1 -ServerInstance ".\SQLEXPRESS01" -BackupDirectory "D:\Backups\Gym" -WhatIf

# Ejecución real recomendada (con verificación de ACL restringida y bitácora operativa):
powershell -ExecutionPolicy Bypass -File scripts/Backup-Database.ps1 `
    -ServerInstance ".\SQLEXPRESS01" `
    -BackupDirectory "D:\Backups\Gym" `
    -RetentionDays 14 `
    -RequireRestrictedAcl `
    -LogPath "D:\Backups\Logs\gym-backup.log"
```

**Parámetros y Guardrails:**
- `-ServerInstance`: Instancia de SQL Server (por defecto `.\SQLEXPRESS01`).
- `-DatabaseName`: Base de datos objetivo (`SistemaGimnasio`; falla cerrado si se indica otro nombre).
- `-BackupDirectory`: Carpeta obligatoria donde se depositan los `.bak`. Valida la sintaxis de la ruta (y rechaza comillas) y resuelve una única ruta absoluta con base en la ubicación actual de PowerShell (`$PWD.Path`) al inicio, reutilizándola para `sqlcmd`, ACL y retención sin crear directorios prematuramente.
- `-RetentionDays`: Días que se conservan los archivos antes de ser depurados automáticamente (por defecto `14`, mínimo `1`).
- `-SqlcmdPath`: Ruta explícita opcional a `sqlcmd.exe` (útil en instalaciones personalizadas o pruebas negativas controladas).
- `-LogPath`: Archivo opcional para bitácora UTC de resultados (no se modifica bajo `-WhatIf`).
- `-AlertScriptPath`: Script PowerShell opcional que se invoca únicamente ante fallo real para notificar al responsable (recibe `-Subject`, `-Message`, `-ServerInstance`, `-DatabaseName`, `-TimestampUtc`; no se invoca bajo `-WhatIf`). Si un fallo ocurre durante la retención tras haber borrado alguna copia previa, la alerta detalla con exactitud qué archivos se eliminaron, cuál falló y cuáles permanecen en disco.
- `-RequireRestrictedAcl`: Falla de forma cerrada antes de respaldar o depurar si no puede inspeccionarse la ACL NTFS (error de `Get-Acl`) o si la carpeta de destino concede permisos `Allow` a `Everyone`, `BUILTIN\Users` o `Authenticated Users`.
- `-AllowedAclPrincipals`: Lista blanca de cuentas de servicio (nombres o SIDs separados por `;`). Con ella, además de `SYSTEM` y `Administradores` **ninguna** otra cuenta puede tener permisos `Allow` en el destino y la herencia debe estar deshabilitada; junto con `-RequireRestrictedAcl` la tarea falla cerrada antes de respaldar si no se cumple.
- `-StatusPath`: Archivo JSON de estado (`status` = `OK`/`FAILED`, `timestampUtc`, `backupFile`, `backupBytes`, `elapsedSeconds`, `detail`) reescrito en cada corrida real. Permite comprobar la antigüedad del último respaldo verificado (RPO) desde un monitor externo.
- `-AlertConfigPath`: Configuración del notificador (JSON **fuera** del repositorio) que se entrega a `-AlertScriptPath` como `-ConfigPath`.
- `-WhatIf`: Simula todas las acciones (`New-Item`, `sqlcmd`, `Remove-Item`) bajo `ShouldProcess`, garantizando cero modificaciones al sistema de archivos, a la base de datos y al Visor de Eventos.

### 1.5. Política de Retención, Regla 3-2-1, Acceso Restringido y Custodia de Claves

- **Regla 3-2-1 Adaptada:**
  - **3 copias** de los datos (la base de datos activa y 2 respaldos).
  - **2 soportes distintos** (el disco local del servidor/PC y un medio extraíble o almacenamiento en red).
  - **1 copia fuera de la estación principal** (disco externo USB rotativo o sincronización segura en almacenamiento cifrado).
- **Permisos SQL Requeridos (mínimo real y riesgo de `CREATE DATABASE`):**
  - **`db_backupoperator` por sí solo NO basta para el flujo verificado:** aunque `BACKUP DATABASE [SistemaGimnasio]` únicamente requiere pertenencia al rol de base de datos `db_backupoperator`, `scripts/backup-database.sql` ejecuta de inmediato `RESTORE VERIFYONLY ... WITH CHECKSUM`. A partir de SQL Server 2008, Microsoft exige el permiso **`CREATE DATABASE`** (a nivel de `master`, incluido en `dbcreator` y `sysadmin`) para ejecutar `RESTORE VERIFYONLY` y cualquier sentencia `RESTORE *ONLY`. Una cuenta que solo tenga `db_backupoperator` fallará en el paso de verificación.
  - **Mínimo real para la cuenta dedicada de respaldo y verificación (`scripts/backup-database.sql`):**
    1. En `[SistemaGimnasio]`: membresía en el rol de base de datos `db_backupoperator` (autoriza `BACKUP DATABASE` sin conceder `SELECT`/`INSERT`/`UPDATE`/`DELETE` sobre tablas de socios, pagos o biometría).
    2. En `master`: crear el usuario asociado al login (`CREATE USER ... FOR LOGIN ...`) y otorgar el permiso explícito `GRANT CREATE DATABASE TO [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>]` (más acotado que `sysadmin` e incluso más específico que `dbcreator`, suficiente para `RESTORE VERIFYONLY`).
    3. En disco: permiso NTFS `Modify` sobre la carpeta de respaldos para `'NT SERVICE\MSSQL$SQLEXPRESS01'` (motor SQL que escribe y lee el `.bak`) y para la cuenta que ejecuta `Backup-Database.ps1` (verificación del archivo y retención).
    ```sql
    -- Configuración de privilegio mínimo real para cuenta dedicada de respaldo + RESTORE VERIFYONLY
    USE master;
    CREATE LOGIN [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>] FROM WINDOWS;
    CREATE USER [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>] FOR LOGIN [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>];
    GRANT CREATE DATABASE TO [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>];
    GO
    USE [SistemaGimnasio];
    CREATE USER [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>] FOR LOGIN [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>];
    ALTER ROLE [db_backupoperator] ADD MEMBER [<DOMINIO_O_EQUIPO>\<CuentaRespaldo>];
    GO
    ```
  - **Riesgo de otorgar `CREATE DATABASE` y mitigaciones:**
    - *Riesgo:* `CREATE DATABASE` permite a esa cuenta crear bases nuevas en la instancia (convirtiéndose en `db_owner` de las bases que ella cree), restaurar copias en bases nuevas y consumir espacio en disco. Aunque **no** le da derechos `sysadmin` ni lectura/escritura directa sobre `[SistemaGimnasio]`, sí amplía la superficie respecto a un `db_backupoperator` estricto.
    - *Mitigaciones:*
      - Dedicar esta cuenta **exclusivamente** a la tarea programada de respaldo y **nunca** otorgar `CREATE DATABASE` ni `db_backupoperator` a la cuenta operativa de la aplicación de recepción, la cual debe usar únicamente el rol granular `[rl_GymAppRuntime]` documentado en [DEPLOYMENT.md](DEPLOYMENT.md) (nunca `db_datareader`/`db_datawriter` ni `sysadmin`; tenga en cuenta que [scripts/Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql) mantiene deuda abierta en el issue #30 que debe cerrarse antes del despliegue en producción).
      - Evitar `sysadmin` para la cuenta de respaldo; si la tarea se programa bajo `NT AUTHORITY\SYSTEM`, considerar que suele heredar privilegios administrativos locales y proteger el acceso administrativo al equipo.
      - Si una política institucional prohíbe `CREATE DATABASE` en la cuenta de producción, separar el flujo en dos cuentas/instancias: una cuenta estrictamente `db_backupoperator` que genere el `.bak` y un proceso posterior en la instancia de simulacro (con `CREATE DATABASE`/`dbcreator`) que ejecute `RESTORE VERIFYONLY` y `scripts/restore-drill.sql` antes de autorizar cualquier depuración por retención.
  - **Permisos para `scripts/restore-drill.sql`:** el simulacro aislado requiere `CREATE DATABASE` (o rol `dbcreator`/`sysadmin`) en la instancia de prueba para restaurar `[SistemaGimnasio_Drill]`, ejecutar `DBCC CHECKDB` y recrear/eliminar la base de simulacro.

#### Acceso Restringido al Destino (ACLs NTFS)
Los archivos `.bak` contienen registros de socios, pagos y plantillas biométricas (`dbo.Miembros.huella`). La carpeta de respaldo no debe ser legible por usuarios estándar del equipo de recepción.

**Opción recomendada — script de lista blanca:** [scripts/Set-BackupDirectoryAcl.ps1](../scripts/Set-BackupDirectoryAcl.ps1) fija el propietario a `BUILTIN\Administrators` en la carpeta, archivos y subcarpetas (`icacls /setowner /T`), reemplaza la DACL del destino para que solo `NT AUTHORITY\SYSTEM` y `BUILTIN\Administrators` (control total) y las cuentas de servicio indicadas (modificar) tengan acceso, deshabilita la herencia, **restablece todos los archivos y subcarpetas** para que solo hereden de la carpeta (elimina ACE explícitas como un `.bak` con lectura concedida a recepción) y vuelve a verificar (`ACL_RESTRICTED=OK`). Con `-VerifyOnly` solo comprueba la ACL y el propietario de la carpeta **y de cada elemento interior**, y falla (código `1`) ante cualquier principal ajeno o propietario distinto de `SYSTEM` o `Administradores`; con `-WhatIf` informa sin modificar nada. `Backup-Database.ps1 -AllowedAclPrincipals` revisa también los elementos interiores antes de cada respaldo, pero **las dos verificaciones de propietario no son iguales**: para la carpeta ambas exigen `SYSTEM` o `Administradores`; para los archivos y subcarpetas interiores, `Backup-Database.ps1` admite como propietario cualquier principal de la lista blanca (incluida la cuenta del servicio SQL, que es la dueña habitual del `.bak` que escribe), mientras que `Set-BackupDirectoryAcl.ps1 -VerifyOnly` solo admite `SYSTEM` o `Administradores`. Por eso un `.bak` recién creado por `NT SERVICE\MSSQL$SQLEXPRESS01` no hace fallar el respaldo, pero sí aparece en `-VerifyOnly`; ejecutar el script sin `-VerifyOnly` lo corrige (devuelve la propiedad a Administradores).
```powershell
# Simulación (no modifica la ACL):
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Set-BackupDirectoryAcl.ps1 -Path "D:\Backups\Gym" -ServiceAccount 'NT SERVICE\MSSQL$SQLEXPRESS01' -WhatIf
# Aplicar y verificar (PowerShell como Administrador):
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Set-BackupDirectoryAcl.ps1 -Path "D:\Backups\Gym" -ServiceAccount 'NT SERVICE\MSSQL$SQLEXPRESS01'
# Solo verificar (p. ej. en la revisión mensual):
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Set-BackupDirectoryAcl.ps1 -Path "D:\Backups\Gym" -ServiceAccount 'NT SERVICE\MSSQL$SQLEXPRESS01' -VerifyOnly
```
La tarea programada (sección 1.6) ejecuta el respaldo con `-RequireRestrictedAcl -AllowedAclPrincipals`, de modo que cualquier ampliación posterior de permisos hace fallar el respaldo y dispara la alerta.

**Alternativa manual con `icacls`** — configure permisos NTFS restrictivos desde PowerShell como Administrador (use comillas simples alrededor de `'NT SERVICE\MSSQL$SQLEXPRESS01'` para evitar expansión de variables):
```powershell
$backupDir = "D:\Backups\Gym"
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

# Quitar herencia y eliminar permisos amplios (Users / Authenticated Users / Everyone)
icacls $backupDir /inheritance:r
icacls $backupDir /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"
icacls $backupDir /grant:r 'NT SERVICE\MSSQL$SQLEXPRESS01:(OI)(CI)M'
# Si usa una cuenta dedicada de tarea programada, otórguele solo Modify en esta carpeta:
# icacls $backupDir /grant:r "<DOMINIO_O_EQUIPO>\<CuentaRespaldo>:(OI)(CI)M"

# Verificar ACL resultante y validar con modo de simulación
icacls $backupDir
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Backup-Database.ps1 -BackupDirectory $backupDir -RequireRestrictedAcl -WhatIf
```

#### Cifrado y Custodia de Claves (si aplica)
- **Estado actual:** los scripts del repositorio **no cifran** el `.bak` (SQL Server Express no admite `WITH ENCRYPTION`), por lo que no generan ni custodian claves propias. La protección del destino local recae en la ACL de lista blanca anterior; la custodia de claves **solo aplica** si el gimnasio activa BitLocker / BitLocker To Go para el volumen o la copia externa, con las reglas siguientes.
- **Limitación de SQL Server Express:** SQL Server Express **no** admite el cifrado nativo de respaldos mediante `BACKUP DATABASE ... WITH ENCRYPTION` (esa característica requiere SQL Server Standard, Enterprise o Developer).
- **Protección en reposo recomendada en Express:**
  - **Destino local:** Carpeta protegida por ACL NTFS estricta (arriba) y cifrado de volumen del sistema operativo (**BitLocker** en Windows Pro/Enterprise, cuando el equipo lo soporte).
  - **Copia externa / fuera de sitio (Regla 3-2-1):** Cifrar la unidad USB rotativa con **BitLocker To Go** o almacenar el `.bak` dentro de un contenedor cifrado antes de retirarlo del gimnasio.
- **Reglas de custodia de llaves/claves de recuperación:**
  - Guardar la clave de recuperación de BitLocker (o el certificado/llave privada si se migrara a SQL Server Standard/Enterprise) **separada físicamente** del medio de respaldo; nunca dentro de la carpeta `D:\Backups\Gym`, nunca en la misma memoria USB y nunca en el repositorio Git.
  - Mantener custodia dual bajo responsabilidad del dueño del gimnasio y un suplente designado (p. ej. gestor de credenciales aprobado o resguardo físico sellado).
  - Comprobar que la llave de recuperación está vigente y accesible durante cada simulacro de restauración.

### 1.6. Tarea Programada en Windows y Alerta al Responsable ante Fallo

Cuando `scripts/Backup-Database.ps1` falla en una corrida real (por ausencia de `sqlcmd.exe`, error SQL con `-b`, fallo de `RESTORE VERIFYONLY`, ACL insegura o archivo faltante):
1. Finaliza con código de salida `1` (la tarea programada queda marcada como fallida).
2. Registra el detalle en el Visor de Eventos de Windows (`Application`, origen `GymSystemBackup`, **Event ID `1001`** para error y **`1000`** para éxito; si se ejecuta sin elevación y el origen aún no existe, hace fallback al log `Application` vía `WScript.Shell`).
3. Opcionalmente invoca `-AlertScriptPath` para enviar correo, aviso interno o mensaje al responsable (sin almacenar secretos ni credenciales en texto plano dentro del repositorio).
4. Reescribe el archivo de estado `-StatusPath` con `status: FAILED` y el detalle, y anota `[ERROR]` en la bitácora `-LogPath`.

**Notificador incluido:** [scripts/Send-BackupAlert.ps1](../scripts/Send-BackupAlert.ps1) verifica primero la ACL y el propietario tanto del archivo JSON de alerta (explícito o implícito) como de la bandeja local (incluida la bandeja de reserva `%ProgramData%\GymSystem\BackupAlerts`): no deben ser modificables por usuarios no administradores, el propietario (propio y de carpetas superiores) debe ser `SYSTEM`, `Administradores` o `TrustedInstaller`, y la cuenta de la tarea debe tener permiso de escritura en la bandeja. A continuación escribe **siempre y antes que nada** un archivo `backup-alert_<fechaUTC>_<id>.txt` con el detalle completo en la bandeja verificada:
- **Sin JSON implícito:** si no se indicó `-ConfigPath` ni `GYM_BACKUP_ALERT_CONFIG` y el archivo opcional `%ProgramData%\GymSystem\backup-alert.json` no existe, el notificador opera en modo **solo bandeja local** (`BACKUP_ALERT_MAIL=NOT_CONFIGURED`) y sale con código `0`.
- **JSON explícito faltante, dañado o no confiable:** si `-ConfigPath` (o `GYM_BACKUP_ALERT_CONFIG`) apunta a un archivo inexistente, o si el JSON (explícito o implícito) está dañado o no cumple la verificación de ACL/propietario, **se ignora por completo** (sin redirigir `OutboxDirectory` ni enviar correo), la alerta se entrega en la bandeja de reserva protegida, se anota `CONFIG_ALERTA=ERROR` y el notificador sale con código `3`. Si la bandeja configurada no es confiable, cae a la bandeja de reserva protegida (`BANDEJA_ALERTA=ERROR`, código `3`); si ninguna bandeja protegida es utilizable, falla cerrado con código `4`.
- **`OutboxDirectory` o `-TaskAccount` inválidos:** un `OutboxDirectory` con caracteres no permitidos, relativo o igual a la raíz de una unidad cuenta como configuración dañada (`CONFIG_ALERTA=ERROR`, `BACKUP_ALERT_CONFIG=INVALID`, código `3`); un `-TaskAccount` ilegible o de grupo amplio se ignora (`CUENTA_TAREA=ERROR`, código `3`). En ambos casos la alerta se entrega igual en la bandeja de reserva protegida.
- **Cuenta de la tarea:** con `-TaskAccount` (nombre o SID) el notificador acepta la bandeja que concede escritura a esa cuenta. `Backup-Database.ps1 -TaskAccount` lo reenvía y `Register-BackupTask.ps1` lo fija con el SID de `-RunAsAccount` cuando no es SYSTEM; sin él, una tarea S4U con una cuenta de usuario (sin `$`) no podría usar su propia bandeja y terminaría con código `4`. Las tareas S4U registradas antes de este cambio deben **volver a registrarse**.

Si la configuración confiable define SMTP, envía además un correo **resumido** (fecha, referencia del archivo local, estado real de retención sin afirmar que se conservaron copias si hubo retención parcial y dónde mirar), sin detalle técnico, sin nombres de cuentas o identidades y sin rutas; el detalle completo queda solo en la bandeja local y en el evento `1001`. La configuración vive fuera del repositorio, en `%ProgramData%\GymSystem\backup-alert.json` (o en la ruta de `-AlertConfigPath`):
```json
{
  "OutboxDirectory": "D:\\Backups\\Alertas",
  "Smtp": {
    "Server": "<servidor_smtp_del_gimnasio>",
    "Port": 587,
    "UseSsl": true,
    "From": "<cuenta_remitente>",
    "To": [ "<correo_del_responsable>" ],
    "SmtpAuthFile": "C:\\ProgramData\\GymSystem\\smtp-auth.clixml"
  }
}
```
El cliente SMTP limpia siempre `UseDefaultCredentials` (`false`) y `Credentials` (`null`) heredables de `machine.config` salvo cuando se configura `SmtpAuthFile`; si hay `SmtpAuthFile` o cualquier credencial efectiva, **`UseSsl` (`EnableSsl`) debe ser `true`**: de lo contrario la configuración se rechaza (`ENVIO_CORREO=RECHAZADO`, código `2`) y no se envían credenciales sin TLS. `PickupDirectory` (opcional) deposita el correo como `.eml` en una carpeta de recogida de un relay local en lugar de enviarlo por red.
`SmtpAuthFile` es opcional: se genera **en el propio equipo y con la cuenta que ejecuta la tarea** mediante `Get-Credential | Export-Clixml -Path C:\ProgramData\GymSystem\smtp-auth.clixml`, que queda protegido con DPAPI (solo esa cuenta en ese equipo puede descifrarlo). Nunca se escribe una contraseña en el JSON, en la tarea ni en el repositorio. Si el correo falla, la alerta en bandeja y el evento `1001` ya quedaron registrados y el notificador sale con código `2`.

**Registro de la tarea diaria con [scripts/Register-BackupTask.ps1](../scripts/Register-BackupTask.ps1):**
```powershell
# 1. Simulación: imprime la definición completa (TASK_PLAN_*) sin registrar la tarea ni tocar ACL, carpetas o Visor de eventos
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Register-BackupTask.ps1 -BackupDirectory "D:\Backups\Gym" -LogDirectory "D:\Backups\Logs" -WhatIf

# 2. Registro real (PowerShell como Administrador): crea el origen de eventos GymSystemBackup, aplica la ACL de lista blanca
#    (SYSTEM, Administradores y 'NT SERVICE\MSSQL$SQLEXPRESS01') y registra \GymSystem\GymSystem-RespaldoDiario a las 23:15
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Register-BackupTask.ps1 -BackupDirectory "D:\Backups\Gym" -LogDirectory "D:\Backups\Logs"
```
La tarea se ejecuta como `NT AUTHORITY\SYSTEM` (o una gMSA con `-RunAsAccount 'DOMINIO\cuenta$'`; el script no acepta ni guarda contraseñas), con límite de 60 minutos y `StartWhenAvailable`.

**Código protegido y bandejas de alertas (la tarea nunca ejecuta el checkout):** como la tarea corre con privilegios, el registro rechaza rutas solapadas (`RUTA_SOLAPADA` si `-InstallDirectory` coincide o se solapa con `-BackupDirectory`, `-LogDirectory` o las bandejas de alertas, o si una bandeja coincide o se solapa con `-BackupDirectory` o `-LogDirectory`, porque la ACL de la bandeja le quitaría al servicio SQL la escritura del `.bak`). La comparación rechaza componentes inexistentes con forma de nombre corto NTFS 8.3 (p. ej. `GYMBAC~1`, `RUTA_INVALIDA`), compara la ruta escrita, la ruta final resuelta (junctions, enlaces simbólicos, puntos de montaje) y la identidad de archivo (volumen + índice), y vuelve a verificar tras crear las carpetas y **antes** de aplicar cualquier ACL, así que dos nombres o alias del mismo directorio cuentan como solapados. Una carpeta de instalación o bandeja existente que sea una junction o enlace se rechaza (`RUTA_NO_PROTEGIDA`). El JSON de `-AlertConfigPath` se verifica **antes de leerlo**: no puede ser un enlace y ni el archivo, ni su carpeta, ni sus carpetas superiores (también por la ruta final) pueden ser modificables o propiedad de cuentas no administradoras (`CONFIG_NO_CONFIABLE`); guárdelo, por ejemplo, en `%ProgramData%\GymSystem` una vez protegida. Se lee una sola vez (detectando BOM/codificación, incluido UTF-16LE con o sin BOM y `Out-File` en PowerShell 5.1) y se instala normalizado en UTF-8 con BOM (para que `Get-Content` en PowerShell 5.1 siempre lo lea igual, sin degradarlo a ANSI); su `OutboxDirectory` debe ser una ruta absoluta válida (`RUTA_INVALIDA`). Después **instala** `Backup-Database.ps1`, `backup-database.sql`, el notificador y su configuración en `-InstallDirectory` (por defecto `%ProgramFiles%\GymSystem\Backup`) con DACL sin herencia (SYSTEM y Administradores con control total, la gMSA solo lectura/ejecución) y propietario Administradores. Crea y protege la bandeja de alertas de reserva (`%ProgramData%\GymSystem\BackupAlerts`) y, si aplica, la configurada en `-AlertConfigPath`, otorgando escritura (`Modify`) únicamente a SYSTEM, Administradores y la cuenta de la tarea. Antes de instalar y **justo antes de crear la tarea programada** verifica que ni ese código, ni `powershell.exe` (ruta completa de `System32`), ni `sqlcmd.exe` (cuya ruta queda fijada en la tarea con `-SqlcmdPath`), ni ninguna de sus carpetas superiores sean modificables por cuentas distintas de SYSTEM, Administradores o TrustedInstaller **ni pertenezcan a otro propietario**. Si alguna ruta o propietario no es confiable, el registro falla con `RUTA_NO_PROTEGIDA` y no se crea la tarea. Para actualizar el código tras un cambio en el repositorio, vuelva a ejecutar el registro como Administrador.

**Lista blanca siempre activa:** la acción incluye `-RequireRestrictedAcl -AllowedAclPrincipals`; sin cuenta de servicio SQL (`-NoSqlServiceAccount`) la lista queda en `S-1-5-18` (SYSTEM, más Administradores), nunca desactivada. Acción resultante:
`powershell.exe -File "C:\Program Files\GymSystem\Backup\Backup-Database.ps1" -ServerInstance ".\SQLEXPRESS01" -BackupDirectory "D:\Backups\Gym" -RetentionDays 14 -RequireRestrictedAcl -AllowedAclPrincipals "NT SERVICE\MSSQL$SQLEXPRESS01" -LogPath ... -StatusPath ... -AlertScriptPath "C:\Program Files\GymSystem\Backup\Send-BackupAlert.ps1" -SqlcmdPath ...` (más `-TaskAccount "<SID>"` si `-RunAsAccount` no es SYSTEM).

**Bandeja de reserva explícita (opcional, para simulacros):** `Register-BackupTask.ps1 -AlertFallbackOutboxDirectory <ruta>` crea, protege y fija en la tarea otra bandeja de reserva en lugar de `%ProgramData%\GymSystem\BackupAlerts`; `Backup-Database.ps1` la entrega al notificador como `-FallbackOutboxDirectory`. Si esa ruta es inválida o no confiable, el notificador nunca la sustituye por la bandeja del equipo: si tampoco puede usar la configurada, falla cerrado (código `4`); un notificador propio que no admita ese parámetro se rechaza en el registro (`ALERT_SCRIPT_NO_SOPORTA_FALLBACK`). Una instalación normal no necesita este parámetro.

La CI (`scripts/test-backup-drill.ps1`) no toca la bandeja, la configuración, la tarea ni el correo reales del equipo (ver el aviso de la sección 2.1.1); comprueba que el registro rechaza rutas escribibles por `BUILTIN\Users`, carpetas superiores cuyo propietario es un usuario estándar, rutas solapadas (`InstallDirectory` dentro de `BackupDirectory`, también a través de una junction, una bandeja igual al destino, alias inexistentes 8.3 como `GYMBAC~1` y solapamiento detectado en la verificación post-creación previa a ACL mediante un recurso compartido temporal por UNC), un JSON de alertas de origen escribible por `BUILTIN\Users` (directo, por junction o con permiso de reemplazo en un ancestro de la ruta física) y un `OutboxDirectory` inválido; comprueba además que acepta un JSON válido en UTF-16LE (con BOM de `Out-File` y sin BOM, verificando en ambos casos con un registro real que la copia instalada queda en UTF-8 con BOM y que `Send-BackupAlert.ps1` entrega la alerta desde ella), que el plan S4U lleva `-TaskAccount` y que `Backup-Database.ps1` lo reenvía al notificador; registra una tarea equivalente como `NT AUTHORITY\SYSTEM` con código instalado en `%ProgramFiles%` (verificando también que el re-registro conserva alertas previas en la bandeja de reserva aislada), la fuerza a fallar (un `.bak` del destino con lectura explícita para `BUILTIN\Users`) y comprueba `LastTaskResult != 0`, la alerta en bandeja, el estado `FAILED` y el evento `1001`; la repite con la configuración instalada dañada y comprueba que SYSTEM entrega en la bandeja de reserva aislada y no crea `%ProgramData%\GymSystem`; después elimina la tarea y el código instalado. **Nota de alcance:** ese simulacro de la tarea `SYSTEM` valida el flujo de tarea programada y alerta, pero **no prueba los permisos SQL de producción** (`db_backupoperator` + `CREATE DATABASE` de la cuenta dedicada ni el acceso real de `NT SERVICE\MSSQL$SQLEXPRESS01`); asimismo, la comprobación S4U (`-TaskAccount`) se ejecuta con una cuenta local de prueba deshabilitada bajo el contexto elevado del administrador del simulacro (no bajo el token real de inicio de sesión S4U), por lo que la ejecución y escritura efectiva en la bandeja con la cuenta S4U/gMSA real deben comprobarse durante el ensayo del piloto (sección 2.1.1).

> [!TIP]
> **Alternativa de alerta por evento del sistema:** Si no usa `-AlertScriptPath`, configure en el Programador de Tareas de Windows una tarea disparada **Al producirse un evento** (`Registro: Application`, `Origen: GymSystemBackup`, `Id. de evento: 1001`) para ejecutar el aviso local o envío de alerta al responsable del gimnasio. Cualquier configuración de correo o webhook en `Notify-BackupFailure.ps1` debe vivir fuera del repositorio y usar el almacén protegido de Windows (DPAPI / Windows Credential Manager), nunca valores hardcodeados.

**Comprobación controlada de alerta y preservación de copias (sin tocar producción):**
```powershell
# Crear carpeta aislada de prueba con una copia ficticia de 30 días de antigüedad
$testDir = Join-Path $env:TEMP "GymBackupFailureCheck"
New-Item -ItemType Directory -Path $testDir -Force | Out-Null
$oldDummy = Join-Path $testDir "SistemaGimnasio_Full_20250101_000000_00000000.bak"
Set-Content -LiteralPath $oldDummy -Value "archivo-sintetico-de-prueba"
(Get-Item -LiteralPath $oldDummy).LastWriteTime = (Get-Date).AddDays(-30)

# Forzar fallo por ausencia de sqlcmd y verificar que: (1) sale con código != 0, (2) emite Event ID 1001 / alerta, (3) conserva el .bak antiguo
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Backup-Database.ps1 -BackupDirectory $testDir -SqlcmdPath "C:\inexistente\sqlcmd.exe"
Write-Host "ExitCode esperado != 0 -> $LASTEXITCODE"
Write-Host "Copia previa conservada (esperado True) -> $(Test-Path -LiteralPath $oldDummy)"
Get-EventLog -LogName Application -Source "GymSystemBackup" -Newest 3 -ErrorAction SilentlyContinue

# Limpieza de la carpeta de prueba
Remove-Item -LiteralPath $testDir -Recurse -Force
```

---

## 2. Procedimiento de Restauración y Simulacros Periódicos (Restore Drills)

> [!CAUTION]
> **REGLA DE ORO DE SEGURIDAD OPERATIVA:**
> **NUNCA pruebe un archivo de respaldo restaurándolo sobre la base de datos activa `SistemaGimnasio`.**
> Una prueba sobre producción sobrescribiría datos en caliente y causaría la pérdida irrecuperable de transacciones recién emitidas. Los ejercicios de comprobación deben realizarse EXCLUSIVAMENTE mediante el simulacro aislado (*Restore Drill*).

### 2.1. Simulacro Aislado (Restore Drill)
Para verificar que un archivo `.bak` es genuinamente funcional y que no presenta corrupción silente, ejecute un simulacro de restauración sobre una base de prueba aislada denominada `SistemaGimnasio_Drill`.

El repositorio provee el script:
[scripts/restore-drill.sql](../scripts/restore-drill.sql)

**Guardrails del Simulacro:**
- **Aislamiento Total:** Restaura únicamente en `[SistemaGimnasio_Drill]` con reubicación física de archivos (`WITH MOVE`), garantizando que la base de producción permanezca intacta.
- **Prohibición de Producción:** Valida activamente que la base objetivo jamás sea `SistemaGimnasio`.
- **Falla Cerrada ante Base Previa:** Si `[SistemaGimnasio_Drill]` ya existe de una prueba previa, el script se rehúsa a borrarla o sobrescribirla a menos que se pase explícitamente la variable `ConfirmOverwriteExistingDrillDb="YES"` (por ejemplo, `$env:ConfirmOverwriteExistingDrillDb = "YES"`).

**Flujo Operativo del Simulacro:**
```mermaid
flowchart TD
    A["Archivo de Respaldo (.bak)"] --> B["1. RESTORE VERIFYONLY\n(Valida cabeceras y checksum)"]
    B -->|Exitoso| C["2. RESTORE FILELISTONLY\n(Inspecciona nombres lógicos)"]
    C --> D["3. RESTORE DATABASE SistemaGimnasio_Drill\nWITH MOVE (Reubica MDF y LDF de prueba)"]
    D --> E["4. DBCC CHECKDB\n(Comprueba integridad estructural)"]
    E --> F["5. Validación agregada en tablas\n(Membresias, Miembros, Pagos, Visitas,\nCategoriasProducto, Productos, Ventas y VentasCanceladas)"]
    F --> G["6. Limpieza preventiva:\nDROP DATABASE SistemaGimnasio_Drill"]
```

**Comando de Ejecución del Simulacro en Windows PowerShell (siempre con `-b`):**
```powershell
# Caso 1: Primera ejecución (base drill no existe; con -b se declara ConfirmOverwriteExistingDrillDb="NO"):
$env:BackupFile = "C:\GymRespaldos\<archivo>.bak"
$env:ConfirmOverwriteExistingDrillDb = "NO"
sqlcmd -S .\SQLEXPRESS01 -E -b -C -f 65001 -i "scripts/restore-drill.sql"

# Caso 2: Re-ejecución con confirmación explícita para recrear base drill previa:
$env:BackupFile = "C:\GymRespaldos\<archivo>.bak"
$env:ConfirmOverwriteExistingDrillDb = "YES"
sqlcmd -S .\SQLEXPRESS01 -E -b -C -f 65001 -i "scripts/restore-drill.sql"
# Al terminar el Caso 2, limpie o devuelva a "NO" la variable si sigue usando la misma sesión:
$env:ConfirmOverwriteExistingDrillDb = "NO"
```

*(Si ejecuta el comando fuera de la carpeta del repositorio o del paquete instalado, indique la ruta completa del script en `-i`, por ejemplo `-i "C:\Program Files\SistemaGimnasio-instalador\scripts\restore-drill.sql"`).*

> [!NOTE]
> **Windows PowerShell 5.1, ODBC Driver 18 y compatibilidad de `sqlcmd`:**
> - **Variables de entorno (`$env:...`):** en Windows PowerShell 5.1, pasar una ruta Windows con `:` en `-v BackupFile="C:\..."` produce `Sqlcmd: ':\...': Invalid argument`. Según la documentación oficial de Microsoft para `sqlcmd`, las variables de entorno del proceso se sustituyen directamente en `$(BackupFile)` y `$(ConfirmOverwriteExistingDrillDb)` (con menor precedencia que `-v` y `:setvar`). Esta forma con `$env:...`, `-C` y `-f 65001` está comprobada en Windows 11 con SQL Server Express y ODBC Driver 18 desde Windows PowerShell.
> - **Certificado local (`-C`):** equivale a `TrustServerCertificate=true`. Con **ODBC Driver 18** (cifrado obligatorio por defecto), una instancia local con certificado autofirmado falla sin `-C` (`SSL Provider: The certificate chain was issued by an authority that is not trusted`). Úselo **únicamente contra instancias locales** (`.\SQLEXPRESS01`); en conexiones por red exija validación de certificado ([DEPLOYMENT.md §5](DEPLOYMENT.md)). En `sqlcmd` con ODBC Driver 17 (como `sqlcmd 15`, donde el cifrado es opcional por defecto) `-C` no es obligatorio sin `-N`, aunque está documentado como opción compatible; si usa un `sqlcmd` muy antiguo que no reconozca `-C`, omítalo.
> - **Codificación UTF-8 (`-f 65001`):** en **`sqlcmd` (ODBC)** fija la página de códigos UTF-8 para leer scripts UTF-8 sin BOM (como `backup-database.sql`; `restore-drill.sql` sí lleva BOM) sin corromper acentos. Según la documentación oficial de Microsoft, **`sqlcmd` (Go)** no incluye el modificador `-f`: si utiliza `sqlcmd` (Go), omita `-f 65001`. Puede comprobar qué variante y opciones acepta su instalación con `sqlcmd -?`.

El script valida `RESTORE VERIFYONLY` antes de tocar una base `SistemaGimnasio_Drill` previa, ejecuta la restauración y `DBCC CHECKDB` dentro de `TRY/CATCH` con `THROW`, y reporta únicamente métricas agregadas de `Membresias`, `Miembros`, `Pagos`, `Visitas` (con intentos emitidos en `VisitasReferencias` si existe la migración 018) y, cuando el respaldo incluye la migración 016, `CategoriasProducto`, `Productos`, `Ventas` (con suma de `Total`, renglones de `VentasDetalle`, intentos anulados y referencias emitidas) y `VentasCanceladas` (con total cancelado), junto con últimas fechas registradas y tiempo transcurrido `DRILL_ELAPSED_SEC`, sin exponer datos personales ni plantillas biométricas.

#### 2.1.1. Verificación Reproducible en Otra Instancia con Datos Sintéticos (RTO / RPO)

Para comprobar de principio a fin los criterios operativos en un entorno Windows con SQL Server antes del arranque del piloto, utilice exclusivamente **datos sintéticos** (sin socios reales, secretos ni biometría).

**Objetivos de recuperación propuestos — PENDIENTES DE APROBACIÓN DEL RESPONSABLE** *(sujetos a confirmación formal del responsable del gimnasio en el ensayo del piloto; son los valores por defecto de `-RtoTargetMinutes 30` y `-RpoTargetHours 24` en `scripts/test-backup-drill.ps1`)*:
- **RTO (Tiempo máximo de recuperación):** `<= 30 minutos` (restauración aislada + `DBCC CHECKDB` + reconexión de la estación de recepción).
- **RPO (Pérdida máxima de datos aceptable):** `<= 24 horas` con respaldo completo diario al cierre (o `<= 6 horas` si se habilita respaldo diferencial en cambio de turno).

**Simulacro medido automatizado ([scripts/test-backup-drill.ps1](../scripts/test-backup-drill.ps1)):** se ejecuta en cada PR con `-RequireLive` (sin omisiones) y también puede lanzarse como Administrador en un equipo Windows **sin respaldo configurado** (un equipo de pruebas, o el puesto antes de registrar la tarea):
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-backup-drill.ps1 -RequireLive -RtoTargetMinutes 30 -RpoTargetHours 24 -ResultDirectory "D:\Backups\Evidencia"
```
> [!IMPORTANT]
> Antes de crear nada, el simulacro comprueba si el equipo ya tiene respaldo configurado: `%ProgramData%\GymSystem`, `%ProgramFiles%\GymSystem\Backup` (también la carpeta de 64 bits si se usa PowerShell de 32 bits), cualquier tarea en `\GymSystem\`, que ejecute `Backup-Database.ps1` o que se dispare con los eventos de `GymSystemBackup` (o con cualquier evento de `Application` sin filtrar por origen, porque recibiría los sintéticos), o la variable `GYM_BACKUP_ALERT_CONFIG` (proceso, usuario o equipo). Si encuentra algo, sale con código `3` y `DRILL_ABORTED=HOST_BACKUP_CONFIGURED`; si no puede comprobarlo (p. ej. sin elevación), con `DRILL_ABORTED=ISOLATION_NOT_VERIFIABLE`. En ambos casos no modifica nada. No borre el respaldo real para poder ejecutarlo: en un puesto ya configurado use el procedimiento manual de esta sección. Si el aviso cita una tarea `\GymSystemCI\GymDrill…`, es el resto de un simulacro interrumpido y puede eliminarse. El simulacro sí deja eventos sintéticos `1000`/`1001` de origen `GymSystemBackup` en el Visor de eventos.

1. Crea dos instancias LocalDB privadas (origen y destino), aplica `database/SistemaGimnasio.sql` y carga datos sintéticos (planes, socios sin huella, pagos, visitas, categorías, productos, ventas y ventas canceladas).
2. Toma la huella de todas las tablas (`COUNT_BIG` + `CHECKSUM_AGG(BINARY_CHECKSUM(*))`, suma de `Pagos.Monto`, suma de `Ventas.Total` y total de `VentasCanceladas`); ese instante es el **punto de recuperación**.
3. Aplica la ACL de lista blanca y ejecuta `Backup-Database.ps1` real (`sqlcmd -b`, `CHECKSUM`, `RESTORE VERIFYONLY`, `-RequireRestrictedAcl -AllowedAclPrincipals`), comprobando que la retención solo borra la copia vencida tras verificar la nueva.
4. Inserta pagos, visitas y ventas **después** del respaldo y declara el incidente.
5. Restaura en la **otra instancia** con `scripts/restore-drill.sql` (`VERIFYONLY` + `RESTORE ... WITH MOVE` + `DBCC CHECKDB`), comprueba que el resumen del simulacro coincide con las categorías, productos, ventas y ventas canceladas esperadas y compara la huella de todas las tablas con la del punto de recuperación.
6. Mide **RTO** = tiempo desde el incidente hasta la base restaurada y verificada (restauración, `DBCC CHECKDB`, huella y comparación), y **RPO** = incidente − punto de recuperación, más las filas perdidas (las escritas tras el respaldo).
7. Fuerza un error SQL real (base inexistente), un `.bak` creado pero corrompido antes de `RESTORE VERIFYONLY` y un fallo de la tarea programada, y comprueba alerta, estado `FAILED`, evento `1001` y conservación de copias anteriores.

> **RPO teórico (no medido):** con un respaldo diario, la pérdida máxima es de 24 h si todas las corridas tienen éxito. Si una corrida falla y nadie actúa, la pérdida puede llegar a **~48 h** hasta la siguiente corrida correcta; la alerta (evento `1001`, bandeja y correo opcional) existe precisamente para intervenir antes y relanzar el respaldo manualmente.

El resultado queda en `backup-drill-result.json` y `backup-drill-summary.md` (artefacto `backup-drill-results` de la CI y *Job Summary*). La medición en LocalDB demuestra el procedimiento y su instrumentación con volumen sintético pequeño, el simulacro de la tarea programada como `SYSTEM` **no prueba permisos SQL de producción** y el caso S4U (`-TaskAccount`) corre bajo el contexto elevado del simulacro sin el token real de inicio de sesión S4U; **el RTO/RPO y los permisos con las cuentas reales del gimnasio (incluida una cuenta S4U/gMSA si se usa) deben comprobarse además en su equipo con su volumen real** y registrarse en la plantilla siguiente para la aprobación del responsable.

**Procedimiento manual reproducible paso a paso (instancias SQL Server Express del piloto):**
1. **Preparar instancia origen con datos sintéticos:** crear la base con [database/SistemaGimnasio.sql](../database/SistemaGimnasio.sql) en una instancia de prueba (p. ej. `.\SQLEXPRESS_ORIG`) e insertar registros ficticios:
   ```sql
   USE [SistemaGimnasio];
   INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion)
   VALUES (N'Plan Sintetico Mensual', 30, 500.00, N'Dias');
   DECLARE @IdPlan BIGINT = SCOPE_IDENTITY();

   INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella)
   VALUES (N'Socio Sintetico 01', N'5550000001', N'Domicilio Prueba 1', 28, N'Activo', GETDATE(), GETDATE(), DATEADD(DAY, 30, GETDATE()), @IdPlan, NULL);

   -- Desde la migración 005 todo pago nuevo exige medio de pago y operador (CK_Pagos_Comprobante_Obligatorio)
   INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal)
   VALUES (N'recep.sintetica', N'Recepcion Sintetica', N'recepcion', N'HASH_SINTETICO', N'SAL_SINTETICA');
   DECLARE @IdOperador BIGINT = SCOPE_IDENTITY();

   INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
   VALUES (@IdPlan, (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Sintetico 01'), GETDATE(), 500.00, N'Efectivo', @IdOperador, N'recep.sintetica', N'Recepcion Sintetica');

   INSERT INTO dbo.Visitas (nombre, fecha, precio)
   VALUES (N'Visitante Sintetico 01', GETDATE(), 80.00);
   ```
2. **Validar casos negativos (sin `sqlcmd` y con error SQL):**
   - Colocar un `.bak` ficticio de 30 días en una carpeta de prueba y ejecutar `Backup-Database.ps1` con `-SqlcmdPath "C:\inexistente\sqlcmd.exe"`: verificar código de salida `!= 0`, evento/alerta `1001` y conservación del `.bak` antiguo.
   - Ejecutar `Backup-Database.ps1` contra una instancia inexistente (`-ServerInstance ".\INSTANCIA_NO_EXISTE"`): verificar que `sqlcmd -b` devuelve error `!= 0`, se dispara la alerta y el `.bak` antiguo se conserva.
3. **Validar simulación (`-WhatIf`) y ACL restringida (`-RequireRestrictedAcl`):**
   - Ejecutar `-WhatIf` sobre una carpeta inexistente y comprobar código `0` sin creación de carpeta.
   - Comprobar que una carpeta con permiso `BUILTIN\Users` falla con `-RequireRestrictedAcl`, aplicar `icacls` (sección 1.5) y confirmar que `-RequireRestrictedAcl -WhatIf` supera la validación de ACL.
4. **Ejecutar respaldo verificado en instancia origen:**
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Backup-Database.ps1 `
       -ServerInstance ".\SQLEXPRESS_ORIG" `
       -BackupDirectory "D:\Backups\GymDrill" `
       -RetentionDays 14 `
       -RequireRestrictedAcl `
       -LogPath "D:\Backups\Logs\gym-backup-drill.log"
   ```
   Anotar la hora exacta de término del respaldo y comprobar que el `.bak` antiguo (> 14 días) se depura únicamente cuando el nuevo `.bak` queda verificado.
5. **Restaurar en una segunda instancia (p. ej. `.\SQLEXPRESS_DEST`):**
   ```powershell
   $env:BackupFile = "D:\Backups\GymDrill\<ARCHIVO_GENERADO.bak>"
   $env:ConfirmOverwriteExistingDrillDb = "NO"
   sqlcmd -S .\SQLEXPRESS_DEST -E -b -C -f 65001 -i "scripts/restore-drill.sql"
   ```
   Confirmar `DRILL_STATUS=OK`, comparar conteos/sumas con la instancia origen, registrar `DRILL_ELAPSED_SEC` (RTO medido) y calcular la diferencia entre el último registro restaurado (`Último pago` / `Última visita` / `Fin del respaldo`) y la hora del corte simulado (RPO medido).
6. **Limpiar entorno de prueba:** ejecutar `DROP DATABASE [SistemaGimnasio_Drill];` en la instancia destino y eliminar la carpeta temporal de prueba.

**Plantilla de registro de evidencia del ensayo (completar en el puesto Windows):**

| Campo | Objetivo aprobado | Resultado medido | Cumple |
| :--- | :--- | :--- | :--- |
| Fecha UTC y operador del ensayo | N/A | `<YYYY-MM-DDTHH:MM:SSZ / rol>` | Pendiente |
| Instancia origen -> Instancia destino | Dos instancias distintas | `<ORIG -> DEST>` | Pendiente |
| Tiempo de respaldo + `VERIFYONLY` | Informativo | `<segundos / tamaño MB>` | Pendiente |
| Tiempo de restauración + `DBCC CHECKDB` (RTO) | `<= 30 min` (por aprobar) | `<DRILL_ELAPSED_SEC>` | Pendiente |
| Pérdida máxima medida (RPO) | `<= 24 h` (por aprobar) | `<diferencia corte vs último registro>` | Pendiente |
| Fallo sin `sqlcmd` / error SQL (`-b`) conserva copias | Código `!= 0`, alerta `1001`, `.bak` intacto | `<resultado>` | Pendiente |
| ACL restringida y `-WhatIf` sin cambios en disco | Sin `Users`/`Everyone`, propietario `Administradores`/`SYSTEM`, `-WhatIf` exit `0` | `<resultado>` | Pendiente |
| Permisos SQL reales de la cuenta de respaldo | `db_backupoperator` en `SistemaGimnasio` + `CREATE DATABASE` en `master` (sin `sysadmin`) con respaldo + `VERIFYONLY` exitoso | `<cuenta real y resultado>` | Pendiente |
| Permisos NTFS y tarea real con cuentas de producción | `'NT SERVICE\MSSQL$SQLEXPRESS01'` escribe `.bak` y cuenta real de tarea (`SYSTEM`, gMSA o S4U con su inicio de sesión real) ejecuta respaldo y escribe en bandeja protegida | `<cuentas reales y resultado>` | Pendiente |
| Alerta SMTP real con TLS (`UseSsl=true`) | Correo resumido recibido con `SmtpAuthFile` DPAPI o modo solo bandeja local confirmado | `<resultado>` | Pendiente |

---

### 2.2. Procedimiento Excepcional de Emergencia Manual: Recuperación ante Desastre (Disaster Recovery)

> [!CAUTION]
> **PROCEDIMIENTO EXCEPCIONAL DE EMERGENCIA — NO EJECUTAR COMO COMANDO POR DEFECTO.**
> Esta sección describe el protocolo manual ante contingencia severa (destrucción física del hardware, pérdida de disco o reinstalación de servidor desde cero).
> **Bajo ninguna circunstancia debe ejecutarse de forma rutinaria o desatendida.**

#### Checklist Obligatorio Previo a la Restauración de Emergencia
Antes de intentar cualquier operación de restauración sobre el ambiente de producción, el operador debe cumplir estrictamente la siguiente lista de verificación:

1. [ ] **Verificación y declaración formal de desastre:** Confirmar fehacientemente que la base de datos activa es inoperable o ha sufrido daño irrecuperable (no confundir con caídas transitorias de red o servicio SQL detenido).
2. [ ] **Respaldo de emergencia previo (*Tail-Log Backup* / Copia Fría):** Si la base de datos o el disco aún responden mínimamente, intentar generar una copia de la cola del log o un copiado en frío de los archivos `.mdf` y `.ldf` antes de alterarlos.
3. [ ] **Validación previa obligatoria mediante Restore Drill:** Probar el archivo de respaldo candidato en un entorno aislado ejecutando `scripts/restore-drill.sql`. Si el archivo falla en el simulacro, **NO LO UTILICE EN PRODUCCIÓN**.
4. [ ] **Validación de instancia y base de datos objetivo:** Ejecutar `SELECT @@SERVERNAME, DB_NAME();` para asegurar de manera inequívoca que se encuentra en el servidor correcto y no en otra máquina de la red.
5. [ ] **Confirmación interactiva fuera de SQL:** La restauración en producción requiere validación de dos pasos y confirmación interactiva manual fuera del motor SQL.

#### Protocolo de Ejecución Manual con Confirmación Interactiva

##### Paso 1: Confirmación Interactiva en PowerShell (Fuera de SQL)
El operador debe validar explícitamente la intención de restaurar mediante un control interactivo:

```powershell
# Control interactivo de seguridad fuera de SQL:
$Confirmacion = Read-Host "PELIGRO: Va a restaurar la base de PRODUCCIÓN. Escriba 'CONFIRMO_RESTAURACION_PRODUCCION' para continuar"
if ($Confirmacion -ne "CONFIRMO_RESTAURACION_PRODUCCION") {
    throw "Operación cancelada por el operador. No se realizaron cambios."
}
Write-Host "Confirmación validada. Proceda con la sustitución controlada de variables." -ForegroundColor Yellow
```

##### Paso 2: Ejecución Controlada con Variables Parametrizadas y Placeholders Explícitos
No ejecute comandos directos con nombres fijos sin validación de la base de datos objetivo. Utilice la siguiente plantilla que exige sustitución obligatoria:

```sql
-- PLANTILLA DE EMERGENCIA MANUAL — REQUIERE SUSTITUCIÓN EXPLÍCITA DE VARIABLES
-- NUNCA EJECUTAR SIN ANTES HABER COMPLETADO EL CHECKLIST PREVIO.

USE master;
GO

-- 1. Variables de validación de seguridad (sustituir manualmente por el operador)
DECLARE @TargetDatabase  SYSNAME        = N'$(TARGET_DB_NAME)';             -- Debe coincidir exactamente con 'SistemaGimnasio'
DECLARE @VerifiedBackup  NVARCHAR(4000) = N'$(VERIFIED_BACKUP_PATH)';       -- Placeholder: <RUTA_ABSOLUTA_DEL_ARCHIVO_DE_RESPALDO_VERIFICADO.bak>

-- 2. Barrera de seguridad: Fallar cerrado si no se reemplazaron los placeholders
IF @TargetDatabase <> N'SistemaGimnasio' OR @VerifiedBackup IS NULL OR @VerifiedBackup LIKE N'%<%'
BEGIN
    RAISERROR(N'ERROR CRÍTICO: Parámetros de emergencia incompletos, inválidos o con placeholders sin sustituir. Operación abortada.', 16, 1);
    RETURN;
END;

-- 3. Verificación previa de cabecera y suma de comprobación del archivo
RESTORE VERIFYONLY FROM DISK = @VerifiedBackup WITH CHECKSUM;

-- 4. Poner base de datos en usuario único para desconectar sesiones residuales
IF DB_ID(@TargetDatabase) IS NOT NULL
BEGIN
    ALTER DATABASE [SistemaGimnasio] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
END;
GO

-- 5. Restauración controlada
RESTORE DATABASE [SistemaGimnasio]
FROM DISK = N'$(VERIFIED_BACKUP_PATH)'
WITH
    REPLACE,
    RECOVERY,
    CHECKSUM,
    STATS = 10;
GO

-- 6. Restablecer acceso multiusuario y verificar consistencia estructural
ALTER DATABASE [SistemaGimnasio] SET MULTI_USER;
GO

DBCC CHECKDB (N'SistemaGimnasio') WITH NO_INFOMSGS;
GO
```

Consulte el manual de despliegue [DEPLOYMENT.md](DEPLOYMENT.md) para detalles sobre la configuración del motor y permisos tras la recuperación.

---

## 3. Mantenimiento Preventivo de la Base de Datos

Ejecute las siguientes tareas de mantenimiento de forma mensual para conservar un rendimiento óptimo de las consultas SQL:

### 3.1. Verificación de Integridad Estructural (DBCC CHECKDB)
Permite detectar corrupción física de bloques de disco o fallas en índices:
```sql
USE master;
GO
DBCC CHECKDB (N'SistemaGimnasio') WITH NO_INFOMSGS;
GO
```
*Si este comando no devuelve salida, significa que no se encontraron errores de consistencia.*

### 3.2. Desfragmentación y Reorganización de Índices
Con el uso continuado, las tablas `Miembros` y `Pagos` acumulan fragmentación:
```sql
USE [SistemaGimnasio];
GO

-- Reorganizar índices si la fragmentación es baja-moderada
ALTER INDEX ALL ON dbo.Membresias REORGANIZE;
ALTER INDEX ALL ON dbo.Miembros REORGANIZE;
ALTER INDEX ALL ON dbo.Pagos REORGANIZE;
ALTER INDEX ALL ON dbo.Visitas REORGANIZE;

-- Actualizar estadísticas de optimización de consultas
UPDATE STATISTICS dbo.Membresias WITH FULLSCAN;
UPDATE STATISTICS dbo.Miembros WITH FULLSCAN;
UPDATE STATISTICS dbo.Pagos WITH FULLSCAN;
UPDATE STATISTICS dbo.Visitas WITH FULLSCAN;
GO
```

### 3.3. Monitoreo de Almacenamiento de Huellas Digitales
El campo `huella` en la tabla `dbo.Miembros` almacena la plantilla biométrica XML en formato `NVARCHAR(MAX)`.
- Cada plantilla dactilar ocupa aproximadamente entre 3 KB y 8 KB.
- Una base con 1,000 socios requiere menos de 10 MB de almacenamiento para datos biométricos.
- No es necesario realizar tareas de compresión complejas en etapas iniciales.

---

## 4. Mantenimiento y Cuidado del Hardware Biométrico

El sensor óptico **DigitalPersona U.are.U 4500** cuenta con un prisma de cristal recubierto con silicona de alta durabilidad. El cuidado físico adecuado previene incrementos en la tasa de rechazo falso (*False Rejection Rate* - FRR).

### 4.1. Limpieza del Prisma Óptico
- **Frecuencia:** Semanal o cuando se observen huellas grasosas o polvo acumulado sobre la ventana de lectura.
- **Procedimiento Autorizado:**
  1. Humedezca ligeramente un paño de microfibra limpio con alcohol isopropílico al 70% o agua destilada.
  2. Frote suavemente la superficie de cristal del lector en círculos.
  3. Seque con la parte seca del paño de microfibra.
- **PROHIBICIONES ESTRICTAS:**
  - **NUNCA** utilice limpiadores abrasivos, acetona, amoníaco, thinner o solventes industriales.
  - **NUNCA** utilice toallas de papel o pañuelos desechables ásperos que puedan rayar la película del sensor.
  - **NUNCA** sumerja el lector ni permita que el líquido penetre por las junturas plásticas.

### 4.2. Factores Ambientales y Operativos
- **Luz Solar Directa:** Evite instalar el lector frente a ventanales donde la luz solar incida directamente sobre el prisma. La luz infrarroja del sol satura el sensor óptico CMOS interno provocando lecturas fallidas.
- **Condición Dérmica del Socio:**
  - *Dedos excesivamente resecos:* El sensor requiere cierta humedad/grasa natural para generar el contraste de crestas y valles. Si el socio tiene la piel muy reseca (común tras entrenar con tiza/magnesio o en climas fríos), pídale que frote su dedo ligeramente contra su frente o dorso de la mano antes de apoyar el dedo.
  - *Dedos sudorosos o mojados:* El exceso de líquido deforma el patrón de luz. Seque el dedo con una toalla limpia antes del escaneo.
- **Posición del Dedo:** El dedo debe apoyarse plano y centrado sobre el prisma con una presión suave y uniforme. No deslice el dedo.

---

## 5. Operación y Funcionamiento de la Caché Biométrica (`BiometricCache`)

En la **Fase 3** se implementó la arquitectura de caché en memoria de alto rendimiento ([BiometricCache.cs](../BiometricApp/BiometricApp/BiometricApp/BiometricCache.cs)). Los operadores deben conocer su comportamiento en producción:

```mermaid
sequenceDiagram
    participant Operador as Operador / Socio
    participant Lector as Lector U.are.U 4500
    participant Cache as BiometricCache (RAM)
    participant DB as SQL Server (SistemaGimnasio)

    Note over Cache,DB: Arranque o primera verificación
    Lector->>Cache: Huella capturada (FMD)
    alt Caché Vacía o Sucia
        Cache->>DB: Carga única SELECT (id, nombre, huella...)
        DB-->>Cache: Lista de miembros y plantillas XML
        Cache->>Cache: Deserializa XML a FMD en RAM (Snapshot inmutable)
    end
    Cache->>Cache: Comparación 1:N en memoria RAM (< 5 ms)
    Cache-->>Operador: Acceso Concedido / Denegado

    Note over Operador,DB: Operación de Alta / Pago en Recepción
    Operador->>DB: Guardar Miembro / Registrar Pago
    Operador->>Cache: NotificadorCambioMiembro.Notificar() -> Invalidar()
    Note over Cache: Marca _version++ y necesitaRecarga = true
    Note over Cache: En el siguiente escaneo físico recarga en background sin bloquear UI
```

### 5.1. Beneficios Operativos
- **Cero recargas de plantillas por escaneo:** Tras la precarga inicial, el lector compara en memoria contra la lista de plantillas. Cada lectura consulta solo la fila de `dbo.VersionHuellas`; las plantillas se vuelven a leer únicamente si cambió, por ejemplo porque otro puesto registró, reemplazó o eliminó una huella.
- **La caché solo identifica:** desde la issue #9 el nombre, plan y vigencia guardados en la caché ya no deciden el acceso. Tras identificar al socio, `ServicioAsistencia` hace una consulta breve a SQL Server para tomar la decisión con datos vigentes y registrar la asistencia (ver [ASISTENCIA.md](ASISTENCIA.md)).
- **Inmutabilidad Thread-Safe:** El matching opera sobre una instantánea inmutable copy-on-write, previniendo condiciones de carrera con la recepción.

### 5.2. Mecanismo de Cooldown ante Caídas de SQL Server
Si la conexión de red con SQL Server se interrumpe temporalmente:
1. `BiometricCache` detecta el fallo y entra en estado de **Cooldown / Backoff** (`EnCooldown = true`).
2. Durante el periodo de enfriamiento (configurable, por defecto 5 segundos), los siguientes intentos de escaneo no saturan la base de datos con reintentos fallidos en bucle ni congelan el hilo del lector.
3. La interfaz reporta de forma segura el fallo de comunicación sin arrojar excepciones no controladas.
4. Una vez restablecido SQL Server y expirado el tiempo de enfriamiento, el siguiente escaneo recarga automáticamente la caché y normaliza la operación.

---

## 6. Contingencia de Acceso ante SQL Server Caído o Lector Sin Respuesta

La decisión de acceso se toma siempre con los datos vigentes de SQL Server ([ASISTENCIA.md](ASISTENCIA.md)). Sin base de datos el sistema no puede saber si un plan sigue vigente, así que **nunca admite automáticamente**.

### 6.1. Cómo se reconoce

- La vista de acceso muestra en ámbar **«NO ADMITIR: datos no disponibles»** (estado `DatosNoDisponibles`) con el siguiente paso «No admitir automáticamente. Aplicar la contingencia…».
- Ocurre igual con la huella y con la entrada manual. La entrada manual tampoco registra nada mientras SQL esté caído.
- Causas típicas: servicio SQL detenido, red caída, base en mantenimiento u `OFFLINE`, credenciales del login de la aplicación revocadas.

### 6.2. Lector sin respuesta (SQL disponible)

1. Usar el bloque **«Entrada manual (sin lector)»** de la vista de acceso: ID de socio y motivo (p. ej. «lector sin respuesta»).
2. El sistema aplica la misma regla que con la huella, registra la asistencia con origen `MANUAL` a nombre del operador y deja la auditoría `ASISTENCIA_MANUAL` en la misma transacción. Un intento no admitido también queda auditado como `DENEGADO`.

Para un socio que no usa huella (no por una falla del lector), siga el procedimiento propuesto en [DATOS_BIOMETRICOS.md](DATOS_BIOMETRICOS.md#sin-huella), pendiente de aprobación. Ese documento explica también qué se guarda de cada huella, cómo quitarla y qué queda en los respaldos.

### 6.3. SQL Server caído: registro en papel

1. **Avisar al responsable** del gimnasio y a soporte. Anotar la hora de inicio de la caída.
2. **Decidir la admisión manualmente** solo con evidencia verificable (comprobante de pago reciente, credencial). Si hay duda, no admitir.
3. **Registrar cada entrada en la hoja de contingencia** (formato en papel, una línea por persona):

   | Fecha y hora | ID de socio | Nombre | Evidencia revisada | Operador | Firma |
   | :--- | :--- | :--- | :--- | :--- | :--- |

   La hoja contiene datos personales: se guarda bajo llave. Sus entradas **no se cargan al sistema** (ver §6.4): es la única constancia de ese día.
4. **No** registrar pases de día ni cobros en papel como si fueran asistencia. Los cobros siguen su propio procedimiento.

### 6.4. Cuando SQL Server vuelve

- Recepción comprueba que la vista de acceso muestra decisiones normales y vuelve a registrar las entradas con la huella o con **«Entrada manual (sin lector)»**.
- **No** pasar la hoja al sistema con la entrada manual: guardaría la hora actual, no la anotada en papel.
- Recepción entrega la hoja a la administración, que la conserva bajo llave. Hoy nadie puede cargarla desde la aplicación, tampoco un administrador.

#### Referencia: carga posterior, retirada de la interfaz

> Los bloques «Carga de hoja de contingencia» y «Excepción de acceso» se retiraron porque el gimnasio no los usa. Lo que sigue, incluida la conciliación, describe el servicio de Core, que se conserva, por si se recuperan. **No es un procedimiento vigente.**

La carga era exclusiva de un **administrador** (permiso `CargarAsistenciaContingencia`).

- **Requisito:** `ZonaHorariaGimnasio` debe estar configurada en el puesto y la misma zona fijada en el servidor por el DBA (§6.6). Sin ellas la carga se rechaza con un mensaje explícito.
- **Sesión del servidor:** la carga se atribuye al administrador de la sesión que abrió el servidor al iniciar sesión, no al que declare el puesto. Si el sistema pide volver a iniciar sesión, cerrar sesión y entrar de nuevo con la cuenta de administración.
- El resultado se muestra en el propio bloque, en tono neutro: «Entrada histórica registrada», «a revisar», «ya registrada» o «no registrada». Nunca aparece como «ADMITIR» en el panel de decisión, porque la persona de la hoja ya no está en recepción.

1. Anotar el **periodo de caída** (inicio y fin, `dd/MM/aaaa HH:mm`, hora del gimnasio) a partir del aviso del paso 6.3.1 y del registro de soporte.
2. Por cada línea de la hoja, introducir el ID de socio, la **hora anotada en papel** y un motivo con la referencia de la hoja (p. ej. `hoja 3, línea 7`). El sistema:
   - convierte la hora de papel a UTC con la regla de la zona **en esa fecha**, no con el desfase actual, así que reintentar después de un cambio de horario no duplica;
   - rechaza una hora **inexistente** (el reloj se adelantó). Para una hora **repetida** (el reloj se atrasó) hay que indicar en el selector si fue la primera o la segunda vez;
   - compara el periodo **en UTC, después de convertir** cada extremo: una caída que empieza en la primera 01:50 y termina en la segunda 01:10 del atraso del reloj es válida;
   - rechaza una hora **futura**, comparada al segundo con el servidor, un **fin de caída futuro** (aunque la hora anotada sea pasada), una hora fuera del periodo de caída, una caída de más de 7 días o una caída de hace más de 30 días;
   - evalúa la regla en la **fecha de la hoja**. Si el plan actual no la cubre, por ejemplo porque el socio renovó después, consulta el **historial de pagos** (`dbo.Pagos`, con duración histórica) **en el orden en que se registraron los cobros**. Si tampoco lo confirma, o si un pago fechado antes se registró después de otro (historial inconsistente), la entrada se registra **«a revisar»** (`RequiereRevision = 1`) en lugar de perderse;
   - registra la asistencia con origen `CONTINGENCIA`. El servidor deriva `FechaHora` de la UTC con la zona del gimnasio. `FechaRegistroUtc` guarda cuándo se cargó;
   - aplica la ventana anti-duplicado **alrededor de la hora declarada**: dos entradas reales del mismo socio a las 09:00 y a las 10:00 se conservan las dos, y cargar dos veces la misma línea no la duplica (`DUPLICADA_EN_VENTANA`);
   - audita cada intento como `ASISTENCIA_CONTINGENCIA`, con operador, motivo, hora declarada, periodo de caída y `Revision=A_REVISAR` cuando corresponde.
   - Inserta mediante el procedimiento `dbo.usp_Asistencia_RegistrarContingencia` (`EXECUTE AS OWNER`), que **valida en el servidor** (administrador de la sesión del servidor, hora no futura, periodo, ventana) e inserta la entrada y su auditoría en **su propia transacción**: si la auditoría falla, no queda la entrada. Un trigger rechaza cualquier `INSERT` directo de filas `CONTINGENCIA` por el rol de la aplicación.
3. Si el sistema responde «no registrada» (socio inexistente) o «a revisar» (vigencia no confirmada), registrar una **excepción de acceso** con motivo que cite la hoja y la línea. No forzar la asistencia de otra forma.

#### Conciliación antes de destruir la hoja

1. En **Auditoría**, filtrar la categoría `ACCESO` en el periodo de carga y contar los eventos `ASISTENCIA_CONTINGENCIA`. Debe haber exactamente uno por línea de la hoja (`REGISTRADA`, `DUPLICADA_EN_VENTANA` o `NO_ADMITIDO`).
2. Revisar cada diferencia:
   - **Faltan eventos:** cargar las líneas pendientes.
   - **`DUPLICADA_EN_VENTANA` de una línea distinta:** dos líneas del mismo socio con menos de la ventana configurada entre ellas (5 min por defecto) cuentan como una entrada. Anotarlo en la hoja.
   - **`NO_ADMITIDO` o `Revision=A_REVISAR`:** comprobar que existe la excepción de acceso del punto 3. Para encontrar las entradas a revisar en SQL: `SELECT * FROM dbo.Asistencias WHERE RequiereRevision = 1`.
3. El responsable firma la hoja como conciliada, con la fecha y el número de líneas, eventos y excepciones. Solo entonces se destruye la hoja. Hasta ese momento se guarda bajo llave.

### 6.5. Verificación automatizada

`scripts/test-asistencia.ps1` simula la caída de dos formas: una conexión a un servidor inaccesible (suite en memoria) y la base de pruebas puesta en `OFFLINE` durante el acceso (suite SQL en vivo, obligatoria en CI). La prueba `OFFLINE` cubre:

- la huella y la entrada manual;
- la apertura de la vista con la revalidación real del operador contra `dbo.Operadores`;
- la caché biométrica vacía o invalidada, que debe señalar `DatosNoDisponibles` en lugar de un simple error del lector.

En todos los casos exige `DatosNoDisponibles`, que no se admita y que no se cree ninguna entrada.

### 6.6. Calendario común (zona horaria del gimnasio)

El «día» que decide si un plan está vigente lo define `ZonaHorariaGimnasio` en `Sistema_Gimnasio/App.config`, con un identificador de zona de Windows (p. ej. `Central Standard Time (Mexico)`). Si se deja vacío, se usa la hora local del servidor SQL. Mantener alineados SQL y puestos:

- Configurar la **misma zona horaria de Windows** en el servidor SQL y en todos los puestos, con sincronización NTP (`w32tm /query /status`).
- Si el servidor SQL está en otra zona (p. ej. alojado en UTC), configurar `ZonaHorariaGimnasio` en todos los puestos con el mismo valor.
- Un identificador de zona desconocido no se ignora: la vista de acceso muestra `DatosNoDisponibles` hasta que se corrija.
- La carga de la hoja de contingencia **exige** `ZonaHorariaGimnasio`, porque convierte horas pasadas con la regla de horario de verano de cada fecha.
- El servidor también necesita la zona, para derivar la hora local de cada entrada de contingencia a partir de su UTC. Tras aplicar la migración 006, el DBA la fija una vez con el **mismo** identificador que `ZonaHorariaGimnasio`:

  ```powershell
  sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -Q "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'Central Standard Time (Mexico)';"
  ```

  *(Use `-C` solo en instancia local cuando `sqlcmd` utilice ODBC Driver 18 con certificado autofirmado; ver nota de compatibilidad en la sección 2.1).*

  Si la zona del puesto y la del servidor no coinciden, la carga se rechaza con un mensaje explícito. El login de la aplicación no puede cambiarla.

