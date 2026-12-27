# Próximos vencimientos y recordatorios (Issue #17)

Qué muestra hoy la aplicación, qué falta decidir con el gimnasio y qué debe cumplir un envío de recordatorios si se aprueba. La aplicación **no envía** correos, SMS ni mensajes.

## 1. La lista

| Lugar | Quién lo ve | Intervalo | Cuándo se actualiza |
| :--- | :--- | :--- | :--- |
| Inicio, «Vencen en los próximos N días» | Administración | `DiasVencePronto` | Al abrir, tras cobrar desde Inicio y cada 60 s mientras la vista está abierta |
| Miembros, filtro «Vencen pronto» | Recepción y administración | `DiasVencePronto` | Al abrir y tras cobrar desde Miembros. Para ver cobros de otro puesto hay que volver a abrir la vista |
| Control de acceso, «Vencen hoy» y «Por vencer» | Recepción y administración | 3 días, fijo en el código (`DiasPorVencer`) | Con el refresco automático del panel |

- El intervalo va de hoy al día N, ambos incluidos. Un socio que vence hoy aparece como «Vence hoy»; uno que venció ayer ya no aparece.
- No aparecen los socios sin plan ni los que tienen un plan que aún no inicia.
- Al renovar, el socio sale de la lista si su nueva fecha queda fuera del intervalo. Con un plan muy corto puede seguir en ella, con la fecha nueva.
- Inicio consulta en segundo plano: mientras carga dice «Cargando…» y se puede cambiar de vista.
- Ni las cargas ni el refresco automático de Inicio cuentan como actividad del operador: no evitan el bloqueo por inactividad.
- Si la consulta falla, Inicio ofrece «Reintentar» y lo intenta de nuevo en cada refresco. Si ya había una lista, la conserva e indica de cuándo es; si no, muestra «No se pudo consultar los vencimientos». No afirma que nadie vence.
- Los importes, los gráficos y los pagos recientes siguen la misma regla. Con Inicio abierto a medianoche, el refresco pasa a la vez al día nuevo la cabecera y los importes.

### Cambiar el intervalo

En `Sistema_Gimnasio.exe.config` de cada puesto (o en `Sistema_Gimnasio/App.config` antes de generar el paquete), con la aplicación cerrada:

```xml
<add key="DiasVencePronto" value="5" />
```

Acepta un entero de 1 a 60. Un valor ausente o inválido usa 5. La actualización con `Install-Gym.ps1` conserva las cadenas de conexión, no los `appSettings`: si se cambió solo en el puesto, hay que repetir el cambio después de actualizar.

## 2. Decisiones pendientes del gimnasio

1. **Intervalo.** Los 5 días de Inicio y Miembros son un valor provisional, no un acuerdo.
2. **Control de acceso.** Mantener sus 3 días o usar el mismo intervalo.
3. **Recordatorios.** Si se quieren y por qué canal (llamada o mensaje manual de recepción, SMS, correo, WhatsApp), con qué proveedor, coste y responsable.
4. **Consentimiento.** Cómo se pide, se registra y se retira. Hoy `dbo.Miembros` solo guarda `telefono`; no hay correo ni preferencia de contacto, y tener un teléfono no equivale a autorizar mensajes.
5. **Texto, horario y antelación** de los avisos, y cuánto tiempo se conserva su registro.

## 3. Prototipo del flujo de recordatorios (sin implementar)

Diseño para revisar con el gimnasio. No hay tablas, servicio ni proveedor en el código.

1. **Seleccionar.** Partir de la misma consulta de la lista y dejar solo a los socios con autorización vigente para el canal.
2. **Reservar.** Insertar una fila en un registro de envíos con clave única `(IdMiembro, FechaFin, Canal, DiasAntelacion)`. Si la fila ya existe, no se crea otro aviso. Una renovación cambia `FechaFin`, así que el siguiente periodo sí puede avisarse.
3. **Comprobar otra vez** justo antes de enviar: el socio no ha renovado ni retirado su autorización. Si no, la fila pasa a `CANCELADO`.
4. **Enviar** pasando el identificador de la fila como clave de idempotencia del proveedor.
5. **Registrar** el resultado:

| Estado | Significado | Reintento |
| :--- | :--- | :--- |
| `PENDIENTE` | Reservado, sin llamar al proveedor | Sí |
| `ENVIANDO` | Llamada iniciada, sin respuesta registrada | Solo tras consultar al proveedor |
| `ENVIADO` | El proveedor lo aceptó | No |
| `FALLIDO` | El proveedor lo rechazó con certeza | Sí, sobre la misma fila |
| `CANCELADO` | Renovó, retiró la autorización o se dio de baja | No |

La clave única evita duplicados entre puestos y reinicios. No basta si se pierde la respuesta del proveedor: por eso `ENVIANDO` no se reenvía a ciegas, y el proveedor elegido debe admitir clave de idempotencia o consulta de estado.

Si se aprueba, las pruebas deben cubrir dos procesos simultáneos, respuesta perdida, reintento tras fallo, renovación entre la reserva y el envío, y retirada de la autorización, con un proveedor simulado.

## 4. Verificación

Automática, en CI: [scripts/test-vencimientos.ps1](../scripts/test-vencimientos.ps1) comprueba el intervalo, sus límites, la salida de la lista tras un cobro real desde otra conexión, sobre LocalDB, y que las consultas automáticas no retrasan el bloqueo por inactividad. [scripts/test-miembros-ficha.ps1](../scripts/test-miembros-ficha.ps1) comprueba sobre la aplicación compilada la carga lenta, la lista vacía, el cambio de día, los fallos con y sin datos previos y «Reintentar».

Manual, en Windows y con datos sintéticos (pendiente):

1. Con socios que vencen ayer, hoy, en 5 y en 6 días, abrir Inicio. Aparecen solo los de hoy y 5 días. «Ver todos» muestra los mismos en Miembros.
2. Cobrar a uno desde Inicio con un plan mensual. Desaparece al cerrar el cobro.
3. Dejar Inicio abierto en el puesto A y cobrar a otro en el puesto B. Desaparece de A en unos 60 s sin tocar nada.
4. Enfocar con el teclado un botón «Cobrar» y esperar más de un minuto sin cambios en los datos. El foco sigue en su sitio.
5. Con Inicio abierto, detener SQL Server. La ventana sigue respondiendo, la lista se conserva y aparece «Reintentar». Al volver SQL, la lista se recupera.
6. Dejar Inicio abierto sin tocar el equipo. El bloqueo llega a los 10 minutos.
7. Poner `DiasVencePronto` en 10 y reiniciar la aplicación. Cambian el título de Inicio, su lista y el filtro de Miembros.
