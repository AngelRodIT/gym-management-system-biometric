# Resumen de Cobro y Comprobante Interno (No Fiscal)

Este documento recoge las decisiones por defecto, el diseño de esquema, las reglas de validación y el flujo de interfaz para mostrar el resumen previo al cobro y emitir comprobantes internos (issue #13). El comprobante interno **no sustituye ni constituye facturación fiscal**.

---

## 1. Decisiones por Defecto

1. **Resumen previo a confirmar:**
   - Antes de persistir el pago, `PagoButWindow` consulta al servidor (`Miembro_Conexion.PrepararResumenCobro`) y muestra **socio**, **plan** (nombre y duración), **periodos**, **monto**, **medio de pago**, **fecha de pago** y **nueva vigencia** calculada con la misma regla determinista del servidor ([VigenciaCalculador.cs](../Gym_System.Core/Gym_System.Core/VigenciaCalculador.cs)), indicando si conserva días restantes en renovaciones anticipadas.
   - Al confirmar, se envía al servidor la instantánea mostrada (`InstantaneaPlanMostrado`), la cual es **obligatoria** en bases con la migración 005 aplicada y también se persiste junto con la referencia pendiente en `RegistroReferenciasCobroPendientes` para sobrevivir al cierre/reapertura de la ventana tras una respuesta incierta. Dentro de la misma transacción SQL bajo bloqueo (`UPDLOCK, ROWLOCK`), el servidor compara precio, duración, unidad, nombre, estado activo y nueva vigencia resultante contra lo mostrado.
   - Si el plan o la vigencia cambiaron entre el resumen y la confirmación (incluso tras reabrir la ventana y reintentar con la misma referencia), el servidor revierte sin crear ningún pago y lanza `PlanModificadoDuranteCobroException` con el resumen actualizado (o `null` si el plan fue retirado). La interfaz informa exactamente qué cambió y exige **reconfirmar**; nunca cobra con datos distintos de los mostrados.
   - Si el pago ya se había confirmado previamente en un intento anterior con la misma `ReferenciaOperacion` (reintento idempotente tras timeout), el servidor recupera el pago ya registrado aunque el plan haya cambiado después.

2. **Medio de pago obligatorio (lista configurable — acordar con recepción):**
   - Cada cobro nuevo (tanto por `RegistrarPago` / `RegistrarPagoIdempotente` como por `RegistrarPagoHistorial`) exige seleccionar explícitamente un medio de pago de la lista configurada y contar con operador autenticado; no se preselecciona ninguno por defecto.
   - Lista por defecto: **`Efectivo`**, **`Tarjeta`**, **`Transferencia`**.
   - Se configura en [Sistema_Gimnasio/App.config](../Sistema_Gimnasio/App.config) mediante `<add key="MediosPagoPermitidos" value="Efectivo,Tarjeta,Transferencia" />` y se valida en `Gym_System.Core` (`MedioPagoCatalogo.NormalizarYValidar`) y en SQL Server (`CK_Pagos_Comprobante_Obligatorio`, que exige `MedioPago`, `OperadorId` y `OperadorUsuario` en todo pago posterior a la migración 005).
   - **Nota operativa:** la lista definitiva de medios de pago aceptados debe acordarse con recepción antes del despliegue en producción.

3. **Comprobante interno (no fiscal) y reconsulta/reimpresión:**
   - **Folio legible y único solo para pagos con medio de pago:** columna calculada persistida `dbo.Pagos.FolioComprobante` derivada del `id` del pago con formato `COMP-000001` únicamente cuando `MedioPago` es no vacío (`NULL` en pagos legados anteriores a 005 sin medio de pago), respaldada por el índice único filtrado `UX_Pagos_FolioComprobante WHERE MedioPago IS NOT NULL`. Al ser calculada y persistida, no requiere `UPDATE` sobre `dbo.Pagos` y mantiene el modelo append-only de `rl_GymAppRuntime`.
   - **Contenido:** folio, concepto (plan y duración), fecha, monto, medio de pago, socio, nueva vigencia, operador y referencia de operación, más la leyenda explícita `DOCUMENTO INTERNO — NO VÁLIDO COMO COMPROBANTE FISCAL`.
   - **Reconsulta y reimpresión sin nuevo cargo:** desde [MiembrosView.xaml](../Sistema_Gimnasio/MiembrosView.xaml) (ficha del socio, menú «…» > **Historial y comprobantes**) se abre [HistorialComprobantesWindow.xaml](../Sistema_Gimnasio/HistorialComprobantesWindow.xaml), que consulta únicamente en modo lectura (`ObtenerComprobantesPorMiembro`, `ObtenerComprobantePorPagoId`, `ObtenerComprobantePorReferencia` y `ObtenerComprobantePorFolio`) y abre [ComprobanteWindow.xaml](../Sistema_Gimnasio/ComprobanteWindow.xaml) con el sello de reimpresión.
   - **Impresión WPF sin dependencias nuevas:** [ComprobanteDocumentoBuilder.cs](../Sistema_Gimnasio/ComprobanteDocumentoBuilder.cs) construye un `FlowDocument` nativo de WPF y lo imprime mediante `PrintDialog`, sin añadir paquetes NuGet.

4. **Estados de la interfaz mientras se guarda (`CoordinadorEstadoCobro`):**
   - **Selección:** captura de plan activo, medio de pago obligatorio y fecha.
   - **Resumen:** muestra los datos calculados por el servidor y exige confirmación explícita (o volver a modificar).
   - **En curso:** todos los controles y botones quedan bloqueados, se muestra progreso y se impide el cierre accidental mientras la operación se ejecuta en segundo plano.
   - **Confirmado:** muestra el comprobante interno emitido con opciones para visualizar e imprimir.
   - **Resultado incierto:** ante timeout o pérdida de conexión, **bloquea un nuevo cobro y no permite descartar la referencia pendiente para generar un GUID nuevo** (protección frente a doble cobro incluso bajo `READ_COMMITTED_SNAPSHOT`, issue #35). Ofrece **«Verificar estado del cobro»** (`VerificarPagoPendiente` con `UPDLOCK` sobre el socio y `WITH (READCOMMITTEDLOCK)` sobre `dbo.Pagos`, esperando a cualquier transacción concurrente en curso). Si el pago ya se había guardado y es demostrablemente del socio, muestra directamente su comprobante sin duplicar el cargo; si pertenece a otro socio o su auditoría es contradictoria, avisa del conflicto y no muestra ningún comprobante; si tras la lectura confirmada todavía no existe en SQL, habilita reintentar con la **misma referencia** y la **instantánea del resumen persistida**.
   - **Anular cobro pendiente:** si el intento se revirtió y el socio decide pagar con otro medio, cambiar de plan o no pagar, el botón **«Anular cobro pendiente»** cancela la referencia **de forma definitiva en el servidor** (`AnularReferenciaPendiente`). En una sola transacción toma el `UPDLOCK` del socio (igual que `RegistrarPago`), busca el pago con `UPDLOCK, HOLDLOCK` (lectura bloqueante también bajo RCSI, que espera a un cobro en curso con esa referencia e impide que se inserte después) y, solo si no existe, inserta la fila en `dbo.ReferenciasCobroAnuladas` (referencia, socio, motivo, operador y hora UTC) junto con la auditoría `COBRO_ANULAR_REFERENCIA`. Si el cobro ya existía, **no se anula** y se muestra su comprobante. Solo tras una anulación confirmada se libera la pendiente y se permite una referencia nueva; cualquier cobro posterior con la referencia anulada (`RegistrarPago`, `RegistrarPagoIdempotente`, `RegistrarPagoHistorial`) se rechaza con `ReferenciaCobroAnuladaException`, comprobado con la misma lectura bloqueante.

5. **Varios periodos en una sola operación (#60):**
   - **Selector:** `PagoButWindow` (abierta desde Inicio, Miembros y, en su vista táctil, desde el control de acceso) permite cobrar **1, 2, 3 o 6 periodos** del plan. Abre siempre con 1, que se comporta igual que antes. La lista está en `PeriodosCobro` ([VigenciaCalculador.cs](../Gym_System.Core/Gym_System.Core/VigenciaCalculador.cs)); la base admite de 1 a 12.
   - **Importe:** precio del plan × periodos, sin descuentos. Lo calcula el resumen con el precio leído de SQL; al confirmar, la transacción comprueba que ese precio siga vigente y la base rechaza un importe que no sea exactamente precio × periodos.
   - **Vigencia:** la misma regla de siempre (desde el fin vigente o desde la fecha de pago), aplicada una vez por periodo. Cobrar 3 periodos juntos da la misma fecha que cobrarlos de uno en uno ese día. A fin de mes el día se ajusta en cada paso y no se recupera: 31/01 + 3 meses = 28/02 → 28/03 → **28/04**. Los planes por días suman días exactos.
   - **Todo o nada:** es un solo pago, un solo folio y un solo evento `COBRO_PLAN` (con `Periodos` y `PrecioPorPeriodo` cuando son varios), en una transacción.
   - **Reintentos:** la referencia cubre la operación completa. Repetirla devuelve el mismo pago; repetirla con otro número de periodos lanza `ConflictoReferenciaOperacionException`, también en un plan de cortesía. Los periodos viajan en `InstantaneaPlanMostrado`, que se guarda con la referencia pendiente: al reabrir la ventana se reintenta con los mismos.
   - **Anulación:** «Anular cobro pendiente» anula la operación completa. Un pago ya registrado sigue sin poder anularse desde la aplicación, con uno o con varios periodos.
   - **Comprobante:** con varios periodos muestra periodos pagados, precio por periodo, total y nueva vigencia, también al reconsultar y reimprimir. Con uno no cambia.
   - **Reportes:** el importe completo cuenta una sola vez, el día del cobro; los meses siguientes no reciben ninguna parte. El «ingreso esperado» no usa los pagos: es el precio de **un** periodo por cada socio activo, así que un socio que pagó 6 periodos sigue contando como uno mientras esté activo.

6. **Aviso de cobro previo (#107):** la referencia de un cobro sin respuesta vive en la memoria del programa. Si SQL Server confirma el cobro y la aplicación se cierra antes de saberlo, al reabrirla no queda rastro en el puesto y se podría cobrar dos veces. Por eso `PagoButWindow` pregunta al servidor (`Miembro_Conexion.ConsultarCobrosPrevios`), en sus dos vistas y desde cualquiera de sus entradas (Inicio, Miembros y control de acceso).
   - **Cuándo se comprueba:** al abrir la ventana y otra vez al confirmar, antes de emitir la referencia nueva. Si la consulta al confirmar falla, no se cobra. La consulta espera a cualquier cobro del socio que esté en curso.
   - **Dos puestos a la vez:** `RegistrarPago` la repite dentro de su transacción, con el socio ya bloqueado. Si hay un cobro reciente cuyo id no está entre los que el operador reconoció, revierte sin cargo (`CobroPrevioSinReconocerException`) y la ventana lo muestra. La comprobación no se puede desactivar: sin indicar cobros reconocidos, cualquiera reciente detiene el cobro. `RegistrarPagoIdempotente` y `RegistrarPagoHistorial`, que no la hacen, son internos y solo los usan las pruebas. El reintento con la misma referencia no pasa por ahí: devuelve su pago como siempre.
   - **Qué se avisa:** cada cobro reciente del socio, de cualquier plan y puesto, con fecha, hora, folio, plan, periodos, importe, medio de pago y operador; y cada referencia emitida sin pago ni anulación, con fecha, hora y operador.
   - **Ventana de 12 horas** (`AvisoCobroPrevio.HorasVentana`): cubre el resto del turno y la noche (cierre a las 22:00, apertura a las 6:00). Queda por debajo de las 24 horas a las que se renueva un plan de un día, así que las renovaciones corrientes no muestran el aviso. Se cuenta desde que se hizo el cobro, no desde la «fecha de pago», que un administrador puede cambiar y no lleva hora. La hora es la del servidor, también en la auditoría `COBRO_PLAN` de los cobros. Las auditorías de versiones anteriores llevan la hora del puesto: si es futura, el cobro cuenta como reciente y se muestra la hora de emisión de su referencia.
   - **Qué puede hacer recepción:** **«No cobrar»** cierra la ventana sin tocar nada; el comprobante está en Miembros, menú «…» > **Historial y comprobantes**. **«Es otro cobro, continuar»** permite el segundo cobro legítimo. En esa ventana no se vuelve a preguntar por lo ya reconocido, solo por lo que aparezca después.
   - **Referencia emitida sin pago (otro puesto o antes del cierre): no se puede retomar, hay que anularla.** El servidor guarda la referencia, el socio, el operador y la hora, pero no el plan, los periodos, el importe ni el medio de pago. No consta ningún cargo con ella. Al continuar se anula con el mismo procedimiento que «Anular cobro pendiente», de modo que ningún puesto puede completarla después. Si se cobró entretanto, no se anula y el aviso pasa a mostrar ese cobro.
   - **Margen de 5 minutos** (`AvisoCobroPrevio.MinutosEsperaReferencia`): la referencia se emite al confirmar, con el dinero ya recibido, así que una recién emitida puede ser un cobro en curso en otro puesto. Durante ese margen, medido por el servidor, no se puede anular ni saltar: el aviso pide esperar o preguntar, dice desde qué hora se podrá anular y solo ofrece «Volver a comprobar». Cubre los tiempos de espera de conexión y cobro (15 y 30 s por paso) y que el otro puesto verifique y reintente. Tras un cierre inesperado sin cobro registrado hay que esperar lo mismo. El puesto que la emitió sí puede anular la suya con «Anular cobro pendiente».
   - **Pendiente de este mismo programa:** no cambia. La ventana sigue abriendo en resultado incierto y se retoma con «Verificar» y «Reintentar». Al reintentar se avisa de los cobros que no se habían reconocido al confirmarla, con las 12 horas contadas desde su emisión.
   - **Rechazos sin cargo del mismo programa** (p. ej. cambió el precio y se reconfirma): su referencia queda emitida sin pago, pero no provoca aviso en ese puesto.
   - **Límite:** pasadas 12 horas ya no se avisa. Quien sospeche de un cobro más antiguo debe mirar la vigencia del socio y su historial.
   - **Base de datos:** solo lectura con los permisos que ya tiene `rl_GymAppRuntime`; no necesita ninguna migración.

7. **Cambio de operador durante un cobro (#120):** el cobro son varios pasos en segundo plano (comprobar, emitir la referencia, registrar). Todos exigen la sesión de quien lo confirmó (`Miembro_Conexion.SesionEsperada`), igual que verificar y anular. Si esa sesión se cierra y entra otro operador, los pasos que falten se rechazan: no hay cargo nuevo ni nada queda a nombre de quien entró. Si la referencia ya se había generado, el cobro queda en **resultado incierto** y quien entró lo resuelve con «Verificar» y, si no existe, «Reintentar» (a su nombre) o «Anular». Un cobro que SQL ya confirmó se muestra confirmado o, si no se pudo comprobar, por verificar; nunca como no cobrado.
   - **El mismo operador que vuelve a entrar** también tiene que verificar y volver a confirmar: es una sesión nueva. La ventana dice que ese intento no confirmó el cobro y qué hacer.
   - **Aviso de cobro previo a medias:** si la sesión cambia o se corta la conexión mientras se anulan intentos anteriores, el aviso dice cuáles quedaron anulados y cuáles no, y solo ofrece «Volver a comprobar».

8. **Fecha del cobro (#78):** solo quien tiene `CobrarFechaDistinta` (administración) puede cobrar un plan o una visita con una fecha distinta a la de hoy. Lo comprueba Core al registrar (`FechaCobro`, en [Seguridad/FechaCobro.cs](../Gym_System.Core/Gym_System.Core/Seguridad/FechaCobro.cs)): `RegistrarPago`, `RegistrarPagoIdempotente`, `RegistrarPagoHistorial`, `RegistrarReferenciaPendiente` y `Visitas_conexion.InsertarVisita`. El rechazo es `FechaCobroNoPermitidaException`: no deja pago, visita, vigencia ni referencia emitida, y se audita como `PERMISO_DENEGADO`.
   - **Qué día es hoy:** el del servidor SQL, con la zona `ZonaHorariaGimnasio` de `dbo.ConfiguracionGimnasio` si está fijada; si no, su hora local. Es la misma regla que las ventas. No cuenta el reloj del puesto. Se compara el día que quedará guardado: SQL redondea las 23:59:59.999 a las 00:00 del día siguiente.
   - **Interfaz:** recepción ve la fecha y no puede cambiarla en el cobro de planes ni en Visitas; el motivo va en el nombre accesible y en la ayuda emergente. La vista táctil solo la muestra en el resumen, a todos. Administración la elige donde ya podía: la vista clásica y Visitas.
   - **Medianoche:** si se confirma a las 00:01 un resumen preparado a las 23:58, no se cobra. La ventana conserva plan, periodos y medio de pago, pone la fecha nueva y pide revisar el resumen y confirmar. Visitas hace lo mismo con su formulario.
   - **Cobros pendientes:** verificar, reintentar o anular no cambia. Al aceptar la fecha, Core la recuerda junto con la referencia y el socio, así que ese cobro se puede terminar con su fecha original aunque ya sea otro día, la hubiera elegido un administrador o lo resuelva recepción. La primera fecha aceptada de una referencia no cambia.
   - **Si la fecha ya no consta:** antes de rechazar, Core mira si la referencia está pagada; en ese caso devuelve su pago. Si no lo está o no se pudo comprobar, la ventana la deja por verificar, sin afirmar que no hubo cargo, y ofrece anularla en el servidor y cobrar con la fecha de hoy.
   - **Reinicio del programa:** la referencia pendiente y su fecha viven en memoria. Al volver a abrir el cobro del socio, el aviso de cobro previo (punto 6) muestra el pago si llegó a registrarse o, si no, permite anular el intento y cobrar con la fecha de hoy. Ese aviso cubre 12 horas; después hay que mirar la vigencia y el historial del socio.
   - **Límite:** la regla está en la aplicación. Quien use el login SQL directamente puede insertar un pago con cualquier fecha, como ya ocurre con el resto de los permisos de cobro ([OPERADORES_SEGURIDAD.md](OPERADORES_SEGURIDAD.md)).

---

## 2. Esquema y Migración 005

- **Instalación nueva:** [database/SistemaGimnasio.sql](../database/SistemaGimnasio.sql) incluye todas las columnas, restricciones `CHECK`, clave foránea `FK_Pago_Operador` e índice único `UX_Pagos_FolioComprobante`.
- **Actualización de base existente (tras 001–004):** ejecutar la migración atómica e idempotente [database/migrations/005_comprobantes.sql](../database/migrations/005_comprobantes.sql):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/005_comprobantes.sql"
```

*(Use `-C` solo en instancia local con ODBC Driver 18 y certificado autofirmado; ver [OPERATIONS.md](OPERATIONS.md), sección 2.1).*

Columnas añadidas a `dbo.Pagos`:

| Columna | Tipo | Propósito |
| :--- | :--- | :--- |
| `MedioPago` | `NVARCHAR(40) NULL` | Medio de pago elegido (`NULL` permitido solo para filas anteriores a 005; obligatorio en cobros nuevos). |
| `OperadorId` | `BIGINT NULL` | FK `FK_Pago_Operador` (`ON DELETE NO ACTION`) al operador que registró el cobro. |
| `OperadorUsuario` | `NVARCHAR(50) NULL` | Usuario del operador al momento del cobro. |
| `OperadorNombreHistorico` | `NVARCHAR(120) NULL` | Nombre completo histórico del operador para el comprobante. |
| `VigenciaInicioHistorico` | `DATETIME NULL` | Inicio de vigencia otorgado en ese cobro. |
| `VigenciaFinHistorico` | `DATETIME NULL` | Fin de vigencia otorgado en ese cobro. |
| `FolioComprobante` | `AS (...) PERSISTED` | Folio legible único (`COMP-000001`) solo para pagos con `MedioPago` (`NULL` en legados), con índice filtrado `UX_Pagos_FolioComprobante`. |

La migración crea además `dbo.ReferenciasCobroAnuladas` (append-only, `UX_ReferenciasCobroAnuladas_Referencia` única y `FK_ReferenciaAnulada_Operador`) para la anulación definitiva de referencias pendientes.

- **Titularidad de referencias pendientes (migración 007):** ejecutar [database/migrations/007_anulacion_titularidad.sql](../database/migrations/007_anulacion_titularidad.sql) tras la migración 005. Crea `dbo.ReferenciasCobroEmitidas` (`UX_ReferenciasCobroEmitidas_Referencia` única, `UX_ReferenciasCobroEmitidas_ReferenciaMiembro` e `IdMiembro > 0`), las restricciones `FK_ReferenciaAnulada_Emision` y `CK_ReferenciasCobroAnuladas_IdMiembroAlta` en `dbo.ReferenciasCobroAnuladas`. Para `rl_GymAppRuntime` se aplica `DENY INSERT, UPDATE, DELETE` directo sobre ambas tablas: toda emisión y anulación pasa por los procedimientos de la migración 010 (abajo). El backfill de anulaciones previas a la 007 omite referencias ya pagadas en `dbo.Pagos` (para no atribuir a otro socio una referencia ya cobrada) y las filas históricas no vinculables quedan exentas con `WITH NOCHECK`. Al reaplicarse solo retira las emisiones que un pago contradice positivamente (otro socio en `dbo.Pagos` o en su único `COBRO_PLAN` `EXITOSO` de la misma referencia); sin auditoría o con eventos contradictorios la emisión y el vínculo de su anulación se conservan. `dbo.fn_ReferenciaCobro_Canonica` compara la referencia del pago con la de la auditoría sin contar espacios repetidos, igual que Core, mientras que todo alta nueva se valida siempre. Con la 005 sin la 007 (actualización parcial), si el pago ya existe en `dbo.Pagos` se devuelve primero el comprobante del titular; si no existe pago, anular falla con `EsquemaIncompletoException` sin escribir nada.
- **Emisión y anulación con la sesión del operador (migración 010, #69):** ejecutar [database/migrations/010_referencias_cobro_con_sesion.sql](../database/migrations/010_referencias_cobro_con_sesion.sql) tras la 007 y la 008. Es la única que crea `dbo.usp_ReferenciaCobro_Emitir` y `dbo.usp_ReferenciaCobro_Anular` (`WITH EXECUTE AS OWNER`): exigen el token de una sesión vigente, obtienen de él el operador que registran y auditan, y validan socio, pago previo, titularidad y auditoría atómica `COBRO_ANULAR_REFERENCIA`. No aceptan un id ni un usuario de operador, así que el login de la aplicación sin sesión no puede emitir ni anular a nombre de nadie (50097; 50078 si hay un cambio de clave pendiente). Reejecutar la 007 no los modifica. También corrige la validación de la sesión (`usp_SesionOperador_ValidarEnTransaccion`, `usp_SesionOperador_VerificarVigente` y `usp_SesionOperador_Renovar`): la caducidad se comprueba después de esperar los bloqueos, y reejecutar la 006 o la 008 no lo revierte. Con la 007 y sin la 010, cobrar y anular fallan con `EsquemaIncompletoException` sin escribir nada. **Cambia la firma de los procedimientos:** actualice la base y la aplicación de todos los puestos a la vez; una versión anterior de la aplicación no puede cobrar ni anular contra una base con la 010.

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/010_referencias_cobro_con_sesion.sql"
```

- **Importes no negativos (migración 012, #78):** ejecutar [database/migrations/012_importes_no_negativos.sql](../database/migrations/012_importes_no_negativos.sql) tras la 010. Ningún plan, cobro ni visita admite un importe negativo:
  - **0 sí se admite: es una cortesía.** El sistema ya lo permitía (las visitas aceptan 0 y los planes pueden tener precio 0) y se conserva. El cobro de un plan de precio 0 sigue el mismo flujo: exige medio de pago y operador, extiende la vigencia, emite comprobante y queda auditado con importe 0.00.
  - **Core:** `CobroReferencia.ValidarMonto` (resumen, `RegistrarPago`, `RegistrarPagoIdempotente` y `RegistrarPagoHistorial`), `Membresias_conexion.ValidarMembresiaParaAlta` (alta y edición de planes, porque el importe del cobro es el precio del plan) y `VisitasValidador`. El signo se comprueba al crear un cargo nuevo, después de buscar la referencia: el reintento de un pago negativo anterior a la 012 devuelve ese pago, sin duplicarlo.
  - **Interfaz:** el formulario de planes y el de visitas rechazan el negativo; `PagoButWindow` no permite revisar ni cobrar un plan con precio negativo, ni en la ventana clásica ni en la táctil.
  - **SQL (error 547):** `CK_Membresias_Precio_NoNegativo`, `CK_Pagos_Monto_NoNegativo`, `CK_Pagos_PrecioPlanHistorico_NoNegativo` y `CK_Visitas_Precio_NoNegativo`.
  - **Datos existentes:** la migración no modifica filas. Si una columna ya tiene negativos, crea su restricción `WITH NOCHECK`, los conserva y muestra un `AVISO` con cuántos son. Un plan así debe corregirse o retirarse en Membresías.

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/012_importes_no_negativos.sql"
```

- **Periodos por pago (migración 014, #60):** ejecutar [database/migrations/014_periodos_por_pago.sql](../database/migrations/014_periodos_por_pago.sql) tras la 013. Añade `dbo.Pagos.Periodos` (`INT NOT NULL`, valor por defecto 1), `CK_Pagos_Periodos_Rango` (de 1 a 12) y `CK_Pagos_Periodos_Coherente` (con más de un periodo, `Monto = PrecioPlanHistorico × Periodos`, referencia y vigencia completa). Los pagos existentes quedan con un periodo; no cambia importes, folios ni vigencias, ni hacen falta permisos nuevos. `DuracionPlanHistorico` sigue siendo la duración de **un** periodo.
  - **Aplicación nueva, base sin la 014:** cobra un periodo como siempre; con varios, el resumen falla con `EsquemaIncompletoException` y no se escribe nada.
  - **Aplicación anterior, base con la 014:** sigue cobrando un periodo, que se guarda con `Periodos = 1`. Si reimprime un pago de varios periodos, el total y la vigencia son correctos, pero el concepto muestra solo la duración del plan, sin el desglose. Actualice todos los puestos.

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/014_periodos_por_pago.sql"
```

---

## 3. Permisos SQL y de Operadores

- **Rol SQL `rl_GymAppRuntime`** ([scripts/Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql)): mantiene `GRANT SELECT, INSERT ON dbo.Pagos` y `DENY UPDATE, DELETE ON dbo.Pagos`. Los comprobantes no pueden editarse ni borrarse desde la aplicación. En `dbo.ReferenciasCobroAnuladas` y `dbo.ReferenciasCobroEmitidas` tiene solo `SELECT` directo y `DENY INSERT, UPDATE, DELETE`, con `GRANT EXECUTE` únicamente sobre `dbo.usp_ReferenciaCobro_Emitir` y `dbo.usp_ReferenciaCobro_Anular`, y solo si son los de la migración 010 (los que exigen el token de la sesión); sobre una versión anterior el script retira el permiso y avisa.
- **Permisos Core:**
  - `PrepararResumenCobro`, `RegistrarReferenciaPendiente`, `RegistrarPago`, `RegistrarPagoIdempotente`, `ObtenerPagoPorReferencia`, `ObtenerComprobantesPorMiembro`, `ObtenerComprobantePorPagoId`, `ObtenerComprobantePorReferencia`, `ObtenerComprobantePorFolio` y `AnularReferenciaPendiente` exigen `PermisoOperacion.CobrarPlan` (`recepcion` y `admin`).
  - `ObtenerPagosPorMiembro` (historial financiero general) permanece reservado a `admin` (`PermisoOperacion.VerReportesIngresos`).

---

## 4. Verificación Automatizada y Validación en Recepción

Suite automatizada (estáticas, en memoria y SQL Server en vivo con migraciones 001–008, 010, 012 y 014, y rol restringido):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-comprobantes.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
```

**Validación pendiente en el puesto de recepción:**
- Confirmar la lista final de medios de pago (`MediosPagoPermitidos`) con recepción.
- Probar la impresión física del `FlowDocument` mediante `PrintDialog` en la impresora del puesto de recepción.
- Cobrar 3 periodos, imprimir el comprobante y reimprimirlo desde el historial: ambos deben mostrar periodos, precio por periodo, total y nueva vigencia.
- Cobrar a un socio de prueba, cerrar la aplicación desde el Administrador de tareas, reabrirla y volver a abrir su cobro: debe avisar con el folio y los datos del primero. Repetirlo desde Inicio, Miembros y el control de acceso.
- Verificar en vivo el flujo completo (resumen, cambio de plan en otro puesto, resultado incierto con desconexión y reimpresión desde el historial del socio).
