# Guía de instalación en una PC nueva

Para instalar Sistema Gimnasio en una PC con Windows que no tiene nada preparado. No hace falta Internet ni saber de bases de datos. Calcula **una hora**; la mayor parte es espera.

> Esta instalación empieza con la base **vacía**. Si ya usas el sistema en otra PC y quieres pasar sus datos, no registres nada en la nueva: pide antes a soporte que restaure tu respaldo.

## 1. Antes de empezar

| Necesitas | Detalle |
| :--- | :--- |
| PC | Windows 10 (1809 o posterior) u 11 de 64 bits, procesador Intel o AMD, 8 GB de memoria y 10 GB libres |
| Cuenta | Un usuario de Windows que sea **administrador** |
| Kit | La carpeta `KIT-GYM`, en una memoria USB |
| Lector | DigitalPersona U.are.U 4500 y su instalador oficial **U.are.U RTE** 3.x. Antes de ir a la PC, comprueba que esté en el kit, en `4-Lector\RTE\setup.exe`. Si falta, consíguelo con HID Global o con quien te vendió el lector y copia ahí el contenido de su carpeta `RTE\x64` (la `x86` no se instala en Windows de 64 bits) |

1. Conecta la PC a la corriente. Si es portátil, no uses solo la batería.
2. Instala las actualizaciones pendientes de Windows y reinicia.
3. Comprueba que la **fecha, la hora y la zona horaria** sean correctas. De ellas dependen los vencimientos.
4. Decide dos contraseñas y anótalas en un lugar seguro:
   - la de **Windows** para la cuenta de recepción;
   - la del **administrador del sistema**, con la que se entra a la aplicación.

## 2. Copiar el kit

1. Entra en Windows con tu cuenta de administrador y conecta la memoria USB.
2. Copia la carpeta completa `KIT-GYM` a `C:\KIT-GYM`. Desde la USB no funciona: el instalador lo comprueba.
3. Abre la carpeta y comprueba que contiene esto:

| Carpeta o archivo | Para qué sirve |
| :--- | :--- |
| `INSTALAR.cmd` | Inicia la instalación |
| `1-Paquete` | La aplicación |
| `2-SQLServer` | La base de datos (SQL Server 2025 Express) |
| `3-Herramientas` | Utilidad de Microsoft que necesita el instalador |
| `4-Lector` | Archivos del lector de huellas. **Hacen falta aunque todavía no tengas el lector** |
| `5-Scripts` | Respaldo automático |

## 3. Instalar

1. Haz doble clic en **`INSTALAR.cmd`**.
2. Si Windows muestra «Windows protegió su PC», pulsa **Más información** y **Ejecutar de todas formas**.
3. Acepta el aviso que pide permiso de administrador.
4. Contesta a las preguntas. Escribe **S** para sí y pulsa Intro:

| Pregunta | Qué contestar |
| :--- | :--- |
| ¿La fecha, la hora y la zona horaria son correctas? | **S** si lo son. Si no, corrígelas y empieza de nuevo |
| ¿Acepta los términos de licencia de SQL Server Express? | **S**. Es gratuito |
| Contraseña de Windows para «Recepcion» | La que decidiste, dos veces. No se ve al escribir |
| Usuario del administrador inicial | Por ejemplo, `admin`. Sin espacios ni acentos |
| Nombre completo del administrador | El de la persona responsable |
| Contraseña del administrador | Mínimo 8 caracteres, dos veces |

La instalación de SQL Server tarda entre 5 y 15 minutos y parece detenida. **No cierres la ventana.**

Si pide reiniciar, reinicia y vuelve a abrir `INSTALAR.cmd`. Continúa donde se quedó: lo ya hecho no se repite.

## 4. Comprobar el resultado

Al final aparece uno de estos mensajes:

- **INSTALACIÓN COMPLETA:** todo listo.
- **INSTALADO, con avisos por atender:** la aplicación funciona, pero falta algo. Lo normal es que sea el lector, que se instala en el paso siguiente.
- **[ERROR]:** se detuvo. Lee el motivo, corrígelo y vuelve a abrir `INSTALAR.cmd`.

La instalación deja preparado:

- la aplicación en `C:\Program Files\SistemaGimnasio` y dos accesos directos en el escritorio: **Sistema Gimnasio** y **Copiar respaldo a USB**;
- la cuenta de Windows **Recepcion**, sin permisos de administrador;
- un respaldo automático cada día a las 23:15 en `C:\GymRespaldos`, que conserva 14 días. Si la PC está apagada a esa hora, se hace al encenderla.

## 5. Instalar el lector de huellas

La aplicación se instala y funciona sin este paso, pero no reconoce huellas.

1. **Desconecta** el lector.
2. Cierra los demás programas: al terminar, el instalador del lector reinicia la PC.
3. Abre `4-Lector\RTE\setup.exe`, acepta el permiso de administrador y deja las opciones que vienen marcadas.
4. Si la PC no se reinició sola, reiníciala.
5. Conecta el lector directamente a la PC, sin concentrador USB, y espera un minuto a que Windows lo reconozca.
6. Abre `INSTALAR.cmd` otra vez. En el paso 7/7 debe decir **Software del lector (32 bits) instalado** y **Lector conectado**.

Si Windows no reconoce el lector, abre el Administrador de dispositivos. Con un signo de advertencia, instala el controlador que está en `4-Lector\Controlador`: clic derecho en el dispositivo, **Actualizar controlador** y **Buscar en mi equipo**.

## 6. Entrar por primera vez

1. Cierra la sesión de Windows y entra como **Recepcion**. Usa siempre esta cuenta para trabajar, no la de administrador.
2. Abre **Sistema Gimnasio** en el escritorio.
3. Entra con el usuario y la contraseña del **administrador del sistema**.

![Pantalla de inicio de sesión](Images/guia/entrar.png)

4. Si aparece una franja amarilla que habla de migraciones, no sigas y avisa a soporte.

## 7. Dejarlo listo para trabajar

Como administrador, dentro de la aplicación:

1. **Membresías:** crea los planes con su duración y su precio.
2. **Usuarios:** crea una cuenta con rol `recepcion` para cada persona. No compartan cuenta: cada cobro queda a nombre de quien lo hizo.
3. **Prueba completa** con un socio de prueba:
   - [ ] Darlo de alta y registrar su huella.
   - [ ] Cobrarle un plan e imprimir el comprobante.
   - [ ] Abrir **Sistema de acceso** y pasar su dedo: debe decir **ADMITIR**.

El cobro de prueba **no se puede borrar** y contará en los ingresos. Usa un plan de $0 o de importe mínimo, y retíralo después.

## 8. Proteger los respaldos

El respaldo automático está en la misma PC: si se daña el disco o la roban, se pierde también. **Una vez por semana**, quien tenga la contraseña de administrador de Windows (la cuenta de recepción no puede hacerlo sola):

1. Conecta un disco externo.
2. Abre **Copiar respaldo a USB** en el escritorio y acepta el permiso de administrador.
3. Escribe la letra del disco y espera a que diga **Copiado y comprobado**.
4. Guarda el disco en otro lugar.

Si dice que el último respaldo **FALLÓ**, avisa a soporte ese mismo día: no hay copia reciente de tus datos.

**No abras `C:\GymRespaldos` con el Explorador de archivos.** Si pulsas «Continuar» en el aviso de permisos, Windows cambia la protección de la carpeta y los respaldos diarios dejan de hacerse.

El respaldo contiene datos personales y huellas de los socios. Guárdalo bajo llave y no lo mandes por correo ni mensajería.

## Si algo falla

| Mensaje o problema | Qué hacer |
| :--- | :--- |
| Falta .NET Framework 4.8 | Ejecuta Windows Update, reinicia y repite |
| El disco declara sectores de … bytes | Contesta **S** al ajuste de Microsoft, reinicia y repite |
| SQL Server no se instaló | Reinicia y repite. Si continúa, envía a soporte `Summary.txt`, en la ruta que indica el mensaje |
| El kit está incompleto / no tiene una firma válida / el paquete está dañado | La copia salió mal. Vuelve a copiar el kit completo |
| La aplicación ya instalada usa otra base | Esa PC no es nueva. No sigas y pide ayuda a soporte |
| «Recepcion» es administradora de Windows | Quítale ese permiso en Configuración > Cuentas y repite |
| La aplicación abre, pero no conecta con la base | Reinicia la PC y espera dos minutos antes de abrirla |
| Lector no detectado | Desconéctalo y conéctalo en otro puerto. Repite el paso 5 |
| El primer respaldo no terminó bien | Avisa a soporte antes de empezar a trabajar |

Cada intento deja un registro en `C:\ProgramData`, con el nombre `GymInstalacion-` y la fecha. Envíaselo a soporte si pides ayuda; no contiene contraseñas.
