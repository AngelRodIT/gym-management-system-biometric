# Huellas de los socios: qué se guarda y quién decide

> [!IMPORTANT]
> **BORRADOR PENDIENTE DE APROBACIÓN del responsable del gimnasio** (issue #11). Las secciones 1 a 5 describen lo que hace hoy el sistema. La 6 es una propuesta y la 7 es lo que falta decidir. Este documento no es asesoría legal ni afirma que se cumpla ninguna norma.

## 1. Qué se guarda y dónde

- Se guarda una **plantilla**: los rasgos que el lector extrae de cuatro lecturas del dedo, en un texto XML. **No se guarda la imagen** de la huella. La imagen se ve en pantalla mientras se captura y se descarta.
- Aunque no sea una imagen, la plantilla **sirve para reconocer a la persona**. Hay que cuidarla como dato personal.
- Está en un solo lugar de la base de datos: la columna `huella` de `dbo.Miembros`. Cada puesto tiene además una copia en memoria mientras la aplicación está abierta; no la escribe en disco.
- **También está en todos los respaldos** (`.bak`) y en cualquier copia que se haga de ellos.
- No se copia a la auditoría, a los comprobantes ni a los archivos CSV. La auditoría guarda quién registró, reemplazó o quitó la huella, cuándo y de qué número de socio.
- Las entradas guardan si se usó la huella (`HUELLA`) o la entrada manual (`MANUAL`), pero no la plantilla.

## 2. Quién tiene acceso

| Quién | Qué puede hacer |
| :--- | :--- |
| Recepción y administración | Registrar, reemplazar y quitar huellas desde la aplicación. Ninguna pantalla muestra ni exporta la plantilla |
| Quien administre SQL Server o Windows en el equipo de la base | Leer la tabla directamente |
| Quien use la cuenta con la que la aplicación entra a SQL Server | Leer la tabla directamente |
| Quien tenga un `.bak` | Restaurarlo y leer todo su contenido |

**La aplicación no cifra ni la base ni los respaldos.** Los protegen los permisos de Windows y de SQL Server y, si el gimnasio lo activa, el cifrado del disco (BitLocker). Por red, la aplicación solo acepta conexiones cifradas con la base. Detalle en [OPERATIONS.md](OPERATIONS.md), sección 1.5, y [OPERADORES_SEGURIDAD.md](OPERADORES_SEGURIDAD.md), sección 4.

## 3. Reemplazar o quitar una huella

En **Miembros**, abrir la ficha del socio y usar la fila **Huella**:

- **Reemplazar**: la huella anterior sigue valiendo hasta que se guarda la nueva.
- **Quitar**: borra solo la huella, después de confirmar. Se conservan el socio, sus pagos, su vigencia y sus entradas. Se puede registrar otra cuando se quiera.
- **Eliminar miembro** (solo administración) borra al socio y su huella. No hace falta para quitar la huella.

Después de quitarla, todos los puestos dejan de admitirla en la siguiente lectura. Si otro puesto la cambió mientras tanto, el sistema avisa y no quita nada hasta confirmar de nuevo.

## 4. Lo que quitar una huella no borra

- **Los respaldos hechos antes la siguen teniendo** hasta que se borran (sección 5).
- **Si se restaura uno de esos respaldos, la huella vuelve** y también se pierde el registro de que se quitó. Hay que quitarla otra vez, así que conviene anotar los retiros fuera del sistema (fecha y número de socio).
- El archivo de la base puede conservar restos hasta que SQL Server reutilice ese espacio.

## 5. Cuánto tiempo se conserva

| Dónde | Hasta cuándo |
| :--- | :--- |
| Base de datos | Hasta que alguien la quita o se borra al socio. **No caduca sola**, tampoco cuando vence la membresía |
| Respaldo diario (`SistemaGimnasio_Full_*.bak`) | **14 días** por defecto. Se borran al terminar bien el siguiente respaldo: si la tarea deja de funcionar, los antiguos se quedan |
| Respaldo previo a una limpieza de socios (`*_antes_limpieza_*.bak`) | **No se borra solo.** Contiene las huellas de los socios eliminados: alguien debe borrarlo a mano |
| Respaldo que hace el instalador al actualizar | Si está en la carpeta de los diarios, se borra con ellos. En otra carpeta **no se borra solo** |
| Copias en USB, otra carpeta u otro equipo | Lo que decida quien las hizo: el sistema no las conoce |

La limpieza de socios vencidos la ejecuta administración a mano desde Configuración ([CONFIGURACION.md](CONFIGURACION.md)).

<a id="sin-huella"></a>

## 6. Atender a quien no usa huella

> [!NOTE]
> **Propuesta por aprobar.** La aplicación ya permite el alta sin huella y la entrada manual. Lo que falta aprobar es cómo se comprueba la identidad.

**Alta.** Registrar al socio normalmente y, en el paso «2 de 2 · Huella digital», pulsar **Registrar miembro** sin poner el dedo. Darle su **número de socio**, que aparece en su ficha. Si ya tenía huella y no quiere usarla, pulsar **Quitar**.

**Cada entrada:**

1. Pedir el **número de socio** y una **credencial con fotografía**. Si no recuerda el número, buscarlo por nombre en **Miembros**.
2. Comprobar que el nombre de la credencial coincide con el de la ficha y que la foto es de esa persona. No fotocopiar ni fotografiar la credencial.
3. En la vista de acceso, abrir **Entrada manual**, escribir el número y un motivo, por ejemplo «sin huella, credencial revisada». No escribir el número de la credencial ni explicar por qué no usa huella.
4. Pulsar **Verificar y registrar entrada** y seguir lo que indique la pantalla. La regla es la misma que con huella: membresía vigente.

**Si no trae credencial o los datos no coinciden**, no registrar la entrada y avisar al responsable.

La entrada queda a nombre del operador que la registró. El sistema no guarda la foto del socio ni comprueba la credencial: esa revisión la hace la persona de recepción.

## 7. Qué debe decidir el responsable

- [ ] Quién es el responsable de estos datos y a quién se dirige un socio que quiere quitar su huella.
- [ ] Para qué se usa la huella y qué se le explica al socio antes de capturarla. Consultar con quien corresponda qué obligaciones aplican en su localidad.
- [ ] Si se acepta el procedimiento sin huella de la sección 6 y qué credenciales valen.
- [ ] Qué se hace con los menores de edad.
- [ ] Cuánto tiempo se conserva la huella de un socio vencido y quién la quita.
- [ ] Si 14 días de respaldos es lo adecuado, y quién borra los `_antes_limpieza_` y las copias externas, y cuándo.
- [ ] Quién puede entrar al equipo de la base y a la carpeta de respaldos, y si se activa BitLocker.
- [ ] Dónde se anotan los retiros, por si hay que restaurar un respaldo.

| Aprobado por | Fecha | Observaciones |
| :--- | :--- | :--- |
| _Pendiente_ | | |

Las aprobaciones y cualquier dato de socios se guardan fuera de este repositorio, que es público.
