# VirtualDockerLab

Docker Engine en Windows dentro de una VM de VMware Workstation que se enciende sola cuando la necesitas. Sin Docker Desktop, sin WSL2 y sin Hyper-V.

[English](README.md)

![El panel de VirtualDockerLab](docs/img/panel-menu.es.png)

Dentro de Windows las piezas se llaman `docker-vm`: la VM, el alias SSH, el contexto de Docker y el panel.

## Para qué sirve

Docker Desktop necesita el hipervisor de Windows (WSL2 o Hyper-V). Con el hipervisor cargado, todo Windows corre virtualizado, se use Docker o no: cuesta rendimiento en juegos y choca con otros programas de virtualización. Este proyecto pone el motor de Docker en una VM de VMware que solo está encendida mientras la usas.

- **Los comandos de siempre.** `docker`, `docker compose` y `docker buildx` desde cualquier terminal de Windows.
- **A demanda.** La VM se enciende con el primer comando `docker` (unos 15 s en el equipo donde se probó) y no arranca con Windows. Apagada no usa procesador ni memoria; solo ocupa su disco.
- **Siempre sabes si está encendida.** Al encenderse aparece un panel minimizado en la barra de tareas. Cerrarlo apaga la VM.
- **No interrumpe.** El panel se abre minimizado y sin quitar el foco. Medido con un juego en primer plano: ningún cambio de foco.
- **`host.docker.internal`** funciona dentro de los contenedores y, opcionalmente, desde Windows.
- **Automatizado.** Un script crea la VM desde la imagen oficial de Ubuntu LTS (la más reciente con soporte) y la deja configurada sola en su primer arranque (cloud-init).
- **Se mantiene sola.** La VM actualiza su sistema y Docker una vez por semana, el panel avisa cuando hay una versión nueva de este proyecto, y hay un script para subir la VM a la siguiente LTS de Ubuntu con vuelta atrás.

## Requisitos

- Windows 11 de 64 bits. En Windows 10 debería funcionar, pero no se ha probado.
- [VMware Workstation Pro](https://www.vmware.com/products/desktop-hypervisor/workstation-and-fusion). Es gratuito, también para uso comercial; la descarga pide una cuenta de Broadcom. Probado con la versión 26.
- La red NAT de VMware (VMnet8) con su adaptador en Windows, que es como queda al instalar VMware. Si lo quitaste, el instalador te dice cómo recuperarlo.
- SDK de .NET 10, para compilar el panel: `winget install Microsoft.DotNet.SDK.10`
- Git, para clonar el repositorio: `winget install Git.Git`
- Cliente OpenSSH y `curl`, que vienen con Windows 10 y 11.
- El cliente de Docker (`docker.exe`). Si no lo tienes, el instalador lo pone por ti con `-InstallClient`.

Para instalar no hace falta ser administrador. Solo lo piden dos pasos opcionales: usar `host.docker.internal` desde Windows y recrear el adaptador VMnet8 si lo habías quitado.

La VM usa por defecto 4 procesadores, 8 GB de memoria mientras está encendida y hasta 60 GB de disco. El equipo necesita la virtualización activada en la BIOS e internet durante la instalación.

Para que tenga sentido, el hipervisor de Windows no debe estar cargado. Se comprueba con `(Get-CimInstance Win32_ComputerSystem).HypervisorPresent`, que debe dar `False`. Si da `True` (Hyper-V, WSL2, aislamiento del núcleo), VMware funciona igual, pero se pierde la ventaja de este proyecto.

## Instalación

```powershell
git clone https://github.com/Giaanc/VirtualDockerLab.git
cd VirtualDockerLab
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Si no tienes el cliente de Docker, añade `-InstallClient`: instala con winget `docker`, `buildx` y `compose` solo para tu usuario, sin Docker Desktop.

El instalador compila el panel en tu equipo (el repositorio no trae ejecutables), descarga la imagen de Ubuntu (entre 550 y 800 MB), crea la VM, espera a que se instale Docker dentro y conecta Windows con ella. Con la imagen ya descargada tardó unos 5 minutos en el equipo de pruebas. Al final ejecuta `docker version` como prueba: si responde con la versión del motor y aparece el panel «docker-vm» en la barra de tareas, quedó instalado.

Qué cambia en tu equipo: crea la VM, una clave SSH propia (`~\.ssh\docker-vm_ed25519`), un bloque marcado al principio de `~\.ssh\config` (deja copia en `config.docker-vm.bak`), el contexto de Docker `docker-vm`, que pasa a ser el activo, una tarea programada de tu usuario y la carpeta `%LOCALAPPDATA%\docker-vm`. Todo se quita con `uninstall.ps1`.

| Parámetro | Por defecto | Qué hace |
|---|---|---|
| `-VmFolder` | `Virtual Machines`, en tu carpeta de usuario | Carpeta donde se crea la VM (queda en `<carpeta>\docker-vm\`). Que no sea una carpeta sincronizada con OneDrive |
| `-Cpus` | `4` | Procesadores de la VM |
| `-MemoryMb` | `8192` | Memoria de la VM |
| `-DiskGb` | `60` | Tamaño máximo del disco (crece según el uso) |
| `-Ip` | la `.10` de la red NAT | IP fija de la VM |
| `-Ubuntu` | la LTS más reciente | Versión LTS de Ubuntu para la VM, por ejemplo `24.04` |
| `-ExistingVmx` | | Conecta Windows con una VM ya creada por este instalador, sin crear otra |
| `-InstallClient` | | Instala con winget el cliente de Docker (CLI, buildx, compose), sin Docker Desktop |
| `-Shortcuts` | | Crea «Docker VM - Start / Stop / Status» en el escritorio |
| `-NoActivateContext` | | Crea el contexto `docker-vm` pero no lo deja activo. Omite también la prueba final. Se recuerda al reinstalar y al actualizar; `-ActivateContext` lo deshace |
| `-NoUpdateCheck` | | El panel no mira en internet si hay una versión nueva de este proyecto |
| `-Language` | inglés | Idioma del panel y de los scripts, por ejemplo `es`. Se recuerda al reinstalar y al actualizar; también se cambia desde el panel con `F2` (ver [Idiomas](#idiomas)) |
| `-SkipTest` | | Omite la prueba final, que enciende la VM y deja el panel abierto |

Se puede volver a ejecutar, por ejemplo después de un `git pull` o de mover la carpeta del repositorio (que es la instalación): con el panel cerrado, `install.ps1` a secas reutiliza la VM que ya está instalada y solo rehace la parte de Windows. Si un intento anterior falló a medias y dejó la carpeta de la VM, bórrala antes de repetir. Los cambios en lo que `cloud-init\user-data.yaml` prepara dentro de la VM (archivos, paquetes y comandos) llegan también a una VM que ya existe, a través del panel (ver [Mantener actualizada una VM que ya existe](#mantener-actualizada-una-vm-que-ya-existe)); Docker no se reinicia y dos archivos no se sobrescriben nunca.

## Uso

```powershell
docker run --rm hello-world
docker compose up -d
```

Si tienes otro motor de Docker, se alterna con `docker context use default` y `docker context use docker-vm`.

### Puertos

Los puertos que publican los contenedores están en la IP de la VM, no en `localhost`. Para usar el nombre `host.docker.internal` desde Windows, ejecuta una vez, como administrador, este script, que añade `host.docker.internal` y `gateway.docker.internal` al archivo `hosts` de Windows:

```powershell
# en PowerShell como administrador, desde la carpeta del repositorio
powershell -ExecutionPolicy Bypass -File .\scripts\hosts-docker.ps1
```

Después, `docker run -p 8080:80 nginx` queda en `http://host.docker.internal:8080`. Sin ese paso se usa la IP de la VM, que muestra `scripts\docker-vm.ps1 status`.

### El panel

Se abre minimizado al encenderse la VM. El icono lleva un punto de estado: verde encendida, ámbar apagando, gris apagada.

| Tecla | Acción |
|---|---|
| `↑` `↓` (`RePág` `AvPág`, `Inicio`, `Fin`) | Elegir contenedor |
| `Enter` (o `L`, `→`) | Log del contenedor: se abre con las últimas 500 líneas y sigue en vivo. `↑` `↓` `RePág` `AvPág` desplazan; al subir hasta la primera línea cargada, o con `Inicio`, se carga todo lo que el contenedor escribió antes, hasta 200 000 líneas (si el log es más largo lo dice, y `docker logs` da el resto). `Fin` vuelve al final en vivo |
| `P` | Procesos (solo contenedores en marcha) |
| `R` | Consumo de procesador, memoria, red y disco (solo contenedores en marcha) |
| `D` | Detalles (sin variables de entorno) |
| `A` | Actualizar la lista. Dentro de procesos, consumo y detalles actualizan `Enter` o `A` |
| `F1` | Acerca de: el proyecto, quién lo hace y enlaces. Ahí, `1` a `4` abren en el navegador el sitio web del autor, su perfil de GitHub, su página de Ko-fi y la página del proyecto, y `Esc` vuelve |
| `F2` | Idioma: la lista de idiomas disponibles, cada uno con su propio nombre. `↑` `↓` eligen, `Enter` aplica, `Esc` vuelve (ver [Idiomas](#idiomas)) |
| `Esc` (o `Q`, `Retroceso`, `←`) | Volver al menú |
| `Ctrl+C` | En el menú: apagar la VM; si hay contenedores en marcha pregunta antes (`S` o `Y` sí, `N` no). En las demás vistas: volver |
| Cerrar la ventana | Apagar la VM sin preguntar |

`F1` y `F2` aparecen en una segunda línea al pie del menú principal.

Si el contenedor se elimina mientras miras su log, las líneas ya cargadas se quedan en pantalla.

La ventana recuerda su posición, su tamaño y su monitor. Para usar iconos propios, deja tres archivos `docker-vm-running.ico`, `docker-vm-stopping.ico` y `docker-vm-stopped.ico` en `%LOCALAPPDATA%\docker-vm\icons\`.

![Log en vivo de un contenedor](docs/img/panel-log.es.png)

### A mano

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\docker-vm.ps1 status    # o start / stop
```

## Idiomas

El panel y los scripts están disponibles en inglés, español, portugués, francés y alemán. El inglés es el idioma por defecto, sea cual sea el idioma de Windows.

Para cambiarlo, pulsa `F2` en el menú principal del panel: abre la lista de idiomas disponibles, cada uno con su propio nombre. `↑` `↓` eligen, `Enter` aplica y `Esc` vuelve. El cambio se aplica al instante y se recuerda (se guarda como `"language"` en `%LOCALAPPDATA%\docker-vm\config.json`); los scripts usan también ese idioma. Al instalar, `install.ps1 -Language es` hace lo mismo, y se recuerda al reinstalar y al actualizar, como las demás opciones. La variable de entorno `VDL_LANG` (por ejemplo `es`) fuerza un idioma en una sesión de consola o en un solo comando, y tiene prioridad sobre el idioma guardado.

Para añadir un idioma, copia `lang\es.json` a `lang\<código>.json` y traduce los valores; las claves son los textos en inglés y no deben cambiarse. Si falta una entrada, se muestra el texto en inglés. El idioma nuevo aparece solo en la lista del panel. El chino, el japonés y el coreano todavía no se ofrecen porque la fuente de la consola del panel no tiene glifos para ellos.

## Mantenimiento

### Actualizaciones de este proyecto

Como mucho una vez al día, el panel lee el archivo `VERSION` publicado en GitHub (una petición a `raw.githubusercontent.com`, sin enviar ningún dato) y lo compara con el instalado. Si hay una versión nueva lo indica arriba y aparece la tecla `U`, que abre la actualización. También se puede lanzar a mano:

```powershell
powershell -ExecutionPolicy Bypass -File .\update.ps1             # enseña los cambios y pregunta
powershell -ExecutionPolicy Bypass -File .\update.ps1 -CheckOnly  # solo dice si hay versión nueva
```

Nunca se actualiza sin que lo aceptes. Al aceptar hace `git pull` (solo si no has modificado archivos del repositorio), recompila, reinstala y vuelve a abrir el panel, sin apagar la VM. El panel reabierto pone entonces al día la VM si la versión nueva cambió lo que hay dentro de ella: archivos, paquetes o comandos (ver [Mantener actualizada una VM que ya existe](#mantener-actualizada-una-vm-que-ya-existe)). Si la instalación falla a medias, basta con volver a ejecutar `update.ps1` para terminarla. Para que el panel no mire: `install.ps1 -NoUpdateCheck`, o `"checkForUpdates": false` en `%LOCALAPPDATA%\docker-vm\config.json`.

### Actualizaciones del sistema de la VM

Tres minutos después de encenderse, y como mucho una vez cada 7 días, la VM ejecuta `apt-get update` y `upgrade`. Docker también se actualiza solo, pero nunca con la VM en uso, porque actualizarlo reinicia el motor y cortaría lo que estuvieras haciendo: esa pasada solo descarga su versión nueva, que se instala en el siguiente encendido de la VM, antes de que Docker arranque (ese encendido tarda unos segundos más). Si apagas la VM a mitad de una pasada, el apagado espera hasta 2 minutos a que termine. El intervalo está en `/etc/docker-vm-update.conf` dentro de la VM (`DAYS=0` lo desactiva) y el registro en `/var/log/docker-vm-update.log`. Para actualizarlo todo en el momento, sin esperar al siguiente encendido (reinicia el motor y sus contenedores): `ssh docker-vm sudo /usr/local/sbin/docker-vm-update now`.

### Mantener actualizada una VM que ya existe

cloud-init configura la VM una sola vez, en su primer arranque, así que lo que este proyecto guarda dentro de ella se quedaría como estaba cuando se creó: sus archivos (las unidades de systemd, el actualizador `/usr/local/sbin/docker-vm-update` y la configuración de `dnsmasq`), los paquetes y los comandos que los instalan. Para evitarlo, el panel ejecuta por su cuenta `scripts\sync-vm.ps1 -IfNeeded -Quiet` unos 8 segundos después de abrirse: cada vez que se enciende la VM, y también cuando `update.ps1` vuelve a abrir el panel. Compara una firma guardada dentro de la VM (`/var/lib/docker-vm/files-signature`) con la de la versión instalada; si coinciden, ahí termina todo (una conexión SSH corta, en segundo plano). Si no, hace dos cosas, ambas desde la misma plantilla que usa una VM nueva (`cloud-init\user-data.yaml`): vuelve a escribir cada archivo cuyo contenido o permisos difieran y ejecuta el script de preparación `/usr/local/sbin/docker-vm-setup`, que es uno de esos archivos. Entonces el panel muestra un aviso breve y escribe una línea en `panel.log`.

El script de preparación instala los paquetes base (`ca-certificates`, `curl`, `dnsmasq`, `netcat-openbsd`), configura el repositorio apt de Docker, instala los paquetes de Docker (`docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`, `docker-compose-plugin`) y habilita los servicios. Una VM nueva lo ejecuta en su primer arranque y una ya creada lo ejecuta desde aquí, así que hay una sola fuente: un paquete o un comando que una versión posterior añada al script llega a todas las VMs. Cada paso comprueba antes de actuar (instala solo lo que falta, y escribe el repositorio solo si ningún archivo apunta ya a él), de modo que se puede ejecutar cualquier número de veces. Para añadir un paquete o un comando se edita el script dentro de `cloud-init\user-data.yaml`: la lista `BASE` o `DOCKER`, o un paso nuevo que compruebe antes de actuar. Solo añade: un paquete que una versión posterior deje de listar no se quita de las VMs ya creadas.

Lo que no toca: Docker no se reinicia, así que los contenedores en marcha siguen en marcha, incluso cuando hay que instalar alguno de los paquetes de Docker (durante esa instalación no se arranca ni se reinicia ningún servicio); y `/etc/docker/daemon.json` y `/etc/docker-vm-update.conf`, que puedes haber editado, nunca se sobrescriben (solo se escriben si faltan). `dnsmasq` se reinicia únicamente si cambió su configuración, o si Docker no estaba en marcha (el script de preparación arranca entonces Docker y reinicia `dnsmasq`, como en un primer arranque).

Si la preparación falla (un paquete que no se puede descargar, por ejemplo), `sync-vm.ps1` muestra el error y termina con código 1, la VM no se marca como al día y el panel lo reintenta: unas cuantas veces, con dos minutos entre intentos, y después cada vez que se abre. Una VM que todavía está arrancando se reintenta igual. El panel espera hasta 10 minutos a que termine todo, porque descargar un paquete puede tardar; si no basta, la instalación sigue dentro de la VM y el siguiente intento la encuentra hecha. El registro de la preparación es `/var/log/docker-vm-setup.log`, dentro de la VM.

Una VM creada por la versión 1.0.0 pasa además, la primera vez, a los nombres en inglés: se quitan sus unidades y archivos antiguos (`docker-vm-actualizar*`, `docker-vm-anunciar.service`) y se conserva lo que contenían (el intervalo de actualización, la fecha de la última actualización del sistema, una actualización de Docker ya descargada y el registro de actualizaciones).

A mano, algo que casi nunca hace falta, con la VM encendida (dice qué escribió y qué quitó; si hay que instalar paquetes, tarda lo que tarde la instalación):

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\sync-vm.ps1
```

`-IfNeeded` no hace nada si la VM ya está al día, `-Quiet` imprime una sola línea pensada para programas, y `-Vmx` y `-Ip` la dirigen a una VM distinta de la instalada. Códigos de salida: 0 ya estaba al día, 3 se acaba de poner al día, 2 la VM no está encendida, 1 error (también si falló la preparación). Dentro de la VM hace falta Python 3 con PyYAML, que las imágenes cloud de Ubuntu ya traen porque cloud-init lo necesita.

### Pasar a una versión LTS más nueva de Ubuntu

El instalador elige la LTS más reciente al crear la VM. Una VM ya creada se queda en la suya, que tiene años de soporte, hasta que decidas subirla:

```powershell
powershell -ExecutionPolicy Bypass -File .\upgrade-ubuntu.ps1 -CheckOnly   # dice si hay una LTS más nueva
powershell -ExecutionPolicy Bypass -File .\upgrade-ubuntu.ps1              # migra, con vuelta atrás
```

Antes de tocar nada toma una instantánea de VMware. Después actualiza Ubuntu, reinicia y comprueba que Docker funciona y que siguen todas las imágenes, contenedores y volúmenes. Si algo falla, o si interrumpes el script con `Ctrl+C`, vuelve a la instantánea y la VM queda como estaba. Mientras dura, los comandos `docker` no encienden la VM. Si sale bien, la instantánea se conserva hasta que la borres con `upgrade-ubuntu.ps1 -DeleteSnapshot`; para borrarla la VM tiene que estar apagada, así que si está encendida el script pregunta antes de apagarla (`-Yes` evita la pregunta). Tarda entre 15 y 45 minutos.

## Límites

- **No se pueden montar carpetas de Windows** (`-v C:\proyecto:/app`). `docker build` funciona, porque envía el contexto al motor. Para lo demás: `docker cp` o volúmenes con nombre.
- Los puertos no están en `localhost`, y solo se alcanzan desde este equipo, no desde la red local.
- Solo contenedores Linux de 64 bits (amd64), sin acceso a la tarjeta gráfica.
- Una sola VM por usuario.
- No se apaga sola: sigue encendida hasta que cierras el panel. Cualquier programa que ejecute `docker` (también las extensiones de un editor) la enciende.
- Supone que la red NAT de VMware es un /24 con Windows en la `.1`, que es como viene. Sin soporte para proxy.
- Probado en un solo equipo: Windows 11 y VMware Workstation 26, con Ubuntu 24.04 y 26.04.
- Al apagar o reiniciar Windows con la VM encendida, el panel pide el apagado ordenado de la VM y hace esperar a Windows hasta que se apaga (uno o dos segundos normalmente). Si cancelas el apagado de Windows, la VM sigue encendida. Probado enviándole los avisos de fin de sesión, no con un apagado real de Windows.
- Si la red de la VM se corta estando encendida (por ejemplo al conectar una VPN), Windows puede tardar cerca de un minuto en volver a alcanzarla.

## Cómo funciona

`docker` habla con la VM por SSH (contexto `docker-vm` → `ssh://docker-vm`). Antes de cada conexión, SSH ejecuta un script que enciende la VM si está apagada. El panel se lanza con una tarea programada para que no dependa del proceso que la encendió, y es el panel quien pone al día lo que hay dentro de la VM después de cada encendido (ver [Mantener actualizada una VM que ya existe](#mantener-actualizada-una-vm-que-ya-existe)).

Los detalles, y lo que hubo que medir para que el panel no robe el foco y el arranque no tarde un minuto, están en las [notas técnicas](docs/technical-notes.es.md).

## Seguridad

- **Exposición.** La VM está en la red NAT de VMware (VMnet8). Al motor de Docker solo se llega por SSH, y SSH solo acepta la clave que crea el instalador (sin contraseñas). Los puertos que publican los contenedores se alcanzan desde Windows y desde otras VMs de VMnet8, no desde tu red local, salvo que añadas un reenvío de puertos en el editor de redes de VMware.
- **La clave SSH no tiene contraseña** (`~\.ssh\docker-vm_ed25519`), para que `docker` funcione sin preguntar. Cualquier programa que corra con tu usuario puede usarla para ser administrador dentro de la VM (el usuario `dvm` está en el grupo `docker` y tiene `sudo` sin contraseña), que es lo que ya implica tener acceso a `docker`. No da acceso a los archivos de Windows.
- **Qué se ejecuta en Windows.** El instalador añade un bloque marcado al principio de `~\.ssh\config` (la versión anterior queda en `config.docker-vm.bak`); su línea `Match … exec` ejecuta `bin\check-running.exe` antes de cada conexión (compilado en tu equipo; llama a `scripts\docker-vm.ps1` salvo que la VM ya esté encendida), y una tarea programada abre el panel desde esta carpeta; el panel, a su vez, envía `cloud-init\guest-sync.py` a la VM por SSH y lo ejecuta allí como administrador: escribe los archivos de la plantilla y arranca el script de preparación, que instala paquetes (ver [Mantener actualizada una VM que ya existe](#mantener-actualizada-una-vm-que-ya-existe)). Ten la carpeta donde solo tu usuario pueda escribir (dentro de tu perfil, no en `C:\docker-vm`).
- **Descargas.** La imagen de Ubuntu se comprueba contra el `SHA256SUMS` del mismo servidor, por HTTPS y sin verificar su firma GPG; con `-Ova` no se comprueba. Docker sale del repositorio apt de Docker, y `-InstallClient` instala los paquetes de Docker de winget. La VM actualiza su sistema y Docker por su cuenta (ver [Mantenimiento](#actualizaciones-del-sistema-de-la-vm)).
- `hosts-docker.ps1` es opcional y pide administrador; solo cambia las líneas de `host.docker.internal` y `gateway.docker.internal`. `uninstall.ps1 -DeleteVm` borra la VM para siempre, con sus imágenes, contenedores y volúmenes; solo lo hace sin preguntar con una VM creada por el instalador (ver [Desinstalar](#desinstalar)).

## Solución de problemas

- **`docker` responde `unknown command` con `compose` o `buildx`.** Al cliente le falta saber dónde están esos complementos: ejecuta `scripts\install-docker-client.ps1`.
- **`docker` falla al momento con una línea que empieza por `docker-vm:`.** El script que enciende la VM no pudo hacerlo o decidió no hacerlo (falta VMware o el `.vmx`, Windows está cerrando la sesión, hay una migración de Ubuntu en marcha). La línea dice cuál es el caso.
- **`docker` no conecta.** Prueba `ssh docker-vm true`. Si falla, mira `scripts\docker-vm.ps1 status` y que exista `%LOCALAPPDATA%\docker-vm\config.json`; volver a ejecutar `install.ps1 -ExistingVmx <ruta del .vmx>` lo rehace.
- **El primer `docker` tarda más de un minuto.** Pasa en VMs creadas antes de que existiera el servicio de anuncio; está explicado en las [notas técnicas](docs/technical-notes.es.md#la-espera-de-un-minuto-al-arrancar-arp).
- **El panel no aparece.** Comprueba que existe la tarea programada «docker-vm - panel» y mira `%LOCALAPPDATA%\docker-vm\panel.log`.
- **«No existe el adaptador VMware Network Adapter VMnet8».** En PowerShell como administrador: `& 'C:\Program Files\VMware\VMware Workstation\vnetlib.exe' -- add adapter vmnet8`.
- **La instalación se detuvo esperando a la VM.** La VM queda encendida para poder revisarla; el mensaje de error trae el comando para ver el registro de cloud-init. Para empezar de nuevo, apágala, borra su carpeta y repite.

## Pruebas

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\all.ps1
```

Cubren lo que modifica archivos tuyos (`~\.ssh\config`, `~\.docker\config.json` y el archivo `hosts`) y la comprobación que corre antes de cada comando `docker`, y trabajan solo con archivos temporales. Pasan en Windows PowerShell 5.1 y en PowerShell 7.

## Desinstalar

```powershell
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
```

Pregunta si quieres borrar también la VM; por defecto la conserva, y para borrarla hay que escribir `BORRAR`. Para no tener que contestar: `-KeepVm` o `-DeleteVm`. `-DeleteVm` borra sin preguntar solo una VM creada por el instalador, que reconoce por el archivo `created-by-docker-vm.txt` que deja en la carpeta de la VM: una VM sin ese archivo (por ejemplo, una hecha de otra forma y conectada con `-ExistingVmx`) hay que confirmarla igualmente escribiendo `BORRAR`, y en una sesión que no puede preguntar (`-NonInteractive`) se conserva. Una VM cuyo `.vmx` no se encuentra no se borra nunca. Con `-DeleteKey` borra la clave SSH aunque se conserve la VM (que entonces queda inaccesible; pide confirmación).

Apaga la VM si está encendida y quita la tarea programada, el aspecto de la consola, el bloque de `~\.ssh\config`, el contexto de Docker (queda activo `default`), los accesos directos y los archivos propios de `%LOCALAPPDATA%\docker-vm`. Si se borra la VM, se borra también su clave SSH. No toca la carpeta del repositorio (incluida `downloads\`, con la imagen de Ubuntu) ni las líneas del archivo `hosts`, que hay que quitar a mano como administrador si usaste `hosts-docker.ps1`.

## Alternativas

No encontré otro proyecto mantenido que combine VMware Workstation en Windows, contexto SSH de Docker, encendido a demanda y un panel de estado. Lo más cercano, a diciembre de 2026:

- **[Docker Desktop](https://www.docker.com/products/docker-desktop/), [Rancher Desktop](https://github.com/rancher-sandbox/rancher-desktop) y [Podman Desktop](https://github.com/podman-desktop/podman-desktop).** Mantenidos y mucho más completos, pero en Windows necesitan WSL2 o Hyper-V.
- **[docker-machine-vmwareworkstation](https://github.com/pecigonzalo/docker-machine-vmwareworkstation).** Controlador de docker-machine para VMware Workstation en Windows, con cambios recientes. Sigue el flujo de docker-machine (`docker-machine env`) y usa por defecto la imagen boot2docker, que está archivada.
- **[Vagrant](https://github.com/hashicorp/vagrant) con [vagrant-vmware-desktop](https://github.com/hashicorp/vagrant-vmware-desktop).** Mantenido. Sirve para montar una VM equivalente a mano, sin encendido a demanda ni panel.
- **[minikube](https://minikube.sigs.k8s.io/docs/drivers/)** lista un controlador para VMware Workstation en Windows, pensado para Kubernetes.
- **[Lima](https://github.com/lima-vm/lima), [Colima](https://github.com/abiosoft/colima) y [Multipass](https://github.com/canonical/multipass)** no usan VMware Workstation en Windows.

## Acerca de

VirtualDockerLab lo hace Giaanc.

> ¡Llevo más de 9 años dedicándome a la ingeniería de software y me apasiona programar y tomar café o té mientras resuelvo los problemas del mundo!

- Web: https://giaanc.cl/
- GitHub: https://github.com/Giaanc
- Ko-fi, para quien quiera apoyar el proyecto: https://ko-fi.com/giaanc
- Contacto: contacto@giaanc.cl

## Licencia

[MIT](LICENSE).

Docker y el logotipo de Docker son marcas comerciales o marcas registradas de Docker, Inc. en Estados Unidos y otros países. VMware es una marca de Broadcom. Este proyecto es independiente: no está afiliado, patrocinado ni respaldado por Docker, Inc. ni por Broadcom, y los nombres se usan solo para indicar con qué funciona.
