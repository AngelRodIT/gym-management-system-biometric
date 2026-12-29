# Manual Integral de Despliegue e Instalación — Sistema Gimnasio

> [!NOTE]
> **Documento Operativo — Fase 4.** Este manual detalla los procedimientos técnicos y operativos necesarios para el despliegue del sistema en estaciones de recepción, puestos de control biométrico y servidores de base de datos. Se encuentra redactado en español y alineado con los estándares del repositorio.

---

## 1. Arquitectura y Topología de Despliegue

El **Sistema de Administración de Gimnasio** es una solución de escritorio cliente para entornos Windows, estructurada en tres capas de software y un subsistema de hardware biométrico:

```mermaid
flowchart TD
    subgraph UI_Layer ["Capa de Presentación (WPF / WinForms Host)"]
        WPF["Sistema_Gimnasio (WPF .NET 4.8)"]
        BioApp["BiometricApp (WinForms UserControl Host)"]
        WPF -->|Hospeda mediante WindowsFormsHost| BioApp
    end

    subgraph Core_Layer ["Capa de Lógica y Datos"]
        Core["Gym_System.Core (Class Library .NET 4.8)"]
        WPF --> Core
        BioApp --> Core
        Cache["BiometricCache (Caché In-Memory 1:N)"]
        BioApp --> Cache
    end

    subgraph Hardware_Layer ["Subsistema Biométrico Físico"]
        Libs[".NET SDK Wrappers (libs/DPUruNet.dll)"]
        RTE["DigitalPersona RTE Runtime (C++ nativo)"]
        Reader["Lector DigitalPersona U.are.U 4500 (USB)"]
        BioApp --> Libs
        Libs --> RTE
        RTE --> Reader
    end

    subgraph Data_Layer ["Capa de Persistencia"]
        SQL[("Microsoft SQL Server / Express\nBase: SistemaGimnasio")]
        Core -->|ADO.NET GymDbConnection| SQL
        Cache -.->|Precarga inicial / Recarga versionada| SQL
    end
```

### Topologías de Implementación

1. **Topología Monopuesto (Recepción / Mostrador Todo en Uno):**
   - La estación de trabajo aloja el motor de base de datos **SQL Server Express** local (`.\SQLEXPRESS01`), la aplicación de escritorio y el lector biométrico conectado directamente por USB.
   - Es el escenario por defecto y más habitual en gimnasios de tamaño mediano o pequeño.
   - Modo de autenticación recomendado: **Windows Authentication (`Integrated Security=True`)**.

2. **Topología Distribuida / Red Local (Servidor + Terminales de Control):**
   - Un equipo dedicado o servidor en LAN aloja la instancia de **SQL Server**.
   - Múltiples terminales (recepción de ventas, torniquete de acceso biométrico con PC embebido) ejecutan la aplicación cliente conectándose al servidor central a través de la red local (puerto 1433 TCP).

---

## 2. Requisitos Previos del Sistema

### Hardware
- **Procesador:** Intel Core i3 / AMD Ryzen 3 o superior (x86 / x64).
- **Memoria RAM:** Mínimo 4 GB (se recomiendan 8 GB para ejecución fluida con SQL Server Express).
- **Almacenamiento:** 2 GB de espacio libre en disco (SSD recomendado).
- **Puertos:** Puerto USB 2.0 / 3.0 tipo A energizado para el lector biométrico.
- **Dispositivo Biométrico:** Lector óptico de huellas dactilares **DigitalPersona U.are.U 4500 Fingerprint Reader**.

### Software y Sistema Operativo
- **Sistema Operativo:** Windows 10 (versión 1809 o superior) / Windows 11 (64-bit recomendado).
- **Framework Base:** Microsoft .NET Framework 4.8 Runtime (preinstalado en Windows 10 recientes o descargable desde el canal oficial de Microsoft).
- **Herramientas de Compilación (si se despliega desde código fuente):**
  - Visual Studio 2022 (Community, Professional o Enterprise) con la carga de trabajo *Desarrollo de escritorio de .NET*, o
  - Visual Studio Build Tools 2022 / 2026 con MSBuild y SDK .NET Framework 4.8.
- **Motor de Base de Datos:**
  - Microsoft SQL Server 2019 / 2022 o SQL Server Express 2019 / 2022.

---

## 3. Puesta en Marcha de la Base de Datos

### 3.1. Instalación de SQL Server Express
1. Descargue el instalador oficial de **SQL Server Express** desde el portal de descargas de Microsoft.
2. Seleccione el tipo de instalación **Básica** o **Personalizada**.
3. Si utiliza una instalación personalizada, asigne un nombre a la instancia o conserve la instancia por defecto. El proyecto está configurado de fábrica para la instancia nombrada:
   ```text
   .\SQLEXPRESS01
   ```
   *(Nota: si su instancia se denomina `.\SQLEXPRESS` o `(local)`, deberá reflejarlo en los archivos de configuración como se detalla en la sección 4).*
4. En la configuración de autenticación, seleccione **Modo mixto (Autenticación de SQL Server y de Windows)** o **Modo de autenticación de Windows**.

### 3.2. Configuración de Protocolos de Red (SQL Server Configuration Manager)
Si las terminales de acceso se conectan mediante red local:
1. Abra **SQL Server Configuration Manager**.
2. Navegue a **Configuración de red de SQL Server** > **Protocolos de SQLEXPRESS01** (o el nombre de su instancia).
3. Asegúrese de que **Memoria compartida** (*Shared Memory*) esté **Habilitada**.
4. Habilite **TCP/IP** y **Canalizaciones con nombre** (*Named Pipes*).
5. En las propiedades de **TCP/IP**, pestaña **Direcciones IP**, asegúrese de que `IPAll` tenga configurado el puerto TCP `1433` (o un puerto estático definido por su administrador de redes).
6. Inicie o reinicie el servicio **SQL Server (SQLEXPRESS01)**.
7. Si utiliza instancias con nombre a través de la red, inicie el servicio **SQL Server Browser** y configúrelo en inicio Automático.

### 3.3. Creación de la Base de Datos mediante Script DDL
El esquema formal de la base de datos se encuentra en el repositorio en:
`database/SistemaGimnasio.sql`

#### Opción A: Mediante SQLCMD (Línea de comandos / PowerShell)
Abra PowerShell o CMD como Administrador y ejecute:
```powershell
sqlcmd -S .\SQLEXPRESS01 -E -b -C -i "database/SistemaGimnasio.sql"
```
*(El modificador `-E` utiliza autenticación integrada de Windows con el usuario administrador actual; `-C` confía en el certificado autofirmado de la instancia local cuando `sqlcmd` usa ODBC Driver 18 — úselo solo en conexiones locales, nunca en red, y omítalo si su versión de `sqlcmd` no lo admite; ver [OPERATIONS.md](OPERATIONS.md), sección 2.1).*

#### Opción B: Mediante SQL Server Management Studio (SSMS) o Azure Data Studio
1. Inicie SSMS y conéctese a la instancia `.\SQLEXPRESS01`.
2. Abra el archivo [SistemaGimnasio.sql](../database/SistemaGimnasio.sql).
3. Presione **F5** o haga clic en **Ejecutar**.
4. Compruebe que la salida confirme la creación de la base `SistemaGimnasio` y las tablas correspondientes.

### 3.4. Verificación de Objetos Creados
Compruebe la existencia de las 4 tablas principales y sus restricciones:
- `dbo.Membresias`: Catálogo de tipos de membresía, duración y precio.
- `dbo.Miembros`: Información del socio, estado, vigencias y huella biométrica (`NVARCHAR(MAX)`).
- `dbo.Pagos`: Historial de transacciones financieras registradas.
- `dbo.Visitas`: Control de accesos de visitas de pase diario.
- Claves foráneas: `FK_Pago_Membresia` con borrado en cascada (`ON DELETE CASCADE`) y `FK_Miembro_Membresia` sin cascada (restricción referencial estándar sin eliminación en cascada para preservar la integridad de los socios, alineado con `database/SistemaGimnasio.sql`).

---

## 4. Política de Seguridad y Permisos Mínimos (Least-Privilege)

> [!IMPORTANT]
> **Principio de Mínimo Privilegio:** La aplicación en tiempo de ejecución **NUNCA** debe ejecutarse con privilegios administrativos (`sysadmin` o `sa`). Los privilegios de administración del motor se reservan exclusivamente para la instalación inicial y el mantenimiento de infraestructura.

### 4.1. Separación de Roles
1. **Rol de Aprovisionamiento e Instalación:**
   - Usuario: Administrador del sistema / DBA.
   - Permisos requeridos: `sysadmin` o `dbcreator` para crear la base de datos y ejecutar el script DDL inicial.
2. **Rol de Operación en Runtime (Aplicación Gym System):**
   - Usuario: Cuenta de servicio local, usuario de Windows del operador o login dedicado de SQL.
   - Permisos requeridos: Exclusivamente lectura y escritura de datos sobre las 4 tablas de la base de datos `SistemaGimnasio`.

### 4.2. Escenario 1: Autenticación Integrada de Windows (Configuración Predeterminada)
La configuración estándar de desarrollo del repositorio utiliza `Integrated Security=True`. Sin embargo, en **producción con cuentas de operador y auditoría**, la cuenta de Windows del puesto de recepción **NUNCA** debe recibir `sysadmin`, `db_owner`, `db_datareader` ni `db_datawriter` (conceder `db_datawriter` permitiría alterar o borrar `dbo.AuditoriaOperaciones`, `dbo.Operadores` o `dbo.Pagos` directamente desde SSMS o `sqlcmd`).

Si una estación existente tenía asignados roles amplios (`db_owner`, `db_datareader` o `db_datawriter`) a una cuenta de Windows de recepción, **revoque primero esos permisos amplios**:

```sql
USE SistemaGimnasio;
GO

-- 1. REVOCAR membresías amplias previas si existían
IF IS_ROLEMEMBER(N'db_owner', N'OperadorGymUser') = 1
    ALTER ROLE [db_owner] DROP MEMBER [OperadorGymUser];
IF IS_ROLEMEMBER(N'db_ddladmin', N'OperadorGymUser') = 1
    ALTER ROLE [db_ddladmin] DROP MEMBER [OperadorGymUser];
IF IS_ROLEMEMBER(N'db_datareader', N'OperadorGymUser') = 1
    ALTER ROLE [db_datareader] DROP MEMBER [OperadorGymUser];
IF IS_ROLEMEMBER(N'db_datawriter', N'OperadorGymUser') = 1
    ALTER ROLE [db_datawriter] DROP MEMBER [OperadorGymUser];
GO

-- 2. En producción con login SQL dedicado (Escenario 2), retirar el acceso SQL directo de la cuenta Windows de recepción:
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'OperadorGymUser')
    DROP USER [OperadorGymUser];
GO

USE master;
GO
IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'RECEPCION-PC\OperadorGym')
    DROP LOGIN [RECEPCION-PC\OperadorGym];
GO
```

> [!NOTE]
> Si en un entorno de laboratorio o servicio dedicado requiere usar una cuenta Windows concreta sin login SQL, aplique `scripts/Configure-SqlLeastPrivilege.sql` pasando ese principal en `-v AppSqlUser=...` para asignarle **únicamente** el rol granular `[rl_GymAppRuntime]` (nunca `db_datawriter`).

### 4.3. Escenario 2: Autenticación SQL Server con Rol `[rl_GymAppRuntime]` (Recomendado para Producción)
Cree un login SQL dedicado exclusivamente a la aplicación y aplique el script idempotente [scripts/Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql), que crea el rol `[rl_GymAppRuntime]`, revoca cualquier membresía previa en `db_owner`/`db_ddladmin`/`db_datareader`/`db_datawriter`, concede solo permisos granulares por tabla y deniega `UPDATE`/`DELETE` sobre las tablas de auditoría y permisos DDL (`ALTER`, `ALTER ANY SCHEMA`, `CREATE TABLE`, `TAKE OWNERSHIP`, etc., sin `DENY CONTROL` ni `DENY CONNECT` a nivel de base):

```sql
USE master;
GO

-- 1. Crear Login seguro (reemplace <PasswordSeguro> por una contraseña robusta generada fuera de Git)
IF NOT EXISTS (SELECT * FROM sys.server_principals WHERE name = N'GymAppRuntimeUser')
BEGIN
    CREATE LOGIN [GymAppRuntimeUser]
    WITH PASSWORD = N'<PasswordSeguro>',
         CHECK_EXPIRATION = ON,
         CHECK_POLICY = ON;
END;
GO
```

A continuación ejecute desde PowerShell (como DBA, tras aplicar `database/migrations/002_operadores_auditoria.sql`):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C `
    -v AppSqlUser="GymAppRuntimeUser" `
    -i "scripts/Configure-SqlLeastPrivilege.sql"
```

El script falla de forma cerrada si falta `-v AppSqlUser`, si el login no existe en `master` o si la migración `002` no fue aplicada. Consulte [Docs/OPERADORES_SEGURIDAD.md](OPERADORES_SEGURIDAD.md) para el detalle completo del rol `[rl_GymAppRuntime]` y el riesgo residual documentado.

> [!WARNING]
> Si adopta Autenticación SQL, debe proteger el archivo `App.config` en el disco de la estación de trabajo mediante permisos NTFS restrictivos (solo lectura para el usuario operador) o aplicar cifrado de sección mediante la herramienta oficial de .NET `aspnet_regiis -pef "connectionStrings"`.

---

## 5. Configuración de Cadenas de Conexión (`GymDbConnection`)

El sistema utiliza la clave centralizada `GymDbConnection`. Existen dos archivos de configuración que deben mantenerse **estrictamente idénticos**:

1. [Sistema_Gimnasio/App.config](../Sistema_Gimnasio/App.config): Configuración del ejecutable principal WPF (`Sistema_Gimnasio.exe`).
2. [BiometricApp/BiometricApp/BiometricApp/App.config](../BiometricApp/BiometricApp/BiometricApp/App.config): Configuración utilizada por el ejecutable de pruebas biométricas (`BiometricApp.exe`).

### Estructura de la Cadena de Conexión

#### Para Autenticación de Windows (Predeterminada):
```xml
<connectionStrings>
    <add name="GymDbConnection"
         connectionString="Data Source=.\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True"
         providerName="System.Data.SqlClient" />
</connectionStrings>
```

#### Para Autenticación SQL Server en Red (TLS Obligatorio):
```xml
<connectionStrings>
    <add name="GymDbConnection"
         connectionString="Data Source=sql-gimnasio.local,1433;Initial Catalog=SistemaGimnasio;User ID=GymAppRuntimeUser;Password=<PasswordSeguro>;Integrated Security=False;Encrypt=True;TrustServerCertificate=False"
         providerName="System.Data.SqlClient" />
</connectionStrings>
```

**Política de cifrado en red y certificado del servidor:**
- En despliegues de red local (servidor SQL separado de los puestos), la cadena **debe** incluir `Encrypt=True;TrustServerCertificate=False` y apuntar al FQDN del servidor que coincide con el `CN`/`SAN` del certificado TLS.
- **Certificado en SQL Server:** Instale en el servidor SQL un certificado TLS emitido por la CA interna del dominio (o un certificado de servidor cuya raíz/certificado público se instale en *Entidades de certificación raíz de confianza* de cada estación cliente), vincúlelo en **SQL Server Configuration Manager** > *Protocolos* > *Propiedades* > pestaña *Certificado* y active **Forzar cifrado** (*Force Encryption = Yes*). No utilice `Encrypt=False` ni `TrustServerCertificate=True` en red, pues las credenciales y tokens de sesión viajarían expuestos a interceptación.
- **Validación en la aplicación (rechazo cerrado):** `Gym_System.Core.ValidadorConexionSql` **rechaza** (`InvalidOperationException`) cualquier conexión SQL de red que no tenga `Encrypt=True` y `TrustServerCertificate=False`. Las conexiones locales (`.`, `.\SQLEXPRESS01`, `(local)`, `(localdb)\...`, `localhost`, `127.0.0.1`, `::1`, memoria compartida `lpc:` o el propio equipo) pueden operar sin TLS.
- **Instalador:** `Install-Gym.ps1` aplica la misma regla (carga `Gym_System.Core.ValidadorConexionSql` del paquete). En una instalación nueva contra una instancia de red genera `GymDbConnection` con `Encrypt=True;TrustServerCertificate=False`. En una actualización, si la cadena conservada sería rechazada por la nueva versión, cancela sin cambios con un mensaje claro; con `-MigrarCadenaConexionTls` la reescribe con TLS (solo cadenas en texto plano; una sección cifrada debe corregirse y volver a cifrarse) y, antes de crear el journal, migrar la base o activar la versión, se conecta con esa cadena migrada (`Encrypt=True;TrustServerCertificate=False`, certificado validado; también con `-SkipDatabase`). Si el certificado del servidor no es de confianza o no coincide con el nombre de `Data Source`, cancela sin cambios en la aplicación, la base ni la configuración.
- La misma política cubre la caché de plantillas de huella (`BiometricApp.BiometricCache`): la aplicación le inyecta el validador al arrancar (`App.OnStartup`) y, si faltara, la carga se rechaza sin conectar y el puesto queda en «datos no disponibles» (contingencia), nunca descarga plantillas por red sin TLS verificado.

> [!TIP]
> Tras modificar cualquier cadena de conexión, ejecute siempre el script de consistencia del repositorio para verificar que no existan discrepancias:
> `powershell -ExecutionPolicy Bypass -File scripts/verify-reproducibility.ps1`

---

## 6. Instalación y Configuración de Hardware Biométrico (DigitalPersona U.are.U 4500)

El lector **DigitalPersona U.are.U 4500** es un sensor óptico USB de alta precisión que captura minucias dactilares y las convierte en plantillas biométricas compatibles con el estándar ANSI/ISO.

### 6.1. Adquisición del Runtime y Controladores Oficiales
> [!CAUTION]
> **Paso Manual del Proveedor:** Los controladores y el paquete de tiempo de ejecución (*RTE - Run-Time Environment*) son propiedad comercial de **HID Global / DigitalPersona (Crossmatch)**. No se encuentran incluidos ni deben subirse al repositorio Git.
>
> El operador debe obtener el paquete instalador oficial (**DigitalPersona One Touch for Windows RTE** o **DigitalPersona U.are.U RTE for Windows**, versión 3.0 o superior) a través de los canales autorizados de HID Global o mediante los medios de instalación provistos con el hardware adquirido.

### 6.2. Instalación de Drivers en el Sistema Operativo
1. Desconecte el lector USB del equipo antes de iniciar la instalación de los controladores.
2. Ejecute el instalador oficial del fabricante (`Setup.exe` provisto por HID Global).
3. Instale el paquete que corresponda a **Windows**: `RTE\x64` en Windows de 64 bits, `RTE\x86` en Windows de 32 bits. El `x86` de la versión 3.2.0 rechaza instalarse en Windows de 64 bits, y el `x64` incluye las bibliotecas nativas de 64 y de 32 bits:
   - Aunque el proyecto compila en plataforma `AnyCPU`, MSBuild genera `Sistema_Gimnasio.exe` como **`AnyCPU-32BitPreferred`**, por lo que la aplicación siempre se ejecuta como proceso de **32 bits** (incluso en Windows x64) y carga las bibliotecas nativas de 32 bits (`SysWOW64` en Windows x64; `System32` en Windows x86). Consulte la sección 10.1 y la salida de `Install-Gym.ps1 -DiagnoseOnly` (`bitsProcesoAplicacion`).
4. Complete el asistente de instalación y reinicie el equipo. El instalador puede reiniciarlo por su cuenta: cierre antes los demás programas.
5. Conecte el lector DigitalPersona U.are.U 4500 en un puerto USB directo del equipo (evite concentradores o *hubs* USB pasivos sin alimentación).

### 6.3. Verificación en el Administrador de Dispositivos
1. Presione `Win + X` y seleccione **Administrador de dispositivos** (`devmgmt.msc`).
2. Compruebe que el lector figure correctamente reconocido en una de las siguientes ramas:
   - **Dispositivos biométricos** > *DigitalPersona U.are.U 4500 Fingerprint Reader*, o
   - **Controladoras de bus serie universal (USB)** > *DigitalPersona Fingerprint Reader*.
3. Verifique en las propiedades del dispositivo que el estado indique: *"Este dispositivo funciona correctamente"*.
4. Identificadores de hardware esperados: `USB\VID_05BA&PID_000A`.

### 6.4. Ensamblados Administrados en `libs/` y Arquitectura del SDK
El repositorio incluye en la carpeta `libs/` los ensamblados administrados de interoperabilidad .NET:
- [libs/DPUruNet.dll](../libs/DPUruNet.dll): Núcleo de reconocimiento, comparación 1:1, 1:N y gestión de plantillas FMD.
- [libs/DPCtlUruNet.dll](../libs/DPCtlUruNet.dll): Controles de captura de interfaz gráfica y eventos de enrolamiento.
- [libs/DPXUru.dll](../libs/DPXUru.dll): Transformaciones y utilidades nativas extendidas.
- [libs/DPCtlXUru.dll](../libs/DPCtlXUru.dll): Controles extendidos de interfaz.

**Relación Arquitectónica:**
Las DLLs de `libs/` son wrappers administrados en C#/.NET. Estas librerías delegan la interacción física y el procesamiento matemático a los módulos nativos C++ instalados en el sistema por el RTE oficial (`dpfpapi.dll`, `dpfpenrl.dll`, `dpfpver.dll` en `%WINDIR%\System32` o `%WINDIR%\SysWOW64`).

> [!NOTE]
> Los proyectos del repositorio compilan en plataforma **AnyCPU** con preferencia de 32 bits (**`AnyCPU-32BitPreferred`**), por lo que en Windows x64 el proceso se ejecuta a **32 bits** y los wrappers de `libs/` cargan las bibliotecas nativas x86 del **RTE DigitalPersona** (ubicadas en `%WINDIR%\SysWOW64` en Windows x64 o `%WINDIR%\System32` en Windows x86). Ver sección 10.1.

### 6.5. Validación del Lector desde la Aplicación
1. **Detección Automática:** Al abrir la ventana de control de acceso ([SistemaAcceso.xaml.cs](../Sistema_Gimnasio/SistemaAcceso.xaml.cs)), el componente `FingerprintManager` inicializa la colección de lectores mediante `ReaderCollection.GetReaders()`.
2. **Lector Presente:** El lector encenderá su luz guía roja en el prisma óptico y la interfaz mostrará el estado listo para captura.
3. **Tolerancia a Desconexión (Fase 3):** Si el lector no está conectado o se desconecta físicamente en caliente, la aplicación captura los códigos de error `DP_DEVICE_FAILURE` y `DP_INVALID_DEVICE` de forma segura, evitando cierres inesperados del proceso y manteniendo la funcionalidad de búsqueda manual por teclado.

---

## 7. Compilación y Despliegue de Ejecutables

### 7.1. Restauración de Paquetes NuGet
Desde la raíz del repositorio, restaure las dependencias externas con MSBuild:
```powershell
msbuild Sistema_Gimnasio.sln /t:restore /p:RestorePackagesConfig=true
```

### 7.2. Compilación de la Solución
Compile la solución en modo `Release` (o `Debug` para pruebas de desarrollo):
```powershell
msbuild Sistema_Gimnasio.sln /p:Configuration=Release
```
*Ruta explícita con Visual Studio 2022:*
```powershell
& "C:\Program Files\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\MSBuild.exe" Sistema_Gimnasio.sln /p:Configuration=Release
```

### 7.3. Directorio de Distribución Binaria
Al compilar en modo `Release`, los artefactos de ejecución se generan en:
`Sistema_Gimnasio/bin/Release/`

Dicho directorio contiene:
- `Sistema_Gimnasio.exe` (Ejecutable principal)
- `Sistema_Gimnasio.exe.config` (Copia del `App.config` con la cadena de conexión)
- `Gym_System.Core.dll` (Lógica de acceso a datos y reglas de negocio)
- `BiometricApp.dll` (Controles biométricos y motor de caché)
- `DPUruNet.dll`, `DPCtlUruNet.dll`, `DPXUru.dll`, `DPCtlXUru.dll` (Copiadas automáticamente desde `libs/`)
- Dependencias de paquetes NuGet (`MahApps.Metro.IconPacks.*`, `NodaTime.dll`, `System.Drawing.Common.dll`, etc.)

---

## 8. Verificación Post-Despliegue

Finalizada la instalación y configuración, ejecute la siguiente batería de validación para certificar la estación de trabajo:

1. **Chequeo de Consistencia Estática:**
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/verify-reproducibility.ps1
   ```
2. **Chequeo de Despliegue y Documentación (Fase 4):**
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/test-phase4.ps1
   ```
3. **Prueba de Enrolamiento:**
   - Inicie `Sistema_Gimnasio.exe`.
   - Diríjase a **Miembros** > **Agregar Miembro**.
   - Presione el botón de captura de huella y realice las 4 lecturas requeridas por el asistente. Verifique que la plantilla se serialice y guarde en la base de datos.
4. **Prueba de Acceso Biométrico:**
   - Abra la ventana de **Sistema de Acceso**.
   - Coloque el dedo recién enrolado en el lector.
   - Compruebe que la caché in-memory (`BiometricCache`) reconozca al socio en tiempo submétrico (< 100 ms) y que la vista de acceso muestre la decisión (admitir / no admitir), el motivo y el siguiente paso con datos vigentes de SQL ([Docs/ASISTENCIA.md](ASISTENCIA.md)).

---

## 9. Cuentas de Operador, Permisos y Auditoría

Tras crear o migrar la base de datos (`database/migrations/002_operadores_auditoria.sql`):

1. Configure el login SQL dedicado de la aplicación con privilegios mínimos por tabla (sin `UPDATE`/`DELETE` sobre `dbo.AuditoriaOperaciones` ni `dbo.AuditoriaArchivoTrimestral`, con `DENY SELECT` en columnas de credenciales y `DENY INSERT/UPDATE/DELETE` directos sobre `dbo.Operadores`, y sin acceso SQL directo para la cuenta Windows de recepción en producción) mediante [scripts/Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql).
2. **Bootstrap del primer administrador (solo DBA):** dado que `[rl_GymAppRuntime]` no puede insertar directamente en `dbo.Operadores` y el alta desde la aplicación exige un token de sesión de administrador válido, el DBA (con permisos `dbo`/`sysadmin` sobre SQL Server) debe dar de alta el primer administrador de forma interactiva con [scripts/Initialize-FirstAdmin.ps1](../scripts/Initialize-FirstAdmin.ps1). A partir de esa cuenta inicial, la gestión ordinaria de operadores se realiza desde la aplicación mediante los procedimientos almacenados de la migración `006`.
3. Consulte el detalle completo de roles, matriz de permisos, endurecimiento SQL, riesgo residual documentado, bloqueo por inactividad y retención trimestral en [Docs/OPERADORES_SEGURIDAD.md](./OPERADORES_SEGURIDAD.md).

---

## 10. Paquete Versionado, Instalación, Actualización y Reversión (Issue #14)

Desde el Issue #14 el puesto se instala desde un **paquete versionado** y no copiando a mano `bin/Release`. Se usan tres scripts:

| Script | Uso |
| :--- | :--- |
| [scripts/Build-Package.ps1](../scripts/Build-Package.ps1) | Genera el `.zip` versionado a partir del build Release. |
| [scripts/Install-Gym.ps1](../scripts/Install-Gym.ps1) | Instala, actualiza, revierte (`-Rollback`) o diagnostica (`-DiagnoseOnly`) el puesto. |
| [scripts/test-paquete.ps1](../scripts/test-paquete.ps1) | Ensayo aislado sobre SQL Server LocalDB. Se ejecuta en cada PR, en el check **`Build Release (Windows)`**. |

### 10.1. Generar el paquete

```powershell
msbuild Sistema_Gimnasio.sln /t:restore /p:RestorePackagesConfig=true /nologo
msbuild Sistema_Gimnasio.sln /t:Build /p:Configuration=Release '/p:Platform=Any CPU' /m /nologo
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Build-Package.ps1
```

El script deja en `artifacts/` estos dos archivos (la carpeta está en `.gitignore`):

- `SistemaGimnasio-<versión>-<commit>-<arquitectura>.zip`. La versión sale de la etiqueta `vX.Y.Z` del commit, si la hay; si no, de `AssemblyFileVersion` del ejecutable. El script falla si `AssemblyInfo.cs` y el binario no coinciden.
- `SistemaGimnasio-<...>.zip.sha256`, con el hash del paquete para comprobarlo al copiarlo al puesto.

> [!IMPORTANT]
> **Arquitectura real del build:** la cabecera PE del `Sistema_Gimnasio.exe` compilado en CI es **`AnyCPU-32BitPreferred`**: MSBuild compila con `/platform:anycpu32bitpreferred` porque el proyecto no fija `Prefer32Bit=false`. Por eso la aplicación se ejecuta como **proceso de 32 bits también en Windows x64** y necesita las bibliotecas nativas x86 en `SysWOW64`, que en Windows de 64 bits instala el **RTE DigitalPersona x64** (ver secciones 6.2 y 6.4). El nombre del paquete y el diagnóstico (`bitsProcesoAplicacion`) lo confirman.

`Build-Package.ps1` rechaza cualquier `.exe.config` o plantilla `.psd1` que contenga credenciales (`Password`, `Pwd`, `User ID`, `Uid`) o secciones cifradas, de modo que el paquete nunca incluye secretos. Las cadenas se leen con el analizador XML (atributos con comillas simples o dobles y entidades) y se analizan con `DbConnectionStringBuilder`, el mismo analizador de SqlClient (valores entrecomillados con `;` dentro); un `.config` que no sea XML válido o una cadena no analizable se rechazan. El diagnóstico enmascara la contraseña con el mismo analizador, nunca con expresiones regulares.

La CI publica ambos archivos como artefacto de cada ejecución, con el nombre del paquete y 30 días de retención.

Contenido del paquete:

| Carpeta / archivo | Contenido |
| :--- | :--- |
| `manifest.json` | Versión, commit, origen de la versión, arquitectura de cada ensamblado (leída de la cabecera PE: `AnyCPU`, `AnyCPU-32BitPreferred`, `x86` o `x64`), dependencias (.NET Framework 4.8, SQL Server, paquetes NuGet, RTE del fabricante), SDK requerido y **SHA-256 y tamaño de cada archivo**. |
| `app/` | Binarios Release sin `.pdb` ni documentación XML y **sin las DLL DigitalPersona**. |
| `database/` | `SistemaGimnasio.sql` y `migrations/NNN_*.sql`, que se aplican en orden. |
| `scripts/` | `Install-Gym.ps1`, módulo común, `Backup-Database.ps1`, `backup-database.sql`, `restore-drill.sql`, `Configure-SqlLeastPrivilege.sql`, `Reparar-ProcedimientosSesion.sql` (solo si lo pide el aviso de migraciones; [TROUBLESHOOTING.md](TROUBLESHOOTING.md), sección 1.4) e `Initialize-FirstAdmin.ps1`. |
| `config/` | Plantillas de entorno sin secretos (ver 10.3). |
| `docs/` | Este manual, [TROUBLESHOOTING.md](TROUBLESHOOTING.md), [OPERATIONS.md](OPERATIONS.md) y [OPERADORES_SEGURIDAD.md](OPERADORES_SEGURIDAD.md). |
| `vendor-sdk/LEEME.txt` | Procedencia, derechos y cómo obtener el SDK del fabricante ([deploy/vendor-sdk-LEEME.txt](../deploy/vendor-sdk-LEEME.txt)). |

### 10.2. Procedencia y derechos de redistribución del SDK DigitalPersona

- **Procedencia:** las DLL `DPUruNet.dll`, `DPCtlUruNet.dll`, `DPXUru.dll` y `DPCtlXUru.dll` de `libs/` son los envoltorios .NET del **U.are.U SDK** de **HID Global / DigitalPersona (Crossmatch)**. El RTE nativo y el driver del lector vienen del instalador oficial del fabricante (sección 6.1).
- **Derechos de redistribución:** el repositorio no contiene ninguna licencia ni permiso del fabricante que autorice redistribuir estas DLL. Por eso **el paquete las excluye**. El manifiesto (`sdkFabricante.archivosRequeridos`) registra el nombre, la versión de ensamblado y el SHA-256 de las DLL usadas al compilar.
- **Cómo obtenerlas:** se descargan del portal de HID Global o se toman del medio entregado con el lector. Después se instala con `-VendorSdkPath "<carpeta del SDK>"`. `Install-Gym.ps1` copia las DLL a `app.nueva` y valida **antes de migrar o activar** que la **versión de ensamblado y el SHA-256 coincidan exactamente** con el manifiesto (`sdkFabricante.archivosRequeridos`). Cualquier discrepancia o ausencia falla cerrada sin cambios (con `-AllowMissingVendorSdk` se permite únicamente la ausencia, nunca DLL alteradas o de otra versión; el diagnóstico lo marca como `ERROR`). En las actualizaciones se reutilizan y revalidan las DLL de la versión activa.
- Para incluir las DLL en el paquete en el futuro, el titular debe archivar antes el acuerdo de licencia del U.are.U SDK que lo autorice.

### 10.3. Configuración por entorno

`Install-Gym.ps1 -ConfigFile <plantilla.psd1>` lee los parámetros de una plantilla de entorno. Los parámetros que se pasen explícitamente tienen prioridad. Las plantillas están en [deploy/entornos/](../deploy/entornos/entorno-monopuesto.psd1) y se copian a `config/` dentro del paquete:

| Plantilla | Escenario |
| :--- | :--- |
| `entorno-monopuesto.psd1` | Recepción todo en uno con SQL Server Express local (`.\SQLEXPRESS01`) y autenticación integrada. |
| `entorno-red.psd1` | Terminal contra un servidor SQL en la LAN con el login dedicado `GymAppRuntimeUser` y respaldos en **ruta UNC compartida** (`\\SERVIDOR-GYM\RespaldosGym$`). |
| `entorno-ensayo.psd1` | Plantilla de referencia para ensayo local aislado (en CI `test-paquete.ps1` crea y destruye automáticamente una instancia LocalDB única por corrida). |

Las plantillas **no admiten secretos**: el instalador y `Build-Package.ps1` rechazan claves que contengan `pass`, `pwd`, `secret` o `token`. En una instalación nueva, el instalador escribe `GymDbConnection` con autenticación integrada contra `ServerInstance` en `Sistema_Gimnasio.exe.config` (y en `BiometricApp.exe.config`, si existe). Con autenticación SQL, la contraseña se escribe a mano en esos archivos (sección 5), se protegen con NTFS y se recomienda cifrar la sección con `aspnet_regiis -pef "connectionStrings"`. **En cada actualización y reversión se conservan las `connectionStrings` del puesto, incluidas las secciones cifradas (`configProtectionProvider`) de forma íntegra sin reemplazarlas nunca por autenticación integrada.**

En **modo red** (instancia SQL remota), `-BackupDirectory` **debe ser una ruta UNC compartida** (`\\servidor\recurso\...`) accesible en lectura y escritura tanto por la cuenta del servicio SQL Server como por el administrador que ejecuta `Install-Gym.ps1` en el puesto, con ACL NTFS y permisos de recurso compartido restringidos (indique `-BackupAllowedPrincipals` / `BackupAllowedPrincipals` con la cuenta autorizada del servicio SQL). El instalador rechaza rutas locales (p. ej. `D:\...`) en modo red y comprueba el directorio con una **sonda escrita por el propio servicio SQL Server**: `BACKUP DATABASE [model] TO DISK = '<directorio>\gym-shared-probe-<guid>.bak' WITH COPY_ONLY, CHECKSUM` (COPY_ONLY no altera la cadena de respaldos). El puesto debe ver ese archivo de nombre aleatorio; después lo borra y SQL Server deja de verlo. `BACKUP` y `RESTORE` acceden al disco con la **cuenta del servicio**, no con el login que conecta, por lo que la comprobación no depende de delegación Kerberos (no se usa `OPENROWSET(BULK)`, que lee con la identidad del login). Cada `.bak` se compara con el **SHA-256 completo** calculado por el puesto (frente al registrado) y SQL Server verifica su copia completa con `RESTORE VERIFYONLY ... WITH CHECKSUM` y `RESTORE HEADERONLY` (`BackupSetGUID` registrado).

### 10.4. Instalación nueva

> **PC sin nada instalado:** `deploy/pc-nueva/INSTALAR.cmd` hace todo lo de esta sección y lo que necesita antes (SQL Server Express, `sqlcmd`, cuenta de recepción) y después (primer administrador y respaldo diario). Pasos para el usuario: [GUIA_INSTALACION.md](GUIA_INSTALACION.md). El kit se arma como en `.github/workflows/ensayo-pc-nueva.yml`, que lo ensaya en un Windows limpio.

Ejecute desde una consola de administrador, con una cuenta que tenga permisos de instalación en SQL Server (sección 4.1):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 `
    -PackagePath .\SistemaGimnasio-1.0.0.0-abc1234-AnyCPU.zip `
    -ConfigFile config\entorno-monopuesto.psd1 `
    -VendorSdkPath "<carpeta del SDK DigitalPersona>" `
    -AppSqlUser "GymAppRuntimeUser" `
    -InitializeDatabase
```

El instalador hace lo siguiente:

0. **Exclusión entre procesos:** antes de verificar el paquete, recuperar o tocar nada, toma un mutex con nombre `Global\SistemaGimnasio_Install_<hash de InstallRoot>` y, en cuanto existe `InstallRoot`, el bloqueo exclusivo (`FileShare.None`) de `estado\.instalador.lock`. Una segunda ejecución sobre el mismo `InstallRoot` (otra instalación, `-Rollback` o `-RecoverOnly` lanzado desde otra consola) termina con código `1` sin cambios y nunca trata la operación activa como interrumpida.
1. **Antes de cualquier cambio en el puesto** (crear carpetas, cambiar ACL o recuperar automáticamente una operación pendiente con `RESTORE`) verifica el `.sha256` publicado del `.zip` y, leyendo cada entrada **dentro del `.zip` sin extraerlo**, que `manifest.json` declare exactamente sus archivos con el SHA-256 y tamaño registrados. En modo directorio inventaría todos los archivos con `-Force` (incluidos ocultos). Cualquier archivo alterado, faltante o no declarado falla cerrada sin cambios. El `.zip` se abre **una sola vez** con `FileShare.Read` (nadie puede escribirlo, renombrarlo ni sustituirlo mientras dura la operación) y ese mismo descriptor sirve para el hash publicado, el manifiesto y la extracción, sin ventana TOCTOU entre lecturas. Tras extraer en `staging` repite la comprobación contra el manifiesto ya verificado.
2. Aplica y verifica una **ACL NTFS restringida** en `InstallRoot` y en **todo su contenido**: propietario `Administradores` (un operador propietario podría reescribir la DACL), herencia deshabilitada en la raíz, solo `SYSTEM` y `Administradores` escriben, `BUILTIN\Users` solo lectura y ejecución, y `staging` solo `SYSTEM` y `Administradores`. La verificación (y el diagnóstico) fallan si cualquier elemento, incluido `estado\instalacion.json`, tiene otro propietario. Si no puede asegurar la ACL, falla cerrada.
3. Comprueba que .NET Framework 4.8 esté instalado (Release ≥ 528040) y que exista `sqlcmd`.
4. Prepara `app.nueva`, valida **versión y SHA-256 exactos** del SDK DigitalPersona y configura `connectionStrings` **antes de tocar la base de datos**.
5. Si la base no existe, la crea con un **nombre temporal único** (`SistemaGimnasio_crea_<GUID>`) y un **marcador propio** dentro de ella (propiedad extendida `GymInstalacionOperacion` con el GUID de la operación), registra su identidad en el journal y solo entonces la renombra a `SistemaGimnasio` si ese nombre no existe; después aplica `database\SistemaGimnasio.sql`, pero **solo con `-InitializeDatabase`**. Sin esa opción falla cerrada, para no crear una base vacía en una instancia equivocada. Si la operación se compensa después (migración o activación fallida, o recuperación tras un corte), el instalador **elimina solo la base que lleve el marcador de la operación** y la identidad registrada (`family_guid`, `database_guid` y `create_date`). Una base sin ese marcador (sustituta o ajena) nunca se borra: si ocupa el lugar de la creada, el journal queda abierto con la instrucción de comprobarla y repetir `-RecoverOnly`.
6. Aplica las migraciones idempotentes en orden. Si se indicó `-AppSqlUser`, aplica `Configure-SqlLeastPrivilege.sql` (rol `[rl_GymAppRuntime]`, sección 4.3).
7. Activa `app.nueva` como `app`, revalida la ACL, registra la versión, el commit, la arquitectura y las migraciones en `<InstallRoot>\estado\instalacion.json`, y ejecuta la **verificación inicial** (10.7).

Estructura en el puesto (`InstallRoot`, por defecto `C:\Program Files\SistemaGimnasio`): `app\` (versión activa), `app.anterior\` (versión previa para revertir), `estado\` (estado, manifiestos y registros del puesto), `logs\` (transcripción de cada ejecución) y `staging\` (extracción temporal, solo `SYSTEM` y `Administradores`).

Tras la instalación, dé de alta el primer administrador con [scripts/Initialize-FirstAdmin.ps1](../scripts/Initialize-FirstAdmin.ps1) y arranque la aplicación con la **cuenta de operación** de Windows. Esa cuenta no es administradora y su login SQL solo pertenece a `rl_GymAppRuntime`.

### 10.5. Actualización desde una versión anterior

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 `
    -PackagePath .\SistemaGimnasio-1.0.1.0-def5678-AnyCPU-32BitPreferred.zip `
    -BackupDirectory "D:\Respaldos\SistemaGimnasio"
```

1. Antes de tocar la base de datos: valida `.sha256` y manifiesto (`-Force`), asegura ACL de `InstallRoot`, prepara `app.nueva`, valida versión y SHA-256 exactos del SDK, conserva `connectionStrings` (incluida sección cifrada verbatim) y **verifica que la cadena `GymDbConnection` de la aplicación y `-ServerInstance` apunten exactamente a la misma instancia (`@@SERVERNAME`) y base (`SistemaGimnasio`)**. La comprobación se hace siempre, también con `-InitializeDatabase` cuando la base no existe en `-ServerInstance` (en ese caso la cadena de la aplicación se abre contra `master` para leer `@@SERVERNAME`, porque su base aún no existe): no se puede inicializar ni migrar una instancia distinta de la que usará la aplicación. No hay opción para cambiar la instancia de la app durante la actualización; para moverla, corrija antes `Sistema_Gimnasio.exe.config` y `BiometricApp.exe.config` (o reinstale) y repita. En modo red exige ruta UNC compartida y comprueba el directorio con la sonda del servicio SQL (10.3).
2. Antes de migrar, toma un **respaldo verificado** invocando [scripts/Backup-Database.ps1](../scripts/Backup-Database.ps1) con `-RequireRestrictedAcl`, `-AllowedAclPrincipals` y `-SkipRetention` (para no borrar copias previas). Registra en `instalacion.json` el archivo, SHA-256, `@@SERVERNAME`, `DatabaseName` e identidad `RESTORE HEADERONLY` (`ServerName`, `DatabaseName`, `BindingID`, `FamilyGUID`) junto a `operacionEnCurso` **antes** de migrar.
3. Cierra la base a la aplicación (`RESTRICTED_USER`) mientras migra y la reabre al terminar. Si algo cambió entre el respaldo y el cierre, cancela sin cambios, porque ese cambio no estaría en el respaldo: **cierre la aplicación en todos los puestos antes de actualizar**. Un corte de luz en ese tramo deja la base cerrada; `-RecoverOnly` en ese puesto la reabre.
   Aplica las migraciones y luego activa `app.nueva` (`app.anterior` → `app.anterior.prev-<fecha>`, `app` → `app.anterior`, `app.nueva` → `app`). **Si falla una migración o la activación (p. ej. archivo bloqueado)**, el instalador **compensa automáticamente**: deshace los renombrados en orden inverso, restaura la base desde el respaldo previo y deja `instalacion.json` coherente en la versión previa. Si la compensación tampoco se completa (p. ej. no puede devolver la carpeta original a `app`), no lo oculta: conserva `operacionEnCurso` con fase `compensacion_incompleta` y el detalle, termina con código `1` y se reintenta con `-RecoverOnly`. Solo se conserva **un nivel** de versión previa.

#### Journal de fases y recuperación

Cada operación (instalación, actualización y reversión) persiste en `estado\instalacion.json` (`operacionEnCurso`, `formatoOperacion` 2) su fase **antes y después de cada paso**, con escritura atómica (`File.Replace`) para que un corte nunca deje el archivo a medias:

| Fase | Significado |
| :--- | :--- |
| `preparado` | `app.nueva`/`app.restaurando` lista, respaldo tomado y manifiestos de origen y destino copiados a `estado\operacion\`. La base no se ha tocado. |
| `migrando` / `restaurando_base` | Migraciones o `RESTORE` en curso. |
| `base_migrada` / `base_restaurada` | La base ya está en la versión de destino. |
| `activando_app` | Renombrados de carpetas; cada uno se registra como `iniciado` y `hecho` en `pasos`. |
| `app_activada` | `app` contiene la versión de destino; falta confirmar. |
| confirmado | `operacionEnCurso` se borra en la **misma escritura** que fija la versión activa. Solo después se borran las carpetas sobrantes (`limpiezaPendiente`), nunca antes. |

Al recuperar (`-RecoverOnly` o al iniciar cualquier operación), el instalador decide por la fase registrada y por la **versión real de `app`**, comparando sus binarios con los manifiestos de origen y destino:

- Si la base ya está en destino, todos los renombrados están hechos y `app` es la versión de destino, **completa la operación hacia delante** (no restaura la base: evitaría dejar `app` v3 con la base en v2).
- En otro caso, deshace los renombrados en orden inverso, comprueba que `app` es la versión de origen y restaura la base desde el respaldo registrado **solo si la operación llegó a tocarla** (fase `migrando`/`restaurando_base` o posterior). Si se interrumpió en `preparado`, la base no se modificó y **no se restaura**: se limpia solo la parte de la aplicación y se conservan los cobros que otros puestos registraran entretanto. En una instalación nueva, en lugar de restaurar se elimina la base creada por la operación (10.4, paso 5).
- Antes de restaurar o eliminar la base, toma el bloqueo de migración y comprueba **en la propia base** que nadie la cambió desde el respaldo de la operación. Para eso, cada operación deja en ella una marca (propiedad extendida `GymOperacionInstalador`) con su identificador, el nivel de migraciones y, por tabla, el número de filas, la última identidad y una huella de todo su contenido (unos 11 s con medio millón de filas). La marca se renueva al terminar de migrar, con la base aún cerrada, para que los cambios de las propias migraciones no cuenten. **Se detiene sin restaurar ni eliminar** (código `1`, `compensacion_incompleta`) si:
  - la marca no es la suya (otro puesto actualizó la base) o ya no está (se restauró de un respaldo anterior a la marca);
  - la base se restauró de cualquier respaldo después de marcarla. Uno tomado después de la marca la trae de vuelta, así que se compara además el identificador que SQL Server cambia en cada `RESTORE` (`recovery_fork_guid`);
  - el nivel de migraciones no es el que dejó la operación;
  - alguna tabla tiene altas, bajas o filas modificadas. Iniciar sesión en la aplicación también cuenta, porque deja auditoría. En una base recién creada basta con que haya una fila de datos;
  - `msdb` muestra un respaldo o una restauración posteriores. Que no muestre nada no prueba nada, porque ese historial se puede depurar;
  - no puede comprobarlo: base no disponible, falta de permisos (también en `msdb`) u operación iniciada por un instalador anterior, que no dejaba marca.

  La comprobación se repite con la base cerrada a la aplicación (`RESTRICTED_USER`) justo antes de restaurar o eliminar. Si se detiene en ese punto, por el motivo que sea, la reabre (`MULTI_USER`); si no puede, da el comando exacto para hacerlo, conserva la operación y lo reintenta en la siguiente recuperación. Una instalación nueva fallida, sin datos, se sigue eliminando sola. Si se detiene, siga «Si la recuperación se detiene para no perder datos» (10.6).
- Con `-SkipDatabase`, una operación pendiente que haya tocado SQL **no se limpia**: el instalador falla y la conserva. La única excepción es cerrar una operación que ya se detuvo por alguno de los motivos anteriores o cuyo respaldo no se puede usar.
- Si la operación tocó SQL, la recuperación solo se ejecuta contra la **misma instancia** registrada en el journal (`@@SERVERNAME`). Con otro `-ServerInstance` falla y conserva el journal: «la base no existe» en otra instancia no prueba nada. Si el journal no registra `serverName`, tampoco se recupera comparando solo el texto de `-ServerInstance`: falla con la instrucción de completarlo.
- Lo mismo vale para `-RecoverOnly -SkipDatabase` si cerrar la operación puede exigir reabrir la base. Antes de cambiar el acceso de una base (`RESTRICTED_USER` o `MULTI_USER`), el instalador comprueba siempre que la instancia (`@@SERVERNAME`) y la identidad de la base (`family_guid`) son las registradas en la operación. Si no coinciden, no la toca, lo dice y conserva la operación.
- Si la base no está `ONLINE` al reabrirla (p. ej. `OFFLINE`), no la da por reabierta: conserva la anotación en el journal y la operación sigue pendiente. Con la base `OFFLINE` no se puede leer su identidad, así que solo propone ponerla en línea y repetir `-RecoverOnly`, que la comprueba y la reabre. Si no encuentra la base (renombrada, separada o eliminada), tampoco la da por reabierta: conserva la operación y pide localizarla. Una instalación nueva compensada, cuya base eliminó la propia operación, se cierra con normalidad.
- Tampoco completa hacia delante una operación que tocó SQL sin comprobar antes que su base está `ONLINE`, en `MULTI_USER` y es la registrada. Si no lo está, conserva la operación y dice el siguiente paso.
- Un journal de formato anterior (sin registro de creación de base) con la base presente no se da por ajeno ni se borra: queda abierto con la instrucción de comprobar la base, eliminarla a mano si procede y repetir `-RecoverOnly`.

Si la versión del paquete ya está activa, el instalador no hace cambios. Use `-Force` para reinstalarla.

### 10.6. Reversión (`-Rollback`) y recuperación de operaciones interrumpidas (`-RecoverOnly`)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -Rollback -BackupDirectory "D:\Respaldos\SistemaGimnasio"
```

1. Exige que existan `app.anterior`, la versión previa registrada y (salvo `-SkipDatabase` explícito) un `respaldoPrevioMigracion` correspondiente exactamente a la versión activa. Si falta o pertenece a otra versión, **falla cerrada sin cambios**. También exige que la cadena `GymDbConnection` de la app activa (la que se conserva en la versión reactivada) apunte a la misma instancia y base que `-ServerInstance`, donde se va a restaurar.
2. **Antes de tomar el respaldo de seguridad o tocar la base:** verifica que el `.bak` requerido existe, su SHA-256 coincide, SQL Server y el puesto ven el mismo archivo, `RESTORE HEADERONLY` coincide con la instancia (`@@SERVERNAME`), base (`SistemaGimnasio`) e identidad (`BindingID`/`FamilyGUID`) destino (rechaza restaurar en otra instancia o en otra base) y supera `RESTORE VERIFYONLY WITH CHECKSUM`. Además prepara `app.restaurando` con las `connectionStrings` vigentes (incluidas secciones cifradas).
   Después compara la base con la marca que dejó la actualización (`GymActualizacionInstalador`). Si hay altas, bajas o ediciones, u otro puesto la actualizó, **se cancela sin cambios, dice qué se perdería y muestra un código**. Para revertir de todos modos, repita con `-ConfirmarPerdidaDatos <código>`. El código vale solo para lo que se mostró: ese contenido de la base, esa reversión, el respaldo que indica el mensaje y ese puesto. Si la base vuelve a cambiar, o se usa en otro puesto o con otro respaldo, se rechaza y se muestra el que corresponde: obténgalo en el mismo puesto donde va a revertir. Antes de seguir, lo comprueba otra vez con la base cerrada a la aplicación. Si no se puede leer el contenido, la reversión no continúa. Es lo normal si alguien ya usó la versión nueva, aunque solo iniciara sesión, y siempre que la actualización la hiciera un instalador anterior a este cambio.
3. Toma un respaldo de seguridad del estado actual con `Backup-Database.ps1 -RequireRestrictedAcl -AllowedAclPrincipals ... -SkipRetention` (sin retención, para no borrar nunca el `.bak` requerido aunque tenga >14 días) y **persiste `ultimoRespaldoSeguridadReversion` y `operacionEnCurso` en `instalacion.json` ANTES de ejecutar `RESTORE`**.
4. Restaura la base con `SINGLE_USER WITH ROLLBACK IMMEDIATE` → `RESTORE DATABASE ... WITH REPLACE, CHECKSUM, RECOVERY` → `MULTI_USER`, y activa `app.restaurando` como `app`. Si se registró algo después del respaldo de seguridad, cancela sin restaurar, aunque se diera el código: no estaría en ningún respaldo. **Si falla la activación** (p. ej. archivo bloqueado), compensa automáticamente: re-restaura la base desde el respaldo de seguridad, mantiene `app` y `app.anterior` intactas y deja el estado coherente. **Cierre la aplicación en todos los puestos antes de revertir.**
5. **Recuperación ante interrupción (corte de red tras `SINGLE_USER`, durante `RESTORE` o entre renombrados):** `operacionEnCurso` queda persistida con su fase (10.5, «Journal de fases y recuperación»). En el siguiente arranque (`Install-Gym.ps1 -RecoverOnly`, `-Rollback` o actualización), el instalador completa la reversión si la base y `app` ya están en la versión previa, o vuelve a la versión activa **re-restaurando el respaldo de seguridad** (incluso si la base quedó en `SINGLE_USER` o `RESTORING`) y devolviéndola a `ONLINE` y `MULTI_USER`. La comparación de identidad (`FamilyGUID`) con la base destino solo se omite si la base **no** está `ONLINE`; si está `ONLINE` con otra identidad, la restauración se rechaza. `app.revertida-*` y `app.anterior` solo se borran después de confirmar. `-DiagnoseOnly` también señala como `ERROR` cualquier operación pendiente sin recuperar.

```powershell
# Recuperar manualmente una operación interrumpida y verificar el estado del puesto:
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -RecoverOnly -ServerInstance .\SQLEXPRESS01
```

#### Si la recuperación se detiene para no perder datos

El mensaje «la base no se restaura ni se elimina» indica el motivo: qué tablas cambiaron, que la marca es de otra operación o que no se puede comprobar. Un respaldo programado posterior al corte también detiene la recuperación, porque no se distingue del de un instalador.

1. Compruebe qué versión usan los demás puestos (`-DiagnoseOnly` en cada uno).
2. **Lo habitual, conservar la base:** cierre la operación sin tocarla y después instale en ese puesto un paquete igual o más reciente que el de los demás. Las migraciones son repetibles, así que esa instalación también completa una que hubiera quedado a medias.

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -RecoverOnly -SkipDatabase -ServerInstance .\SQLEXPRESS01
   ```

   Indique la instancia de la operación. Si es otra, o la base no es la misma, el instalador no toca nada y dice cuál era.
3. **Solo si hay que volver atrás:** cierre la aplicación en todos los puestos, respalde la base actual, restaure a mano el respaldo que indica el mensaje (o elimine la base, si la creó esa instalación) y ejecute el mismo comando para cerrar la operación.

Si el mensaje avisa de que la base pudo quedar cerrada a la aplicación, ejecute el comando que muestra, que es este con su instancia, y repita la recuperación:

```powershell
sqlcmd -S ".\SQLEXPRESS01" -E -b -Q "ALTER DATABASE [SistemaGimnasio] SET MULTI_USER WITH ROLLBACK IMMEDIATE;"
```

*(Si `sqlcmd` usa ODBC Driver 18 contra la instancia local con certificado autofirmado, añada `-C` al comando anterior).*

Si la base está `OFFLINE`, compruebe primero que es la correcta: en ese estado el instalador no puede leer su identidad. Póngala en línea con el comando que muestra (`ALTER DATABASE [SistemaGimnasio] SET ONLINE;`) y repita `-RecoverOnly`, que la comprueba y la reabre. No la abra a mano. La operación no se cierra hasta que la base conste abierta.

> [!WARNING]
> Restaurar la base **descarta los cambios hechos después de la actualización**, como cobros, altas y visitas; por eso exige `-ConfirmarPerdidaDatos <código>`. Esos datos quedan solo en el respaldo de seguridad. Revierta cuanto antes o recupere esos movimientos a mano desde el respaldo de seguridad con un simulacro aislado ([scripts/restore-drill.sql](../scripts/restore-drill.sql), [OPERATIONS.md](OPERATIONS.md)).

### 10.7. Verificación inicial y diagnóstico (`-DiagnoseOnly`)

Cada instalación, actualización o reversión termina con una verificación inicial. También se puede lanzar sola:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install-Gym.ps1 -DiagnoseOnly
```

El resultado queda en `estado\registro-puesto-<fechaUTC>.json` con cada comprobación marcada como `OK`, `AVISO` o `ERROR`:

- Versión del paquete y del ejecutable, arquitectura del ensamblado y **bits del proceso** que tendrá la aplicación en ese Windows.
- .NET Framework 4.8.
- SDK DigitalPersona en `app\` (versión y hash frente al manifiesto).
- **Lector** `USB\VID_05BA&PID_000A`: dispositivo, estado y **driver** (proveedor, versión, fecha y firma), RTE instalado y bibliotecas nativas (`dpfpdd.dll`, `dpfj.dll`) de la bitness requerida. A partir de esos datos se calcula la **compatibilidad lector/arquitectura**.
- Cadena `GymDbConnection` con la contraseña oculta y paridad con `BiometricApp.exe.config`.
- Conexión SQL **con la misma cadena que usa la aplicación**, tablas base, migraciones 001..005, 010, 011, 013, 014, 016 y 017 (la 015 se muestra como opcional), presencia de `rl_GymAppRuntime` y aviso si la cuenta actual es `sysadmin`/`db_owner`.

Códigos de salida de `Install-Gym.ps1`: `0` correcto, `1` operación fallida o cancelada (falla cerrada), `2` operación completada con errores de diagnóstico. Si obtiene `2`, revise [TROUBLESHOOTING.md](TROUBLESHOOTING.md) (sección 6) antes de operar.

### 10.8. Ensayo automatizado en CI

[scripts/test-paquete.ps1](../scripts/test-paquete.ps1) se ejecuta en el job `Build Release (Windows)`, después de generar el paquete, con `-RequireSql` (sin SKIP). Crea y destruye su propia **instancia LocalDB efímera de nombre único** por corrida (rechaza `MSSQLLocalDB` o cualquier instancia preexistente para no borrar nunca bases del usuario). El ensayo cubre:

- **Migraciones desde la base inicial:** parte del esquema histórico v1 previo a las migraciones ([scripts/fixtures/SistemaGimnasio_v1_inicial.sql](../scripts/fixtures/SistemaGimnasio_v1_inicial.sql)) con datos sintéticos, y de `database/SistemaGimnasio.sql`. Aplica 001..005, comprueba que una segunda ejecución no cambia el esquema ni los datos, que ambas rutas llegan al mismo esquema, que se conservan los datos y que las restricciones de 005 (`CK_Pagos_Comprobante_Obligatorio`, `FolioComprobante`, `dbo.ReferenciasCobroAnuladas`) quedan activas.
- **Integridad, credenciales, SDK y ACL:** rechaza `.exe.config` con credenciales en `Build-Package.ps1`, rechaza `.zip` sin `.sha256` o con hash alterado, rechaza archivos ocultos no declarados en modo directorio (`-Force`), rechaza SDK con versión o SHA-256 distinto antes de tocar SQL, aplica y verifica ACL restringida en `InstallRoot` y rechaza `BackupDirectory` con ACL insegura (`-AllowedAclPrincipals`) o ruta local en modo red.
- **Instalación y humo:** casos de falla cerrada, registro del puesto, rol `rl_GymAppRuntime`, reinstalación con respaldo real y **arranque de humo** verificando la ventana principal esperada (`Inicio de sesión — Gimnasio Zona Fitness`, handle visible) y la ausencia de diálogos de error.
- **Actualización, conservación cifrada y compensación:** actualización a v2 conservando `connectionStrings` cifrada (`configProtectionProvider`), verificación de alineación instancia/base, actualización con migración fallida y **fallo inyectado al renombrar (archivo bloqueado)** con compensación completa de base y carpetas.
- **Reversión y recuperación de interrupción:** rechaza `-Rollback` sin registro válido, con `.bak` alterado (antes de respaldar), o contra otra instancia/base (`RESTORE HEADERONLY`); conserva `.bak` con >14 días de antigüedad gracias a `-SkipRetention`; prueba fallo inyectado al renombrar en `-Rollback` con compensación y **recuperación automática (`-RecoverOnly`) tras interrupción en `SINGLE_USER` y `RESTORING`**; confirma vuelta exacta a binarios v1 y huella de base v1.

- **Journal y cortes simulados:** con el gancho `GYM_INSTALL_TEST_CRASH_AT=<punto>` el instalador termina (código 99) justo después de persistir una fase o un renombrado; el ensayo corta la actualización y la reversión en `preparado`, `base_migrada`/`base_restaurada`, tras el último renombrado sin registrar y en `app_activada`, y comprueba que `-RecoverOnly` deja app y base exactas (hacia delante o hacia atrás). Con `GYM_INSTALL_TEST_FAIL_MOVE` bloquea el último renombrado y la devolución de la carpeta original para comprobar que la compensación incompleta se conserva y se recupera. Tras el corte en `preparado` se registra un cobro y se comprueba que `-RecoverOnly` lo conserva (la base no se restaura). Con `GYM_INSTALL_TEST_HOLD_AT=<punto>` el instalador se pausa en una fase y el ensayo lanza un segundo `-RecoverOnly`, una segunda instalación y un bloqueo externo de `estado\.instalador.lock`, que deben fallar sin cambios; con `paquete_verificado` intenta sustituir el `.zip` tras verificarlo y comprueba que no puede y que se instala exactamente el paquete verificado. **Estos ganchos son solo para el ensayo; no los defina en un puesto real.**
- **Dos puestos sobre la misma base (#83):** corta la sesión que tiene el bloqueo con la actualización y la reversión pausadas y comprueba que no siguen sin él; con otro puesto que actualiza la base entretanto, que ni la compensación ni `-RecoverOnly` restauran encima; lo mismo si un instalador antiguo restauró su respaldo; que `-RecoverOnly` no elimina una base nueva que otro puesto está migrando o que ya tiene datos (estos dos últimos, con `msdb` depurado); que una edición sin altas ni bajas también detiene la recuperación; que si el respaldo desaparece con la base cerrada, esta se reabre; que `-Rollback` con cambios posteriores exige el código mostrado y no descarta una visita registrada después de mostrarlo; que un corte durante un lote impide el siguiente; y que `-RecoverOnly -SkipDatabase` cierra esas operaciones sin tocar la base.
- **Recuperación y reversión atadas a su operación (#111):** `-RecoverOnly -SkipDatabase` con otra `-ServerInstance` no cambia el acceso de esa base ni el journal; tampoco si la base es otra o su identidad no consta; con la base `OFFLINE` conserva la marca y, tras ejecutar tal cual el comando mostrado, la repetición la comprueba, la reabre y cierra la operación; un corte en `app_activada` con la base `OFFLINE` no se da por completado; y el código de `-ConfirmarPerdidaDatos` cambia con la operación, el respaldo y el puesto.
- **Espera de conexión:** el ensayo amplía a 60 s la espera de `sqlcmd` para iniciar sesión (`SQLCMDLOGINTIMEOUT`, 8 s de serie), porque LocalDB puede tardar más en un runner cargado. No repite ningún script: agotada la espera, falla.
- **Instalación nueva compensada:** con `-InitializeDatabase` en la instancia secundaria, un corte en `base_migrada` seguido de `-RecoverOnly` y un fallo inyectado al activar eliminan la base creada por la operación y cierran el journal; una actualización con `-InitializeDatabase` sobre la misma instancia de la aplicación sin base se acepta (comparación vía `master`).
- **Instancias del ensayo:** el ensayo solo crea y borra instancias con nombre aleatorio propio; un `-SqlServerInstance` explícito debe existir y se usa sin crearlo ni borrarlo nunca (al final solo se eliminan las bases y el login que el ensayo creó en ella). Los nombres aleatorios son de 96 bits y cada uno se protege con un mutex con nombre antes de comprobar si existe; como `create` devuelve 0 aunque la instancia ya exista, tras `create` solo se adopta si su carpeta se creó después del instante previo a `create` y no tiene bases de usuario ni marcador previo y el token en `master` se añade con `sp_addextendedproperty`, que falla si ya existe otro marcador. Solo se borra una instancia que conserve el token de la corrida, y si la limpieza final falla cuenta como fallo.

Cualquier excepción no controlada cuenta como fallo. El resumen final informa del número de checks.

### 10.9. Pendiente de ensayar en el puesto Windows limpio real

El runner de CI no sustituye al puesto del gimnasio. Para cerrar el criterio 1 del Issue #14 falta ensayar en el puesto real:

- [ ] Instalar el paquete publicado por la CI en un **puesto Windows limpio** (sin Visual Studio ni SDK de desarrollo), con .NET Framework 4.8 y SQL Server Express.
- [ ] Instalar el RTE DigitalPersona oficial que corresponde a Windows (sección 6.2) y conectar el lector U.are.U 4500.
- [ ] Ejecutar `Install-Gym.ps1` con `-VendorSdkPath` y `-AppSqlUser`, y archivar `estado\registro-puesto-*.json`.
- [ ] Arrancar la aplicación con la **cuenta de operación** (sin privilegios de administrador) e iniciar sesión.
- [ ] Enrolar una huella sintética de prueba y verificar el acceso (sección 8).
- [ ] Ensayar en el puesto una actualización a una versión posterior y `-Rollback` con respaldo real en `-BackupDirectory`.
- [ ] Confirmar la compatibilidad lector/arquitectura (`compatibilidadLector = true`) y la ausencia de errores en el diagnóstico.

### 10.10. Plantilla de registro de evidencia del puesto

Copie esta plantilla en el comentario de cierre del Issue #14. **No incluya datos reales de socios, credenciales ni plantillas biométricas.**

```text
EVIDENCIA DE INSTALACIÓN EN PUESTO — Sistema Gimnasio
Fecha (UTC):                      ____________________
Responsable:                      ____________________
Equipo / ubicación:               ____________________
Windows (edición, versión, bits): ____________________
.NET Framework (Release):         ____________________
SQL Server (edición y versión):   ____________________
Paquete instalado (.zip):         ____________________
SHA-256 del paquete verificado:   [ ] Sí   Valor: ____________________
Versión del manifiesto + commit:  ____________________
Arquitectura del ensamblado:      ____________________   Bits del proceso: ____
RTE DigitalPersona (versión/bits):____________________
Driver del lector (proveedor, versión, fecha, firmado): ____________________
Lector detectado (USB\VID_05BA&PID_000A) y estado:    ____________________
SDK .NET (DPUruNet.dll versión / hash coincide):      ____________________
Compatibilidad lector/arquitectura: [ ] OK  [ ] Aviso (detalle): __________
Diagnóstico Install-Gym: errores ___  avisos ___  (adjuntar registro-puesto-*.json)
Cuenta de operación usada (sin admin, rol rl_GymAppRuntime): [ ] Sí
Arranque e inicio de sesión con cuenta de operación:  [ ] OK
Enrolamiento y acceso con huella sintética:           [ ] OK
Actualización a versión ________ :                    [ ] OK
Reversión (-Rollback) app + base:                     [ ] OK
Respaldo previo a migración (ruta/hash):              ____________________
Incidencias y acciones:           ____________________
```

---

## 11. Registro de Asistencia (Migración 004)

En una base existente, tras las migraciones `001`, `002` y `003`, aplique la migración idempotente y atómica [database/migrations/004_asistencia.sql](../database/migrations/004_asistencia.sql):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/004_asistencia.sql"
```

Crea `dbo.Asistencias`, separada de `dbo.Visitas`. Si `[rl_GymAppRuntime]` ya existe, concede `SELECT, INSERT` y deniega `UPDATE, DELETE`; re-ejecutar [scripts/Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql) es idempotente. La ventana anti-duplicado se ajusta con `AsistenciaVentanaMinutos` en `Sistema_Gimnasio/App.config` (5 minutos por defecto). El día del gimnasio lo define `ZonaHorariaGimnasio`, con un identificador de zona de Windows; si se deja vacío, se usa la hora local del servidor SQL. Configure la misma zona horaria y NTP en el servidor SQL y en todos los puestos, o fije el mismo `ZonaHorariaGimnasio` en cada puesto ([Docs/OPERATIONS.md §6.6](OPERATIONS.md)). Regla de acceso, ventana y flujo manual: [Docs/ASISTENCIA.md](ASISTENCIA.md). Contingencia ante SQL caído: [Docs/OPERATIONS.md §6](OPERATIONS.md).

Después aplique [database/migrations/006_asistencia_endurecida.sql](../database/migrations/006_asistencia_endurecida.sql) (sesiones de operador en el servidor y carga de contingencia con transacción propia) y, una vez, fije como DBA la zona del gimnasio en el servidor con el mismo valor que `ZonaHorariaGimnasio`:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/006_asistencia_endurecida.sql"
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/008_sesiones_autorizacion_transaccional.sql"
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -Q "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'Central Standard Time (Mexico)';"
```

La 008 valida la sesión del operador dentro de la transacción de cada operación privilegiada (y permite comprobar la vigencia de la sesión dentro de la transacción de asistencia en vivo) y audita los inicios de sesión rechazados sin revelar si la cuenta existe; no depende de la 007. Detalle en [Docs/ASISTENCIA.md §7](ASISTENCIA.md).

Para guardar los rechazos de acceso por huella (#59) aplique también [database/migrations/009_auditoria_rechazo_huella.sql](../database/migrations/009_auditoria_rechazo_huella.sql), que solo crea un índice filtrado sobre `dbo.AuditoriaOperaciones` (idempotente, sin permisos nuevos):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/009_auditoria_rechazo_huella.sql"
```

Para cobrar y anular cobros pendientes hacen falta además la 007 y, después, [database/migrations/010_referencias_cobro_con_sesion.sql](../database/migrations/010_referencias_cobro_con_sesion.sql) (#69), que exige la sesión del operador en la emisión y la anulación de referencias. Aplíquela con la aplicación cerrada en todos los puestos y actualícelos a la vez: la versión anterior de la aplicación no puede cobrar contra una base con la 010, tampoco tras un `-Rollback -SkipDatabase` (el `-Rollback` normal restaura también la base).

Para registrar o reemplazar huellas y para que un cambio hecho en un puesto llegue a los lectores de los demás (#81) aplique también [database/migrations/011_version_huellas.sql](../database/migrations/011_version_huellas.sql):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/011_version_huellas.sql"
```

Actualice la aplicación de todos los puestos: una versión anterior no consulta `dbo.VersionHuellas` y seguiría aceptando una huella retirada hasta reiniciarse. La 011 añade un trigger a `dbo.Miembros`; un script propio que use `OUTPUT INSERTED...` sobre esa tabla debe usar `OUTPUT ... INTO` o `SCOPE_IDENTITY()`.

Los `.sql` de `database/`, `Configure-SqlLeastPrivilege.sql` y `Reparar-ProcedimientosSesion.sql` están en UTF-8 **con BOM**; consérvelo al editarlos. Sin él, `sqlcmd.exe` los lee con la página de códigos de Windows e instala los mensajes con los acentos corruptos (`sesiÃ³n`). Una base que ya los tenga así se corrige al reaplicar las migraciones; los textos de auditoría ya escritos no se modifican.

El instalador registra en la base la última migración aplicada (propiedad extendida `GymMigracionAplicada`) y **rechaza, antes de respaldar o migrar, un paquete cuyas migraciones sean anteriores**: reejecutarlas devolvería procedimientos antiguos, como los de referencias de cobro sin sesión. Una base migrada a mano no tiene ese registro, pero la 010 se reconoce por sus procedimientos. Para volver a una versión previa use `-Rollback`. La comparación usa solo el número más alto, sin exigir que sean consecutivos, y cada instalación reejecuta todas las migraciones del paquete. Por eso una base que recibió la 012 sin la 011 acepta después un paquete con ambas y aplica la 011; uno que llegue solo hasta la 011 se rechaza.

La base se protege además a sí misma, sin depender del instalador: la 010 crea el trigger `TR_GymReferenciasCobro_ExigirSesion`, que rechaza (error 50110) cualquier versión de `usp_ReferenciaCobro_Emitir` o `usp_ReferenciaCobro_Anular` que no exija la sesión. La 007 de un paquete antiguo, ejecutada por su propio instalador o a mano, falla y se revierte entera. No lo deshabilite.

**Varios puestos:** actualícelos de uno en uno. El instalador toma un bloqueo exclusivo por base en la instancia SQL (`sp_getapplock`) desde antes de comprobar la versión hasta terminar, también al revertir o recuperar. Si otro puesto está migrando, espera 30 segundos y cancela sin cambios; vuelva a intentarlo cuando el otro termine. Todo lo que modifica la base (creación, migraciones, permisos, restauración y eliminación) se ejecuta en la misma conexión que tiene el bloqueo: si se corta, SQL Server suelta el bloqueo y aborta el script a la vez, y el instalador no sigue sin él. Por eso las migraciones no pueden usar comandos propios de `sqlcmd` (`:r`, `:setvar`); `GO`, solo en su propia línea y fuera de comentarios y literales.

**Paquetes antiguos:** el instalador que viaja en un paquete ya distribuido no se puede corregir. Lo que protege de él y lo que no:

| Situación | Protección |
| :--- | :--- |
| Paquete antiguo cuya 007 es anterior a la 010, sobre una base con la 010 | El trigger de la base la rechaza (50110). El instalador antiguo restaura entonces el respaldo que hizo al empezar. |
| Paquete antiguo **con** bloqueo (desde #69) mientras otro puesto migra | Espera y cancela sin cambios. |
| Puesto actualizado con el instalador actual que falla o se recupera después de que un instalador antiguo migrara o restaurara la base | Lo detecta en la propia base (marca, nivel de migraciones y datos registrados) o en `msdb`, y no restaura ni elimina. Si el antiguo solo repitió las mismas migraciones, nadie registró nada y `msdb` se depuró, no se distingue, pero tampoco hay datos que perder. |
| Paquete antiguo **sin** bloqueo (anterior a #69), o con él pero que perdió la conexión que lo mantenía, que respaldó antes de que otro puesto migrara y falla después | **Ninguna.** Restaura su respaldo y se pierden la migración y los cobros posteriores. SQL Server no permite impedir un `RESTORE` desde la propia base. |
| `-RecoverOnly` o `-Rollback` lanzados con los scripts de un paquete antiguo | **Ninguna** de estas comprobaciones. Use siempre los scripts del paquete más reciente. Ante una operación pendiente de un instalador anterior, que no dejaba marca, se detienen y ofrecen la salida de 10.6. |

Por tanto: retire los paquetes antiguos de los puestos y de las carpetas compartidas, no los ejecute sobre una base ya actualizada y no actualice dos puestos a la vez. Si un instalador antiguo falló mientras otro puesto actualizaba, no cobre: ejecute `-DiagnoseOnly` en el puesto actualizado. Si faltan migraciones, cierre la aplicación en todos los puestos y reinstale el paquete más reciente con `-Force`; los cobros perdidos solo se pueden recuperar de un respaldo posterior a ellos.

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/007_anulacion_titularidad.sql"
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/010_referencias_cobro_con_sesion.sql"
```

Por último aplique [database/migrations/012_importes_no_negativos.sql](../database/migrations/012_importes_no_negativos.sql) (#78), que rechaza importes negativos en planes, cobros y visitas (0 se admite como cortesía). No modifica datos; si muestra un `AVISO`, hay importes negativos anteriores que conviene revisar ([COMPROBANTES.md](COMPROBANTES.md), sección 2):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/012_importes_no_negativos.sql"
```

Después aplique [database/migrations/013_configuracion_limpieza.sql](../database/migrations/013_configuracion_limpieza.sql): índices por fecha y procedimientos de la pantalla Configuración ([CONFIGURACION.md](CONFIGURACION.md)). No modifica datos.

Para cobrar varios periodos de un plan en un solo pago (#60) aplique [database/migrations/014_periodos_por_pago.sql](../database/migrations/014_periodos_por_pago.sql) ([COMPROBANTES.md](COMPROBANTES.md), secciones 1 y 2). Añade `dbo.Pagos.Periodos`, con 1 en los pagos existentes, y dos restricciones; no cambia importes, folios ni vigencias. Aplíquela sin cobros en curso, porque bloquea `dbo.Pagos` mientras se ejecuta. Un puesto con la aplicación anterior sigue cobrando un periodo:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/014_periodos_por_pago.sql"
```

Para que dos cambios de contraseña, restablecimientos o bajas de cuenta simultáneos no se interbloqueen (error `1205`, #108) aplique [database/migrations/015_indice_sesiones_operador.sql](../database/migrations/015_indice_sesiones_operador.sql). Solo añade un índice a `dbo.SesionesOperador`; la aplicación funciona igual sin él:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/015_indice_sesiones_operador.sql"
```

Para vender productos del gimnasio aparte de las membresías aplique [database/migrations/016_ventas_productos.sql](../database/migrations/016_ventas_productos.sql) ([VENTAS.md](VENTAS.md)). Crea el catálogo, las ventas, la anulación de intentos de venta sin confirmar y la vista única de ingresos `dbo.vw_Ingresos`, con sus permisos. No modifica pagos, visitas ni socios, y no crea productos. Una aplicación actualizada sobre una base sin la 016 sigue cobrando membresías y visitas:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/016_ventas_productos.sql"
```

Después aplique [database/migrations/017_ventas_referencias_emitidas.sql](../database/migrations/017_ventas_referencias_emitidas.sql) (#129), necesaria para cobrar ventas: cada una se anuncia en el servidor antes de cobrarla, para reconocerla si la aplicación se cierra a medias. Aplíquela a la vez que actualiza la aplicación de **todos** los puestos: una versión anterior no puede vender productos contra una base con la 017, y la actual no cobra ventas sin ella. Lo demás no cambia. Las migraciones se repiten siempre en orden y completas: si se ejecuta la 016 sin esta después, la aplicación y el diagnóstico avisan de que falta la 017:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/017_ventas_referencias_emitidas.sql"
```
