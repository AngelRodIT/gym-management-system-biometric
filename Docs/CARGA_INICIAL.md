# Carga inicial de socios y vigencias (Issue #18)

**Estado:** evaluación y simulador. La aplicación **no importa** socios todavía, y nada de lo descrito aquí escribe en la base de datos. La importación depende de las decisiones de la [sección 1](#1-decisiones-del-dueño).

**Conclusión:** la carga es viable con el esquema actual más dos tablas de control. Hay un obstáculo previo: hoy no se puede registrar la huella de un socio que ya existe ([sección 2](#2-situación-actual)).

## 1. Decisiones del dueño

| # | Pregunta | Recomendación | Si se elige otra cosa |
| :--- | :--- | :--- | :--- |
| **D1** | ¿Hay un padrón previo imprescindible para abrir con el sistema? ¿Dónde está (papel, Excel, otro programa) y cuántos socios vigentes tiene? | Si hay más de unas decenas de vigentes, importar. Si son pocos, no hacerlo; aun así falta una vía para darles su vigencia sin cobrar. | Si es imprescindible, #18 debe pasar al hito del piloto y bloquear #15 antes de autorizar el arranque. |
| **D2** | ¿Qué socios se cargan? | Vigentes, pendientes de inicio y vencidos hace menos de 90 días. | Cargar todo el histórico guarda datos de gente que quizá no vuelva y alarga la limpieza. |
| **D3** | ¿Qué significa «saldo»? | Solo el tiempo que le queda al socio: plan, inicio y fin. | El sistema no guarda deudas ni saldo a favor en dinero. Si existen, se liquidan antes o se llevan aparte; guardarlos exige otro diseño, ligado a caja (#16). |
| **D4** | ¿Se cargan los pagos anteriores? | No. Los ingresos del sistema empiezan el día de la apertura. | Cargarlos como cobros los sumaría a los ingresos y obligaría a inventar el medio de pago y el operador. |
| **D5** | ¿Qué hacer si falta teléfono, dirección o edad? | Completar el dato antes de cargar; el alta normal también los exige. | La base admite dejarlos vacíos, pero la importación tendría una regla distinta a la del alta. |
| **D6** | ¿Y si el padrón solo tiene fecha de vencimiento? | Usar la fecha de corte como inicio y anotarlo en el acta. | Dejar el inicio vacío impide que se actualice el estado guardado del socio. |
| **D7** | ¿A qué plan corresponden los planes viejos o de precio especial? | Crear o elegir antes el plan equivalente y corregir el nombre en el archivo. La carga no crea planes. | Crear planes desde el archivo llenaría el catálogo de variantes mal escritas. |
| **D8** | ¿Quién revisa duplicados y firma los totales? | Una persona de recepción corrige el archivo y un administrador distinto aprueba. | Con una sola persona, conviene comparar además una muestra de 20 socios contra el original. |
| **D9** | ¿Qué día se corta y cuándo se carga? | Congelar el padrón al cierre y cargar antes de abrir al día siguiente, sin cobros entre ambos. | Los cobros hechos en medio no estarían en el archivo y habría que repetirlos a mano. |
| **D10** | ¿Hasta cuándo se puede deshacer la carga completa? | Hasta abrir al público, restaurando el respaldo previo. Después, solo socios sin actividad. | Restaurar después de abrir borra los cobros y las entradas ya registrados. |
| **D11** | ¿Qué fecha de registro se guarda? | La de la carga. La antigüedad real no se conserva. | Para conservarla hay que añadir una columna a la plantilla. |
| **D12** | ¿Quién custodia el archivo, y están informados los socios? | El responsable de datos de #11, en una carpeta con acceso restringido. Borrar el archivo y sus copias al firmar la conciliación. | Si se conserva, fijar plazo y lugar. Nunca en Git, en un issue ni en un chat. |

## 2. Situación actual

- **No hay importación.** El alta de la aplicación crea socios de uno en uno, sin plan ni vigencia. La vigencia solo se asigna al cobrar.
- **No hay huella para socios existentes.** La captura solo está en el alta. La edición no la ofrece, así que un socio importado entraría siempre de forma manual, con su ID y un motivo. Volver a darlo de alta para captar la huella lo duplicaría y perdería su vigencia. Hace falta poder registrar la huella desde la edición antes de importar un padrón grande.
- **No hay saldo en dinero.** `dbo.Miembros` guarda `idMembresia`, `fechaInicio` y `fechaFin`. El acceso decide con el plan y esas fechas.
- **Un pago no sirve para cargar una vigencia.** `dbo.Pagos` exige medio de pago y operador, y alimenta los reportes de ingresos.
- **La renovación funciona sin pago previo.** Si al cobrar la fecha de fin es posterior a la del pago, el periodo nuevo se suma a ella.
- **No hay forma de reconocer una segunda importación.** `dbo.Miembros` no guarda el identificador del padrón anterior y admite nombres y teléfonos repetidos.
- **Borrar un socio no es una reversión segura.** Sus cobros, entradas y excepciones quedan sin vínculo (`ON DELETE SET NULL`).

## 3. Formato del archivo

Plantilla: [scripts/fixtures/carga-inicial/plantilla.csv](../scripts/fixtures/carga-inicial/plantilla.csv). CSV en UTF-8, separado por coma o punto y coma, hasta 5 MB.

| Columna | Obligatoria | Regla |
| :--- | :--- | :--- |
| `IdOrigen` | Sí | Número de socio del padrón previo. Letras, números, punto, guion y guion bajo; hasta 40. Si no existe, numerar las filas una vez y no volver a cambiarlas. |
| `Nombre` | Sí | Hasta 100 caracteres. |
| `Telefono` | Sí | Hasta 20 caracteres. |
| `Direccion` | Sí | Hasta 200 caracteres. |
| `Edad` | Sí | Entero de 10 a 110. |
| `Plan` | No | Nombre exacto de un plan activo, sin distinguir mayúsculas. Vacío: socio sin plan, y las fechas también van vacías. |
| `FechaInicio`, `FechaFin` | Con plan | `yyyy-MM-dd`, o `dd/MM/yyyy` si se declara al simular. El día de fin está incluido. |

- **Sin datos biométricos.** Solo se admiten estas columnas. Con cualquier otra, por ejemplo una de huella, se rechaza el archivo entero.
- **Excel** puede quitar ceros a la izquierda y cambiar las fechas al abrir el CSV. Dar formato de texto a `IdOrigen` y `Telefono`, y revisar las fechas antes de guardar como «CSV UTF-8».

## 4. Simulador

[scripts/Simular-CargaInicial.ps1](../scripts/Simular-CargaInicial.ps1) lee el CSV y muestra el resultado sin conectarse a SQL Server. Con el [padrón ficticio](../scripts/fixtures/carga-inicial/padron-ficticio.csv):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Simular-CargaInicial.ps1 `
    -Padron scripts/fixtures/carga-inicial/padron-ficticio.csv `
    -Planes scripts/fixtures/carga-inicial/planes-ficticios.csv `
    -FechaCorte 2026-01-15
```

Lee 17 filas: 7 aceptadas, 5 con errores y 5 duplicadas. Termina con código 1 porque hay filas por revisar. El código 0 indica que no queda nada por corregir; el 2, que un archivo o parámetro no es válido.

| Resultado | Cuándo |
| :--- | :--- |
| Aceptada | Se daría de alta. |
| Con errores | Incumple el formato, el plan no existe o las fechas no son coherentes. |
| Duplicada | Repite `IdOrigen`, o coincide en nombre y teléfono con otra fila o con un socio existente. Con dos versiones distintas no se acepta ninguna: decide una persona. |
| Ya cargada | Su `IdOrigen` ya se importó con el mismo nombre, plan y fechas. No se modifica. |
| Con diferencias | Su `IdOrigen` ya se importó con el mismo nombre, pero el plan o las fechas del archivo no coinciden con los existentes. No se modifica y no cuenta en la conciliación: una persona debe revisar cuál es el correcto. Puede ser una renovación posterior a la carga. |

El nombre se compara sin acentos, mayúsculas ni espacios repetidos, y el teléfono por sus últimos 10 dígitos. Mismo nombre con otro teléfono da un aviso, igual que una vigencia restante mayor que un periodo del plan o un socio ya cargado con otro teléfono. Los avisos no impiden la carga: hay que revisarlos.

**Opciones**

- `-FechaCorte`: día al que corresponde el padrón, en `yyyy-MM-dd` y entre los años 2000 y 2100. Por defecto, hoy. Fuera de ese rango, el código es 2.
- `-Existentes`: CSV con `IdOrigen`, `Nombre`, `Telefono`, `Plan`, `FechaInicio` y `FechaFin` (`yyyy-MM-dd`) de los socios que ya están en el sistema. Sin él, el simulador no puede detectarlos. Un socio dado de alta a mano lleva `IdOrigen` vacío.
- `-TotalEsperado` y `-VigentesEsperados`: los conteos hechos a mano sobre el padrón. Si no cuadran, el código es 1. Se comparan con las filas aceptadas y las ya cargadas con la misma vigencia.
- `-DirectorioSalida`: carpeta vacía y fuera de Git, también si se llega por un enlace, para `detalle.csv` y `padron-simulado.csv`. El segundo contiene nombres, teléfonos y vigencias, y sirve como `-Existentes` para simular la segunda importación.
- `-FormatoFecha dd/MM/yyyy`: para archivos guardados con ese formato.

La pantalla y `detalle.csv` identifican las filas y los planes por su número de línea y no copian ningún valor de los archivos de entrada. En `padron-simulado.csv`, un texto que Excel tomaría por fórmula (por ejemplo, un teléfono que empieza por `+`) lleva un apóstrofo delante. El simulador solo lo quita al releer filas con `CeldasProtegidas` en 1, columna que añade él mismo. En un CSV de otro origen no hay que incluirla: ahí el apóstrofo se compara como parte del dato.

Una celda con salto de línea o con comillas mal cerradas detiene la simulación e indica la línea que hay que corregir. El simulador no va en el paquete de instalación. Con datos reales debe usarse solo en el equipo del gimnasio y después de resolver D12.

## 5. Importación propuesta (sin implementar)

1. **Preparar.** Resolver D1–D12, crear los planes, congelar el padrón y anotar a mano el total de socios y de vigentes por plan.
2. **Simular** hasta que no queden errores ni duplicados y los totales cuadren.
3. **Respaldar** la base y comprobar que el respaldo se restaura ([Docs/OPERATIONS.md](OPERATIONS.md)).
4. **Cargar** en una sola transacción, solo con un administrador. Repite las validaciones contra la base real y, si algo falla, no queda ningún socio cargado.
5. **Conciliar** en la base: total, vigentes, vencidos, pendientes y días restantes por plan, y una muestra de 20 socios contra el original. Firmar antes de abrir.

### 5.1. Datos

Una migración con el siguiente número libre (la 010 está en uso en el PR #79) añadiría:

- `CargaInicialLotes`: fecha, fecha de corte, SHA-256 del archivo, totales, operador y estado.
- `CargaInicialSocios`: lote, `IdOrigen` con índice único, `IdMiembro`, y el plan y las fechas cargados. El índice impide que dos importaciones, aunque sean simultáneas, creen dos veces al mismo socio.

Cada socio se inserta en `dbo.Miembros` con su plan, sus fechas y sin huella. No se crea ningún pago. La auditoría registra el lote y los totales, sin datos personales.

La escritura iría en un procedimiento que valide la sesión de administrador dentro de su transacción. El rol de la aplicación no tendría acceso directo a las dos tablas.

### 5.2. Segunda importación

Los `IdOrigen` conocidos se omiten y solo se añaden los nuevos. Una importación nunca modifica a un socio ya cargado: podría pisar una renovación. Las correcciones posteriores se hacen en la aplicación.

### 5.3. Reversión

- **Antes de abrir:** restaurar el respaldo del paso 3.
- **Después de abrir:** retirar del lote solo a los socios sin huella, cobros, entradas ni excepciones, y con el plan y las fechas tal como se cargaron. Los demás se listan para revisarlos. La operación exige motivo y queda auditada.

### 5.4. Efecto secundario

Un socio importado no tiene historial de pagos. Si su plan vence y renueva más tarde, una hoja de contingencia con fecha anterior a la renovación quedará «a revisar» ([Docs/ASISTENCIA.md](ASISTENCIA.md)).

## 6. Criterios de aceptación de #18

| Criterio | Situación |
| :--- | :--- |
| Mostrar aceptadas, errores y duplicadas antes de escribir, con un archivo ficticio | Cubierto por el simulador. |
| Una segunda importación conserva los conteos | Cubierto en simulación. Falta probarlo contra la base cuando exista la importación. |
| Validar vigencias y conciliación | Vigencias y totales cubiertos en simulación. Falta la conciliación con el padrón real. |
| Validar la reversión | Diseñada, sin probar. |
| La plantilla excluye datos biométricos | Cubierto. |
| Validar el formato con recepción | Pendiente. |

**Orden sugerido:** responder D1; validar la plantilla con recepción; permitir registrar la huella de un socio existente; implementar la importación y su reversión, con pruebas sobre LocalDB.

## 7. Verificación

[scripts/test-carga-inicial.ps1](../scripts/test-carga-inicial.ps1) se ejecuta en CI con datos ficticios. Comprueba los conteos, los motivos de rechazo, la segunda importación, las diferencias de vigencia, la conciliación, los formatos de Excel, las fórmulas, los enlaces hacia un repositorio, que la pantalla y `detalle.csv` no copien valores de la entrada y que los límites coincidan con los de la aplicación.
