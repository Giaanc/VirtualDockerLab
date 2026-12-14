# Cambios de vmdock

## 1.0.0

Primera versión publicada.

- Instalador (`instalar.ps1`): crea la VM desde la imagen cloud de la LTS de Ubuntu más reciente, instala Docker Engine con cloud-init y conecta Windows (alias SSH, contexto de Docker, panel).
- Encendido a demanda con el primer comando `docker`; el panel se abre minimizado y sin quitar el foco, y cerrarlo apaga la VM.
- Panel: contenedores, actividad, log en vivo, procesos, consumo y detalles; recuerda posición y monitor; apagado ordenado también al cerrar sesión o apagar Windows.
- Mantenimiento: actualización semanal del sistema de la VM y de Docker (este último se instala en el siguiente encendido, antes de arrancar), aviso de versión nueva del proyecto (`actualizar.ps1`) y migración a la siguiente LTS de Ubuntu con instantánea (`migrar-ubuntu.ps1`).
- Desinstalador que pregunta si se borra la VM.
