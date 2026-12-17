# FlatOS (resumido con IA, ignore esto si usted quiere)

**FlatOS** es una distribución Linux ultraligera basada en **Debian 13 Trixie (`glibc` + `systemd` + `apt`)** con **Kernel Linux 7.3.8** para arquitecturas **32 bits (`x86` / `i386`)** y **64 bits (`x86_64` / `amd64`)**, diseñada para arrancar rápido, ocupar **menos de 1 GB** en un **único SquashFS** y ejecutar **AppImages** y aplicaciones Linux sin fricción.

Se compila desde un script todo-en-uno (`flatos-todo-en-uno.sh` / `build-flatos.sh`) o en 3 pasos, tanto en **Linux Mint / Ubuntu / Debian** como en **Puppy Linux** (ejecución directa como `root` en `puppy/`), generando imágenes ISO híbridas (**BIOS + UEFI**) en `out/`.

---

## Tabla de contenidos

1. [Arquitectura y Sistema Base](#1-arquitectura-y-sistema-base)
2. [Arranque, Bootsplash y Modos GRUB](#2-arranque-bootsplash-y-modos-grub)
3. [Escritorio, Panel Tint2, Conky y Atajos](#3-escritorio-panel-tint2-conky-y-atajos)
4. [Idiomas (10) y Temas (100) + Editor de Colores](#4-idiomas-10-y-temas-100--editor-de-colores)
5. [Hardware: Audio ALSA, Bluetooth, Brillo, WiFi y Touchpad](#5-hardware-audio-alsa-bluetooth-brillo-wifi-y-touchpad)
6. [Herramientas y Utilidades Integradas](#6-herramientas-y-utilidades-integradas)
7. [Instalación en Disco y Persistencia estilo Puppy Linux](#7-instalación-en-disco-y-persistencia-estilo-puppy-linux)
8. [Credenciales por Defecto](#8-credenciales-por-defecto)
9. [Cómo Compilar las ISOs](#9-cómo-compilar-las-isos)
10. [Estructura del Repositorio](#10-estructura-del-repositorio)

---

## 1. Arquitectura y Sistema Base

- **Base Debian 13 Trixie (`glibc` real + `apt` + `systemd`):** compatibilidad binaria real con paquetes `.deb`, librerías GTK3, NSS, ALSA/Pulse y aplicaciones modernas, optimizada eliminando manuales, cachés, GTK4/libadwaita y `nouveau` para mantener el sistema compacto (~300–400 MB en SquashFS).
- **Kernel Linux 7.3.8 (32 y 64 bits):** compilado desde fuente para `x86` y `x86_64` (con opción `--prebuilt-kernel` para kernel Debian o `--fast-kernel` para compilación rápida en máquinas virtuales).
- **Sistemas de archivos integrados:** `ext2`, `ext3`, `ext4`, `vfat` (FAT32), `exfat`, `ntfs3`, `btrfs`, `xfs`, `f2fs`, `iso9660`, `udf`, `squashfs` (`xz`, `zstd`, `lz4`, `lzo`, `zlib`), `overlayfs` y `fuse`/`fuse3`.
- **Soporte de almacenamiento y arranque:** USB (`xhci`/`ehci`/`ohci`/`uhci`, `uas`), SATA/AHCI/PATA, NVMe, lectores SD/MMC, discos virtuales (`virtio`, VMware, VirtualBox) y arranque directo desde archivo ISO (Ventoy / loopback con `flatos_iso=`).
- **Memoria ZRAM por defecto (`flatos-zram-start` / `flatos-zram-gui`):** activada al **100% de la RAM física** con compresión `zstd` (respaldo `lz4`), configurable desde GUI al **50%**, **100%** o **200%**.
- **Sesión no-root automática:** auto-login directo como usuario `flatos` (con permisos `sudo` sin contraseña y grupos `audio`, `video`, `bluetooth`, `plugdev`, `netdev`, `input`, `render`, `disk`), permitiendo ejecutar navegadores Chromium/Electron con sandbox nativo.

---

## 2. Arranque, Bootsplash y Modos GRUB

- **Arranque silencioso con barra de porcentaje (`flatos-bootsplash`):** oculta los mensajes de log de kernel/udev/systemd (`quiet loglevel=0 systemd.show_status=false`) y muestra una barra de progreso porcentual centrada desde el `initramfs` (5%–55%) y `systemd` (58%–100%) hasta abrir el escritorio gráfico.
- **Modos GRUB en Live ISO:**
  - `FlatOS (<arch>) - Kernel <ver>` *(arranque silencioso estándar)*
  - `FlatOS (<arch>) - Safe Graphics (nomodeset)` *(compatibilidad gráfica segura)*
  - `FlatOS (<arch>) - Diagnostic Mode` *(muestra logs completos del arranque)*
- **Modos GRUB cuando está instalado en disco (Frugal SquashFS Único):**
  - `FlatOS (From Disk - Direct SquashFS)` *(por defecto: monta el SquashFS directamente desde disco sin copiarlo a RAM, minimizando consumo de memoria)*
  - `FlatOS (Copy to RAM - Fast Mode)` *(parámetro `flatos_toram=1`: copia `filesystem.squashfs` completo a RAM para respuesta instantánea)*
  - `FlatOS (Safe Graphics - nomodeset)` y `FlatOS (Diagnostic Mode)`
  - Detección automática de `Windows Boot Manager` (UEFI) para arranque dual.

---

## 3. Escritorio, Panel Tint2, Conky y Atajos

- **Gestor de ventanas Fluxbox optimizado:**
  - Arranca limpio en el escritorio (sin abrir terminal automáticamente).
  - Menú contextual en escritorio deshabilitado (clic derecho/central no abre menús en el fondo; el menú principal se abre desde el botón **FlatOS** de la barra o por teclado).
  - **Ordenador seguro de ventanas (`flatos-arrange`):** distribuye las ventanas abiertas en mosaico respetando automáticamente la geometría de `tint2` y `conky` sin mover ni desconfigurar la barra.
- **Barra de tareas unificada Tint2:**
  - Posición configurable únicamente **Arriba (`top`)** o **Abajo (`bottom`)** desde *System Settings* y altura configurable (`38`/`42`/`48` px).
  - Incluye: botón **FlatOS**, lanzadores rápidos SVG (`Terminal`, `Files`, `WiFi`, `Bluetooth`, `Volume`, `Brightness`, `Capture`, `AppStore`, `Conky`, `Themes`, `Settings`, `Save`), lista de ventanas abiertas, indicadores en vivo (`CAP`, `Bri`, `Vol`, `BT`, `WiFi`, `Batería`), bandeja del sistema (`systray`) y reloj clicable (`24h` / `12h`).
- **Monitor de escritorio Conky (`flatos-conky-gui` / `flatos-conky-apply`):**
  - Telemetría en tiempo real sin solapamientos ni duplicados de disco (en instalaciones frugales muestra el uso real de `/mnt/flatos-disk` y el tamaño/modo `Disk` o `RAM` del SquashFS).
  - Secciones activables por GUI: **Sistema/Kernel/Uptime**, **CPU + Frecuencia + Temperatura + Top CPU**, **RAM + ZRAM**, **Top RAM**, **Disco**, **Disk I/O (lectura/escritura y gráfica)**, **Red/IP**, **Net I/O** y **Batería**.
  - Configurable: esquina de pantalla, tamaño de fuente, ancho, intervalo de actualización, estilo tarjeta o transparente, y colores sincronizados con el tema o personalizados.

### Atajos de teclado y ratón

| Atajo | Acción |
| :--- | :--- |
| `Alt + Enter` | Abrir Terminal (`xterm`) |
| `Super` (Tecla Windows) / `Ctrl + Esc` | Abrir menú principal **FlatOS** |
| `Super + A` | Ordenar ventanas abiertas (`flatos-arrange`) |
| `Alt + Tab` | Cambiar entre ventanas |
| `Alt + F4` | Cerrar ventana activa |
| `Alt + Espacio` | Menú de ventana |
| `Alt + Clic izquierdo` / `Alt + Clic derecho` | Mover / Redimensionar ventana |
| `ImprPant` (`Print`) | Captura de pantalla completa (guardada en `$HOME`) |
| `Shift + ImprPant` | Captura de área seleccionada (guardada en `$HOME`) |
| `Ctrl + Alt + R` | Iniciar / Detener grabación de pantalla (MP4 en `$HOME`) |
| Teclas `XF86Audio*` y `XF86MonBrightness*` | Subir/bajar/silenciar volumen y ajustar brillo |

---

## 4. Idiomas (10) y Temas (100) + Editor de Colores

- **10 Idiomas soportados (`flatos-lang` / `flatos-i18n.sh`):**
  - Inicia por defecto en **Inglés (`en_US.UTF-8`)**.
  - Idiomas incluidos con locales UTF-8 completos: **English (`en`)**, **Español (`es`)**, **Português (`pt`)**, **Français (`fr`)**, **Deutsch (`de`)**, **Italiano (`it`)**, **Nederlands (`nl`)**, **Polski (`pl`)**, **Türkçe (`tr`)** y **Русский (`ru`)**.
  - Cambia al instante menús de Fluxbox, entradas `.desktop`, variables `LANG`/`LC_ALL` y las utilidades de FlatOS.
- **100 Temas únicos + Editor Manual de Colores (`flatos-themes`):**
  - 100 paletas visuales distintas sin repetidos (oscuras, neón, pastel y claras, incluyendo `Midnight`, `Tokyo Night`, `One Dark`, `Nord`, `Catppuccin`, `Rose Pine`, `Gruvbox`, `Solarized`, `Matrix`, `Dracula`, `Kanagawa`, `Everforest`, `Cyberpunk`, `Obsidian`, `Paper White`, `Nord Snow`, etc.).
  - Aplican estilos consistentes a **Fluxbox**, **Tint2**, **Conky**, **GTK3** y **8 fondos SVG integrados** sin corromper los bordes ni las ventanas.
  - Incluye selector visual y entrada manual por código `#RRGGBB` para personalizar fondo, panel, ventana activa/inactiva, acento, borde y texto.

---

## 5. Hardware: Audio ALSA, Bluetooth, Brillo, WiFi y Touchpad

- **Audio y Volumen Multi-Tarjeta (`flatos-volume`):**
  - Control directo en la barra (clic izquierdo abre GUI con selector de tarjeta y `alsamixer`, clic derecho silencia/activa, rueda del ratón ajusta volumen).
  - Núcleo ALSA compilado directamente en el kernel + módulos completos para **Intel HD Audio** (codecs Realtek split Linux 6.17+/7.x, Conexant, Cirrus CS8409/CS35L41/CS35L56, SigmaTel, VIA, CA0132, HDMI Intel/AMD/NVIDIA), **Intel SOF / SST / AVS** (`snd_sof_pci_intel_*` + `firmware-sof-signed` + `firmware-intel-sound`), **AMD ACP / SOF AMD** (`Renoir`, `Rembrandt`, `Vangogh`, `ACP63`, `ACP70`), **SoundWire**, **USB Audio**, **Virtio** y tarjetas clásicas **AC97 / PCI** (`snd_intel8x0`, `snd_ens1370`, `snd_ens1371`, `snd_via82xx`, `snd_cmipci`, `snd_emu10k1`).
  - Inicialización automática en `flatos-hw-init`: espera firmware SOF asíncrono, incluye respaldo automático a Intel HDA clásico (`dsp_driver=1`) si SOF no detecta tarjeta en hardware Intel `0x0403`, ejecuta `alsactl init` y configura la tarjeta analógica no-HDMI por defecto en `/etc/asound.conf`.
- **Bluetooth con envío y recepción OBEX (`flatos-bluetooth`):**
  - Indicador en la barra inferior (`BT --` / `BT OFF` / `BT ON` / `BT <N>C`) con encendido/apagado rápido por clic derecho y panel completo por clic izquierdo.
  - Emparejamiento, escaneo, activación automática de `rfkill`/`bluetoothd`/`obexd`, **envío de archivos (`OBEX Object Push`)** y **modo recepción visible (3 min)** guardando archivos recibidos directamente en `$HOME`.
- **Control de Brillo (`flatos-brightness`):**
  - Ajuste por barra (clic GUI o rueda del ratón), *System Settings* y teclas de brillo; controla `/sys/class/backlight/*` con respaldo automático por `xrandr` en pantallas sin control ACPI hardware.
- **WiFi y Red (`flatos-wifi` / `flatos-wifi-status`):**
  - Indicador de conexión y señal en tiempo real en barra y Conky; gestor WiFi vía `NetworkManager` + `wpasupplicant` con soporte integrado en kernel y firmware para Intel (`iwlwifi`), Realtek (`rtw88`/`rtw89`/`rtlwifi`), Atheros (`ath9k`–`ath12k`), Broadcom, MediaTek (`mt76`/`mt7921`) y Ralink.
- **Touchpad activado por defecto:**
  - Controladores `i2c_hid`, `hid_multitouch`, `elan_i2c`, `synaptics_i2c`, `rmi4` y `psmouse` integrados en el kernel, con configuración X11 `libinput` (`90-flatos-touchpad.conf`) para toque al pulsar (*tap-to-click*), desplazamiento con dos dedos y desactivación temporal al escribir.
- **Sincronización automática de hora por Internet (`flatos-timesync`):**
  - Ajuste automático mediante `systemd-timesyncd` (NTP) con respaldo HTTPS (`cloudflare.com` / `deb.debian.org` / `google.com`) al conectar la red y manual desde *Settings* o clicando el reloj.

---

## 6. Herramientas y Utilidades Integradas

- **Capturas de Pantalla y Grabador de Video (`flatos-capture`):**
  - Basado en `scrot` y `ffmpeg` (`x11grab`), guardado directo en `$HOME` (`Screenshot_*.png` / `Recording_*.mp4`).
  - Soporta captura de pantalla completa, selección de área, ventana activa, temporizador de 5s, grabación MP4 (con o sin audio) e indicador `CAP` / `REC MM:SS` en la barra.
- **AppImages Nativos y AppStore (`flatos-appimage`, `flatos-appstore`):**
  - Soporte `fuse3`, `libfuse2t64`, `squashfuse` y tipo MIME propio; monta `.AppImage` en solo lectura sin gastar RAM y extrae en particiones Linux cuando es necesario.
  - **FlatOS AppStore** con catálogo recomendado para 32 y 64 bits y buscador en vivo en AppImageHub guardando en `~/AppImages`.
- **Centro de Configuración (`flatos-settings`):**
  - Orientación de barra (arriba/abajo), fecha/hora/zona horaria/NTP/formato `12h`/`24h`, ratón y touchpad, distribución y repetición de teclado, resolución `xrandr`, escala `DPI`, brillo, DPMS, volumen, perfil CPU/batería, DNS rápido (Cloudflare, Google, Quad9, AdGuard), hostname, servicios, política de guardado de sesión, limpieza de caché, idioma, Conky, temas y resumen con **`neofetch`**.
- **Gestión de Discos y Ocultamiento Limpio (`pcmanfm`, `flatos-gparted`, `udev`):**
  - Reglas `udev` (`90-flatos-udisks.rules` y `90-flatos-sysmounts.rules`) + `x-gvfs-hide` en `/boot` para ocultar dispositivos virtuales (`loop*`, `zram*`, `ram*`) y particiones internas del sistema (`FLATOS_BOOT`, `FLATOS_ROOT`), evitando discos duplicados en el explorador de archivos.
- **Gestor de Usuarios y Auto-login (`flatos-users`):**
  - Crear/eliminar usuarios, cambiar contraseñas y elegir usuario para inicio automático.

---

## 7. Instalación en Disco y Persistencia estilo Puppy Linux

- **Instalador (`flatos-installer`):**
  - Funciona en modo gráfico GTK3 (`yad`/`zenity`) o consola (`dialog`).
  - **Modo Disco Completo:** crea tabla **GPT** con partición EFI/Boot de **100 MB FAT32** (`FLATOS_BOOT`, compatible BIOS y UEFI) + partición **Ext4** (`FLATOS_ROOT`) con el sistema en un **único `filesystem.squashfs`**.
  - **Modo Manual:** permite elegir particiones específicas de Boot y OS (con acceso directo a GParted).
  - Cuando el sistema ya corre instalado desde disco, oculta automáticamente el lanzador del instalador en el menú.
- **Guardado de Sesión (`flatos-save-session` / `flatos-power`):**
  - Trabaja sobre `OverlayFS` (`/mnt/flatos-ram/upper`) y sincroniza los cambios persistentes a `/mnt/flatos-disk/flatos/save/upper` preservando enlaces, permisos, directorios opacos y borrados (*whiteouts*).
  - Al apagar o reiniciar puedes **Guardar cambios**, **Salir sin guardar** o configurar el comportamiento automático (`ask`, `always`, `never`) en *System Settings*.

---

## 8. Credenciales por Defecto

| Cuenta | Usuario | Contraseña | Privilegios |
| :--- | :--- | :--- | :--- |
| Escritorio (auto-login) | `flatos` | `flatos` | Usuario principal con acceso `sudo` sin contraseña |
| Superusuario | `root` | `flatos` | Administrador del sistema |

---

## 9. Cómo Compilar las ISOs

### Opción A: Script todo-en-uno
```bash
bash flatos-todo-en-uno.sh                # Compila y empaqueta x86 (32-bit) y x86_64 (64-bit)
bash flatos-todo-en-uno.sh --arch x86_64  # Solo 64 bits
bash flatos-todo-en-uno.sh --arch x86     # Solo 32 bits
```

*(En Puppy Linux ejecuta lo mismo directamente dentro de la carpeta `puppy/` como `root`.)*

### Opción B: En 3 pasos
```bash
bash 1-descargar.sh   # 1. Instala dependencias host, verifica mirror Debian 13 y descarga Kernel 7.3.8
bash 2-compilar.sh    # 2. Compila Kernel 7.3.8 y construye RootFS Debian 13 + escritorio + utilidades
bash 3-compactar.sh   # 3. Genera initramfs.gz, filesystem.squashfs e ISO híbrida en out/
```

### Opciones CLI disponibles
| Opción | Descripción |
| :--- | :--- |
| `--arch x86 \| x86_64 \| both` | Arquitectura objetivo (por defecto: `both`) |
| `--compile-kernel` | Compila Linux `7.3.8` desde fuente (por defecto) |
| `--prebuilt-kernel` | Usa kernel binario oficial de Debian (sin compilar en CPU) |
| `--fast-kernel` | Compila Linux `7.3.8` omitiendo drivers DRM PCI pesados (ideal para VMs/pruebas) |
| `--kernel X.Y.Z` | Compila una versión específica del kernel |
| `--jobs N` / `-j N` | Número de hilos de CPU para compilar |
| `--rebuild-kernel` | Fuerza recompilación completa del kernel |
| `--clean-rootfs` | Reconstruye el RootFS Debian 13 desde cero |
| `--skip-kernel` / `--skip-rootfs` | Omite compilación de kernel o construcción de RootFS en Paso 2 |
| `--fast` | Compresión `zstd` rápida en lugar de `xz` máxima |
| `--pack-only` | Solo reempaqueta initramfs, SquashFS e ISO en `out/` |
| `--skip-deps` | Omite la verificación/instalación de dependencias del host |

### Salida
Las imágenes ISO híbridas (BIOS + UEFI) se generan en `out/` (o `puppy/out/`):
- `out/FlatOS-debian13-trixie-k7.3.8-x86.iso` *(32 bits)*
- `out/FlatOS-debian13-trixie-k7.3.8-x86_64.iso` *(64 bits)*

---

## 10. Estructura del Repositorio

- `build-flatos.sh` / `flatos-todo-en-uno.sh`: constructor completo de Kernel, RootFS Debian 13, escritorio, utilidades e ISO.
- `1-descargar.sh`, `2-compilar.sh`, `3-compactar.sh`: ejecución modular en 3 pasos.
- `puppy/`: copia independiente lista para ejecutarse como `root` en Puppy Linux (incluye `LEEME-PUPPY.txt`).
- `README.md`: documentación técnica y guía completa del sistema.
