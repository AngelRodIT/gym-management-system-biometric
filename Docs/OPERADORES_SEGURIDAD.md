# Cuentas de Operador, Permisos y Auditoría

Este documento detalla el modelo de identidad, control de acceso en capa Core, alta inicial del primer administrador, bloqueo por inactividad y política de retención trimestral de auditoría del Sistema de Gimnasio.

---

## 1. Roles y Matriz de Permisos

Las restricciones se aplican directamente en `Gym_System.Core` mediante `Autorizacion.Exigir(PermisoOperacion, ...)` —no solo ocultando botones en la interfaz— y fallan de forma cerrada cuando no existe sesión autenticada.

| Operación | Permiso Core | `recepcion` | `admin` |
| :--- | :--- | :---: | :---: |
| Consultar planes activos para cobro | `VerPlanesActivos` | Sí | Sí |
| Cobrar plan de membresía | `CobrarPlan` | Sí | Sí |
| Cobrar visita / ver visitas | `CobrarVisita`, `VerVisitas` | Sí | Sí |
| Consultar, dar de alta y editar socios | `VerSocios`, `AltaSocio`, `EditarSocio` | Sí | Sí |
| Operar acceso y registrar excepciones con motivo | `OperarAcceso`, `RegistrarExcepcionAcceso` | Sí | Sí |
| Eliminar socios | `EliminarSocio` | No | Sí |
| Ver reportes de ingresos y tablero | `VerReportesIngresos` | No | Sí |
| Ver catálogo completo y crear/editar/retirar planes | `VerCatalogoPlanes`, `CrearPlan`, `EditarPlan`, `RetirarPlan` | No | Sí |
| Administrar usuarios, roles y restablecer contraseñas | `GestionarOperadores` | No | Sí |
| Consultar auditoría y archivar trimestres | `VerAuditoria`, `ArchivarAuditoria` | No | Sí |

---

## 2. Esquema y Migración de Base de Datos

- **Instalación nueva:** Ejecutar [database/SistemaGimnasio.sql](../database/SistemaGimnasio.sql), que ya incluye las tablas `dbo.Operadores`, `dbo.AuditoriaOperaciones` y `dbo.ExcepcionesAcceso`.
- **Actualización de base existente:** Aplicar la migración idempotente y atómica [database/migrations/002_operadores_auditoria.sql](../database/migrations/002_operadores_auditoria.sql) después de [database/migrations/001_retiro_planes.sql](../database/migrations/001_retiro_planes.sql):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/002_operadores_auditoria.sql"
```

---

## 3. Alta del Primer Administrador (Sin Contraseña por Defecto en Git)

El repositorio **no** incluye cuentas administrativas ni credenciales preconfiguradas. Para habilitar el primer administrador en una estación nueva o migrada, utilice el script interactivo [scripts/Initialize-FirstAdmin.ps1](../scripts/Initialize-FirstAdmin.ps1):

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

Reglas de seguridad del arranque inicial:
- La credencial se captura únicamente de forma interactiva y oculta (`Read-Host -AsSecureString`).
- Se deriva en memoria con **PBKDF2-HMAC-SHA256** (`100,000` iteraciones, sal criptográfica aleatoria de 32 bytes) y solo se persisten el hash y la sal en `dbo.Operadores`.
- El script falla de forma cerrada si ya existe un administrador activo (salvo uso explícito de `-AllowAdditionalAdmin` en recuperación autorizada).
- Una vez creado el primer `admin`, todas las altas, ediciones y restablecimientos de cuentas de recepción y administración se realizan desde la ventana **Usuarios** dentro de la aplicación.

---

## 4. Inicio de Sesión, Bloqueo por Inactividad y Restablecimiento

- **Pantalla de acceso obligatoria:** `App.xaml.cs` abre `LoginWindow` antes de construir `MainWindow`. Si el operador cancela o no autentica, la aplicación se cierra.
- **Bloqueo automático por inactividad (10 minutos):** `MonitorInactividad` supervisa actividad de teclado y ratón; al cumplirse 10 minutos sin interacción, cierra la sesión en memoria, registra `SESION_BLOQUEO_INACTIVIDAD` en auditoría, oculta la ventana principal y exige reautenticación.
- **Restablecimiento de contraseña:** Un operador con rol `admin` puede asignar una credencial temporal desde **Usuarios** marcando *Exigir cambio al iniciar sesión*. Al ingresar, el operador deberá definir una contraseña personal nueva.
- **Protección de continuidad administrativa:** El sistema impide desactivar o cambiar de rol al último administrador activo.

---

## 5. Auditoría y Política de Retención Trimestral

`Auditoria.Registrar(...)` guarda en `dbo.AuditoriaOperaciones`:
- **Quién:** `operadorId`, `operadorUsuario`, `operadorRol`.
- **Cuándo:** `fechaUtc` (`DATETIME2(0)` en UTC) y `trimestre` (`YYYY-Q1` a `YYYY-Q4`).
- **Qué:** `categoria`, `operacion`, `entidad`, `entidadId`, `motivo`, `detalle` sanitizado y `resultado` (`EXITOSO`, `DENEGADO`, `ERROR`).

Garantías de privacidad y retención:
- **Sin huellas ni secretos:** `AuditoriaSanitizador` depura fragmentos XML biométricos (`<Fmd>`, `<Fid>`, `<Huella>`), bloques base64 extensos y patrones de credenciales antes de persistir.
- **Retención trimestral sin borrado automático:** Ningún componente de Core ni de SQL elimina registros de `dbo.AuditoriaOperaciones`. Al cierre de cada trimestre, un administrador revisa los eventos en la ventana **Auditoría** y marca el trimestre como archivado/revisado (`archivadoUtc` y `archivadoPorOperadorId`), dejando constancia del evento `AUDITORIA_ARCHIVAR_TRIMESTRE`.

---

## 6. Verificación Automatizada

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-operadores-auditoria.ps1
```
