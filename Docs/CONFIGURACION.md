# Configuración: limpieza de socios, exportación y auditoría

El botón **Configuración**, al pie del menú lateral, solo aparece para administración. Reúne la limpieza de socios vencidos, la exportación por trimestre y el acceso a la auditoría.

Requiere la migración [013_configuracion_limpieza.sql](../database/migrations/013_configuracion_limpieza.sql), que se aplica después de la 012. Es idempotente y no modifica socios, pagos ni visitas:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/013_configuracion_limpieza.sql"
```

## 1. Limpieza de socios vencidos

**Nunca borra sola.** Propone a quienes vencieron hace más del plazo elegido, de 3 a 12 meses (12 si nunca se cambió). Si hay alguien por revisar, el menú muestra cuántos: «Configuración (3)».

1. **Revisar lista** muestra a cada socio, cuándo venció y su último pago. Se quita la marca a quien se quiera conservar.
2. Al confirmar, el sistema hace un respaldo completo. **Si el respaldo falla, no se borra a nadie.**
3. Borra a los marcados que sigan cumpliendo la regla. Quien renovó entretanto en otro puesto se conserva.

| Qué | Resultado |
| :--- | :--- |
| Datos del socio y su huella | Se borran. Para volver, hay que darlo de alta otra vez |
| Pagos y entradas | Se conservan con el nombre, sin número de miembro |
| Socio sin membresía | No entra: nunca venció |
| Socio con pagos antiguos sin nombre guardado | Aparece, pero no se puede marcar: sus pagos quedarían sin titular |

El respaldo queda en la carpeta de respaldos de la instancia SQL como `<base>_antes_limpieza_<fecha>.bak`. **Contiene los datos y las huellas borradas**: aplíquele la misma custodia y retención que a los demás ([OPERATIONS.md](OPERATIONS.md), sección 1.5). La aplicación no borra estos archivos.

Cada socio borrado deja un evento `SOCIO_ELIMINAR` y cada limpieza un resumen `SOCIO_LIMPIEZA`. El cambio de plazo queda como `CONFIGURACION_EDITAR`.

## 2. Exportar por trimestre

Guarda tres archivos CSV en la carpeta elegida:

| Archivo | Contenido |
| :--- | :--- |
| `Pagos_por_miembro_AAAA-Tn.csv` | Número, miembro, plan, fecha, monto, medio de pago y folio |
| `Resumen_por_miembro_AAAA-Tn.csv` | Número, miembro, cantidad de pagos, total y último pago |
| `Visitas_AAAA-Tn.csv` | Fecha, nombre y precio |

- No incluyen teléfono, dirección, edad ni huella. Sí llevan nombres: guárdelos en un lugar seguro.
- Un socio borrado aparece sin número. En el resumen, dos socios borrados con el mismo nombre se suman en una fila; el detalle los distingue por fecha.
- Usan UTF-8, coma como separador y punto decimal.
- Cada exportación queda en la auditoría como `EXPORTAR_CSV`.

## 3. Miembros abre en «Activos»

Los demás filtros siguen a un clic. Si la búsqueda coincide con alguien fuera del filtro, la vista lo avisa y ofrece «Ver todos», para no dar de alta dos veces a un socio vencido.

## 4. Permisos y pruebas

`ConfigurarSistema`, `ExportarDatos` y `EliminarSocio`: solo administración. Los dos procedimientos de la 013 comprueban además en el servidor el token de la sesión y el rol.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-configuracion.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
```

Necesita la solución compilada en Release. Usa una base y un login temporales, y los elimina al terminar.
