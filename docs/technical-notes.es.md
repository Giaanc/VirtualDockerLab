# Notas técnicas de VirtualDockerLab

Lo que no se ve leyendo el código: por qué cada pieza está hecha así y qué se midió para decidirlo. Si vas a cambiar algo, lee antes la sección que lo toca.

[English version](technical-notes.md)

## Piezas

| Pieza | Qué hace |
|---|---|
| `cloud-init/` | Plantillas con las que la VM se configura sola en el primer arranque: usuario `dvm` (solo clave SSH), los servicios y `docker-vm-setup`, el script que instala los paquetes (Docker Engine del repositorio oficial, `dnsmasq`) y habilita los servicios. `guest-sync.py` no es una plantilla: es el script que vuelve a escribir esos mismos archivos en una VM que ya existe y arranca ese script de preparación. |
| `scripts/create-vm.ps1` | Descarga la imagen de Ubuntu, la importa con `ovftool`, ajusta el `.vmx` y espera a que cloud-init termine. |
| `scripts/configure-windows.ps1` | Alias SSH, contexto de Docker, tarea programada y aspecto de la consola del panel. |
| `scripts/docker-vm.ps1` | `start`, `stop`, `status`. SSH lo ejecuta antes de cada conexión para encender la VM si hace falta. |
| `scripts/sync-vm.ps1` | Pone al día una VM ya creada, sus archivos, paquetes y comandos: compara una firma guardada en la VM y, si difiere, envía `cloud-init/guest-sync.py` por SSH, que escribe los archivos y arranca la preparación. El panel lo ejecuta cada vez que se abre; también se puede ejecutar a mano. |
| `scripts/build.ps1`, `scripts/common.ps1`, `scripts/hosts-docker.ps1`, `scripts/install-docker-client.ps1` | Compilación, funciones compartidas, archivo `hosts` de Windows y cliente de Docker sin Docker Desktop. |
| `install.ps1`, `uninstall.ps1`, `update.ps1`, `upgrade-ubuntu.ps1` | Lo que se ejecuta a mano: instalar, quitar, traer una versión nueva del proyecto y subir la VM a otra LTS de Ubuntu. |
| `tests/` | Pruebas de lo que modifica archivos del usuario (`~/.ssh/config`, `~/.docker/config.json`, `hosts`). Solo usan archivos temporales. |
| `launcher/start-minimized.cs` | Abre el panel minimizado y sin quitar el foco. |
| `panel/` | El panel: aplicación de consola en C# con Spectre.Console. |

Los datos de cada equipo están en `%LOCALAPPDATA%\docker-vm\`: `config.json` (rutas de `vmrun.exe` y del `.vmx`, IP), `panel.log`, `window.txt` (posición de la ventana) y `panel-launched.txt` (marca para no pedir el panel dos veces seguidas).

- **Idioma.** Las traducciones son los archivos de `lang\`. El idioma por defecto es el inglés, sea cual sea el idioma de Windows; el orden es la variable de entorno `VDL_LANG`, después `language` en `config.json` y, por último, el inglés. El panel aplica un cambio de idioma (`F2`) sin reiniciarse: vuelve a cargar la tabla de traducciones. Escribe `config.json` reemplazando el archivo, no editándolo en su sitio, porque `docker-vm.ps1`, que SSH ejecuta antes de cada comando `docker`, lee ese archivo en cualquier momento y no debe encontrarlo a medio escribir.

## Cómo llega `docker` a la VM

El contexto de Docker `docker-vm` apunta a `ssh://docker-vm`. Cada comando `docker` abre una conexión SSH y, antes de conectar, SSH evalúa esta línea de `~/.ssh/config`:

```
Match originalhost docker-vm !exec "powershell ... -EncodedCommand <base64>"
    ProxyCommand powershell ... -Command exit 1
```

La orden llama a `powershell.exe` por su ruta completa (con solo `powershell`, `cmd.exe` ejecutaría antes un `powershell.cmd` que hubiera en la carpeta desde la que se usa `docker`) y ejecuta `docker-vm.ps1 start`: si la VM responde, termina en ~0,2 s; si está apagada, la enciende con `vmrun start ... nogui` y espera al puerto 22.

- **Por qué va codificada.** El cliente SSH de Windows ejecuta `exec` con `cmd.exe` y el de Git para Windows con `sh`. No hay forma de entrecomillar una ruta con espacios que valga para los dos (se probaron cuatro variantes). `-EncodedCommand` es una sola palabra sin comillas. `-OutputFormat Text` y `$ProgressPreference = 'SilentlyContinue'` evitan que PowerShell escriba `#< CLIXML` en la salida de error de cada comando.
- **Por qué va negada (`!exec`).** Si el script no enciende la VM (no pudo, Windows está cerrando la sesión, hay una migración en marcha), SSH intentaría de todos modos conectar con una VM apagada, y `docker` pasa `ConnectTimeout=30` y reintenta: 66 s medidos hasta ver el error. Con la condición negada, el bloque solo se aplica cuando la orden falla, y su `ProxyCommand` corta la conexión en el acto: `docker` informa en unos 2 s, con el mensaje del script. Cuando la orden termina bien el bloque no se aplica y la conexión es la normal.
- **`Match all` al final del bloque.** Una línea `Match` abre una condición que dura hasta el siguiente `Host` o `Match`; sin cerrarla, las opciones generales que el usuario tuviera a continuación solo valdrían para `docker-vm`.
- **Dos alias.** `docker-vm-panel` es idéntico pero no pasa por `Match`: lo usa el panel, que solo existe con la VM encendida. Ahorra ~0,35 s por consulta.

## La espera de un minuto al arrancar (ARP)

Síntoma: algunos encendidos tardaban 57–71 s en vez de ~13 s, aunque la VM arrancaba en 10 s.

Causa, medida: si Windows no logra resolver por ARP la dirección de la VM (porque todavía está arrancando), **no vuelve a intentarlo hasta ~60 s después**, aunque se le sigan enviando paquetes. Sondeando una dirección libre de la misma red, la entrada pasa ~63 s en estado `Incomplete` antes de reintentar. Con el equipo cargado la VM tarda 2–3 s más y pierde esa carrera.

Lo que **no** funciona: reintentar la conexión ni llamar a `SendARP` (también se queda esperando).

Solución: la VM se anuncia. `docker-vm-announce.service` hace varios `ping` a la dirección de Windows en cuanto hay red; para eso la VM pregunta por ARP quién es Windows, y con esa pregunta Windows aprende la dirección de la VM. La misma prueba antes y después: 65,6 s → 13,8 s.

El servicio solo actúa al arrancar. Si la red de la VM se corta estando encendida (por ejemplo al conectar una VPN que reinicia los adaptadores de VMware), la espera de ~1 minuto puede repetirse.

## El panel se abre sin quitar el foco

Requisito: que abrirlo no saque a nadie de un juego a pantalla completa.

- **Tarea programada.** El panel no puede ser hijo del proceso que encendió la VM (un `docker` cualquiera), porque moriría con él. `docker-vm.ps1` ejecuta la tarea `docker-vm - panel` y esta lanza el panel en la sesión del usuario.
- **Lanzador propio.** `CreateProcess` con `SW_SHOWMINNOACTIVE` hace que la consola nazca minimizada, sin el parpadeo de crearla y minimizarla después.
- **El lanzador tiene que seguir vivo ~3 s** (`/return-focus:3000`). Si termina al instante, la consola nueva se queda con el foco del teclado aunque esté minimizada y no se vea: lo que se escribe va al panel. Medido cuatro veces alternando: 1,4 s con el foco robado si termina al instante, ningún cambio de foco si sigue vivo. Durante esos segundos además vigila: si la consola nueva llegara a quedarse con el foco estando minimizada, se lo devuelve a la ventana anterior. En las mediciones esa devolución no llegó a hacer falta.
- **Consola clásica (`conhost`), no Windows Terminal.** Terminal ignora la orden de abrirse minimizado y, al compartir un solo proceso entre todas sus ventanas, toma el foco.
- **Una sola petición.** `docker` abre a veces dos conexiones SSH casi a la vez; una marca de tiempo impide pedir el panel dos veces en 5 s, y el panel usa un mutex para no duplicarse.

## Aspecto de la consola

`conhost` lee su configuración de `HKCU\Console\<título inicial>`; el lanzador fija ese título con `/title:docker-vm`.

- **Consolas, no Cascadia.** En la consola clásica, Cascadia Mono deja las líneas de recuadro punteadas a cualquier tamaño; Consolas las une.
- **Símbolos.** Con Consolas, un símbolo que la fuente no tiene sale como un recuadro si va solo en su tramo de color (pasó con `❯`, `▶` y `↻`). El panel solo usa símbolos que Consolas trae o que se dibujan bien aun yendo solos: `► » ● ○ ◆ ■ ✚ ✖ ♥ ‖ → ↑ ↓` y los bloques `█ ▁▂▃▄▅▆▇` de las barras.
- **Última columna libre.** Escribir hasta el borde derecho y borrar el resto de la línea se come el último carácter; el panel dibuja con una columna menos.

## Cerrar la ventana apaga la VM

El panel registra un manejador de control de consola. Cuando se cierra la ventana, se cierra la sesión o se apaga Windows, pide `vmrun stop ... soft` y espera 2,5 s, dentro del margen de unos 5 s que Windows da antes de terminar el proceso; el apagado sigue su curso en VMware. `Ctrl+C` se lee como una tecla más: en el menú apaga (preguntando si hay contenedores en marcha) y en las demás vistas vuelve atrás.

El `.vmx` lleva `powerType.powerOff = "soft"` para que apagar desde VMware también sea ordenado.

### Apagar Windows o cerrar la sesión

El manejador de consola no sirve para esto: Windows no entrega `CTRL_LOGOFF_EVENT` ni `CTRL_SHUTDOWN_EVENT` a un programa de consola que carga `user32.dll`, y el panel la carga (icono, posición de la ventana). Por eso crea una ventana propia, de nivel superior y nunca visible, que recibe `WM_QUERYENDSESSION` y `WM_ENDSESSION`.

- `WM_QUERYENDSESSION` solo pregunta, y el usuario todavía puede cancelar: el panel no apaga nada, únicamente anota el motivo de la espera con `ShutdownBlockReasonCreate`.
- `WM_ENDSESSION` con la sesión terminando de verdad: pide el apagado y no devuelve el control hasta que la VM está apagada (hasta 150 s), que es lo que hace esperar a Windows. Si llega con el fin de sesión cancelado, solo retira el motivo.
- Si quien pregunta es un instalador que quiere cerrar programas (`ENDSESSION_CLOSEAPP`, el Restart Manager), la VM no se toca.
- Al terminar la sesión deja la marca `session-ending.txt`: durante 2 minutos `docker-vm.ps1` se niega a encender la VM, para que un programa que siga llamando a `docker` no la reviva en plena salida.

Probado enviando esos mensajes a la ventana: cancelado, la VM sigue encendida; instalador, sigue encendida; fin real, apagada en 1,2 s y un `docker ps` posterior no la reenciende. No probado con un apagado real de Windows.

### Que el panel no se equivoque sobre si la VM está encendida

- Solo la da por apagada si `vmrun list` contestó bien dos veces seguidas sin listarla. Si `vmrun` falla o no contesta, se supone encendida: es preferible un panel de más que una VM encendida sin panel.
- Tras pedir el apagado comprueba que se apagó de verdad; si no (hasta 150 s), vuelve al menú y lo dice.
- Mientras muestra «apagada» sigue mirando: si alguien la enciende de nuevo en esos segundos, el panel no se cierra.
- La ruta del `.vmx` se compara sin mayúsculas y reduciendo los tramos no ASCII, porque `vmrun` no escribe en la codificación de la consola.

### Usar `docker` justo después de cerrar el panel

Al pedir el apagado se deja la marca `stopping.txt`. Si `docker-vm.ps1 start` la encuentra reciente, no se fía de que la VM todavía conteste: espera a que VMware la dé por apagada y la enciende de nuevo. Medido: `docker ps` inmediatamente después de cerrar el panel responde en unos 15 s, con la VM y el panel otra vez arriba.

## Posición de la ventana

Se guarda al mover la ventana y al cerrarla, y se restaura al abrir sin sacarla de minimizada (`SetWindowPlacement`). Mientras la ventana está visible se usa su posición real, porque `GetWindowPlacement` no refleja una ventana acoplada a media pantalla y, de una maximizada, da la posición anterior. Si el monitor guardado no está conectado no se restaura nada, y la posición se conserva por si vuelve.

## La vista del log

El log se abre con las últimas 500 líneas, que salen de `docker logs --tail 500 -f` y siguen en vivo. Cuando el usuario sube hasta la primera línea cargada, o pulsa `Inicio`, lo anterior se pide con `docker logs --until <marca de tiempo de la primera línea cargada>`, hasta 200 000 líneas en total; si el log es más largo, el panel lo dice. Las líneas se ordenan por las marcas de tiempo del propio Docker (`--timestamps`) y no por su orden de llegada, porque stdout y stderr llegan al panel por tuberías distintas y se perdería su orden relativo. Si el contenedor se elimina mientras su log está abierto, las líneas ya cargadas se quedan en pantalla.

## Red y nombres

- La red NAT de VMware (VMnet8) usa una subred distinta en cada instalación. El instalador la deduce de la dirección de Windows en ese adaptador (`.1`); la puerta de enlace es `.2` y la VM usa por defecto la `.10`, fuera del rango que VMware reparte por DHCP (desde `.128`).
- Docker usa dentro de la VM `10.209.0.0/24` y `10.210.0.0/16`, lejos de `172.16.0.0/12`, donde suelen estar las redes de empresa y las VPN.
- `host.docker.internal` dentro de los contenedores lo resuelve `dnsmasq` en la VM. Un solo DNS en `daemon.json`: con dos, las imágenes Alpine (musl) consultan ambos y el nombre falla a ratos.

## Tropiezos del instalador encontrados al probarlo

- `vmrun upgradevm` termina la actualización en un par de segundos pero a veces no devuelve el control (visto en Workstation 26). `create-vm.ps1` espera a que cambie la versión de hardware en el `.vmx` y entonces cierra `vmrun`.
- En Windows PowerShell 5.1 con `$ErrorActionPreference = 'Stop'`, redirigir la salida de error de un programa externo (`2>&1` o `2>$null`) convierte lo que escriba ahí en un error que aborta. Los programas externos se llaman con `Invoke-Native`, en `scripts/common.ps1`.
- Una cadena vacía pasada a `ssh-keygen -N` se pierde o se convierte en comillas literales según la versión de PowerShell; la clave se crea con `Start-Process` y la línea de argumentos completa.

- `Read-Host` falla en una sesión `-NonInteractive`, pero con la entrada redirigida y agotada no falla: devuelve nada; y para `-notmatch` nada no es un «no» (`$null -notmatch '^y'` es falso), así que una pregunta «(y/N)» seguía adelante como si se hubiera contestado que sí. La respuesta se compara como cadena (`"$r" -notmatch ...`); donde seguir adelante detiene contenedores (`upgrade-ubuntu.ps1 -DeleteSnapshot` con la VM encendida), la falta de respuesta es un error.
- `config.json` guarda la ruta del `.vmx`, y `install.ps1 -ExistingVmx` acepta cualquier ruta, así que ese archivo no basta para saber que la VM es nuestra. `create-vm.ps1` deja `created-by-docker-vm.txt` en la carpeta de una VM cuando termina de crearla, y `uninstall.ps1 -DeleteVm` solo borra sin preguntar una VM que lo tenga (`Test-VmMarker` en `scripts/common.ps1`; también vale el nombre que le dio la 1.0.0). Sin el archivo, `-DeleteVm` vuelve a pedir la confirmación escrita, y en una sesión que no puede preguntar la VM se conserva. Un `.vmx` que no se ve (un disco sin conectar) no se borra nunca, porque no se puede comprobar nada sobre él y podría reaparecer mientras corre la desinstalación; y la clave SSH solo se va con una VM que de verdad se borró, para que una VM que VMware no pudo borrar no quede además inaccesible. Probado ejecutando `uninstall.ps1` contra carpetas de prueba con un `vmrun` de mentira que solo anota lo que se le pide: hasta la 2.3.1 pedía borrar una VM sin el archivo.

## Versiones y actualizaciones

- **Ubuntu.** `create-vm.ps1` consulta `https://changelogs.ubuntu.com/meta-release-lts`, la lista de versiones LTS que publica Canonical, y elige la más reciente con soporte; con `-Ubuntu` se fija otra. El repositorio de Docker se escribe con el nombre en clave que da el propio sistema (`VERSION_CODENAME`), así que la plantilla de cloud-init no depende de la versión.
- **Sistema de la VM.** `docker-vm-update` (temporizador de systemd, 3 minutos tras arrancar, como mucho cada `DAYS` días). Es un servicio de tipo `simple` con un `ExecStop` que espera a su proceso: así el apagado de la VM no corta una instalación de paquetes a la mitad. Durante la pasada los paquetes de Docker van retenidos con `apt-mark hold`, porque actualizarlos reinicia el motor y cortaría una construcción o unos contenedores recién arrancados; una marca permite deshacer la retención si la pasada se corta.
- **Docker.** Al final de esa pasada se descarga la versión nueva de Docker, si la hay, y se deja la marca `docker-pending`. En el siguiente arranque, `docker-vm-update-docker.service` la instala antes de `sockets.target`: SSH y Docker se activan por socket, así que hasta que termina nadie puede estar usando Docker, y Windows, que espera al puerto 22, solo espera un poco más. Medido bajando Docker de 29.10.2 a 29.10.1 en VMs de prueba: 14,2 s hasta SSH frente a 9,2 s de un arranque normal en Ubuntu 24.04, y 14,0 s frente a 11,6 s en 26.04; los contenedores con reinicio automático arrancan una sola vez, ya con la versión nueva. Hicieron falta tres cosas para instalar tan pronto en el arranque:
  - Un `policy-rc.d` temporal, para que la instalación no intente arrancar servicios: Docker arranca después, en su orden normal.
  - Quitarle a apt todo lo que pasa por el bus del sistema (D-Bus): el aviso a PackageKit de `DPkg::Post-Invoke` y los bloqueos de apagado y de suspensión (`DPkg::Inhibit-Shutdown`, y `DPkg::Inhibit-Sleep` en apt 3). El bus espera a `basic.target`, que espera a este servicio, así que esas llamadas no terminaban nunca y el servicio agotaba su tiempo. Además se apunta `DBUS_SYSTEM_BUS_ADDRESS` a una dirección inexistente, para que una llamada nueva de una versión futura falle en el acto en vez de esperar.
  - Anunciar la VM a Windows desde el propio script, porque el servicio de anuncio también espera a `basic.target`.

  Hay un solo intento por descarga: si la instalación falla (probado vaciando la caché de paquetes: 12,5 s de arranque), Docker arranca con la versión que tenía y la siguiente pasada lo prepara de nuevo. El servicio tiene un límite de 75 s y un `ExecStopPost` que retira el `policy-rc.d` pase lo que pase; con la instalación colgada adrede, la VM quedó accesible a los 85 s, dentro de los 90 s que espera Windows. `docker-vm-update now` lo actualiza todo en el momento.
- **Este proyecto.** El archivo `VERSION` es lo que se compara: los releases de GitHub son solo para quien mira el repositorio, y `.github/workflows/release.yml` crea el de cada versión cuando `VERSION` cambia en `main`, con la sección de esa versión en `CHANGELOG.md` como notas. El panel lo lee de `raw.githubusercontent.com` como mucho una vez al día (guarda el resultado en `update-check.json`) y solo avisa. `update.ps1` hace `git merge --ff-only`, de modo que nunca pisa cambios locales, y cierra el proceso del panel sin pasar por su cierre normal para no apagar la VM. `config.json` guarda la versión que quedó instalada: si la instalación falla después de descargar, el código va por delante de lo instalado, y al repetir `update.ps1` se termina. Ahí se guarda también si el contexto de Docker debe quedar activo (`-NoActivateContext`), para que una actualización no lo cambie.
- **Archivos, paquetes y comandos de dentro de la VM.** cloud-init se ejecuta una sola vez, así que una versión nueva del proyecto no llegaba a una VM que ya existía: hasta la 2.1.0 ni siquiera sus archivos, y hasta la 2.2.0 tampoco sus paquetes ni sus comandos. `scripts/sync-vm.ps1` genera `user-data.yaml` para la VM instalada y envía por SSH `cloud-init/guest-sync.py`, con la plantilla ya generada dentro; el script, ejecutado como root en la VM, vuelve a escribir cada archivo de la sección `write_files` de la plantilla cuyo contenido o permisos difieran. Lee la plantilla en vez de mantener una segunda lista de archivos, así que un archivo añadido a la plantilla llega a las VMs existentes sin tocar nada más. Después ejecuta `systemctl daemon-reload`, arranca el servicio de preparación (más abajo), arranca el temporizador de actualización (reiniciándolo si cambió su archivo) y reinicia `dnsmasq` únicamente si cambió su configuración. Las decisiones:
  - **Cómo decide.** Con una firma: la versión del proyecto más un hash de exactamente lo que se escribiría (la plantilla ya generada) y del script que lo escribe, de modo que un cambio en cualquiera de los dos lo hace correr de nuevo. La firma se guarda en la VM (`/var/lib/docker-vm/files-signature`) y no en Windows, para que también se note una VM restaurada de una instantánea antigua de VMware: un registro en Windows seguiría diciendo «al día» de una VM cuyos archivos volvieron atrás en el tiempo. Compararla cuesta una conexión SSH corta que lee ese archivo. Va directa a la VM (`-F none`), sin la configuración SSH del usuario, que incluye la línea que enciende la VM: nada de este proceso puede encenderla ni depende de ella. Una VM recién creada aún no tiene firma; la primera ejecución no encuentra ningún archivo que cambiar ni nada que falte, y solo la anota.
  - **Por qué lo dispara el panel.** El panel es la pieza que vive mientras la VM está encendida. El comando que enciende la VM pertenece a alguna invocación de `docker`, y lo que arranque muere con ella (el motivo por el que el propio panel se lanza con una tarea programada, ver [El panel se abre sin quitar el foco](#el-panel-se-abre-sin-quitar-el-foco)). El panel ejecuta `sync-vm.ps1 -IfNeeded -Quiet` 8 s después de abrirse, lo que cubre cada encendido y también el momento en que `update.ps1` lo vuelve a abrir, que es cuando llega una versión nueva. Si falla (la VM aún arrancando, SSH sin responder todavía, la preparación fallando) lo reintenta cada 2 minutos, hasta cuatro intentos en total, cada uno con un límite de 10 minutos para que quepa descargar e instalar un paquete (si el límite se agota, el panel termina su proceso pero la instalación sigue dentro de la VM, ver más abajo); tras el cuarto espera a la próxima vez que se abra el panel. Lo que el panel lee es el código de salida del script (0 al día, 3 puesta al día, 2 la VM no está encendida, 1 error); un cambio o un fallo dejan una línea en `panel.log`.
  - **Por qué el script se envía cada vez.** No hay que instalar nada nuevo en la VM: solo necesita Python 3 y PyYAML, que cloud-init ya exige, así que las imágenes cloud de Ubuntu los traen. El script que se ejecuta es siempre el del proyecto instalado y, como la firma lo cubre, una corrección suya también llega a la VM. Y no hay una copia dentro de la VM que a su vez tuviera que ponerse al día. Va por la entrada estándar porque no cabe en una línea de comandos.
  - **Reemplazo atómico.** Cada archivo se escribe junto a su destino y se renombra encima: un programa que esté leyendo el antiguo (el actualizador puede estar corriendo) conserva el que abrió, y nadie ve medio archivo. Se comparan contenido y permisos, y los permisos se fijan en el archivo nuevo antes del renombrado.
  - **Un script idempotente, para el primer arranque y para las VMs ya creadas.** Antes de la 2.2.0 la plantilla tenía los paquetes en una lista `packages:` y el resto en `runcmd`: el repositorio de Docker, sus paquetes, los servicios. Volver a ejecutar `runcmd` en una VM existente se descartó: estaba escrito para ejecutarse una vez (reinstalaría Docker y repetiría sus reinicios). Así que esos mismos pasos son ahora un script que es a su vez un archivo de la plantilla, `/usr/local/sbin/docker-vm-setup`, escrito para ejecutarse cualquier número de veces: instala solo los paquetes de sus dos listas (`BASE` y `DOCKER`) que `dpkg-query` da por no instalados, descarga la clave de Docker solo si no está, escribe el repositorio solo si ningún archivo de `/etc/apt/sources.list.d/` apunta ya a `download.docker.com` (una actualización de versión de Ubuntu lo reescribe a su manera, y una segunda línea lo duplicaría) y habilita los servicios, algo inofensivo de repetir. En el primer arranque cloud-init solo ejecuta `systemctl start docker-vm-setup.service`; en una VM existente `guest-sync.py` escribe el script como cualquier otro archivo y arranca ese mismo servicio. Por eso un paquete o un comando añadido después llega a todas las VMs: se añade al script (a una lista, o como un paso nuevo que comprueba antes de actuar) y no hay que tocar nada más. Dos consecuencias. Se ejecuta siempre que la firma difiere, es decir, con cada versión nueva del proyecto y no solo cuando cambió el script; si no falta nada, solo comprueba y termina. Y solo añade: un paquete que una versión posterior deje de listar no se quita de las VMs ya creadas, lo que necesitaría un paso propio.
  - **Por qué corre como servicio.** `docker-vm-setup.service` es un `oneshot` que se arranca a demanda (no está habilitado) y tiene un límite de 30 minutos. Ejecutar el script directamente por la conexión SSH lo ataría a esa conexión, y una instalación de paquetes cortada a la mitad los deja a medio instalar: el panel termina su proceso a los 10 minutos y una conexión puede caerse. Como servicio termina aunque la sesión que lo pidió se acabe, y una segunda petición (el siguiente intento del panel, o un `sync-vm.ps1` a mano) espera a la ejecución en curso en vez de lanzar otra encima.
  - **Cómo se protege Docker.** Al empezar, el script anota si Docker está en marcha; si lo está, la VM está en uso y nada puede reiniciarlo. Los paquetes base no lo tocan. Si hay que instalar alguno de los paquetes propios de Docker (un complemento quitado a mano, o uno que añada una versión posterior), un `policy-rc.d` temporal que responde 101 impide que la instalación arranque o reinicie ningún servicio: el mismo recurso que usa la actualización de Docker en el arranque (solo esa parte, porque los ajustes para D-Bus son del arranque temprano). El archivo lleva la marca `docker-vm-setup`, se quita en cuanto termina la instalación, y una ejecución que encuentre uno dejado por otra interrumpida lo quita antes que nada. Cuando Docker no está en marcha (en el primer arranque, o en una VM donde se detuvo a mano) nadie lo está usando, así que el script sí lo arranca y reinicia `dnsmasq`, que escucha en el puente de Docker y por eso necesita el motor activo.
  - **Si falla.** Un paso que falla no detiene el script: sigue con el siguiente y termina con código de salida 1. Entonces el servicio acaba como fallido, `guest-sync.py` imprime `vdl-sync: error docker-vm-setup failed` y devuelve 1 antes de escribir la firma, `sync-vm.ps1` muestra el error y termina con 1, y el panel lo reintenta como se ha descrito. La firma anterior se quita en cuanto empieza una ejecución y la nueva es lo último que se escribe, así que una VM solo se marca como al día tras una ejecución completa (una ejecución que falla a medias no deja los archivos nuevos bajo la firma antigua, lo que además engañaría a la versión anterior del proyecto si se volviera a ella), y la comprobación vuelve a encontrar la diferencia en cada encendido, que es lo que mantiene el reintento. Los archivos ya escritos se quedan escritos y el siguiente intento los encuentra bien. El registro es `/var/log/docker-vm-setup.log`, en la VM (las líneas del propio script y la salida de apt).
  - **Lo que deja fuera a propósito.** No se reinicia Docker: cortaría los contenedores y construcciones en uso, el mismo motivo por el que el actualizador solo descarga la versión nueva de Docker mientras la VM está en uso. Y `/etc/docker/daemon.json` y `/etc/docker-vm-update.conf` se escriben solo si faltan, porque el usuario puede haberlos cambiado (réplicas de registro, el intervalo de actualización).
  - **VMs creadas por la 1.0.0.** La primera ejecución las pasa además a los nombres en inglés: detiene y deshabilita las unidades antiguas (`docker-vm-actualizar*`, `docker-vm-anunciar.service`), las quita junto con `/usr/local/sbin/docker-vm-actualizar` y `/etc/docker-vm-actualizar.conf`, y conserva lo que contenían: el intervalo (`DIAS` pasa a `DAYS`), la fecha de la última actualización del sistema (el archivo se renombra, lo que conserva su fecha de modificación, y esa es la que mira el actualizador), las marcas de una actualización de Docker retenida o ya descargada, y el registro de actualizaciones.

  Probado en VMs reales: una creada con la 2.1.1 recibió el script de preparación y lo ejecutó con Docker sin tocar; una versión posterior simulada que añadía un paquete que la imagen no trae (`figlet`) y un comando de una sola vez se aplicó a esa VM en unos 5 s sin reiniciar Docker; una versión con un paquete que no existe falló y dejó la VM sin firma, y la siguiente ejecución la reparó, también cuando era la versión que la VM tenía antes; un complemento de Docker quitado a mano se volvió a instalar con Docker en marcha y sin reiniciarlo; se creó una VM nueva con `create-vm.ps1` en Ubuntu 24.04 y 26.04 (47 y 52 s); y una creada con la 1.0.0 quedó en el estado actual con Docker y su contenedor sin tocar.
- **Subir de LTS.** `upgrade-ubuntu.ps1` se apoya en una instantánea de VMware tomada con la VM apagada. La actualización corre dentro de la VM como unidad transitoria de systemd (no depende de la conexión SSH, que puede caerse durante el proceso) y deja su código de salida en un archivo que el script consulta. Va en dos fases con un reinicio en medio (`dist-upgrade`, reinicio, `do-release-upgrade`), porque `do-release-upgrade` se niega a empezar con un reinicio pendiente. La vuelta a la instantánea está en un `finally`, así que también ocurre si se interrumpe con `Ctrl+C`; el `exit 1` de una ejecución fallida va también dentro de ese bloque, porque con `Ctrl+C` PowerShell ejecuta el `finally` y nada de lo que hay después (con el `exit` detrás del bloque, una actualización interrumpida terminaba con código 0; dentro, el código es 1 y la consola donde se tecleó el script sigue abierta, cosa que `$Host.SetShouldExit` cerraría); y el script no empieza si encuentra una instantánea de una migración anterior. Mientras dura existe la marca `upgrading.txt` con el identificador del proceso que migra; mientras ese proceso siga vivo, `docker-vm.ps1` se niega a encender la VM.

## Límites conocidos

- No hay carpetas de Windows montadas en la VM: `-v C:\...:/ruta` no funciona. `docker build` sí, porque envía el contexto al motor. Alternativas: `docker cp`, volúmenes con nombre.
- Los puertos publicados están en la IP de la VM (`host.docker.internal` si se ejecutó `hosts-docker.ps1`), no en `localhost`.
- Una sola VM por usuario: los nombres (alias, contexto, tarea) son fijos.
- Sin probar: un apagado real de Windows con la VM encendida (solo los avisos simulados); ventana del panel maximizada o acoplada; la descarga de la imagen de Ubuntu hecha por el propio instalador (en las pruebas la imagen ya estaba descargada y solo se verificó su SHA-256).
