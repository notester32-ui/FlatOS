#!/usr/bin/env bash
# ==============================================================================
# FlatOS Builder (32-bit x86 & 64-bit x86_64)
# Host: Linux Mint / Ubuntu / Debian / Puppy Linux (root)
# Base: Debian 13 Trixie (i386 & amd64, glibc + systemd + apt) + Kernel Linux 7.3.8
# Desktop: Fluxbox (ultraligero, con configuracion persistente)
# Incluye: GTK3, GTK4, Mesa 3D, ZRAM (100% default + GUI), AppImages nativos (FUSE2/3 + squashfuse),
#          GParted e Instalador Grafico Frugal (GPT: 100MB FAT32 Boot + Ext4 Resto)
# ==============================================================================
set -Eeuo pipefail

# Si ya se ejecuta como root (ej. Puppy Linux), no invocar /usr/bin/sudo en el host
if [ "$(id -u)" -eq 0 ]; then
    sudo() { "$@"; }
fi

# --- Configuracion principal (actualizable) -----------------------------------
DISTRO_NAME="FlatOS"
KERNEL_MODE="${KERNEL_MODE:-compile}" # compile (fuente kernel.org 7.3.8) | prebuilt (Debian APT)
KERNEL_VERSION="${KERNEL_VERSION:-7.3.8}"
DEBIAN_SUITE="${DEBIAN_SUITE:-trixie}"
DEBIAN_VERSION="${DEBIAN_VERSION:-13-trixie}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
DEBIAN_SECURITY_MIRROR="${DEBIAN_SECURITY_MIRROR:-http://deb.debian.org/debian-security}"
TARGET_ARCH="${TARGET_ARCH:-both}"   # x86 | x86_64 | both
JOBS="${JOBS:-$(nproc)}"

UPDATE_GIT="${UPDATE_GIT:-0}"
REBUILD_KERNEL="${REBUILD_KERNEL:-0}"
CLEAN_ROOTFS="${CLEAN_ROOTFS:-0}"
PACK_ONLY="${PACK_ONLY:-0}"
SKIP_KERNEL="${SKIP_KERNEL:-0}"
SKIP_ROOTFS="${SKIP_ROOTFS:-0}"
FAST_COMPACT="${FAST_COMPACT:-0}"
FAST_KERNEL="${FAST_KERNEL:-0}"
SKIP_DEPS="${SKIP_DEPS:-0}"

resolve_arch_list() {
    ARCH_LIST=()
    case "$TARGET_ARCH" in
        x86)    ARCH_LIST=("x86") ;;
        x86_64) ARCH_LIST=("x86_64") ;;
        both)   ARCH_LIST=("x86" "x86_64") ;;
        *)      echo "Arquitectura invalida: $TARGET_ARCH (usa: x86 | x86_64 | both)" >&2; exit 1 ;;
    esac
}

parse_flatos_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --prebuilt-kernel) KERNEL_MODE="prebuilt"; shift ;;
            --compile-kernel)  KERNEL_MODE="compile"; shift ;;
            --kernel)          KERNEL_VERSION="$2"; KERNEL_MODE="compile"; shift 2 ;;
            --arch)            TARGET_ARCH="$2"; shift 2 ;;
            --jobs|-j)         JOBS="$2"; shift 2 ;;
            --update-git)      UPDATE_GIT=1; shift ;;
            --rebuild-kernel)  REBUILD_KERNEL=1; KERNEL_MODE="compile"; shift ;;
            --fast-kernel)     FAST_KERNEL=1; KERNEL_MODE="compile"; shift ;;
            --clean-rootfs)    CLEAN_ROOTFS=1; shift ;;
            --pack-only)       PACK_ONLY=1; shift ;;
            --skip-kernel)     SKIP_KERNEL=1; shift ;;
            --skip-rootfs)     SKIP_ROOTFS=1; shift ;;
            --fast)            FAST_COMPACT=1; shift ;;
            --skip-deps)       SKIP_DEPS=1; shift ;;
            -h|--help)
                cat <<EOF
Uso: $0 [opciones]
  --compile-kernel    Compila el kernel Linux $KERNEL_VERSION desde codigo fuente (DEFECTO)
  --prebuilt-kernel   Descarga el kernel ya compilado de Debian (rapido, sin carga CPU)
  --fast-kernel       Compila 7.3.8 ultrarrapido (omite DRM PCI pesados; ideal VirtualBox/pruebas)
  --kernel X.Y.Z      Compila una version especifica del kernel desde fuente
  --arch ARCH         Arquitectura: x86 | x86_64 | both (defecto: both)
  --jobs N            Numero de hilos de CPU a usar (defecto: $(nproc))
  --update-git        Actualiza la lista de herramientas/mirror en cache
  --rebuild-kernel    Fuerza recompilacion del kernel desde fuente
  --clean-rootfs      Reconstruye el rootfs Debian 13 desde cero
  --skip-kernel       (Paso 2) Omite compilacion del kernel
  --skip-rootfs       (Paso 2) Omite construccion/configuracion del rootfs
  --fast              (Paso 3) Compresion zstd rapida en lugar de xz maxima
  --pack-only         Ejecuta solo el paso 3 (equivale a bash 3-compactar.sh)

Pasos separados disponibles:
  1. bash 1-descargar.sh   # Instala herramientas host y descarga Kernel Linux $KERNEL_VERSION
  2. bash 2-compilar.sh    # Compila Kernel $KERNEL_VERSION y construye RootFS Debian 13 + Fluxbox
  3. bash 3-compactar.sh   # Genera initramfs, SquashFS y la ISO final en out/
EOF
                exit 0
                ;;
            *) echo "Opcion desconocida: $1" >&2; exit 1 ;;
        esac
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    parse_flatos_args "$@"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FS_TYPE="$(stat -f -c %T "$SCRIPT_DIR" 2>/dev/null || df -T "$SCRIPT_DIR" | awk 'NR==2{print $2}')"
case "$FS_TYPE" in
    ntfs*|fuseblk|vfat|fat*|exfat|msdos)
        REAL_USER="${SUDO_USER:-$USER}"
        REAL_HOME="$(eval echo "~$REAL_USER")"
        WORK_DIR="$REAL_HOME/FlatOS-work"
        ;;
    *)
        WORK_DIR="$SCRIPT_DIR/FlatOS-work"
        ;;
esac
CACHE_DIR="$WORK_DIR/cache"
BUILD_DIR="$WORK_DIR/build"
OUT_DIR="$SCRIPT_DIR/out"

mkdir -p "$CACHE_DIR" "$BUILD_DIR" "$OUT_DIR"

log()  { printf "\n\033[1;34m[FlatOS]\033[0m %s\n" "$*"; }
ok()   { printf "\033[1;32m  [OK]\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m  [!]\033[0m %s\n" "$*"; }

# --- Limpieza segura de montajes chroot ---------------------------------------
ACTIVE_MOUNTS=()
cleanup_mounts() {
    local count="${#ACTIVE_MOUNTS[@]}"
    local idx
    for (( idx=count-1 ; idx>=0 ; idx-- )) ; do
        sudo umount -lf "${ACTIVE_MOUNTS[$idx]}" 2>/dev/null || true
    done
    ACTIVE_MOUNTS=()
}
on_error() {
    local ec="$?"
    printf "\n\033[1;31m[ERROR]\033[0m Fallo en linea %s (codigo %s): %s\n" "${1:-?}" "$ec" "${2:-?}" >&2
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup_mounts EXIT INT TERM

mount_chroot_fs() {
    local rootfs="$1"
    for sub in proc sys dev dev/pts; do
        mkdir -p "$rootfs/$sub"
    done
    sudo mount -t proc /proc "$rootfs/proc"
    ACTIVE_MOUNTS+=("$rootfs/proc")
    sudo mount --rbind /sys "$rootfs/sys"
    sudo mount --make-rslave "$rootfs/sys" 2>/dev/null || true
    ACTIVE_MOUNTS+=("$rootfs/sys")
    sudo mount --rbind /dev "$rootfs/dev"
    sudo mount --make-rslave "$rootfs/dev" 2>/dev/null || true
    ACTIVE_MOUNTS+=("$rootfs/dev")
}

# --- 1. Verificar e instalar herramientas del host (Mint/Debian o Puppy root) -
install_host_deps() {
    log "1/5 Verificando herramientas necesarias en el sistema anfitrion..."
    if [ "$SKIP_DEPS" -eq 1 ]; then
        warn "Comprobacion de dependencias omitida (--skip-deps)."
        return 0
    fi

    local is_puppy=0
    if [ -f /etc/DISTRO_SPECS ] || ! command -v apt-get >/dev/null 2>&1; then
        is_puppy=1
    fi

    local missing_cmds=()
    local missing_hdrs=()
    local req_cmds=(cpio xz zstd curl tar gzip debootstrap dpkg mksquashfs xorriso grub-mkrescue mtools mkfs.vfat)
    if [ "$KERNEL_MODE" = "compile" ]; then
        req_cmds+=(gcc make bc bison flex)
    fi
    local cmd
    for cmd in "${req_cmds[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing_cmds+=("$cmd")
        fi
    done
    if [ "$KERNEL_MODE" = "compile" ]; then
        if [ ! -f /usr/include/openssl/ssl.h ]; then
            missing_hdrs+=("libssl-dev (/usr/include/openssl/ssl.h)")
        fi
        if [ ! -f /usr/include/gelf.h ]; then
            missing_hdrs+=("libelf-dev (/usr/include/gelf.h)")
        fi
    fi

    if [ "${#missing_cmds[@]}" -eq 0 ] && [ "${#missing_hdrs[@]}" -eq 0 ]; then
        ok "Todas las herramientas ya estan instaladas (sin descargas innecesarias)."
        return 0
    fi

    if [ "$is_puppy" -eq 0 ]; then
        log "Instalando dependencias faltantes con apt..."
        sudo apt-get update
        local apt_pkgs=(
            debootstrap dpkg debian-archive-keyring
            cpio xz-utils zstd curl wget
            squashfs-tools xorriso mtools dosfstools
            grub-pc-bin grub-efi-amd64-bin grub-efi-ia32-bin util-linux
        )
        if [ "$KERNEL_MODE" = "compile" ]; then
            apt_pkgs+=(build-essential gcc-i686-linux-gnu ccache bc bison flex libssl-dev libelf-dev libncurses-dev git)
        fi
        sudo apt-get install -y "${apt_pkgs[@]}"
        ok "Herramientas del host listas."
        return 0
    fi

    warn "Entorno Puppy Linux / sin apt-get detectado (ejecutando como root sin sudo ni apt-get)."
    [ "${#missing_cmds[@]}" -gt 0 ] && warn "Comandos faltantes para construir/compactar: ${missing_cmds[*]}"
    [ "${#missing_hdrs[@]}" -gt 0 ] && warn "Cabeceras faltantes para compilar kernel: ${missing_hdrs[*]}"

    local dl_missing=()
    for cmd in curl tar gzip xz; do
        command -v "$cmd" >/dev/null 2>&1 || dl_missing+=("$cmd")
    done
    if [ "${#dl_missing[@]}" -gt 0 ]; then
        echo "ERROR: Faltan herramientas basicas para descargar: ${dl_missing[*]}" >&2
        exit 1
    fi
    ok "En los pasos 2 y 3 se usara automaticamente un entorno aislador Debian 13 en chroot cuando falten herramientas (sin tocar Puppy Linux)."
}

# --- Entorno compilador/empaquetador aislado automatico (fallback para Puppy) --
host_has_kernel_toolchain() {
    local c
    for c in gcc make bc bison flex perl tar xz; do
        command -v "$c" >/dev/null 2>&1 || return 1
    done
    printf '#include <sys/types.h>\n#include <openssl/ssl.h>\n#include <gelf.h>\nint main(void){return 0;}\n' \
        | gcc -E -x c - >/dev/null 2>&1 || return 1
    return 0
}

host_has_debootstrap() {
    command -v debootstrap >/dev/null 2>&1 || return 1
    command -v dpkg >/dev/null 2>&1 || return 1
    [ -f "/usr/share/debootstrap/scripts/$DEBIAN_SUITE" ] || return 1
    return 0
}

host_has_pack_tools() {
    local c
    for c in cpio gzip mksquashfs xorriso grub-mkrescue mtools; do
        command -v "$c" >/dev/null 2>&1 || return 1
    done
    if [ ! -d /usr/lib/grub/i386-pc ] && [ ! -d /usr/lib/grub/x86_64-efi ]; then
        return 1
    fi
    return 0
}

get_chroot_prefix_for_arch() {
    local arch="$1"
    CHROOT_PFX=()
    if [ "$arch" = "x86" ]; then
        if command -v linux32 >/dev/null 2>&1; then
            CHROOT_PFX=(linux32)
        elif command -v setarch >/dev/null 2>&1; then
            CHROOT_PFX=(setarch i386)
        fi
    fi
}

sync_chroot_resolv_conf() {
    local target_dir="$1"
    sudo mkdir -p "$target_dir/etc"
    sudo rm -f "$target_dir/etc/resolv.conf"
    local ns_lines=""
    if [ -r /etc/resolv.conf ]; then
        ns_lines="$(awk '/^[[:space:]]*nameserver[[:space:]]+/ {
            ip=$2;
            if (ip !~ /^127\./ && ip != "::1" && ip != "0.0.0.0") print "nameserver " ip
        }' /etc/resolv.conf 2>/dev/null || true)"
    fi
    {
        if [ -n "$ns_lines" ]; then
            printf '%s\n' "$ns_lines"
        fi
        if ! printf '%s\n' "$ns_lines" | grep -q '1\.1\.1\.1'; then
            printf 'nameserver 1.1.1.1\n'
        fi
        if ! printf '%s\n' "$ns_lines" | grep -q '8\.8\.8\.8'; then
            printf 'nameserver 8.8.8.8\n'
        fi
    } | sudo tee "$target_dir/etc/resolv.conf" >/dev/null
    sudo chmod 644 "$target_dir/etc/resolv.conf"
}

ensure_host_debootstrap() {
    local tools_dir="$CACHE_DIR/deb-host-tools"
    local bin_dir="$tools_dir/bin"
    mkdir -p "$bin_dir"

    cat <<'AR_SHIM' > "$bin_dir/ar"
#!/bin/sh
set -e
sys_ar=""
self_dir="$(cd "$(dirname "$0")" && pwd)"
old_ifs="$IFS"; IFS=:
for d in $PATH; do
    [ "$d" = "$self_dir" ] && continue
    if [ -x "$d/ar" ]; then
        sys_ar="$d/ar"
        break
    fi
done
IFS="$old_ifs"
if [ -n "$sys_ar" ]; then
    exec "$sys_ar" "$@"
fi
if command -v busybox >/dev/null 2>&1 && busybox ar --help >/dev/null 2>&1; then
    exec busybox ar "$@"
fi
mode="${1:-}"; deb="${2:-}"
[ -n "$mode" ] && [ -f "$deb" ] || exit 1
shift 2 || true
target="${1:-}"
off=8
total=$(wc -c < "$deb")
while [ "$off" -lt "$total" ]; do
    hdr=$(dd if="$deb" bs=1 skip="$off" count=60 2>/dev/null || true)
    [ -z "$hdr" ] && break
    name=$(printf '%s' "$hdr" | cut -c1-16 | sed 's/[[:space:]]*$//;s/\/$//')
    size=$(printf '%s' "$hdr" | cut -c49-58 | tr -d '[:space:]')
    [ -n "$size" ] || break
    off=$((off + 60))
    case "$mode" in
        *t*) printf '%s\n' "$name" ;;
        *p*)
            if [ "$name" = "$target" ]; then
                tail -c +"$((off + 1))" "$deb" | head -c "$size"
                exit 0
            fi
            ;;
        *x*)
            if [ -z "$target" ] || [ "$name" = "$target" ]; then
                tail -c +"$((off + 1))" "$deb" | head -c "$size" > "$name"
            fi
            ;;
    esac
    off=$((off + size + (size % 2)))
done
AR_SHIM
    chmod 755 "$bin_dir/ar"

    cat <<'WGET_SHIM' > "$bin_dir/wget"
#!/usr/bin/env bash
set -e
if [ "${1:-}" = "--version" ] || [ "${1:-}" = "-V" ]; then
    echo "GNU Wget 1.24.5 built on linux-gnu."
    exit 0
fi
out=""
spider=0
quiet=0
url=""
curl_args=(-fL --retry 3 --retry-delay 1)
while [ $# -gt 0 ]; do
    case "$1" in
        -q|--quiet|-nv|--no-verbose|-v|--verbose|-d|--debug|--show-progress|--no-clobber|-nc|-N|--timestamping|--trust-server-names)
            case "$1" in
                -q|--quiet|-nv|--no-verbose) quiet=1 ;;
            esac
            shift ;;
        -4|--inet4-only) curl_args+=(-4); shift ;;
        -6|--inet6-only) curl_args+=(-6); shift ;;
        --no-check-certificate) curl_args+=(-k); shift ;;
        -c|--continue) curl_args+=(-C -); shift ;;
        --spider) spider=1; shift ;;
        -O) out="$2"; shift 2 ;;
        -O*) out="${1#-O}"; shift ;;
        --output-document=*) out="${1#*=}"; shift ;;
        --tries=*) curl_args+=(--retry "${1#*=}"); shift ;;
        -t) curl_args+=(--retry "$2"); shift 2 ;;
        --timeout=*) curl_args+=(--connect-timeout "${1#*=}"); shift ;;
        -T) curl_args+=(--connect-timeout "$2"); shift 2 ;;
        --header=*) curl_args+=(-H "${1#*=}"); shift ;;
        --header) curl_args+=(-H "$2"); shift 2 ;;
        -U|--user-agent) curl_args+=(-A "$2"); shift 2 ;;
        --user-agent=*) curl_args+=(-A "${1#*=}"); shift ;;
        -e|-o|-a|-P|-i|-B|-w|-Q|--execute|--output-file|--append-output|--directory-prefix|--input-file|--base|--wait|--quota|--ca-certificate|--ca-directory|--bind-address|--user|--password|--http-user|--http-password)
            shift 2 ;;
        --*=*) shift ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
if [ -z "$url" ]; then
    echo "[wget-shim] Error: no se recibio URL valida." >&2
    exit 1
fi
[ "$quiet" -eq 1 ] && curl_args+=(-sS)
if [ "$spider" -eq 1 ]; then
    curl -fsSLI "$url" >/dev/null && exit 0
    curl -fsSLIk "$url" >/dev/null && exit 0
    curl -fsSLI4 "$url" >/dev/null
    exit $?
fi
run_curl() {
    if [ -n "$out" ] && [ "$out" != "-" ]; then
        curl "${curl_args[@]}" "$@" -o "$out" "$url"
    else
        curl "${curl_args[@]}" "$@" "$url"
    fi
}
rc=0
run_curl || rc=$?
if [ "$rc" -eq 60 ] || [ "$rc" -eq 77 ]; then
    rc=0
    run_curl -k || rc=$?
fi
if [ "$rc" -eq 7 ] || [ "$rc" -eq 28 ]; then
    rc=0
    run_curl -4 || rc=$?
fi
if [ "$rc" -ne 0 ]; then
    echo "[wget-shim] Fallo descarga ($rc): $url" >&2
fi
exit "$rc"
WGET_SHIM
    chmod 755 "$bin_dir/wget"

    if host_has_debootstrap; then
        DEB_BIN="$(command -v debootstrap)"
        DEB_DIR="/usr/share/debootstrap"
        DEB_PATH="$PATH"
        return 0
    fi

    local local_deb="$tools_dir/usr/sbin/debootstrap"
    local local_dir="$tools_dir/usr/share/debootstrap"
    if [ ! -x "$local_deb" ] || [ ! -d "$local_dir/scripts" ]; then
        log "Descargando debootstrap oficial de Debian 13 ($DEBIAN_SUITE)..."
        local pkg_idx="$tools_dir/Packages.all"
        if ! curl -fsSL "${DEBIAN_MIRROR}/dists/${DEBIAN_SUITE}/main/binary-all/Packages.xz" | xz -dc > "$pkg_idx.tmp" 2>/dev/null; then
            curl -fsSL "${DEBIAN_MIRROR}/dists/${DEBIAN_SUITE}/main/binary-all/Packages.gz" | gzip -dc > "$pkg_idx.tmp"
        fi
        mv "$pkg_idx.tmp" "$pkg_idx"

        local deb_rel
        deb_rel=$(awk '
            /^Package:[[:space:]]*debootstrap$/ { in_pkg=1; next }
            /^Package:/ || /^$/ { in_pkg=0 }
            in_pkg && /^Filename:/ { print $2; exit }
        ' "$pkg_idx")
        [ -n "$deb_rel" ] || { echo "ERROR: No se encontro el paquete debootstrap en $DEBIAN_MIRROR" >&2; exit 1; }

        curl -fSL "${DEBIAN_MIRROR}/${deb_rel}" -o "$tools_dir/debootstrap.deb"
        local data_mem
        data_mem=$("$bin_dir/ar" -t "$tools_dir/debootstrap.deb" | grep '^data\.tar' | head -n1)
        case "$data_mem" in
            *.xz)  "$bin_dir/ar" -p "$tools_dir/debootstrap.deb" "$data_mem" | xz -dc | tar -xf - -C "$tools_dir" ;;
            *.gz)  "$bin_dir/ar" -p "$tools_dir/debootstrap.deb" "$data_mem" | gzip -dc | tar -xf - -C "$tools_dir" ;;
            *.zst) "$bin_dir/ar" -p "$tools_dir/debootstrap.deb" "$data_mem" | zstd -dc | tar -xf - -C "$tools_dir" ;;
            *.tar) "$bin_dir/ar" -p "$tools_dir/debootstrap.deb" "$data_mem" | tar -xf - -C "$tools_dir" ;;
            *) echo "ERROR: Formato no soportado en debootstrap.deb ($data_mem)" >&2; exit 1 ;;
        esac
        if [ ! -f "$local_dir/scripts/$DEBIAN_SUITE" ] && [ -f "$local_dir/scripts/gutsy" ]; then
            ln -sf gutsy "$local_dir/scripts/$DEBIAN_SUITE"
        fi
        chmod 755 "$local_deb"
        ok "debootstrap Debian 13 listo en cache ($tools_dir)."
    fi

    # Asegurar que debootstrap mantenga siempre nuestro bin_dir al frente de PATH (evita BusyBox wget/ar)
    local patch_f
    for patch_f in "$local_deb" "$local_dir/functions"; do
        if [ -f "$patch_f" ] && ! grep -q 'FLATOS_PATH_KEEP' "$patch_f" 2>/dev/null; then
            awk -v bd="$bin_dir" '
                NR==1 { print; print "# FLATOS_PATH_KEEP"; print "export PATH=\"" bd ":$PATH\""; next }
                { print }
                /^[[:space:]]*(export[[:space:]]+)?PATH=/ { print "export PATH=\"" bd ":$PATH\"" }
            ' "$patch_f" > "$patch_f.tmp" && mv "$patch_f.tmp" "$patch_f"
        fi
    done
    chmod 755 "$local_deb"

    DEB_BIN="$local_deb"
    DEB_DIR="$local_dir"
    DEB_PATH="$bin_dir:$PATH"
}

run_debootstrap_target() {
    local deb_arch="$1"
    local target_dir="$2"
    local include_pkgs="$3"
    local arch_tag="x86_64"
    [ "$deb_arch" = "i386" ] && arch_tag="x86"
    get_chroot_prefix_for_arch "$arch_tag"
    ensure_host_debootstrap

    local extra_args=("--arch=$deb_arch" "--variant=minbase" "--include=$include_pkgs")
    if ! command -v dpkg-deb >/dev/null 2>&1; then
        extra_args+=("--extractor=ar")
    fi
    if command -v gpgv >/dev/null 2>&1 && [ -f /usr/share/keyrings/debian-archive-keyring.gpg ]; then
        extra_args+=("--keyring=/usr/share/keyrings/debian-archive-keyring.gpg")
    else
        extra_args+=("--no-check-gpg")
    fi

    sudo env PATH="$DEB_PATH" DEBOOTSTRAP_DIR="$DEB_DIR" EXTRACT_DEB_TAR_OPTIONS="" \
        ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} "$DEB_BIN" "${extra_args[@]}" "$DEBIAN_SUITE" "$target_dir" "$DEBIAN_MIRROR"
}

cleanup_legacy_alpine_cache() {
    sudo rm -rf "$BUILD_DIR/builder-alpine-"* "$CACHE_DIR/alpine-minirootfs-"* "$CACHE_DIR/latest-releases-"* "$CACHE_DIR/aports" 2>/dev/null || true
}

prepare_debian_builder() {
    local b_arch="$1"
    cleanup_legacy_alpine_cache
    local deb_arch="amd64"
    [ "$b_arch" = "x86" ] && deb_arch="i386"
    if [ "$b_arch" = "x86_64" ] && [ "$(uname -m)" != "x86_64" ]; then
        echo "ERROR: No se puede ejecutar chroot compilador x86_64 en un sistema anfitrion de 32 bits ($(uname -m)). Usa: --arch x86" >&2
        exit 1
    fi
    BUILDER_DIR="$BUILD_DIR/builder-debian-${b_arch}"
    get_chroot_prefix_for_arch "$b_arch"

    if [ ! -f "$BUILDER_DIR/etc/debian_version" ] || [ ! -x "$BUILDER_DIR/usr/bin/apt-get" ]; then
        log "Creando entorno compilador Debian 13 ($deb_arch) aislado en $BUILDER_DIR..."
        sudo rm -rf "$BUILDER_DIR"
        mkdir -p "$BUILDER_DIR"
        run_debootstrap_target "$deb_arch" "$BUILDER_DIR" "apt-utils,ca-certificates,gnupg"
    fi

    sync_chroot_resolv_conf "$BUILDER_DIR"
    sudo mkdir -p "$BUILDER_DIR/etc/apt/apt.conf.d" "$BUILDER_DIR/usr/sbin"
    sudo tee "$BUILDER_DIR/etc/apt/sources.list" >/dev/null <<EOF
deb $DEBIAN_MIRROR $DEBIAN_SUITE main contrib non-free non-free-firmware
deb $DEBIAN_MIRROR ${DEBIAN_SUITE}-updates main contrib non-free non-free-firmware
deb $DEBIAN_SECURITY_MIRROR ${DEBIAN_SUITE}-security main contrib non-free non-free-firmware
EOF
    sudo tee "$BUILDER_DIR/etc/apt/apt.conf.d/99flatos" >/dev/null <<'B_APT_CONF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Retries "3";
B_APT_CONF

    local ready_flag="$BUILDER_DIR/.builder-ready-deb13-pack-v1"
    [ "$KERNEL_MODE" = "compile" ] && ready_flag="$BUILDER_DIR/.builder-ready-deb13-v2"

    if [ ! -f "$ready_flag" ]; then
        if [ "$KERNEL_MODE" = "compile" ]; then
            log "Instalando toolchain completo Debian 13 (gcc, ccache, libssl-dev, libelf-dev, squashfs, xorriso, grub) en chroot auxiliar ($deb_arch)..."
        else
            log "Instalando herramientas de empaquetado Debian 13 (squashfs, xorriso, grub) en chroot auxiliar ($deb_arch)..."
        fi
        sudo tee "$BUILDER_DIR/usr/sbin/policy-rc.d" >/dev/null <<'B_PRCD'
#!/bin/sh
exit 101
B_PRCD
        sudo chmod 755 "$BUILDER_DIR/usr/sbin/policy-rc.d"
        mount_chroot_fs "$BUILDER_DIR"
        sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$BUILDER_DIR" env B_KMODE="$KERNEL_MODE" /bin/bash -e <<'B_APT'
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
for _try in 1 2 3; do
    apt-get update && break
    sleep 2
done
pkgs="tar gzip xz-utils zstd cpio kmod wget curl ca-certificates debootstrap dpkg debian-archive-keyring gnupg squashfs-tools xorriso mtools dosfstools grub-common grub2-common grub-pc-bin"
if [ "$B_KMODE" = "compile" ]; then
    pkgs="$pkgs build-essential gcc ccache make bc bison flex perl bash diffutils findutils coreutils sed gawk grep rsync libssl-dev libelf-dev libgmp-dev libmpc-dev libmpfr-dev python3"
fi
apt-get install -y --no-install-recommends $pkgs
for efi_pkg in grub-efi-amd64-bin grub-efi-ia32-bin; do
    if apt-cache show "$efi_pkg" >/dev/null 2>&1; then
        apt-get install -y --no-install-recommends "$efi_pkg" || true
    fi
done
apt-get clean
rm -rf /var/lib/apt/lists/*
rm -f /usr/sbin/policy-rc.d
B_APT
        cleanup_mounts
        touch "$ready_flag"
        ok "Entorno auxiliar Debian 13 ($deb_arch) listo y en cache."
    fi
}

# --- 2. Verificar mirror Debian 13 Trixie y limpiar caches legacy -------------
verify_debian_mirror() {
    cleanup_legacy_alpine_cache
    log "2/5 Verificando mirror Debian 13 ($DEBIAN_SUITE)..."
    if curl -fsSLI "${DEBIAN_MIRROR}/dists/${DEBIAN_SUITE}/Release" >/dev/null 2>&1; then
        ok "Repositorio Debian 13 (${DEBIAN_SUITE}) accesible en ${DEBIAN_MIRROR}."
    else
        warn "No se pudo verificar ${DEBIAN_MIRROR}/dists/${DEBIAN_SUITE}/Release ahora; se reintentara al construir."
    fi
    if [ "$KERNEL_MODE" = "prebuilt" ] && { [ "$TARGET_ARCH" = "x86" ] || [ "$TARGET_ARCH" = "both" ]; }; then
        if curl -fsSLI "${DEBIAN_MIRROR}/dists/bookworm/Release" >/dev/null 2>&1; then
            ok "Repositorio Debian Bookworm (kernel precompilado 32-bit linux-image-686) accesible."
        fi
    fi
}

arch_kernel_image() {
    local arch="$1"
    if [ "$KERNEL_MODE" = "compile" ]; then
        printf '%s\n' "$BUILD_DIR/kernel-${arch}-${KERNEL_VERSION}/arch/x86/boot/bzImage"
    else
        local pre="$BUILD_DIR/kernel-${arch}-prebuilt/vmlinuz"
        if [ -s "$pre" ]; then
            printf '%s\n' "$pre"
        else
            local found
            found="$(ls -1v "$BUILD_DIR/rootfs-${arch}/boot/vmlinuz-"* 2>/dev/null | tail -n1 || true)"
            [ -n "$found" ] && printf '%s\n' "$found" || printf '%s\n' "$pre"
        fi
    fi
}

arch_kernel_label() {
    local arch="$1"
    if [ "$KERNEL_MODE" = "compile" ]; then
        printf '%s\n' "$KERNEL_VERSION"
    else
        local kv_file="$BUILD_DIR/kernel-${arch}-prebuilt/kver"
        if [ -s "$kv_file" ]; then
            tr -d '[:space:]' < "$kv_file"
            printf '\n'
        else
            local img
            img="$(ls -1v "$BUILD_DIR/rootfs-${arch}/boot/vmlinuz-"* 2>/dev/null | tail -n1 || true)"
            if [ -n "$img" ]; then
                basename "$img" | sed 's/^vmlinuz-//'
            else
                printf 'debian\n'
            fi
        fi
    fi
}

# --- 3. Kernel precompilado Debian o compilacion desde fuente -----------------
prepare_kernel_source() {
    if [ "$KERNEL_MODE" = "prebuilt" ]; then
        log "3/5 Kernel precompilado Debian seleccionado (sin descarga de codigo fuente ni compilacion CPU)."
        ok "64 bits (x86_64): linux-image-amd64 oficial de Debian 13 ($DEBIAN_SUITE)."
        ok "32 bits (x86):    linux-image-686 oficial de Debian (compatible BIOS/VirtualBox sin requerir PAE)."
        return 0
    fi

    log "3/5 Verificando fuente del Kernel Linux $KERNEL_VERSION..."
    local major
    major="$(echo "$KERNEL_VERSION" | cut -d. -f1)"
    local k_tar="$CACHE_DIR/linux-${KERNEL_VERSION}.tar.xz"
    local k_src="$CACHE_DIR/linux-${KERNEL_VERSION}"
    local k_url="https://cdn.kernel.org/pub/linux/kernel/v${major}.x/linux-${KERNEL_VERSION}.tar.xz"

    if [ -s "$k_tar" ] && [ -f "$k_tar.ok" ]; then
        ok "Tarball linux-${KERNEL_VERSION}.tar.xz ya en cache."
    else
        log "Descargando $k_url ..."
        curl -fSL "$k_url" -o "$k_tar.part"
        xz -t "$k_tar.part"
        mv "$k_tar.part" "$k_tar"
        touch "$k_tar.ok"
        ok "Kernel $KERNEL_VERSION descargado."
    fi

    if [ -d "$k_src" ] && [ -f "$k_src/.extracted" ]; then
        ok "Fuente del kernel ya extraida en cache."
    else
        rm -rf "$k_src"
        tar -xf "$k_tar" -C "$CACHE_DIR"
        touch "$k_src/.extracted"
        ok "Fuente del kernel extraida."
    fi
}

compile_kernel_arch() {
    local arch="$1"
    if [ "$KERNEL_MODE" = "prebuilt" ]; then
        ok "Modo kernel precompilado activo: se descargara e instalara el binario oficial Debian para $arch (sin carga de CPU)."
        return 0
    fi

    local k_arch k_cross=""
    if [ "$arch" = "x86" ]; then
        k_arch="i386"
        if command -v i686-linux-gnu-gcc >/dev/null 2>&1; then
            k_cross="i686-linux-gnu-"
        else
            k_cross=""
        fi
    else
        k_arch="x86_64"
        k_cross=""
    fi

    local k_src="$CACHE_DIR/linux-${KERNEL_VERSION}"
    local k_build="$BUILD_DIR/kernel-${arch}-${KERNEL_VERSION}"
    local k_done="$k_build/.built-${KERNEL_VERSION}-r9"

    if [ -f "$k_done" ] && [ -s "$k_build/arch/x86/boot/bzImage" ] && [ "$REBUILD_KERNEL" -eq 0 ]; then
        ok "Kernel $KERNEL_VERSION ($arch) ya compilado (omitiendo compilacion)."
        return
    fi

    log "Compilando Kernel $KERNEL_VERSION para $arch ($JOBS hilos)..."
    mkdir -p "$k_build"

    local frag="$k_build/flatos.fragment"
    cat <<'KCFG' > "$frag"
CONFIG_LOCALVERSION="-FlatOS"
CONFIG_DEBUG_INFO_NONE=y
# CONFIG_DEBUG_INFO is not set
# CONFIG_DEBUG_KERNEL is not set
# CONFIG_KPROBES is not set
# CONFIG_FTRACE is not set
# CONFIG_PROFILING is not set
# CONFIG_SAMPLES is not set
# CONFIG_RUNTIME_TESTING_MENU is not set
CONFIG_MODULE_COMPRESS_NONE=y
# CONFIG_MODULE_COMPRESS_ZSTD is not set
# CONFIG_MODULE_COMPRESS_XZ is not set
# CONFIG_KVM is not set
# CONFIG_VIRTUALIZATION is not set
# CONFIG_INFINIBAND is not set
# CONFIG_ISDN is not set
# CONFIG_CAN is not set
# CONFIG_HAMRADIO is not set
# CONFIG_IIO is not set
# CONFIG_TARGET_CORE is not set
# CONFIG_FPGA is not set
# CONFIG_PCCARD is not set
# CONFIG_FIREWIRE is not set
# CONFIG_ATM is not set
# CONFIG_MEDIA_ANALOG_TV_SUPPORT is not set
# CONFIG_MEDIA_DIGITAL_TV_SUPPORT is not set
# CONFIG_MEDIA_RADIO_SUPPORT is not set
# CONFIG_MEDIA_PCI_SUPPORT is not set
# CONFIG_RC_CORE is not set
# Audio completo ALSA (Core integrado + HDA 6.17+/7.x + Intel SOF/SST/AVS + AMD ACP/SOF + SoundWire + AC97/PCI/USB)
CONFIG_DMADEVICES=y
CONFIG_DW_DMAC_CORE=y
CONFIG_DW_DMAC=y
CONFIG_DW_DMAC_PCI=y
CONFIG_REGMAP_I2C=y
CONFIG_REGMAP_MMIO=y
CONFIG_SPI=y
CONFIG_SPI_MASTER=y
CONFIG_SOUND=y
CONFIG_SND=y
CONFIG_SND_TIMER=y
CONFIG_SND_PCM=y
CONFIG_SND_HWDEP=y
CONFIG_SND_SEQ_DEVICE=y
CONFIG_SND_RAWMIDI=y
CONFIG_SND_VMASTER=y
CONFIG_SND_PROC_FS=y
CONFIG_SND_VERBOSE_PROCFS=y
CONFIG_SND_JACK=y
CONFIG_SND_JACK_INPUT_DEV=y
CONFIG_SND_DYNAMIC_MINORS=y
CONFIG_SND_CTL_LED=m
CONFIG_SND_PCI=y
CONFIG_SND_USB=y
CONFIG_SND_USB_AUDIO=m
CONFIG_SND_HDA=m
CONFIG_SND_HDA_INTEL=m
CONFIG_SND_HDA_HWDEP=y
CONFIG_SND_HDA_RECONFIG=y
CONFIG_SND_HDA_INPUT_BEEP=y
CONFIG_SND_HDA_PATCH_LOADER=y
CONFIG_SND_HDA_GENERIC=m
CONFIG_SND_HDA_I915=y
CONFIG_SND_HDA_COMPONENT=y
CONFIG_SND_HDA_CODEC_REALTEK=m
CONFIG_SND_HDA_CODEC_REALTEK_LIB=m
CONFIG_SND_HDA_CODEC_ALC260=m
CONFIG_SND_HDA_CODEC_ALC262=m
CONFIG_SND_HDA_CODEC_ALC268=m
CONFIG_SND_HDA_CODEC_ALC269=m
CONFIG_SND_HDA_CODEC_ALC662=m
CONFIG_SND_HDA_CODEC_ALC680=m
CONFIG_SND_HDA_CODEC_ALC861=m
CONFIG_SND_HDA_CODEC_ALC861VD=m
CONFIG_SND_HDA_CODEC_ALC880=m
CONFIG_SND_HDA_CODEC_ALC882=m
CONFIG_SND_HDA_CODEC_ALC885=m
CONFIG_SND_HDA_CODEC_ANALOG=m
CONFIG_SND_HDA_CODEC_SIGMATEL=m
CONFIG_SND_HDA_CODEC_VIA=m
CONFIG_SND_HDA_CODEC_HDMI=m
CONFIG_SND_HDA_CODEC_HDMI_GENERIC=m
CONFIG_SND_HDA_CODEC_HDMI_INTEL=m
CONFIG_SND_HDA_CODEC_HDMI_AMD=m
CONFIG_SND_HDA_CODEC_HDMI_NVIDIA=m
CONFIG_SND_HDA_CODEC_HDMI_NVIDIA_MCP=m
CONFIG_SND_HDA_CODEC_HDMI_SIMPLE=m
CONFIG_SND_HDA_CODEC_CIRRUS=m
CONFIG_SND_HDA_CODEC_CONEXANT=m
CONFIG_SND_HDA_CODEC_CS8409=m
CONFIG_SND_HDA_CODEC_SENARYTECH=m
CONFIG_SND_HDA_CODEC_CA0110=m
CONFIG_SND_HDA_CODEC_CA0132=m
CONFIG_SND_HDA_CODEC_CMEDIA=m
CONFIG_SND_HDA_CODEC_SI3054=m
CONFIG_SND_HDA_SCODEC_CS35L41_I2C=m
CONFIG_SND_HDA_SCODEC_CS35L41_SPI=m
CONFIG_SND_HDA_SCODEC_CS35L56_I2C=m
CONFIG_SND_HDA_SCODEC_CS35L56_SPI=m
CONFIG_SND_HDA_SCODEC_TAS2781_I2C=m
CONFIG_SND_HDA_CIRRUS_SCODEC=m
CONFIG_SND_HDA_POWER_SAVE_DEFAULT=0
CONFIG_SND_AC97_CODEC=m
CONFIG_SND_INTEL8X0=m
CONFIG_SND_INTEL8X0M=m
CONFIG_SND_ENS1370=m
CONFIG_SND_ENS1371=m
CONFIG_SND_VIA82XX=m
CONFIG_SND_ATIIXP=m
CONFIG_SND_AU8810=m
CONFIG_SND_AU8820=m
CONFIG_SND_AU8830=m
CONFIG_SND_CA0106=m
CONFIG_SND_CMIPCI=m
CONFIG_SND_CS4281=m
CONFIG_SND_CS46XX=m
CONFIG_SND_EMU10K1=m
CONFIG_SND_ES1938=m
CONFIG_SND_ES1968=m
CONFIG_SND_FM801=m
CONFIG_SND_HDSP=m
CONFIG_SND_ICE1712=m
CONFIG_SND_ICE1724=m
CONFIG_SND_MAESTRO3=m
CONFIG_SND_OXYGEN=m
CONFIG_SND_VIRTUOSO=m
CONFIG_SND_YMFPCI=m
CONFIG_SND_VIRTIO=m
CONFIG_SND_INTEL_DSP_CONFIG=m
CONFIG_SND_INTEL_NHLT=y
CONFIG_SND_SOC=m
CONFIG_SND_SOC_ACPI=m
CONFIG_SND_SOC_ACPI_INTEL_MATCH=m
CONFIG_SND_SOC_HDAC_HDA=m
CONFIG_SND_SOC_HDAC_HDMI=m
CONFIG_SND_SOC_DMIC=m
CONFIG_SND_SOC_ES8316=m
CONFIG_SND_SOC_ES8326=m
CONFIG_SND_SOC_RT5640=m
CONFIG_SND_SOC_RT5645=m
CONFIG_SND_SOC_RT5651=m
CONFIG_SND_SOC_RT5682=m
CONFIG_SND_SOC_RT5682_I2C=m
CONFIG_SND_SOC_MAX98357A=m
CONFIG_SND_SOC_NAU8824=m
CONFIG_SND_SOC_NAU8825=m
CONFIG_SND_SOC_DA7219=m
CONFIG_SND_SOC_SOF_TOPLEVEL=y
CONFIG_SND_SOC_SOF=m
CONFIG_SND_SOC_SOF_PCI=m
CONFIG_SND_SOC_SOF_ACPI=m
CONFIG_SND_SOC_SOF_PROBE_WORK_QUEUE=y
CONFIG_SND_SOC_SOF_INTEL_TOPLEVEL=y
CONFIG_SND_SOC_SOF_INTEL_PCI=m
CONFIG_SND_SOC_SOF_INTEL_COMMON=m
CONFIG_SND_SOC_SOF_HDA_COMMON=m
CONFIG_SND_SOC_SOF_HDA_LINK=y
CONFIG_SND_SOC_SOF_HDA_AUDIO_CODEC=y
CONFIG_SND_SOC_SOF_HDA_MLINK=m
CONFIG_SND_SOC_SOF_BAYTRAIL=m
CONFIG_SND_SOC_SOF_BROADWELL=m
CONFIG_SND_SOC_SOF_MERRIFIELD=m
CONFIG_SND_SOC_SOF_APOLLOLAKE=m
CONFIG_SND_SOC_SOF_GEMINILAKE=m
CONFIG_SND_SOC_SOF_CANNONLAKE=m
CONFIG_SND_SOC_SOF_COFFEELAKE=m
CONFIG_SND_SOC_SOF_ICELAKE=m
CONFIG_SND_SOC_SOF_JASPERLAKE=m
CONFIG_SND_SOC_SOF_ELKHARTLAKE=m
CONFIG_SND_SOC_SOF_TIGERLAKE=m
CONFIG_SND_SOC_SOF_ALDERLAKE=m
CONFIG_SND_SOC_SOF_RAPTORLAKE=m
CONFIG_SND_SOC_SOF_METEORLAKE=m
CONFIG_SND_SOC_SOF_ARROWLAKE=m
CONFIG_SND_SOC_SOF_LUNARLAKE=m
CONFIG_SND_SOC_SOF_PANTHERLAKE=m
CONFIG_SND_SOC_SOF_SKYLAKE=m
CONFIG_SND_SOC_SOF_KABYLAKE=m
CONFIG_SND_SOC_SOF_INTEL_APL=m
CONFIG_SND_SOC_SOF_INTEL_CNL=m
CONFIG_SND_SOC_SOF_INTEL_ICL=m
CONFIG_SND_SOC_SOF_INTEL_TGL=m
CONFIG_SND_SOC_SOF_INTEL_MTL=m
CONFIG_SND_SOC_SOF_INTEL_LNL=m
CONFIG_SND_SOC_SOF_INTEL_PTL=m
CONFIG_SND_SOC_INTEL_SST_TOPLEVEL=y
CONFIG_SND_SOC_INTEL_CATPT=m
CONFIG_SND_SOC_INTEL_SKYLAKE=m
CONFIG_SND_SOC_INTEL_SKL=m
CONFIG_SND_SOC_INTEL_APL=m
CONFIG_SND_SOC_INTEL_KBL=m
CONFIG_SND_SOC_INTEL_GLK=m
CONFIG_SND_SOC_INTEL_CNL=m
CONFIG_SND_SOC_INTEL_CFL=m
CONFIG_SND_SOC_INTEL_AVS=m
CONFIG_SND_SOC_INTEL_MACH=y
CONFIG_SND_SOC_INTEL_USER_FRIENDLY_LONG_NAMES=y
CONFIG_SND_SOC_INTEL_SKL_HDA_DSP_GENERIC_MACH=m
CONFIG_SND_SOC_INTEL_SOF_REALTEK_COMMON=m
CONFIG_SND_SOC_INTEL_SOF_CIRRUS_COMMON=m
CONFIG_SND_SOC_INTEL_SOF_ES8336_MACH=m
CONFIG_SND_SOC_INTEL_SOF_RT5682_MACH=m
CONFIG_SND_SOC_INTEL_SOF_DA7219_MACH=m
CONFIG_SND_SOC_INTEL_SOF_CS42L42_MACH=m
CONFIG_SND_SOC_INTEL_SOF_NAU8825_MACH=m
CONFIG_SND_SOC_INTEL_BYTCR_RT5640_MACH=m
CONFIG_SND_SOC_INTEL_BYTCR_RT5651_MACH=m
CONFIG_SND_SOC_INTEL_CHT_BSW_RT5645_MACH=m
CONFIG_SND_SOC_INTEL_CHT_BSW_RT5672_MACH=m
CONFIG_SND_SOC_INTEL_SOUNDWIRE_SOF_MACH=m
CONFIG_SND_AMD_ACP_CONFIG=m
CONFIG_SND_SOC_AMD_ACP=m
CONFIG_SND_SOC_AMD_ACP3x=m
CONFIG_SND_SOC_AMD_RENOIR=m
CONFIG_SND_SOC_AMD_RENOIR_MACH=m
CONFIG_SND_SOC_AMD_ACP5x=m
CONFIG_SND_SOC_AMD_VANGOGH_MACH=m
CONFIG_SND_SOC_AMD_ACP6x=m
CONFIG_SND_SOC_AMD_YC_MACH=m
CONFIG_SND_SOC_AMD_RPL_ACP6x=m
CONFIG_SND_SOC_AMD_PS=m
CONFIG_SND_SOC_AMD_PS_MACH=m
CONFIG_SND_SOC_AMD_ACP_COMMON=m
CONFIG_SND_SOC_AMD_ACP_PCI=m
CONFIG_SND_SOC_AMD_LEGACY_MACH=m
CONFIG_SND_SOC_AMD_SOF_MACH=m
CONFIG_SND_SOC_SOF_AMD_TOPLEVEL=y
CONFIG_SND_SOC_SOF_AMD_COMMON=m
CONFIG_SND_SOC_SOF_AMD_RENOIR=m
CONFIG_SND_SOC_SOF_AMD_REMBRANDT=m
CONFIG_SND_SOC_SOF_AMD_VANGOGH=m
CONFIG_SND_SOC_SOF_AMD_ACP63=m
CONFIG_SND_SOC_SOF_AMD_ACP70=m
CONFIG_SOUNDWIRE=m
CONFIG_SOUNDWIRE_INTEL=m
CONFIG_SOUNDWIRE_AMD=m
CONFIG_SOUNDWIRE_CADENCE=m
# CONFIG_SND_FIREWIRE is not set
# CONFIG_SND_ISA is not set
# CONFIG_SND_SPI is not set
# CONFIG_SOUND_OSS_CORE is not set
# CONFIG_NFS_FS is not set
# CONFIG_NFSD is not set
# CONFIG_CIFS is not set
# CONFIG_SMB_SERVER is not set
# CONFIG_9P_FS is not set
# CONFIG_NET_VENDOR_MELLANOX is not set
# CONFIG_NET_VENDOR_QLOGIC is not set
# CONFIG_NET_VENDOR_CHELSIO is not set
# CONFIG_NET_VENDOR_CAVIUM is not set
# CONFIG_NET_VENDOR_NETRONOME is not set
# CONFIG_NET_VENDOR_SOLARFLARE is not set
# CONFIG_NET_VENDOR_MYRICOM is not set
# CONFIG_NET_VENDOR_EMULEX is not set
# CONFIG_NET_VENDOR_CISCO is not set
# CONFIG_NET_VENDOR_BROCADE is not set
CONFIG_NAMESPACES=y
CONFIG_UTS_NS=y
CONFIG_IPC_NS=y
CONFIG_USER_NS=y
CONFIG_PID_NS=y
CONFIG_NET_NS=y
CONFIG_CGROUPS=y
CONFIG_CGROUP_FREEZER=y
CONFIG_CGROUP_PIDS=y
CONFIG_CGROUP_DEVICE=y
CONFIG_CGROUP_CPUACCT=y
CONFIG_MEMCG=y
CONFIG_BLK_CGROUP=y
CONFIG_CGROUP_SCHED=y
CONFIG_CGROUP_BPF=y
CONFIG_BPF_SYSCALL=y
CONFIG_INOTIFY_USER=y
CONFIG_SIGNALFD=y
CONFIG_TIMERFD=y
CONFIG_EPOLL=y
CONFIG_FHANDLE=y
CONFIG_DMI=y
CONFIG_DMIID=y
CONFIG_AUTOFS_FS=y
CONFIG_CRYPTO_USER_API=y
CONFIG_CRYPTO_USER_API_HASH=y
CONFIG_SECCOMP=y
CONFIG_SECCOMP_FILTER=y
# CONFIG_SECURITY_SELINUX is not set
# CONFIG_SECURITY_APPARMOR is not set
CONFIG_PSI=y
CONFIG_MEMFD_CREATE=y
CONFIG_EFI=y
CONFIG_SYSVIPC=y
CONFIG_POSIX_MQUEUE=y
CONFIG_UNIX=y
CONFIG_INET=y
CONFIG_PCI=y
CONFIG_USB=y
CONFIG_USB_SUPPORT=y
CONFIG_DEVTMPFS=y
CONFIG_DEVTMPFS_MOUNT=y
CONFIG_TMPFS=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_TMPFS_XATTR=y
# Cargador de firmware comprimido (.zst / .xz)
CONFIG_FW_LOADER=y
CONFIG_FW_LOADER_COMPRESS=y
CONFIG_FW_LOADER_COMPRESS_ZSTD=y
CONFIG_FW_LOADER_COMPRESS_XZ=y
# ZRAM
CONFIG_ZSMALLOC=y
CONFIG_ZRAM=y
CONFIG_CRYPTO_LZ4=y
CONFIG_CRYPTO_ZSTD=y
CONFIG_ZRAM_BACKEND_LZ4=y
CONFIG_ZRAM_BACKEND_ZSTD=y
CONFIG_ZRAM_DEF_COMP_ZSTD=y
# FUSE para AppImages y NTFS-3G/GVFS
CONFIG_FUSE_FS=y
CONFIG_CUSE=y
# Live ISO / SquashFS / OverlayFS / Almacenamiento USB/SD/NVMe/SATA/Ventoy/VM
CONFIG_BLK_DEV_LOOP=y
CONFIG_BLK_DEV_LOOP_MIN_COUNT=8
CONFIG_MD=y
CONFIG_BLK_DEV_DM=y
CONFIG_SCSI_MOD=y
CONFIG_SCSI=y
CONFIG_BLK_DEV_SR=y
CONFIG_BLK_DEV_SD=y
CONFIG_CHR_DEV_SG=y
CONFIG_CDROM=y
CONFIG_ATA=y
CONFIG_ATA_SFF=y
CONFIG_ATA_BMDMA=y
CONFIG_ATA_GENERIC=y
CONFIG_ATA_PIIX=y
CONFIG_PATA_AMD=y
CONFIG_PATA_SIS=y
CONFIG_PATA_VIA=y
CONFIG_PATA_ATIIXP=y
CONFIG_PATA_OLDPIIX=y
CONFIG_PATA_LEGACY=y
CONFIG_SATA_AHCI=y
CONFIG_SATA_AHCI_PLATFORM=y
CONFIG_SATA_NV=y
CONFIG_SATA_VIA=y
CONFIG_SATA_SIS=y
CONFIG_SATA_SIL=y
CONFIG_SATA_SIL24=y
CONFIG_VMD=y
CONFIG_NVME_CORE=y
CONFIG_BLK_DEV_NVME=y
CONFIG_VIRTIO_PCI=y
CONFIG_VIRTIO_BLK=y
CONFIG_VIRTIO_SCSI=y
CONFIG_MMC=y
CONFIG_MMC_BLOCK=y
CONFIG_MMC_SDHCI=y
CONFIG_MMC_SDHCI_PCI=y
CONFIG_MMC_SDHCI_ACPI=y
CONFIG_MMC_SDHCI_PLTFM=y
CONFIG_MISC_RTSX_PCI=y
CONFIG_MISC_RTSX_USB=y
CONFIG_MMC_REALTEK_PCI=y
CONFIG_MMC_REALTEK_USB=y
CONFIG_USB_COMMON=y
CONFIG_USB_PCI=y
CONFIG_USB_XHCI_HCD=y
CONFIG_USB_XHCI_PCI=y
CONFIG_USB_XHCI_PLATFORM=y
CONFIG_USB_EHCI_HCD=y
CONFIG_USB_EHCI_PCI=y
CONFIG_USB_EHCI_HCD_PLATFORM=y
CONFIG_USB_OHCI_HCD=y
CONFIG_USB_OHCI_HCD_PCI=y
CONFIG_USB_UHCI_HCD=y
CONFIG_USB_STORAGE=y
CONFIG_USB_STORAGE_REALTEK=y
CONFIG_USB_STORAGE_DATAFAB=y
CONFIG_USB_STORAGE_FREECOM=y
CONFIG_USB_STORAGE_SDDR09=y
CONFIG_USB_STORAGE_SDDR55=y
CONFIG_USB_STORAGE_JUMPSHOT=y
CONFIG_USB_UAS=y
# Todos los sistemas de archivos para explorar/montar discos y memorias
CONFIG_ISO9660_FS=y
CONFIG_JOLIET=y
CONFIG_ZISOFS=y
CONFIG_UDF_FS=y
CONFIG_SQUASHFS=y
CONFIG_SQUASHFS_XATTR=y
CONFIG_SQUASHFS_ZLIB=y
CONFIG_SQUASHFS_LZ4=y
CONFIG_SQUASHFS_LZO=y
CONFIG_SQUASHFS_XZ=y
CONFIG_SQUASHFS_ZSTD=y
CONFIG_XZ_DEC=y
CONFIG_XZ_DEC_X86=y
CONFIG_XZ_DEC_BCJ=y
CONFIG_OVERLAY_FS=y
CONFIG_EXT2_FS=y
CONFIG_EXT3_FS=y
CONFIG_EXT4_FS=y
CONFIG_EXT4_FS_POSIX_ACL=y
CONFIG_VFAT_FS=y
CONFIG_MSDOS_FS=y
CONFIG_EXFAT_FS=y
CONFIG_NTFS3_FS=y
CONFIG_BTRFS_FS=y
CONFIG_XFS_FS=y
CONFIG_F2FS_FS=y
CONFIG_NLS_CODEPAGE_437=y
CONFIG_NLS_ISO8859_1=y
CONFIG_NLS_UTF8=y
# 3D DRM / KMS / Intel / AMD / VirtualBox / QEMU
CONFIG_AGP=y
CONFIG_AGP_INTEL=y
CONFIG_DRM=y
CONFIG_DRM_KMS_HELPER=y
CONFIG_DRM_FBDEV_EMULATION=y
CONFIG_SYSFB=y
CONFIG_SYSFB_SIMPLEFB=y
CONFIG_DRM_SIMPLEDRM=y
# CONFIG_DRM_NOUVEAU is not set
# CONFIG_DRM_XE is not set
CONFIG_DRM_I915=m
CONFIG_DRM_AMDGPU=m
# CONFIG_DRM_AMDGPU_SI is not set
# CONFIG_DRM_AMDGPU_CIK is not set
CONFIG_DRM_RADEON=m
CONFIG_DRM_VMWGFX=y
CONFIG_DRM_VBOXVIDEO=y
CONFIG_DRM_BOCHS=y
CONFIG_DRM_VIRTIO_GPU=y
CONFIG_FB=y
CONFIG_FB_VESA=y
CONFIG_FB_EFI=y
CONFIG_FB_SIMPLE=y
# Laptops: ACPI, Bateria, SBS, WMI, Brillo, Touchpad (LPSS/PinCtrl/I2C/SPI/Intel-THC/AMD-MP2/PS2/RMI4)
CONFIG_PNP=y
CONFIG_PNPACPI=y
CONFIG_ACPI=y
CONFIG_ACPI_AC=y
CONFIG_ACPI_BATTERY=y
CONFIG_ACPI_SBS=y
CONFIG_POWER_SUPPLY=y
CONFIG_BATTERY_SBS=y
CONFIG_ACPI_BUTTON=y
CONFIG_ACPI_VIDEO=y
CONFIG_ACPI_THERMAL=y
CONFIG_ACPI_WMI=y
CONFIG_ACPI_I2C_OPREGION=y
CONFIG_ACPI_LPIT=y
CONFIG_THERMAL=y
CONFIG_BACKLIGHT_CLASS_DEVICE=y
CONFIG_X86_PLATFORM_DEVICES=y
CONFIG_X86_INTEL_LPSS=y
CONFIG_IOSF_MBI=y
CONFIG_PMC_ATOM=y
CONFIG_COMMON_CLK=y
CONFIG_MFD_CORE=y
CONFIG_GPIOLIB=y
CONFIG_GPIO_ACPI=y
CONFIG_GPIOLIB_IRQCHIP=y
CONFIG_PINCTRL=y
CONFIG_PINCTRL_INTEL=y
CONFIG_PINCTRL_INTEL_PLATFORM=y
CONFIG_PINCTRL_LYNXPOINT=y
CONFIG_PINCTRL_BAYTRAIL=y
CONFIG_PINCTRL_CHERRYVIEW=y
CONFIG_PINCTRL_BROXTON=y
CONFIG_PINCTRL_GEMINILAKE=y
CONFIG_PINCTRL_JASPERLAKE=y
CONFIG_PINCTRL_ELKHARTLAKE=y
CONFIG_PINCTRL_EMMITSBURG=y
CONFIG_PINCTRL_LEWISBURG=y
CONFIG_PINCTRL_DENVERTON=y
CONFIG_PINCTRL_SUNRISEPOINT=y
CONFIG_PINCTRL_CANNONLAKE=y
CONFIG_PINCTRL_ICELAKE=y
CONFIG_PINCTRL_TIGERLAKE=y
CONFIG_PINCTRL_ALDERLAKE=y
CONFIG_PINCTRL_METEORLAKE=y
CONFIG_PINCTRL_AMD=y
CONFIG_MFD_INTEL_LPSS=y
CONFIG_MFD_INTEL_LPSS_ACPI=y
CONFIG_MFD_INTEL_LPSS_PCI=y
CONFIG_I2C=y
CONFIG_I2C_CHARDEV=y
CONFIG_I2C_MUX=y
CONFIG_I2C_SMBUS=y
CONFIG_I2C_DESIGNWARE_CORE=y
CONFIG_I2C_DESIGNWARE_PLATFORM=y
CONFIG_I2C_DESIGNWARE_PCI=y
CONFIG_I2C_DESIGNWARE_BAYTRAIL=y
CONFIG_I2C_I801=y
CONFIG_I2C_ISMT=y
CONFIG_I2C_PIIX4=y
CONFIG_I2C_NFORCE2=y
CONFIG_I2C_AMD_MP2=y
CONFIG_I2C_AMD_ASF=m
CONFIG_SPI_PXA2XX=y
CONFIG_SPI_PXA2XX_PCI=y
CONFIG_SPI_DESIGNWARE=y
CONFIG_SPI_DW_PCI=y
CONFIG_SPI_DW_MMIO=y
CONFIG_SPI_AMD=y
CONFIG_SPI_HID_APPLE=m
CONFIG_INTEL_THC_HID=y
CONFIG_INTEL_QUICKI2C=y
CONFIG_INTEL_QUICKSPI=y
CONFIG_INTEL_ISH_HID=m
CONFIG_AMD_SFH_HID=m
CONFIG_SURFACE_HID=m
CONFIG_HID_SUPPORT=y
CONFIG_HID=y
CONFIG_HIDRAW=y
CONFIG_UHID=y
CONFIG_USB_HID=y
CONFIG_HID_GENERIC=y
CONFIG_HID_MULTITOUCH=y
CONFIG_HID_ELAN=y
CONFIG_HID_ALPS=y
CONFIG_HID_RMI=y
CONFIG_HID_ASUS=y
CONFIG_HID_LENOVO=y
CONFIG_HID_ITE=y
CONFIG_HID_MICROSOFT=y
CONFIG_HID_APPLE=m
CONFIG_HID_GOODIX_SPI=m
CONFIG_I2C_HID=y
CONFIG_I2C_HID_CORE=y
CONFIG_I2C_HID_ACPI=y
CONFIG_I2C_HID_OF=m
CONFIG_INPUT_EVDEV=y
CONFIG_INPUT_MOUSEDEV=y
CONFIG_INPUT_UINPUT=y
CONFIG_INPUT_MISC=y
CONFIG_INPUT_SPARSEKMAP=m
CONFIG_SERIO=y
CONFIG_SERIO_I8042=y
CONFIG_SERIO_LIBPS2=y
CONFIG_SERIO_SERPORT=y
CONFIG_SERIO_RAW=m
CONFIG_KEYBOARD_ATKBD=y
CONFIG_INPUT_MOUSE=y
CONFIG_MOUSE_PS2=y
CONFIG_MOUSE_PS2_ALPS=y
CONFIG_MOUSE_PS2_LOGIPS2PP=y
CONFIG_MOUSE_PS2_SYNAPTICS=y
CONFIG_MOUSE_PS2_SYNAPTICS_SMBUS=y
CONFIG_MOUSE_PS2_CYPRESS=y
CONFIG_MOUSE_PS2_LIFEBOOK=y
CONFIG_MOUSE_PS2_TRACKPOINT=y
CONFIG_MOUSE_PS2_ELANTECH=y
CONFIG_MOUSE_PS2_ELANTECH_SMBUS=y
CONFIG_MOUSE_PS2_FOCALTECH=y
CONFIG_MOUSE_PS2_BYD=y
CONFIG_MOUSE_PS2_SENTELIC=y
CONFIG_MOUSE_PS2_VMMOUSE=y
CONFIG_MOUSE_ELAN_I2C=y
CONFIG_MOUSE_ELAN_I2C_I2C=y
CONFIG_MOUSE_ELAN_I2C_SMBUS=y
CONFIG_MOUSE_SYNAPTICS_I2C=y
CONFIG_MOUSE_SYNAPTICS_USB=m
CONFIG_MOUSE_CYAPA=y
CONFIG_MOUSE_APPLETOUCH=m
CONFIG_MOUSE_BCM5974=m
CONFIG_RMI4_CORE=y
CONFIG_RMI4_I2C=y
CONFIG_RMI4_SMB=y
CONFIG_RMI4_SPI=m
CONFIG_RMI4_F03=y
CONFIG_RMI4_F11=y
CONFIG_RMI4_F12=y
CONFIG_RMI4_F30=y
CONFIG_RMI4_F34=y
CONFIG_RMI4_F54=y
CONFIG_RMI4_F55=y
CONFIG_INPUT_TOUCHSCREEN=y
CONFIG_TOUCHSCREEN_ELAN=m
CONFIG_TOUCHSCREEN_GOODIX=m
CONFIG_INTEL_HID_EVENT=m
CONFIG_INTEL_VBTN=m
CONFIG_ASUS_WMI=m
CONFIG_ASUS_NB_WMI=m
CONFIG_DELL_WMI=m
CONFIG_DELL_LAPTOP=m
CONFIG_DELL_SMBIOS=m
CONFIG_DELL_SMBIOS_WMI=y
CONFIG_DELL_SMBIOS_SMM=y
CONFIG_HP_WMI=m
CONFIG_THINKPAD_ACPI=m
CONFIG_IDEAPAD_LAPTOP=m
CONFIG_ACER_WMI=m
CONFIG_MSI_WMI=m
CONFIG_MSI_LAPTOP=m
# Red Ethernet y WiFi (Intel, Realtek rtw88/rtw89/rtlwifi, Atheros, Broadcom, MediaTek, Ralink)
CONFIG_NET=y
CONFIG_NETDEVICES=y
CONFIG_E1000=y
CONFIG_E1000E=y
CONFIG_PCNET32=y
CONFIG_VIRTIO_NET=y
CONFIG_R8169=y
CONFIG_IGB=y
CONFIG_TG3=y
CONFIG_RFKILL=y
CONFIG_RFKILL_INPUT=y
CONFIG_WIRELESS=y
CONFIG_WEXT_CORE=y
CONFIG_WEXT_PROC=y
CONFIG_CFG80211=y
CONFIG_CFG80211_WEXT=y
CONFIG_MAC80211=y
CONFIG_WLAN=y
CONFIG_WLAN_VENDOR_INTEL=y
CONFIG_IWLWIFI=m
CONFIG_IWLMVM=m
CONFIG_IWLDVM=m
CONFIG_IWLMLD=m
CONFIG_WLAN_VENDOR_REALTEK=y
CONFIG_RTW88=m
CONFIG_RTW88_PCI=m
CONFIG_RTW88_USB=m
CONFIG_RTW88_8822BE=m
CONFIG_RTW88_8822CE=m
CONFIG_RTW88_8723DE=m
CONFIG_RTW88_8821CE=m
CONFIG_RTW88_8821CU=m
CONFIG_RTW88_8822BU=m
CONFIG_RTW88_8822CU=m
CONFIG_RTW88_8723DU=m
CONFIG_RTW89=m
CONFIG_RTW89_PCI=m
CONFIG_RTW89_8851BE=m
CONFIG_RTW89_8852AE=m
CONFIG_RTW89_8852BE=m
CONFIG_RTW89_8852CE=m
CONFIG_RTW89_8922AE=m
CONFIG_RTL_CARDS=m
CONFIG_RTL8192CE=m
CONFIG_RTL8192SE=m
CONFIG_RTL8192DE=m
CONFIG_RTL8723AE=m
CONFIG_RTL8723BE=m
CONFIG_RTL8188EE=m
CONFIG_RTL8192EE=m
CONFIG_RTL8821AE=m
CONFIG_RTL8192CU=m
CONFIG_RTL8XXXU=m
CONFIG_RTL8XXXU_UNTESTED=y
CONFIG_WLAN_VENDOR_ATH=y
CONFIG_ATH_COMMON=m
CONFIG_ATH9K=m
CONFIG_ATH9K_HTC=m
CONFIG_ATH10K=m
CONFIG_ATH10K_PCI=m
CONFIG_ATH11K=m
CONFIG_ATH11K_PCI=m
CONFIG_ATH12K=m
CONFIG_WLAN_VENDOR_BROADCOM=y
CONFIG_B43=m
CONFIG_B43_PCI_AUTOSELECT=y
CONFIG_B43_SSB=y
CONFIG_BRCMUTIL=m
CONFIG_BRCMSMAC=m
CONFIG_BRCMFMAC=m
CONFIG_BRCMFMAC_PCIE=m
CONFIG_BRCMFMAC_USB=m
CONFIG_WLAN_VENDOR_MEDIATEK=y
CONFIG_MT76_CORE=m
CONFIG_MT7601U=m
CONFIG_MT76x2E=m
CONFIG_MT76x2U=m
CONFIG_MT7921E=m
CONFIG_MT7921U=m
CONFIG_MT7925E=m
CONFIG_WLAN_VENDOR_RALINK=y
CONFIG_RT2X00=m
CONFIG_RT2800PCI=m
CONFIG_RT2800USB=m
CONFIG_WLAN_VENDOR_MARVELL=y
CONFIG_MWIFIEX=m
CONFIG_MWIFIEX_PCIE=m
CONFIG_MWIFIEX_USB=m
# Bluetooth + OBEX + UART/SDIO + Criptografia requerida por BlueZ
CONFIG_SERIAL_DEV_BUS=y
CONFIG_SERIAL_DEV_CTRL_TTYPORT=y
CONFIG_CRYPTO_AES=y
CONFIG_CRYPTO_CCM=y
CONFIG_CRYPTO_CMAC=y
CONFIG_CRYPTO_ECB=y
CONFIG_CRYPTO_ECDH=y
CONFIG_CRYPTO_USER_API_SKCIPHER=y
CONFIG_CRC16=y
CONFIG_BT=m
CONFIG_BT_BREDR=y
CONFIG_BT_RFCOMM=y
CONFIG_BT_RFCOMM_TTY=y
CONFIG_BT_BNEP=y
CONFIG_BT_BNEP_MC_FILTER=y
CONFIG_BT_BNEP_PROTO_FILTER=y
CONFIG_BT_HIDP=y
CONFIG_BT_LE=y
CONFIG_BT_HCIBTUSB=m
CONFIG_BT_HCIBTUSB_BCM=y
CONFIG_BT_HCIBTUSB_RTL=y
CONFIG_BT_HCIBTUSB_MTK=y
CONFIG_BT_HCIBTSDIO=m
CONFIG_BT_HCIUART=m
CONFIG_BT_HCIUART_SERDEV=y
CONFIG_BT_HCIUART_H4=y
CONFIG_BT_HCIUART_BCSP=y
CONFIG_BT_HCIUART_ATH3K=y
CONFIG_BT_HCIUART_INTEL=y
CONFIG_BT_HCIUART_BCM=y
CONFIG_BT_HCIUART_RTL=y
CONFIG_BT_HCIUART_QCA=y
CONFIG_BT_HCIUART_MRVL=y
CONFIG_BT_ATH3K=m
CONFIG_BT_HCIBCM203X=m
CONFIG_BT_HCIBPA10X=m
CONFIG_BT_HCIBFUSB=m
CONFIG_BT_INTEL=m
CONFIG_BT_BCM=m
CONFIG_BT_RTL=m
CONFIG_BT_QCA=m
CONFIG_BT_MRVL=m
CONFIG_BT_MRVL_SDIO=m
CONFIG_BT_MTK=m
CONFIG_BT_MTKSDIO=m
CONFIG_BT_MTKUART=m
KCFG

    if [ "$arch" = "x86" ]; then
        cat <<'K32' >> "$frag"
# CONFIG_DRM_AMDGPU is not set
K32
    fi
    if [ "$FAST_KERNEL" -eq 1 ]; then
        cat <<'KFAST' >> "$frag"
# CONFIG_DRM_NOUVEAU is not set
# CONFIG_DRM_I915 is not set
# CONFIG_DRM_AMDGPU is not set
# CONFIG_DRM_RADEON is not set
KFAST
    fi

    mkdir -p "$CACHE_DIR/ccache"
    if host_has_kernel_toolchain; then
        local make_cc=()
        if command -v ccache >/dev/null 2>&1; then
            export CCACHE_DIR="$CACHE_DIR/ccache"
            export CCACHE_MAXSIZE="2G"
            make_cc=("CC=ccache ${k_cross}gcc" "HOSTCC=ccache gcc")
        fi
        make -C "$k_src" O="$k_build" ARCH="$k_arch" CROSS_COMPILE="$k_cross" "${k_arch}_defconfig"
        ARCH="$k_arch" "$k_src/scripts/kconfig/merge_config.sh" -m -O "$k_build" "$k_build/.config" "$frag"
        make -C "$k_src" O="$k_build" ARCH="$k_arch" CROSS_COMPILE="$k_cross" olddefconfig
        make -C "$k_src" O="$k_build" ARCH="$k_arch" CROSS_COMPILE="$k_cross" KCFLAGS="-pipe" ${make_cc[@]+"${make_cc[@]}"} -j"$JOBS" bzImage modules
    else
        warn "El host no tiene toolchain/cabeceras C completas (ej. sys/types.h / libssl-dev / libelf-dev)."
        log "Compilando Kernel $KERNEL_VERSION ($arch) dentro del entorno aislado Debian 13 ($arch)..."
        prepare_debian_builder "$arch"
        sudo rm -rf "$k_build/Makefile" "$k_build/scripts" "$k_build/source"
        sudo mkdir -p "$BUILDER_DIR/work/src" "$BUILDER_DIR/work/build" "$BUILDER_DIR/work/ccache"
        mount_chroot_fs "$BUILDER_DIR"
        sudo mount --bind "$k_src" "$BUILDER_DIR/work/src"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/src")
        sudo mount --bind "$k_build" "$BUILDER_DIR/work/build"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/build")
        sudo mount --bind "$CACHE_DIR/ccache" "$BUILDER_DIR/work/ccache"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/ccache")
        sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$BUILDER_DIR" /bin/bash -e -c "
            export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
            export CCACHE_DIR=/work/ccache CCACHE_MAXSIZE=2G
            cc_args=''
            command -v ccache >/dev/null 2>&1 && cc_args=\"CC='ccache gcc' HOSTCC='ccache gcc'\"
            make -C /work/src O=/work/build ARCH='${k_arch}' '${k_arch}_defconfig'
            ARCH='${k_arch}' /work/src/scripts/kconfig/merge_config.sh -m -O /work/build /work/build/.config /work/build/flatos.fragment
            make -C /work/src O=/work/build ARCH='${k_arch}' olddefconfig
            eval make -C /work/src O=/work/build ARCH='${k_arch}' KCFLAGS=-pipe \$cc_args -j'${JOBS}' bzImage modules
        "
        cleanup_mounts
    fi

    touch "$k_done"
    ok "Kernel $KERNEL_VERSION ($arch) compilado correctamente."
}

# --- 4. Construir RootFS Debian 13 Trixie + Fluxbox + Modulos ----------------
build_rootfs_arch() {
    local arch="$1"
    cleanup_legacy_alpine_cache
    local deb_arch
    local rootfs="$BUILD_DIR/rootfs-${arch}"
    local k_build="$BUILD_DIR/kernel-${arch}-${KERNEL_VERSION}"
    local k_src="$CACHE_DIR/linux-${KERNEL_VERSION}"
    local k_arch k_cross="" chroot_prefix=()

    if [ "$arch" = "x86" ]; then
        deb_arch="i386"
        k_arch="i386"
        if command -v i686-linux-gnu-gcc >/dev/null 2>&1; then
            k_cross="i686-linux-gnu-"
        else
            k_cross=""
        fi
        if command -v linux32 >/dev/null 2>&1; then
            chroot_prefix=(linux32)
        elif command -v setarch >/dev/null 2>&1; then
            chroot_prefix=(setarch i386)
        else
            chroot_prefix=()
        fi
    else
        deb_arch="amd64"
        k_arch="x86_64"; k_cross=""; chroot_prefix=()
    fi

    if [ "$CLEAN_ROOTFS" -eq 1 ] && [ -d "$rootfs" ]; then
        sudo rm -rf "$rootfs"
    fi

    if [ -d "$rootfs/etc/apt" ] && [ ! -f "$rootfs/etc/debian_version" ]; then
        sudo rm -rf "$rootfs"
    elif [ -d "$rootfs" ] && [ ! -f "$rootfs/etc/debian_version" ]; then
        warn "Eliminando rootfs previo incompatible ($rootfs) para construir Debian 13 ($deb_arch) limpio..."
        sudo rm -rf "$rootfs"
    fi

    log "4/5 Configurando Debian 13 $DEBIAN_SUITE ($deb_arch / $arch) con Fluxbox..."
    if [ ! -f "$rootfs/etc/debian_version" ] || [ ! -x "$rootfs/usr/bin/apt-get" ]; then
        sudo rm -rf "$rootfs"
        mkdir -p "$rootfs"
        run_debootstrap_target "$deb_arch" "$rootfs" "systemd,systemd-sysv,udev,dbus,ca-certificates,gnupg,sudo,apt-utils"
    fi

    sync_chroot_resolv_conf "$rootfs"
    sudo mkdir -p "$rootfs/etc/apt/apt.conf.d" "$rootfs/etc/apt/sources.list.d" "$rootfs/etc/apt/preferences.d" "$rootfs/usr/sbin"
    sudo tee "$rootfs/etc/apt/sources.list" >/dev/null <<APT_SRC
deb $DEBIAN_MIRROR $DEBIAN_SUITE main contrib non-free non-free-firmware
deb $DEBIAN_MIRROR ${DEBIAN_SUITE}-updates main contrib non-free non-free-firmware
deb $DEBIAN_SECURITY_MIRROR ${DEBIAN_SUITE}-security main contrib non-free non-free-firmware
APT_SRC
    if [ "$KERNEL_MODE" = "prebuilt" ] && [ "$deb_arch" = "i386" ]; then
        sudo tee "$rootfs/etc/apt/sources.list.d/bookworm-kernel.list" >/dev/null <<APT_BW
deb $DEBIAN_MIRROR bookworm main non-free-firmware
deb $DEBIAN_MIRROR bookworm-updates main non-free-firmware
deb $DEBIAN_SECURITY_MIRROR bookworm-security main non-free-firmware
APT_BW
        sudo tee "$rootfs/etc/apt/preferences.d/99bookworm-kernel" >/dev/null <<'APT_PIN'
Package: linux-image-686 linux-image-686-pae linux-image-6.1*
Pin: release n=bookworm
Pin-Priority: 600

Package: linux-image-686 linux-image-686-pae linux-image-6.1*
Pin: release n=bookworm-updates
Pin-Priority: 600

Package: linux-image-686 linux-image-686-pae linux-image-6.1*
Pin: release n=bookworm-security
Pin-Priority: 600

Package: *
Pin: release n=bookworm
Pin-Priority: 50

Package: *
Pin: release n=bookworm-updates
Pin-Priority: 50

Package: *
Pin: release n=bookworm-security
Pin-Priority: 50
APT_PIN
    else
        sudo rm -f "$rootfs/etc/apt/sources.list.d/bookworm-kernel.list" "$rootfs/etc/apt/preferences.d/99bookworm-kernel"
    fi
    sudo mkdir -p "$rootfs/etc/dpkg/dpkg.cfg.d"
    sudo tee "$rootfs/etc/dpkg/dpkg.cfg.d/01_nodoc" >/dev/null <<'NODOC_EOF'
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/gtk-doc/*
path-exclude=/usr/share/groff/*
path-exclude=/usr/share/lintian/*
path-exclude=/usr/share/linda/*
path-exclude=/usr/share/locale/*
path-include=/usr/share/locale/en*
path-include=/usr/share/locale/es*
path-include=/usr/share/locale/pt*
path-include=/usr/share/locale/fr*
path-include=/usr/share/locale/de*
path-include=/usr/share/locale/it*
path-include=/usr/share/locale/nl*
path-include=/usr/share/locale/pl*
path-include=/usr/share/locale/tr*
path-include=/usr/share/locale/ru*
path-include=/usr/share/locale/locale.alias
path-exclude=/usr/share/help/*
path-include=/usr/share/help/C/*
path-include=/usr/share/help/en*
path-include=/usr/share/help/es*
path-include=/usr/share/help/pt*
path-include=/usr/share/help/fr*
path-include=/usr/share/help/de*
path-include=/usr/share/help/it*
path-include=/usr/share/help/nl*
path-include=/usr/share/help/pl*
path-include=/usr/share/help/tr*
path-include=/usr/share/help/ru*
path-exclude=/usr/share/zoneinfo/right/*
path-exclude=/usr/share/zoneinfo/posix/*
path-exclude=/usr/share/bash-completion/*
path-exclude=/usr/share/zsh/*
path-exclude=/usr/share/fish/*
path-exclude=/usr/share/themes/HighContrast/*
path-exclude=/usr/share/icons/Adwaita/512x512/*
path-exclude=/usr/share/icons/Adwaita/256x256/*
path-exclude=/usr/share/icons/Adwaita/96x96/*
path-exclude=/usr/share/icons/Adwaita/64x64/*
path-exclude=/usr/share/icons/Adwaita/cursors/*
NODOC_EOF
    sudo tee "$rootfs/etc/apt/apt.conf.d/99flatos" >/dev/null <<'APT_CONF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Retries "3";
APT_CONF

    local grub_efi_pkg="grub-efi-ia32-bin"
    local amdgpu_drm_pkg=""
    if [ "$deb_arch" = "amd64" ]; then
        grub_efi_pkg="grub-efi-amd64-bin"
        amdgpu_drm_pkg="libdrm-amdgpu1"
    fi
    local base_pkgs="systemd systemd-sysv systemd-timesyncd udev kmod kbd dbus dbus-x11 polkitd udisks2 gvfs gvfs-daemons sudo passwd login util-linux pciutils usbutils busybox-static bash grep file curl wget jq ca-certificates procps psmisc locales tzdata attr xserver-xorg-core xinit x11-xserver-utils x11-utils xinput xauth xserver-xorg-input-libinput xserver-xorg-video-vmware xserver-xorg-video-vesa xserver-xorg-video-fbdev fluxbox tint2 pcmanfm fonts-dejavu-core hicolor-icon-theme xdotool xterm conky-std dialog yad feh scrot ffmpeg alsa-utils alsa-ucm-conf libasound2t64 bluez bluez-obexd libglib2.0-bin fuse3 squashfuse squashfs-tools parted e2fsprogs dosfstools exfatprogs ntfs-3g grub2-common grub-pc-bin desktop-file-utils shared-mime-info network-manager wpasupplicant iw wireless-regdb rfkill cbatticon"
    local opt_pkgs="libfuse2t64 librsvg2-common libfm-modules obexftp zstd lz4 xz-utils zip unzip $grub_efi_pkg libnss3 libnspr4 libasound2-plugins libpulse0 alsa-topology-conf alsa-firmware-loaders libgtk-3-0t64 libglib2.0-0t64 libgdk-pixbuf-2.0-0 libdbus-glib-1-2 libsecret-1-0 libnotify4 libatk1.0-0 libdrm2 libdrm-intel1 $amdgpu_drm_pkg libdrm-radeon1 libxkbcommon0 libxkbcommon-x11-0 libxshmfence1 libxss1 libxtst6 libxcomposite1 libxdamage1 libxrandr2 libxcursor1 libxi6 libxinerama1 libxxf86vm1 libxcb-icccm4 libxcb-image0 libxcb-keysyms1 libxcb-render-util0 libxcb-xinerama0 libxcb-cursor0 libxslt1.1 libsqlite3-0 libgcrypt20 libgpg-error0 libstdc++6 libgomp1 libatomic1 libbsd0 upower acpi firmware-linux-free firmware-iwlwifi firmware-realtek firmware-atheros firmware-brcm80211 firmware-mediatek firmware-sof-signed firmware-intel-sound firmware-cirrus bluez-firmware"
    local pkg_hash
    pkg_hash="$(printf '%s|%s|%s|%s|deb13-v13-audio-alsa-sof-firmware' "$DEBIAN_SUITE" "$KERNEL_MODE" "$base_pkgs" "$opt_pkgs" | sha256sum | awk '{print $1}')"

    if [ ! -f "$rootfs/.pkgs-hash" ] || [ "$(cat "$rootfs/.pkgs-hash" 2>/dev/null)" != "$pkg_hash" ]; then
        sudo mkdir -p "$rootfs/tmp"
        sudo tee "$rootfs/usr/sbin/policy-rc.d" >/dev/null <<'PRCD_EOF'
#!/bin/sh
exit 101
PRCD_EOF
        sudo chmod 755 "$rootfs/usr/sbin/policy-rc.d"
        mount_chroot_fs "$rootfs"
        sudo ${chroot_prefix[@]+"${chroot_prefix[@]}"} chroot "$rootfs" env K_MODE="$KERNEL_MODE" D_ARCH="$deb_arch" /bin/bash -e <<CHROOT_PKGS
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
for _try in 1 2 3; do
    apt-get update && break
    sleep 2
done
apt-get install -y --no-install-recommends $base_pkgs
command -v conky >/dev/null 2>&1 || apt-get install -y --no-install-recommends conky || true
if [ "\$K_MODE" = "prebuilt" ]; then
    echo "Descargando e instalando kernel precompilado oficial de Debian (\$D_ARCH)..."
    if [ "\$D_ARCH" = "amd64" ]; then
        apt-get install -y --no-install-recommends linux-image-amd64
    else
        if apt-cache show linux-image-686 >/dev/null 2>&1; then
            apt-get install -y --no-install-recommends linux-image-686
        else
            apt-get install -y --no-install-recommends linux-image-686-pae
        fi
    fi
    rm -f /boot/initrd.img-* /initrd.img /initrd.img.old 2>/dev/null || true
else
    old_kpkgs=\$(dpkg-query -W -f='\${Package}\n' 'linux-image-*' 2>/dev/null || true)
    [ -n "\$old_kpkgs" ] && apt-get purge -y --auto-remove \$old_kpkgs >/dev/null 2>&1 || true
    rm -f /boot/vmlinuz-* /boot/initrd.img-* /boot/System.map-* /boot/config-* /vmlinuz* /initrd.img* 2>/dev/null || true
fi
avail_opts=""
for opt_pkg in $opt_pkgs; do
    if apt-cache policy "\$opt_pkg" 2>/dev/null | grep -qE 'Candidate: [^(]'; then
        avail_opts="\$avail_opts \$opt_pkg"
    fi
done
if [ -n "\$avail_opts" ]; then
    if ! apt-get install -y --no-install-recommends \$avail_opts; then
        for opt_pkg in \$avail_opts; do
            apt-get install -y --no-install-recommends "\$opt_pkg" || true
        done
    fi
fi
purge_list=""
for unwanted_pkg in zenity libgtk-4-1 libgtk-4-common libadwaita-1-0 gvfs-fuse libgtk2.0-0t64 pulseaudio pulseaudio-utils tango-icon-theme exfat-fuse fuse-overlayfs mesa-utils xserver-xorg-video-nouveau libdrm-nouveau2 libglu1-mesa; do
    if dpkg-query -W -f='\${Status}' "\$unwanted_pkg" 2>/dev/null | grep -q 'install ok installed'; then
        purge_list="\$purge_list \$unwanted_pkg"
    fi
done
if [ -n "\$purge_list" ]; then
    apt-get purge -y \$purge_list >/dev/null 2>&1 || true
fi
for req_cmd in Xorg fluxbox tint2 pcmanfm yad xterm dbus-launch; do
    if ! command -v "\$req_cmd" >/dev/null 2>&1; then
        echo "AVISO: falta \$req_cmd; instalando paquetes esenciales de escritorio..."
        apt-get install -y --no-install-recommends xserver-xorg-core fluxbox tint2 pcmanfm yad xterm dbus-x11
        break
    fi
done
for req_cmd in Xorg fluxbox tint2 pcmanfm yad xterm dbus-launch; do
    if ! command -v "\$req_cmd" >/dev/null 2>&1; then
        echo "ERROR CRITICO: falta el binario \$req_cmd en rootfs." >&2
        exit 1
    fi
done
rm -f /usr/local/bin/flatos-3d-demo /usr/local/bin/flatos-gpu-demo /usr/share/applications/flatos-3d.desktop /etc/X11/xorg.conf.d/10-flatos-gpu.conf /etc/modprobe.d/flatos-gpu.conf 2>/dev/null || true

# Generar 10 locales UTF-8 y establecer Ingles (en_US.UTF-8) por defecto
rm -f /usr/lib/locale/locale-archive 2>/dev/null || true
if [ -f /etc/locale.gen ]; then
    printf 'en_US.UTF-8 UTF-8\nes_ES.UTF-8 UTF-8\npt_BR.UTF-8 UTF-8\nfr_FR.UTF-8 UTF-8\nde_DE.UTF-8 UTF-8\nit_IT.UTF-8 UTF-8\nnl_NL.UTF-8 UTF-8\npl_PL.UTF-8 UTF-8\ntr_TR.UTF-8 UTF-8\nru_RU.UTF-8 UTF-8\n' > /etc/locale.gen
    locale-gen 2>/dev/null || true
fi
printf 'LANG=en_US.UTF-8\n' > /etc/default/locale
printf 'en\n' > /etc/flatos-lang

for ql in /usr/lib/*/gdk-pixbuf-2.0/*/gdk-pixbuf-query-loaders /usr/lib/gdk-pixbuf-2.0/gdk-pixbuf-query-loaders; do
    [ -x "\$ql" ] && "\$ql" --update-cache 2>/dev/null || true
done
gtk-update-icon-cache -f /usr/share/icons/Adwaita 2>/dev/null || true
gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true
update-desktop-database /usr/share/applications 2>/dev/null || true
echo "flatos" > /etc/hostname
echo "root:flatos" | chpasswd
groupadd -f wheel 2>/dev/null || true
mkdir -p /etc/sudoers.d
printf 'Defaults env_keep += "DISPLAY XAUTHORITY XDG_RUNTIME_DIR GDK_BACKEND QT_QPA_PLATFORM LANG LC_ALL"\n%%sudo ALL=(ALL:ALL) NOPASSWD: ALL\n%%wheel ALL=(ALL:ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/flatos
chmod 440 /etc/sudoers.d/flatos
if ! id flatos >/dev/null 2>&1; then
    useradd -m -s /bin/bash flatos
fi
for g in sudo wheel adm audio video plugdev netdev input disk cdrom render bluetooth lp; do
    grep -q "^\${g}:" /etc/group && usermod -aG "\$g" flatos 2>/dev/null || true
done
echo "flatos:flatos" | chpasswd
if [ ! -f /etc/flatos-autologin ]; then
    echo "flatos" > /etc/flatos-autologin
fi

# Reducir peso conservando los 10 idiomas soportados y firmware de audio/WiFi/BT
if [ -d /usr/share/locale ]; then
    find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name 'es*' ! -name 'pt*' ! -name 'fr*' ! -name 'de*' ! -name 'it*' ! -name 'nl*' ! -name 'pl*' ! -name 'tr*' ! -name 'ru*' ! -name 'locale.alias' -exec rm -rf {} + 2>/dev/null || true
fi
if [ -d /usr/share/help ]; then
    find /usr/share/help -mindepth 1 -maxdepth 1 ! -name 'C' ! -name 'en*' ! -name 'es*' ! -name 'pt*' ! -name 'fr*' ! -name 'de*' ! -name 'it*' ! -name 'nl*' ! -name 'pl*' ! -name 'tr*' ! -name 'ru*' -exec rm -rf {} + 2>/dev/null || true
fi
if [ -d /usr/share/i18n/charmaps ]; then
    find /usr/share/i18n/charmaps -mindepth 1 -maxdepth 1 ! -name 'UTF-8*' -exec rm -rf {} + 2>/dev/null || true
fi
if [ -d /usr/share/i18n/locales ]; then
    find /usr/share/i18n/locales -mindepth 1 -maxdepth 1 ! -name 'en_*' ! -name 'es_*' ! -name 'pt_*' ! -name 'fr_*' ! -name 'de_*' ! -name 'it_*' ! -name 'nl_*' ! -name 'pl_*' ! -name 'tr_*' ! -name 'ru_*' ! -name 'i18n*' ! -name 'iso*' ! -name 'translit*' ! -name 'C' ! -name 'POSIX' -exec rm -rf {} + 2>/dev/null || true
fi
if [ -d /usr/share/X11/locale ]; then
    find /usr/share/X11/locale -mindepth 1 -maxdepth 1 ! -name 'C' ! -name 'en_US.UTF-8' ! -name 'iso8859-*' ! -name 'compose.dir' ! -name 'locale.*' -exec rm -rf {} + 2>/dev/null || true
fi
rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/* /usr/share/gtk-doc/* /usr/share/groff/* /usr/share/lintian/* /usr/share/linda/* \
    /usr/share/zoneinfo/right /usr/share/zoneinfo/posix /usr/share/bash-completion/* /usr/share/zsh/* /usr/share/fish/* \
    /usr/share/icons/Adwaita/512x512 /usr/share/icons/Adwaita/256x256 /usr/share/icons/Adwaita/96x96 /usr/share/icons/Adwaita/64x64 /usr/share/icons/Adwaita/cursors \
    /usr/share/themes/HighContrast /usr/lib/firmware/nvidia /usr/lib/firmware/netronome /usr/lib/firmware/qlogic /usr/lib/firmware/mellanox \
    /usr/lib/firmware/liquidio /usr/lib/firmware/qed /var/cache/debconf/*-old /var/log/*.log /var/log/apt/* 2>/dev/null || true
for mroot in /usr/lib/modules /lib/modules; do
    [ -d "\$mroot" ] || continue
    for kdir in "\$mroot"/*; do
        [ -d "\$kdir/kernel" ] || continue
        for sub in \
            drivers/infiniband drivers/isdn drivers/media/dvb-core drivers/media/dvb-frontends \
            drivers/media/tuners drivers/media/radio drivers/media/rc drivers/media/pci \
            drivers/net/hamradio drivers/net/wan drivers/net/can \
            drivers/net/ethernet/mellanox drivers/net/ethernet/qlogic drivers/net/ethernet/broadcom/bnx2x \
            drivers/net/ethernet/chelsio drivers/net/ethernet/intel/ice drivers/net/ethernet/cavium \
            drivers/iio drivers/target drivers/fpga drivers/accel \
            drivers/scsi/lpfc drivers/scsi/qla2xxx drivers/scsi/qla4xxx drivers/scsi/bfa drivers/scsi/fnic drivers/scsi/csiostor \
            sound/pci/asihpi; do
            rm -rf "\$kdir/kernel/\$sub" 2>/dev/null || true
        done
        kver_tmp=\$(basename "\$kdir")
        depmod -a "\$kver_tmp" 2>/dev/null || true
    done
done
find /usr/lib /lib -type d -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true
ldconfig 2>/dev/null || true
apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/apt/*.bin
rm -f /usr/sbin/policy-rc.d
: > /etc/machine-id
CHROOT_PKGS
        cleanup_mounts
        echo "$pkg_hash" | sudo tee "$rootfs/.pkgs-hash" >/dev/null
        ok "Paquetes Debian 13 ($DEBIAN_SUITE - $deb_arch), YAD GTK3, Conky y soporte AppImage instalados (<1 GB)."
    else
        ok "Paquetes Debian 13 ($arch) sin cambios en cache."
    fi

    # --- DNS, fstab, mtab, SELinux deshabilitado, branding FlatOS ---
    sudo mkdir -p "$rootfs/etc/selinux"
    sudo tee "$rootfs/etc/selinux/config" >/dev/null <<'SEL_EOF'
SELINUX=disabled
SELINUXTYPE=default
SEL_EOF
    sudo tee "$rootfs/etc/resolv.conf" >/dev/null <<'DNS_EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
DNS_EOF
    sudo ln -sf /proc/mounts "$rootfs/etc/mtab"
    sudo mkdir -p "$rootfs/tmp" "$rootfs/media" "$rootfs/mnt/live-media"
    sudo chmod 755 "$rootfs/media"
    sudo chmod 1777 "$rootfs/tmp"
    sudo tee "$rootfs/etc/fstab" >/dev/null <<'FSTAB_EOF'
tmpfs /tmp tmpfs defaults,rw,exec,nosuid,nodev,mode=1777 0 0
FSTAB_EOF
    sudo tee "$rootfs/etc/issue" >/dev/null <<'ISSUE_EOF'
FlatOS - Kernel \r (\m)

ISSUE_EOF
    sudo tee "$rootfs/etc/motd" >/dev/null <<'MOTD_EOF'
FlatOS Linux (Debian 13) - Run 'sudo apt update && sudo apt install <package>' when online.
MOTD_EOF
    sudo mkdir -p "$rootfs/etc/sysctl.d" "$rootfs/etc/systemd/journald.conf.d"
    sudo tee "$rootfs/etc/sysctl.d/99-flatos-quiet.conf" >/dev/null <<'SYSCTL_Q'
kernel.printk = 0 4 0 0
SYSCTL_Q
    sudo tee "$rootfs/etc/systemd/journald.conf.d/99-flatos-quiet.conf" >/dev/null <<'JRN_Q'
[Journal]
ForwardToConsole=no
ForwardToKMsg=no
JRN_Q

    # --- Soporte Touchpad X11 + Polkit + NetworkManager ---
    sudo mkdir -p "$rootfs/etc/X11/xorg.conf.d" "$rootfs/etc/modprobe.d" "$rootfs/etc/polkit-1/rules.d" "$rootfs/etc/NetworkManager"
    sudo rm -f "$rootfs/etc/modprobe.d/flatos-gpu.conf" "$rootfs/etc/X11/xorg.conf.d/10-flatos-gpu.conf" "$rootfs/etc/X11/xorg.conf.d/40-touchpad.conf" 2>/dev/null || true
    sudo tee "$rootfs/etc/X11/xorg.conf.d/90-flatos-touchpad.conf" >/dev/null <<'TP_EOF'
Section "InputClass"
    Identifier "FlatOS Touchpad"
    MatchIsTouchpad "on"
    MatchDevicePath "/dev/input/event*"
    Driver "libinput"
    Option "SendEventsMode" "enabled"
    Option "Tapping" "on"
    Option "TappingDrag" "on"
    Option "MiddleEmulation" "on"
    Option "NaturalScrolling" "false"
    Option "ScrollMethod" "twofinger"
    Option "DisableWhileTyping" "on"
EndSection
TP_EOF
    sudo tee "$rootfs/etc/polkit-1/rules.d/10-flatos.rules" >/dev/null <<'POL_EOF'
polkit.addRule(function(action, subject) {
    if (subject.isInGroup("sudo") || subject.isInGroup("wheel") || subject.user == "root") {
        return polkit.Result.YES;
    }
});
POL_EOF
    sudo tee "$rootfs/etc/NetworkManager/NetworkManager.conf" >/dev/null <<'NM_EOF'
[main]
plugins=ifupdown,keyfile

[ifupdown]
managed=true

[device]
wifi.backend=wpa_supplicant
NM_EOF

    # --- Bluetooth (/etc/bluetooth/main.conf) ---
    sudo mkdir -p "$rootfs/etc/bluetooth"
    sudo tee "$rootfs/etc/bluetooth/main.conf" >/dev/null <<'BTCONF_EOF'
[General]
Name = FlatOS
Class = 0x000100
ControllerMode = dual
FastConnectable = true
JustWorksRepairing = always
TemporaryTimeout = 30

[Policy]
AutoEnable = true
BTCONF_EOF

    # --- FUSE2/3 + Backlight permisos + NTP automatico + Compatibilidad AppImage ---
    sudo mkdir -p "$rootfs/etc/udev/rules.d" "$rootfs/usr/share/mime/packages" "$rootfs/etc/ld.so.conf.d" "$rootfs/etc/systemd/timesyncd.conf.d" "$rootfs/etc/NetworkManager/dispatcher.d"
    sudo tee "$rootfs/etc/fuse.conf" >/dev/null <<'FUSE_EOF'
user_allow_other
FUSE_EOF
    sudo tee "$rootfs/etc/udev/rules.d/99-fuse.rules" >/dev/null <<'FUSEUDEV_EOF'
KERNEL=="fuse", MODE="0666"
FUSEUDEV_EOF
    sudo tee "$rootfs/etc/udev/rules.d/90-flatos-backlight.rules" >/dev/null <<'BLUDEV_EOF'
ACTION=="add", SUBSYSTEM=="backlight", RUN+="/bin/chgrp video /sys/class/backlight/%k/brightness", RUN+="/bin/chmod g+w /sys/class/backlight/%k/brightness"
BLUDEV_EOF
    sudo tee "$rootfs/etc/udev/rules.d/90-flatos-sound.rules" >/dev/null <<'SNDDEV_EOF'
SUBSYSTEM=="sound", GROUP="audio", MODE="0666"
SNDDEV_EOF
    sudo tee "$rootfs/etc/udev/rules.d/90-flatos-udisks.rules" >/dev/null <<'UDISKS_EOF'
KERNEL=="loop*|zram*|ram*", ENV{UDISKS_IGNORE}="1"
ENV{ID_FS_LABEL}=="FLATOS_BOOT", ENV{UDISKS_IGNORE}="1"
ENV{ID_FS_LABEL}=="FLATOS_ROOT", ENV{UDISKS_IGNORE}="1"
UDISKS_EOF
    sudo tee "$rootfs/etc/systemd/timesyncd.conf.d/flatos.conf" >/dev/null <<'TSD_EOF'
[Time]
NTP=pool.ntp.org 0.debian.pool.ntp.org 1.debian.pool.ntp.org time.cloudflare.com
FallbackNTP=time.google.com 2.debian.pool.ntp.org 3.debian.pool.ntp.org
TSD_EOF
    for fm in /usr/bin/fusermount /usr/bin/fusermount3 /bin/fusermount /bin/fusermount3; do
        [ -e "$rootfs$fm" ] && sudo chmod 4755 "$rootfs$fm" || true
    done
    [ -x "$rootfs/usr/bin/fusermount3" ] && [ ! -e "$rootfs/usr/bin/fusermount" ] && sudo ln -sf /usr/bin/fusermount3 "$rootfs/usr/bin/fusermount"
    [ -x "$rootfs/bin/fusermount3" ] && [ ! -e "$rootfs/bin/fusermount" ] && sudo ln -sf /bin/fusermount3 "$rootfs/bin/fusermount"
    printf '/usr/local/lib\n' | sudo tee "$rootfs/etc/ld.so.conf.d/flatos.conf" >/dev/null

    sudo tee "$rootfs/usr/share/mime/packages/appimage.xml" >/dev/null <<'AIMIME_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
  <mime-type type="application/vnd.appimage">
    <comment>AppImage executable</comment>
    <glob pattern="*.AppImage"/>
    <glob pattern="*.appimage"/>
  </mime-type>
</mime-info>
AIMIME_EOF

    # --- Configuracion persistente de Fluxbox + Barra de Apps tint2 + PCManFM ---
    sudo mkdir -p "$rootfs/root/.fluxbox/styles" "$rootfs/usr/share/fluxbox" \
                  "$rootfs/root/.config/tint2" "$rootfs/root/.config/flatos" \
                  "$rootfs/root/.config/pcmanfm/default" "$rootfs/root/.config/gtk-3.0" \
                  "$rootfs/root/AppImages" "$rootfs/root/.local/share/applications" \
                  "$rootfs/root/.local/share/flatos-appstore" \
                  "$rootfs/usr/share/applications"
    sudo tee "$rootfs/usr/share/applications/mimeapps.list" >/dev/null <<'MIMEAPPS_EOF'
[Default Applications]
application/vnd.appimage=flatos-appimage.desktop;
application/x-iso9660-appimage=flatos-appimage.desktop;
MIMEAPPS_EOF

    sudo tee "$rootfs/root/.config/pcmanfm/default/pcmanfm.conf" >/dev/null <<'PCM_EOF'
[config]
bm_open_method=0

[volume]
mount_on_startup=1
mount_removable=1
autorun=0

[ui]
always_show_tabs=0
show_hidden=0
show_side_pane=1
side_pane_mode=places
view_mode=icon
PCM_EOF
    sudo tee "$rootfs/root/.config/gtk-3.0/bookmarks" >/dev/null <<'BK_EOF'
file:///root Home
file:///root/AppImages AppImages
file:///mnt/live-media Live Media
BK_EOF

    sudo tee "$rootfs/root/.fluxbox/styles/FlatOS" >/dev/null <<'FBSTYLE'
*.font:                         DejaVu Sans-10
menu.title.font:                DejaVu Sans-10:bold
toolbar.font:                   DejaVu Sans-9:bold

toolbar.bevelWidth:             1
toolbar.borderWidth:            1
toolbar.borderColor:            #1e293b
toolbar:                        flat solid
toolbar.color:                  #0f172a

window.title.height:            26
window.bevelWidth:              1
window.borderWidth:             1
window.borderColor:             #334155
window.handleWidth:             3
window.justify:                 left
window.roundCorners:
window.frame.focusColor:        #334155
window.frame.unfocusColor:      #0f172a
window.grip.focus:              flat solid
window.grip.focus.color:        #2563eb
window.grip.unfocus:            flat solid
window.grip.unfocus.color:      #1e293b
window.title.focus:             flat solid
window.title.focus.color:       #1e293b
window.title.unfocus:           flat solid
window.title.unfocus.color:     #0f172a
window.label.focus:             flat solid
window.label.focus.color:       #1e293b
window.label.focus.textColor:   #f8fafc
window.label.unfocus:           flat solid
window.label.unfocus.color:     #0f172a
window.label.unfocus.textColor: #94a3b8
window.button.focus:            flat solid
window.button.focus.color:      #2563eb
window.button.focus.picColor:   #ffffff
window.button.unfocus:          flat solid
window.button.unfocus.color:    #1e293b
window.button.unfocus.picColor: #94a3b8
window.button.pressed:          flat solid
window.button.pressed.color:    #3b82f6

menu.borderWidth:               1
menu.borderColor:               #3b82f6
menu.bevelWidth:                1
menu.title:                     flat solid
menu.title.color:               #1e293b
menu.title.textColor:           #f8fafc
menu.frame:                     flat solid
menu.frame.color:               #0f172a
menu.frame.textColor:           #e2e8f0
menu.hilite:                    flat solid
menu.hilite.color:              #2563eb
menu.hilite.textColor:          #ffffff
menu.itemHeight:                28
FBSTYLE

    sudo tee "$rootfs/root/.fluxbox/init" >/dev/null <<'FBRC'
session.menuFile:	/root/.fluxbox/menu
session.keyFile:	/root/.fluxbox/keys
session.appsFile:	/root/.fluxbox/apps
session.styleFile:	/root/.fluxbox/styles/FlatOS
session.configVersion:	13
session.screen0.allowRemoteActions:	true
session.screen0.workspaces:	2
session.screen0.workspaceNames:	Desktop 1,Desktop 2,
session.screen0.toolbar.visible:	false
session.screen0.toolbar.autoHide:	false
session.screen0.slit.autoHide:	false
session.screen0.windowPlacement:	RowSmartPlacement
session.screen0.colPlacementDirection:	TopToBottom
session.screen0.rowPlacementDirection:	LeftToRight
session.screen0.edgeSnapThreshold:	12
session.screen0.fullMaximization:	false
session.screen0.maxOverSlit:	false
session.screen0.maxDisableMove:	false
session.screen0.maxDisableResize:	false
session.screen0.maxIgnoreIncrement:	true
session.screen0.opaqueMove:	true
session.screen0.opaqueResize:	false
session.screen0.focusModel:	ClickFocus
session.screen0.focusNewWindows:	true
session.screen0.tabFocusModel:	ClickToTabFocus
session.screen0.defaultDeco:	NORMAL
session.screen0.autoRaise:	false
session.screen0.clickRaises:	true
session.screen0.menuMode:	Delay
session.screen0.menuDelay:	120
session.screen0.struts:	0 0 0 46
session.screen0.workspacewarping:	false
session.titlebar.left:	Stick
session.titlebar.right:	Minimize Maximize Close
session.screen0.rootCommand:	xsetroot -solid "#0b1120" -cursor_name left_ptr
FBRC

    sudo tee "$rootfs/root/.fluxbox/apps" >/dev/null <<'FBAPPS'
[app] (class=Conky)
  [Layer]	{12}
  [Sticky]	{yes}
  [Deco]	{NONE}
[end]
[app] (class=Tint2)
  [Layer]	{2}
  [Sticky]	{yes}
  [Deco]	{NONE}
[end]
FBAPPS

    sudo tee "$rootfs/root/.fluxbox/menu" >/dev/null <<'FBMP'
[begin] (FlatOS)
    [exec] (Terminal) {/usr/bin/xterm -geometry 92x26+48+40 -bg '#0f131a' -fg '#f1f5f9'}
    [exec] (System Info) {/usr/bin/xterm -geometry 96x28+60+50 -bg '#0f131a' -fg '#f1f5f9' -e /bin/bash -lc 'neofetch; exec bash'}
    [exec] (Files) {/usr/bin/pcmanfm}
    [exec] (WiFi & Network) {/usr/local/bin/flatos-wifi}
    [exec] (Bluetooth) {/usr/local/bin/flatos-bluetooth}
    [exec] (Volume) {/usr/local/bin/flatos-volume --gui}
    [exec] (Brightness) {/usr/local/bin/flatos-brightness --gui}
    [exec] (Screenshot & Recorder) {/usr/local/bin/flatos-capture --gui}
    [separator]
    [exec] (AppStore) {/usr/local/bin/flatos-appstore}
    [exec] (AppImage Runner) {/usr/local/bin/flatos-appimage}
    [separator]
    [exec] (Install FlatOS) {/usr/local/bin/flatos-installer}
    [exec] (Disk Partitions) {/usr/local/bin/flatos-gparted}
    [exec] (System Monitor) {/usr/local/bin/flatos-conky-gui}
    [exec] (Settings) {/usr/local/bin/flatos-settings}
    [exec] (ZRAM) {/usr/local/bin/flatos-zram-gui}
    [exec] (Themes) {/usr/local/bin/flatos-themes}
    [exec] (Language) {/usr/local/bin/flatos-lang}
    [exec] (Users) {/usr/local/bin/flatos-users}
    [exec] (Save Session) {/usr/local/bin/flatos-save-session --gui}
    [separator]
    [workspaces] (Open Windows)
    [exec] (Arrange Windows) {/usr/local/bin/flatos-arrange}
    [exec] (Force Close) {/usr/bin/xkill}
    [reconfig] (Reload Desktop)
    [restart] (Restart Desktop)
    [exec] (Reboot) {/usr/local/bin/flatos-power reboot}
    [exec] (Power Off) {/usr/local/bin/flatos-power poweroff}
[end]
FBMP
    sudo cp "$rootfs/root/.fluxbox/menu" "$rootfs/usr/share/fluxbox/menu"

    sudo tee "$rootfs/root/.fluxbox/keys" >/dev/null <<'FBKEYS'
# Clicks on desktop (no desktop context menu; menu is opened only from the panel)
OnDesktop Mouse1 :HideMenus
OnDesktop Mouse2 :HideMenus
OnDesktop Mouse3 :HideMenus
OnDesktop Mouse4 :NextWorkspace
OnDesktop Mouse5 :PrevWorkspace

# Window titlebar clicks
OnTitlebar Mouse1 :MacroCmd {Focus} {Raise} {ActivateTab}
OnTitlebar Move1  :StartMoving
OnTitlebar Mouse2 :StartTabbing
OnTitlebar Mouse3 :WindowMenu
OnTitlebar Double Mouse1 :Shade

# Move/resize with Alt+Click
OnWindow Mod1 Mouse1 :MacroCmd {Raise} {Focus} {StartMoving}
OnWindow Mod1 Mouse3 :MacroCmd {Raise} {Focus} {StartResizing NearestCorner}

# Keyboard shortcuts
Mod1 Return :Exec /usr/bin/xterm -geometry 92x26+48+40 -bg '#0f131a' -fg '#f1f5f9'
Mod1 space  :WindowMenu
Super_L     :RootMenu
Control Escape :RootMenu
Mod1 F4     :Close
Mod1 Tab    :NextWindow {groups} (workspace=[current])
Mod4 a      :Exec /usr/local/bin/flatos-arrange
Print       :Exec /usr/local/bin/flatos-capture --shot-full
Shift Print :Exec /usr/local/bin/flatos-capture --shot-area
Control Mod1 r :Exec /usr/local/bin/flatos-capture --rec-toggle
XF86AudioRaiseVolume :Exec /usr/local/bin/flatos-volume --up
XF86AudioLowerVolume :Exec /usr/local/bin/flatos-volume --down
XF86AudioMute        :Exec /usr/local/bin/flatos-volume --toggle
XF86MonBrightnessUp  :Exec /usr/local/bin/flatos-brightness --up
XF86MonBrightnessDown :Exec /usr/local/bin/flatos-brightness --down
FBKEYS

    # --- Iconos SVG ligeros integrados en hicolor para barra Tint2 y menu ---
    local svg_dir="$rootfs/usr/share/icons/hicolor/scalable/apps"
    sudo mkdir -p "$svg_dir"
    sudo rm -f "$rootfs/usr/local/bin/flatos-drives" "$rootfs/usr/share/applications/flatos-drives.desktop" "$svg_dir/flatos-drives.svg"
    sudo tee "$svg_dir/flatos-terminal.svg" >/dev/null <<'SVG1'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="4" y="7" width="40" height="34" rx="5" fill="#1e293b" stroke="#38bdf8" stroke-width="2.5"/><path d="M12 19l7 5-7 5M22 29h12" fill="none" stroke="#38bdf8" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>
SVG1
    sudo tee "$svg_dir/flatos-files.svg" >/dev/null <<'SVG2'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><path d="M6 12a4 4 0 0 1 4-4h10l4 4h14a4 4 0 0 1 4 4v20a4 4 0 0 1-4 4H10a4 4 0 0 1-4-4z" fill="#2563eb"/><rect x="6" y="16" width="36" height="24" rx="4" fill="#60a5fa"/></svg>
SVG2
    sudo tee "$svg_dir/flatos-wifi.svg" >/dev/null <<'SVG3'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="4" y="4" width="40" height="40" rx="8" fill="#0f172a"/><path d="M10 20a20 20 0 0 1 28 0M15 26a13 13 0 0 1 18 0M20 32a6 6 0 0 1 8 0" fill="none" stroke="#22c55e" stroke-width="3" stroke-linecap="round"/><circle cx="24" cy="36" r="2.5" fill="#22c55e"/></svg>
SVG3
    sudo tee "$svg_dir/flatos-disks.svg" >/dev/null <<'SVG4'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="7" y="10" width="34" height="28" rx="4" fill="#334155" stroke="#94a3b8" stroke-width="2"/><rect x="11" y="28" width="26" height="6" rx="2" fill="#0f172a"/><circle cx="32" cy="31" r="2" fill="#22c55e"/></svg>
SVG4
    sudo tee "$svg_dir/flatos-volume.svg" >/dev/null <<'SVGVOL'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="4" y="4" width="40" height="40" rx="8" fill="#0f172a"/><polygon points="11,20 18,20 27,12 27,36 18,28 11,28" fill="#38bdf8"/><path d="M32 18a9 9 0 0 1 0 12M36 13a16 16 0 0 1 0 22" fill="none" stroke="#7dd3fc" stroke-width="3" stroke-linecap="round"/></svg>
SVGVOL
    sudo tee "$svg_dir/flatos-brightness.svg" >/dev/null <<'SVGBRI'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="4" y="4" width="40" height="40" rx="8" fill="#0f172a"/><circle cx="24" cy="24" r="8" fill="#facc15"/><path d="M24 8v5M24 35v5M8 24h5M35 24h5M13 13l3.5 3.5M31.5 31.5L35 35M35 13l-3.5 3.5M16.5 31.5L13 35" stroke="#fde047" stroke-width="2.8" stroke-linecap="round"/></svg>
SVGBRI
    sudo tee "$svg_dir/flatos-bluetooth.svg" >/dev/null <<'SVGBT'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="4" y="4" width="40" height="40" rx="8" fill="#0f172a"/><path d="M23 9v30l11-9-19-12M23 24l11-9-11-6M15 30l19-12" fill="none" stroke="#60a5fa" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>
SVGBT
    sudo tee "$svg_dir/flatos-capture.svg" >/dev/null <<'SVGCAP'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="4" y="4" width="40" height="40" rx="8" fill="#0f172a"/><rect x="9" y="14" width="30" height="22" rx="4" fill="#1e293b" stroke="#f43f5e" stroke-width="2.5"/><circle cx="24" cy="25" r="6" fill="#f43f5e"/><circle cx="33" cy="19" r="2" fill="#fde047"/></svg>
SVGCAP
    sudo tee "$svg_dir/flatos-appstore.svg" >/dev/null <<'SVG5'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="6" y="12" width="36" height="30" rx="5" fill="#7c3aed"/><path d="M16 14a8 8 0 0 1 16 0" fill="none" stroke="#ddd6fe" stroke-width="3"/><path d="M24 20v14M18 28l6 6 6-6" fill="none" stroke="#ffffff" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>
SVG5
    sudo tee "$svg_dir/flatos-installer.svg" >/dev/null <<'SVG6'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><circle cx="24" cy="24" r="19" fill="#0ea5e9"/><path d="M24 12v16M17 22l7 7 7-7M15 34h18" fill="none" stroke="#ffffff" stroke-width="3.2" stroke-linecap="round" stroke-linejoin="round"/></svg>
SVG6
    sudo tee "$svg_dir/flatos-themes.svg" >/dev/null <<'SVG7'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><circle cx="24" cy="24" r="19" fill="#1e293b" stroke="#e879f9" stroke-width="2.5"/><circle cx="17" cy="18" r="3.5" fill="#ef4444"/><circle cx="28" cy="15" r="3.5" fill="#facc15"/><circle cx="33" cy="25" r="3.5" fill="#22c55e"/><circle cx="22" cy="31" r="4" fill="#38bdf8"/></svg>
SVG7
    sudo tee "$svg_dir/flatos-conky.svg" >/dev/null <<'SVG8'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="5" y="7" width="38" height="34" rx="5" fill="#0f172a" stroke="#10b981" stroke-width="2.5"/><polyline points="10,30 17,22 23,27 30,15 38,21" fill="none" stroke="#10b981" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>
SVG8
    sudo tee "$svg_dir/flatos-settings.svg" >/dev/null <<'SVG9'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><circle cx="24" cy="24" r="18" fill="#334155"/><circle cx="24" cy="24" r="11" fill="none" stroke="#38bdf8" stroke-width="5" stroke-dasharray="6 4"/><circle cx="24" cy="24" r="5" fill="#f8fafc"/></svg>
SVG9
    sudo tee "$svg_dir/flatos-appimage.svg" >/dev/null <<'SVG10'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><polygon points="24,5 41,14 41,34 24,43 7,34 7,14" fill="#2563eb" stroke="#93c5fd" stroke-width="2"/><polygon points="24,13 33,18 33,30 24,35 15,30 15,18" fill="#ffffff" fill-opacity="0.9"/></svg>
SVG10
    sudo tee "$svg_dir/flatos-save.svg" >/dev/null <<'SVG11'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><rect x="7" y="7" width="34" height="34" rx="5" fill="#059669" stroke="#6ee7b7" stroke-width="2.2"/><rect x="14" y="7" width="16" height="12" rx="2" fill="#ecfdf5"/><rect x="13" y="25" width="22" height="14" rx="2" fill="#064e3b"/></svg>
SVG11

    # --- Lanzadores .desktop limpios para barra unificada y menu ---
    sudo rm -f "$rootfs/usr/share/applications/flatos-htop.desktop" "$rootfs/usr/share/applications/flatos-drives.desktop"
    sudo tee "$rootfs/usr/share/applications/flatos-terminal.desktop" >/dev/null <<'D1'
[Desktop Entry]
Type=Application
Name=Terminal
Exec=/usr/bin/xterm -geometry 92x26+48+40 -bg '#0f131a' -fg '#f1f5f9'
Icon=flatos-terminal
Terminal=false
Categories=System;
D1
    sudo tee "$rootfs/usr/share/applications/flatos-files.desktop" >/dev/null <<'D2'
[Desktop Entry]
Type=Application
Name=Files
Name[es]=Archivos
Name[pt]=Arquivos
Name[fr]=Fichiers
Name[de]=Dateien
Name[it]=File
Name[nl]=Bestanden
Name[pl]=Pliki
Name[tr]=Dosyalar
Name[ru]=Файлы
Exec=/usr/bin/pcmanfm
Icon=flatos-files
Terminal=false
Categories=System;
D2
    sudo tee "$rootfs/usr/share/applications/flatos-wifi.desktop" >/dev/null <<'DWIFI'
[Desktop Entry]
Type=Application
Name=WiFi & Network
Name[es]=WiFi y Red
Name[pt]=WiFi e Rede
Name[fr]=WiFi et Réseau
Name[de]=WLAN & Netzwerk
Name[it]=WiFi e Rete
Name[nl]=WiFi & Netwerk
Name[pl]=WiFi i Sieć
Name[tr]=WiFi ve Ağ
Name[ru]=WiFi и Сеть
Exec=/usr/local/bin/flatos-wifi
Icon=flatos-wifi
Terminal=false
Categories=Network;
DWIFI
    sudo tee "$rootfs/usr/share/applications/flatos-volume.desktop" >/dev/null <<'DVOL'
[Desktop Entry]
Type=Application
Name=Volume
Name[es]=Volumen
Name[pt]=Volume
Name[fr]=Volume
Name[de]=Lautstärke
Name[it]=Volume
Name[nl]=Volume
Name[pl]=Głośność
Name[tr]=Ses
Name[ru]=Громкость
Exec=/usr/local/bin/flatos-volume --gui
Icon=flatos-volume
Terminal=false
Categories=AudioVideo;Audio;
DVOL
    sudo tee "$rootfs/usr/share/applications/flatos-brightness.desktop" >/dev/null <<'DBRI'
[Desktop Entry]
Type=Application
Name=Brightness
Name[es]=Brillo
Name[pt]=Brilho
Name[fr]=Luminosité
Name[de]=Helligkeit
Name[it]=Luminosità
Name[nl]=Helderheid
Name[pl]=Jasność
Name[tr]=Parlaklık
Name[ru]=Яркость
Exec=/usr/local/bin/flatos-brightness --gui
Icon=flatos-brightness
Terminal=false
Categories=Settings;System;
DBRI
    sudo tee "$rootfs/usr/share/applications/flatos-bluetooth.desktop" >/dev/null <<'DBT'
[Desktop Entry]
Type=Application
Name=Bluetooth
Exec=/usr/local/bin/flatos-bluetooth
Icon=flatos-bluetooth
Terminal=false
Categories=Network;System;
DBT
    sudo tee "$rootfs/usr/share/applications/flatos-capture.desktop" >/dev/null <<'DCAP'
[Desktop Entry]
Type=Application
Name=Capture & Recorder
Name[es]=Captura y Grabador
Name[pt]=Captura e Gravador
Name[fr]=Capture et Enregistreur
Name[de]=Aufnahme & Screenshot
Name[it]=Cattura e Registratore
Name[nl]=Schermafbeelding & Opname
Name[pl]=Zrzut i Nagrywanie
Name[tr]=Ekran Yakalama ve Kayıt
Name[ru]=Снимок и Запись экрана
Exec=/usr/local/bin/flatos-capture --gui
Icon=flatos-capture
Terminal=false
Categories=AudioVideo;Utility;
DCAP
    sudo tee "$rootfs/usr/share/applications/flatos-installer.desktop" >/dev/null <<'D3'
[Desktop Entry]
Type=Application
Name=Install FlatOS
Name[es]=Instalar FlatOS
Name[pt]=Instalar FlatOS
Name[fr]=Installer FlatOS
Name[de]=FlatOS installieren
Name[it]=Installa FlatOS
Name[nl]=FlatOS installeren
Name[pl]=Zainstaluj FlatOS
Name[tr]=FlatOS Kur
Name[ru]=Установить FlatOS
Exec=/usr/local/bin/flatos-installer
Icon=flatos-installer
Terminal=false
Categories=System;
D3
    sudo tee "$rootfs/usr/share/applications/flatos-gparted.desktop" >/dev/null <<'DG'
[Desktop Entry]
Type=Application
Name=Disk Partitions
Name[es]=Particiones
Name[pt]=Partições
Name[fr]=Partitions
Name[de]=Partitionen
Name[it]=Partizioni
Name[nl]=Partities
Name[pl]=Partycje
Name[tr]=Disk Bölümleri
Name[ru]=Разделы диска
Exec=/usr/local/bin/flatos-gparted
Icon=flatos-disks
Terminal=false
Categories=System;
DG
    sudo tee "$rootfs/usr/share/applications/flatos-conky.desktop" >/dev/null <<'DCNK'
[Desktop Entry]
Type=Application
Name=System Monitor
Name[es]=Monitor de Sistema
Name[pt]=Monitor do Sistema
Name[fr]=Moniteur Système
Name[de]=Systemmonitor
Name[it]=Monitor di Sistema
Name[nl]=Systeemmonitor
Name[pl]=Monitor Systemu
Name[tr]=Sistem İzleyici
Name[ru]=Монитор системы
Exec=/usr/local/bin/flatos-conky-gui
Icon=flatos-conky
Terminal=false
Categories=System;
DCNK
    sudo tee "$rootfs/usr/share/applications/flatos-settings.desktop" >/dev/null <<'DSET'
[Desktop Entry]
Type=Application
Name=Settings
Name[es]=Configuración
Name[pt]=Configurações
Name[fr]=Paramètres
Name[de]=Einstellungen
Name[it]=Impostazioni
Name[nl]=Instellingen
Name[pl]=Ustawienia
Name[tr]=Ayarlar
Name[ru]=Настройки
Exec=/usr/local/bin/flatos-settings
Icon=flatos-settings
Terminal=false
Categories=Settings;System;
DSET
    sudo tee "$rootfs/usr/share/applications/flatos-themes.desktop" >/dev/null <<'DTHM'
[Desktop Entry]
Type=Application
Name=Themes
Name[es]=Temas
Name[pt]=Temas
Name[fr]=Thèmes
Name[de]=Themen
Name[it]=Temi
Name[nl]=Thema's
Name[pl]=Motywy
Name[tr]=Temalar
Name[ru]=Темы
Exec=/usr/local/bin/flatos-themes
Icon=flatos-themes
Terminal=false
Categories=Settings;
DTHM
    sudo tee "$rootfs/usr/share/applications/flatos-zram.desktop" >/dev/null <<'D4'
[Desktop Entry]
Type=Application
Name=ZRAM
Exec=/usr/local/bin/flatos-zram-gui
Icon=flatos-settings
Terminal=false
Categories=System;
D4
    sudo tee "$rootfs/usr/share/applications/flatos-appimage.desktop" >/dev/null <<'D5'
[Desktop Entry]
Type=Application
Name=AppImage Runner
Exec=/usr/local/bin/flatos-appimage %f
Icon=flatos-appimage
Terminal=false
MimeType=application/vnd.appimage;application/x-iso9660-appimage;
Categories=Utility;
D5
    sudo tee "$rootfs/usr/share/applications/flatos-appstore.desktop" >/dev/null <<'DSTORE'
[Desktop Entry]
Type=Application
Name=AppStore
Exec=/usr/local/bin/flatos-appstore
Icon=flatos-appstore
Terminal=false
Categories=System;Utility;
DSTORE
    sudo tee "$rootfs/usr/share/applications/flatos-users.desktop" >/dev/null <<'DUSR'
[Desktop Entry]
Type=Application
Name=Users
Name[es]=Usuarios
Name[pt]=Usuários
Name[fr]=Utilisateurs
Name[de]=Benutzer
Name[it]=Utenti
Name[nl]=Gebruikers
Name[pl]=Użytkownicy
Name[tr]=Kullanıcılar
Name[ru]=Пользователи
Exec=/usr/local/bin/flatos-users
Icon=flatos-settings
Terminal=false
Categories=Settings;System;
DUSR
    sudo rm -f "$rootfs/usr/share/applications/flatos-3d.desktop"
    sudo tee "$rootfs/usr/share/applications/flatos-neofetch.desktop" >/dev/null <<'DNEO'
[Desktop Entry]
Type=Application
Name=System Info
Name[es]=Información del Sistema
Exec=/usr/bin/xterm -geometry 96x28+60+50 -bg '#0f131a' -fg '#f1f5f9' -e /bin/bash -lc 'neofetch; exec bash'
Icon=flatos-terminal
Terminal=false
Categories=System;
DNEO
    sudo tee "$rootfs/usr/share/applications/flatos-save.desktop" >/dev/null <<'DSAV'
[Desktop Entry]
Type=Application
Name=Save Session
Name[es]=Guardar Sesión
Name[pt]=Salvar Sessão
Name[fr]=Enregistrer la Session
Name[de]=Sitzung speichern
Name[it]=Salva Sessione
Name[nl]=Sessie opslaan
Name[pl]=Zapisz Sesję
Name[tr]=Oturumu Kaydet
Name[ru]=Сохранить сессию
Exec=/usr/local/bin/flatos-save-session --gui
Icon=flatos-save
Terminal=false
Categories=System;
DSAV

    # --- Wallpapers SVG integrados en /usr/share/wallpapers/flatos ---
    sudo mkdir -p "$rootfs/usr/share/wallpapers/flatos"
    sudo tee "$rootfs/usr/share/wallpapers/flatos/midnight-grid.svg" >/dev/null <<'WP1'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#050816"/>
      <stop offset="55%" stop-color="#0b1530"/>
      <stop offset="100%" stop-color="#111d3d"/>
    </linearGradient>
    <pattern id="grid" width="60" height="60" patternUnits="userSpaceOnUse">
      <path d="M 60 0 L 0 0 0 60" fill="none" stroke="#1e3a8a" stroke-opacity="0.28" stroke-width="1"/>
    </pattern>
  </defs>
  <rect width="1920" height="1080" fill="url(#bg)"/>
  <rect width="1920" height="1080" fill="url(#grid)"/>
  <circle cx="1450" cy="300" r="320" fill="#2563eb" fill-opacity="0.16"/>
  <circle cx="420" cy="820" r="280" fill="#0ea5e9" fill-opacity="0.12"/>
</svg>
WP1
    sudo tee "$rootfs/usr/share/wallpapers/flatos/gaming-rgb.svg" >/dev/null <<'WP2'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <defs>
    <linearGradient id="dark" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#06060b"/>
      <stop offset="100%" stop-color="#11111a"/>
    </linearGradient>
    <linearGradient id="rgb" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0%" stop-color="#ff0055"/>
      <stop offset="25%" stop-color="#ff9900"/>
      <stop offset="50%" stop-color="#00ff88"/>
      <stop offset="75%" stop-color="#00ccff"/>
      <stop offset="100%" stop-color="#aa00ff"/>
    </linearGradient>
  </defs>
  <rect width="1920" height="1080" fill="url(#dark)"/>
  <polygon points="0,780 1920,260 1920,310 0,830" fill="url(#rgb)" fill-opacity="0.55"/>
  <polygon points="0,850 1920,330 1920,350 0,870" fill="url(#rgb)" fill-opacity="0.30"/>
  <circle cx="960" cy="540" r="240" fill="none" stroke="url(#rgb)" stroke-width="4" stroke-opacity="0.65"/>
</svg>
WP2
    sudo tee "$rootfs/usr/share/wallpapers/flatos/emerald-circuit.svg" >/dev/null <<'WP3'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <rect width="1920" height="1080" fill="#0c1210"/>
  <path d="M0 320 H540 L640 420 H1280 L1380 320 H1920" fill="none" stroke="#10b981" stroke-opacity="0.35" stroke-width="3"/>
  <path d="M0 720 H420 L520 620 H1400 L1500 720 H1920" fill="none" stroke="#34d399" stroke-opacity="0.25" stroke-width="2"/>
  <circle cx="640" cy="420" r="8" fill="#10b981" fill-opacity="0.7"/>
  <circle cx="1380" cy="320" r="8" fill="#34d399" fill-opacity="0.7"/>
</svg>
WP3
    sudo tee "$rootfs/usr/share/wallpapers/flatos/nord-peaks.svg" >/dev/null <<'WP4'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <defs>
    <linearGradient id="sky" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#2e3440"/>
      <stop offset="100%" stop-color="#3b4252"/>
    </linearGradient>
  </defs>
  <rect width="1920" height="1080" fill="url(#sky)"/>
  <polygon points="0,1080 420,480 860,1080" fill="#434c5e"/>
  <polygon points="540,1080 1060,360 1580,1080" fill="#4c566a"/>
  <polygon points="1180,1080 1620,520 1920,900 1920,1080" fill="#434c5e"/>
</svg>
WP4
    sudo tee "$rootfs/usr/share/wallpapers/flatos/synthwave-grid.svg" >/dev/null <<'WP5'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <defs>
    <linearGradient id="swsky" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#14072b"/>
      <stop offset="60%" stop-color="#3b0764"/>
      <stop offset="100%" stop-color="#701a75"/>
    </linearGradient>
    <linearGradient id="sun" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#fde047"/>
      <stop offset="100%" stop-color="#f43f5e"/>
    </linearGradient>
  </defs>
  <rect width="1920" height="720" fill="url(#swsky)"/>
  <circle cx="960" cy="540" r="190" fill="url(#sun)" fill-opacity="0.9"/>
  <rect y="700" width="1920" height="380" fill="#0b0518"/>
  <path d="M0 700 H1920 M0 745 H1920 M0 810 H1920 M0 900 H1920" stroke="#e879f9" stroke-opacity="0.45" stroke-width="2"/>
</svg>
WP5
    sudo tee "$rootfs/usr/share/wallpapers/flatos/crimson-rog.svg" >/dev/null <<'WP6'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <rect width="1920" height="1080" fill="#09090b"/>
  <polygon points="0,1080 960,240 1920,1080" fill="#dc2626" fill-opacity="0.14"/>
  <polygon points="0,960 1920,160 1920,200 0,1000" fill="#ef4444" fill-opacity="0.45"/>
</svg>
WP6
    sudo tee "$rootfs/usr/share/wallpapers/flatos/ocean-wave.svg" >/dev/null <<'WP7'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <defs><linearGradient id="oc" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#041b24"/><stop offset="100%" stop-color="#083344"/></linearGradient></defs>
  <rect width="1920" height="1080" fill="url(#oc)"/>
  <path d="M0 680 Q480 560 960 680 T1920 680 L1920 1080 L0 1080 Z" fill="#0e7490" fill-opacity="0.35"/>
  <path d="M0 780 Q480 680 960 780 T1920 780 L1920 1080 L0 1080 Z" fill="#14b8a6" fill-opacity="0.22"/>
</svg>
WP7
    sudo tee "$rootfs/usr/share/wallpapers/flatos/tokyo-horizon.svg" >/dev/null <<'WP8'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080">
  <rect width="1920" height="1080" fill="#1a1b26"/>
  <circle cx="1380" cy="280" r="240" fill="#7aa2f7" fill-opacity="0.14"/>
  <circle cx="520" cy="760" r="260" fill="#bb9af7" fill-opacity="0.12"/>
  <path d="M0 860 L480 780 L960 840 L1440 760 L1920 820" fill="none" stroke="#7dcfff" stroke-opacity="0.35" stroke-width="3"/>
</svg>
WP8

    sudo tee "$rootfs/root/.config/flatos/theme.conf" >/dev/null <<'THMC_EOF'
THEME_ID=midnight
ICON_THEME=Adwaita
PANEL_HEIGHT=42
PANEL_POS=bottom
CLOCK_24H=1
TOUCHPAD_TAP=on
TOUCHPAD_NATURAL=false
WALLPAPER=/usr/share/wallpapers/flatos/midnight-grid.svg
WALL_MODE=scale
THMC_EOF

    sudo tee "$rootfs/root/.config/flatos/settings.conf" >/dev/null <<'SETCONF_EOF'
KB_LAYOUT=us
MOUSE_SPEED=0.0
MOUSE_LEFT_HANDED=0
TOUCHPAD_ENABLED=on
TOUCHPAD_TAP=on
TOUCHPAD_NATURAL=false
DPMS_MINUTES=10
DISPLAY_OUTPUT=
DISPLAY_MODE=
CLOCK_24H=1
SETCONF_EOF

    sudo tee "$rootfs/root/.config/flatos/conky.conf.env" >/dev/null <<'CNKENV_EOF'
CONKY_ENABLED=1
CONKY_ALIGN=top_right
CONKY_INTERVAL=2
CONKY_FONT_SIZE=9
CONKY_WIDTH=300
CONKY_BG_MODE=card
CONKY_SHOW_SYS=1
CONKY_SHOW_CPU=1
CONKY_SHOW_MEM=1
CONKY_SHOW_TOPMEM=1
CONKY_SHOW_DISK=1
CONKY_SHOW_DISKIO=1
CONKY_SHOW_NET=1
CONKY_SHOW_NETIO=1
CONKY_SHOW_BAT=1
CONKY_COLOR_ACCENT=auto
CONKY_COLOR_TEXT=auto
CONKY_COLOR_BG=auto
CNKENV_EOF

    sudo tee "$rootfs/root/.config/gtk-3.0/settings.ini" >/dev/null <<'GTK3_EOF'
[Settings]
gtk-icon-theme-name=Adwaita
gtk-fallback-icon-theme=hicolor
gtk-font-name=DejaVu Sans 10
gtk-application-prefer-dark-theme=1
GTK3_EOF
    sudo tee "$rootfs/root/.gtkrc-2.0" >/dev/null <<'GTK2_EOF'
gtk-icon-theme-name="Adwaita"
gtk-font-name="DejaVu Sans 10"
GTK2_EOF

    sudo tee "$rootfs/root/.config/tint2/tint2rc" >/dev/null <<'TINT_EOF'
# FlatOS Unified Taskbar

rounded = 0
border_width = 1
background_color = #0f172a 98
border_color = #1e293b 100

rounded = 4
border_width = 1
background_color = #2563eb 100
border_color = #3b82f6 100

rounded = 3
border_width = 1
background_color = #1e293b 100
border_color = #3b82f6 100

rounded = 3
border_width = 1
background_color = #162033 90
border_color = #334155 80

rounded = 3
border_width = 1
background_color = #0b1120 75
border_color = #1e293b 70

panel_items = PLTEEEEEESC
panel_size = 100% 42
panel_margin = 0 0
panel_padding = 6 4 6
panel_background_id = 1
wm_menu = 1
panel_dock = 0
panel_position = bottom center horizontal
panel_layer = top
panel_monitor = all
strut_policy = follow_size

button = new
button_text = FlatOS
button_tooltip = Menu
button_font = DejaVu Sans Bold 9
button_font_color = #ffffff 100
button_background_id = 2
button_padding = 12 4
button_lclick_command = sh -c 'fluxbox-remote RootMenu 2>/dev/null || xdotool key Super_L'
button_rclick_command = sh -c 'fluxbox-remote WorkspaceMenu 2>/dev/null || xdotool key Super_L'

launcher_padding = 4 2 5
launcher_background_id = 0
launcher_icon_size = 24
launcher_icon_theme = hicolor
launcher_tooltip = 1
launcher_item_app = /usr/share/applications/flatos-terminal.desktop
launcher_item_app = /usr/share/applications/flatos-files.desktop
launcher_item_app = /usr/share/applications/flatos-wifi.desktop
launcher_item_app = /usr/share/applications/flatos-bluetooth.desktop
launcher_item_app = /usr/share/applications/flatos-volume.desktop
launcher_item_app = /usr/share/applications/flatos-brightness.desktop
launcher_item_app = /usr/share/applications/flatos-capture.desktop
launcher_item_app = /usr/share/applications/flatos-appstore.desktop
launcher_item_app = /usr/share/applications/flatos-conky.desktop
launcher_item_app = /usr/share/applications/flatos-themes.desktop
launcher_item_app = /usr/share/applications/flatos-settings.desktop
launcher_item_app = /usr/share/applications/flatos-save.desktop

taskbar_mode = single_desktop
taskbar_always_show_all_desktop_tasks = 1
taskbar_hide_inactive_tasks = 0
taskbar_hide_different_monitor = 0
taskbar_hide_if_empty = 0
taskbar_distribute_size = 0
taskbar_padding = 4 2 4
task_icon = 1
task_text = 1
task_centered = 0
task_align = left
task_font = DejaVu Sans 9
task_font_color = #cbd5e1 100
task_active_font_color = #ffffff 100
task_iconified_font_color = #94a3b8 100
task_background_id = 4
task_active_background_id = 3
task_iconified_background_id = 5
task_urgent_background_id = 2
task_padding = 8 3 6
task_maximum_size = 180 0
mouse_left = toggle_iconify
mouse_middle = close
mouse_right = maximize_restore

execp = new
execp_command = /usr/local/bin/flatos-capture --status
execp_interval = 2
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = #fda4af 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = Capture (Left: Menu | Right: Screenshot | Middle: Record)
execp_lclick_command = /usr/local/bin/flatos-capture --gui
execp_rclick_command = /usr/local/bin/flatos-capture --shot-full
execp_mclick_command = /usr/local/bin/flatos-capture --rec-toggle

execp = new
execp_command = /usr/local/bin/flatos-brightness --status
execp_interval = 5
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = #fde047 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = Brightness (Click or Scroll)
execp_lclick_command = /usr/local/bin/flatos-brightness --gui
execp_uwheel_command = /usr/local/bin/flatos-brightness --up
execp_dwheel_command = /usr/local/bin/flatos-brightness --down

execp = new
execp_command = /usr/local/bin/flatos-volume --status
execp_interval = 2
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = #38bdf8 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = Volume (Left: GUI | Right: Mute | Scroll: +/-)
execp_lclick_command = /usr/local/bin/flatos-volume --gui
execp_rclick_command = /usr/local/bin/flatos-volume --toggle
execp_uwheel_command = /usr/local/bin/flatos-volume --up
execp_dwheel_command = /usr/local/bin/flatos-volume --down

execp = new
execp_command = /usr/local/bin/flatos-bluetooth --status
execp_interval = 5
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = #93c5fd 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = Bluetooth (Left: Send/Receive | Right: On/Off)
execp_lclick_command = /usr/local/bin/flatos-bluetooth
execp_rclick_command = /usr/local/bin/flatos-bluetooth --toggle

execp = new
execp_command = /usr/local/bin/flatos-wifi-status
execp_interval = 4
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = #e2e8f0 100
execp_background_id = 4
execp_padding = 8 3
execp_tooltip = WiFi & Network
execp_lclick_command = /usr/local/bin/flatos-wifi

execp = new
execp_command = /usr/local/bin/flatos-bat-status
execp_interval = 15
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = #e2e8f0 100
execp_padding = 6 2
execp_tooltip = Battery
execp_lclick_command = /usr/local/bin/flatos-bat-info

systray_padding = 4 2 6
systray_icon_size = 20

time1_format = %H:%M
time1_font = DejaVu Sans Bold 10
clock_font_color = #f8fafc 100
clock_padding = 8 2
clock_lclick_command = /usr/local/bin/flatos-settings --time
TINT_EOF

    sudo tee "$rootfs/root/.xinitrc" >/dev/null <<'XINIT_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="${HOME:-/root}"
export USER="${USER:-$(whoami)}"
export TMPDIR=/tmp
export GDK_BACKEND=x11
export QT_QPA_PLATFORM=xcb
export QTWEBENGINE_DISABLE_SANDBOX=1
export XDG_RUNTIME_DIR="/tmp/runtime-${USER}"
export XDG_DATA_DIRS="$HOME/.local/share:/usr/local/share:/usr/share"
export LD_LIBRARY_PATH="/usr/local/lib:/usr/lib:/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

if [ -f "$HOME/.config/flatos/lang" ]; then
    . "$HOME/.config/flatos/lang"
elif [ -f /etc/flatos-lang ]; then
    FLATOS_LANG=$(cat /etc/flatos-lang 2>/dev/null | tr -d '[:space:]')
    case "$FLATOS_LANG" in
        es) LANG="es_ES.UTF-8" ;;
        pt) LANG="pt_BR.UTF-8" ;;
        fr) LANG="fr_FR.UTF-8" ;;
        de) LANG="de_DE.UTF-8" ;;
        it) LANG="it_IT.UTF-8" ;;
        nl) LANG="nl_NL.UTF-8" ;;
        pl) LANG="pl_PL.UTF-8" ;;
        tr) LANG="tr_TR.UTF-8" ;;
        ru) LANG="ru_RU.UTF-8" ;;
        *)  FLATOS_LANG="en"; LANG="en_US.UTF-8" ;;
    esac
fi
export FLATOS_LANG="${FLATOS_LANG:-en}"
export LANG="${LANG:-en_US.UTF-8}"
export LC_ALL="$LANG"

mkdir -p /tmp "$XDG_RUNTIME_DIR" "$HOME/AppImages" "$HOME/.local/share/applications" "$HOME/.config/gtk-3.0" "$HOME/.config/conky" "$HOME/.config/flatos"
chmod 1777 /tmp 2>/dev/null || true
chmod 700 "$XDG_RUNTIME_DIR"
if [ -f "$HOME/.fluxbox/init" ]; then
    sed -i "s|^session\\.menuFile:.*|session.menuFile:\t${HOME}/.fluxbox/menu|;s|^session\\.keyFile:.*|session.keyFile:\t${HOME}/.fluxbox/keys|;s|^session\\.appsFile:.*|session.appsFile:\t${HOME}/.fluxbox/apps|;s|^session\\.styleFile:.*|session.styleFile:\t${HOME}/.fluxbox/styles/FlatOS|" "$HOME/.fluxbox/init" 2>/dev/null || true
fi

if [ -z "$DBUS_SESSION_BUS_ADDRESS" ] && command -v dbus-launch >/dev/null 2>&1; then
    eval "$(dbus-launch --sh-syntax --exit-with-session)"
    export DBUS_SESSION_BUS_ADDRESS DBUS_SESSION_BUS_PID
fi
if [ -x /usr/libexec/bluetooth/obexd ] && ! pgrep -u "$USER" -x obexd >/dev/null 2>&1; then
    (/usr/libexec/bluetooth/obexd -r "$HOME" -a >/tmp/obexd-${USER}.log 2>&1 &)
fi

xhost +local: >/dev/null 2>&1 || true
/usr/local/bin/flatos-menu-gen >/dev/null 2>&1 || true
/usr/local/bin/flatos-settings --apply >/dev/null 2>&1 || true
/usr/local/bin/flatos-brightness --apply >/dev/null 2>&1 || true
/usr/local/bin/flatos-themes --apply >/dev/null 2>&1 || xsetroot -solid "#0b1120" >/dev/null 2>&1 || true
xsetroot -cursor_name left_ptr >/dev/null 2>&1 || true
sudo -n /usr/local/bin/flatos-timesync --bg >/dev/null 2>&1 || true
(
    w=0
    while [ "$w" -lt 40 ]; do
        if command -v xprop >/dev/null 2>&1; then
            xprop -root _NET_SUPPORTING_WM_CHECK 2>/dev/null | grep -q 'window id' && break
        elif pgrep -x fluxbox >/dev/null 2>&1 && [ "$w" -ge 5 ]; then
            break
        fi
        sleep 0.25
        w=$((w + 1))
    done
    touch /tmp/.flatos-boot-done /run/flatos-boot-done 2>/dev/null || true
    pkill -x tint2 2>/dev/null || true
    sleep 0.2
    tint2 >/tmp/tint2-${USER}.log 2>&1 &
    sleep 0.8
    /usr/local/bin/flatos-settings --apply >/dev/null 2>&1 || true
    /usr/local/bin/flatos-conky-apply --start >/dev/null 2>&1 || true
) &
if grep -qi '^Battery' /sys/class/power_supply/*/type 2>/dev/null && command -v cbatticon >/dev/null 2>&1; then
    (sleep 2 && exec cbatticon -n -u 15 >/dev/null 2>&1) &
fi
exec fluxbox >/tmp/fluxbox-${USER}.log 2>&1
XINIT_EOF
    sudo chmod 755 "$rootfs/root/.xinitrc"

    # --- Instalar o verificar modulos del kernel y guardar vmlinuz ---
    if [ "$KERNEL_MODE" = "prebuilt" ]; then
        local pre_vml kver_dir="" pre_dir="$BUILD_DIR/kernel-${arch}-prebuilt"
        pre_vml="$(ls -1v "$rootfs/boot/vmlinuz-"* 2>/dev/null | tail -n1 || true)"
        if [ -z "$pre_vml" ] || [ ! -s "$pre_vml" ]; then
            echo "ERROR: No se encontro /boot/vmlinuz-* precompilado en $rootfs." >&2
            exit 1
        fi
        kver_dir="$(basename "$pre_vml" | sed 's/^vmlinuz-//')"
        mkdir -p "$pre_dir"
        sudo cp -L "$pre_vml" "$pre_dir/vmlinuz"
        sudo chmod 644 "$pre_dir/vmlinuz"
        printf '%s\n' "$kver_dir" > "$pre_dir/kver"
        if [ -n "$kver_dir" ]; then
            sudo ${chroot_prefix[@]+"${chroot_prefix[@]}"} chroot "$rootfs" /bin/sh -c "/sbin/depmod -a '$kver_dir' 2>/dev/null || /usr/sbin/depmod -a '$kver_dir' 2>/dev/null || true"
        fi
        ok "Kernel precompilado Debian ($kver_dir) listo en $rootfs."
    else
        log "Instalando modulos del Kernel $KERNEL_VERSION en rootfs-$arch..."
        sudo rm -rf "$rootfs/lib/modules/"* "$rootfs/usr/lib/modules/"*
        if host_has_kernel_toolchain && command -v depmod >/dev/null 2>&1; then
            sudo make -C "$k_src" O="$k_build" ARCH="$k_arch" CROSS_COMPILE="$k_cross" \
                INSTALL_MOD_PATH="$rootfs" INSTALL_MOD_STRIP=1 modules_install
        else
            prepare_debian_builder "$arch"
            sudo mkdir -p "$BUILDER_DIR/work/src" "$BUILDER_DIR/work/build" "$BUILDER_DIR/work/rootfs"
            mount_chroot_fs "$BUILDER_DIR"
            sudo mount --bind "$k_src" "$BUILDER_DIR/work/src"
            ACTIVE_MOUNTS+=("$BUILDER_DIR/work/src")
            sudo mount --bind "$k_build" "$BUILDER_DIR/work/build"
            ACTIVE_MOUNTS+=("$BUILDER_DIR/work/build")
            sudo mount --bind "$rootfs" "$BUILDER_DIR/work/rootfs"
            ACTIVE_MOUNTS+=("$BUILDER_DIR/work/rootfs")
            sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$BUILDER_DIR" /bin/bash -e -c "
                export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
                make -C /work/src O=/work/build ARCH='${k_arch}' INSTALL_MOD_PATH=/work/rootfs INSTALL_MOD_STRIP=1 modules_install
            "
            cleanup_mounts
        fi
        sudo rm -f "$rootfs/lib/modules/"*/build "$rootfs/lib/modules/"*/source "$rootfs/usr/lib/modules/"*/build "$rootfs/usr/lib/modules/"*/source 2>/dev/null || true
        local mod_base="$rootfs/lib/modules"
        [ -d "$rootfs/usr/lib/modules" ] && [ -n "$(ls -A "$rootfs/usr/lib/modules" 2>/dev/null)" ] && mod_base="$rootfs/usr/lib/modules"
        kver_dir="$(basename "$(ls -1dv "$mod_base/"* 2>/dev/null | grep -E 'FlatOS' | tail -n1 || ls -1dv "$mod_base/"* 2>/dev/null | tail -n1)")"
        if [ -n "$kver_dir" ]; then
            sudo ${chroot_prefix[@]+"${chroot_prefix[@]}"} chroot "$rootfs" /bin/sh -c "/sbin/depmod -a '$kver_dir' 2>/dev/null || /usr/sbin/depmod -a '$kver_dir' 2>/dev/null || true"
        fi
    fi

    # --- Wrapper ligero Zenity -> YAD GTK3 (evita GTK4/libadwaita ~100MB) ---
    sudo mkdir -p "$rootfs/usr/local/bin"
    sudo tee "$rootfs/usr/local/bin/zenity" >/dev/null <<'ZEN_YAD_EOF'
#!/bin/bash
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
if [ -x /usr/bin/zenity ]; then
    exec /usr/bin/zenity "$@"
fi
command -v yad >/dev/null 2>&1 || exit 1

mode=""
title="FlatOS"
text=""
width=""
height=""
timeout=""
ok_lbl=""
cancel_lbl=""
entry_text=""
hide_text=0
min_val=""
max_val=""
cur_val=""
init_color=""
percentage=""
auto_close=0
pulsate=0
is_radio=0
is_check=0
multiple=0
print_col=""
hide_col=""
sep=""
has_sep=0
cols=()
filters=()
rows=()
form_fields=()
form_vals=()
pending_combo=""
save_mode=0
dir_mode=0

while [ $# -gt 0 ]; do
    arg="$1"
    case "$arg" in
        --info) mode="info" ;;
        --error) mode="error" ;;
        --warning) mode="warning" ;;
        --question) mode="question" ;;
        --entry) mode="entry" ;;
        --password) mode="password"; hide_text=1 ;;
        --scale) mode="scale" ;;
        --color-selection) mode="color" ;;
        --file-selection) mode="file" ;;
        --progress) mode="progress" ;;
        --list) mode="list" ;;
        --forms) mode="forms" ;;
        --title=*) title="${arg#--title=}" ;;
        --title) shift; title="${1:-}" ;;
        --text=*) text="${arg#--text=}" ;;
        --text) shift; text="${1:-}" ;;
        --width=*) width="${arg#--width=}" ;;
        --width) shift; width="${1:-}" ;;
        --height=*) height="${arg#--height=}" ;;
        --height) shift; height="${1:-}" ;;
        --timeout=*) timeout="${arg#--timeout=}" ;;
        --timeout) shift; timeout="${1:-}" ;;
        --ok-label=*) ok_lbl="${arg#--ok-label=}" ;;
        --ok-label) shift; ok_lbl="${1:-}" ;;
        --cancel-label=*) cancel_lbl="${arg#--cancel-label=}" ;;
        --cancel-label) shift; cancel_lbl="${1:-}" ;;
        --entry-text=*) entry_text="${arg#--entry-text=}" ;;
        --entry-text) shift; entry_text="${1:-}" ;;
        --hide-text) hide_text=1 ;;
        --min-value=*) min_val="${arg#--min-value=}" ;;
        --min-value) shift; min_val="${1:-}" ;;
        --max-value=*) max_val="${arg#--max-value=}" ;;
        --max-value) shift; max_val="${1:-}" ;;
        --value=*) cur_val="${arg#--value=}" ;;
        --value) shift; cur_val="${1:-}" ;;
        --color=*) init_color="${arg#--color=}" ;;
        --color) shift; init_color="${1:-}" ;;
        --percentage=*) percentage="${arg#--percentage=}" ;;
        --percentage) shift; percentage="${1:-}" ;;
        --auto-close) auto_close=1 ;;
        --pulsate) pulsate=1 ;;
        --radiolist) is_radio=1 ;;
        --checklist) is_check=1 ;;
        --multiple) multiple=1 ;;
        --print-column=*) print_col="${arg#--print-column=}" ;;
        --print-column) shift; print_col="${1:-}" ;;
        --hide-column=*) hide_col="${arg#--hide-column=}" ;;
        --hide-column) shift; hide_col="${1:-}" ;;
        --separator=*) sep="${arg#--separator=}"; has_sep=1 ;;
        --separator) shift; sep="${1:-}"; has_sep=1 ;;
        --column=*) cols+=("${arg#--column=}") ;;
        --column) shift; cols+=("${1:-}") ;;
        --file-filter=*) filters+=("${arg#--file-filter=}") ;;
        --file-filter) shift; filters+=("${1:-}") ;;
        --save) save_mode=1 ;;
        --directory) dir_mode=1 ;;
        --add-entry=*)
            lbl="${arg#--add-entry=}"
            form_fields+=("--field=${lbl}")
            form_vals+=("")
            ;;
        --add-combo=*)
            pending_combo="${arg#--add-combo=}"
            ;;
        --combo-values=*)
            cv="${arg#--combo-values=}"
            if [ -n "$pending_combo" ]; then
                form_fields+=("--field=${pending_combo}:CB")
                form_vals+=("${cv//|/!}")
                pending_combo=""
            fi
            ;;
        --window-icon=*|--window-icon|--no-wrap|--ellipsize|--editable) ;;
        *) rows+=("$arg") ;;
    esac
    shift
done

text="${text//\\n/$'\n'}"
yad_args=(--no-markup --center --title="$title")
[ -n "$text" ] && yad_args+=(--text="$text")
[ -n "$width" ] && yad_args+=(--width="$width")
[ -n "$height" ] && yad_args+=(--height="$height")
[ -n "$timeout" ] && yad_args+=(--timeout="$timeout")

case "$mode" in
    info|error|warning)
        yad_args+=(--"$mode" --button="${ok_lbl:-OK}:0")
        exec yad "${yad_args[@]}"
        ;;
    question)
        yad_args+=(--question)
        if [ -n "$ok_lbl" ] || [ -n "$cancel_lbl" ]; then
            yad_args+=(--button="${cancel_lbl:-No}:1" --button="${ok_lbl:-Yes}:0")
        fi
        exec yad "${yad_args[@]}"
        ;;
    entry|password)
        yad_args+=(--entry)
        [ -n "$entry_text" ] && yad_args+=(--entry-text="$entry_text")
        [ "$hide_text" -eq 1 ] && yad_args+=(--hide-text)
        exec yad "${yad_args[@]}"
        ;;
    scale)
        yad_args+=(--scale)
        [ -n "$min_val" ] && yad_args+=(--min-value="$min_val")
        [ -n "$max_val" ] && yad_args+=(--max-value="$max_val")
        [ -n "$cur_val" ] && yad_args+=(--value="$cur_val")
        exec yad "${yad_args[@]}"
        ;;
    color)
        yad_args+=(--color)
        [ -n "$init_color" ] && yad_args+=(--init-color="$init_color")
        exec yad "${yad_args[@]}"
        ;;
    file)
        yad_args+=(--file)
        [ "$save_mode" -eq 1 ] && yad_args+=(--save)
        [ "$dir_mode" -eq 1 ] && yad_args+=(--directory)
        [ "$multiple" -eq 1 ] && yad_args+=(--multiple)
        for f in "${filters[@]}"; do
            yad_args+=(--file-filter="$f")
        done
        exec yad "${yad_args[@]}"
        ;;
    progress)
        yad_args+=(--progress)
        [ -n "$percentage" ] && yad_args+=(--percentage="$percentage")
        [ "$auto_close" -eq 1 ] && yad_args+=(--auto-close)
        [ "$pulsate" -eq 1 ] && yad_args+=(--pulsate)
        exec yad "${yad_args[@]}"
        ;;
    list)
        yad_args+=(--list)
        [ "$is_radio" -eq 1 ] && yad_args+=(--radiolist)
        [ "$is_check" -eq 1 ] && yad_args+=(--checklist)
        [ "$multiple" -eq 1 ] && yad_args+=(--multiple)
        [ -n "$hide_col" ] && yad_args+=(--hide-column="$hide_col")
        if [ -n "$print_col" ]; then
            yad_args+=(--print-column="$print_col")
        elif [ "$is_radio" -eq 1 ] || [ "$is_check" -eq 1 ]; then
            yad_args+=(--print-column=2)
        fi
        if [ "$has_sep" -eq 1 ]; then
            yad_args+=(--separator="$sep")
        elif [ "$multiple" -eq 0 ]; then
            yad_args+=(--separator="")
        fi
        idx=0
        for c in "${cols[@]}"; do
            if [ "$idx" -eq 0 ] && [ "$is_radio" -eq 1 ]; then
                yad_args+=(--column="${c}:RD")
            elif [ "$idx" -eq 0 ] && [ "$is_check" -eq 1 ]; then
                yad_args+=(--column="${c}:CHK")
            else
                yad_args+=(--column="$c")
            fi
            idx=$((idx + 1))
        done
        out=$(yad "${yad_args[@]}" "${rows[@]}")
        rc=$?
        [ "$rc" -ne 0 ] && exit "$rc"
        [ "$multiple" -eq 0 ] && [ "$has_sep" -eq 0 ] && out="${out%|}"
        printf '%s\n' "$out"
        exit 0
        ;;
    forms)
        yad_args+=(--form --separator="|")
        [ -n "$ok_lbl" ] && yad_args+=(--button="$ok_lbl:0")
        [ -n "$cancel_lbl" ] && yad_args+=(--button="$cancel_lbl:1")
        exec yad "${yad_args[@]}" "${form_fields[@]}" "${form_vals[@]}"
        ;;
    *)
        exec yad "${yad_args[@]}"
        ;;
esac
ZEN_YAD_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/zenity"

    # --- Helpers en /usr/local/bin (AppImage + GParted) ---
    sudo tee "$rootfs/usr/local/bin/flatos-gparted" >/dev/null <<'GP_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    exec sudo -E "$0" "$@"
fi
xhost +local: >/dev/null 2>&1 || true
if [ -x /usr/sbin/gparted ]; then
    exec /usr/sbin/gparted "$@"
elif [ -x /usr/sbin/gpartedbin ]; then
    exec /usr/sbin/gpartedbin "$@"
elif command -v gparted >/dev/null 2>&1; then
    exec gparted "$@"
fi

LANG_CUR=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
disks=$(lsblk -dpno NAME,SIZE,MODEL,TYPE 2>/dev/null | awk '$NF=="disk" && $1!~/loop|ram|zram|sr|fd/{print $1"|"$2"|"$3}')
if [ -z "$disks" ]; then
    [ "$LANG_CUR" = "es" ] && msg="No se detectaron discos." || msg="No disks found."
    zenity --error --title="Disks" --text="$msg" --width=320 2>/dev/null || true
    exit 1
fi
OLD_IFS="$IFS"; NL="
"
if [ "$LANG_CUR" = "es" ]; then
    set -- --list --radiolist --print-column=2 --title="Particionador FlatOS" \
        --text="Selecciona el disco a particionar:" \
        --column="Sel" --column="Dispositivo" --column="Tamano" --column="Modelo" --width=540 --height=300
else
    set -- --list --radiolist --print-column=2 --title="FlatOS Disk Partitioner" \
        --text="Select a disk to partition:" \
        --column="Sel" --column="Device" --column="Size" --column="Model" --width=540 --height=300
fi
first=TRUE
IFS="$NL"
for r in $disks; do
    [ -z "$r" ] && continue
    set -- "$@" "$first" "$(printf '%s' "$r" | cut -d'|' -f1)" "$(printf '%s' "$r" | cut -d'|' -f2)" "$(printf '%s' "$r" | cut -d'|' -f3)"
    first=FALSE
done
IFS="$OLD_IFS"
sel_disk=$(zenity "$@" 2>/dev/null) || exit 0
[ -b "$sel_disk" ] || exit 0
exec /usr/bin/xterm -geometry 100x30+60+50 -bg '#0f131a' -fg '#f1f5f9' -title "FlatOS cfdisk - $sel_disk" -e /sbin/cfdisk "$sel_disk"
GP_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-gparted"

    sudo tee "$rootfs/usr/local/bin/flatos-appimage" >/dev/null <<'AI_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
export QT_QPA_PLATFORM=xcb
export QTWEBENGINE_DISABLE_SANDBOX=1
export LD_LIBRARY_PATH="/usr/local/lib:/usr/lib:/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# Asegurar /tmp escribible y /dev/fuse accesible para AppImages
mkdir -p /tmp
chmod 1777 /tmp 2>/dev/null || true
if ! touch /tmp/.flatos_rw_test 2>/dev/null; then
    sudo mount -t tmpfs -o rw,exec,mode=1777 tmpfs /tmp 2>/dev/null || mount -t tmpfs -o rw,exec,mode=1777 tmpfs /tmp 2>/dev/null || true
    chmod 1777 /tmp 2>/dev/null || true
else
    rm -f /tmp/.flatos_rw_test
fi
[ ! -e /etc/mtab ] && sudo ln -sf /proc/mounts /etc/mtab 2>/dev/null || true
[ ! -e /dev/fuse ] && sudo modprobe -q fuse 2>/dev/null || true
[ -e /dev/fuse ] && [ ! -w /dev/fuse ] && sudo chmod 666 /dev/fuse 2>/dev/null || true

APP="$1"
if [ -n "$APP" ]; then
    shift
fi

L_CUR=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
if [ -z "$APP" ] && [ -n "$DISPLAY" ] && command -v zenity >/dev/null 2>&1; then
    [ "$L_CUR" = "es" ] && t_sel="FlatOS - Seleccionar AppImage" || t_sel="FlatOS - Select AppImage"
    APP=$(zenity --file-selection --title="$t_sel" --file-filter="AppImage (*.AppImage) | *.AppImage *.appimage" --file-filter="All (*)|*" 2>/dev/null)
    [ -z "$APP" ] && exit 0
fi

if [ -z "$APP" ]; then
    exec /usr/bin/xterm -geometry 88x20+60+50 -bg '#0f131a' -fg '#f1f5f9' -title 'FlatOS AppImage Launcher' -e sh -c '
        echo "=== FlatOS AppImage Launcher ==="
        echo "Path (.AppImage):"
        read -r APP_PATH
        [ -n "$APP_PATH" ] && exec /usr/local/bin/flatos-appimage "$APP_PATH"
    '
fi

if [ ! -f "$APP" ]; then
    [ "$L_CUR" = "en" ] && e_nf="File not found: $APP" || e_nf="No existe el archivo: $APP"
    [ -n "$DISPLAY" ] && command -v zenity >/dev/null 2>&1 && zenity --error --title="AppImage" --text="$e_nf" --width=360 2>/dev/null
    exit 1
fi

dir_fs_type() {
    df -T -P "$1" 2>/dev/null | awk 'NR==2{print $2}'
}

dir_avail_mb() {
    df -Pm "$1" 2>/dev/null | awk 'NR==2{print $4+0}'
}

is_posix_fs() {
    case "$1" in
        ext2|ext3|ext4|btrfs|xfs|f2fs|reiserfs|jfs|overlay|tmpfs) return 0 ;;
        *) return 1 ;;
    esac
}

is_disk_posix_fs() {
    case "$1" in
        ext2|ext3|ext4|btrfs|xfs|f2fs|reiserfs|jfs) return 0 ;;
        *) return 1 ;;
    esac
}

test_rw_exec_dir() {
    local d="$1"
    mkdir -p "$d" 2>/dev/null || return 1
    touch "$d/.flatos_rw_test" 2>/dev/null || return 1
    rm -f "$d/.flatos_rw_test"
    return 0
}

pick_work_base() {
    local need_mb="$1"
    local allow_ram="${2:-1}"
    local app_dir fstype avail cand best_dir="" best_mb=0

    app_dir="$(dirname "$APP")"
    fstype="$(dir_fs_type "$app_dir")"
    if is_disk_posix_fs "$fstype" && test_rw_exec_dir "$app_dir/.flatos-appimage-work"; then
        avail="$(dir_avail_mb "$app_dir/.flatos-appimage-work")"
        if [ "$avail" -ge "$need_mb" ]; then
            echo "$app_dir/.flatos-appimage-work"
            return 0
        fi
        if [ "$avail" -gt "$best_mb" ]; then
            best_mb="$avail"; best_dir="$app_dir/.flatos-appimage-work"
        fi
    fi

    if [ -n "$HOME" ]; then
        fstype="$(dir_fs_type "$HOME")"
        if is_disk_posix_fs "$fstype" && test_rw_exec_dir "$HOME/.cache/flatos-appimages"; then
            avail="$(dir_avail_mb "$HOME/.cache/flatos-appimages")"
            if [ "$avail" -ge "$need_mb" ]; then
                echo "$HOME/.cache/flatos-appimages"
                return 0
            fi
            if [ "$avail" -gt "$best_mb" ]; then
                best_mb="$avail"; best_dir="$HOME/.cache/flatos-appimages"
            fi
        fi
    fi

    for cand in /media/*/* /media/* /mnt/flatos-disk /mnt/live-host; do
        [ -d "$cand" ] || continue
        fstype="$(dir_fs_type "$cand")"
        if is_disk_posix_fs "$fstype" && test_rw_exec_dir "$cand/.flatos-appimages"; then
            avail="$(dir_avail_mb "$cand/.flatos-appimages")"
            if [ "$avail" -ge "$need_mb" ]; then
                echo "$cand/.flatos-appimages"
                return 0
            fi
            if [ "$avail" -gt "$best_mb" ]; then
                best_mb="$avail"; best_dir="$cand/.flatos-appimages"
            fi
        fi
    done

    if [ "$allow_ram" -eq 1 ]; then
        if [ -n "$HOME" ] && test_rw_exec_dir "$HOME/.cache/flatos-appimages"; then
            avail="$(dir_avail_mb "$HOME/.cache/flatos-appimages")"
            if [ "$avail" -ge "$need_mb" ]; then
                echo "$HOME/.cache/flatos-appimages"
                return 0
            fi
            if [ "$avail" -gt "$best_mb" ]; then
                best_mb="$avail"; best_dir="$HOME/.cache/flatos-appimages"
            fi
        fi
        if test_rw_exec_dir "/tmp/flatos-appimages"; then
            avail="$(dir_avail_mb "/tmp/flatos-appimages")"
            if [ "$avail" -ge "$need_mb" ]; then
                echo "/tmp/flatos-appimages"
                return 0
            fi
            if [ "$avail" -gt "$best_mb" ]; then
                best_mb="$avail"; best_dir="/tmp/flatos-appimages"
            fi
        fi
    fi

    [ -n "$best_dir" ] && echo "$best_dir"
    return 1
}

APP_BYTES=$(stat -c %s "$APP" 2>/dev/null || echo 0)
APP_MB=$((APP_BYTES / 1024 / 1024 + 1))
NEED_EXT_MB=$((APP_MB * 4 + 256))

TEMP_BASE="$(pick_work_base 128 1 || echo /tmp/flatos-appimages)"
mkdir -p "$TEMP_BASE" 2>/dev/null || { TEMP_BASE="/tmp/flatos-appimages"; mkdir -p "$TEMP_BASE"; }
export TMPDIR="$TEMP_BASE"

ERR_LOG="$TEMP_BASE/appimage-$$.err"
: > "$ERR_LOG"

has_sym_err() {
    grep -qiE 'symbol not found|relocation error|Error relocating' "$ERR_LOG" 2>/dev/null
}

has_sandbox_err() {
    grep -qiE 'no-sandbox|usable sandbox|SUID sandbox|running as root without' "$ERR_LOG" 2>/dev/null
}

run_bin() {
    local bin="$1"
    shift
    "$bin" "$@" 2>>"$ERR_LOG" && return 0
    if has_sandbox_err; then
        "$bin" --no-sandbox "$@" 2>>"$ERR_LOG" && return 0
    fi
    return 1
}

find_sq_offset() {
    local off=""
    if [ -x "$APP" ]; then
        off=$("$APP" --appimage-offset 2>/dev/null | grep -E '^[0-9]+$' | head -n1)
        if [ -n "$off" ] && unsquashfs -s -o "$off" "$APP" >/dev/null 2>&1; then
            echo "$off"
            return 0
        fi
    fi
    for off in $(grep -abo 'hsqs' "$APP" 2>/dev/null | cut -d: -f1 | head -n 12); do
        if unsquashfs -s -o "$off" "$APP" >/dev/null 2>&1; then
            echo "$off"
            return 0
        fi
    done
    return 1
}

SQ_OFFSET=$(find_sq_offset)

# 1) Montaje FUSE directo con squashfuse (sin copiar ni descomprimir nada en RAM)
if [ -n "$SQ_OFFSET" ] && command -v squashfuse >/dev/null 2>&1 && [ -e /dev/fuse ]; then
    MNT_DIR="/tmp/flatos-appimage-mnt-$$"
    mkdir -p "$MNT_DIR"
    cleanup_mnt() {
        fusermount3 -u "$MNT_DIR" 2>/dev/null || fusermount -u "$MNT_DIR" 2>/dev/null || umount "$MNT_DIR" 2>/dev/null || sudo -n umount "$MNT_DIR" 2>/dev/null || true
        rmdir "$MNT_DIR" 2>/dev/null || true
    }
    trap cleanup_mnt EXIT INT TERM

    mounted_sq=0
    if squashfuse -o "offset=$SQ_OFFSET,ro" "$APP" "$MNT_DIR" 2>>"$ERR_LOG"; then
        mounted_sq=1
    elif command -v sudo >/dev/null 2>&1 && sudo -n squashfuse -o "offset=$SQ_OFFSET,ro,allow_other" "$APP" "$MNT_DIR" 2>>"$ERR_LOG"; then
        mounted_sq=1
    fi

    if [ "$mounted_sq" -eq 1 ]; then
        w=0
        while [ ! -e "$MNT_DIR/AppRun" ] && [ "$w" -lt 20 ]; do
            sleep 0.1
            w=$((w + 1))
        done
        if [ -x "$MNT_DIR/AppRun" ]; then
            run_bin "$MNT_DIR/AppRun" "$@"
            app_rc=$?
            cleanup_mnt
            trap - EXIT INT TERM
            if [ "$app_rc" -eq 0 ]; then
                rm -f "$ERR_LOG"
                exit 0
            fi
            if [ -n "$DISPLAY" ] && command -v zenity >/dev/null 2>&1; then
                err_msg=$(tail -n 12 "$ERR_LOG" 2>/dev/null)
                zenity --error --title="Error AppImage" --text="$(basename "$APP") finalizo con error (codigo $app_rc).\n\n$err_msg" --width=520 2>/dev/null || true
            fi
            rm -f "$ERR_LOG"
            exit "$app_rc"
        fi
        cleanup_mnt
    fi
    trap - EXIT INT TERM
fi

# 2) Preparar ruta ejecutable sin llenar RAM innecesariamente
RUN_APP="$APP"
chmod +x "$RUN_APP" 2>/dev/null || true
COPIED_RUN=0
if [ ! -x "$RUN_APP" ]; then
    COPY_BASE="$(pick_work_base "$((APP_MB + 64))" 1 || true)"
    if [ -n "$COPY_BASE" ] && [ "$(dir_avail_mb "$COPY_BASE")" -ge "$((APP_MB + 32))" ]; then
        RUN_APP="$COPY_BASE/run-$$-$(basename "$APP")"
        cp -f "$APP" "$RUN_APP" && chmod +x "$RUN_APP"
        COPIED_RUN=1
    fi
fi

# 3) Ejecucion nativa FUSE del propio AppImage
if [ -x "$RUN_APP" ] && [ -e /dev/fuse ] && run_bin "$RUN_APP" "$@"; then
    [ "$COPIED_RUN" -eq 1 ] && rm -f "$RUN_APP"
    rm -f "$ERR_LOG"
    exit 0
fi

# 4) Fallback por extraccion en disco (o TMPDIR amplio, nunca colapsando RAM pequeña)
EXT_BASE=""
if EXT_BASE="$(pick_work_base "$NEED_EXT_MB" 1)"; then
    export TMPDIR="$EXT_BASE"
    if [ -n "$SQ_OFFSET" ]; then
        WORK_DIR="$EXT_BASE/work-$$"
        EXT_DIR="$WORK_DIR/ext"
        mkdir -p "$EXT_DIR"
        cleanup_ext() {
            rm -rf "$WORK_DIR" 2>/dev/null || true
            [ "$COPIED_RUN" -eq 1 ] && rm -f "$RUN_APP" 2>/dev/null || true
        }
        trap cleanup_ext EXIT INT TERM
        if unsquashfs -f -o "$SQ_OFFSET" -d "$EXT_DIR" "$APP" >>"$ERR_LOG" 2>&1; then
            chmod +x "$EXT_DIR/AppRun" 2>/dev/null || true
            if [ -x "$EXT_DIR/AppRun" ] && run_bin "$EXT_DIR/AppRun" "$@"; then
                rm -f "$ERR_LOG"
                exit 0
            fi
        fi
    elif [ -x "$RUN_APP" ]; then
        APPIMAGE_EXTRACT_AND_RUN=1 run_bin "$RUN_APP" --appimage-extract-and-run "$@" && {
            [ "$COPIED_RUN" -eq 1 ] && rm -f "$RUN_APP"
            rm -f "$ERR_LOG"
            exit 0
        }
    fi
else
    printf 'Espacio insuficiente para descomprimir %s (%s MB necesarios).\nConecta una particion Linux (ext4) o habilita FUSE.\n' "$(basename "$APP")" "$NEED_EXT_MB" >>"$ERR_LOG"
fi

[ "$COPIED_RUN" -eq 1 ] && rm -f "$RUN_APP" 2>/dev/null || true
rc=1
if [ -n "$DISPLAY" ] && command -v zenity >/dev/null 2>&1; then
    err_msg=$(tail -n 12 "$ERR_LOG" 2>/dev/null)
    [ "$L_CUR" = "en" ] && err_hdr="Could not run $(basename "$APP")." || err_hdr="No se pudo ejecutar $(basename "$APP")."
    zenity --error --title="AppImage Error" --text="${err_hdr}\n\n$err_msg" --width=520 2>/dev/null || true
fi
rm -f "$ERR_LOG"
exit "$rc"
AI_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-appimage"

    # --- AppStore de AppImages para 32-bit y 64-bit sin tocar el core (/usr/local/bin/flatos-appstore) ---
    sudo tee "$rootfs/usr/local/bin/flatos-appstore" >/dev/null <<'STORE_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
export TMPDIR=/tmp

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
if [ -z "$DISPLAY" ]; then
    echo "X11 required."
    exit 1
fi

if ! command -v zenity >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    [ "$L" = "es" ] && em="Faltan herramientas necesarias (zenity, curl o jq)." || em="Missing required tools (zenity, curl or jq)."
    zenity --error --title="FlatOS AppStore" --text="$em" --width=360 2>/dev/null || true
    exit 1
fi

APP_DIR="$HOME/AppImages"
DESKTOP_DIR="$HOME/.local/share/applications"
CACHE_DIR="$HOME/.local/share/flatos-appstore"
mkdir -p "$APP_DIR" "$DESKTOP_DIR" "$CACHE_DIR"

ARCH_RAW=$(uname -m)
case "$ARCH_RAW" in
    x86_64|amd64)
        ARCH_MODE="64"
        ARCH_LABEL="64-bit (x86_64)"
        ARCH_INCLUDE_RE='(x86_64|amd64|x64|64[-_.]?bit)'
        ARCH_EXCLUDE_RE='(aarch64|arm64|armv[67]|i386|i486|i586|i686|32[-_.]?bit|ppc64|s390x|riscv)'
        ;;
    i386|i486|i586|i686|x86)
        ARCH_MODE="32"
        ARCH_LABEL="32-bit (x86/i686)"
        ARCH_INCLUDE_RE='(i386|i486|i586|i686|x86([^_]|$)|32[-_.]?bit|32bit)'
        ARCH_EXCLUDE_RE='(x86_64|amd64|x64|aarch64|arm64|armv[67]|64[-_.]?bit|ppc64|s390x|riscv)'
        ;;
    *)
        ARCH_MODE="64"
        ARCH_LABEL="$ARCH_RAW"
        ARCH_INCLUDE_RE='(x86_64|amd64)'
        ARCH_EXCLUDE_RE='(aarch64|arm64)'
        ;;
esac

UA="FlatOS-AppStore/1.0"
NL="
"

check_net() {
    curl -fsIL --connect-timeout 5 -A "$UA" "https://github.com" >/dev/null 2>&1
}

# Fetch con cache local (1 hora) para no agotar limite de API GitHub
fetch_cached() {
    local url="$1"
    local cache_name="$2"
    local ttl="${3:-3600}"
    local cfile="$CACHE_DIR/$cache_name"
    local now mtime age
    now=$(date +%s 2>/dev/null || echo 0)
    if [ -s "$cfile" ]; then
        mtime=$(stat -c %Y "$cfile" 2>/dev/null || echo 0)
        age=$((now - mtime))
        if [ "$age" -lt "$ttl" ] && [ "$age" -ge 0 ]; then
            cat "$cfile"
            return 0
        fi
    fi
    if curl -fsSL --connect-timeout 10 --max-time 30 -A "$UA" "$url" -o "${cfile}.tmp" 2>/dev/null; then
        if [ -s "${cfile}.tmp" ]; then
            mv -f "${cfile}.tmp" "$cfile"
            cat "$cfile"
            return 0
        fi
    fi
    rm -f "${cfile}.tmp"
    [ -s "$cfile" ] && { cat "$cfile"; return 0; }
    return 1
}

# Seleccionar la mejor URL .AppImage de un JSON de release(s) GitHub segun arquitectura
pick_asset_from_gh_json() {
    local json_file="$1"
    local name_filter="$2"
    local urls="" u=""

    # Extraer URLs de .AppImage (soportando objeto single release o array de releases)
    urls=$(jq -r '
        if type=="array" then .[].assets[]? else .assets[]? end
        | select(.browser_download_url | test("\\.AppImage$"; "i"))
        | .browser_download_url
    ' "$json_file" 2>/dev/null)

    [ -z "$urls" ] && return 1

    if [ -n "$name_filter" ]; then
        urls_filtered=$(printf '%s\n' "$urls" | grep -iE "$name_filter" || true)
        [ -n "$urls_filtered" ] && urls="$urls_filtered"
    fi

    # 1) Coincidencia explicita de arquitectura (sin arquitecturas opuestas)
    u=$(printf '%s\n' "$urls" | grep -iE "$ARCH_INCLUDE_RE" | grep -viE "$ARCH_EXCLUDE_RE" | head -n1)
    [ -n "$u" ] && { printf '%s\n' "$u"; return 0; }

    # 2) En 64-bit, aceptar AppImage sin sufijo de arquitectura si no es de otra arquitectura
    if [ "$ARCH_MODE" = "64" ]; then
        u=$(printf '%s\n' "$urls" | grep -viE "$ARCH_EXCLUDE_RE" | head -n1)
        [ -n "$u" ] && { printf '%s\n' "$u"; return 0; }
    fi

    return 1
}

resolve_github_repo_appimage() {
    local repo="$1"
    local filter="$2"
    local safe_key url_res=""
    safe_key=$(printf '%s' "$repo" | tr '/:' '__')
    local jfile="$CACHE_DIR/gh_${safe_key}.json"

    if fetch_cached "https://api.github.com/repos/${repo}/releases/latest" "gh_${safe_key}_latest.json" 3600 > /dev/null; then
        url_res=$(pick_asset_from_gh_json "$CACHE_DIR/gh_${safe_key}_latest.json" "$filter")
        [ -n "$url_res" ] && { printf '%s\n' "$url_res"; return 0; }
    fi

    if fetch_cached "https://api.github.com/repos/${repo}/releases?per_page=100" "gh_${safe_key}_list.json" 3600 > /dev/null; then
        url_res=$(pick_asset_from_gh_json "$CACHE_DIR/gh_${safe_key}_list.json" "$filter")
        [ -n "$url_res" ] && { printf '%s\n' "$url_res"; return 0; }
    fi
    return 1
}

create_shortcut() {
    local app_name="$1"
    local app_file="$2"
    local safe_id desk_file
    safe_id=$(printf '%s' "$app_name" | tr -cd 'A-Za-z0-9_-' | tr '[:upper:]' '[:lower:]')
    [ -z "$safe_id" ] && safe_id="appimage-$(date +%s)"
    desk_file="$DESKTOP_DIR/appimage-${safe_id}.desktop"
    cat > "$desk_file" <<DESK_EOF
[Desktop Entry]
Type=Application
Name=$app_name
Comment=AppImage portable en $APP_DIR
Exec=/usr/local/bin/flatos-appimage "$app_file"
Icon=application-x-executable
Terminal=false
Categories=Utility;
DESK_EOF
    chmod 644 "$desk_file"
    command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true
}

download_and_install_url() {
    local app_name="$1"
    local url="$2"
    local base_fn target_file tmp_file total_bytes

    base_fn=$(basename "${url%%\?*}")
    case "$base_fn" in
        *.AppImage|*.appimage) ;;
        *) base_fn="${app_name}-${ARCH_RAW}.AppImage" ;;
    esac
    base_fn=$(printf '%s' "$base_fn" | tr -cd 'A-Za-z0-9._+-')
    target_file="$APP_DIR/$base_fn"
    tmp_file="$APP_DIR/.${base_fn}.part"

    total_bytes=$(curl -fsIL --connect-timeout 8 -A "$UA" "$url" 2>/dev/null | awk 'BEGIN{IGNORECASE=1} /^content-length:/{len=$2} END{gsub("\r","",len); print len+0}')
    [ -z "$total_bytes" ] && total_bytes=0

    rm -f "$tmp_file"
    (
        curl -fL --connect-timeout 15 -A "$UA" "$url" -o "$tmp_file" >/dev/null 2>&1 &
        dl_pid=$!
        while kill -0 "$dl_pid" 2>/dev/null; do
            cur_bytes=$(stat -c %s "$tmp_file" 2>/dev/null || echo 0)
            cur_mb=$((cur_bytes / 1024 / 1024))
            if [ "$total_bytes" -gt 0 ]; then
                tot_mb=$((total_bytes / 1024 / 1024))
                pct=$((cur_bytes * 100 / total_bytes))
                [ "$pct" -gt 99 ] && pct=99
                echo "$pct"
                echo "# Descargando $app_name ($cur_mb MB / $tot_mb MB)..."
            else
                echo "# Descargando $app_name (${cur_mb} MB)..."
            fi
            sleep 1
        done
        wait "$dl_pid" || exit 1
        echo "100"
        echo "# Verificando archivo descargado..."
    ) | zenity --progress --title="Descargando AppImage ($ARCH_LABEL)" \
        --text="Conectando con servidor..." --percentage=0 --auto-close --width=460 2>/dev/null

    if [ ! -s "$tmp_file" ]; then
        rm -f "$tmp_file"
        zenity --error --title="FlatOS AppStore" --text="Error al descargar $app_name.\nVerifica tu conexion a Internet (WiFi/Red)." --width=420 2>/dev/null
        return 1
    fi

    # Validar que no sea una pagina HTML de error
    if head -c 16 "$tmp_file" 2>/dev/null | grep -qiE '<!doctype|<html'; then
        rm -f "$tmp_file"
        zenity --error --title="FlatOS AppStore" --text="El servidor no devolvio un binario AppImage valido." --width=420 2>/dev/null
        return 1
    fi

    mv -f "$tmp_file" "$target_file"
    chmod +x "$target_file"
    create_shortcut "$app_name" "$target_file"

    if zenity --question --title="AppImage Listo" \
        --text="$app_name se descargo sin tocar el core del sistema:\n\nArchivo: $target_file\nAcceso directo creado en tu perfil.\n\n¿Deseas abrirlo ahora?" \
        --ok-label="Ejecutar ahora" --cancel-label="Solo guardar" --width=460 2>/dev/null; then
        /usr/local/bin/flatos-appimage "$target_file" >/dev/null 2>&1 &
    fi
    return 0
}

install_from_spec() {
    local app_name="$1"
    local spec="$2"
    local filter="${3:-}"
    local dl_url=""

    if ! check_net; then
        zenity --error --title="Sin Conexion" --text="No hay acceso a Internet.\nConecta el WiFi o Ethernet desde 'WiFi y Red' primero." --width=420 2>/dev/null
        return 1
    fi

    case "$spec" in
        gh:*)
            repo="${spec#gh:}"
            zenity --info --title="Buscando AppImage" --text="Consultando ultima version $ARCH_LABEL en GitHub:\n$repo..." --timeout=2 --width=420 2>/dev/null || true
            dl_url=$(resolve_github_repo_appimage "$repo" "$filter")
            ;;
        gh32:*)
            repo="${spec#gh32:}"
            zenity --info --title="Buscando AppImage 32-bit" --text="Consultando version 32-bit en GitHub:\n$repo..." --timeout=2 --width=420 2>/dev/null || true
            dl_url=$(resolve_github_repo_appimage "$repo" "$filter")
            if [ -z "$dl_url" ] && [ -s "$CACHE_DIR/gh_$(printf '%s' "$repo" | tr '/:' '__')_list.json" ]; then
                dl_url=$(jq -r '.[].assets[]? | select(.browser_download_url | test("\\.AppImage$"; "i")) | .browser_download_url' "$CACHE_DIR/gh_$(printf '%s' "$repo" | tr '/:' '__')_list.json" 2>/dev/null | grep -iE "${filter:-.}" | grep -viE "$ARCH_EXCLUDE_RE" | head -n1)
            fi
            ;;
        url:*)
            dl_url="${spec#url:}"
            ;;
        https://*|http://*)
            dl_url="$spec"
            ;;
    esac

    if [ -z "$dl_url" ]; then
        zenity --error --title="No disponible para $ARCH_LABEL" \
            --text="No se encontro ningun archivo .AppImage compatible con $ARCH_LABEL para '$app_name'.\n\nNota: Muchas apps modernas solo compilan AppImage en 64-bit; en 32-bit usa las del catalogo 32-bit o paquetes APT (sudo apt install)." \
            --width=460 2>/dev/null
        return 1
    fi

    download_and_install_url "$app_name" "$dl_url"
}

browse_curated() {
    local rows=""
    if [ "$ARCH_MODE" = "32" ]; then
        # Catalogo 32-bit (x86/i386/i686): apps base + escaneo en vivo de 32-bit-AppImage-packages-database
        rows="Chromium (32-bit)|Navegador|Navegador web Chromium 32-bit|gh32:ivan-hc/32-bit-AppImage-packages-database|chromium
GIMP (32-bit)|Graficos|Editor de imagenes GNU GIMP 32-bit|gh32:ivan-hc/32-bit-AppImage-packages-database|gimp
VLC (32-bit)|Multimedia|Reproductor multimedia VLC 32-bit|gh32:ivan-hc/32-bit-AppImage-packages-database|vlc
KDE-Games (32-bit)|Juegos|Coleccion de juegos KDE 32-bit|gh32:ivan-hc/32-bit-AppImage-packages-database|kde
AppImageUpdate (32-bit)|Utilidades|Actualizador oficial AppImage i386|gh:AppImageCommunity/AppImageUpdate"
        if fetch_cached "https://api.github.com/repos/ivan-hc/32-bit-AppImage-packages-database/releases?per_page=100" "db32_releases.json" 3600 >/dev/null 2>&1; then
            extra_32=$(jq -r '.[] | .assets[]? | select(.browser_download_url | test("\\.AppImage$"; "i")) | "\(.name)|32-bit DB|AppImage portable 32-bit (i386/i686)|url:\(.browser_download_url)"' "$CACHE_DIR/db32_releases.json" 2>/dev/null | head -n 60)
            if [ -n "$extra_32" ]; then
                rows="${rows}${NL}${extra_32}"
            fi
        fi
    else
        rows="Firefox|Navegador|Navegador web Mozilla Firefox|gh:ivan-hc/Firefox-appimage
Chromium|Navegador|Navegador web Google Chromium|gh:ivan-hc/Chromium-Web-Browser-appimage
Thunderbird|Correo|Cliente de correo Mozilla Thunderbird|gh:ivan-hc/Thunderbird-appimage
VLC|Multimedia|Reproductor multimedia universal VLC|gh:ivan-hc/VLC-appimage
FreeTube|Multimedia|Reproductor de YouTube sin anuncios|gh:FreeTubeApp/FreeTube
Shotcut|Multimedia|Editor de video profesional Shotcut|gh:mltframework/shotcut
Audacity|Audio|Editor y grabador de audio multipista|gh:audacity/audacity
GIMP|Graficos|Editor avanzado de imagenes GNU GIMP|gh:ivan-hc/GIMP-appimage
Flameshot|Utilidades|Capturas de pantalla con anotaciones|gh:flameshot-org/flameshot
LibreOffice|Oficina|Suite ofimatica LibreOffice completa|gh:ivan-hc/LibreOffice-appimage
ONLYOFFICE|Oficina|Suite compatible con Word/Excel/PPT|gh:ONLYOFFICE/appimage-desktopeditors
Obsidian|Productividad|Notas Markdown y organizador personal|gh:obsidianmd/obsidian-releases
Joplin|Productividad|Notas cifradas y tareas multiplataforma|gh:laurent22/joplin
Logseq|Productividad|Base de conocimiento y notas en grafos|gh:logseq/logseq
QOwnNotes|Productividad|Notas Markdown rapidas y ligeras|gh:pbek/QOwnNotes
VSCodium|Desarrollo|Editor de codigo (VS Code Open Source)|gh:VSCodium/vscodium
Neovim|Desarrollo|Editor de codigo ultrarrapido en terminal|gh:neovim/neovim
KeePassXC|Seguridad|Gestor de contraseñas local cifrado|gh:keepassxreboot/keepassxc
Bitwarden|Seguridad|Gestor de contraseñas en la nube|gh:bitwarden/clients
LocalSend|Red|Enviar archivos por WiFi a PC o movil|gh:localsend/localsend
RustDesk|Red|Escritorio remoto rapido y seguro|gh:rustdesk/rustdesk
Heroic Games|Gaming|Launcher para Epic Games, GOG y Amazon|gh:Heroic-Games-Launcher/HeroicGamesLauncher
Prism Launcher|Gaming|Launcher avanzado para Minecraft|gh:PrismLauncher/PrismLauncher
DuckStation|Gaming|Emulador rapido de PlayStation 1 (PS1)|gh:stenzek/duckstation
PCSX2|Gaming|Emulador de PlayStation 2 (PS2)|gh:PCSX2/pcsx2
AppImageUpdate|Utilidades|Actualizador oficial para AppImages|gh:AppImageCommunity/AppImageUpdate"
    fi

    OLD_IFS="$IFS"
    set -- --list --print-column=1 --title="AppStore FlatOS - Catalogo $ARCH_LABEL" \
        --text="Selecciona una aplicacion para descargar en $APP_DIR (sin tocar el core):" \
        --column="Aplicacion" --column="Categoria" --column="Descripcion" \
        --width=700 --height=470
    IFS="$NL"
    for r in $rows; do
        [ -z "$r" ] && continue
        c_name=$(printf '%s' "$r" | cut -d'|' -f1)
        c_cat=$(printf '%s' "$r" | cut -d'|' -f2)
        c_desc=$(printf '%s' "$r" | cut -d'|' -f3)
        set -- "$@" "$c_name" "$c_cat" "$c_desc"
    done
    IFS="$OLD_IFS"

    sel=$(zenity "$@" 2>/dev/null) || return 0
    [ -z "$sel" ] && return 0

    match_row=$(printf '%s\n' "$rows" | awk -F'|' -v k="$sel" '$1==k{print; exit}')
    spec=$(printf '%s' "$match_row" | cut -d'|' -f4)
    filt=$(printf '%s' "$match_row" | cut -d'|' -f5)
    install_from_spec "$sel" "$spec" "$filt"
}

browse_online_hub() {
    if ! check_net; then
        zenity --error --title="Sin Conexion" --text="Se requiere Internet para consultar el catalogo AppImageHub." --width=380 2>/dev/null
        return 1
    fi

    query=$(zenity --entry --title="Buscar en AppImageHub Online ($ARCH_LABEL)" \
        --text="Escribe nombre o categoria (ej: game, browser, code, music, editor) o deja vacio:" \
        --width=500 2>/dev/null) || return 0

    if ! fetch_cached "https://appimage.github.io/feed.json" "appimagehub_feed.json" 7200 >/dev/null 2>&1; then
        zenity --error --title="Error de Red" --text="No se pudo descargar el catalogo de AppImageHub." --width=380 2>/dev/null
        return 1
    fi

    hub_list=$(jq -r --arg q "$query" '
        .items[]?
        | select(.links != null)
        | .name as $n
        | (.description // "Aplicacion AppImage") as $d
        | ((.categories // ["App"]) | join(",")) as $c
        | ([.links[]? | select(.type=="Download" or .type=="GitHub") | .url] | first // "") as $u
        | select($u != "")
        | select(($q == "") or ($n | test($q; "i")) or ($d | test($q; "i")) or ($c | test($q; "i")))
        | "\($n)|\($c)|\($d)|\($u)"
    ' "$CACHE_DIR/appimagehub_feed.json" 2>/dev/null | head -n 150)

    if [ -z "$hub_list" ]; then
        zenity --info --title="AppImageHub" --text="No se encontraron apps para '$query'." --width=340 2>/dev/null
        return 0
    fi

    OLD_IFS="$IFS"
    set -- --list --print-column=1 --title="AppImageHub Online ($ARCH_LABEL)" \
        --text="Resultados encontrados (max 150). Selecciona una app para descargar en $ARCH_LABEL:" \
        --column="Nombre" --column="Categoria" --column="Descripcion" \
        --width=720 --height=470
    IFS="$NL"
    for r in $hub_list; do
        [ -z "$r" ] && continue
        c_name=$(printf '%s' "$r" | cut -d'|' -f1)
        c_cat=$(printf '%s' "$r" | cut -d'|' -f2 | cut -c1-18)
        c_desc=$(printf '%s' "$r" | cut -d'|' -f3 | tr '\n\r' ' ' | cut -c1-58)
        set -- "$@" "$c_name" "$c_cat" "$c_desc"
    done
    IFS="$OLD_IFS"

    sel=$(zenity "$@" 2>/dev/null) || return 0
    [ -z "$sel" ] && return 0

    sel_url=$(printf '%s\n' "$hub_list" | awk -F'|' -v k="$sel" '$1==k{print $4; exit}')
    case "$sel_url" in
        *.AppImage|*.appimage)
            install_from_spec "$sel" "url:$sel_url" ;;
        *github.com/*)
            gh_repo=$(printf '%s' "$sel_url" | sed -n 's|.*github\.com/\([^/]*/[^/]*\).*|\1|p' | sed 's|\.git$||')
            if [ -n "$gh_repo" ]; then
                install_from_spec "$sel" "gh:$gh_repo"
            else
                zenity --error --title="AppImageHub" --text="No se pudo extraer repositorio de: $sel_url" --width=420 2>/dev/null
            fi ;;
        *)
            zenity --error --title="AppImageHub" --text="Enlace no directo ($sel_url).\nUsa 'Instalar desde URL / GitHub' si conoces el link directo." --width=440 2>/dev/null ;;
    esac
}

install_custom_url() {
    input=$(zenity --entry --title="Instalar desde URL o GitHub ($ARCH_LABEL)" \
        --text="Pega una URL directa .AppImage O un repositorio GitHub (ej: keepassxreboot/keepassxc):" \
        --width=540 2>/dev/null) || return 0
    [ -z "$input" ] && return 0

    case "$input" in
        *.AppImage*|*.appimage*)
            app_n=$(basename "${input%%\?*}" .AppImage)
            install_from_spec "$app_n" "url:$input" ;;
        *github.com/*)
            gh_repo=$(printf '%s' "$input" | sed -n 's|.*github\.com/\([^/]*/[^/]*\).*|\1|p' | sed 's|\.git$||')
            app_n=$(basename "$gh_repo")
            install_from_spec "$app_n" "gh:$gh_repo" ;;
        */*)
            app_n=$(basename "$input")
            install_from_spec "$app_n" "gh:$input" ;;
        *)
            install_from_spec "CustomApp" "url:$input" ;;
    esac
}

manage_installed() {
    while true; do
        rows=""
        for f in "$APP_DIR"/*.AppImage "$APP_DIR"/*.appimage; do
            [ -f "$f" ] || continue
            bname=$(basename "$f")
            sz=$(du -h "$f" 2>/dev/null | awk '{print $1}')
            rows="${rows}${bname}|${sz}|${f}${NL}"
        done

        if [ -z "$rows" ]; then
            zenity --info --title="Mis AppImages" --text="Aun no tienes AppImages en $APP_DIR.\nDescarga uno desde el Catalogo." --width=400 2>/dev/null
            return 0
        fi

        OLD_IFS="$IFS"
        set -- --list --print-column=1 --title="Mis AppImages ($APP_DIR)" \
            --text="Apps portables guardadas sin tocar el core:" \
            --column="Archivo" --column="Tamaño" --column="Ruta" \
            --width=620 --height=360
        IFS="$NL"
        for r in $rows; do
            [ -z "$r" ] && continue
            set -- "$@" "$(printf '%s' "$r" | cut -d'|' -f1)" "$(printf '%s' "$r" | cut -d'|' -f2)" "$(printf '%s' "$r" | cut -d'|' -f3)"
        done
        IFS="$OLD_IFS"

        sel=$(zenity "$@" 2>/dev/null) || return 0
        [ -z "$sel" ] && return 0
        sel_path="$APP_DIR/$sel"

        act=$(zenity --list --title="$sel" --text="Accion para $sel:" --column="Accion" \
            "Ejecutar AppImage" \
            "Crear Acceso Directo en Perfil" \
            "Eliminar AppImage" --width=360 --height=240 2>/dev/null) || continue

        case "$act" in
            "Ejecutar AppImage")
                /usr/local/bin/flatos-appimage "$sel_path" >/dev/null 2>&1 & ;;
            "Crear Acceso Directo en Perfil")
                create_shortcut "${sel%.AppImage}" "$sel_path"
                zenity --info --title="Acceso Directo" --text="Acceso directo guardado en $DESKTOP_DIR" --width=360 2>/dev/null ;;
            "Eliminar AppImage")
                if zenity --question --title="Confirmar" --text="¿Eliminar $sel de $APP_DIR?" --width=360 2>/dev/null; then
                    rm -f "$sel_path"
                    safe_id=$(printf '%s' "${sel%.AppImage}" | tr -cd 'A-Za-z0-9_-' | tr '[:upper:]' '[:lower:]')
                    rm -f "$DESKTOP_DIR/appimage-${safe_id}.desktop" 2>/dev/null || true
                fi ;;
        esac
    done
}

while true; do
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    if [ "$L" = "es" ]; then
        choice=$(zenity --list --title="FlatOS AppStore - $ARCH_LABEL" \
            --text="Tienda Portable AppImage (guarda en $APP_DIR)" \
            --column="ID" --column="Seccion" --column="Descripcion" \
            "curated"   "Catalogo Recomendado ($ARCH_MODE-bit)" "Apps recomendadas y base 32-bit para $ARCH_LABEL" \
            "hub"       "Explorar AppImageHub Online" "Buscar cientos de AppImages en vivo y filtrar por $ARCH_MODE-bit" \
            "url"       "Instalar desde URL / GitHub" "Pegar link .AppImage o usuario/repo de GitHub" \
            "installed" "Mis AppImages Instalados" "Ejecutar, crear accesos o borrar apps en $APP_DIR" \
            "folder"    "Abrir Carpeta AppImages" "Ver archivos en $APP_DIR con el explorador" \
            --print-column=1 --hide-column=1 --width=640 --height=370 2>/dev/null) || exit 0
    else
        choice=$(zenity --list --title="FlatOS AppStore - $ARCH_LABEL" \
            --text="Portable AppImage Store (saves to $APP_DIR)" \
            --column="ID" --column="Section" --column="Description" \
            "curated"   "Recommended Catalog ($ARCH_MODE-bit)" "Recommended apps and 32-bit catalog for $ARCH_LABEL" \
            "hub"       "Explore AppImageHub Online" "Search hundreds of AppImages live and filter by $ARCH_MODE-bit" \
            "url"       "Install from URL / GitHub" "Paste direct .AppImage URL or GitHub owner/repo" \
            "installed" "My Installed AppImages" "Run, create shortcuts or delete apps in $APP_DIR" \
            "folder"    "Open AppImages Folder" "Browse $APP_DIR in file manager" \
            --print-column=1 --hide-column=1 --width=640 --height=370 2>/dev/null) || exit 0
    fi

    case "$choice" in
        curated)   browse_curated ;;
        hub)       browse_online_hub ;;
        url)       install_custom_url ;;
        installed) manage_installed ;;
        folder)    /usr/bin/pcmanfm "$APP_DIR" >/dev/null 2>&1 & ;;
    esac
done
STORE_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-appstore"

    # --- Control de Volumen y Audio Multi-Tarjeta (/usr/local/bin/flatos-volume) ---
    sudo tee "$rootfs/usr/local/bin/flatos-volume" >/dev/null <<'VOL_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

ACONF="$HOME/.config/flatos/audio.conf"
mkdir -p "$HOME/.config/flatos"
AUDIO_CARD=""
[ -f "$ACONF" ] && . "$ACONF"

use_pulse() {
    command -v pactl >/dev/null 2>&1 && pactl info >/dev/null 2>&1
}

probe_audio_hw() {
    if [ "$(id -u)" -eq 0 ]; then
        /usr/local/bin/flatos-hw-init --sound-only >/dev/null 2>&1 || /usr/local/bin/flatos-hw-init >/dev/null 2>&1 || true
    elif command -v sudo >/dev/null 2>&1; then
        sudo -n /usr/local/bin/flatos-hw-init --sound-only >/dev/null 2>&1 || sudo -n /usr/local/bin/flatos-hw-init >/dev/null 2>&1 || true
    fi
}

list_alsa_cards() {
    if [ -r /proc/asound/cards ]; then
        out_c=$(awk '/^ *[0-9]+ /{
            idx=$1;
            sub(/^ *[0-9]+ */,"");
            if ($0 ~ /^\[/) {
                sub(/^\[/,"");
                sub(/\] *: */,"|");
            } else {
                sub(/^ *: */,"");
            }
            gsub(/^ +| +$/,"");
            print idx"|"$0
        }' /proc/asound/cards 2>/dev/null)
        if [ -n "$out_c" ]; then
            printf '%s\n' "$out_c"
            return 0
        fi
    fi
    if command -v aplay >/dev/null 2>&1; then
        LC_ALL=C aplay -l 2>/dev/null | awk '/^card [0-9]+:/{
            c=$2; sub(/:/,"",c);
            sub(/^card [0-9]+: */,"");
            if (!seen[c]++) print c"|"$0
        }'
    fi
}

find_ctrl_on_card() {
    local cnum="$1"
    command -v amixer >/dev/null 2>&1 || return 1
    for c in Master Speaker Headphone Front PCM DAC "Line Out"; do
        if amixer -c "$cnum" sget "$c" 2>/dev/null | grep -qE '%|Playback'; then
            echo "$c"
            return 0
        fi
    done
    first_c=$(amixer -c "$cnum" scontrols 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | while read -r sc; do
        if amixer -c "$cnum" sget "$sc" 2>/dev/null | grep -q '%'; then
            echo "$sc"
            break
        fi
    done)
    if [ -n "$first_c" ]; then
        echo "$first_c"
        return 0
    fi
    return 1
}

resolve_alsa_target() {
    command -v amixer >/dev/null 2>&1 || return 1
    local cards non_hdmi hdmi_c cnum cdesc ctrl
    cards=$(list_alsa_cards)
    if [ -z "$cards" ]; then
        return 1
    fi
    if [ -n "$AUDIO_CARD" ] && printf '%s\n' "$cards" | grep -q "^${AUDIO_CARD}|"; then
        ctrl=$(find_ctrl_on_card "$AUDIO_CARD" || true)
        if [ -n "$ctrl" ]; then
            echo "${AUDIO_CARD}|${ctrl}"
            return 0
        fi
    fi
    # Prefer non-HDMI analog/USB/PCI cards with a mixer control first
    non_hdmi=$(printf '%s\n' "$cards" | grep -vi 'HDMI' || true)
    hdmi_c=$(printf '%s\n' "$cards" | grep -i 'HDMI' || true)
    for group in "$non_hdmi" "$hdmi_c"; do
        [ -z "$group" ] && continue
        while IFS='|' read -r cnum cdesc; do
            [ -z "$cnum" ] && continue
            ctrl=$(find_ctrl_on_card "$cnum" || true)
            if [ -n "$ctrl" ]; then
                echo "${cnum}|${ctrl}"
                return 0
            fi
        done <<EOF_CARDS
$group
EOF_CARDS
    done
    # Fallback: prefer first non-HDMI card even if UCM/mixer control is uninitialized
    cnum=$(printf '%s\n' "$non_hdmi" | head -n1 | cut -d'|' -f1)
    [ -z "$cnum" ] && cnum=$(printf '%s\n' "$cards" | head -n1 | cut -d'|' -f1)
    if [ -n "$cnum" ]; then
        ctrl=$(amixer -c "$cnum" scontrols 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n1 || true)
        if [ -z "$ctrl" ] && command -v alsactl >/dev/null 2>&1; then
            if [ "$(id -u)" -eq 0 ]; then
                alsactl init "$cnum" >/dev/null 2>&1 || true
            else
                sudo -n alsactl init "$cnum" >/dev/null 2>&1 || true
            fi
            ctrl=$(find_ctrl_on_card "$cnum" || amixer -c "$cnum" scontrols 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n1 || true)
        fi
        echo "${cnum}|${ctrl:-Master}"
        return 0
    fi
    return 1
}

set_default_card() {
    local cnum="$1"
    AUDIO_CARD="$cnum"
    printf 'AUDIO_CARD=%s\n' "$cnum" > "$ACONF"
    if [ "$(id -u)" -eq 0 ]; then
        printf 'defaults.pcm.card %s\ndefaults.ctl.card %s\n' "$cnum" "$cnum" > /etc/asound.conf 2>/dev/null || true
    elif command -v sudo >/dev/null 2>&1; then
        printf 'defaults.pcm.card %s\ndefaults.ctl.card %s\n' "$cnum" "$cnum" | sudo -n tee /etc/asound.conf >/dev/null 2>&1 || true
    fi
}

get_vol_info() {
    if use_pulse; then
        muted=$(LC_ALL=C pactl get-sink-mute @DEFAULT_SINK@ 2>/dev/null | awk '{print $2}')
        pct=$(LC_ALL=C pactl get-sink-volume @DEFAULT_SINK@ 2>/dev/null | grep -oE '[0-9]+%' | head -n1 | tr -d '%')
        [ -z "$pct" ] && pct=0
        [ "$muted" = "yes" ] && echo "1 $pct" || echo "0 $pct"
        return 0
    fi
    target=$(resolve_alsa_target) || { echo "none 0"; return 0; }
    cnum=${target%%|*}
    ctrl=${target#*|}
    out=$(LC_ALL=C amixer -c "$cnum" sget "$ctrl" 2>/dev/null)
    pct=$(printf '%s\n' "$out" | grep -oE '[0-9]+%' | head -n1 | tr -d '%')
    [ -z "$pct" ] && pct=75
    if printf '%s\n' "$out" | grep -q '\[off\]'; then
        echo "1 $pct"
    else
        echo "0 $pct"
    fi
}

save_alsa() {
    if command -v alsactl >/dev/null 2>&1; then
        if [ "$(id -u)" -eq 0 ]; then
            alsactl store >/dev/null 2>&1 || true
        else
            sudo -n alsactl store >/dev/null 2>&1 || true
        fi
    fi
}

unmute_card_alsa() {
    local cnum="$1"
    for c in Master PCM Speaker Headphone Front DAC; do
        amixer -c "$cnum" sset "$c" unmute >/dev/null 2>&1 || true
    done
}

set_vol() {
    nv="$1"
    [ "$nv" -lt 0 ] 2>/dev/null && nv=0
    [ "$nv" -gt 100 ] 2>/dev/null && nv=100
    if use_pulse; then
        if [ "$nv" -eq 0 ]; then
            pactl set-sink-mute @DEFAULT_SINK@ 1 >/dev/null 2>&1 || true
        else
            pactl set-sink-mute @DEFAULT_SINK@ 0 >/dev/null 2>&1 || true
            pactl set-sink-volume @DEFAULT_SINK@ "${nv}%" >/dev/null 2>&1 || true
        fi
        return 0
    fi
    target=$(resolve_alsa_target) || return 1
    cnum=${target%%|*}
    ctrl=${target#*|}
    if [ "$nv" -eq 0 ]; then
        amixer -c "$cnum" sset "$ctrl" 0% mute >/dev/null 2>&1 || true
    else
        unmute_card_alsa "$cnum"
        amixer -c "$cnum" sset "$ctrl" "${nv}%" unmute >/dev/null 2>&1 || true
    fi
    save_alsa
}

toggle_mute() {
    if use_pulse; then
        pactl set-sink-mute @DEFAULT_SINK@ toggle >/dev/null 2>&1 || true
        return 0
    fi
    target=$(resolve_alsa_target) || return 1
    cnum=${target%%|*}
    ctrl=${target#*|}
    if LC_ALL=C amixer -c "$cnum" sget "$ctrl" 2>/dev/null | grep -q '\[off\]'; then
        unmute_card_alsa "$cnum"
        amixer -c "$cnum" sset "$ctrl" unmute >/dev/null 2>&1 || true
    else
        amixer -c "$cnum" sset "$ctrl" mute >/dev/null 2>&1 || true
    fi
    save_alsa
}

step_vol() {
    delta="$1"
    info=$(get_vol_info)
    st=${info%% *}; cur=${info#* }
    [ "$st" = "none" ] && exit 0
    nv=$((cur + delta))
    [ "$nv" -lt 0 ] && nv=0
    [ "$nv" -gt 100 ] && nv=100
    set_vol "$nv"
}

select_audio_card_gui() {
    cards=$(list_alsa_cards)
    [ -z "$cards" ] && return 1
    OLD_IFS="$IFS"
    NL='
'
    set -- --list --radiolist --print-column=2 --title="Audio Output Card" \
        --column="Sel" --column="ID" --column="Sound Device" --width=500 --height=260
    IFS="$NL"
    for r in $cards; do
        [ -z "$r" ] && continue
        cid=$(printf '%s' "$r" | cut -d'|' -f1)
        cnm=$(printf '%s' "$r" | cut -d'|' -f2-)
        sel=FALSE
        [ "$cid" = "${AUDIO_CARD:-0}" ] && sel=TRUE
        set -- "$@" "$sel" "$cid" "$cnm"
    done
    IFS="$OLD_IFS"
    pick_c=$(zenity "$@" 2>/dev/null) || return 0
    [ -n "$pick_c" ] && set_default_card "$pick_c"
}

case "${1:-}" in
    --status)
        info=$(get_vol_info)
        st=${info%% *}; cur=${info#* }
        if [ "$st" = "none" ]; then
            echo "Vol: --"
        elif [ "$st" = "1" ] || [ "$cur" -eq 0 ]; then
            echo "Vol: MUTE"
        else
            echo "Vol: ${cur}%"
        fi
        exit 0 ;;
    --up)
        step_vol 5
        exit 0 ;;
    --down)
        step_vol -5
        exit 0 ;;
    --toggle)
        toggle_mute
        exit 0 ;;
    --set)
        set_vol "${2:-75}"
        exit 0 ;;
esac

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
auto_probed=0
while true; do
    info=$(get_vol_info)
    st=${info%% *}; cur=${info#* }
    if [ "$st" = "none" ] && [ "$auto_probed" -eq 0 ]; then
        auto_probed=1
        probe_audio_hw
        info=$(get_vol_info)
        st=${info%% *}; cur=${info#* }
    fi
    if [ "$st" = "none" ]; then
        pci_a=$(lspci -nnk 2>/dev/null | awk '/Audio|Multimedia|Sound|0401|0403/{p=2} p>0{print; p--}' | tr '\n' ' ' | sed 's/  */ /g')
        [ -z "$pci_a" ] && pci_a=$(lspci -nn 2>/dev/null | grep -iE 'audio|multimedia|sound' | head -n 3 | tr '\n' '; ')
        usb_a=$(lsusb 2>/dev/null | grep -iE 'audio|sound|headset|dac|mic' | head -n 2 | tr '\n' '; ')
        if [ "$L" = "es" ]; then
            ttl="Audio - FlatOS"
            msg="No se detecto tarjeta de sonido activa en ALSA.\nHardware PCI: ${pci_a:-No detectado}\nAudio USB: ${usb_a:-Ninguno}\n\nPuedes recargar drivers de audio y volver a escanear."
            act=$(zenity --list --title="$ttl" --text="$msg" --column="ID" --column="Accion" \
                "reload" "Recargar drivers de sonido y escanear" \
                "mixer"  "Abrir Alsamixer (terminal)" \
                --print-column=1 --hide-column=1 --width=520 --height=260 2>/dev/null) || exit 0
        else
            ttl="Audio - FlatOS"
            msg="No active ALSA sound card detected.\nPCI Hardware: ${pci_a:-None detected}\nUSB Audio: ${usb_a:-None}\n\nYou can reload audio kernel drivers and rescan."
            act=$(zenity --list --title="$ttl" --text="$msg" --column="ID" --column="Action" \
                "reload" "Reload audio drivers & rescan" \
                "mixer"  "Open Alsamixer (terminal)" \
                --print-column=1 --hide-column=1 --width=520 --height=260 2>/dev/null) || exit 0
        fi
        case "$act" in
            reload)
                probe_audio_hw
                sleep 1
                continue ;;
            mixer)
                xterm -geometry 90x24+70+60 -bg '#0f131a' -fg '#f1f5f9' -title 'ALSA Mixer' -e alsamixer >/dev/null 2>&1 || true
                continue ;;
            *) exit 0 ;;
        esac
    fi

    [ "$st" = "1" ] && m_lbl="MUTE" || m_lbl="${cur}%"
    cur_card_desc=$(list_alsa_cards | head -n1 | cut -d'|' -f2-)
    tinfo=$(resolve_alsa_target || true)
    if [ -n "$tinfo" ]; then
        tc=${tinfo%%|*}
        cur_card_desc=$(list_alsa_cards | awk -F'|' -v c="$tc" '$1==c{print $2; exit}')
    fi

    if command -v yad >/dev/null 2>&1; then
        if [ "$L" = "es" ]; then
            ttl="Control de Volumen"
            txt="Volumen: ${m_lbl}\nDispositivo: ${cur_card_desc:-ALSA}"
            b_mute="Silenciar"
            b_mix="Alsamixer"
            b_card="Tarjeta"
            b_ok="Aplicar"
            b_can="Cerrar"
        else
            ttl="Volume Control"
            txt="Master Volume: ${m_lbl}\nDevice: ${cur_card_desc:-ALSA}"
            b_mute="Mute"
            b_mix="Alsamixer"
            b_card="Select Card"
            b_ok="Apply"
            b_can="Close"
        fi
        val=$(yad --no-markup --center --scale --title="$ttl" --text="$txt" \
            --min-value=0 --max-value=100 --step=2 --value="$cur" \
            --button="${b_mute}:2" --button="${b_mix}:3" --button="${b_card}:4" --button="${b_ok}:0" --button="${b_can}:1" \
            --width=460 2>/dev/null)
        rc=$?
        case "$rc" in
            0)
                val_i=$(printf '%s' "$val" | tr -cd '0-9')
                [ -n "$val_i" ] && set_vol "$val_i"
                exit 0 ;;
            2)
                toggle_mute ;;
            3)
                xterm -geometry 90x24+70+60 -bg '#0f131a' -fg '#f1f5f9' -title 'ALSA Mixer' -e alsamixer >/dev/null 2>&1 || true ;;
            4)
                select_audio_card_gui || true ;;
            *)
                exit 0 ;;
        esac
    else
        [ "$L" = "es" ] && ttl="Volumen (${m_lbl})" || ttl="Master Volume (${m_lbl})"
        val=$(zenity --scale --title="$ttl" --text="0 - 100:" --min-value=0 --max-value=100 --value="$cur" --width=360 2>/dev/null) || exit 0
        set_vol "$val"
        exit 0
    fi
done
VOL_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-volume"

    # --- Control de Brillo de Pantalla (/usr/local/bin/flatos-brightness) ---
    sudo tee "$rootfs/usr/local/bin/flatos-brightness" >/dev/null <<'BRI_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

BRI_CONF="$HOME/.config/flatos/brightness"
SET_CONF="$HOME/.config/flatos/settings.conf"

get_bl_dir() {
    for d in /sys/class/backlight/*; do
        [ -d "$d" ] && [ -r "$d/max_brightness" ] && [ -r "$d/brightness" ] && { echo "$d"; return 0; }
    done
    return 1
}

get_pct() {
    bdir=$(get_bl_dir || true)
    if [ -n "$bdir" ]; then
        cur=$(cat "$bdir/brightness" 2>/dev/null || echo 0)
        max=$(cat "$bdir/max_brightness" 2>/dev/null || echo 100)
        [ "$max" -le 0 ] 2>/dev/null && max=100
        pct=$(( (cur * 100 + max / 2) / max ))
        [ "$pct" -lt 10 ] && pct=10
        [ "$pct" -gt 100 ] && pct=100
        echo "$pct"
        return 0
    fi
    if [ -f "$BRI_CONF" ]; then
        p=$(tr -cd '0-9' < "$BRI_CONF" 2>/dev/null)
        [ -n "$p" ] && { echo "$p"; return 0; }
    fi
    if [ -n "${DISPLAY:-}" ] && command -v xrandr >/dev/null 2>&1; then
        xb=$(xrandr --verbose 2>/dev/null | awk '/Brightness:/{print $2; exit}')
        if [ -n "$xb" ]; then
            awk -v b="$xb" 'BEGIN{printf "%.0f\n", b*100}'
            return 0
        fi
    fi
    echo "100"
}

set_pct() {
    pct=$(printf '%s' "$1" | tr -cd '0-9')
    [ -z "$pct" ] && pct=100
    [ "$pct" -lt 10 ] && pct=10
    [ "$pct" -gt 100 ] && pct=100
    mkdir -p "$HOME/.config/flatos"
    printf '%s\n' "$pct" > "$BRI_CONF"

    hw_ok=0
    for bdir in /sys/class/backlight/*; do
        [ -d "$bdir" ] && [ -r "$bdir/max_brightness" ] || continue
        max=$(cat "$bdir/max_brightness" 2>/dev/null || echo 100)
        [ "$max" -le 0 ] 2>/dev/null && continue
        raw=$(( max * pct / 100 ))
        [ "$raw" -lt 1 ] && raw=1
        [ "$raw" -gt "$max" ] && raw="$max"
        if [ -w "$bdir/brightness" ]; then
            printf '%s\n' "$raw" > "$bdir/brightness" 2>/dev/null && hw_ok=1
        elif command -v sudo >/dev/null 2>&1; then
            sudo -n sh -c "printf '%s\n' '$raw' > '$bdir/brightness'" 2>/dev/null && hw_ok=1
        fi
    done

    frac=$(awk -v p="$pct" 'BEGIN{printf "%.2f", p/100}')
    if [ -f "$SET_CONF" ]; then
        if grep -q '^DISPLAY_BRIGHTNESS=' "$SET_CONF" 2>/dev/null; then
            sed -i "s/^DISPLAY_BRIGHTNESS=.*/DISPLAY_BRIGHTNESS=${frac}/" "$SET_CONF" 2>/dev/null || true
        else
            printf 'DISPLAY_BRIGHTNESS=%s\n' "$frac" >> "$SET_CONF"
        fi
    fi

    if [ "$hw_ok" -eq 0 ] && [ -n "${DISPLAY:-}" ] && command -v xrandr >/dev/null 2>&1; then
        for out in $(xrandr --query 2>/dev/null | awk '/ connected/{print $1}'); do
            xrandr --output "$out" --brightness "$frac" 2>/dev/null || true
        done
    fi
}

case "${1:-}" in
    --status)
        echo "Bri: $(get_pct)%"
        exit 0 ;;
    --up)
        cur=$(get_pct)
        set_pct $((cur + 10))
        exit 0 ;;
    --down)
        cur=$(get_pct)
        set_pct $((cur - 10))
        exit 0 ;;
    --set)
        set_pct "${2:-100}"
        exit 0 ;;
    --apply)
        if [ -f "$BRI_CONF" ]; then
            saved=$(tr -cd '0-9' < "$BRI_CONF" 2>/dev/null)
            [ -n "$saved" ] && set_pct "$saved"
        fi
        exit 0 ;;
esac

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
while true; do
    cur=$(get_pct)
    if command -v yad >/dev/null 2>&1; then
        if [ "$L" = "es" ]; then
            ttl="Brillo de Pantalla"
            txt="Nivel de Brillo: ${cur}%"
            b_rst="100%"
            b_ok="Aplicar"
            b_can="Cerrar"
        else
            ttl="Screen Brightness"
            txt="Brightness Level: ${cur}%"
            b_rst="100%"
            b_ok="Apply"
            b_can="Close"
        fi
        val=$(yad --no-markup --center --scale --title="$ttl" --text="$txt" \
            --min-value=10 --max-value=100 --step=5 --value="$cur" \
            --button="${b_rst}:2" --button="${b_ok}:0" --button="${b_can}:1" \
            --width=380 2>/dev/null)
        rc=$?
        case "$rc" in
            0)
                val_i=$(printf '%s' "$val" | tr -cd '0-9')
                [ -n "$val_i" ] && set_pct "$val_i"
                exit 0 ;;
            2)
                set_pct 100
                exit 0 ;;
            *)
                exit 0 ;;
        esac
    else
        [ "$L" = "es" ] && ttl="Brillo (${cur}%)" || ttl="Screen Brightness (${cur}%)"
        val=$(zenity --scale --title="$ttl" --text="10 - 100%:" --min-value=10 --max-value=100 --value="$cur" --width=360 2>/dev/null) || exit 0
        set_pct "$val"
        exit 0
    fi
done
BRI_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-brightness"

    # --- Bluetooth OBEX Enviar/Recibir + Control (/usr/local/bin/flatos-bluetooth) ---
    sudo tee "$rootfs/usr/local/bin/flatos-bluetooth" >/dev/null <<'BT_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
export HOME="${HOME:-/root}"

if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    uid_n=$(id -u)
    if [ -S "/tmp/runtime-${USER:-root}/bus" ]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=/tmp/runtime-${USER:-root}/bus"
    elif [ -S "/run/user/$uid_n/bus" ]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid_n/bus"
    fi
fi

probe_bt_hw() {
    if [ "$(id -u)" -eq 0 ]; then
        /usr/local/bin/flatos-hw-init --bt-only >/dev/null 2>&1 || /usr/local/bin/flatos-hw-init >/dev/null 2>&1 || true
        rfkill unblock bluetooth 2>/dev/null || true
        systemctl restart bluetooth >/dev/null 2>&1 || systemctl start bluetooth >/dev/null 2>&1 || true
    elif command -v sudo >/dev/null 2>&1; then
        sudo -n /usr/local/bin/flatos-hw-init --bt-only >/dev/null 2>&1 || sudo -n /usr/local/bin/flatos-hw-init >/dev/null 2>&1 || true
        sudo -n rfkill unblock bluetooth >/dev/null 2>&1 || true
        sudo -n systemctl restart bluetooth >/dev/null 2>&1 || sudo -n systemctl start bluetooth >/dev/null 2>&1 || true
    fi
    sleep 1
}

ensure_bt_service() {
    if [ "$(id -u)" -eq 0 ]; then
        for m in bluetooth btusb hci_uart ath3k btintel btbcm btrtl btqca btmtk; do
            modprobe -q "$m" 2>/dev/null || true
        done
        rfkill unblock bluetooth 2>/dev/null || true
        command -v systemctl >/dev/null 2>&1 && systemctl start bluetooth >/dev/null 2>&1 || true
    elif command -v sudo >/dev/null 2>&1; then
        sudo -n rfkill unblock bluetooth >/dev/null 2>&1 || true
        sudo -n systemctl start bluetooth >/dev/null 2>&1 || true
    fi
}

ensure_obexd() {
    mkdir -p "$HOME"
    if ! pgrep -u "$(id -u)" -x obexd >/dev/null 2>&1; then
        for ob in /usr/libexec/bluetooth/obexd /usr/lib/bluetooth/obexd; do
            if [ -x "$ob" ]; then
                nohup "$ob" -r "$HOME" -a >/tmp/obexd-${USER:-flatos}.log 2>&1 &
                sleep 0.5
                break
            fi
        done
    fi
}

has_controller() {
    ls /sys/class/bluetooth/hci* >/dev/null 2>&1 && return 0
    bluetoothctl list 2>/dev/null | grep -q 'Controller' && return 0
    return 1
}

bt_powered() {
    has_controller || return 1
    bluetoothctl show 2>/dev/null | grep -qi "Powered: yes"
}

case "${1:-}" in
    --status)
        if ! has_controller; then
            echo "BT --"
            exit 0
        fi
        if bt_powered; then
            n_conn=$(bluetoothctl devices Connected 2>/dev/null | wc -l | tr -d ' ')
            if [ "${n_conn:-0}" -gt 0 ]; then
                echo "BT ${n_conn}C"
            else
                echo "BT ON"
            fi
        else
            echo "BT OFF"
        fi
        exit 0
        ;;
    --toggle)
        ensure_bt_service
        if ! has_controller; then
            probe_bt_hw
        fi
        if ! has_controller; then
            L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
            [ "$L" = "es" ] && msg="No se detecto adaptador Bluetooth." || msg="No Bluetooth adapter detected."
            [ -n "${DISPLAY:-}" ] && zenity --warning --title="Bluetooth" --text="$msg" --width=340 2>/dev/null || true
            exit 0
        fi
        if bt_powered; then
            bluetoothctl power off >/dev/null 2>&1 || true
        else
            bluetoothctl power on >/dev/null 2>&1 || true
            ensure_obexd
        fi
        exit 0
        ;;
esac

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)

pick_device() {
    devs=$(bluetoothctl devices 2>/dev/null | awk '{mac=$2; $1=""; $2=""; sub(/^[[:space:]]+/,""); print mac "|" $0}')
    if [ -z "$devs" ]; then
        return 1
    fi
    OLD_IFS="$IFS"
    NL='
'
    [ "$L" = "es" ] && col_dev="Dispositivo" || col_dev="Device"
    set -- --list --radiolist --print-column=2 --title="Bluetooth" \
        --text="${1:-Select Bluetooth device:}" \
        --column="Sel" --column="MAC" --column="$col_dev" \
        --width=480 --height=320
    first=TRUE
    IFS="$NL"
    for row in $devs; do
        [ -z "$row" ] && continue
        mac=$(printf '%s' "$row" | cut -d'|' -f1)
        name=$(printf '%s' "$row" | cut -d'|' -f2-)
        [ -z "$name" ] && name="$mac"
        set -- "$@" "$first" "$mac" "$name"
        first=FALSE
    done
    IFS="$OLD_IFS"
    zenity "$@" 2>/dev/null
}

do_scan() {
    ensure_bt_service
    bluetoothctl power on >/dev/null 2>&1 || true
    [ "$L" = "es" ] && stxt="Buscando dispositivos Bluetooth (7s)..." || stxt="Scanning Bluetooth devices (7s)..."
    (
        bluetoothctl --timeout 7 scan on >/dev/null 2>&1 || true
    ) | zenity --progress --pulsate --auto-close --title="Bluetooth" --text="$stxt" --width=360 2>/dev/null
}

do_send() {
    ensure_bt_service
    bluetoothctl power on >/dev/null 2>&1 || true
    ensure_obexd
    fpath="${1:-}"
    if [ -z "$fpath" ] || [ ! -f "$fpath" ]; then
        [ "$L" = "es" ] && fttl="Selecciona archivo para enviar por Bluetooth" || fttl="Select file to send via Bluetooth"
        fpath=$(zenity --file-selection --title="$fttl" --filename="$HOME/" 2>/dev/null) || return 0
    fi
    [ -f "$fpath" ] || return 0
    [ "$L" = "es" ] && pmsg="Selecciona dispositivo Bluetooth:" || pmsg="Select target Bluetooth device:"
    mac=$(pick_device "$pmsg")
    if [ -z "$mac" ]; then
        do_scan
        mac=$(pick_device "$pmsg") || return 0
    fi
    [ -z "$mac" ] && return 0

    bluetoothctl trust "$mac" >/dev/null 2>&1 || true
    bluetoothctl info "$mac" 2>/dev/null | grep -qi "Paired: yes" || bluetoothctl pair "$mac" >/dev/null 2>&1 || true

    sent_ok=0
    if command -v gdbus >/dev/null 2>&1; then
        [ "$L" = "es" ] && ptxt="Enviando $(basename "$fpath") a $mac..." || ptxt="Sending $(basename "$fpath") to $mac..."
        (
            sess=$(gdbus call --session --dest org.bluez.obex --object-path /org/bluez/obex \
                --method org.bluez.obex.Client1.CreateSession "$mac" '{"Target": <"opp">}' 2>/dev/null | grep -oE '/org/bluez/obex/client/session[0-9]+' | head -n1)
            if [ -n "$sess" ]; then
                if gdbus call --session --dest org.bluez.obex --object-path "$sess" \
                    --method org.bluez.obex.ObjectPush1.SendFile "$fpath" >/dev/null 2>&1; then
                    sleep 2
                    touch /tmp/flatos-bt-sent.ok
                fi
                gdbus call --session --dest org.bluez.obex --object-path /org/bluez/obex \
                    --method org.bluez.obex.Client1.RemoveSession "$sess" >/dev/null 2>&1 || true
            fi
        ) | zenity --progress --pulsate --auto-close --title="Bluetooth OBEX" --text="$ptxt" --width=400 2>/dev/null
        if [ -f /tmp/flatos-bt-sent.ok ]; then
            sent_ok=1
            rm -f /tmp/flatos-bt-sent.ok
        fi
    fi

    if [ "$sent_ok" -eq 0 ] && command -v obexftp >/dev/null 2>&1; then
        obexftp -b "$mac" -p "$fpath" >/dev/null 2>&1 && sent_ok=1 || true
    fi

    if [ "$sent_ok" -eq 1 ]; then
        [ "$L" = "es" ] && ok="Envio iniciado/completado a $mac." || ok="Transfer started/completed to $mac."
        zenity --info --title="Bluetooth OBEX" --text="$ok" --width=360 2>/dev/null || true
    else
        [ "$L" = "es" ] && er="No se pudo enviar el archivo a $mac. Verifica que este emparejado y aceptando archivos OBEX." || er="Could not send file to $mac. Make sure the device is paired and ready to receive OBEX files."
        zenity --error --title="Bluetooth OBEX" --text="$er" --width=420 2>/dev/null || true
    fi
}

do_receive() {
    ensure_bt_service
    bluetoothctl power on >/dev/null 2>&1 || true
    bluetoothctl discoverable-timeout 180 >/dev/null 2>&1 || true
    bluetoothctl pairable on >/dev/null 2>&1 || true
    bluetoothctl discoverable on >/dev/null 2>&1 || true
    ensure_obexd
    ctrl_info=$(bluetoothctl show 2>/dev/null | awk '/Controller/{mac=$2} /Name:/{$1=""; sub(/^[[:space:]]+/,""); nm=$0} END{print nm " (" mac ")"}')
    if [ "$L" = "es" ]; then
        ttl="Bluetooth - Recibir"
        msg="Modo Recibir Bluetooth ACTIVO (3 min).\n\nEquipo: $ctrl_info\nLos archivos recibidos se guardaran automaticamente en:\n$HOME"
        b_open="Abrir Carpeta Home"
    else
        ttl="Bluetooth - Receive"
        msg="Bluetooth Receive Mode ACTIVE (3 min).\n\nDevice: $ctrl_info\nIncoming files will be saved automatically in:\n$HOME"
        b_open="Open Home Folder"
    fi
    zenity --info --title="$ttl" --text="$msg" --ok-label="$b_open" --width=450 2>/dev/null || true
    pcmanfm "$HOME" >/dev/null 2>&1 &
}

if [ "${1:-}" = "--send" ]; then
    shift
    do_send "${1:-}"
    exit 0
elif [ "${1:-}" = "--receive" ]; then
    do_receive
    exit 0
fi

ensure_bt_service
while true; do
    if ! has_controller; then
        usb_bt=$(lsusb 2>/dev/null | grep -iE 'bluetooth|wireless|radio|csr|realtek|broadcom|intel|atheros|qualcomm|mediatek|marvell|apple' | head -n 3 | tr '\n' '; ')
        rfk_bt=$(rfkill list bluetooth 2>/dev/null | tr '\n' ' ')
        if [ "$L" = "es" ]; then
            act_nf=$(zenity --list --title="Bluetooth - FlatOS" \
                --text="No se detecto un controlador Bluetooth activo.\nHardware USB: ${usb_bt:-Ninguno detectado}\nRfkill: ${rfk_bt:-N/A}" \
                --column="ID" --column="Accion" \
                "reload" "Recargar drivers Bluetooth y volver a escanear" \
                --print-column=1 --hide-column=1 --width=500 --height=240 2>/dev/null) || exit 0
        else
            act_nf=$(zenity --list --title="Bluetooth - FlatOS" \
                --text="No active Bluetooth controller detected.\nUSB Hardware: ${usb_bt:-None detected}\nRfkill: ${rfk_bt:-N/A}" \
                --column="ID" --column="Action" \
                "reload" "Reload Bluetooth drivers & rescan" \
                --print-column=1 --hide-column=1 --width=500 --height=240 2>/dev/null) || exit 0
        fi
        if [ "$act_nf" = "reload" ]; then
            probe_bt_hw
            continue
        fi
        exit 0
    fi

    bt_powered && st="ON" || st="OFF"
    n_conn=$(bluetoothctl devices Connected 2>/dev/null | wc -l | tr -d ' ')
    if [ "$L" = "es" ]; then
        act=$(zenity --list --title="Administrador Bluetooth" \
            --text="Estado: <b>$st</b> | Conectados: <b>${n_conn:-0}</b> | Carpeta OBEX: $HOME" \
            --column="ID" --column="Accion" --column="Descripcion" \
            "toggle"  "Encender / Apagar" "Activar o desactivar Bluetooth ($st)" \
            "send"    "Enviar Archivo (OBEX)" "Enviar un archivo a otro dispositivo Bluetooth" \
            "receive" "Recibir Archivos (OBEX)" "Hacer visible (3m) y guardar archivos en HOME" \
            "scan"    "Buscar y Emparejar" "Buscar dispositivos cercanos y vincular" \
            "conn"    "Conectar / Desconectar" "Conectar o desconectar dispositivo conocido" \
            "remove"  "Eliminar Dispositivo" "Olvidar un dispositivo emparejado" \
            "folder"  "Abrir Carpeta Home" "Ver archivos recibidos en $HOME" \
            --print-column=1 --hide-column=1 --width=580 --height=360 2>/dev/null) || exit 0
    else
        act=$(zenity --list --title="Bluetooth Manager" \
            --text="Status: <b>$st</b> | Connected: <b>${n_conn:-0}</b> | OBEX Folder: $HOME" \
            --column="ID" --column="Action" --column="Description" \
            "toggle"  "Power ON / OFF" "Turn Bluetooth radio on or off ($st)" \
            "send"    "Send File (OBEX)" "Send a file to another Bluetooth device" \
            "receive" "Receive Files (OBEX)" "Make visible (3m) & auto-save incoming files to HOME" \
            "scan"    "Scan & Pair Device" "Search nearby Bluetooth devices and pair" \
            "conn"    "Connect / Disconnect" "Connect or disconnect a known device" \
            "remove"  "Remove Device" "Unpair / forget a Bluetooth device" \
            "folder"  "Open Home Folder" "View received Bluetooth files in $HOME" \
            --print-column=1 --hide-column=1 --width=580 --height=360 2>/dev/null) || exit 0
    fi

    case "$act" in
        toggle) "$0" --toggle ;;
        send) do_send ;;
        receive) do_receive ;;
        scan)
            do_scan
            mac=$(pick_device "Bluetooth:") || continue
            [ -n "$mac" ] && {
                bluetoothctl trust "$mac" >/dev/null 2>&1 || true
                bluetoothctl pair "$mac" >/dev/null 2>&1 || true
                bluetoothctl connect "$mac" >/dev/null 2>&1 || true
            }
            ;;
        conn)
            mac=$(pick_device "Bluetooth:") || continue
            [ -n "$mac" ] && {
                if bluetoothctl info "$mac" 2>/dev/null | grep -qi "Connected: yes"; then
                    bluetoothctl disconnect "$mac" >/dev/null 2>&1 || true
                else
                    bluetoothctl connect "$mac" >/dev/null 2>&1 || true
                fi
            }
            ;;
        remove)
            mac=$(pick_device "Bluetooth:") || continue
            [ -n "$mac" ] && bluetoothctl remove "$mac" >/dev/null 2>&1 || true
            ;;
        folder)
            pcmanfm "$HOME" >/dev/null 2>&1 &
            ;;
    esac
done
BT_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-bluetooth"

    # --- Captura de Pantalla y Grabador Nativo (/usr/local/bin/flatos-capture) ---
    sudo tee "$rootfs/usr/local/bin/flatos-capture" >/dev/null <<'CAP_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
export HOME="${HOME:-/root}"

PID_FILE="/tmp/flatos-rec-${USER:-flatos}.pid"
OUT_FILE="/tmp/flatos-rec-${USER:-flatos}.out"
TS_FILE="/tmp/flatos-rec-${USER:-flatos}.ts"

is_recording() {
    [ -f "$PID_FILE" ] || return 1
    p=$(cat "$PID_FILE" 2>/dev/null)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

toast_msg() {
    msg="$1"
    if command -v yad >/dev/null 2>&1; then
        (yad --no-markup --center --info --title="FlatOS Capture" --text="$msg" --timeout=2 --no-buttons --width=380 2>/dev/null || true) &
    else
        (zenity --info --title="FlatOS Capture" --text="$msg" --timeout=2 --width=360 2>/dev/null || true) &
    fi
}

take_shot() {
    mode="$1"
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    stamp=$(date +%Y%m%d_%H%M%S 2>/dev/null || echo "0000")
    [ "$L" = "es" ] && fname="Captura_${stamp}.png" || fname="Screenshot_${stamp}.png"
    out="$HOME/$fname"
    mkdir -p "$HOME"
    rc=1
    case "$mode" in
        full)
            sleep 0.25
            scrot "$out" 2>/dev/null && rc=0 ;;
        delay)
            scrot -d 5 "$out" 2>/dev/null && rc=0 ;;
        win)
            sleep 0.35
            scrot -u "$out" 2>/dev/null && rc=0 ;;
        area)
            sleep 0.25
            scrot -s -f "$out" 2>/dev/null && rc=0 ;;
    esac
    if [ "$rc" -eq 0 ] && [ -s "$out" ]; then
        [ "$L" = "es" ] && toast_msg "Captura guardada en:\n$out" || toast_msg "Screenshot saved to:\n$out"
    fi
}

start_rec() {
    with_audio="${1:-0}"
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    if is_recording; then
        stop_rec
        return 0
    fi
    if ! command -v ffmpeg >/dev/null 2>&1; then
        [ "$L" = "es" ] && msg="ffmpeg no esta instalado." || msg="ffmpeg is not installed."
        zenity --error --title="FlatOS Recorder" --text="$msg" --width=320 2>/dev/null || true
        return 1
    fi
    res=$(xrandr --current 2>/dev/null | awk '/\*/{sub(/[^0-9x].*/,"",$1); print $1; exit}')
    [ -z "$res" ] && res="1280x720"
    stamp=$(date +%Y%m%d_%H%M%S 2>/dev/null || echo "0000")
    [ "$L" = "es" ] && fname="Grabacion_${stamp}.mp4" || fname="Recording_${stamp}.mp4"
    out="$HOME/$fname"
    mkdir -p "$HOME"

    vcodec="libx264"
    ffmpeg -encoders 2>/dev/null | grep -q libx264 || vcodec="mpeg4"

    if [ "$with_audio" = "1" ] && command -v pactl >/dev/null 2>&1 && pactl info >/dev/null 2>&1; then
        nohup ffmpeg -y -f x11grab -framerate 25 -video_size "$res" -i "${DISPLAY:-:0}" \
            -f pulse -i default -vf "pad=ceil(iw/2)*2:ceil(ih/2)*2" -c:v "$vcodec" -preset ultrafast -pix_fmt yuv420p \
            -c:a aac -b:a 128k -movflags +faststart "$out" >/tmp/flatos-ffmpeg-${USER:-flatos}.log 2>&1 &
    else
        nohup ffmpeg -y -f x11grab -framerate 25 -video_size "$res" -i "${DISPLAY:-:0}" \
            -vf "pad=ceil(iw/2)*2:ceil(ih/2)*2" -c:v "$vcodec" -preset ultrafast -pix_fmt yuv420p \
            -movflags +faststart "$out" >/tmp/flatos-ffmpeg-${USER:-flatos}.log 2>&1 &
    fi
    rpid=$!
    echo "$rpid" > "$PID_FILE"
    echo "$out" > "$OUT_FILE"
    date +%s > "$TS_FILE" 2>/dev/null || echo 0 > "$TS_FILE"
    [ "$L" = "es" ] && toast_msg "Grabacion iniciada ($res) -> $fname" || toast_msg "Recording started ($res) -> $fname"
}

stop_rec() {
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    if is_recording; then
        rpid=$(cat "$PID_FILE" 2>/dev/null)
        kill -INT "$rpid" 2>/dev/null || true
        w=0
        while kill -0 "$rpid" 2>/dev/null && [ "$w" -lt 40 ]; do
            sleep 0.1
            w=$((w + 1))
        done
        kill -TERM "$rpid" 2>/dev/null || true
    fi
    out=$(cat "$OUT_FILE" 2>/dev/null || echo "$HOME")
    rm -f "$PID_FILE" "$TS_FILE"
    if [ -s "$out" ]; then
        [ "$L" = "es" ] && toast_msg "Grabacion guardada en:\n$out" || toast_msg "Recording saved to:\n$out"
    fi
}

case "${1:-}" in
    --status)
        if is_recording; then
            t0=$(cat "$TS_FILE" 2>/dev/null || echo 0)
            t1=$(date +%s 2>/dev/null || echo 0)
            el=$((t1 - t0))
            [ "$el" -lt 0 ] && el=0
            printf 'REC %02d:%02d\n' $((el / 60)) $((el % 60))
        else
            rm -f "$PID_FILE" "$TS_FILE" 2>/dev/null || true
            echo "CAP"
        fi
        exit 0
        ;;
    --shot-full)  take_shot full; exit 0 ;;
    --shot-delay) take_shot delay; exit 0 ;;
    --shot-win)   take_shot win; exit 0 ;;
    --shot-area)  take_shot area; exit 0 ;;
    --rec-start)  start_rec 0; exit 0 ;;
    --rec-start-audio) start_rec 1; exit 0 ;;
    --rec-stop)   stop_rec; exit 0 ;;
    --rec-toggle)
        if is_recording; then stop_rec; else start_rec 0; fi
        exit 0
        ;;
esac

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
if is_recording; then
    [ "$L" = "es" ] && rec_lbl="Detener Grabacion (Guardar MP4 en HOME)" || rec_lbl="Stop Recording (Save MP4 to HOME)"
    rec_id="stop"
else
    [ "$L" = "es" ] && rec_lbl="Grabar Pantalla (MP4 en HOME)" || rec_lbl="Record Screen (MP4 in HOME)"
    rec_id="rec"
fi

if [ "$L" = "es" ]; then
    act=$(zenity --list --title="Capturas y Grabador de Pantalla" \
        --text="Guardado directo en: <b>$HOME</b>" \
        --column="ID" --column="Accion" --column="Atajo" \
        "full"     "Captura Pantalla Completa" "Tecla: ImprPant" \
        "area"     "Captura de Area / Recorte" "Tecla: Shift+ImprPant" \
        "win"      "Captura Ventana Activa" "Ventana enfocada" \
        "delay"    "Captura con Temporizador (5s)" "Espera 5 segundos" \
        "$rec_id"  "$rec_lbl" "Tecla: Ctrl+Alt+R" \
        "recaud"   "Grabar Pantalla + Audio (MP4)" "Video + audio" \
        "open"     "Abrir Carpeta Home" "Ver archivos guardados" \
        --print-column=1 --hide-column=1 --width=560 --height=350 2>/dev/null) || exit 0
else
    act=$(zenity --list --title="Screenshot & Screen Recorder" \
        --text="Saved directly in: <b>$HOME</b>" \
        --column="ID" --column="Action" --column="Shortcut" \
        "full"     "Full Screen Screenshot" "Key: PrintScreen" \
        "area"     "Select Area Screenshot" "Key: Shift+PrintScreen" \
        "win"      "Active Window Screenshot" "Focused window" \
        "delay"    "Delayed Screenshot (5s)" "5-second delay" \
        "$rec_id"  "$rec_lbl" "Key: Ctrl+Alt+R" \
        "recaud"   "Record Screen + Audio (MP4)" "Video + audio" \
        "open"     "Open Home Folder" "Browse saved files" \
        --print-column=1 --hide-column=1 --width=560 --height=350 2>/dev/null) || exit 0
fi

case "$act" in
    full)   take_shot full ;;
    area)   take_shot area ;;
    win)    take_shot win ;;
    delay)  take_shot delay ;;
    rec)    start_rec 0 ;;
    stop)   stop_rec ;;
    recaud) is_recording && stop_rec || start_rec 1 ;;
    open)   pcmanfm "$HOME" >/dev/null 2>&1 & ;;
esac
CAP_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-capture"

    # --- Sincronizacion Automatica de Hora por Internet (/usr/local/bin/flatos-timesync) ---
    sudo tee "$rootfs/usr/local/bin/flatos-timesync" >/dev/null <<'TSYNC_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

if [ "${1:-}" = "--bg" ]; then
    (
        nohup "$0" --now >/tmp/flatos-timesync.log 2>&1 &
    ) >/dev/null 2>&1
    exit 0
fi

[ "$(id -u)" -eq 0 ] || exec sudo -n "$0" "$@"

if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-ntp true 2>/dev/null || true
    systemctl restart systemd-timesyncd 2>/dev/null || true
    w=0
    while [ "$w" -lt 6 ]; do
        sync_st=$(LC_ALL=C timedatectl show -p NTPSynchronized --value 2>/dev/null || echo "no")
        if [ "$sync_st" = "yes" ]; then
            command -v hwclock >/dev/null 2>&1 && hwclock --systohc 2>/dev/null || true
            exit 0
        fi
        sleep 1
        w=$((w + 1))
    done
fi

if command -v curl >/dev/null 2>&1; then
    for url in https://cloudflare.com http://deb.debian.org https://www.google.com; do
        hdr_dt=$(LC_ALL=C curl -fsI --max-time 5 "$url" 2>/dev/null | awk -F': ' 'tolower($1)=="date"{sub(/\r$/,"",$2); print $2; exit}')
        if [ -n "$hdr_dt" ] && date -u -s "$hdr_dt" >/dev/null 2>&1; then
            command -v hwclock >/dev/null 2>&1 && hwclock --systohc 2>/dev/null || true
            exit 0
        fi
    done
fi
exit 1
TSYNC_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-timesync"

    sudo tee "$rootfs/etc/NetworkManager/dispatcher.d/90-flatos-timesync" >/dev/null <<'NMTS_EOF'
#!/bin/sh
case "$2" in
    up|connectivity-change)
        /usr/local/bin/flatos-timesync --bg >/dev/null 2>&1 || true
        ;;
esac
NMTS_EOF
    sudo chmod 755 "$rootfs/etc/NetworkManager/dispatcher.d/90-flatos-timesync"

    # --- Lectores de Bateria (/usr/local/bin/flatos-bat-status & flatos-bat-info) ---
    sudo tee "$rootfs/usr/local/bin/flatos-bat-status" >/dev/null <<'BS_EOF'
#!/bin/sh
for ps in /sys/class/power_supply/*; do
    [ -r "$ps/type" ] || continue
    [ "$(cat "$ps/type" 2>/dev/null)" = "Battery" ] || continue
    cap=""
    if [ -r "$ps/capacity" ]; then
        cap=$(cat "$ps/capacity" 2>/dev/null)
    elif [ -r "$ps/energy_now" ] && [ -r "$ps/energy_full" ]; then
        en=$(cat "$ps/energy_now" 2>/dev/null); ef=$(cat "$ps/energy_full" 2>/dev/null)
        [ -n "$ef" ] && [ "$ef" -gt 0 ] && cap=$(( en * 100 / ef ))
    elif [ -r "$ps/charge_now" ] && [ -r "$ps/charge_full" ]; then
        cn=$(cat "$ps/charge_now" 2>/dev/null); cf=$(cat "$ps/charge_full" 2>/dev/null)
        [ -n "$cf" ] && [ "$cf" -gt 0 ] && cap=$(( cn * 100 / cf ))
    fi
    st=$(cat "$ps/status" 2>/dev/null || echo "")
    tag="BAT"
    case "$st" in
        Charging) tag="CHG" ;;
        Full) tag="FULL" ;;
    esac
    [ -n "$cap" ] && echo "${tag} ${cap}%" || echo "${tag}"
    exit 0
done
exit 0
BS_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-bat-status"

    sudo tee "$rootfs/usr/local/bin/flatos-bat-info" >/dev/null <<'BI_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
info=""
for ps in /sys/class/power_supply/*; do
    [ -r "$ps/type" ] || continue
    name=$(basename "$ps")
    t=$(cat "$ps/type" 2>/dev/null)
    if [ "$t" = "Battery" ]; then
        cap=$(cat "$ps/capacity" 2>/dev/null || echo "?")
        st=$(cat "$ps/status" 2>/dev/null || echo "?")
        mod=$(cat "$ps/model_name" 2>/dev/null || echo "")
        info="${info}${name} (${mod}): ${cap}% - ${st}\n"
    elif [ "$t" = "Mains" ]; then
        on=$(cat "$ps/online" 2>/dev/null || echo "0")
        if [ "$L" = "es" ]; then
            [ "$on" = "1" ] && ac="Conectado" || ac="Desconectado"
            info="${info}Cargador AC (${name}): ${ac}\n"
        else
            [ "$on" = "1" ] && ac="Connected" || ac="Disconnected"
            info="${info}AC Charger (${name}): ${ac}\n"
        fi
    fi
done
if [ "$L" = "es" ]; then
    [ -z "$info" ] && info="No se detecto bateria (PC de Escritorio)."
    zenity --info --title="Energia y Bateria" --text="$info" --width=400 2>/dev/null
else
    [ -z "$info" ] && info="No battery detected (Desktop mode)."
    zenity --info --title="Power & Battery" --text="$info" --width=400 2>/dev/null
fi
BI_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-bat-info"

    # --- Libreria Multi-Idioma (10 Idiomas) (/usr/local/lib/flatos-i18n.sh) ---
    sudo mkdir -p "$rootfs/usr/local/lib"
    sudo tee "$rootfs/usr/local/lib/flatos-i18n.sh" >/dev/null <<'I18N_EOF'
#!/bin/sh

flatos_lang_locale() {
    case "$1" in
        es) echo "es_ES.UTF-8" ;;
        pt) echo "pt_BR.UTF-8" ;;
        fr) echo "fr_FR.UTF-8" ;;
        de) echo "de_DE.UTF-8" ;;
        it) echo "it_IT.UTF-8" ;;
        nl) echo "nl_NL.UTF-8" ;;
        pl) echo "pl_PL.UTF-8" ;;
        tr) echo "tr_TR.UTF-8" ;;
        ru) echo "ru_RU.UTF-8" ;;
        *)  echo "en_US.UTF-8" ;;
    esac
}

flatos_tr() {
    local l="$1" k="$2"
    case "${l}:${k}" in
        # Menu entries
        es:m_term) echo "Terminal" ;; pt:m_term) echo "Terminal" ;; fr:m_term) echo "Terminal" ;;
        de:m_term) echo "Terminal" ;; it:m_term) echo "Terminale" ;; nl:m_term) echo "Terminal" ;;
        pl:m_term) echo "Terminal" ;; tr:m_term) echo "Uçbirim" ;; ru:m_term) echo "Терминал" ;;
        *:m_term)  echo "Terminal" ;;

        es:m_sysinfo) echo "Info del Sistema" ;; pt:m_sysinfo) echo "Info do Sistema" ;; fr:m_sysinfo) echo "Infos Système" ;;
        de:m_sysinfo) echo "Systeminfo" ;; it:m_sysinfo) echo "Info Sistema" ;; nl:m_sysinfo) echo "Systeeminformatie" ;;
        pl:m_sysinfo) echo "Info o systemie" ;; tr:m_sysinfo) echo "Sistem Bilgisi" ;; ru:m_sysinfo) echo "О системе" ;;
        *:m_sysinfo)  echo "System Info" ;;

        es:m_files) echo "Archivos" ;; pt:m_files) echo "Arquivos" ;; fr:m_files) echo "Fichiers" ;;
        de:m_files) echo "Dateien" ;; it:m_files) echo "File" ;; nl:m_files) echo "Bestanden" ;;
        pl:m_files) echo "Pliki" ;; tr:m_files) echo "Dosyalar" ;; ru:m_files) echo "Файлы" ;;
        *:m_files)  echo "Files" ;;

        es:m_wifi) echo "WiFi y Red" ;; pt:m_wifi) echo "WiFi e Rede" ;; fr:m_wifi) echo "WiFi et Réseau" ;;
        de:m_wifi) echo "WLAN & Netz" ;; it:m_wifi) echo "WiFi e Rete" ;; nl:m_wifi) echo "WiFi & Netwerk" ;;
        pl:m_wifi) echo "WiFi i Sieć" ;; tr:m_wifi) echo "WiFi ve Ağ" ;; ru:m_wifi) echo "WiFi и Сеть" ;;
        *:m_wifi)  echo "WiFi & Network" ;;

        es:m_bt) echo "Bluetooth" ;; *:m_bt) echo "Bluetooth" ;;

        es:m_vol) echo "Volumen y Audio" ;; pt:m_vol) echo "Volume e Áudio" ;; fr:m_vol) echo "Volume et Audio" ;;
        de:m_vol) echo "Lautstärke" ;; it:m_vol) echo "Volume e Audio" ;; nl:m_vol) echo "Volume & Audio" ;;
        pl:m_vol) echo "Głośność" ;; tr:m_vol) echo "Ses ve Düzey" ;; ru:m_vol) echo "Громкость" ;;
        *:m_vol)  echo "Volume & Sound" ;;

        es:m_bri) echo "Brillo de Pantalla" ;; pt:m_bri) echo "Brilho da Tela" ;; fr:m_bri) echo "Luminosité" ;;
        de:m_bri) echo "Helligkeit" ;; it:m_bri) echo "Luminosità" ;; nl:m_bri) echo "Helderheid" ;;
        pl:m_bri) echo "Jasność ekranu" ;; tr:m_bri) echo "Parlaklık" ;; ru:m_bri) echo "Яркость экрана" ;;
        *:m_bri)  echo "Screen Brightness" ;;

        es:m_cap) echo "Capturas y Grabador" ;; pt:m_cap) echo "Captura e Gravador" ;; fr:m_cap) echo "Capture et Vidéo" ;;
        de:m_cap) echo "Bildschirmaufnahme" ;; it:m_cap) echo "Cattura Schermo" ;; nl:m_cap) echo "Schermopname" ;;
        pl:m_cap) echo "Zrzuty i Nagrywanie" ;; tr:m_cap) echo "Ekran Kaydı" ;; ru:m_cap) echo "Снимок и Запись" ;;
        *:m_cap)  echo "Screenshot & Recorder" ;;

        es:m_store) echo "AppStore (AppImage)" ;; pt:m_store) echo "AppStore (AppImage)" ;; *:m_store) echo "AppStore (AppImage)" ;;
        es:m_launcher) echo "Lanzador AppImage" ;; pt:m_launcher) echo "Abrir AppImage" ;; fr:m_launcher) echo "Lanceur AppImage" ;;
        de:m_launcher) echo "AppImage Starter" ;; it:m_launcher) echo "Avvia AppImage" ;; nl:m_launcher) echo "AppImage Starter" ;;
        pl:m_launcher) echo "Uruchom AppImage" ;; tr:m_launcher) echo "AppImage Başlatıcı" ;; ru:m_launcher) echo "Запуск AppImage" ;;
        *:m_launcher)  echo "AppImage Launcher" ;;

        es:m_install) echo "Instalar FlatOS" ;; pt:m_install) echo "Instalar FlatOS" ;; fr:m_install) echo "Installer FlatOS" ;;
        de:m_install) echo "FlatOS installieren" ;; it:m_install) echo "Installa FlatOS" ;; nl:m_install) echo "FlatOS installeren" ;;
        pl:m_install) echo "Zainstaluj FlatOS" ;; tr:m_install) echo "FlatOS Kur" ;; ru:m_install) echo "Установить FlatOS" ;;
        *:m_install)  echo "Install FlatOS" ;;

        es:m_disks) echo "Particiones de Disco" ;; pt:m_disks) echo "Particionar Disco" ;; fr:m_disks) echo "Partitions Disque" ;;
        de:m_disks) echo "Partitionierer" ;; it:m_disks) echo "Partizioni Disco" ;; nl:m_disks) echo "Schijfbeheer" ;;
        pl:m_disks) echo "Partycjonowanie" ;; tr:m_disks) echo "Disk Bölümleme" ;; ru:m_disks) echo "Разметка диска" ;;
        *:m_disks)  echo "Disk Partitioner" ;;

        es:m_conky) echo "Monitor Conky" ;; pt:m_conky) echo "Monitor Conky" ;; fr:m_conky) echo "Moniteur Conky" ;;
        de:m_conky) echo "Conky-Monitor" ;; it:m_conky) echo "Monitor Conky" ;; nl:m_conky) echo "Conky Monitor" ;;
        pl:m_conky) echo "Monitor Conky" ;; tr:m_conky) echo "Conky İzleyici" ;; ru:m_conky) echo "Монитор Conky" ;;
        *:m_conky)  echo "Conky Monitor" ;;

        es:m_set) echo "Configuracion" ;; pt:m_set) echo "Configurações" ;; fr:m_set) echo "Paramètres" ;;
        de:m_set) echo "Einstellungen" ;; it:m_set) echo "Impostazioni" ;; nl:m_set) echo "Instellingen" ;;
        pl:m_set) echo "Ustawienia" ;; tr:m_set) echo "Ayarlar" ;; ru:m_set) echo "Настройки" ;;
        *:m_set)  echo "System Settings" ;;

        es:m_zram) echo "Configurador ZRAM" ;; pt:m_zram) echo "Configurar ZRAM" ;; fr:m_zram) echo "Mémoire ZRAM" ;;
        de:m_zram) echo "ZRAM-Steuerung" ;; it:m_zram) echo "Configura ZRAM" ;; nl:m_zram) echo "ZRAM Beheer" ;;
        pl:m_zram) echo "Konfiguracja ZRAM" ;; tr:m_zram) echo "ZRAM Ayarları" ;; ru:m_zram) echo "Настройка ZRAM" ;;
        *:m_zram)  echo "ZRAM Settings" ;;

        es:m_themes) echo "Temas y Colores" ;; pt:m_themes) echo "Temas e Cores" ;; fr:m_themes) echo "Thèmes et Couleurs" ;;
        de:m_themes) echo "Themen & Farben" ;; it:m_themes) echo "Temi e Colori" ;; nl:m_themes) echo "Thema's & Kleuren" ;;
        pl:m_themes) echo "Motywy i Kolory" ;; tr:m_themes) echo "Temalar ve Renkler" ;; ru:m_themes) echo "Темы и Цвета" ;;
        *:m_themes)  echo "Themes & Colors" ;;

        es:m_lang) echo "Idioma" ;; pt:m_lang) echo "Idioma" ;; fr:m_lang) echo "Langue" ;;
        de:m_lang) echo "Sprache" ;; it:m_lang) echo "Lingua" ;; nl:m_lang) echo "Taal" ;;
        pl:m_lang) echo "Język" ;; tr:m_lang) echo "Dil" ;; ru:m_lang) echo "Язык" ;;
        *:m_lang)  echo "Language" ;;

        es:m_users) echo "Usuarios" ;; pt:m_users) echo "Usuários" ;; fr:m_users) echo "Utilisateurs" ;;
        de:m_users) echo "Benutzer" ;; it:m_users) echo "Utenti" ;; nl:m_users) echo "Gebruikers" ;;
        pl:m_users) echo "Użytkownicy" ;; tr:m_users) echo "Kullanıcılar" ;; ru:m_users) echo "Пользователи" ;;
        *:m_users)  echo "Users" ;;

        es:m_save) echo "Guardar Sesion" ;; pt:m_save) echo "Salvar Sessão" ;; fr:m_save) echo "Enregistrer Session" ;;
        de:m_save) echo "Sitzung speichern" ;; it:m_save) echo "Salva Sessione" ;; nl:m_save) echo "Sessie opslaan" ;;
        pl:m_save) echo "Zapisz sesję" ;; tr:m_save) echo "Oturumu Kaydet" ;; ru:m_save) echo "Сохранить сеанс" ;;
        *:m_save)  echo "Save Session" ;;

        es:m_arrange) echo "Ordenar Ventanas" ;; pt:m_arrange) echo "Organizar Janelas" ;; fr:m_arrange) echo "Organiser Fenêtres" ;;
        de:m_arrange) echo "Fenster anordnen" ;; it:m_arrange) echo "Disponi Finestre" ;; nl:m_arrange) echo "Vensters schikken" ;;
        pl:m_arrange) echo "Ułóż okna" ;; tr:m_arrange) echo "Pencereleri Diz" ;; ru:m_arrange) echo "Упорядочить окна" ;;
        *:m_arrange)  echo "Arrange Windows" ;;

        es:m_wins) echo "Ventanas Abiertas" ;; pt:m_wins) echo "Janelas Abertas" ;; fr:m_wins) echo "Fenêtres Ouvertes" ;;
        de:m_wins) echo "Offene Fenster" ;; it:m_wins) echo "Finestre Aperte" ;; nl:m_wins) echo "Open Vensters" ;;
        pl:m_wins) echo "Otwarte okna" ;; tr:m_wins) echo "Açık Pencereler" ;; ru:m_wins) echo "Открытые окна" ;;
        *:m_wins)  echo "Open Windows" ;;

        es:m_xkill) echo "Forzar Cierre" ;; pt:m_xkill) echo "Forçar Fechamento" ;; fr:m_xkill) echo "Forcer Fermeture" ;;
        de:m_xkill) echo "Fenster schließen" ;; it:m_xkill) echo "Chiusura Forzata" ;; nl:m_xkill) echo "Sluiten forceren" ;;
        pl:m_xkill) echo "Wymuś zamknięcie" ;; tr:m_xkill) echo "Kapatmaya Zorla" ;; ru:m_xkill) echo "Принуд. закрытие" ;;
        *:m_xkill)  echo "Force Close Window" ;;

        es:m_reload) echo "Recargar Escritorio" ;; pt:m_reload) echo "Recarregar Área" ;; fr:m_reload) echo "Recharger Bureau" ;;
        de:m_reload) echo "Desktop neu laden" ;; it:m_reload) echo "Ricarica Scrivania" ;; nl:m_reload) echo "Herladen" ;;
        pl:m_reload) echo "Odśwież pulpit" ;; tr:m_reload) echo "Masaüstünü Yenile" ;; ru:m_reload) echo "Обновить рабочий стол" ;;
        *:m_reload)  echo "Reload Desktop" ;;

        es:m_restart) echo "Reiniciar Escritorio" ;; pt:m_restart) echo "Reiniciar Desktop" ;; fr:m_restart) echo "Redémarrer Bureau" ;;
        de:m_restart) echo "Desktop neustarten" ;; it:m_restart) echo "Riavvia Scrivania" ;; nl:m_restart) echo "Desktop herstarten" ;;
        pl:m_restart) echo "Restartuj pulpit" ;; tr:m_restart) echo "Masaüstünü Yeniden Başlat" ;; ru:m_restart) echo "Перезапустить X" ;;
        *:m_restart)  echo "Restart Desktop" ;;

        es:m_reboot) echo "Reiniciar" ;; pt:m_reboot) echo "Reiniciar" ;; fr:m_reboot) echo "Redémarrer" ;;
        de:m_reboot) echo "Neustart" ;; it:m_reboot) echo "Riavvia" ;; nl:m_reboot) echo "Herstarten" ;;
        pl:m_reboot) echo "Uruchom ponownie" ;; tr:m_reboot) echo "Yeniden Başlat" ;; ru:m_reboot) echo "Перезагрузка" ;;
        *:m_reboot)  echo "Reboot" ;;

        es:m_poweroff) echo "Apagar" ;; pt:m_poweroff) echo "Desligar" ;; fr:m_poweroff) echo "Éteindre" ;;
        de:m_poweroff) echo "Ausschalten" ;; it:m_poweroff) echo "Spegni" ;; nl:m_poweroff) echo "Uitschakelen" ;;
        pl:m_poweroff) echo "Wyłącz" ;; tr:m_poweroff) echo "Kapat" ;; ru:m_poweroff) echo "Выключить" ;;
        *:m_poweroff)  echo "Power Off" ;;

        es:bm_home) echo "Inicio" ;; pt:bm_home) echo "Início" ;; fr:bm_home) echo "Accueil" ;;
        de:bm_home) echo "Start" ;; it:bm_home) echo "Home" ;; nl:bm_home) echo "Start" ;;
        pl:bm_home) echo "Katalog" ;; tr:bm_home) echo "Ev" ;; ru:bm_home) echo "Домашняя" ;;
        *:bm_home)  echo "Home" ;;

        es:bm_disk) echo "Disco Sistema" ;; pt:bm_disk) echo "Disco do Sistema" ;; fr:bm_disk) echo "Disque Système" ;;
        de:bm_disk) echo "Systemlaufwerk" ;; it:bm_disk) echo "Disco Sistema" ;; nl:bm_disk) echo "Systeemschijf" ;;
        pl:bm_disk) echo "Dysk systemu" ;; tr:bm_disk) echo "Sistem Diski" ;; ru:bm_disk) echo "Системный диск" ;;
        *:bm_disk)  echo "System Disk" ;;

        # Conky strings
        es:c_sys) echo "SISTEMA" ;; pt:c_sys) echo "SISTEMA" ;; fr:c_sys) echo "SYSTÈME" ;;
        de:c_sys) echo "SYSTEM" ;; it:c_sys) echo "SISTEMA" ;; nl:c_sys) echo "SYSTEEM" ;;
        pl:c_sys) echo "SYSTEM" ;; tr:c_sys) echo "SİSTEM" ;; ru:c_sys) echo "СИСТЕМА" ;;
        *:c_sys)  echo "SYSTEM" ;;

        es:c_up) echo "Activo" ;; pt:c_up) echo "Ativo" ;; fr:c_up) echo "Actif" ;;
        de:c_up) echo "Laufzeit" ;; it:c_up) echo "Attivo" ;; nl:c_up) echo "Actief" ;;
        pl:c_up) echo "Czas" ;; tr:c_up) echo "Açık" ;; ru:c_up) echo "Время" ;;
        *:c_up)  echo "Uptime" ;;

        es:c_cpu) echo "PROCESADOR" ;; pt:c_cpu) echo "PROCESSADOR" ;; fr:c_cpu) echo "PROCESSEUR" ;;
        de:c_cpu) echo "PROZESSOR" ;; it:c_cpu) echo "PROCESSORE" ;; nl:c_cpu) echo "PROCESSOR" ;;
        pl:c_cpu) echo "PROCESOR" ;; tr:c_cpu) echo "İŞLEMCİ" ;; ru:c_cpu) echo "ПРОЦЕССОР" ;;
        *:c_cpu)  echo "PROCESSOR" ;;

        es:c_load) echo "Carga" ;; pt:c_load) echo "Carga" ;; fr:c_load) echo "Charge" ;;
        de:c_load) echo "Last" ;; it:c_load) echo "Carico" ;; nl:c_load) echo "Belasting" ;;
        pl:c_load) echo "Obc." ;; tr:c_load) echo "Yük" ;; ru:c_load) echo "Нагр." ;;
        *:c_load)  echo "Load" ;;

        es:c_mem) echo "MEMORIA Y ZRAM" ;; pt:c_mem) echo "MEMÓRIA E ZRAM" ;; fr:c_mem) echo "MÉMOIRE & ZRAM" ;;
        de:c_mem) echo "SPEICHER & ZRAM" ;; it:c_mem) echo "MEMORIA E ZRAM" ;; nl:c_mem) echo "GEHEUGEN & ZRAM" ;;
        pl:c_mem) echo "PAMIĘĆ I ZRAM" ;; tr:c_mem) echo "BELLEK & ZRAM" ;; ru:c_mem) echo "ПАМЯТЬ И ZRAM" ;;
        *:c_mem)  echo "MEMORY & ZRAM" ;;

        es:c_disk) echo "DISCO" ;; pt:c_disk) echo "DISCO" ;; fr:c_disk) echo "DISQUE" ;;
        de:c_disk) echo "FESTPL." ;; it:c_disk) echo "DISCO" ;; nl:c_disk) echo "SCHIJF" ;;
        pl:c_disk) echo "DYSK" ;; tr:c_disk) echo "DİSK" ;; ru:c_disk) echo "ДИСК" ;;
        *:c_disk)  echo "DISK" ;;

        es:c_io_r) echo "Lec" ;; pt:c_io_r) echo "Leit" ;; fr:c_io_r) echo "Lect" ;;
        de:c_io_r) echo "Lesen" ;; it:c_io_r) echo "Lett" ;; nl:c_io_r) echo "Lezen" ;;
        pl:c_io_r) echo "Odc" ;; tr:c_io_r) echo "Oku" ;; ru:c_io_r) echo "Чтен" ;;
        *:c_io_r)  echo "Read" ;;

        es:c_io_w) echo "Esc" ;; pt:c_io_w) echo "Escr" ;; fr:c_io_w) echo "Écr" ;;
        de:c_io_w) echo "Schr" ;; it:c_io_w) echo "Scrit" ;; nl:c_io_w) echo "Schr" ;;
        pl:c_io_w) echo "Zap" ;; tr:c_io_w) echo "Yaz" ;; ru:c_io_w) echo "Зап" ;;
        *:c_io_w)  echo "Write" ;;

        es:c_net) echo "RED" ;; pt:c_net) echo "REDE" ;; fr:c_net) echo "RÉSEAU" ;;
        de:c_net) echo "NETZWERK" ;; it:c_net) echo "RETE" ;; nl:c_net) echo "NETWERK" ;;
        pl:c_net) echo "SIEĆ" ;; tr:c_net) echo "AĞ" ;; ru:c_net) echo "СЕТЬ" ;;
        *:c_net)  echo "NETWORK" ;;

        es:c_bat) echo "ENERGIA" ;; pt:c_bat) echo "ENERGIA" ;; fr:c_bat) echo "ALIMENTATION" ;;
        de:c_bat) echo "ENERGIE" ;; it:c_bat) echo "ENERGIA" ;; nl:c_bat) echo "VOEDING" ;;
        pl:c_bat) echo "ZASILANIE" ;; tr:c_bat) echo "GÜÇ" ;; ru:c_bat) echo "ПИТАНИЕ" ;;
        *:c_bat)  echo "POWER" ;;

        es:t_btn) echo "Menu de aplicaciones" ;; pt:t_btn) echo "Menu de aplicativos" ;; fr:t_btn) echo "Menu des applications" ;;
        de:t_btn) echo "Anwendungsmenü" ;; it:t_btn) echo "Menu applicazioni" ;; nl:t_btn) echo "Appmenu" ;;
        pl:t_btn) echo "Menu aplikacji" ;; tr:t_btn) echo "Uygulama Menüsü" ;; ru:t_btn) echo "Меню приложений" ;;
        *:t_btn)  echo "Applications Menu" ;;

        *) echo "$k" ;;
    esac
}
I18N_EOF
    sudo chmod 644 "$rootfs/usr/local/lib/flatos-i18n.sh"

    # --- Selector Multi-Idioma (10 Idiomas) (/usr/local/bin/flatos-lang, flatos-menu-gen, flatos-arrange) ---
    sudo tee "$rootfs/usr/local/bin/flatos-lang" >/dev/null <<'LANG_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
[ -f /usr/local/lib/flatos-i18n.sh ] && . /usr/local/lib/flatos-i18n.sh

norm_lang() {
    case "$1" in
        en|en_*) echo "en" ;;
        es|es_*) echo "es" ;;
        pt|pt_*) echo "pt" ;;
        fr|fr_*) echo "fr" ;;
        de|de_*) echo "de" ;;
        it|it_*) echo "it" ;;
        nl|nl_*) echo "nl" ;;
        pl|pl_*) echo "pl" ;;
        tr|tr_*) echo "tr" ;;
        ru|ru_*) echo "ru" ;;
        *) echo "en" ;;
    esac
}

get_lang() {
    local l=""
    if [ -f "$HOME/.config/flatos/lang" ]; then
        l=$(awk -F= '/^FLATOS_LANG=/{print $2; exit}' "$HOME/.config/flatos/lang" 2>/dev/null | tr -d '"[:space:]')
    fi
    if [ -z "$l" ] && [ -f /etc/flatos-lang ]; then
        l=$(cat /etc/flatos-lang 2>/dev/null | tr -d '[:space:]')
    fi
    norm_lang "$l"
}

set_lang() {
    local code loc
    code=$(norm_lang "$1")
    if command -v flatos_lang_locale >/dev/null 2>&1; then
        loc=$(flatos_lang_locale "$code")
    else
        loc="en_US.UTF-8"
    fi
    mkdir -p "$HOME/.config/flatos"
    printf 'FLATOS_LANG=%s\nLANG=%s\n' "$code" "$loc" > "$HOME/.config/flatos/lang"
    if [ "$(id -u)" -eq 0 ]; then
        printf '%s\n' "$code" > /etc/flatos-lang
        printf 'LANG=%s\n' "$loc" > /etc/default/locale
    elif command -v sudo >/dev/null 2>&1; then
        sudo -n sh -c "printf '%s\n' '$code' > /etc/flatos-lang; printf 'LANG=%s\n' '$loc' > /etc/default/locale" 2>/dev/null || true
    fi
    export FLATOS_LANG="$code" LANG="$loc" LC_ALL="$loc"
    /usr/local/bin/flatos-menu-gen >/dev/null 2>&1 || true
    if [ -n "$DISPLAY" ]; then
        /usr/local/bin/flatos-themes --apply --no-wall >/dev/null 2>&1 || true
        pkill -x tint2 2>/dev/null || true
        sleep 0.2
        (nohup tint2 >/tmp/tint2-${USER:-flatos}.log 2>&1 &)
        /usr/local/bin/flatos-conky-apply --refresh >/dev/null 2>&1 || true
        if command -v fluxbox-remote >/dev/null 2>&1; then
            fluxbox-remote Reconfig >/dev/null 2>&1 || true
        else
            pgrep -x fluxbox >/dev/null 2>&1 && killall -USR1 fluxbox 2>/dev/null || true
        fi
    fi
}

case "${1:-}" in
    --get)
        get_lang
        exit 0
        ;;
    --set)
        set_lang "${2:-en}"
        exit 0
        ;;
esac

CUR=$(get_lang)
b_en=FALSE; b_es=FALSE; b_pt=FALSE; b_fr=FALSE; b_de=FALSE
b_it=FALSE; b_nl=FALSE; b_pl=FALSE; b_tr=FALSE; b_ru=FALSE
case "$CUR" in
    en) b_en=TRUE ;; es) b_es=TRUE ;; pt) b_pt=TRUE ;; fr) b_fr=TRUE ;; de) b_de=TRUE ;;
    it) b_it=TRUE ;; nl) b_nl=TRUE ;; pl) b_pl=TRUE ;; tr) b_tr=TRUE ;; ru) b_ru=TRUE ;;
esac

pick=$(zenity --list --radiolist --print-column=2 --title="Language" \
    --text="Select system language:" \
    --column="Sel" --column="Code" --column="Language" \
    "$b_en" "en" "English (US)" \
    "$b_es" "es" "Español" \
    "$b_pt" "pt" "Português (Brasil)" \
    "$b_fr" "fr" "Français" \
    "$b_de" "de" "Deutsch" \
    "$b_it" "it" "Italiano" \
    "$b_nl" "nl" "Nederlands" \
    "$b_pl" "pl" "Polski" \
    "$b_tr" "tr" "Türkçe" \
    "$b_ru" "ru" "Русский" \
    --width=400 --height=400 2>/dev/null) || exit 0
[ -z "$pick" ] && exit 0
set_lang "$pick"
zenity --info --title="Language" --text="Language updated: $pick" --width=320 2>/dev/null || true
LANG_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-lang"

    sudo tee "$rootfs/usr/local/bin/flatos-menu-gen" >/dev/null <<'MGEN_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
[ -f /usr/local/lib/flatos-i18n.sh ] && . /usr/local/lib/flatos-i18n.sh || exit 0
H="${HOME:-/root}"
mkdir -p "$H/.fluxbox" "$H/.config/gtk-3.0"

IS_INSTALLED=0
if grep -qE '(^|[[:space:]])(flatos_frugal=|flatos_root=)' /proc/cmdline 2>/dev/null \
    || [ -f /etc/flatos-root-uuid ] \
    || [ -f /mnt/flatos-disk/flatos/.frugal-uuid ]; then
    IS_INSTALLED=1
fi

{
    echo "[begin] (FlatOS)"
    echo "    [exec] ($(flatos_tr "$L" m_term)) {/usr/bin/xterm -geometry 92x26+48+40 -bg '#0f131a' -fg '#f1f5f9'}"
    echo "    [exec] ($(flatos_tr "$L" m_sysinfo)) {/usr/bin/xterm -geometry 96x28+60+50 -bg '#0f131a' -fg '#f1f5f9' -e /bin/bash -lc 'neofetch; exec bash'}"
    echo "    [exec] ($(flatos_tr "$L" m_files)) {/usr/bin/pcmanfm}"
    echo "    [exec] ($(flatos_tr "$L" m_wifi)) {/usr/local/bin/flatos-wifi}"
    echo "    [exec] ($(flatos_tr "$L" m_bt)) {/usr/local/bin/flatos-bluetooth}"
    echo "    [exec] ($(flatos_tr "$L" m_vol)) {/usr/local/bin/flatos-volume --gui}"
    echo "    [exec] ($(flatos_tr "$L" m_bri)) {/usr/local/bin/flatos-brightness --gui}"
    echo "    [exec] ($(flatos_tr "$L" m_cap)) {/usr/local/bin/flatos-capture --gui}"
    echo "    [separator]"
    echo "    [exec] ($(flatos_tr "$L" m_store)) {/usr/local/bin/flatos-appstore}"
    echo "    [exec] ($(flatos_tr "$L" m_launcher)) {/usr/local/bin/flatos-appimage}"
    echo "    [separator]"
    [ "$IS_INSTALLED" -eq 0 ] && echo "    [exec] ($(flatos_tr "$L" m_install)) {/usr/local/bin/flatos-installer}"
    echo "    [exec] ($(flatos_tr "$L" m_disks)) {/usr/local/bin/flatos-gparted}"
    echo "    [exec] ($(flatos_tr "$L" m_conky)) {/usr/local/bin/flatos-conky-gui}"
    echo "    [exec] ($(flatos_tr "$L" m_set)) {/usr/local/bin/flatos-settings}"
    echo "    [exec] ($(flatos_tr "$L" m_zram)) {/usr/local/bin/flatos-zram-gui}"
    echo "    [exec] ($(flatos_tr "$L" m_themes)) {/usr/local/bin/flatos-themes}"
    echo "    [exec] ($(flatos_tr "$L" m_lang)) {/usr/local/bin/flatos-lang}"
    echo "    [exec] ($(flatos_tr "$L" m_users)) {/usr/local/bin/flatos-users}"
    echo "    [exec] ($(flatos_tr "$L" m_save)) {/usr/local/bin/flatos-save-session --gui}"
    echo "    [separator]"
    echo "    [exec] ($(flatos_tr "$L" m_arrange)) {/usr/local/bin/flatos-arrange}"
    echo "    [workspaces] ($(flatos_tr "$L" m_wins))"
    echo "    [exec] ($(flatos_tr "$L" m_xkill)) {/usr/bin/xkill}"
    echo "    [reconfig] ($(flatos_tr "$L" m_reload))"
    echo "    [restart] ($(flatos_tr "$L" m_restart))"
    echo "    [exec] ($(flatos_tr "$L" m_reboot)) {/usr/local/bin/flatos-power reboot}"
    echo "    [exec] ($(flatos_tr "$L" m_poweroff)) {/usr/local/bin/flatos-power poweroff}"
    echo "[end]"
} > "$H/.fluxbox/menu"

{
    printf 'file://%s %s\nfile://%s/AppImages AppImages\n' "$H" "$(flatos_tr "$L" bm_home)" "$H"
    [ -d /mnt/flatos-disk ] && printf 'file:///mnt/flatos-disk %s\n' "$(flatos_tr "$L" bm_disk)"
    [ "$IS_INSTALLED" -eq 0 ] && [ -d /mnt/live-media ] && printf 'file:///mnt/live-media Live Media\n'
} > "$H/.config/gtk-3.0/bookmarks"

[ -w /usr/share/fluxbox/menu ] && cp -f "$H/.fluxbox/menu" /usr/share/fluxbox/menu 2>/dev/null || true
MGEN_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-menu-gen"

    # --- Ordenador Seguro de Ventanas (/usr/local/bin/flatos-arrange) - no toca Tint2 ni Conky ---
    sudo tee "$rootfs/usr/local/bin/flatos-arrange" >/dev/null <<'ARR_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
[ -n "${DISPLAY:-}" ] || exit 0
command -v xdotool >/dev/null 2>&1 || exit 0

TCONF="$HOME/.config/flatos/theme.conf"
PANEL_POS="bottom"
PANEL_HEIGHT=42
[ -f "$TCONF" ] && . "$TCONF"
[ "$PANEL_POS" = "top" ] || PANEL_POS="bottom"

dims=$(xdpyinfo 2>/dev/null | awk '/dimensions:/{split($2,a,"x"); print a[1],a[2]; exit}')
[ -z "$dims" ] && dims=$(xrandr --current 2>/dev/null | awk '/\*/{sub(/[^0-9x].*/,"",$1); split($1,a,"x"); print a[1],a[2]; exit}')
SW=$(printf '%s' "$dims" | awk '{print $1+0}')
SH=$(printf '%s' "$dims" | awk '{print $2+0}')
[ "$SW" -lt 320 ] && SW=1024
[ "$SH" -lt 240 ] && SH=768

STRUT=$((PANEL_HEIGHT + 6))
GAP=6
AX=$GAP
AW=$((SW - 2 * GAP))
if [ "$PANEL_POS" = "top" ]; then
    AY=$((STRUT + GAP))
    AH=$((SH - STRUT - 2 * GAP))
else
    AY=$GAP
    AH=$((SH - STRUT - 2 * GAP))
fi

cur_desk=$(xprop -root _NET_CURRENT_DESKTOP 2>/dev/null | awk '{print $NF}')
[ -z "$cur_desk" ] && cur_desk=0

win_list=$(xprop -root _NET_CLIENT_LIST 2>/dev/null | tr ',' '\n' | grep -oE '0x[0-9a-fA-F]+')
valid=""
cnt=0
for wid in $win_list; do
    props=$(xprop -id "$wid" WM_CLASS _NET_WM_WINDOW_TYPE _NET_WM_STATE _NET_WM_DESKTOP 2>/dev/null || continue)
    printf '%s\n' "$props" | grep -qiE 'conky|tint2' && continue
    printf '%s\n' "$props" | grep -qE 'WINDOW_TYPE_DOCK|WINDOW_TYPE_DESKTOP|WINDOW_TYPE_SPLASH' && continue
    printf '%s\n' "$props" | grep -qE 'STATE_HIDDEN' && continue
    wdesk=$(printf '%s\n' "$props" | awk '/_NET_WM_DESKTOP/{print $NF; exit}')
    if [ -n "$wdesk" ] && [ "$wdesk" != "$cur_desk" ] && [ "$wdesk" != "4294967295" ]; then
        continue
    fi
    valid="${valid}${wid} "
    cnt=$((cnt + 1))
done

[ "$cnt" -eq 0 ] && exit 0

if [ "$cnt" -eq 1 ]; then
    cols=1; rows=1
elif [ "$cnt" -eq 2 ]; then
    cols=2; rows=1
elif [ "$cnt" -le 4 ]; then
    cols=2; rows=2
elif [ "$cnt" -le 6 ]; then
    cols=3; rows=2
else
    cols=3; rows=$(( (cnt + 2) / 3 ))
fi

cw=$(( (AW - (cols - 1) * GAP) / cols ))
ch=$(( (AH - (rows - 1) * GAP) / rows ))

idx=0
for wid in $valid; do
    r=$((idx / cols))
    c=$((idx % cols))
    wx=$((AX + c * (cw + GAP)))
    wy=$((AY + r * (ch + GAP)))
    # Stretch last window in row if fewer than cols remain
    ww=$cw
    wh=$((ch - 26))
    [ "$wh" -lt 120 ] && wh=$ch
    if command -v wmctrl >/dev/null 2>&1; then
        wmctrl -i -r "$wid" -b remove,maximized_vert,maximized_horz 2>/dev/null || true
    fi
    xdotool windowmove "$wid" "$wx" "$wy" 2>/dev/null || true
    xdotool windowsize "$wid" "$ww" "$wh" 2>/dev/null || true
    idx=$((idx + 1))
done
ARR_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-arrange"

    # --- Indicador claro de estado WiFi / Red en panel Tint2 (/usr/local/bin/flatos-wifi-status) ---
    sudo tee "$rootfs/usr/local/bin/flatos-wifi-status" >/dev/null <<'WSTAT_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)

if command -v nmcli >/dev/null 2>&1; then
    wifi_dev=$(LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null | awk -F: '$2=="wifi"{print $0; exit}')
    eth_dev=$(LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null | awk -F: '$2=="ethernet" && $3=="connected"{print $0; exit}')
    radio=$(LC_ALL=C nmcli radio wifi 2>/dev/null | tr -d '[:space:]')

    if [ -n "$wifi_dev" ]; then
        wstate=$(printf '%s' "$wifi_dev" | cut -d: -f3)
        wcon=$(printf '%s' "$wifi_dev" | cut -d: -f4-)
        if [ "$wstate" = "connected" ]; then
            ssid=$(LC_ALL=C nmcli -t -f ACTIVE,SSID,SIGNAL dev wifi 2>/dev/null | awk -F: '$1=="yes"||$1=="*"{print $2"|"$3; exit}')
            s_name=$(printf '%s' "$ssid" | cut -d'|' -f1)
            s_sig=$(printf '%s' "$ssid" | cut -d'|' -f2)
            [ -z "$s_name" ] && s_name="$wcon"
            s_short=$(printf '%s' "$s_name" | cut -c1-14)
            if [ -n "$s_sig" ]; then
                echo "WiFi: ${s_short} ${s_sig}%"
            else
                echo "WiFi: ${s_short}"
            fi
            exit 0
        fi
    fi

    if [ -n "$eth_dev" ]; then
        if [ "$L" = "es" ]; then
            echo "LAN: Conectado"
        else
            echo "LAN: Connected"
        fi
        exit 0
    fi

    if [ "$radio" = "disabled" ]; then
        echo "WiFi: OFF"
        exit 0
    fi

    if [ -n "$wifi_dev" ]; then
        if [ "$L" = "es" ]; then
            echo "WiFi: Desconectado"
        else
            echo "WiFi: Disconnected"
        fi
        exit 0
    fi
fi

if [ "$L" = "es" ]; then
    echo "Red: Sin WiFi"
else
    echo "Net: No WiFi"
fi
WSTAT_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-wifi-status"

    # --- Gestor WiFi Esencial (/usr/local/bin/flatos-wifi) ---
    sudo tee "$rootfs/usr/local/bin/flatos-wifi" >/dev/null <<'WIFI_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    exec sudo -E "$0" "$@"
fi

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)

if ! command -v nmcli >/dev/null 2>&1; then
    [ "$L" = "es" ] && m="nmcli no esta disponible." || m="nmcli is not available."
    zenity --error --title="FlatOS WiFi" --text="$m" --width=360 2>/dev/null
    exit 1
fi

NL="
"
while true; do
    wifi_state=$(LC_ALL=C nmcli radio wifi 2>/dev/null || echo "unknown")
    wifi_line=$(LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null | awk -F: '$2=="wifi"{print $0; exit}')
    wifi_dev=$(printf '%s' "$wifi_line" | cut -d: -f1)
    wifi_st=$(printf '%s' "$wifi_line" | cut -d: -f3)
    wifi_con=$(printf '%s' "$wifi_line" | cut -d: -f4-)
    active_con=$(LC_ALL=C nmcli -t -f NAME,TYPE,DEVICE connection show --active 2>/dev/null | grep -v ':loopback:' | head -n 3 | tr '\n' ' ')
    ip_addr=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2": "$4}' | tr '\n' ' ')
    sig_cur=$(LC_ALL=C nmcli -t -f ACTIVE,SIGNAL dev wifi 2>/dev/null | awk -F: '$1=="yes"{print $2"%"; exit}')

    if [ "$wifi_st" = "connected" ]; then
        [ "$L" = "en" ] && banner="CONNECTED to ${wifi_con} (${sig_cur:-?})" || banner="CONECTADO a ${wifi_con} (${sig_cur:-?})"
    elif [ -n "$active_con" ]; then
        [ "$L" = "en" ] && banner="WIRED / OTHER ACTIVE (${active_con})" || banner="RED POR CABLE ACTIVA (${active_con})"
    elif [ "$wifi_state" = "disabled" ]; then
        [ "$L" = "en" ] && banner="WIFI RADIO OFF (Disabled)" || banner="WIFI APAGADO (Radio desactivado)"
    else
        [ "$L" = "en" ] && banner="DISCONNECTED (Not connected to any WiFi)" || banner="DESCONECTADO (Sin conexion WiFi)"
    fi

    hw_hint=""
    if [ -z "$wifi_dev" ]; then
        pci_w=$(lspci -nn 2>/dev/null | grep -iE 'network|wireless|wi-fi|802\.11' | head -n 2 | tr '\n' '; ')
        [ "$L" = "en" ] && hw_hint="\nPCI Hardware: ${pci_w:-Not detected}" || hw_hint="\nHardware PCI: ${pci_w:-No detectado}"
    fi

    if [ "$L" = "en" ]; then
        action=$(zenity --list --title="FlatOS WiFi & Network" \
            --text="Status: <b>${banner}</b>\nWiFi Adapter: ${wifi_dev:-NOT DETECTED} (${wifi_st:-none})\nWiFi Radio: ${wifi_state}\nIP Address: ${ip_addr:-No IP}${hw_hint}" \
            --column="Action" --column="Details" \
            "connect" "Connect to a WiFi network (scan & password)" \
            "reload"  "Reload WiFi drivers & rfkill unblock" \
            "on"      "Turn WiFi ON" \
            "off"     "Turn WiFi OFF" \
            "disc"    "Disconnect current WiFi" \
            --print-column=1 --hide-column=1 --width=540 --height=350 2>/dev/null) || exit 0
    else
        action=$(zenity --list --title="FlatOS WiFi y Red" \
            --text="Estado: <b>${banner}</b>\nAdaptador WiFi: ${wifi_dev:-NO DETECTADO} (${wifi_st:-ninguno})\nRadio WiFi: ${wifi_state}\nDireccion IP: ${ip_addr:-Sin IP}${hw_hint}" \
            --column="ID" --column="Accion" \
            "connect" "Conectar a una red WiFi (escanear y clave)" \
            "reload"  "Recargar drivers WiFi y desbloquear rfkill" \
            "on"      "Activar WiFi" \
            "off"     "Desactivar WiFi" \
            "disc"    "Desconectar WiFi actual" \
            --print-column=1 --hide-column=1 --width=540 --height=350 2>/dev/null) || exit 0
    fi

    case "$action" in
        reload)
            systemctl restart flatos-hw >/dev/null 2>&1 || true
            rfkill unblock all 2>/dev/null || true
            udevadm trigger --action=add >/dev/null 2>&1 || true
            sleep 1
            nmcli device wifi rescan 2>/dev/null || true
            ;;
        on)
            rfkill unblock wifi 2>/dev/null || true
            nmcli radio wifi on 2>/dev/null || true ;;
        off)
            nmcli radio wifi off 2>/dev/null || true ;;
        disc)
            [ -n "$wifi_dev" ] && nmcli device disconnect "$wifi_dev" 2>/dev/null || true ;;
        connect)
            if [ -z "$wifi_dev" ]; then
                [ "$L" = "en" ] && msg="No active WiFi adapter found.\nTry 'Reload WiFi drivers' or check hardware switch.${hw_hint}" || msg="No hay adaptador WiFi activo.\nUsa 'Recargar drivers WiFi' o revisa el interruptor fisico.${hw_hint}"
                zenity --warning --title="WiFi" --text="$msg" --width=460 2>/dev/null
                continue
            fi
            rfkill unblock wifi 2>/dev/null || true
            nmcli radio wifi on 2>/dev/null || true
            nmcli device wifi rescan 2>/dev/null || true
            sleep 1
            nets=$(LC_ALL=C nmcli -t -f IN-USE,SSID,SIGNAL,SECURITY device wifi list 2>/dev/null | awk -F: '$2!="" && !seen[$2]++ {st=($1=="*"?"* ":""); sec=($4==""?"Open":$4); print st $2"|"$3"%|"sec"|"$2}')
            if [ -z "$nets" ]; then
                [ "$L" = "en" ] && msg="No nearby WiFi networks found." || msg="No se encontraron redes WiFi cercanas."
                zenity --info --title="WiFi" --text="$msg" --width=380 2>/dev/null
                continue
            fi
            OLD_IFS="$IFS"
            if [ "$L" = "en" ]; then
                set -- --list --radiolist --print-column=2 --title="Available WiFi Networks" \
                    --column="Sel" --column="SSID" --column="Signal" --column="Security" --width=540 --height=360
            else
                set -- --list --radiolist --print-column=2 --title="Redes WiFi disponibles" \
                    --column="Sel" --column="SSID" --column="Señal" --column="Seguridad" --width=540 --height=360
            fi
            first=TRUE
            IFS="$NL"
            for row in $nets; do
                [ -z "$row" ] && continue
                s1=$(printf '%s' "$row" | cut -d'|' -f4)
                s2=$(printf '%s' "$row" | cut -d'|' -f2)
                s3=$(printf '%s' "$row" | cut -d'|' -f3)
                set -- "$@" "$first" "$s1" "$s2" "$s3"
                first=FALSE
            done
            IFS="$OLD_IFS"
            ssid=$(zenity "$@" 2>/dev/null) || continue
            [ -z "$ssid" ] && continue
            sec=$(printf '%s' "$nets" | awk -F'|' -v s="$ssid" '$4==s{print $3; exit}')
            if [ "$sec" = "Open" ]; then
                nmcli device wifi connect "$ssid" >/tmp/wifi.err 2>&1
            else
                [ "$L" = "en" ] && ptitle="Password for $ssid" || ptitle="Contrasena para $ssid"
                pass=$(zenity --password --title="$ptitle" 2>/dev/null) || continue
                nmcli device wifi connect "$ssid" password "$pass" >/tmp/wifi.err 2>&1
            fi
            if [ $? -eq 0 ]; then
                [ "$L" = "en" ] && okm="Connected to $ssid." || okm="Conectado a $ssid."
                zenity --info --title="WiFi" --text="$okm" --width=340 2>/dev/null
            else
                zenity --error --title="WiFi Error" --text="$(cat /tmp/wifi.err)" --width=420 2>/dev/null
            fi
            ;;
    esac
done
WIFI_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-wifi"

    # --- Conky Helpers y Configurador GUI (/usr/local/bin/flatos-conky-*) ---
    sudo tee "$rootfs/usr/local/bin/flatos-conky-temp" >/dev/null <<'CTEMP_EOF'
#!/bin/sh
best=0
for tz in /sys/class/thermal/thermal_zone*/temp; do
    [ -r "$tz" ] || continue
    v=$(cat "$tz" 2>/dev/null || echo 0)
    [ "$v" -gt 1000 ] 2>/dev/null && v=$((v / 1000))
    [ "$v" -gt "$best" ] 2>/dev/null && [ "$v" -lt 130 ] && best="$v"
done
if [ "$best" -gt 0 ]; then
    echo "${best}°C"
else
    echo "N/A"
fi
CTEMP_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-conky-temp"

    sudo tee "$rootfs/usr/local/bin/flatos-conky-bat" >/dev/null <<'CBAT_EOF'
#!/bin/sh
L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
for ps in /sys/class/power_supply/*; do
    [ -r "$ps/type" ] || continue
    [ "$(cat "$ps/type" 2>/dev/null)" = "Battery" ] || continue
    cap=$(cat "$ps/capacity" 2>/dev/null || echo "?")
    st=$(cat "$ps/status" 2>/dev/null || echo "?")
    if [ "$L" = "es" ]; then
        echo "Bateria: ${cap}% (${st})"
    else
        echo "Battery: ${cap}% (${st})"
    fi
    exit 0
done
[ "$L" = "es" ] && echo "Energia: AC" || echo "Power: AC"
CBAT_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-conky-bat"

    sudo tee "$rootfs/usr/local/bin/flatos-conky-netdev" >/dev/null <<'CNDEV_EOF'
#!/bin/sh
dev=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
if [ -z "$dev" ]; then
    dev=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2; exit}')
fi
if [ -z "$dev" ]; then
    for d in /sys/class/net/*; do
        n=$(basename "$d")
        [ "$n" = "lo" ] && continue
        [ "$(cat "$d/operstate" 2>/dev/null)" = "up" ] && { dev="$n"; break; }
    done
fi
echo "${dev:-eth0}"
CNDEV_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-conky-netdev"

    sudo tee "$rootfs/usr/local/bin/flatos-conky-net" >/dev/null <<'CNET_EOF'
#!/bin/sh
L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
ip_line=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2" "$4; exit}')
iface=$(printf '%s' "$ip_line" | awk '{print $1}')
ipaddr=$(printf '%s' "$ip_line" | awk '{print $2}' | cut -d/ -f1)

if command -v nmcli >/dev/null 2>&1; then
    w_row=$(LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null | awk -F: '$2=="wifi"{print $0; exit}')
    w_state=$(printf '%s' "$w_row" | cut -d: -f3)
    w_con=$(printf '%s' "$w_row" | cut -d: -f4-)
    if [ "$w_state" = "connected" ]; then
        sig=$(LC_ALL=C nmcli -t -f ACTIVE,SIGNAL dev wifi 2>/dev/null | awk -F: '$1=="yes"{print $2; exit}')
        echo "WiFi: ${w_con:-OK} (${sig:-?}%)"
        echo "IP: ${ipaddr:-...}"
        exit 0
    fi
fi

if [ -n "$iface" ]; then
    if [ "$L" = "es" ]; then
        echo "Red (${iface}): Conectado"
    else
        echo "Net (${iface}): Connected"
    fi
    echo "IP: ${ipaddr}"
    exit 0
fi

if [ "$L" = "es" ]; then
    echo "Red: Desconectado"
else
    echo "Net: Disconnected"
fi
CNET_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-conky-net"

    sudo tee "$rootfs/usr/local/bin/flatos-conky-apply" >/dev/null <<'CAPPLY_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

CNK_ENV="$HOME/.config/flatos/conky.conf.env"
THM_ENV="$HOME/.config/flatos/theme.conf"
CNK_OUT="$HOME/.config/conky/conky.conf"
mkdir -p "$HOME/.config/flatos" "$HOME/.config/conky"

CONKY_ENABLED=1
CONKY_ALIGN=top_right
CONKY_INTERVAL=2
CONKY_FONT_SIZE=9
CONKY_WIDTH=300
CONKY_BG_MODE=card
CONKY_SHOW_SYS=1
CONKY_SHOW_CPU=1
CONKY_SHOW_MEM=1
CONKY_SHOW_TOPMEM=1
CONKY_SHOW_DISK=1
CONKY_SHOW_DISKIO=1
CONKY_SHOW_NET=1
CONKY_SHOW_NETIO=1
CONKY_SHOW_BAT=1
CONKY_COLOR_ACCENT=auto
CONKY_COLOR_TEXT=auto
CONKY_COLOR_BG=auto
[ -f "$CNK_ENV" ] && . "$CNK_ENV"

PANEL_BG="#0f172a"; ACCENT_BD="#3b82f6"; TXT_MAIN="#f8fafc"; TXT_DIM="#94a3b8"
PANEL_POS="bottom"; PANEL_HEIGHT=42
[ -f "$THM_ENV" ] && . "$THM_ENV"
[ "$PANEL_POS" = "top" ] || PANEL_POS="bottom"
case "$PANEL_HEIGHT" in
    38|42|48) ;;
    *) PANEL_HEIGHT=42 ;;
esac

[ "$CONKY_COLOR_ACCENT" = "auto" ] && C_ACC="$ACCENT_BD" || C_ACC="$CONKY_COLOR_ACCENT"
[ "$CONKY_COLOR_TEXT" = "auto" ] && C_TXT="$TXT_MAIN" || C_TXT="$CONKY_COLOR_TEXT"
[ "$CONKY_COLOR_BG" = "auto" ] && C_BG="$PANEL_BG" || C_BG="$CONKY_COLOR_BG"
C_DIM="${TXT_DIM:-#94a3b8}"

strip_hash() { printf '%s' "$1" | sed 's/^#//'; }
H_ACC=$(strip_hash "$C_ACC")
H_TXT=$(strip_hash "$C_TXT")
H_DIM=$(strip_hash "$C_DIM")
H_BG=$(strip_hash "$C_BG")

[ "$CONKY_BG_MODE" = "transparent" ] && OWN_TRANS="true" || OWN_TRANS="false"

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
if [ -f /usr/local/lib/flatos-i18n.sh ]; then
    . /usr/local/lib/flatos-i18n.sh
    L_SYS=$(flatos_tr "$L" c_sys)
    L_UP=$(flatos_tr "$L" c_up)
    L_CPU=$(flatos_tr "$L" c_cpu)
    L_LOAD=$(flatos_tr "$L" c_load)
    L_MEM=$(flatos_tr "$L" c_mem)
    L_DISK=$(flatos_tr "$L" c_disk)
    L_IOR=$(flatos_tr "$L" c_io_r)
    L_IOW=$(flatos_tr "$L" c_io_w)
    L_NET=$(flatos_tr "$L" c_net)
    L_BAT=$(flatos_tr "$L" c_bat)
else
    L_SYS="SYSTEM"; L_UP="Uptime"; L_CPU="PROCESSOR"; L_LOAD="Load"
    L_MEM="MEMORY & ZRAM"; L_DISK="STORAGE & DISK I/O"; L_IOR="Read"; L_IOW="Write"
    L_NET="NETWORK"; L_BAT="POWER"
fi

NET_DEV=$(/usr/local/bin/flatos-conky-netdev 2>/dev/null || echo eth0)
GAP_PANEL=$((PANEL_HEIGHT + 16))
GAP_EDGE=18
case "$CONKY_ALIGN" in
    bottom_*)
        [ "$PANEL_POS" = "bottom" ] && GAP_Y="$GAP_PANEL" || GAP_Y="$GAP_EDGE" ;;
    *)
        [ "$PANEL_POS" = "top" ] && GAP_Y="$GAP_PANEL" || GAP_Y="$GAP_EDGE" ;;
esac

{
cat <<CONKY_HEAD
conky.config = {
    alignment = '${CONKY_ALIGN}',
    background = false,
    border_width = 1,
    border_inner_margin = 10,
    border_outer_margin = 2,
    cpu_avg_samples = 2,
    default_color = '${H_TXT}',
    default_outline_color = '${H_BG}',
    default_shade_color = '${H_BG}',
    color1 = '${H_ACC}',
    color2 = '${H_DIM}',
    double_buffer = true,
    draw_borders = true,
    draw_graph_borders = true,
    draw_outline = false,
    draw_shades = false,
    extra_newline = false,
    font = 'DejaVu Sans Mono:size=${CONKY_FONT_SIZE}',
    gap_x = 18,
    gap_y = ${GAP_Y},
    minimum_width = ${CONKY_WIDTH},
    maximum_width = ${CONKY_WIDTH},
    net_avg_samples = 2,
    no_buffers = true,
    out_to_console = false,
    out_to_stderr = false,
    own_window = true,
    own_window_class = 'Conky',
    own_window_type = 'desktop',
    own_window_transparent = ${OWN_TRANS},
    own_window_colour = '${H_BG}',
    own_window_hints = 'undecorated,below,sticky,skip_taskbar,skip_pager',
    update_interval = ${CONKY_INTERVAL}.0,
    uppercase = false,
    use_xft = true,
    xftalpha = 1.0,
};

conky.text = [[
\${color1}\${font DejaVu Sans:bold:size=$((CONKY_FONT_SIZE + 2))}FlatOS\${alignr}\${time %H:%M}\${font}\${color}
\${color1}\${hr 1}\${color}
CONKY_HEAD

if [ "$CONKY_SHOW_SYS" = "1" ]; then
cat <<CONKY_SYS
\${color1}${L_SYS}\${color} \${alignr}\${machine}
\${color2}Kernel:\${color} \${kernel}
\${color2}${L_UP}:\${color} \${uptime_short} \${alignr}\${color2}Run:\${color} \${running_processes}/\${processes}
CONKY_SYS
fi

if [ "$CONKY_SHOW_CPU" = "1" ]; then
cat <<CONKY_CPU

\${color1}${L_CPU}\${color} \${alignr}\${cpu cpu0}% | \${freq_g}GHz
\${color1}\${cpubar cpu0 6}\${color}
\${color2}${L_LOAD}:\${color} \${loadavg 1} \${alignr}\${color2}Temp:\${color} \${execi 5 /usr/local/bin/flatos-conky-temp}
\${color2}Top 1:\${color} \${top name 1} \${alignr}\${top cpu 1}%
\${color2}Top 2:\${color} \${top name 2} \${alignr}\${top cpu 2}%
CONKY_CPU
fi

if [ "$CONKY_SHOW_MEM" = "1" ]; then
cat <<CONKY_MEM

\${color1}${L_MEM}\${color} \${alignr}\${mem} / \${memmax}
\${color1}\${membar 6}\${color}
\${color2}ZRAM:\${color} \${swap} / \${swapmax} (\${swapperc}%)
CONKY_MEM
if [ "$CONKY_SHOW_TOPMEM" = "1" ]; then
cat <<CONKY_TOPMEM
\${color2}RAM 1:\${color} \${top_mem name 1} \${alignr}\${top_mem mem_res 1}
\${color2}RAM 2:\${color} \${top_mem name 2} \${alignr}\${top_mem mem_res 2}
CONKY_TOPMEM
fi
fi

if [ "$CONKY_SHOW_DISK" = "1" ]; then
if grep -q ' /mnt/flatos-disk ' /proc/mounts 2>/dev/null; then
SQ_MODE="Disk"
if [ -f /mnt/flatos-toram/.active ] || grep -qE '(^|[[:space:]])flatos_toram=1' /proc/cmdline 2>/dev/null; then
    [ -f /mnt/flatos-toram/filesystem.squashfs ] && SQ_MODE="RAM"
fi
SQ_SZ="N/A"
if [ -f /mnt/flatos-disk/flatos/filesystem.squashfs ]; then
    SQ_SZ=$(du -sh /mnt/flatos-disk/flatos/filesystem.squashfs 2>/dev/null | awk '{print $1}')
fi
cat <<CONKY_DISK

\${color1}${L_DISK}\${color} \${alignr}\${fs_used /mnt/flatos-disk} / \${fs_size /mnt/flatos-disk}
\${color1}\${fs_bar 6 /mnt/flatos-disk}\${color}
\${color2}SquashFS (${SQ_MODE}):\${color} ${SQ_SZ} \${alignr}\${color2}RW:\${color} \${fs_used /mnt/flatos-ram}
CONKY_DISK
else
cat <<CONKY_DISK

\${color1}${L_DISK}\${color} \${alignr}\${fs_used /} / \${fs_size /}
\${color1}\${fs_bar 6 /}\${color}
CONKY_DISK
fi
if [ "$CONKY_SHOW_DISKIO" = "1" ]; then
cat <<CONKY_DISKIO
\${color2}I/O ${L_IOR}:\${color} \${diskio_read} \${alignr}\${color2}${L_IOW}:\${color} \${diskio_write}
\${color1}\${diskiograph 18,${CONKY_WIDTH} ${H_ACC} ${H_DIM}}\${color}
CONKY_DISKIO
fi
fi

if [ "$CONKY_SHOW_NET" = "1" ]; then
cat <<CONKY_NET

\${color1}${L_NET}\${color} \${alignr}${NET_DEV}
\${execi 4 /usr/local/bin/flatos-conky-net}
CONKY_NET
if [ "$CONKY_SHOW_NETIO" = "1" ]; then
cat <<CONKY_NETIO
\${color2}Down:\${color} \${downspeedf ${NET_DEV}} KB/s \${alignr}\${color2}Up:\${color} \${upspeedf ${NET_DEV}} KB/s
\${color2}Total:\${color} \${totaldown ${NET_DEV}} \${alignr}\${totalup ${NET_DEV}}
CONKY_NETIO
fi
fi

if [ "$CONKY_SHOW_BAT" = "1" ]; then
cat <<CONKY_BAT

\${color1}${L_BAT}\${color}
\${execi 15 /usr/local/bin/flatos-conky-bat}
CONKY_BAT
fi

echo ']];'
} > "$CNK_OUT"

cat > "$CNK_ENV" <<ENV_SAVE
CONKY_ENABLED=$CONKY_ENABLED
CONKY_ALIGN=$CONKY_ALIGN
CONKY_INTERVAL=$CONKY_INTERVAL
CONKY_FONT_SIZE=$CONKY_FONT_SIZE
CONKY_WIDTH=$CONKY_WIDTH
CONKY_BG_MODE=$CONKY_BG_MODE
CONKY_SHOW_SYS=$CONKY_SHOW_SYS
CONKY_SHOW_CPU=$CONKY_SHOW_CPU
CONKY_SHOW_MEM=$CONKY_SHOW_MEM
CONKY_SHOW_TOPMEM=$CONKY_SHOW_TOPMEM
CONKY_SHOW_DISK=$CONKY_SHOW_DISK
CONKY_SHOW_DISKIO=$CONKY_SHOW_DISKIO
CONKY_SHOW_NET=$CONKY_SHOW_NET
CONKY_SHOW_NETIO=$CONKY_SHOW_NETIO
CONKY_SHOW_BAT=$CONKY_SHOW_BAT
CONKY_COLOR_ACCENT=$CONKY_COLOR_ACCENT
CONKY_COLOR_TEXT=$CONKY_COLOR_TEXT
CONKY_COLOR_BG=$CONKY_COLOR_BG
ENV_SAVE

if [ -n "$DISPLAY" ] && command -v conky >/dev/null 2>&1; then
    pkill -x conky 2>/dev/null || true
    if [ "$CONKY_ENABLED" = "1" ]; then
        sleep 0.15
        (nohup conky -c "$CNK_OUT" >/tmp/conky-${USER:-flatos}.log 2>&1 &)
    fi
fi
CAPPLY_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-conky-apply"

    sudo tee "$rootfs/usr/local/bin/flatos-conky-gui" >/dev/null <<'CGUI_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

CNK_ENV="$HOME/.config/flatos/conky.conf.env"
mkdir -p "$HOME/.config/flatos" "$HOME/.config/conky"
CONKY_ENABLED=1; CONKY_ALIGN=top_right; CONKY_INTERVAL=2; CONKY_FONT_SIZE=9; CONKY_WIDTH=300
CONKY_BG_MODE=card; CONKY_SHOW_SYS=1; CONKY_SHOW_CPU=1; CONKY_SHOW_MEM=1; CONKY_SHOW_TOPMEM=1
CONKY_SHOW_DISK=1; CONKY_SHOW_DISKIO=1; CONKY_SHOW_NET=1; CONKY_SHOW_NETIO=1; CONKY_SHOW_BAT=1
CONKY_COLOR_ACCENT=auto; CONKY_COLOR_TEXT=auto; CONKY_COLOR_BG=auto
[ -f "$CNK_ENV" ] && . "$CNK_ENV"

rgb_to_hex() {
    awk -v s="$1" 'BEGIN{
        if (s ~ /^#[0-9a-fA-F]{6}$/) { print s; exit }
        gsub(/^rgba?\(|\)$/,"",s);
        n=split(s,a,",");
        if (n>=3) printf "#%02x%02x%02x\n", int(a[1]), int(a[2]), int(a[3]);
        else print "#3b82f6";
    }'
}

save_env() {
    cat > "$CNK_ENV" <<ENV_S
CONKY_ENABLED=$CONKY_ENABLED
CONKY_ALIGN=$CONKY_ALIGN
CONKY_INTERVAL=$CONKY_INTERVAL
CONKY_FONT_SIZE=$CONKY_FONT_SIZE
CONKY_WIDTH=$CONKY_WIDTH
CONKY_BG_MODE=$CONKY_BG_MODE
CONKY_SHOW_SYS=$CONKY_SHOW_SYS
CONKY_SHOW_CPU=$CONKY_SHOW_CPU
CONKY_SHOW_MEM=$CONKY_SHOW_MEM
CONKY_SHOW_TOPMEM=$CONKY_SHOW_TOPMEM
CONKY_SHOW_DISK=$CONKY_SHOW_DISK
CONKY_SHOW_DISKIO=$CONKY_SHOW_DISKIO
CONKY_SHOW_NET=$CONKY_SHOW_NET
CONKY_SHOW_NETIO=$CONKY_SHOW_NETIO
CONKY_SHOW_BAT=$CONKY_SHOW_BAT
CONKY_COLOR_ACCENT=$CONKY_COLOR_ACCENT
CONKY_COLOR_TEXT=$CONKY_COLOR_TEXT
CONKY_COLOR_BG=$CONKY_COLOR_BG
ENV_S
    /usr/local/bin/flatos-conky-apply
}

while true; do
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    [ "$CONKY_ENABLED" = "1" ] && st_lbl="ON" || st_lbl="OFF"

    if [ "$L" = "es" ]; then
        act=$(zenity --list --title="Monitor Conky" \
            --text="Estado: <b>${st_lbl}</b> | Posicion: ${CONKY_ALIGN} | Estilo: ${CONKY_BG_MODE} | Intervalo: ${CONKY_INTERVAL}s" \
            --column="ID" --column="Opcion" --column="Detalle" \
            "toggle"  "Activar / Desactivar Conky" "Mostrar u ocultar monitor del escritorio (${st_lbl})" \
            "modules" "Secciones Visibles" "Sistema, CPU, RAM Top, Disco + I/O, Red I/O, Bateria" \
            "pos"     "Posicion en Pantalla" "Esquina de pantalla" \
            "style"   "Estilo, Fuente y Frecuencia" "Tarjeta o transparente, fuente, ancho, intervalo" \
            "colors"  "Colores de Conky" "Sincronizar con tema o elegir colores" \
            "reset"   "Restaurar Valores por Defecto" "Configuracion recomendada" \
            --print-column=1 --hide-column=1 --width=640 --height=360 2>/dev/null) || exit 0
    else
        act=$(zenity --list --title="Conky Monitor" \
            --text="Status: <b>${st_lbl}</b> | Position: ${CONKY_ALIGN} | Style: ${CONKY_BG_MODE} | Refresh: ${CONKY_INTERVAL}s" \
            --column="ID" --column="Option" --column="Description" \
            "toggle"  "Enable / Disable Conky" "Toggle desktop widget (${st_lbl})" \
            "modules" "Visible Sections" "System, CPU, Top RAM, Disk + I/O, Net I/O, Battery" \
            "pos"     "Screen Position" "Top-Right, Top-Left, Bottom-Right or Bottom-Left" \
            "style"   "Style, Font Size & Speed" "Theme card or transparent, font, width, interval" \
            "colors"  "Conky Colors" "Sync with active theme or choose custom colors" \
            "reset"   "Reset Defaults" "Restore default Conky configuration" \
            --print-column=1 --hide-column=1 --width=640 --height=360 2>/dev/null) || exit 0
    fi

    case "$act" in
        toggle)
            [ "$CONKY_ENABLED" = "1" ] && CONKY_ENABLED=0 || CONKY_ENABLED=1 ;;
        modules)
            b_sys=FALSE; [ "$CONKY_SHOW_SYS" = "1" ] && b_sys=TRUE
            b_cpu=FALSE; [ "$CONKY_SHOW_CPU" = "1" ] && b_cpu=TRUE
            b_mem=FALSE; [ "$CONKY_SHOW_MEM" = "1" ] && b_mem=TRUE
            b_tmem=FALSE; [ "$CONKY_SHOW_TOPMEM" = "1" ] && b_tmem=TRUE
            b_dsk=FALSE; [ "$CONKY_SHOW_DISK" = "1" ] && b_dsk=TRUE
            b_dio=FALSE; [ "$CONKY_SHOW_DISKIO" = "1" ] && b_dio=TRUE
            b_net=FALSE; [ "$CONKY_SHOW_NET" = "1" ] && b_net=TRUE
            b_nio=FALSE; [ "$CONKY_SHOW_NETIO" = "1" ] && b_nio=TRUE
            b_bat=FALSE; [ "$CONKY_SHOW_BAT" = "1" ] && b_bat=TRUE
            if [ "$L" = "es" ]; then
                mods=$(zenity --list --checklist --separator="|" --print-column=2 --title="Metricas Conky" \
                    --column="Ver" --column="Clave" --column="Metrica" \
                    "$b_sys"  "SYS"    "Sistema, Kernel, Uptime y Procesos" \
                    "$b_cpu"  "CPU"    "CPU, Frecuencia, Temp y Top CPU" \
                    "$b_mem"  "MEM"    "Memoria RAM y ZRAM" \
                    "$b_tmem" "TOPMEM" "Procesos con mayor uso de RAM" \
                    "$b_dsk"  "DISK"   "Espacio usado en disco" \
                    "$b_dio"  "DISKIO" "Lectura / Escritura e historial Disk I/O" \
                    "$b_net"  "NET"    "Interfaz de red e IP" \
                    "$b_nio"  "NETIO"  "Velocidad de bajada / subida y totales" \
                    "$b_bat"  "BAT"    "Bateria y energia" --width=540 --height=400 2>/dev/null) || continue
            else
                mods=$(zenity --list --checklist --separator="|" --print-column=2 --title="Conky Metrics" \
                    --column="Show" --column="Key" --column="Metric" \
                    "$b_sys"  "SYS"    "System, Kernel, Uptime & Processes" \
                    "$b_cpu"  "CPU"    "CPU Usage, Frequency, Temp & Top CPU" \
                    "$b_mem"  "MEM"    "RAM Usage & ZRAM" \
                    "$b_tmem" "TOPMEM" "Top RAM processes" \
                    "$b_dsk"  "DISK"   "Filesystem disk usage" \
                    "$b_dio"  "DISKIO" "Disk I/O Read/Write & activity graph" \
                    "$b_net"  "NET"    "Network adapter & IP address" \
                    "$b_nio"  "NETIO"  "Network Down/Up speed & totals" \
                    "$b_bat"  "BAT"    "Battery & AC power" --width=540 --height=400 2>/dev/null) || continue
            fi
            CONKY_SHOW_SYS=0; CONKY_SHOW_CPU=0; CONKY_SHOW_MEM=0; CONKY_SHOW_TOPMEM=0
            CONKY_SHOW_DISK=0; CONKY_SHOW_DISKIO=0; CONKY_SHOW_NET=0; CONKY_SHOW_NETIO=0; CONKY_SHOW_BAT=0
            case "|$mods|" in *'|SYS|'*) CONKY_SHOW_SYS=1 ;; esac
            case "|$mods|" in *'|CPU|'*) CONKY_SHOW_CPU=1 ;; esac
            case "|$mods|" in *'|MEM|'*) CONKY_SHOW_MEM=1 ;; esac
            case "|$mods|" in *'|TOPMEM|'*) CONKY_SHOW_TOPMEM=1 ;; esac
            case "|$mods|" in *'|DISK|'*) CONKY_SHOW_DISK=1 ;; esac
            case "|$mods|" in *'|DISKIO|'*) CONKY_SHOW_DISKIO=1 ;; esac
            case "|$mods|" in *'|NET|'*) CONKY_SHOW_NET=1 ;; esac
            case "|$mods|" in *'|NETIO|'*) CONKY_SHOW_NETIO=1 ;; esac
            case "|$mods|" in *'|BAT|'*) CONKY_SHOW_BAT=1 ;; esac
            ;;
        pos)
            np=$(zenity --list --radiolist --print-column=2 --title="Conky Position" \
                --column="Sel" --column="ID" --column="Position" \
                FALSE "top_right"    "Top Right" \
                FALSE "top_left"     "Top Left" \
                FALSE "bottom_right" "Bottom Right" \
                FALSE "bottom_left"  "Bottom Left" --width=360 --height=250 2>/dev/null) || continue
            [ -n "$np" ] && CONKY_ALIGN="$np" ;;
        style)
            res=$(zenity --forms --title="Conky Appearance" \
                --text="Style=${CONKY_BG_MODE}, Font=${CONKY_FONT_SIZE}, Width=${CONKY_WIDTH}, Interval=${CONKY_INTERVAL}s" \
                --add-combo="Background" --combo-values="card|transparent" \
                --add-combo="Font Size" --combo-values="8|9|10|11" \
                --add-combo="Width" --combo-values="240|280|320" \
                --add-combo="Refresh Seconds" --combo-values="1|2|3|5" 2>/dev/null) || continue
            f1=$(printf '%s' "$res" | cut -d'|' -f1)
            f2=$(printf '%s' "$res" | cut -d'|' -f2)
            f3=$(printf '%s' "$res" | cut -d'|' -f3)
            f4=$(printf '%s' "$res" | cut -d'|' -f4)
            [ -n "$f1" ] && CONKY_BG_MODE="$f1"
            [ -n "$f2" ] && CONKY_FONT_SIZE="$f2"
            [ -n "$f3" ] && CONKY_WIDTH="$f3"
            [ -n "$f4" ] && CONKY_INTERVAL="$f4" ;;
        colors)
            cm=$(zenity --list --radiolist --print-column=2 --title="Conky Colors" \
                --column="Sel" --column="Mode" --column="Option" \
                TRUE  "auto"   "Auto-sync with active theme" \
                FALSE "custom" "Custom colors" --width=420 --height=220 2>/dev/null) || continue
            if [ "$cm" = "auto" ]; then
                CONKY_COLOR_ACCENT=auto; CONKY_COLOR_TEXT=auto; CONKY_COLOR_BG=auto
            else
                c1=$(zenity --color-selection --title="Accent" --color="#3b82f6" 2>/dev/null) && CONKY_COLOR_ACCENT=$(rgb_to_hex "$c1")
                c2=$(zenity --color-selection --title="Text" --color="#f8fafc" 2>/dev/null) && CONKY_COLOR_TEXT=$(rgb_to_hex "$c2")
                c3=$(zenity --color-selection --title="Background" --color="#0f172a" 2>/dev/null) && CONKY_COLOR_BG=$(rgb_to_hex "$c3")
            fi ;;
        reset)
            CONKY_ENABLED=1; CONKY_ALIGN=top_right; CONKY_INTERVAL=2; CONKY_FONT_SIZE=9; CONKY_WIDTH=300
            CONKY_BG_MODE=card; CONKY_SHOW_SYS=1; CONKY_SHOW_CPU=1; CONKY_SHOW_MEM=1; CONKY_SHOW_TOPMEM=1
            CONKY_SHOW_DISK=1; CONKY_SHOW_DISKIO=1; CONKY_SHOW_NET=1; CONKY_SHOW_NETIO=1; CONKY_SHOW_BAT=1
            CONKY_COLOR_ACCENT=auto; CONKY_COLOR_TEXT=auto; CONKY_COLOR_BG=auto ;;
    esac
    save_env
done
CGUI_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-conky-gui"

    # --- Centro de Configuracion del Sistema (/usr/local/bin/flatos-settings) ---
    sudo tee "$rootfs/usr/local/bin/flatos-settings" >/dev/null <<'SET_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

SCONF="$HOME/.config/flatos/settings.conf"
TCONF="$HOME/.config/flatos/theme.conf"
mkdir -p "$HOME/.config/flatos"

KB_LAYOUT=us
KB_REPEAT=normal
BELL_OFF=1
MOUSE_SPEED=0.0
MOUSE_LEFT_HANDED=0
TOUCHPAD_ENABLED=on
TOUCHPAD_TAP=on
TOUCHPAD_NATURAL=false
DPMS_MINUTES=10
DISPLAY_OUTPUT=""
DISPLAY_MODE=""
DISPLAY_BRIGHTNESS=""
XFT_DPI=96
CPU_GOV=""
CLOCK_24H=1
[ -f "$SCONF" ] && . "$SCONF"

save_settings() {
    cat > "$SCONF" <<SEOF
KB_LAYOUT=$KB_LAYOUT
KB_REPEAT=$KB_REPEAT
BELL_OFF=$BELL_OFF
MOUSE_SPEED=$MOUSE_SPEED
MOUSE_LEFT_HANDED=$MOUSE_LEFT_HANDED
TOUCHPAD_ENABLED=$TOUCHPAD_ENABLED
TOUCHPAD_TAP=$TOUCHPAD_TAP
TOUCHPAD_NATURAL=$TOUCHPAD_NATURAL
DPMS_MINUTES=$DPMS_MINUTES
DISPLAY_OUTPUT=$DISPLAY_OUTPUT
DISPLAY_MODE=$DISPLAY_MODE
DISPLAY_BRIGHTNESS=$DISPLAY_BRIGHTNESS
XFT_DPI=$XFT_DPI
CPU_GOV=$CPU_GOV
CLOCK_24H=$CLOCK_24H
SEOF
}

apply_settings() {
    if [ -n "$DISPLAY" ]; then
        if command -v setxkbmap >/dev/null 2>&1 && [ -n "$KB_LAYOUT" ]; then
            setxkbmap "$KB_LAYOUT" 2>/dev/null || true
        fi
        if command -v xinput >/dev/null 2>&1; then
            for pid in $(xinput list --id-only 2>/dev/null); do
                pname=$(xinput list --name-only "$pid" 2>/dev/null || true)
                case "$pname" in
                    *Virtual\ core*|*XTEST*) continue ;;
                esac
                props=$(xinput list-props "$pid" 2>/dev/null || true)
                is_tp=0
                if printf '%s\n' "$props" | grep -q "libinput Tapping Enabled"; then
                    is_tp=1
                else
                    case "$pname" in
                        *Touchpad*|*TouchPad*|*Trackpad*|*Synaptics*|*Elan*|*ELAN*|*ALPS*|*ALP*|*FocalTech*|*ETPS*|*MSFT00*|*ASUE*|*ASUS*|*PIXA*|*GXTP*|*PNP0F*|*CUST*|*04F3*|*06CB*|*093A*|*27C6*)
                            is_tp=1 ;;
                    esac
                fi
                if [ "$is_tp" -eq 1 ]; then
                    if [ "${TOUCHPAD_ENABLED:-on}" = "off" ]; then
                        xinput disable "$pid" 2>/dev/null || true
                    else
                        xinput enable "$pid" 2>/dev/null || true
                        if printf '%s\n' "$props" | grep -q "libinput Send Events Mode Enabled"; then
                            xinput set-prop "$pid" "libinput Send Events Mode Enabled" 0 0 2>/dev/null || true
                        fi
                    fi
                fi
                if printf '%s\n' "$props" | grep -q "libinput Accel Speed"; then
                    xinput set-prop "$pid" "libinput Accel Speed" "$MOUSE_SPEED" 2>/dev/null || true
                    xinput set-prop "$pid" "libinput Left Handed Enabled" "$MOUSE_LEFT_HANDED" 2>/dev/null || true
                fi
                if printf '%s\n' "$props" | grep -q "libinput Tapping Enabled"; then
                    [ "$TOUCHPAD_TAP" = "on" ] && tval=1 || tval=0
                    [ "$TOUCHPAD_NATURAL" = "true" ] && nval=1 || nval=0
                    xinput set-prop "$pid" "libinput Tapping Enabled" "$tval" 2>/dev/null || true
                    xinput set-prop "$pid" "libinput Natural Scrolling Enabled" "$nval" 2>/dev/null || true
                    xinput set-prop "$pid" "libinput Disable While Typing Enabled" 1 2>/dev/null || true
                fi
            done
        fi
        if command -v xset >/dev/null 2>&1; then
            if [ "${DPMS_MINUTES:-0}" = "0" ]; then
                xset s off -dpms 2>/dev/null || true
            else
                sec=$((DPMS_MINUTES * 60))
                xset s "$sec" +dpms 2>/dev/null || true
                xset dpms "$sec" "$sec" "$sec" 2>/dev/null || true
            fi
            [ "$BELL_OFF" = "1" ] && xset b off 2>/dev/null || xset b on 2>/dev/null || true
            [ "$KB_REPEAT" = "fast" ] && xset r rate 220 42 2>/dev/null || xset r rate 500 25 2>/dev/null || true
        fi
        if command -v xrandr >/dev/null 2>&1; then
            if [ -n "$DISPLAY_OUTPUT" ] && [ -n "$DISPLAY_MODE" ]; then
                xrandr --output "$DISPLAY_OUTPUT" --mode "$DISPLAY_MODE" 2>/dev/null || true
            fi
            if [ -n "$DISPLAY_BRIGHTNESS" ]; then
                b_out="${DISPLAY_OUTPUT:-$(xrandr --query 2>/dev/null | awk '/ connected/{print $1; exit}')}"
                [ -n "$b_out" ] && xrandr --output "$b_out" --brightness "$DISPLAY_BRIGHTNESS" 2>/dev/null || true
            fi
        fi
        if command -v xrdb >/dev/null 2>&1 && [ -n "$XFT_DPI" ]; then
            printf 'Xft.dpi: %s\n' "$XFT_DPI" > "$HOME/.Xresources"
            xrdb -merge "$HOME/.Xresources" 2>/dev/null || true
        fi
    fi
    if [ -n "$CPU_GOV" ]; then
        for gfile in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
            [ -w "$gfile" ] && printf '%s\n' "$CPU_GOV" > "$gfile" 2>/dev/null || sudo -n sh -c "echo '$CPU_GOV' > '$gfile'" 2>/dev/null || true
        done
    fi
}

if [ "$1" = "--apply" ]; then
    apply_settings
    exit 0
fi

restart_panel_sync() {
    /usr/local/bin/flatos-themes --apply --no-wall >/dev/null 2>&1 || true
    pkill -x tint2 2>/dev/null || true
    sleep 0.2
    (nohup tint2 >/tmp/tint2-${USER:-flatos}.log 2>&1 &)
    /usr/local/bin/flatos-conky-apply --refresh >/dev/null 2>&1 || true
}

run_time_menu() {
    while true; do
        L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
        cur_dt=$(date '+%Y-%m-%d %H:%M:%S')
        cur_tz=$(LC_ALL=C timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo "UTC")
        cur_ntp=$(LC_ALL=C timedatectl show -p NTP --value 2>/dev/null || echo "no")
        [ "$CLOCK_24H" = "1" ] && cfmt="24h" || cfmt="12h"
        if [ "$L" = "es" ]; then
            t_act=$(zenity --list --title="Fecha, Hora y Zona Horaria" \
                --text="Actual: <b>${cur_dt}</b>\nZona Horaria: <b>${cur_tz}</b> | Sync NTP: ${cur_ntp} | Reloj Barra: ${cfmt}" \
                --column="ID" --column="Accion" \
                "sync"   "Sincronizar Hora por Internet Ahora" \
                "tz"     "Cambiar Zona Horaria" \
                "manual" "Ajustar Fecha y Hora manualmente" \
                "ntp"    "Activar / Desactivar Sincronizacion NTP (${cur_ntp})" \
                "fmt"    "Formato de Reloj en Barra (24h / 12h)" \
                --print-column=1 --hide-column=1 --width=520 --height=320 2>/dev/null) || return 0
        else
            t_act=$(zenity --list --title="Date, Time & Timezone" \
                --text="Current: <b>${cur_dt}</b>\nTimezone: <b>${cur_tz}</b> | NTP Sync: ${cur_ntp} | Panel Clock: ${cfmt}" \
                --column="ID" --column="Action" \
                "sync"   "Sync Time from Internet Now" \
                "tz"     "Change Timezone" \
                "manual" "Set Date & Time manually" \
                "ntp"    "Toggle Automatic NTP Time Sync (${cur_ntp})" \
                "fmt"    "Switch Panel Clock Format (24h / 12h)" \
                --print-column=1 --hide-column=1 --width=520 --height=320 2>/dev/null) || return 0
        fi
        case "$t_act" in
            sync)
                if sudo -n /usr/local/bin/flatos-timesync --now >/dev/null 2>&1; then
                    [ "$L" = "es" ] && smsg="Hora sincronizada: $(date '+%Y-%m-%d %H:%M:%S')" || smsg="Clock synced: $(date '+%Y-%m-%d %H:%M:%S')"
                    zenity --info --title="Internet Time" --text="$smsg" --width=360 2>/dev/null || true
                else
                    [ "$L" = "es" ] && smsg="No se pudo contactar servidor NTP/HTTP. Verifica tu conexion de red." || smsg="Could not reach NTP/HTTP time server. Check network connection."
                    zenity --warning --title="Internet Time" --text="$smsg" --width=420 2>/dev/null || true
                fi ;;
            tz)
                zones="America/Argentina/Buenos_Aires America/Mexico_City America/Bogota America/Lima America/Santiago America/Caracas America/New_York America/Chicago America/Los_Angeles America/Sao_Paulo Europe/Madrid Europe/London Europe/Paris Europe/Berlin Asia/Tokyo UTC"
                if [ -f /usr/share/zoneinfo/zone1970.tab ]; then
                    filt=$(zenity --entry --title="Timezone" --text="Filter (e.g. America, Europe, Tokyo) or leave empty:" --width=440 2>/dev/null) || continue
                    if [ -n "$filt" ]; then
                        zones=$(awk '!/^#/{print $3}' /usr/share/zoneinfo/zone1970.tab | grep -i "$filt" | sort -u | head -n 60)
                    fi
                fi
                set -- --list --title="Timezone" --column="Zone" --width=420 --height=360
                for z in $zones; do set -- "$@" "$z"; done
                pick_tz=$(zenity "$@" 2>/dev/null) || continue
                [ -z "$pick_tz" ] && continue
                sudo -n timedatectl set-timezone "$pick_tz" 2>/dev/null || sudo -n ln -sf "/usr/share/zoneinfo/$pick_tz" /etc/localtime 2>/dev/null || true
                printf '%s\n' "$pick_tz" | sudo -n tee /etc/timezone >/dev/null 2>&1 || true ;;
            manual)
                dt_in=$(zenity --entry --title="Set Date & Time" --text="YYYY-MM-DD HH:MM:SS" --entry-text="$(date '+%Y-%m-%d %H:%M:%S')" --width=360 2>/dev/null) || continue
                [ -z "$dt_in" ] && continue
                sudo -n timedatectl set-ntp false 2>/dev/null || true
                sudo -n timedatectl set-time "$dt_in" 2>/dev/null || sudo -n date -s "$dt_in" 2>/dev/null || true ;;
            ntp)
                [ "$cur_ntp" = "yes" ] && nval=false || nval=true
                sudo -n timedatectl set-ntp "$nval" 2>/dev/null || true ;;
            fmt)
                [ "$CLOCK_24H" = "1" ] && CLOCK_24H=0 || CLOCK_24H=1
                save_settings
                sed -i '/^CLOCK_24H=/d' "$TCONF" 2>/dev/null || true
                printf 'CLOCK_24H=%s\n' "$CLOCK_24H" >> "$TCONF"
                restart_panel_sync ;;
        esac
    done
}

[ "$1" = "--time" ] && { run_time_menu; exit 0; }

while true; do
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    cur_dt=$(date '+%H:%M %d/%m/%Y')
    cur_host=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo flatos)
    cur_vol=$(/usr/local/bin/flatos-volume --status 2>/dev/null | sed 's/^Vol: //' || echo "N/A")
    cur_ppos="bottom"
    [ -f "$TCONF" ] && cur_ppos=$(awk -F= '/^PANEL_POS=/{print $2; exit}' "$TCONF" 2>/dev/null || echo "bottom")
    [ "$cur_ppos" = "top" ] || cur_ppos="bottom"

    if [ "$L" = "es" ]; then
        act=$(zenity --list --title="Configuracion del Sistema" \
            --text="Equipo: ${cur_host} | Hora: ${cur_dt} | Teclado: ${KB_LAYOUT} | Barra: ${cur_ppos} | Vol: ${cur_vol:-N/A}" \
            --column="ID" --column="Configuracion" --column="Detalle" \
            "panel"    "Orientacion de Barra (Arriba / Abajo)" "Mover barra de tareas arriba o abajo (actual: ${cur_ppos})" \
            "time"     "Fecha, Hora y Zona Horaria" "Ajustar reloj, zona horaria, NTP y formato 12h/24h" \
            "mouse"    "Raton y Touchpad" "Velocidad del puntero, modo zurdo, toque y desplazamiento" \
            "kbd"      "Teclado, Repeticion y Pitido" "Distribucion (${KB_LAYOUT}), velocidad de teclado y beep" \
            "display"  "Pantalla, Escala DPI y Brillo" "Resolucion, escala de fuentes, brillo y ahorro de energia" \
            "audio"    "Audio y Volumen" "Control de volumen maestro, tarjeta y silenciar" \
            "power"    "Energia, Bateria y CPU" "Modo CPU y estado de bateria" \
            "netdns"   "Red y DNS Rapido" "Cambiar DNS (Cloudflare, Google, Quad9, AdGuard) y WiFi" \
            "hostname" "Nombre del Equipo" "Renombrar este PC (${cur_host})" \
            "services" "Inicio, Servicios y Usuarios" "Conky, NetworkManager, ZRAM y usuarios" \
            "save_st"  "Guardado de Sesion" "Configurar guardado automatico o al apagar" \
            "cleanup"  "Mantenimiento y Limpieza" "Liberar espacio (APT, logs, miniaturas)" \
            "lang"     "Idioma (${L})" "Cambiar entre 10 idiomas (EN, ES, PT, FR, DE, IT, NL, PL, TR, RU)" \
            "conky"    "Monitor Conky" "Configurar secciones y Disk I/O en escritorio" \
            "themes"   "Temas y Colores (100)" "Elegir entre 100 temas o editar colores" \
            "info"     "Resumen del Sistema" "Hardware, Kernel, RAM, ZRAM y Disco" \
            --print-column=1 --hide-column=1 --width=680 --height=560 2>/dev/null) || exit 0
    else
        act=$(zenity --list --title="System Settings" \
            --text="Host: ${cur_host} | Time: ${cur_dt} | Keyboard: ${KB_LAYOUT} | Panel: ${cur_ppos} | Vol: ${cur_vol:-N/A}" \
            --column="ID" --column="Setting" --column="Description" \
            "panel"    "Panel Orientation (Top / Bottom)" "Place taskbar at top or bottom of screen (current: ${cur_ppos})" \
            "time"     "Date, Time & Timezone" "Clock format (12h/24h), timezone & NTP sync" \
            "mouse"    "Mouse & Touchpad" "Pointer speed, left-handed mode, tap & natural scroll" \
            "kbd"      "Keyboard & System Bell" "Layout (${KB_LAYOUT}), key repeat rate & X11 beep" \
            "display"  "Display, Scale & Brightness" "Screen resolution, font DPI scale, brightness & DPMS" \
            "audio"    "Sound & Volume" "Master volume slider, audio card & mute toggle" \
            "power"    "Power, Battery & CPU Profile" "CPU governor & battery status" \
            "netdns"   "Network & Fast DNS" "Switch DNS (Cloudflare, Google, Quad9, AdGuard) & WiFi" \
            "hostname" "Computer Name (Hostname)" "Rename this PC (${cur_host})" \
            "services" "Startup, Services & Users" "Conky, NetworkManager, ZRAM & user auto-login" \
            "save_st"  "Session Save Policy" "Ask, always, or never save session on shutdown" \
            "cleanup"  "Maintenance & Cleanup" "Free space (APT cache, logs, thumbnails)" \
            "lang"     "Language (${L})" "Switch across 10 languages (EN, ES, PT, FR, DE, IT, NL, PL, TR, RU)" \
            "conky"    "Conky Monitor" "Configure desktop monitor & Disk I/O" \
            "themes"   "Themes & Colors (100)" "Pick from 100 themes or customize colors" \
            "info"     "System Summary" "Hardware, Kernel, RAM, ZRAM & Disk" \
            --print-column=1 --hide-column=1 --width=680 --height=560 2>/dev/null) || exit 0
    fi

    case "$act" in
        panel)
            b_top=FALSE; b_bot=FALSE
            [ "$cur_ppos" = "top" ] && b_top=TRUE || b_bot=TRUE
            if [ "$L" = "es" ]; then
                np=$(zenity --list --radiolist --print-column=2 --title="Orientacion de Barra" \
                    --column="Sel" --column="ID" --column="Posicion" \
                    "$b_top" "top"    "Arriba (Top)" \
                    "$b_bot" "bottom" "Abajo (Bottom)" --width=360 --height=210 2>/dev/null) || continue
            else
                np=$(zenity --list --radiolist --print-column=2 --title="Panel Orientation" \
                    --column="Sel" --column="ID" --column="Position" \
                    "$b_top" "top"    "Top Edge" \
                    "$b_bot" "bottom" "Bottom Edge" --width=360 --height=210 2>/dev/null) || continue
            fi
            [ "$np" = "top" ] || [ "$np" = "bottom" ] || continue
            sed -i '/^PANEL_POS=/d' "$TCONF" 2>/dev/null || true
            printf 'PANEL_POS=%s\n' "$np" >> "$TCONF"
            restart_panel_sync ;;
        time) run_time_menu ;;
        mouse)
            [ "$MOUSE_LEFT_HANDED" = "1" ] && lh_txt="Left" || lh_txt="Right"
            res=$(zenity --forms --title="Mouse & Touchpad" \
                --text="Touchpad=${TOUCHPAD_ENABLED}, Speed=${MOUSE_SPEED}, Hand=${lh_txt}, Tap=${TOUCHPAD_TAP}, NaturalScroll=${TOUCHPAD_NATURAL}" \
                --add-combo="Touchpad Enabled" --combo-values="on|off" \
                --add-combo="Pointer Speed" --combo-values="-0.6|-0.3|0.0|0.3|0.6|0.9" \
                --add-combo="Left-Handed (0=No, 1=Yes)" --combo-values="0|1" \
                --add-combo="Touchpad Tap-to-Click" --combo-values="on|off" \
                --add-combo="Natural Scroll" --combo-values="false|true" 2>/dev/null) || continue
            v0=$(printf '%s' "$res" | cut -d'|' -f1)
            v1=$(printf '%s' "$res" | cut -d'|' -f2)
            v2=$(printf '%s' "$res" | cut -d'|' -f3)
            v3=$(printf '%s' "$res" | cut -d'|' -f4)
            v4=$(printf '%s' "$res" | cut -d'|' -f5)
            [ -n "$v0" ] && TOUCHPAD_ENABLED="$v0"
            [ -n "$v1" ] && MOUSE_SPEED="$v1"
            [ -n "$v2" ] && MOUSE_LEFT_HANDED="$v2"
            [ -n "$v3" ] && TOUCHPAD_TAP="$v3"
            [ -n "$v4" ] && TOUCHPAD_NATURAL="$v4"
            save_settings; apply_settings ;;
        kbd)
            k_act=$(zenity --list --title="Keyboard" --column="ID" --column="Option" \
                "layout" "Keyboard Layout (${KB_LAYOUT})" \
                "repeat" "Key Repeat Speed (${KB_REPEAT})" \
                "bell"   "System Beep (Off=${BELL_OFF})" \
                --print-column=1 --hide-column=1 --width=400 --height=240 2>/dev/null) || continue
            case "$k_act" in
                layout)
                    nk=$(zenity --list --radiolist --print-column=2 --title="Keyboard Layout" \
                        --column="Sel" --column="Code" --column="Layout" \
                        FALSE "us"    "English (US)" \
                        FALSE "gb"    "English (UK)" \
                        FALSE "es"    "Español (España)" \
                        FALSE "latam" "Español (Latinoamérica)" \
                        FALSE "br"    "Português (Brasil)" \
                        FALSE "fr"    "Français" \
                        FALSE "de"    "Deutsch" \
                        FALSE "it"    "Italiano" \
                        FALSE "nl"    "Nederlands" \
                        FALSE "pl"    "Polski" \
                        FALSE "tr"    "Türkçe" \
                        FALSE "ru"    "Русский" --width=420 --height=390 2>/dev/null) || continue
                    [ -n "$nk" ] && { KB_LAYOUT="$nk"; save_settings; apply_settings; } ;;
                repeat)
                    [ "$KB_REPEAT" = "fast" ] && KB_REPEAT="normal" || KB_REPEAT="fast"
                    save_settings; apply_settings ;;
                bell)
                    [ "$BELL_OFF" = "1" ] && BELL_OFF=0 || BELL_OFF=1
                    save_settings; apply_settings ;;
            esac ;;
        display)
            d_act=$(zenity --list --title="Display & Scale" --column="ID" --column="Option" \
                "res"    "Screen Resolution (xrandr)" \
                "dpi"    "UI Font Scale (${XFT_DPI} DPI)" \
                "bright" "Screen Brightness" \
                "dpms"   "Screen Blanking Timeout (${DPMS_MINUTES} min)" \
                --print-column=1 --hide-column=1 --width=440 --height=270 2>/dev/null) || continue
            if [ "$d_act" = "res" ] && command -v xrandr >/dev/null 2>&1; then
                out=$(xrandr --query 2>/dev/null | awk '/ connected/{print $1; exit}')
                modes=$(xrandr --query 2>/dev/null | awk -v o="$out" '$1==o{f=1; next} f && /^[[:space:]]+[0-9]+x[0-9]+/{print $1} f && /^[^[:space:]]/{exit}' | sort -u)
                set -- --list --title="Resolution ($out)" --column="Mode" --width=320 --height=340
                for m in $modes; do set -- "$@" "$m"; done
                pm=$(zenity "$@" 2>/dev/null) || continue
                [ -n "$pm" ] && { DISPLAY_OUTPUT="$out"; DISPLAY_MODE="$pm"; save_settings; apply_settings; }
            elif [ "$d_act" = "dpi" ]; then
                ndpi=$(zenity --list --radiolist --print-column=2 --title="UI Font Scale (DPI)" \
                    --column="Sel" --column="DPI" --column="Scale" \
                    FALSE "96"  "100% (96 DPI)" \
                    FALSE "110" "115% (110 DPI)" \
                    FALSE "120" "125% (120 DPI)" \
                    FALSE "144" "150% (144 DPI)" --width=380 --height=250 2>/dev/null) || continue
                [ -n "$ndpi" ] && { XFT_DPI="$ndpi"; save_settings; apply_settings; }
            elif [ "$d_act" = "bright" ]; then
                /usr/local/bin/flatos-brightness
                [ -f "$SCONF" ] && . "$SCONF"
            elif [ "$d_act" = "dpms" ]; then
                pm=$(zenity --list --radiolist --print-column=2 --title="Screen Blanking" \
                    --column="Sel" --column="Minutes" --column="Label" \
                    FALSE "0"  "Never turn off screen" \
                    FALSE "5"  "5 minutes" \
                    FALSE "10" "10 minutes" \
                    FALSE "30" "30 minutes" --width=380 --height=240 2>/dev/null) || continue
                [ -n "$pm" ] && { DPMS_MINUTES="$pm"; save_settings; apply_settings; }
            fi ;;
        audio)
            /usr/local/bin/flatos-volume --gui ;;
        power)
            bat_txt="AC Power"
            for b in /sys/class/power_supply/BAT*; do
                [ -d "$b" ] || continue
                cap=$(cat "$b/capacity" 2>/dev/null || echo "?")
                st=$(cat "$b/status" 2>/dev/null || echo "?")
                bat_txt="$(basename "$b"): ${cap}% (${st})"
                break
            done
            cur_g=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "N/A")
            avail_g=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null || echo "powersave ondemand performance")
            set -- --list --title="Power & CPU Profile" --text="Battery: ${bat_txt} | Current CPU Governor: ${cur_g}" --column="Governor" --width=440 --height=260
            for g in $avail_g; do set -- "$@" "$g"; done
            ng=$(zenity "$@" 2>/dev/null) || continue
            if [ -n "$ng" ]; then
                CPU_GOV="$ng"
                save_settings; apply_settings
            fi ;;
        netdns)
            cur_dns=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | tr '\n' ' ')
            nd=$(zenity --list --title="Network & DNS" --text="Current DNS: ${cur_dns:-N/A}" --column="ID" --column="DNS Provider" \
                "cf"    "Cloudflare (1.1.1.1 / 1.0.0.1)" \
                "gg"    "Google DNS (8.8.8.8 / 8.8.4.4)" \
                "q9"    "Quad9 Security (9.9.9.9 / 149.112.112.112)" \
                "adg"   "AdGuard Ad-Block DNS (94.140.14.14 / 94.140.15.15)" \
                "wifi"  "Open WiFi Manager" \
                --print-column=1 --hide-column=1 --width=480 --height=290 2>/dev/null) || continue
            case "$nd" in
                cf)   printf 'nameserver 1.1.1.1\nnameserver 1.0.0.1\n' | sudo -n tee /etc/resolv.conf >/dev/null 2>&1 || true ;;
                gg)   printf 'nameserver 8.8.8.8\nnameserver 8.8.4.4\n' | sudo -n tee /etc/resolv.conf >/dev/null 2>&1 || true ;;
                q9)   printf 'nameserver 9.9.9.9\nnameserver 149.112.112.112\n' | sudo -n tee /etc/resolv.conf >/dev/null 2>&1 || true ;;
                adg)  printf 'nameserver 94.140.14.14\nnameserver 94.140.15.15\n' | sudo -n tee /etc/resolv.conf >/dev/null 2>&1 || true ;;
                wifi) /usr/local/bin/flatos-wifi & ;;
            esac ;;
        hostname)
            nh=$(zenity --entry --title="Hostname" --text="Enter computer hostname:" --entry-text="$cur_host" --width=380 2>/dev/null) || continue
            nh=$(printf '%s' "$nh" | tr -cd 'a-zA-Z0-9-')
            if [ -n "$nh" ]; then
                sudo -n hostnamectl set-hostname "$nh" 2>/dev/null || sudo -n hostname "$nh" 2>/dev/null || true
                printf '%s\n' "$nh" | sudo -n tee /etc/hostname >/dev/null 2>&1 || true
            fi ;;
        services)
            svc_pick=$(zenity --list --title="Startup & Services" --column="ID" --column="Action" \
                "conky" "Conky Desktop Monitor" \
                "nm"    "Restart NetworkManager" \
                "zram"  "ZRAM Swap Configurator" \
                "users" "User & Auto-Login Manager" \
                --print-column=1 --hide-column=1 --width=440 --height=260 2>/dev/null) || continue
            case "$svc_pick" in
                conky) /usr/local/bin/flatos-conky-gui ;;
                nm)    sudo -n systemctl restart NetworkManager 2>/dev/null || true ;;
                zram)  /usr/local/bin/flatos-zram-gui ;;
                users) /usr/local/bin/flatos-users ;;
            esac ;;
        save_st)
            cur_sm="ask"
            [ -f /mnt/flatos-disk/flatos/save.conf ] && . /mnt/flatos-disk/flatos/save.conf 2>/dev/null || true
            if [ "$L" = "es" ]; then
                sm_pick=$(zenity --list --title="Guardado de Sesion" \
                    --text="Modo actual: ${SAVE_MODE:-$cur_sm}" \
                    --column="ID" --column="Accion" \
                    "now"    "Guardar cambios de sesion ahora" \
                    "ask"    "Preguntar al apagar o reiniciar" \
                    "always" "Guardar siempre al salir" \
                    "never"  "No guardar automaticamente" \
                    --print-column=1 --hide-column=1 --width=480 --height=270 2>/dev/null) || continue
            else
                sm_pick=$(zenity --list --title="Session Save Policy" \
                    --text="Current mode: ${SAVE_MODE:-$cur_sm}" \
                    --column="ID" --column="Action" \
                    "now"    "Save session changes to disk right now" \
                    "ask"    "Ask at Shutdown or Reboot" \
                    "always" "Always save automatically on exit" \
                    "never"  "Never save automatically" \
                    --print-column=1 --hide-column=1 --width=480 --height=270 2>/dev/null) || continue
            fi
            case "$sm_pick" in
                now) /usr/local/bin/flatos-save-session --gui ;;
                ask|always|never)
                    if [ -d /mnt/flatos-disk/flatos ]; then
                        printf 'SAVE_MODE=%s\n' "$sm_pick" | sudo -n tee /mnt/flatos-disk/flatos/save.conf >/dev/null 2>&1 || true
                        sync
                        zenity --info --title="Session Save" --text="SAVE_MODE=${sm_pick}" --width=300 2>/dev/null || true
                    else
                        [ "$L" = "es" ] && msg="Disponible tras instalar FlatOS en disco." || msg="Available after installing FlatOS to disk."
                        zenity --info --title="Session Save" --text="$msg" --width=360 2>/dev/null || true
                    fi ;;
            esac ;;
        cleanup)
            [ "$L" = "es" ] && qmsg="¿Limpiar cache APT, miniaturas y registros antiguos?" || qmsg="Clean APT package cache, thumbnail cache and old logs?"
            if zenity --question --title="Cleanup" --text="$qmsg" --width=440 2>/dev/null; then
                sudo -n apt-get clean 2>/dev/null || true
                sudo -n journalctl --vacuum-time=2d >/dev/null 2>&1 || true
                rm -rf "$HOME/.cache/thumbnails/"* 2>/dev/null || true
                zenity --info --title="Cleanup" --text="Free space on (/): $(LC_ALL=C df -h / | awk 'NR==2{print $4" / "$2}')" --width=340 2>/dev/null || true
            fi ;;
        lang) /usr/local/bin/flatos-lang ;;
        conky) /usr/local/bin/flatos-conky-gui ;;
        themes) /usr/local/bin/flatos-themes ;;
        info)
            rf_mb=$(awk '{printf "%.0f MB", $1/1024}' /etc/flatos-rootfs-kb 2>/dev/null || echo "N/A")
            mem_t=$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/{print $2}')
            sw_t=$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $2}')
            if grep -q ' /mnt/flatos-disk ' /proc/mounts 2>/dev/null; then
                sq_sz=$(du -sh /mnt/flatos-disk/flatos/filesystem.squashfs 2>/dev/null | awk '{print $1}')
                sq_m="Disk"
                [ -f /mnt/flatos-toram/.active ] && sq_m="RAM"
                dsk_t="Disk: $(LC_ALL=C df -h /mnt/flatos-disk | awk 'NR==2{print $3" / "$2" ("$5")"}') | SquashFS (${sq_m}): ${sq_sz:-N/A}"
            else
                dsk_t="Disk (/): $(LC_ALL=C df -h / | awk 'NR==2{print $3" / "$2" ("$5")"}')"
            fi
            if zenity --question --title="System Info" \
                --ok-label="Neofetch" --cancel-label="Close" \
                --text="Host: ${cur_host}\nOS: FlatOS Debian $(cat /etc/debian_version 2>/dev/null) ($(uname -m))\nKernel: $(uname -r)\nRAM: ${mem_t} | ZRAM Swap: ${sw_t}\nBase RootFS Size: ${rf_mb}\n${dsk_t}" \
                --width=460 2>/dev/null; then
                xterm -geometry 96x28+60+50 -bg '#0f131a' -fg '#f1f5f9' -e /bin/bash -lc 'neofetch; exec bash' &
            fi ;;
    esac
done
SET_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-settings"

    # --- Neofetch nativo para FlatOS (/usr/local/bin/neofetch) ---
    sudo tee "$rootfs/usr/local/bin/neofetch" >/dev/null <<'NEO_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    echo "Usage: neofetch [--stdout]"
    exit 0
fi

u_name=$(id -un 2>/dev/null || echo "${USER:-flatos}")
h_name=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo "flatos")
os_ver=$(cat /etc/debian_version 2>/dev/null || echo "13")
os_str="FlatOS (Debian ${os_ver} Trixie) $(uname -m)"
k_str=$(uname -r)

host_str=""
if [ -r /sys/devices/virtual/dmi/id/product_name ]; then
    p_name=$(tr -d '\0\n' < /sys/devices/virtual/dmi/id/product_name 2>/dev/null || true)
    v_name=$(tr -d '\0\n' < /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || true)
    host_str="${v_name:+${v_name} }${p_name}"
fi
[ -z "$host_str" ] && host_str="PC / VM"

up_sec=$(awk -F. '{print $1}' /proc/uptime 2>/dev/null || echo 0)
up_h=$((up_sec / 3600))
up_m=$(((up_sec % 3600) / 60))
[ "$up_h" -gt 0 ] && up_str="${up_h}h ${up_m}m" || up_str="${up_m} mins"

pkg_cnt=$(dpkg-query -f '.\n' -W 2>/dev/null | wc -l | tr -d ' ')
sh_str=$(basename "${SHELL:-/bin/bash}")
res_str="TTY"
if [ -n "${DISPLAY:-}" ] && command -v xrandr >/dev/null 2>&1; then
    xr=$(xrandr --current 2>/dev/null | awk '/\*/{print $1; exit}')
    [ -n "$xr" ] && res_str="$xr"
fi

thm_str=$(awk -F= '/^THEME_NAME=/{print $2; exit}' "${HOME:-/home/flatos}/.config/flatos/theme.conf" 2>/dev/null || echo "FlatOS")
[ -z "$thm_str" ] && thm_str="FlatOS"

cpu_model=$(awk -F: '/^model name/{gsub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || uname -m)
cpu_cores=$(nproc 2>/dev/null || echo 1)
cpu_str="${cpu_model} (${cpu_cores})"

gpu_str=""
if command -v lspci >/dev/null 2>&1; then
    gpu_str=$(lspci 2>/dev/null | grep -iE 'VGA|3D|Display' | head -n1 | sed 's/^[^:]*:[^:]*:[[:space:]]*//')
fi
[ -z "$gpu_str" ] && gpu_str="Framebuffer / DRM"

mem_str=$(LC_ALL=C free -m 2>/dev/null | awk '/^Mem:/{printf "%sMiB / %sMiB", $3, $2}')
zram_str=$(LC_ALL=C free -m 2>/dev/null | awk '/^Swap:/{if ($2>0) printf "%sMiB / %sMiB", $3, $2; else print "0MiB"}')
if grep -q ' /mnt/flatos-disk ' /proc/mounts 2>/dev/null; then
    sq_sz=$(du -sh /mnt/flatos-disk/flatos/filesystem.squashfs 2>/dev/null | awk '{print $1}')
    sq_m="Disk"
    [ -f /mnt/flatos-toram/.active ] && sq_m="RAM"
    disk_str=$(LC_ALL=C df -h /mnt/flatos-disk 2>/dev/null | awk -v sq="${sq_sz:-?}" -v m="$sq_m" 'NR==2{printf "%s / %s (%s) [SquashFS %s: %s]", $3, $2, $5, m, sq}')
else
    disk_str=$(LC_ALL=C df -h / 2>/dev/null | awk 'NR==2{printf "%s / %s (%s)", $3, $2, $5}')
fi

if [ "${1:-}" = "--stdout" ]; then
    printf '%s@%s\nOS: %s\nHost: %s\nKernel: %s\nUptime: %s\nPackages: %s (dpkg)\nShell: %s\nResolution: %s\nWM: Fluxbox\nTheme: %s\nCPU: %s\nGPU: %s\nMemory: %s\nZRAM Swap: %s\nDisk (/): %s\n' \
        "$u_name" "$h_name" "$os_str" "$host_str" "$k_str" "$up_str" "${pkg_cnt:-0}" "$sh_str" "$res_str" "$thm_str" "$cpu_str" "$gpu_str" "$mem_str" "$zram_str" "$disk_str"
    exit 0
fi

C1='\033[1;36m'
C2='\033[1;34m'
CW='\033[1;37m'
CR='\033[0m'

printf '\n'
printf " ${C1}   _______________   ${CR} ${C1}%s${CW}@${C1}%s${CR}\n" "$u_name" "$h_name"
printf " ${C1}  /  ___________/   ${CR} ------------------------\n"
printf " ${C1} /  /               ${CR} ${C1}OS:${CR} %s\n" "$os_str"
printf " ${C1}/  /____            ${CR} ${C1}Host:${CR} %s\n" "$host_str"
printf " ${C1}\\______ \\           ${CR} ${C1}Kernel:${CR} %s\n" "$k_str"
printf " ${C2}  /  ___/  ____     ${CR} ${C1}Uptime:${CR} %s\n" "$up_str"
printf " ${C2} /  /     / __ \\    ${CR} ${C1}Packages:${CR} %s (dpkg)\n" "${pkg_cnt:-0}"
printf " ${C2}/  /     / /_/ /    ${CR} ${C1}Shell:${CR} %s\n" "$sh_str"
printf " ${C2}/_/      \\____/     ${CR} ${C1}Resolution:${CR} %s\n" "$res_str"
printf " ${C1}   FLATOS DE13      ${CR} ${C1}WM:${CR} Fluxbox\n"
printf " ${C1}                    ${CR} ${C1}Theme:${CR} %s\n" "$thm_str"
printf " ${C1}                    ${CR} ${C1}CPU:${CR} %s\n" "$cpu_str"
printf " ${C2}                    ${CR} ${C1}GPU:${CR} %s\n" "$gpu_str"
printf " ${C2}                    ${CR} ${C1}Memory:${CR} %s\n" "$mem_str"
printf " ${C2}                    ${CR} ${C1}ZRAM Swap:${CR} %s\n" "$zram_str"
printf " ${C2}                    ${CR} ${C1}Disk (/):${CR} %s\n\n" "$disk_str"
printf "                     \033[40m   \033[41m   \033[42m   \033[43m   \033[44m   \033[45m   \033[46m   \033[47m   \033[0m\n\n"
NEO_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/neofetch"

    sudo rm -f "$rootfs/usr/local/bin/flatos-rgb-daemon"

    # --- Administrador de Usuarios y Auto-Login (/usr/local/bin/flatos-users) ---
    sudo tee "$rootfs/usr/local/bin/flatos-users" >/dev/null <<'USR_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

ACTIVE_USER="${SUDO_USER:-$(whoami)}"
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    export FLATOS_ACTIVE_USER="$ACTIVE_USER"
    exec sudo -E "$0" "$@"
fi
ACTIVE_USER="${FLATOS_ACTIVE_USER:-${SUDO_USER:-root}}"
AUTOLOGIN_FILE="/etc/flatos-autologin"
NL="
"

list_human_users() {
    awk -F: '$1=="root" || ($3>=1000 && $3<65000){
        print $1"|"$3"|"$6
    }' /etc/passwd
}

pick_color_role() {
    local u="$1"
    if [ "$u" = "root" ]; then
        echo "Root"
    elif id -nG "$u" 2>/dev/null | grep -qwE "sudo|wheel"; then
        echo "Admin (sudo)"
    else
        echo "Standard"
    fi
}

while true; do
    auto_u=$(cat "$AUTOLOGIN_FILE" 2>/dev/null | tr -d '[:space:]')
    [ -z "$auto_u" ] && auto_u="flatos"
    urows=""
    for line in $(list_human_users); do
        un=$(printf '%s' "$line" | cut -d'|' -f1)
        uh=$(printf '%s' "$line" | cut -d'|' -f3)
        ur=$(pick_color_role "$un")
        mark=""
        [ "$un" = "$auto_u" ] && mark="[Auto-Login] "
        urows="${urows}${un}|${mark}${ur}|${uh}${NL}"
    done

    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    if [ "$L" = "es" ]; then
        act=$(zenity --list --title="Usuarios" \
            --text="Activo: $ACTIVE_USER | Auto-Login: $auto_u" \
            --column="ID" --column="Accion" --column="Descripcion" \
            "list"      "Ver Usuarios" "Lista de cuentas y carpetas personales" \
            "create"    "Crear Usuario" "Agregar cuenta nueva (sudo o estandar)" \
            "autologin" "Cambiar Auto-Login" "Elegir usuario por defecto al iniciar" \
            "switch"    "Cambiar de Sesion" "Reiniciar escritorio con otro usuario" \
            "passwd"    "Cambiar Contraseña" "Actualizar contraseña de un usuario" \
            "delete"    "Eliminar Usuario" "Borrar cuenta existente" \
            --print-column=1 --hide-column=1 --width=600 --height=380 2>/dev/null) || exit 0
    else
        act=$(zenity --list --title="Users" \
            --text="Active: $ACTIVE_USER | Auto-Login: $auto_u" \
            --column="ID" --column="Action" --column="Description" \
            "list"      "View Users" "List accounts, roles and home folders" \
            "create"    "Create User" "Add new account (Admin sudo or Standard)" \
            "autologin" "Change Auto-Login" "Choose default user on startup" \
            "switch"    "Switch Session" "Restart desktop as another user" \
            "passwd"    "Change Password" "Update password for any user" \
            "delete"    "Delete User" "Remove an existing user account" \
            --print-column=1 --hide-column=1 --width=600 --height=380 2>/dev/null) || exit 0
    fi

    case "$act" in
        list)
            OLD_IFS="$IFS"
            set -- --list --title="Users" --column="User" --column="Role" --column="Home" --width=560 --height=300
            IFS="$NL"
            for r in $urows; do
                [ -z "$r" ] && continue
                set -- "$@" "$(printf '%s' "$r" | cut -d'|' -f1)" "$(printf '%s' "$r" | cut -d'|' -f2)" "$(printf '%s' "$r" | cut -d'|' -f3)"
            done
            IFS="$OLD_IFS"
            zenity "$@" 2>/dev/null || true
            ;;
        create)
            new_u=$(zenity --entry --title="New User" --text="Username (lowercase letters/numbers):" --width=380 2>/dev/null) || continue
            new_u=$(printf '%s' "$new_u" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')
            [ -z "$new_u" ] && continue
            if id "$new_u" >/dev/null 2>&1; then
                zenity --error --title="Users" --text="User '$new_u' already exists." --width=320 2>/dev/null
                continue
            fi
            new_p=$(zenity --password --title="Password for $new_u" 2>/dev/null) || continue
            [ -z "$new_p" ] && new_p="$new_u"
            role=$(zenity --list --radiolist --title="Account Type" --column="Sel" --column="Type" --column="Access" \
                TRUE  "admin" "Administrator (sudo)" \
                FALSE "std"   "Standard User" --width=420 --height=220 2>/dev/null) || continue

            useradd -m -s /bin/bash "$new_u" 2>/dev/null || adduser --disabled-password --gecos "" --shell /bin/bash "$new_u"
            for g in adm audio video plugdev netdev input disk cdrom render bluetooth lp; do
                grep -q "^${g}:" /etc/group && usermod -aG "$g" "$new_u" 2>/dev/null || true
            done
            if [ "$role" = "admin" ]; then
                for g in sudo wheel; do
                    grep -q "^${g}:" /etc/group && usermod -aG "$g" "$new_u" 2>/dev/null || true
                done
            fi
            printf '%s:%s\n' "$new_u" "$new_p" | chpasswd

            uhome=$(awk -F: -v u="$new_u" '$1==u{print $6}' /etc/passwd)
            if [ -n "$uhome" ] && [ -d /etc/skel ]; then
                cp -a /etc/skel/. "$uhome/" 2>/dev/null || true
                sed -i "s|/root|${uhome}|g" "$uhome/.config/gtk-3.0/bookmarks" "$uhome/.fluxbox/init" 2>/dev/null || true
                chown -R "$new_u:$new_u" "$uhome"
            fi
            zenity --info --title="Users" --text="Created '$new_u' ($uhome)." --width=360 2>/dev/null
            ;;
        autologin)
            OLD_IFS="$IFS"
            set -- --list --radiolist --print-column=2 --title="Auto-Login" \
                --text="Default user:" \
                --column="Sel" --column="User" --column="Role" --width=440 --height=280
            IFS="$NL"
            for r in $urows; do
                [ -z "$r" ] && continue
                un=$(printf '%s' "$r" | cut -d'|' -f1)
                ur=$(printf '%s' "$r" | cut -d'|' -f2)
                sel_flag=FALSE; [ "$un" = "$auto_u" ] && sel_flag=TRUE
                set -- "$@" "$sel_flag" "$un" "$ur"
            done
            IFS="$OLD_IFS"
            pick_u=$(zenity "$@" 2>/dev/null) || continue
            [ -z "$pick_u" ] && continue
            printf '%s\n' "$pick_u" > "$AUTOLOGIN_FILE"
            zenity --info --title="Auto-Login" --text="Auto-Login: $pick_u" --width=320 2>/dev/null
            ;;
        switch)
            OLD_IFS="$IFS"
            set -- --list --radiolist --print-column=2 --title="Switch Session" \
                --text="Restart desktop as:" \
                --column="Sel" --column="User" --column="Role" --width=440 --height=280
            IFS="$NL"
            for r in $urows; do
                [ -z "$r" ] && continue
                un=$(printf '%s' "$r" | cut -d'|' -f1)
                ur=$(printf '%s' "$r" | cut -d'|' -f2)
                sel_flag=FALSE; [ "$un" = "$ACTIVE_USER" ] && sel_flag=TRUE
                set -- "$@" "$sel_flag" "$un" "$ur"
            done
            IFS="$OLD_IFS"
            pick_u=$(zenity "$@" 2>/dev/null) || continue
            [ -z "$pick_u" ] && continue
            printf '%s\n' "$pick_u" > "$AUTOLOGIN_FILE"
            (sleep 0.5 && systemctl restart flatos-desktop >/dev/null 2>&1) &
            exit 0
            ;;
        passwd)
            OLD_IFS="$IFS"
            set -- --list --radiolist --print-column=2 --title="Password" \
                --column="Sel" --column="User" --column="Role" --width=420 --height=280
            first=TRUE
            IFS="$NL"
            for r in $urows; do
                [ -z "$r" ] && continue
                set -- "$@" "$first" "$(printf '%s' "$r" | cut -d'|' -f1)" "$(printf '%s' "$r" | cut -d'|' -f2)"
                first=FALSE
            done
            IFS="$OLD_IFS"
            pick_u=$(zenity "$@" 2>/dev/null) || continue
            [ -z "$pick_u" ] && continue
            p1=$(zenity --password --title="Password: $pick_u" 2>/dev/null) || continue
            [ -z "$p1" ] && continue
            printf '%s:%s\n' "$pick_u" "$p1" | chpasswd
            zenity --info --title="Password" --text="Updated: $pick_u" --width=320 2>/dev/null
            ;;
        delete)
            OLD_IFS="$IFS"
            set -- --list --radiolist --print-column=2 --title="Delete User" \
                --text="Select account:" \
                --column="Sel" --column="User" --column="Home" --width=460 --height=280
            first=TRUE
            count=0
            IFS="$NL"
            for r in $urows; do
                [ -z "$r" ] && continue
                un=$(printf '%s' "$r" | cut -d'|' -f1)
                uh=$(printf '%s' "$r" | cut -d'|' -f3)
                [ "$un" = "root" ] || [ "$un" = "$ACTIVE_USER" ] && continue
                set -- "$@" "$first" "$un" "$uh"
                first=FALSE
                count=$((count + 1))
            done
            IFS="$OLD_IFS"
            if [ "$count" -eq 0 ]; then
                zenity --info --title="Users" --text="No removable users." --width=320 2>/dev/null
                continue
            fi
            del_u=$(zenity "$@" 2>/dev/null) || continue
            [ -z "$del_u" ] && continue
            if zenity --question --title="Confirm" --text="Delete '$del_u' and home directory?" --width=400 2>/dev/null; then
                [ "$del_u" = "$auto_u" ] && echo "flatos" > "$AUTOLOGIN_FILE"
                userdel -r "$del_u" 2>/dev/null || deluser --remove-home "$del_u" 2>/dev/null || true
            fi
            ;;
    esac
done
USR_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-users"

    # --- Configurador de 100 Temas + Editor Manual de Colores (/usr/local/bin/flatos-themes) ---
    sudo tee "$rootfs/usr/local/bin/flatos-themes" >/dev/null <<'THM_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

CONF="$HOME/.config/flatos/theme.conf"
SCONF="$HOME/.config/flatos/settings.conf"
mkdir -p "$HOME/.config/flatos" "$HOME/.fluxbox/styles" "$HOME/.config/tint2" "$HOME/.config/gtk-3.0"
[ -f "$CONF" ] && . "$CONF"
[ -f "$SCONF" ] && . "$SCONF"
THEME_ID="${THEME_ID:-midnight}"
[ "$THEME_ID" = "gaming-rgb" ] && THEME_ID="gaming-dark"
[ "$THEME_ID" = "catppuccin" ] && THEME_ID="cat-mocha"
[ "$THEME_ID" = "light" ] && THEME_ID="flat-light"
ICON_THEME="${ICON_THEME:-Adwaita}"
[ ! -d "/usr/share/icons/$ICON_THEME" ] && ICON_THEME="Adwaita"
[ ! -d "/usr/share/icons/$ICON_THEME" ] && ICON_THEME="hicolor"
PANEL_HEIGHT="${PANEL_HEIGHT:-42}"
case "$PANEL_HEIGHT" in
    38|42|48) ;;
    *) PANEL_HEIGHT=42 ;;
esac
PANEL_POS="${PANEL_POS:-bottom}"
case "$PANEL_POS" in
    top|bottom) ;;
    *) PANEL_POS="bottom" ;;
esac
CLOCK_24H="${CLOCK_24H:-1}"
TOUCHPAD_TAP="${TOUCHPAD_TAP:-on}"
TOUCHPAD_NATURAL="${TOUCHPAD_NATURAL:-false}"
WALLPAPER="${WALLPAPER:-/usr/share/wallpapers/flatos/midnight-grid.svg}"
WALL_MODE="${WALL_MODE:-scale}"

CUST_BG="${CUST_BG:-#0b1120}"
CUST_PANEL="${CUST_PANEL:-#0f172a}"
CUST_WIN="${CUST_WIN:-#1e293b}"
CUST_UNF="${CUST_UNF:-#0f172a}"
CUST_ACC="${CUST_ACC:-#2563eb}"
CUST_BD="${CUST_BD:-#3b82f6}"
CUST_TXT="${CUST_TXT:-#f8fafc}"
CUST_DIM="${CUST_DIM:-#94a3b8}"
CUST_GTK_DARK="${CUST_GTK_DARK:-1}"

THEMES_DB='midnight|Midnight Deep Blue|#0b1120|#0f172a|#1e293b|#0f172a|#162033|#0b1120|#2563eb|#3b82f6|#f8fafc|#94a3b8|1|/usr/share/wallpapers/flatos/midnight-grid.svg
tokyo-night|Tokyo Night Indigo|#1a1b26|#16161e|#24283b|#16161e|#1f2335|#13141c|#7aa2f7|#7dcfff|#c0caf5|#565f89|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
tokyo-storm|Tokyo Storm Cyan|#24283b|#1f2335|#292e42|#1f2335|#262b3f|#1a1e2e|#3d59a1|#7dcfff|#c0caf5|#737aa2|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
onedark|One Dark Slate|#282c34|#21252b|#323842|#21252b|#2c313c|#1b1f25|#61afef|#528bff|#abb2bf|#7f848e|1|/usr/share/wallpapers/flatos/midnight-grid.svg
github-dark|GitHub Dim Slate|#0d1117|#161b22|#21262d|#161b22|#1c2128|#090d12|#1f6feb|#58a6ff|#f0f6fc|#8b949e|1|/usr/share/wallpapers/flatos/midnight-grid.svg
nord|Nord Arctic Frost|#242933|#2e3440|#3b4252|#2e3440|#353c4a|#272c36|#5e81ac|#88c0d0|#eceff4|#d8dee9|1|/usr/share/wallpapers/flatos/nord-peaks.svg
kde-breeze|Breeze Plasma Sky|#232629|#31363b|#3daee9|#2a2e32|#353a40|#1d2023|#2980b9|#3daee9|#eff0f1|#bdc3c7|1|/usr/share/wallpapers/flatos/nord-peaks.svg
cobalt2|Cobalt2 Navy Gold|#193549|#122738|#244966|#122738|#1e3d56|#0e1f2e|#0088ff|#ffc600|#ffffff|#7ea8cc|1|/usr/share/wallpapers/flatos/ocean-wave.svg
night-owl|Night Owl Aqua|#011627|#01111d|#0b2942|#01111d|#072035|#010d17|#7fdbca|#82aaff|#d6deeb|#5f7e97|1|/usr/share/wallpapers/flatos/ocean-wave.svg
abyss-navy|Abyssal Navy Sapphire|#050c1a|#08142b|#10254a|#09152c|#0d1e3b|#040a16|#1d4ed8|#60a5fa|#e2e8f0|#93c5fd|1|/usr/share/wallpapers/flatos/midnight-grid.svg
cat-mocha|Catppuccin Mocha|#1e1e2e|#181825|#313244|#181825|#262637|#11111b|#89b4fa|#cba6f7|#cdd6f4|#a6adc8|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
cat-macchiato|Catppuccin Macchiato|#24273a|#1e2030|#363a4f|#1e2030|#2d3145|#181926|#8aadf4|#f5bde6|#cad3f5|#a5adcb|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
cat-frappe|Catppuccin Frappe|#303446|#292c3c|#414559|#292c3c|#383c4f|#232634|#8caaee|#ca9ee6|#c6d0f5|#a5adce|1|/usr/share/wallpapers/flatos/nord-peaks.svg
cat-latte|Catppuccin Latte Light|#eff1f5|#e6e9ef|#ccd0da|#dce0e8|#dce0e8|#eff1f5|#1e66f5|#8839ef|#4c4f69|#6c6f85|0|none
rose-pine|Rose Pine Gold|#191724|#1f1d2e|#26233a|#1f1d2e|#232036|#16141f|#eb6f92|#f6c177|#e0def4|#908caa|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
rose-moon|Rose Pine Moon|#232136|#2a273f|#393552|#2a273f|#312d47|#1e1c30|#ea9a97|#c4a7e7|#e0def4|#6e6a86|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
rose-dawn|Rose Pine Dawn Light|#faf4ed|#fffaf3|#f2e9e1|#fffaf3|#f4ede8|#faf4ed|#d7827e|#907aa9|#575279|#797593|0|none
ubuntu-yaru|Yaru Aubergine|#2c001e|#200016|#3d1430|#200016|#330c27|#180010|#e95420|#f47421|#ffffff|#aea79f|1|/usr/share/wallpapers/flatos/crimson-rog.svg
velvet-plum|Velvet Plum Berry|#1d0b1e|#28102a|#3f1942|#240e26|#331536|#170818|#db2777|#f472b6|#fdf2f8|#f9a8d4|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
mulberry-dark|Mulberry Wine|#180d16|#21121f|#361c33|#1d0f1b|#2c1729|#130912|#be185d|#fb7185|#fce7f3|#e2a8c8|1|/usr/share/wallpapers/flatos/crimson-rog.svg
gruvbox|Gruvbox Dark Amber|#1d2021|#282828|#3c3836|#282828|#32302f|#1d2021|#d79921|#fabd2f|#ebdbb2|#a89984|1|/usr/share/wallpapers/flatos/midnight-grid.svg
gruvbox-hard|Gruvbox Hard Contrast|#141617|#1d2021|#32302f|#1d2021|#282828|#111314|#fe8019|#fabd2f|#fbf1c7|#bdae93|1|/usr/share/wallpapers/flatos/midnight-grid.svg
gruvbox-light|Gruvbox Cream Light|#fbf1c7|#f2e5bc|#d5c4a1|#ebdbb2|#ebdbb2|#fbf1c7|#b57614|#d65d0e|#3c3836|#665c54|0|none
espresso|Espresso Roast|#1a1412|#241b18|#382a24|#241b18|#2f231e|#140f0e|#b45309|#f59e0b|#fef3c7|#d6ccc2|1|/usr/share/wallpapers/flatos/midnight-grid.svg
desert-sand|Desert Dusk Bronze|#261c15|#1c140f|#3b2c20|#1c140f|#31241a|#140e0a|#c2410c|#fb923c|#ffedd5|#fdba74|1|/usr/share/wallpapers/flatos/crimson-rog.svg
amber-crt|Amber CRT Terminal|#0d0800|#170f02|#2b1c04|#140d02|#211503|#0d0800|#d97706|#fbbf24|#fef3c7|#f59e0b|1|/usr/share/wallpapers/flatos/midnight-grid.svg
copper-rust|Copper Forge|#1c110d|#261812|#3d271d|#20140f|#332018|#150c09|#ea580c|#fdba74|#fff7ed|#d6b4a1|1|/usr/share/wallpapers/flatos/crimson-rog.svg
terracotta|Terracotta Clay|#221512|#2d1c18|#452b25|#261814|#3a241f|#1a100e|#e11d48|#fb923c|#ffe4e6|#d6b8b0|1|/usr/share/wallpapers/flatos/crimson-rog.svg
mahogany|Mahogany Wood|#190e0e|#231414|#382020|#1e1111|#2f1b1b|#140b0b|#d97706|#fcd34d|#fef2f2|#cbb2b2|1|/usr/share/wallpapers/flatos/crimson-rog.svg
cinnamon-night|Cinnamon Gold|#1f1713|#291f19|#403027|#241b16|#352820|#18120e|#ca8a04|#facc15|#fefce8|#d4c3b3|1|/usr/share/wallpapers/flatos/midnight-grid.svg
solarized|Solarized Dark|#002b36|#073642|#0b4656|#073642|#083d4b|#00212b|#268bd2|#2aa198|#eee8d5|#93a1a1|1|/usr/share/wallpapers/flatos/ocean-wave.svg
solar-light|Solarized Light|#fdf6e3|#eee8d5|#d3cbb7|#eee8d5|#e4decb|#fdf6e3|#268bd2|#2aa198|#586e75|#839496|0|none
ocean-teal|Ocean Teal Abyss|#041b24|#062834|#0c3c4c|#062834|#093240|#03161d|#0d9488|#2dd4bf|#ecfeff|#67e8f9|1|/usr/share/wallpapers/flatos/ocean-wave.svg
manjaro-breath|Breath Slate Jade|#212529|#1a1d21|#2c3237|#1a1d21|#252a2f|#15181b|#16a085|#1abc9c|#ecf0f1|#95a5a6|1|/usr/share/wallpapers/flatos/ocean-wave.svg
arctic-cyan|Arctic Cyan Deep|#071d26|#0a2936|#124054|#0b2c3a|#0e3545|#05161d|#0284c7|#38bdf8|#e0f2fe|#7dd3fc|1|/usr/share/wallpapers/flatos/ocean-wave.svg
lagoon-deep|Deep Lagoon Turquoise|#052224|#083033|#104a4f|#082e31|#0c3e42|#04191a|#0891b2|#22d3ee|#cffafe|#67e8f9|1|/usr/share/wallpapers/flatos/ocean-wave.svg
glacier-dark|Glacier Ice Night|#121d24|#192730|#263b48|#17242c|#20313c|#0e171d|#0ea5e9|#7dd3fc|#f0f9ff|#94b8cc|1|/usr/share/wallpapers/flatos/nord-peaks.svg
iceberg-dark|Iceberg Indigo Teal|#161821|#1e2132|#2b314a|#1e2132|#252a40|#12141c|#84a0c6|#89b8c2|#c6c8d1|#6b7089|1|/usr/share/wallpapers/flatos/nord-peaks.svg
tidewater|Tidewater Blue Green|#0a1f26|#0f2b34|#184352|#0f2b34|#143742|#08191f|#14b8a6|#5eead4|#f0fdfa|#99f6e4|1|/usr/share/wallpapers/flatos/ocean-wave.svg
aqua-carbon|Aqua Carbon Steel|#111619|#182024|#243036|#182024|#1e282d|#0d1214|#06b6d4|#67e8f9|#ecfeff|#8ea6b0|1|/usr/share/wallpapers/flatos/ocean-wave.svg
matrix|Matrix Pitch Green|#020804|#051109|#0b2413|#040d07|#081a0e|#030b05|#16a34a|#4ade80|#dcfce7|#86efac|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
graphite|Graphite Emerald|#18181b|#1c1c20|#27272a|#18181b|#222226|#141417|#10b981|#34d399|#fafafa|#a1a1aa|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
everforest|Everforest Moss Sage|#2d353b|#232a2e|#3d484d|#232a2e|#343f44|#1e2326|#a7c080|#83c092|#d3c6aa|#859289|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
monokai|Monokai Charcoal Lime|#2d2a2e|#221f22|#403e41|#221f22|#353336|#1c191c|#a9dc76|#ffd866|#fcfcfa|#939293|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
mint-dark|Mint-Y Charcoal Leaf|#2b2b2b|#222222|#383838|#222222|#303030|#1b1b1b|#699f3f|#8bb158|#e6e6e6|#a0a0a0|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
jade-forest|Jade Forest Pine|#062018|#092b20|#104231|#092b20|#0c3628|#041610|#059669|#34d399|#ecfdf5|#6ee7b7|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
emerald-slate|Emerald Slate Circuit|#0a1a16|#0f2620|#193d34|#0f2620|#14322a|#081512|#22c55e|#4ade80|#f0fdf4|#86efac|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
pine-moss|Pine Woodland|#111c15|#17261d|#233b2d|#17261d|#1d3025|#0d1610|#15803d|#86efac|#f0fdf4|#9abca7|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
cyber-lime|Cyber Lime Circuit|#0b1409|#111d0d|#1d3316|#111d0d|#172912|#080f07|#65a30d|#a3e635|#f7fee7|#bef264|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
olive-drab|Olive Tactical|#1a1c14|#23261b|#353a28|#23261b|#2c3022|#151710|#84cc16|#bef264|#f7fee7|#b8bfa3|1|/usr/share/wallpapers/flatos/emerald-circuit.svg
gaming-dark|Gaming Crimson Teal|#06060b|#0a0a12|#181826|#0c0c14|#12121d|#08080e|#e11d48|#14b8a6|#ffffff|#a5b4fc|1|/usr/share/wallpapers/flatos/gaming-rgb.svg
crimson|Crimson ROG Red|#09090b|#111114|#271416|#121215|#1c1113|#0e0e11|#dc2626|#ef4444|#fef2f2|#fca5a5|1|/usr/share/wallpapers/flatos/crimson-rog.svg
crimson-noir|Crimson Velvet Ruby|#12060a|#1a090f|#2e101b|#1a090f|#250c15|#0d0407|#be123c|#fb7185|#ffe4e6|#fda4af|1|/usr/share/wallpapers/flatos/crimson-rog.svg
horizon|Horizon Coral Night|#1c1e26|#16161c|#2e303e|#16161c|#252732|#121218|#e95678|#fab795|#d5d8da|#6c6f93|1|/usr/share/wallpapers/flatos/crimson-rog.svg
scarlet-steel|Scarlet Steel|#141418|#1c1b22|#361c24|#1a1920|#291b22|#100f14|#ef4444|#f87171|#fef2f2|#b4a8b0|1|/usr/share/wallpapers/flatos/crimson-rog.svg
ruby-obsidian|Ruby Obsidian|#0e080a|#170c10|#30151e|#150a0e|#241017|#0a0507|#f43f5e|#fda4af|#fff1f2|#cca3ac|1|/usr/share/wallpapers/flatos/crimson-rog.svg
bloodstone|Bloodstone Dark|#150a0c|#1f0f12|#3b191f|#1c0d10|#2e1419|#100709|#b91c1c|#f87171|#fee2e2|#c99a9e|1|/usr/share/wallpapers/flatos/crimson-rog.svg
magma-core|Magma Volcanic|#140c0a|#1e120f|#381f18|#1c100d|#2c1813|#0f0907|#ea580c|#f97316|#fff7ed|#d6a79c|1|/usr/share/wallpapers/flatos/crimson-rog.svg
sunset-coral|Sunset Coral Dusk|#1e161d|#291d27|#422b3e|#241922|#362433|#171116|#f43f5e|#fb923c|#fff1f2|#d8b4c4|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
cherry-slate|Cherry Blossom Night|#18141c|#211b26|#38293d|#1f1924|#2d2233|#130f16|#ec4899|#f472b6|#fdf2f8|#c9b3c9|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
cyberpunk|Cyberpunk Neon Cyan|#120428|#190736|#2a0d54|#14062b|#210945|#130529|#c026d3|#22d3ee|#fdf4ff|#d8b4fe|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
synthwave|Synthwave 84 Grid|#1a0b2e|#241242|#3b1d63|#1e0d36|#2d1652|#180b2b|#f43f5e|#facc15|#fff1f2|#f9a8d4|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
dracula|Dracula Purple Pink|#282a36|#21222c|#44475a|#282a36|#313342|#1d1e26|#9333ea|#ff79c6|#f8f8f2|#9ca3af|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
palenight|Material Palenight|#292d3e|#1b1e2b|#3a3f58|#1b1e2b|#32374d|#161924|#c792ea|#82aaff|#bfc7d5|#676e95|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
indigo-dusk|Indigo Dusk Violet|#131126|#1a1736|#292454|#171530|#211d45|#0e0c1f|#6366f1|#a5b4fc|#eef2ff|#9da5d6|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
amethyst-void|Amethyst Void|#100a1c|#170f29|#291b47|#150d24|#21153a|#0b0714|#9333ea|#c084fc|#faf5ff|#b69ad6|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
vaporwave|Vaporwave Neon Mint|#1b102e|#24153d|#382161|#201336|#2e1b4f|#140b24|#06b6d4|#f472b6|#f0fdfa|#c4b5fd|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
orchid-night|Orchid Twilight|#191326|#221a33|#362952|#1f172e|#2c2142|#130e1c|#a855f7|#e879f9|#faf5ff|#c4b1d9|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
ultraviolet|Ultraviolet Pulse|#0f0721|#160b30|#271452|#130929|#1f1042|#0a0517|#7c3aed|#38bdf8|#f5f3ff|#a78bfa|1|/usr/share/wallpapers/flatos/gaming-rgb.svg
eclipse-purple|Eclipse Royal Violet|#14121f|#1c192b|#2e2947|#191626|#25213b|#0f0d17|#8b5cf6|#c4b5fd|#f5f3ff|#a6a0c4|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
kanagawa|Kanagawa Wave Gold|#1f1f28|#16161d|#2a2a37|#16161d|#252531|#121218|#7e9cd8|#dca561|#dcd7ba|#727169|1|/usr/share/wallpapers/flatos/ocean-wave.svg
ayu-dark|Ayu Dark Orange|#0b0e14|#0f131a|#1c222d|#0f131a|#161b24|#0a0d12|#ff8f40|#e6b450|#bfbdb6|#636a76|1|/usr/share/wallpapers/flatos/midnight-grid.svg
ayu-mirage|Ayu Mirage Apricot|#1f2430|#171b24|#2a3140|#171b24|#232936|#131720|#ffcc66|#73d0ff|#cbccc6|#707a8c|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
pop-dark|Pop Cosmic Charcoal|#2b2928|#1f1e1d|#3b3836|#1f1e1d|#33302e|#181716|#48b9c7|#faa41a|#f2f2f2|#a6a29e|1|/usr/share/wallpapers/flatos/gaming-rgb.svg
obsidian|Obsidian Mono Silver|#000000|#0a0a0a|#1f1f1f|#0a0a0a|#161616|#050505|#52525b|#a1a1aa|#fafafa|#a1a1aa|1|/usr/share/wallpapers/flatos/gaming-rgb.svg
zenburn|Zenburn Warm Matte|#3f3f3f|#333333|#4f4f4f|#383838|#454545|#2b2b2b|#8cd0d3|#f0dfaf|#dcdccc|#9f9f9f|1|/usr/share/wallpapers/flatos/nord-peaks.svg
doom-one|Doom One Blue|#282c34|#21242b|#383f4d|#23272e|#2e3440|#1b1e24|#51afef|#c678dd|#bbc2cf|#7b8291|1|/usr/share/wallpapers/flatos/tokyo-horizon.svg
andromeda|Andromeda Cyan Lime|#23262e|#1b1d24|#2f3440|#1e2028|#272b35|#15171c|#00e8c6|#ee5d43|#d5ced9|#746f77|1|/usr/share/wallpapers/flatos/gaming-rgb.svg
shades-purple|Shades of Purple|#2d2b55|#1e1e3f|#443c7a|#24224a|#363166|#181733|#a599e9|#fad000|#ffffff|#b3b0d9|1|/usr/share/wallpapers/flatos/synthwave-grid.svg
vesper-gold|Vesper Warm Gold|#101010|#181818|#292929|#141414|#212121|#0b0b0b|#d97706|#ffc799|#ffffff|#a0a0a0|1|/usr/share/wallpapers/flatos/midnight-grid.svg
pitch-black|Pitch Black OLED|#030304|#08080a|#18181c|#0a0a0d|#121216|#040406|#3b82f6|#60a5fa|#f8fafc|#94a3b8|1|/usr/share/wallpapers/flatos/gaming-rgb.svg
carbon-steel|Carbon Steel Blue|#16191d|#1d2127|#2b313a|#1a1e24|#232830|#111418|#38bdf8|#7dd3fc|#f1f5f9|#94a3b8|1|/usr/share/wallpapers/flatos/nord-peaks.svg
ash-slate|Ash Slate Neutral|#1c1d21|#24262b|#353840|#202227|#2c2f36|#16181c|#64748b|#cbd5e1|#f8fafc|#9ca3af|1|/usr/share/wallpapers/flatos/nord-peaks.svg
gunmetal|Gunmetal Amber|#17191c|#1f2226|#30353b|#1d2024|#272b30|#121417|#f59e0b|#fbbf24|#f9fafb|#9ca3af|1|/usr/share/wallpapers/flatos/midnight-grid.svg
graphite-blue|Graphite Cobalt|#14171f|#1b1f29|#293040|#181c26|#222836|#10131a|#2563eb|#93c5fd|#f8fafc|#9ca3af|1|/usr/share/wallpapers/flatos/midnight-grid.svg
titanium|Titanium Silver|#1f2124|#282b2f|#3b4046|#25282c|#31353b|#181a1d|#0ea5e9|#e2e8f0|#ffffff|#a1a1aa|1|/usr/share/wallpapers/flatos/nord-peaks.svg
pewter-dark|Pewter Mint|#1b1e1f|#232729|#343a3d|#202426|#2b3033|#15181a|#2dd4bf|#99f6e4|#f0fdfa|#9ca3af|1|/usr/share/wallpapers/flatos/ocean-wave.svg
silver-night|Silver Night Mono|#121316|#191b1f|#282b33|#17191d|#21242b|#0e1012|#71717a|#d4d4d8|#fafafa|#a1a1aa|1|/usr/share/wallpapers/flatos/nord-peaks.svg
charcoal-gold|Charcoal Gold Foil|#161513|#1f1d1a|#332f29|#1c1a17|#292621|#11100e|#ca8a04|#fde047|#fefce8|#b5afa2|1|/usr/share/wallpapers/flatos/midnight-grid.svg
smoke-teal|Smoke Teal Matte|#171d1e|#1f2729|#2e3b3e|#1d2426|#263134|#121718|#0d9488|#5eead4|#ecfeff|#94a3b8|1|/usr/share/wallpapers/flatos/ocean-wave.svg
flat-light|FlatOS Daylight Blue|#dbeafe|#f8fafc|#e2e8f0|#f1f5f9|#e8eef5|#f1f5f9|#2563eb|#3b82f6|#0f172a|#475569|0|none
paper-white|Paper White Crisp|#f1f5f9|#ffffff|#e2e8f0|#f8fafc|#e2e8f0|#f1f5f9|#4f46e5|#6366f1|#0f172a|#475569|0|none
nord-snow|Nord Snow Frost|#eceff4|#e5e9f0|#d8dee9|#e5e9f0|#dfe5ee|#eceff4|#5e81ac|#81a1c1|#2e3440|#4c566a|0|none
github-light|GitHub Clean Light|#f6f8fa|#ffffff|#e5e7eb|#f3f4f6|#eaeef2|#f6f8fa|#0969da|#218bff|#1f2328|#59636e|0|none
frost-ice|Arctic Ice Light|#e0f2fe|#f0f9ff|#bae6fd|#e0f2fe|#d2ebfc|#f0f9ff|#0284c7|#38bdf8|#0c4a6e|#475569|0|none
lavender-mist|Lavender Mist Light|#f3e8ff|#faf5ff|#e9d5ff|#f3e8ff|#efe1ff|#faf5ff|#7e22ce|#a855f7|#3b0764|#6b21a8|0|none
mint-cream|Mint Cream Light|#ecfdf5|#f7fee7|#d1fae5|#ecfdf5|#dcfce7|#f0fdf4|#059669|#10b981|#064e3b|#3f6257|0|none
peach-linen|Peach Linen Light|#fff7ed|#ffffff|#fed7aa|#ffedd5|#ffedd5|#fff7ed|#ea580c|#f97316|#431407|#7c2d12|0|none
sky-daylight|Sky Daylight Cyan|#ecfeff|#f8fafc|#cffafe|#e0f2fe|#e0f7fa|#f0f9ff|#0891b2|#06b6d4|#164e63|#475569|0|none
sandstone-light|Sandstone Warm Light|#f5f5f4|#fafaf9|#e7e5e4|#f5f5f4|#eceae8|#fafaf9|#b45309|#d97706|#292524|#57534e|0|none'

rgb_to_hex() {
    awk -v s="$1" 'BEGIN{
        if (s ~ /^#[0-9a-fA-F]{6}$/) { print s; exit }
        gsub(/^rgba?\(|\)$/,"",s);
        n=split(s,a,",");
        if (n>=3) printf "#%02x%02x%02x\n", int(a[1]), int(a[2]), int(a[3]);
        else print "#2563eb";
    }'
}

resolve_palette() {
    local tid="$1"
    if [ "$tid" = "custom" ]; then
        BG_DESK="$CUST_BG"; PANEL_BG="$CUST_PANEL"; WIN_FOC="$CUST_WIN"; WIN_UNF="$CUST_UNF"
        TASK_BG="$CUST_WIN"; TASK_MIN="$CUST_UNF"
        ACCENT="$CUST_ACC"; ACCENT_BD="$CUST_BD"; TXT_MAIN="$CUST_TXT"; TXT_DIM="$CUST_DIM"; GTK_DARK="$CUST_GTK_DARK"
        return 0
    fi
    row=$(printf '%s\n' "$THEMES_DB" | awk -F'|' -v id="$tid" '$1==id{print; exit}')
    if [ -z "$row" ]; then
        THEME_ID="midnight"
        row=$(printf '%s\n' "$THEMES_DB" | awk -F'|' '$1=="midnight"{print; exit}')
    fi
    BG_DESK=$(printf '%s' "$row" | cut -d'|' -f3)
    PANEL_BG=$(printf '%s' "$row" | cut -d'|' -f4)
    WIN_FOC=$(printf '%s' "$row" | cut -d'|' -f5)
    WIN_UNF=$(printf '%s' "$row" | cut -d'|' -f6)
    TASK_BG=$(printf '%s' "$row" | cut -d'|' -f7)
    TASK_MIN=$(printf '%s' "$row" | cut -d'|' -f8)
    ACCENT=$(printf '%s' "$row" | cut -d'|' -f9)
    ACCENT_BD=$(printf '%s' "$row" | cut -d'|' -f10)
    TXT_MAIN=$(printf '%s' "$row" | cut -d'|' -f11)
    TXT_DIM=$(printf '%s' "$row" | cut -d'|' -f12)
    GTK_DARK=$(printf '%s' "$row" | cut -d'|' -f13)
}

set_fb_key() {
    k="$1"; v="$2"; f="$HOME/.fluxbox/init"
    [ -f "$f" ] || touch "$f"
    if grep -q "^${k}:" "$f" 2>/dev/null; then
        sed -i "s|^${k}:.*|${k}:\t${v}|" "$f" 2>/dev/null || true
    else
        printf '%s:\t%s\n' "$k" "$v" >> "$f"
    fi
}

apply_theme() {
    local skip_wall="${1:-0}"
    resolve_palette "$THEME_ID"
    [ "$PANEL_POS" = "top" ] || PANEL_POS="bottom"
    case "$PANEL_HEIGHT" in
        38|42|48) ;;
        *) PANEL_HEIGHT=42 ;;
    esac

    if [ "$GTK_DARK" = "0" ]; then
        BTN_TXT="#0f172a"
        PIC_COL="#0f172a"
        C_CAP="#be123c"
        C_BRI="#b45309"
        C_VOL="#0369a1"
        C_BT="#1d4ed8"
    else
        BTN_TXT="#ffffff"
        PIC_COL="#ffffff"
        C_CAP="#fda4af"
        C_BRI="#fde047"
        C_VOL="#38bdf8"
        C_BT="#93c5fd"
    fi

    cat <<FBSTYLE > "$HOME/.fluxbox/styles/FlatOS"
*.font:                         DejaVu Sans-10
menu.title.font:                DejaVu Sans-10:bold
toolbar.font:                   DejaVu Sans-9:bold

toolbar.bevelWidth:             1
toolbar.borderWidth:            1
toolbar.borderColor:            $ACCENT_BD
toolbar:                        flat solid
toolbar.color:                  $PANEL_BG

window.title.height:            26
window.bevelWidth:              1
window.borderWidth:             1
window.borderColor:             $ACCENT_BD
window.handleWidth:             3
window.justify:                 left
window.roundCorners:
window.frame.focusColor:        $WIN_FOC
window.frame.unfocusColor:      $WIN_UNF
window.grip.focus:              flat solid
window.grip.focus.color:        $ACCENT
window.grip.unfocus:            flat solid
window.grip.unfocus.color:      $WIN_UNF
window.title.focus:             flat solid
window.title.focus.color:       $WIN_FOC
window.title.unfocus:           flat solid
window.title.unfocus.color:     $WIN_UNF
window.label.focus:             flat solid
window.label.focus.color:       $WIN_FOC
window.label.focus.textColor:   $TXT_MAIN
window.label.unfocus:           flat solid
window.label.unfocus.color:     $WIN_UNF
window.label.unfocus.textColor: $TXT_DIM
window.button.focus:            flat solid
window.button.focus.color:      $ACCENT
window.button.focus.picColor:   $PIC_COL
window.button.unfocus:          flat solid
window.button.unfocus.color:    $WIN_FOC
window.button.unfocus.picColor: $TXT_DIM
window.button.pressed:          flat solid
window.button.pressed.color:    $ACCENT_BD

menu.borderWidth:               1
menu.borderColor:               $ACCENT_BD
menu.bevelWidth:                1
menu.title:                     flat solid
menu.title.color:               $WIN_FOC
menu.title.textColor:           $TXT_MAIN
menu.frame:                     flat solid
menu.frame.color:               $PANEL_BG
menu.frame.textColor:           $TXT_MAIN
menu.hilite:                    flat solid
menu.hilite.color:              $ACCENT
menu.hilite.textColor:          $BTN_TXT
menu.itemHeight:                28
FBSTYLE

    STRUT_PX=$((PANEL_HEIGHT + 4))
    if [ "$PANEL_POS" = "top" ]; then
        set_fb_key "session.screen0.struts" "0 0 ${STRUT_PX} 0"
    else
        set_fb_key "session.screen0.struts" "0 0 0 ${STRUT_PX}"
    fi
    set_fb_key "session.screen0.toolbar.visible" "false"
    set_fb_key "session.screen0.rootCommand" "xsetroot -solid \"${BG_DESK}\" -cursor_name left_ptr"
    set_fb_key "session.screen0.windowPlacement" "RowSmartPlacement"
    set_fb_key "session.screen0.rowPlacementDirection" "LeftToRight"
    set_fb_key "session.screen0.colPlacementDirection" "TopToBottom"
    set_fb_key "session.screen0.fullMaximization" "false"
    set_fb_key "session.screen0.maxOverSlit" "false"
    set_fb_key "session.screen0.maxDisableMove" "false"
    set_fb_key "session.screen0.maxDisableResize" "false"
    set_fb_key "session.screen0.maxIgnoreIncrement" "true"
    set_fb_key "session.screen0.focusNewWindows" "true"
    set_fb_key "session.screen0.clickRaises" "true"
    set_fb_key "session.screen0.tabFocusModel" "ClickToTabFocus"
    set_fb_key "session.screen0.edgeSnapThreshold" "12"
    set_fb_key "session.screen0.opaqueMove" "true"
    set_fb_key "session.screen0.opaqueResize" "false"

    case "$PANEL_HEIGHT" in
        38) L_ICON=22; S_ICON=18 ;;
        48) L_ICON=28; S_ICON=22 ;;
        *)  L_ICON=24; S_ICON=20 ;;
    esac

    [ "$CLOCK_24H" = "0" ] && TFMT="%I:%M %p" || TFMT="%H:%M"
    L_CUR=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    if [ -f /usr/local/lib/flatos-i18n.sh ]; then
        . /usr/local/lib/flatos-i18n.sh
        T_BTN=$(flatos_tr "$L_CUR" t_btn)
    else
        T_BTN="Applications Menu"
    fi
    if [ "$L_CUR" = "es" ]; then
        T_CAP="Captura y Grabador"
        T_BRI="Brillo de Pantalla"
        T_VOL="Volumen"
        T_BT="Bluetooth"
        T_WIFI="WiFi y Red"
        T_BAT="Bateria"
    else
        T_CAP="Screenshot & Recorder"
        T_BRI="Screen Brightness"
        T_VOL="Volume"
        T_BT="Bluetooth"
        T_WIFI="WiFi & Network"
        T_BAT="Battery"
    fi

    IS_INSTALLED=0
    if grep -qE '(^|[[:space:]])(flatos_frugal=|flatos_root=)' /proc/cmdline 2>/dev/null \
        || [ -f /etc/flatos-root-uuid ] \
        || [ -f /mnt/flatos-disk/flatos/.frugal-uuid ]; then
        IS_INSTALLED=1
    fi
    INST_LAUNCHER=""
    [ "$IS_INSTALLED" -eq 0 ] && INST_LAUNCHER="launcher_item_app = /usr/share/applications/flatos-installer.desktop"

    cat <<TINT_EOF > "$HOME/.config/tint2/tint2rc"
rounded = 0
border_width = 1
background_color = $PANEL_BG 98
border_color = $ACCENT_BD 100

rounded = 4
border_width = 1
background_color = $ACCENT 100
border_color = $ACCENT_BD 100

rounded = 3
border_width = 1
background_color = $WIN_FOC 100
border_color = $ACCENT_BD 100

rounded = 3
border_width = 1
background_color = $TASK_BG 90
border_color = $WIN_FOC 85

rounded = 3
border_width = 1
background_color = $TASK_MIN 75
border_color = $WIN_UNF 70

panel_items = PLTEEEEEESC
panel_size = 100% $PANEL_HEIGHT
panel_margin = 0 0
panel_padding = 6 4 6
panel_background_id = 1
wm_menu = 1
panel_dock = 0
panel_position = $PANEL_POS center horizontal
panel_layer = top
panel_monitor = all
strut_policy = follow_size

button = new
button_text = FlatOS
button_tooltip = $T_BTN
button_font = DejaVu Sans Bold 9
button_font_color = $BTN_TXT 100
button_background_id = 2
button_padding = 12 4
button_lclick_command = sh -c 'fluxbox-remote RootMenu 2>/dev/null || xdotool key Super_L'
button_rclick_command = sh -c 'fluxbox-remote WorkspaceMenu 2>/dev/null || xdotool key Super_L'

launcher_padding = 4 2 5
launcher_background_id = 0
launcher_icon_size = $L_ICON
launcher_icon_theme = hicolor
launcher_tooltip = 1
launcher_item_app = /usr/share/applications/flatos-terminal.desktop
launcher_item_app = /usr/share/applications/flatos-files.desktop
launcher_item_app = /usr/share/applications/flatos-wifi.desktop
launcher_item_app = /usr/share/applications/flatos-bluetooth.desktop
launcher_item_app = /usr/share/applications/flatos-volume.desktop
launcher_item_app = /usr/share/applications/flatos-brightness.desktop
launcher_item_app = /usr/share/applications/flatos-capture.desktop
launcher_item_app = /usr/share/applications/flatos-appstore.desktop
launcher_item_app = /usr/share/applications/flatos-conky.desktop
launcher_item_app = /usr/share/applications/flatos-themes.desktop
launcher_item_app = /usr/share/applications/flatos-settings.desktop
launcher_item_app = /usr/share/applications/flatos-save.desktop
$INST_LAUNCHER

taskbar_mode = single_desktop
taskbar_always_show_all_desktop_tasks = 1
taskbar_hide_inactive_tasks = 0
taskbar_hide_different_monitor = 0
taskbar_hide_if_empty = 0
taskbar_distribute_size = 0
taskbar_padding = 4 2 4
task_icon = 1
task_text = 1
task_centered = 0
task_align = left
task_font = DejaVu Sans 9
task_font_color = $TXT_DIM 100
task_active_font_color = $TXT_MAIN 100
task_iconified_font_color = $TXT_DIM 80
task_background_id = 4
task_active_background_id = 3
task_iconified_background_id = 5
task_urgent_background_id = 2
task_padding = 8 3 6
task_maximum_size = 180 0
mouse_left = toggle_iconify
mouse_middle = close
mouse_right = maximize_restore

execp = new
execp_command = /usr/local/bin/flatos-capture --status
execp_interval = 2
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = $C_CAP 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = $T_CAP
execp_lclick_command = /usr/local/bin/flatos-capture --gui
execp_rclick_command = /usr/local/bin/flatos-capture --shot-full
execp_mclick_command = /usr/local/bin/flatos-capture --rec-toggle

execp = new
execp_command = /usr/local/bin/flatos-brightness --status
execp_interval = 5
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = $C_BRI 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = $T_BRI
execp_lclick_command = /usr/local/bin/flatos-brightness --gui
execp_uwheel_command = /usr/local/bin/flatos-brightness --up
execp_dwheel_command = /usr/local/bin/flatos-brightness --down

execp = new
execp_command = /usr/local/bin/flatos-volume --status
execp_interval = 2
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = $C_VOL 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = $T_VOL
execp_lclick_command = /usr/local/bin/flatos-volume --gui
execp_rclick_command = /usr/local/bin/flatos-volume --toggle
execp_uwheel_command = /usr/local/bin/flatos-volume --up
execp_dwheel_command = /usr/local/bin/flatos-volume --down

execp = new
execp_command = /usr/local/bin/flatos-bluetooth --status
execp_interval = 5
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = $C_BT 100
execp_background_id = 4
execp_padding = 7 3
execp_tooltip = $T_BT
execp_lclick_command = /usr/local/bin/flatos-bluetooth
execp_rclick_command = /usr/local/bin/flatos-bluetooth --toggle

execp = new
execp_command = /usr/local/bin/flatos-wifi-status
execp_interval = 4
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = $TXT_MAIN 100
execp_background_id = 4
execp_padding = 8 3
execp_tooltip = $T_WIFI
execp_lclick_command = /usr/local/bin/flatos-wifi

execp = new
execp_command = /usr/local/bin/flatos-bat-status
execp_interval = 15
execp_continuous = 0
execp_has_icon = 0
execp_font = DejaVu Sans Bold 9
execp_font_color = $TXT_MAIN 100
execp_padding = 6 2
execp_tooltip = $T_BAT
execp_lclick_command = /usr/local/bin/flatos-bat-info

systray_padding = 4 2 6
systray_icon_size = $S_ICON

time1_format = $TFMT
time1_font = DejaVu Sans Bold 10
clock_font_color = $TXT_MAIN 100
clock_padding = 8 2
clock_lclick_command = /usr/local/bin/flatos-settings --time
TINT_EOF

    cat <<GTK3_EOF > "$HOME/.config/gtk-3.0/settings.ini"
[Settings]
gtk-icon-theme-name=$ICON_THEME
gtk-fallback-icon-theme=hicolor
gtk-font-name=DejaVu Sans 10
gtk-application-prefer-dark-theme=$GTK_DARK
GTK3_EOF
    cat <<GTK2_EOF > "$HOME/.gtkrc-2.0"
gtk-icon-theme-name="$ICON_THEME"
gtk-font-name="DejaVu Sans 10"
GTK2_EOF

    cat <<CONF_EOF > "$CONF"
THEME_ID=$THEME_ID
ICON_THEME=$ICON_THEME
PANEL_HEIGHT=$PANEL_HEIGHT
PANEL_POS=$PANEL_POS
CLOCK_24H=$CLOCK_24H
TOUCHPAD_TAP=$TOUCHPAD_TAP
TOUCHPAD_NATURAL=$TOUCHPAD_NATURAL
WALLPAPER="$WALLPAPER"
WALL_MODE=$WALL_MODE
PANEL_BG=$PANEL_BG
ACCENT_BD=$ACCENT_BD
TXT_MAIN=$TXT_MAIN
TXT_DIM=$TXT_DIM
CUST_BG=$CUST_BG
CUST_PANEL=$CUST_PANEL
CUST_WIN=$CUST_WIN
CUST_UNF=$CUST_UNF
CUST_ACC=$CUST_ACC
CUST_BD=$CUST_BD
CUST_TXT=$CUST_TXT
CUST_DIM=$CUST_DIM
CUST_GTK_DARK=$CUST_GTK_DARK
CONF_EOF

    if [ -n "$DISPLAY" ]; then
        if [ "$skip_wall" != "1" ]; then
            xsetroot -solid "$BG_DESK" -cursor_name left_ptr >/dev/null 2>&1 || true
            if [ "$WALLPAPER" != "none" ] && [ -f "$WALLPAPER" ]; then
                if command -v feh >/dev/null 2>&1; then
                    case "$WALL_MODE" in
                        fill)   feh --no-fehbg --bg-fill "$WALLPAPER" 2>/dev/null || true ;;
                        center) feh --no-fehbg --bg-center "$WALLPAPER" 2>/dev/null || true ;;
                        tile)   feh --no-fehbg --bg-tile "$WALLPAPER" 2>/dev/null || true ;;
                        *)      feh --no-fehbg --bg-scale "$WALLPAPER" 2>/dev/null || true ;;
                    esac
                elif command -v pcmanfm >/dev/null 2>&1; then
                    pcmanfm --set-wallpaper="$WALLPAPER" --wallpaper-mode=stretch 2>/dev/null || true
                fi
            fi
        fi
        if command -v fluxbox-remote >/dev/null 2>&1 && pgrep -x fluxbox >/dev/null 2>&1; then
            fluxbox-remote Reconfig >/dev/null 2>&1 || killall -USR1 fluxbox 2>/dev/null || true
        elif pgrep -x fluxbox >/dev/null 2>&1; then
            killall -USR1 fluxbox 2>/dev/null || true
        fi
    fi
}

restart_tint2() {
    pkill -x tint2 2>/dev/null || true
    w=0
    while pgrep -x tint2 >/dev/null 2>&1 && [ "$w" -lt 15 ]; do
        sleep 0.1
        w=$((w + 1))
    done
    pkill -9 -x tint2 2>/dev/null || true
    (nohup tint2 >/tmp/tint2-${USER:-flatos}.log 2>&1 &)
}

manual_color_studio() {
    while true; do
        L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
        if [ "$L" = "es" ]; then
            c_act=$(zenity --list --title="Editor de Colores" \
                --text="Edita cada color o escribe codigos HEX (#RRGGBB):" \
                --column="ID" --column="Elemento" --column="Color Actual" \
                "bg"    "1. Fondo del Escritorio" "$CUST_BG" \
                "panel" "2. Fondo de Barra y Menu" "$CUST_PANEL" \
                "win"   "3. Barra de Titulo Activa" "$CUST_WIN" \
                "unf"   "4. Barra de Titulo Inactiva" "$CUST_UNF" \
                "acc"   "5. Color de Acento" "$CUST_ACC" \
                "bd"    "6. Bordes" "$CUST_BD" \
                "txt"   "7. Texto Principal" "$CUST_TXT" \
                "dim"   "8. Texto Secundario" "$CUST_DIM" \
                "gtk"   "9. Modo GTK (1=Oscuro, 0=Claro)" "$CUST_GTK_DARK" \
                "hex"   "Escribir Codigos HEX" "Formulario directo #RRGGBB" \
                "base"  "Cargar Tema Actual como Base" "Desde: $THEME_ID" \
                --print-column=1 --hide-column=1 --width=540 --height=430 2>/dev/null) || return 0
        else
            c_act=$(zenity --list --title="Color Studio" \
                --text="Edit individual colors or type HEX (#RRGGBB):" \
                --column="ID" --column="Element" --column="Current Color" \
                "bg"    "1. Desktop Background" "$CUST_BG" \
                "panel" "2. Panel & Menu Background" "$CUST_PANEL" \
                "win"   "3. Active Window Titlebar" "$CUST_WIN" \
                "unf"   "4. Inactive Window Titlebar" "$CUST_UNF" \
                "acc"   "5. Accent / Buttons" "$CUST_ACC" \
                "bd"    "6. Window & Menu Borders" "$CUST_BD" \
                "txt"   "7. Main Text Color" "$CUST_TXT" \
                "dim"   "8. Secondary Text" "$CUST_DIM" \
                "gtk"   "9. GTK Mode (1=Dark, 0=Light)" "$CUST_GTK_DARK" \
                "hex"   "Type All HEX Codes" "Direct #RRGGBB editor" \
                "base"  "Copy Current Preset Colors" "From: $THEME_ID" \
                --print-column=1 --hide-column=1 --width=540 --height=430 2>/dev/null) || return 0
        fi
        case "$c_act" in
            bg)    v=$(zenity --color-selection --title="Desktop BG" --color="$CUST_BG" 2>/dev/null) && CUST_BG=$(rgb_to_hex "$v") ;;
            panel) v=$(zenity --color-selection --title="Panel BG" --color="$CUST_PANEL" 2>/dev/null) && CUST_PANEL=$(rgb_to_hex "$v") ;;
            win)   v=$(zenity --color-selection --title="Active Titlebar" --color="$CUST_WIN" 2>/dev/null) && CUST_WIN=$(rgb_to_hex "$v") ;;
            unf)   v=$(zenity --color-selection --title="Inactive Titlebar" --color="$CUST_UNF" 2>/dev/null) && CUST_UNF=$(rgb_to_hex "$v") ;;
            acc)   v=$(zenity --color-selection --title="Accent" --color="$CUST_ACC" 2>/dev/null) && CUST_ACC=$(rgb_to_hex "$v") ;;
            bd)    v=$(zenity --color-selection --title="Borders" --color="$CUST_BD" 2>/dev/null) && CUST_BD=$(rgb_to_hex "$v") ;;
            txt)   v=$(zenity --color-selection --title="Main Text" --color="$CUST_TXT" 2>/dev/null) && CUST_TXT=$(rgb_to_hex "$v") ;;
            dim)   v=$(zenity --color-selection --title="Dim Text" --color="$CUST_DIM" 2>/dev/null) && CUST_DIM=$(rgb_to_hex "$v") ;;
            gtk)   [ "$CUST_GTK_DARK" = "1" ] && CUST_GTK_DARK=0 || CUST_GTK_DARK=1 ;;
            base)
                resolve_palette "$THEME_ID"
                CUST_BG="$BG_DESK"; CUST_PANEL="$PANEL_BG"; CUST_WIN="$WIN_FOC"; CUST_UNF="$WIN_UNF"
                CUST_ACC="$ACCENT"; CUST_BD="$ACCENT_BD"; CUST_TXT="$TXT_MAIN"; CUST_DIM="$TXT_DIM"; CUST_GTK_DARK="$GTK_DARK"
                ;;
            hex)
                hf=$(zenity --forms --title="HEX Color Editor" \
                    --text="Current: BG=$CUST_BG | Panel=$CUST_PANEL | Win=$CUST_WIN | Accent=$CUST_ACC | Border=$CUST_BD | Text=$CUST_TXT" \
                    --add-entry="Desktop BG ($CUST_BG)" \
                    --add-entry="Panel BG ($CUST_PANEL)" \
                    --add-entry="Active Window ($CUST_WIN)" \
                    --add-entry="Accent ($CUST_ACC)" \
                    --add-entry="Border ($CUST_BD)" \
                    --add-entry="Main Text ($CUST_TXT)" 2>/dev/null) || continue
                h1=$(printf '%s' "$hf" | cut -d'|' -f1); [ -n "$h1" ] && CUST_BG=$(rgb_to_hex "$h1")
                h2=$(printf '%s' "$hf" | cut -d'|' -f2); [ -n "$h2" ] && CUST_PANEL=$(rgb_to_hex "$h2")
                h3=$(printf '%s' "$hf" | cut -d'|' -f3); [ -n "$h3" ] && CUST_WIN=$(rgb_to_hex "$h3")
                h4=$(printf '%s' "$hf" | cut -d'|' -f4); [ -n "$h4" ] && CUST_ACC=$(rgb_to_hex "$h4")
                h5=$(printf '%s' "$hf" | cut -d'|' -f5); [ -n "$h5" ] && CUST_BD=$(rgb_to_hex "$h5")
                h6=$(printf '%s' "$hf" | cut -d'|' -f6); [ -n "$h6" ] && CUST_TXT=$(rgb_to_hex "$h6")
                ;;
        esac
        THEME_ID="custom"
        apply_theme
        restart_tint2
        /usr/local/bin/flatos-conky-apply --refresh >/dev/null 2>&1 || true
    done
}

if [ "$1" = "--apply" ]; then
    [ "$2" = "--no-wall" ] && apply_theme 1 || apply_theme 0
    exit 0
fi
[ "$1" = "--colors" ] && { manual_color_studio; exit 0; }

while true; do
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    if [ "$L" = "es" ]; then
        choice=$(zenity --list --title="Temas y Apariencia" \
            --text="Tema: <b>$THEME_ID</b> | Barra: ${PANEL_POS} (${PANEL_HEIGHT}px) | Fondo: $(basename "$WALLPAPER")" \
            --column="ID" --column="Opcion" --column="Detalle" \
            "presets" "Temas Predefinidos (100)" "100 paletas unicas oscuras y claras" \
            "panel"   "Orientacion de Barra (Arriba / Abajo)" "Colocar barra arriba o abajo (actual: ${PANEL_POS})" \
            "size"    "Altura de Barra" "38px, 42px o 48px" \
            "colors"  "Editor Manual de Colores" "Personalizar cada color manualmente" \
            "wall"    "Fondo de Pantalla" "Elegir SVG integrado o imagen propia" \
            "icons"   "Tema de Iconos" "Seleccionar tema de iconos GTK" \
            --print-column=1 --hide-column=1 --width=620 --height=360 2>/dev/null) || exit 0
    else
        choice=$(zenity --list --title="Themes & Appearance" \
            --text="Theme: <b>$THEME_ID</b> | Panel: ${PANEL_POS} (${PANEL_HEIGHT}px) | Wallpaper: $(basename "$WALLPAPER")" \
            --column="ID" --column="Option" --column="Detail" \
            "presets" "Theme Presets (100)" "100 unique dark and light palettes" \
            "panel"   "Panel Orientation (Top / Bottom)" "Place taskbar at top or bottom edge (current: ${PANEL_POS})" \
            "size"    "Panel Height" "38px, 42px or 48px" \
            "colors"  "Manual Color Studio" "Customize individual theme colors" \
            "wall"    "Wallpaper" "Built-in SVG or custom image" \
            "icons"   "Icon Theme" "Select installed GTK icon theme" \
            --print-column=1 --hide-column=1 --width=620 --height=360 2>/dev/null) || exit 0
    fi

    case "$choice" in
        presets)
            OLD_IFS="$IFS"
            NL='
'
            set -- --list --radiolist --print-column=2 --title="Themes (100)" \
                --column="Sel" --column="ID" --column="Style" --width=540 --height=540
            IFS="$NL"
            for r in $THEMES_DB; do
                [ -z "$r" ] && continue
                tid=$(printf '%s' "$r" | cut -d'|' -f1)
                tname=$(printf '%s' "$r" | cut -d'|' -f2)
                sel=FALSE; [ "$tid" = "$THEME_ID" ] && sel=TRUE
                set -- "$@" "$sel" "$tid" "$tname"
            done
            IFS="$OLD_IFS"
            new_t=$(zenity "$@" 2>/dev/null) || continue
            if [ -n "$new_t" ]; then
                THEME_ID="$new_t"
                tw=$(printf '%s\n' "$THEMES_DB" | awk -F'|' -v id="$new_t" '$1==id{print $14; exit}')
                [ -n "$tw" ] && WALLPAPER="$tw"
            fi ;;
        panel)
            b_top=FALSE; b_bot=FALSE
            [ "$PANEL_POS" = "top" ] && b_top=TRUE || b_bot=TRUE
            np=$(zenity --list --radiolist --print-column=2 --title="Panel Orientation" \
                --column="Sel" --column="ID" --column="Position" \
                "$b_top" "top"    "Top" \
                "$b_bot" "bottom" "Bottom" --width=320 --height=200 2>/dev/null) || continue
            case "$np" in
                top|bottom) PANEL_POS="$np" ;;
            esac ;;
        colors)
            manual_color_studio
            continue ;;
        wall)
            w_act=$(zenity --list --title="Wallpaper" --column="Option" \
                "Midnight Grid (SVG)" \
                "Tokyo Horizon (SVG)" \
                "Ocean Wave (SVG)" \
                "Neon Lines (SVG)" \
                "Emerald Circuit (SVG)" \
                "Nord Peaks (SVG)" \
                "Synthwave Sunset (SVG)" \
                "Crimson Geometric (SVG)" \
                "Pick Image (PNG/JPG/SVG)" \
                "Solid Color Only" \
                "Fit Mode (scale/fill/center/tile)" \
                --width=420 --height=390 2>/dev/null) || continue
            case "$w_act" in
                "Midnight Grid"*)     WALLPAPER="/usr/share/wallpapers/flatos/midnight-grid.svg" ;;
                "Tokyo Horizon"*)     WALLPAPER="/usr/share/wallpapers/flatos/tokyo-horizon.svg" ;;
                "Ocean Wave"*)        WALLPAPER="/usr/share/wallpapers/flatos/ocean-wave.svg" ;;
                "Neon Lines"*)        WALLPAPER="/usr/share/wallpapers/flatos/gaming-rgb.svg" ;;
                "Emerald Circuit"*)   WALLPAPER="/usr/share/wallpapers/flatos/emerald-circuit.svg" ;;
                "Nord Peaks"*)        WALLPAPER="/usr/share/wallpapers/flatos/nord-peaks.svg" ;;
                "Synthwave Sunset"*)  WALLPAPER="/usr/share/wallpapers/flatos/synthwave-grid.svg" ;;
                "Crimson Geometric"*) WALLPAPER="/usr/share/wallpapers/flatos/crimson-rog.svg" ;;
                "Solid Color"*)       WALLPAPER="none" ;;
                "Pick Image"*)
                    img_f=$(zenity --file-selection --title="Pick Wallpaper" \
                        --file-filter="Images | *.png *.jpg *.jpeg *.svg *.webp *.bmp" 2>/dev/null) || continue
                    [ -f "$img_f" ] && WALLPAPER="$img_f" ;;
                "Fit Mode"*)
                    wm=$(zenity --list --radiolist --print-column=2 --title="Wallpaper Mode" \
                        --column="Sel" --column="Mode" --column="Desc" \
                        TRUE "scale" "Scale" FALSE "fill" "Fill" FALSE "center" "Center" FALSE "tile" "Tile" --width=360 --height=240 2>/dev/null) || continue
                    [ -n "$wm" ] && WALL_MODE="$wm" ;;
            esac ;;
        icons)
            set -- --list --title="Icon Theme" --column="Theme" --width=320 --height=240
            for idir in /usr/share/icons/*; do
                [ -d "$idir" ] || continue
                iname=$(basename "$idir")
                [ "$iname" = "default" ] && continue
                set -- "$@" "$iname"
            done
            new_i=$(zenity "$@" 2>/dev/null) || continue
            [ -n "$new_i" ] && ICON_THEME="$new_i" ;;
        size)
            new_h=$(zenity --list --radiolist --title="Panel Height" --column="Sel" --column="px" \
                FALSE "38" FALSE "42" FALSE "48" --width=300 --height=220 2>/dev/null) || continue
            [ -n "$new_h" ] && PANEL_HEIGHT="$new_h" ;;
    esac

    apply_theme
    restart_tint2
    /usr/local/bin/flatos-conky-apply --refresh >/dev/null 2>&1 || true
done
THM_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-themes"

    sudo rm -f "$rootfs/usr/local/bin/flatos-gpu-demo" "$rootfs/usr/local/bin/flatos-3d-demo" 2>/dev/null || true

    # --- Variables de entorno globales GTK3/4 + 3D + AppImage/FUSE ---
    sudo tee "$rootfs/etc/profile.d/flatos.sh" >/dev/null <<'PROF_EOF'
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export TMPDIR=/tmp
export GDK_BACKEND=x11
export QT_QPA_PLATFORM=xcb
export QTWEBENGINE_DISABLE_SANDBOX=1
export XDG_DATA_DIRS="${HOME:-/root}/.local/share:/usr/local/share:/usr/share"
export LD_LIBRARY_PATH="/usr/local/lib:/usr/lib:/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
PROF_EOF

    # --- Configuracion ZRAM (100% por defecto con GUI configurable + systemd) ---
    sudo tee "$rootfs/usr/local/bin/flatos-zram-start" >/dev/null <<'ZRAM_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
case "${1:-start}" in
    start)
        modprobe -q zram 2>/dev/null || true
        if [ -e /sys/block/zram0 ]; then
            mem_kb=$(awk '/MemTotal:/ {print $2}' /proc/meminfo)
            zram_bytes=$(( mem_kb * 1024 ))
            echo zstd > /sys/block/zram0/comp_algorithm 2>/dev/null || echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null || true
            echo "$zram_bytes" > /sys/block/zram0/disksize
            mkswap /dev/zram0 >/dev/null 2>&1
            swapon -p 100 /dev/zram0
        fi
        ;;
    stop)
        swapoff /dev/zram0 2>/dev/null || true
        echo 1 > /sys/block/zram0/reset 2>/dev/null || true
        ;;
esac
ZRAM_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-zram-start"

    # --- Script GUI ZRAM Configurator (/usr/local/bin/flatos-zram-gui) ---
    sudo tee "$rootfs/usr/local/bin/flatos-zram-gui" >/dev/null <<'ZRAMGUI_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    exec sudo -E "$0" "$@"
fi

USE_GUI=0
if [ -n "$DISPLAY" ] && command -v zenity >/dev/null 2>&1; then
    USE_GUI=1
elif [ ! -t 0 ] && [ -n "$DISPLAY" ] && command -v xterm >/dev/null 2>&1; then
    exec xterm -geometry 80x22+60+50 -bg '#0f131a' -fg '#f1f5f9' -title 'FlatOS ZRAM' -e "$0" "$@"
fi

while true; do
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    curr_size=$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)
    curr_mb=$(( curr_size / 1024 / 1024 ))
    algo=$(cat /sys/block/zram0/comp_algorithm 2>/dev/null | grep -o '\[.*\]' | tr -d '[]' || echo "zstd")

    if [ "$USE_GUI" -eq 1 ]; then
        if [ "$L" = "es" ]; then
            choice=$(zenity --list --radiolist --print-column=2 --title="FlatOS ZRAM" \
                --text="Actual: ${curr_mb} MB (${algo})\nSelecciona el porcentaje de ZRAM:" \
                --column="Sel" --column="Modo" --column="Descripcion" \
                FALSE "50"  "50% de la RAM fisica" \
                TRUE  "100" "100% de la RAM fisica (Recomendado)" \
                FALSE "200" "200% de la RAM fisica (Ultra)" \
                --width=420 --height=250 2>/dev/null)
        else
            choice=$(zenity --list --radiolist --print-column=2 --title="FlatOS ZRAM" \
                --text="Current: ${curr_mb} MB (${algo})\nSelect ZRAM size percentage:" \
                --column="Sel" --column="Mode" --column="Description" \
                FALSE "50"  "50% of physical RAM" \
                TRUE  "100" "100% of physical RAM (Recommended)" \
                FALSE "200" "200% of physical RAM (Ultra)" \
                --width=420 --height=250 2>/dev/null)
        fi
        [ $? -ne 0 ] && exit 0
    else
        choice=$(dialog --menu "FlatOS ZRAM (${curr_mb}MB, ${algo})" 14 55 4 \
            "50"  "50% RAM" \
            "100" "100% RAM (Default)" \
            "200" "200% RAM (Ultra)" \
            "exit" "Exit" 3>&1 1>&2 2>&3)
        [ $? -ne 0 ] || [ "$choice" = "exit" ] && exit 0
    fi

    mem_kb=$(awk '/MemTotal:/ {print $2}' /proc/meminfo)
    case "$choice" in
        50)  new_bytes=$(( mem_kb * 1024 / 2 )) ;;
        100) new_bytes=$(( mem_kb * 1024 )) ;;
        200) new_bytes=$(( mem_kb * 1024 * 2 )) ;;
        *) continue ;;
    esac

    swapoff /dev/zram0 2>/dev/null || true
    echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    echo "$new_bytes" > /sys/block/zram0/disksize
    mkswap /dev/zram0 >/dev/null 2>&1
    swapon -p 100 /dev/zram0

    if [ "$USE_GUI" -eq 1 ]; then
        [ "$L" = "es" ] && zmsg="ZRAM configurada al ${choice}% (${new_bytes} bytes)." || zmsg="ZRAM set to ${choice}% (${new_bytes} bytes)."
        zenity --info --title="ZRAM" --text="$zmsg" --width=320 2>/dev/null
    else
        dialog --msgbox "ZRAM OK: ${choice}%" 6 45
    fi
done
ZRAMGUI_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-zram-gui"

    # --- Instalador Grafico GTK3 (Zenity) + CLI (Disco Completo GPT o Particiones Manuales) ---
    sudo tee "$rootfs/usr/local/bin/flatos-installer" >/dev/null <<'INST_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    exec sudo -E "$0" "$@"
fi

USE_GUI=0
if [ -n "$DISPLAY" ] && command -v zenity >/dev/null 2>&1; then
    USE_GUI=1
elif [ ! -t 0 ] && [ -n "$DISPLAY" ] && command -v xterm >/dev/null 2>&1; then
    exec xterm -geometry 92x26+60+50 -bg '#0f131a' -fg '#f1f5f9' -title 'Instalador FlatOS' -e "$0" "$@"
fi

show_err() {
    if [ "$USE_GUI" -eq 1 ]; then
        zenity --error --title="Error - Instalador FlatOS" --text="$1" --width=440 2>/dev/null
    else
        dialog --title "Error" --msgbox "$1" 9 64
    fi
    exit 1
}

show_info() {
    if [ "$USE_GUI" -eq 1 ]; then
        zenity --info --title="Instalador FlatOS" --text="$1" --width=480 2>/dev/null
    else
        dialog --title "Instalador FlatOS" --msgbox "$1" 11 66
    fi
}

if grep -qE '(^|[[:space:]])(flatos_frugal=|flatos_root=)' /proc/cmdline 2>/dev/null; then
    L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
    if [ "$L" = "es" ]; then
        show_info "FlatOS ya esta instalado y ejecutandose desde disco.\nEl instalador solo es necesario al iniciar desde USB/CD Live."
    else
        show_info "FlatOS is already installed and running from disk.\nThe installer is only needed when booting from Live media."
    fi
    exit 0
fi

# Detectar disco/particion del medio Live actual para etiquetarlo
live_src=""
live_dev=""
if [ -d /mnt/live-media ]; then
    live_src=$(awk '$2=="/mnt/live-media"{print $1}' /proc/mounts | head -n1)
    live_dev=$(lsblk -no pkname "$live_src" 2>/dev/null | head -n1 || true)
fi

NL="
"

collect_disks() {
    disk_rows=""
    for dev_path in $(lsblk -dpno NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}'); do
        dev_base=$(basename "$dev_path")
        case "$dev_base" in
            loop*|ram*|zram*|sr*|fd*) continue ;;
        esac
        size=$(lsblk -dno SIZE "$dev_path" 2>/dev/null | head -n1 | tr -d ' ')
        model=$(lsblk -dno MODEL "$dev_path" 2>/dev/null | tr -s ' ' | sed 's/^ //;s/ $//')
        [ -z "$model" ] && model="Disco/Memoria"
        [ -n "$live_dev" ] && [ "$dev_base" = "$live_dev" ] && model="$model [LIVE ACTUAL]"
        disk_rows="${disk_rows}${dev_path}|${size}|${model}${NL}"
    done
}

collect_parts() {
    exclude_part="$1"
    part_rows=""
    part_count=0
    for p_path in $(lsblk -pno NAME,TYPE 2>/dev/null | awk '$2=="part"{print $1}'); do
        [ -b "$p_path" ] || continue
        [ -n "$exclude_part" ] && [ "$p_path" = "$exclude_part" ] && continue
        p_base=$(basename "$p_path")
        case "$p_base" in
            loop*|ram*|zram*|sr*|fd*) continue ;;
        esac
        pk=$(lsblk -no pkname "$p_path" 2>/dev/null | head -n1)
        p_sz=$(lsblk -dno SIZE "$p_path" 2>/dev/null | head -n1 | tr -d ' ')
        p_fs=$(blkid -s TYPE -o value "$p_path" 2>/dev/null || true)
        [ -z "$p_fs" ] && p_fs="sin-formato"
        p_lbl=$(blkid -s LABEL -o value "$p_path" 2>/dev/null | tr -s ' ' | tr '|' '_' || true)
        [ -z "$p_lbl" ] && p_lbl="-"
        p_mod=""
        [ -n "$pk" ] && p_mod=$(lsblk -dno MODEL "/dev/$pk" 2>/dev/null | tr -s ' ' | sed 's/^ //;s/ $//' | tr '|' '_')
        [ -z "$p_mod" ] && p_mod="${pk:-Disco}"
        if { [ -n "$live_src" ] && [ "$p_path" = "$live_src" ]; } || { [ -n "$live_dev" ] && [ "$pk" = "$live_dev" ]; }; then
            p_mod="$p_mod [LIVE]"
        fi
        part_rows="${part_rows}${p_path}|${p_sz}|${p_fs}|${p_lbl}|${p_mod}${NL}"
        part_count=$((part_count + 1))
    done
}

select_partition() {
    dlg_title="$1"
    dlg_text="$2"
    exclude_p="$3"
    collect_parts "$exclude_p"
    [ "$part_count" -eq 0 ] && return 1
    OLD_IFS="$IFS"
    if [ "$USE_GUI" -eq 1 ]; then
        set -- --list --radiolist --print-column=2 --title="$dlg_title" \
            --text="$dlg_text" \
            --column="Sel" --column="Particion" --column="Tamaño" --column="Formato" --column="Etiqueta" --column="Disco" \
            --width=680 --height=380
        first=TRUE
        IFS="$NL"
        for row in $part_rows; do
            [ -z "$row" ] && continue
            c1=$(printf '%s' "$row" | cut -d'|' -f1)
            c2=$(printf '%s' "$row" | cut -d'|' -f2)
            c3=$(printf '%s' "$row" | cut -d'|' -f3)
            c4=$(printf '%s' "$row" | cut -d'|' -f4)
            c5=$(printf '%s' "$row" | cut -d'|' -f5)
            set -- "$@" "$first" "$c1" "$c2" "$c3" "$c4" "$c5"
            first=FALSE
        done
        IFS="$OLD_IFS"
        zenity "$@" 2>/dev/null
    else
        set -- --title "$dlg_title" --menu "$dlg_text" 18 76 8
        IFS="$NL"
        for row in $part_rows; do
            [ -z "$row" ] && continue
            c1=$(printf '%s' "$row" | cut -d'|' -f1)
            c2=$(printf '%s' "$row" | cut -d'|' -f2)
            c3=$(printf '%s' "$row" | cut -d'|' -f3)
            c4=$(printf '%s' "$row" | cut -d'|' -f4)
            c5=$(printf '%s' "$row" | cut -d'|' -f5)
            set -- "$@" "$c1" "$c2 [$c3] ($c4) - $c5"
        done
        IFS="$OLD_IFS"
        dialog "$@" 3>&1 1>&2 2>&3
    fi
}

# --- Paso inicial: elegir modo de instalacion y almacenamiento ---
L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
INSTALL_MODE=""
while [ -z "$INSTALL_MODE" ]; do
    if [ "$USE_GUI" -eq 1 ]; then
        if [ "$L" = "es" ]; then
            mode_pick=$(zenity --list --radiolist --print-column=2 \
                --title="Instalador FlatOS" \
                --text="Elige como deseas instalar FlatOS:" \
                --column="Sel" --column="Modo" --column="Descripcion" \
                TRUE  "auto"    "Disco completo (GPT: 100MB FAT32 Boot + Ext4 OS)" \
                FALSE "manual"  "Particiones especificas (elegir particion Boot y particion OS)" \
                FALSE "gparted" "Abrir Particionador de Discos primero" \
                --width=640 --height=280 2>/dev/null) || exit 0
        else
            mode_pick=$(zenity --list --radiolist --print-column=2 \
                --title="FlatOS Installer" \
                --text="Choose how to install FlatOS:" \
                --column="Sel" --column="Mode" --column="Description" \
                TRUE  "auto"    "Full disk (GPT: 100MB FAT32 Boot + Ext4 OS)" \
                FALSE "manual"  "Specific partitions (pick Boot and OS partitions)" \
                FALSE "gparted" "Open Disk Partitioner first" \
                --width=640 --height=280 2>/dev/null) || exit 0
        fi
    else
        mode_pick=$(dialog --title "FlatOS Installer" \
            --menu "Select installation mode:" 14 70 3 \
            "auto"   "Full Disk (GPT: 100MB FAT32 Boot + Ext4 OS)" \
            "manual" "Manual Partitions" \
            3>&1 1>&2 2>&3) || exit 0
    fi
    if [ "$mode_pick" = "gparted" ]; then
        if [ -x /usr/local/bin/flatos-gparted ]; then
            /usr/local/bin/flatos-gparted || true
            udevadm settle 2>/dev/null || true
        else
            show_info "GParted no esta disponible en este entorno."
        fi
        continue
    fi
    INSTALL_MODE="$mode_pick"
done

STORAGE_MODE="frugal"

target=""
boot_part=""
root_part=""
boot_disk=""
FORMAT_BOOT=1
FORMAT_ROOT=1
boot_fs_cur=""
root_fs_cur=""

if [ "$INSTALL_MODE" = "auto" ]; then
    collect_disks
    if [ -z "$disk_rows" ]; then
        show_err "No se detectaron discos ni memorias USB/SD disponibles."
    fi
    OLD_IFS="$IFS"
    if [ "$USE_GUI" -eq 1 ]; then
        set -- --list --radiolist --print-column=2 --title="Instalador FlatOS (Un Solo SquashFS - Estilo Puppy)" \
            --text="Crea tabla GPT con 2 particiones e instala FlatOS comprimido en un solo SquashFS:\n• Particion 1: 100 MB FAT32 (Bootloader UEFI/BIOS)\n• Particion 2: Resto del disco en Ext4 (SquashFS unico + guardado de estado opcional)\n\nSelecciona el disco destino:" \
            --column="Sel" --column="Dispositivo" --column="Tamaño" --column="Modelo" \
            --width=580 --height=350
        first=TRUE
        IFS="$NL"
        for row in $disk_rows; do
            [ -z "$row" ] && continue
            d_dev=$(printf '%s' "$row" | cut -d'|' -f1)
            d_sz=$(printf '%s' "$row" | cut -d'|' -f2)
            d_mod=$(printf '%s' "$row" | cut -d'|' -f3)
            set -- "$@" "$first" "$d_dev" "$d_sz" "$d_mod"
            first=FALSE
        done
        IFS="$OLD_IFS"
        target=$(zenity "$@" 2>/dev/null) || exit 0
    else
        set -- --menu "Instalador FlatOS (GPT 100MB FAT32 + Ext4 RW)\nSelecciona el disco destino:" 16 68 6
        IFS="$NL"
        for row in $disk_rows; do
            [ -z "$row" ] && continue
            d_dev=$(printf '%s' "$row" | cut -d'|' -f1)
            d_sz=$(printf '%s' "$row" | cut -d'|' -f2)
            d_mod=$(printf '%s' "$row" | cut -d'|' -f3)
            set -- "$@" "$d_dev" "$d_sz - $d_mod"
        done
        IFS="$OLD_IFS"
        target=$(dialog "$@" 3>&1 1>&2 2>&3) || exit 0
    fi

    [ -z "$target" ] || [ ! -b "$target" ] && exit 0
    boot_disk="$target"

    case "$target" in
        *nvme*|*mmcblk*)
            boot_part="${target}p1"
            root_part="${target}p2"
            ;;
        *)
            boot_part="${target}1"
            root_part="${target}2"
            ;;
    esac

    if [ "$USE_GUI" -eq 1 ]; then
        zenity --question --title="Confirmar instalacion" \
            --text="ADVERTENCIA: Se borraran TODOS los datos en:\n\n  $target\n\nSe creara tabla GPT (100MB FAT32 Boot + Ext4 RW completo).\n¿Continuar?" \
            --width=460 2>/dev/null || exit 0
    else
        dialog --yesno "ADVERTENCIA: Todos los datos en $target seran borrados.\nSe creara GPT (100MB FAT32 Boot + Ext4 RW).\n¿Continuar?" 10 62 || exit 0
    fi

    for part in "${target}"*; do
        [ "$part" = "$target" ] && continue
        umount -lf "$part" 2>/dev/null || true
    done
else
    # --- Modo manual: seleccionar particion de arranque + particion del OS ---
    collect_parts ""
    if [ "$part_count" -lt 2 ]; then
        show_err "Se necesitan al menos 2 particiones existentes (una para arranque /boot o EFI y otra para FlatOS).\n\nUsa GParted desde el menu anterior para crearlas."
    fi

    boot_part=$(select_partition \
        "Paso 1/2 - Particion de Arranque (/boot / EFI)" \
        "Selecciona la particion donde se instalara el arranque (GRUB, kernel e initramfs):" \
        "") || exit 0
    [ -z "$boot_part" ] || [ ! -b "$boot_part" ] && exit 0

    boot_fs_cur=$(blkid -s TYPE -o value "$boot_part" 2>/dev/null || true)
    case "$boot_fs_cur" in
        vfat|msdos|ext2|ext3|ext4)
            if [ "$USE_GUI" -eq 1 ]; then
                bf_pick=$(zenity --list --radiolist --print-column=2 \
                    --title="Formato de Particion de Arranque ($boot_part)" \
                    --text="Formato actual de $boot_part: ${boot_fs_cur}\n¿Deseas formatearla o conservar sus archivos existentes?" \
                    --column="Sel" --column="Accion" --column="Descripcion" \
                    TRUE  "keep"   "Conservar archivos actuales (recomendado si compartes EFI / dual-boot)" \
                    FALSE "format" "Formatear como FAT32 (borra todo el contenido de $boot_part)" \
                    --width=580 --height=250 2>/dev/null) || exit 0
            else
                bf_pick=$(dialog --title "Particion de Arranque ($boot_part)" \
                    --menu "Formato actual: $boot_fs_cur" 12 68 2 \
                    "keep"   "Conservar archivos actuales (ideal para dual-boot)" \
                    "format" "Formatear como FAT32 (borra $boot_part)" \
                    3>&1 1>&2 2>&3) || exit 0
            fi
            [ "$bf_pick" = "keep" ] && FORMAT_BOOT=0 || FORMAT_BOOT=1
            ;;
        *)
            if [ "$USE_GUI" -eq 1 ]; then
                zenity --question --title="Formatear particion de arranque" \
                    --text="La particion $boot_part (${boot_fs_cur:-sin formato}) debe formatearse como FAT32 para arrancar FlatOS.\n\n¿Formatear $boot_part como FAT32?" \
                    --width=460 2>/dev/null || exit 0
            else
                dialog --yesno "$boot_part (${boot_fs_cur:-sin formato}) debe formatearse como FAT32.\n¿Continuar?" 9 62 || exit 0
            fi
            FORMAT_BOOT=1
            ;;
    esac

    root_part=$(select_partition \
        "Paso 2/2 - Particion del Sistema Operativo (FlatOS /)" \
        "Selecciona la particion donde se descomprimira FlatOS (en modo lectura/escritura + APT):" \
        "$boot_part") || exit 0
    [ -z "$root_part" ] || [ ! -b "$root_part" ] && exit 0
    [ "$root_part" = "$boot_part" ] && show_err "La particion de arranque y la del sistema operativo no pueden ser la misma."

    root_fs_cur=$(blkid -s TYPE -o value "$root_part" 2>/dev/null || true)
    case "$root_fs_cur" in
        ext4|ext3|ext2|btrfs|xfs|f2fs)
            if [ "$USE_GUI" -eq 1 ]; then
                rf_pick=$(zenity --list --radiolist --print-column=2 \
                    --title="Formato de Particion del OS ($root_part)" \
                    --text="Formato actual de $root_part: ${root_fs_cur}\n¿Como deseas preparar la particion raiz (/)?" \
                    --column="Sel" --column="Accion" --column="Descripcion" \
                    TRUE  "format" "Formatear como Ext4 (recomendado, instalacion limpia)" \
                    FALSE "keep"   "Conservar formato actual ($root_fs_cur) sin formatear" \
                    --width=560 --height=250 2>/dev/null) || exit 0
            else
                rf_pick=$(dialog --title "Particion del OS ($root_part)" \
                    --menu "Formato actual: $root_fs_cur" 12 68 2 \
                    "format" "Formatear como Ext4 (recomendado, instalacion limpia)" \
                    "keep"   "Conservar formato actual ($root_fs_cur) sin formatear" \
                    3>&1 1>&2 2>&3) || exit 0
            fi
            [ "$rf_pick" = "keep" ] && FORMAT_ROOT=0 || FORMAT_ROOT=1
            ;;
        *)
            if [ "$USE_GUI" -eq 1 ]; then
                zenity --question --title="Formatear particion del OS" \
                    --text="La particion $root_part (${root_fs_cur:-sin formato}) debe formatearse como Ext4 para instalar FlatOS.\n\n¿Formatear $root_part como Ext4?" \
                    --width=460 2>/dev/null || exit 0
            else
                dialog --yesno "$root_part (${root_fs_cur:-sin formato}) debe formatearse como Ext4.\n¿Continuar?" 9 62 || exit 0
            fi
            FORMAT_ROOT=1
            ;;
    esac

    pk_boot=$(lsblk -no pkname "$boot_part" 2>/dev/null | head -n1)
    [ -n "$pk_boot" ] && boot_disk="/dev/$pk_boot"
    target="$boot_part + $root_part"

    boot_act="Conservar (${boot_fs_cur})"
    [ "$FORMAT_BOOT" -eq 1 ] && boot_act="FORMATEAR a FAT32"
    root_act="Conservar (${root_fs_cur})"
    [ "$FORMAT_ROOT" -eq 1 ] && root_act="FORMATEAR a Ext4"

    summary="Resumen de instalacion personalizada:\n\n• Particion de arranque (/boot): $boot_part -> $boot_act\n• Particion del OS (/):          $root_part -> $root_act\n• Disco para GRUB BIOS/UEFI:     ${boot_disk:-Solo UEFI}\n\nSolo se borraran los datos de las particiones marcadas como FORMATEAR.\n¿Iniciar instalacion?"
    if [ "$USE_GUI" -eq 1 ]; then
        zenity --question --title="Confirmar instalacion manual" --text="$summary" --width=520 2>/dev/null || exit 0
    else
        dialog --yesno "$summary" 13 70 || exit 0
    fi

    umount -lf "$boot_part" 2>/dev/null || true
    umount -lf "$root_part" 2>/dev/null || true
fi

ok_flag="/tmp/flatos-install-ok.$$"
rm -f "$ok_flag"

run_install() {
    if [ "$INSTALL_MODE" = "auto" ]; then
        echo "5"
        echo "# Creando tabla de particiones GPT en $target..."
        wipefs -af "$target" >/dev/null 2>&1 || dd if=/dev/zero of="$target" bs=1M count=2 conv=notrunc >/dev/null 2>&1
        parted -s "$target" mklabel gpt || return 1
        parted -s "$target" mkpart ESP fat32 1MiB 101MiB || return 1
        parted -s "$target" set 1 esp on || return 1
        parted -s "$target" mkpart FlatOS ext4 101MiB 100% || return 1

        partprobe "$target" 2>/dev/null || blockdev --rereadpt "$target" 2>/dev/null || true
        udevadm settle 2>/dev/null || mdev -s 2>/dev/null || true
        w=0
        while [ ! -b "$boot_part" ] || [ ! -b "$root_part" ]; do
            sleep 1
            w=$((w + 1))
            [ "$w" -ge 10 ] && return 1
        done
    fi

    echo "14"
    if [ "$FORMAT_BOOT" -eq 1 ]; then
        echo "# Formateando particion de arranque $boot_part (FAT32)..."
        mkfs.vfat -F 32 -n FLATOS_BOOT "$boot_part" >/dev/null 2>&1 || return 1
    else
        echo "# Usando particion de arranque existente $boot_part..."
    fi

    if [ "$FORMAT_ROOT" -eq 1 ]; then
        echo "# Formateando particion del sistema $root_part (Ext4)..."
        mkfs.ext4 -F -L FLATOS_ROOT "$root_part" >/dev/null 2>&1 || return 1
    else
        echo "# Usando particion del sistema existente $root_part..."
    fi

    mkdir -p /mnt/install_root /mnt/install_boot
    mount "$root_part" /mnt/install_root || return 1
    mount "$boot_part" /mnt/install_boot || return 1
    mkdir -p /mnt/install_boot/boot/grub

    echo "22"
    src_sq="/mnt/live-media/flatos/filesystem.squashfs"
    if [ ! -f "$src_sq" ]; then
        return 1
    fi

    boot_uuid=$(blkid -s UUID -o value "$boot_part")
    root_uuid=$(blkid -s UUID -o value "$root_part")
    actual_boot_fs=$(blkid -s TYPE -o value "$boot_part" 2>/dev/null || echo vfat)
    actual_root_fs=$(blkid -s TYPE -o value "$root_part" 2>/dev/null || echo ext4)
    [ -z "$actual_boot_fs" ] && actual_boot_fs="vfat"
    [ -z "$actual_root_fs" ] && actual_root_fs="ext4"
    boot_opts="rw,relatime"
    case "$actual_boot_fs" in
        vfat|msdos) boot_opts="rw,relatime,umask=0022" ;;
    esac

    if [ "$STORAGE_MODE" = "frugal" ]; then
        echo "# Instalando FlatOS en un solo SquashFS comprimido en $root_part..."
        mkdir -p /mnt/install_root/flatos/save/upper/etc /mnt/install_root/flatos/save/upper/tmp \
                 /mnt/install_root/flatos/save/upper/boot /mnt/install_root/flatos/save/upper/media \
                 /mnt/install_root/flatos/save/work
        chmod 1777 /mnt/install_root/flatos/save/upper/tmp
        sq_total_b=$(stat -c%s "$src_sq" 2>/dev/null || echo 100000000)
        [ "$sq_total_b" -lt 1024 ] && sq_total_b=100000000
        cp -f "$src_sq" /mnt/install_root/flatos/filesystem.squashfs &
        cp_pid=$!
        while kill -0 "$cp_pid" 2>/dev/null; do
            cur_b=$(stat -c%s /mnt/install_root/flatos/filesystem.squashfs 2>/dev/null || echo 0)
            pct=$(( 22 + (cur_b * 58 / sq_total_b) ))
            [ "$pct" -gt 80 ] && pct=80
            echo "$pct"
            sleep 1
        done
        wait "$cp_pid" || return 1
        echo "82"
        printf '%s\n' "$root_uuid" > /mnt/install_root/flatos/.frugal-uuid
        printf 'SAVE_MODE=ask\n' > /mnt/install_root/flatos/save.conf
        ln -sf /proc/mounts /mnt/install_root/flatos/save/upper/etc/mtab
        if command -v dbus-uuidgen >/dev/null 2>&1; then
            dbus-uuidgen > /mnt/install_root/flatos/save/upper/etc/machine-id 2>/dev/null || : > /mnt/install_root/flatos/save/upper/etc/machine-id
        else
            : > /mnt/install_root/flatos/save/upper/etc/machine-id
        fi
        cat <<FSTAB_FRUGAL > /mnt/install_root/flatos/save/upper/etc/fstab
UUID=$boot_uuid  /boot  $actual_boot_fs   ${boot_opts},x-gvfs-hide                        0 2
tmpfs            /tmp   tmpfs             defaults,rw,exec,nosuid,nodev,mode=1777   0 0
FSTAB_FRUGAL
        boot_arg="flatos_frugal=$root_uuid"
        menu_label="FlatOS"
    else
        echo "# Descomprimiendo SquashFS en $root_part (Ext4 lectura/escritura + APT)..."
        total_kb=$(cat /etc/flatos-rootfs-kb 2>/dev/null || echo 700000)
        [ "$total_kb" -lt 10000 ] && total_kb=700000
        unsquashfs -f -d /mnt/install_root "$src_sq" >/tmp/unsquash.log 2>&1 &
        un_pid=$!
        while kill -0 "$un_pid" 2>/dev/null; do
            used_kb=$(df -k /mnt/install_root | awk 'NR==2{print $3}')
            [ -z "$used_kb" ] && used_kb=0
            pct=$(( 22 + (used_kb * 60 / total_kb) ))
            [ "$pct" -gt 82 ] && pct=82
            echo "$pct"
            sleep 1
        done
        wait "$un_pid" || return 1

        mkdir -p /mnt/install_root/proc /mnt/install_root/sys /mnt/install_root/dev \
                 /mnt/install_root/run /mnt/install_root/tmp /mnt/install_root/boot /mnt/install_root/media
        chmod 1777 /mnt/install_root/tmp
        ln -sf /proc/mounts /mnt/install_root/etc/mtab
        if command -v dbus-uuidgen >/dev/null 2>&1; then
            dbus-uuidgen > /mnt/install_root/etc/machine-id 2>/dev/null || : > /mnt/install_root/etc/machine-id
        else
            : > /mnt/install_root/etc/machine-id
        fi
        printf '%s\n' "$root_uuid" > /mnt/install_root/etc/flatos-root-uuid
        if [ -f /mnt/install_root/usr/share/applications/flatos-installer.desktop ] && ! grep -q '^NoDisplay=' /mnt/install_root/usr/share/applications/flatos-installer.desktop; then
            printf 'NoDisplay=true\n' >> /mnt/install_root/usr/share/applications/flatos-installer.desktop
        fi
        cat <<FSTAB_F > /mnt/install_root/etc/fstab
UUID=$root_uuid  /      $actual_root_fs   rw,relatime                               0 1
UUID=$boot_uuid  /boot  $actual_boot_fs   $boot_opts                                0 2
tmpfs            /tmp   tmpfs             defaults,rw,exec,nosuid,nodev,mode=1777   0 0
FSTAB_F
        boot_arg="flatos_root=$root_uuid"
        menu_label="FlatOS (${actual_root_fs})"
    fi

    if [ "$INSTALL_MODE" = "manual" ] && [ "$FORMAT_BOOT" -eq 0 ]; then
        mkdir -p /mnt/install_boot/flatos
        kern_rel="/flatos/vmlinuz"
        init_rel="/flatos/initramfs.gz"
    else
        kern_rel="/vmlinuz"
        init_rel="/initramfs.gz"
    fi

    cp /mnt/live-media/boot/vmlinuz "/mnt/install_boot${kern_rel}" || return 1
    cp /mnt/live-media/boot/initramfs.gz "/mnt/install_boot${init_rel}" || return 1

    echo "86"
    echo "# Instalando GRUB (UEFI + BIOS) en $boot_part..."
    if [ -n "$boot_disk" ] && [ -b "$boot_disk" ]; then
        grub-install --target=i386-pc --force --boot-directory=/mnt/install_boot/boot "$boot_disk" >/dev/null 2>&1 || true
    fi
    case "$actual_boot_fs" in
        vfat|msdos)
            if [ -d /usr/lib/grub/x86_64-efi ]; then
                if [ "$FORMAT_BOOT" -eq 1 ] || [ ! -f /mnt/install_boot/EFI/BOOT/BOOTX64.EFI ]; then
                    grub-install --target=x86_64-efi --efi-directory=/mnt/install_boot --boot-directory=/mnt/install_boot/boot --removable --no-nvram >/dev/null 2>&1 || true
                fi
                grub-install --target=x86_64-efi --efi-directory=/mnt/install_boot --boot-directory=/mnt/install_boot/boot --bootloader-id=FlatOS >/dev/null 2>&1 || true
            fi
            if [ -d /usr/lib/grub/i386-efi ]; then
                if [ "$FORMAT_BOOT" -eq 1 ] || [ ! -f /mnt/install_boot/EFI/BOOT/BOOTIA32.EFI ]; then
                    grub-install --target=i386-efi --efi-directory=/mnt/install_boot --boot-directory=/mnt/install_boot/boot --removable --no-nvram >/dev/null 2>&1 || true
                fi
                grub-install --target=i386-efi --efi-directory=/mnt/install_boot --boot-directory=/mnt/install_boot/boot --bootloader-id=FlatOS >/dev/null 2>&1 || true
            fi
            ;;
    esac

    if [ "$STORAGE_MODE" = "frugal" ]; then
        cat <<GRUB_F > /mnt/install_boot/boot/grub/grub.cfg
set timeout=4
set default=0

menuentry "FlatOS (From Disk - Direct SquashFS)" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    linux $kern_rel $boot_arg rw quiet loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 consoleblank=0 selinux=0 apparmor=0
    initrd $init_rel
}

menuentry "FlatOS (Copy to RAM - Fast Mode)" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    linux $kern_rel $boot_arg flatos_toram=1 rw quiet loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 consoleblank=0 selinux=0 apparmor=0
    initrd $init_rel
}

menuentry "FlatOS (Safe Graphics - nomodeset)" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    linux $kern_rel $boot_arg rw nomodeset quiet loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 consoleblank=0 selinux=0 apparmor=0
    initrd $init_rel
}

menuentry "FlatOS (Diagnostic Mode)" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    linux $kern_rel $boot_arg rw loglevel=6 systemd.show_status=true selinux=0 apparmor=0
    initrd $init_rel
}
GRUB_F
    else
        cat <<GRUB_F > /mnt/install_boot/boot/grub/grub.cfg
set timeout=4
set default=0

menuentry "$menu_label" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    linux $kern_rel $boot_arg rw quiet loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 consoleblank=0 selinux=0 apparmor=0
    initrd $init_rel
}

menuentry "FlatOS (Safe Graphics - nomodeset)" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    linux $kern_rel $boot_arg rw nomodeset quiet loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 consoleblank=0 selinux=0 apparmor=0
    initrd $init_rel
}

menuentry "FlatOS (Diagnostic Mode)" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    linux $kern_rel $boot_arg rw loglevel=6 systemd.show_status=true selinux=0 apparmor=0
    initrd $init_rel
}
GRUB_F
    fi

    if [ -f /mnt/install_boot/EFI/Microsoft/Boot/bootmgfw.efi ]; then
        cat <<WIN_F >> /mnt/install_boot/boot/grub/grub.cfg

menuentry "Windows Boot Manager" {
    search --no-floppy --fs-uuid --set=root $boot_uuid
    chainloader /EFI/Microsoft/Boot/bootmgfw.efi
}
WIN_F
    fi

    echo "95"
    echo "# Sincronizando escritura en disco..."
    sync
    umount /mnt/install_boot
    umount /mnt/install_root
    touch "$ok_flag"
    echo "100"
    echo "# Instalacion completada."
}

if [ "$USE_GUI" -eq 1 ]; then
    run_install | zenity --progress --title="Instalando FlatOS en $target" \
        --text="Iniciando..." --percentage=0 --auto-close --width=480 2>/dev/null
else
    run_install | dialog --gauge "Instalando FlatOS en $target..." 8 66 0
fi

umount /mnt/install_boot 2>/dev/null || true
umount /mnt/install_root 2>/dev/null || true

if [ ! -f "$ok_flag" ]; then
    show_err "Fallo la instalacion en $target. Verifica que las particiones no esten en uso y que /mnt/live-media exista."
fi
rm -f "$ok_flag"

show_info "Instalacion completada en un solo SquashFS:\n\n• Arranque (/boot): $boot_part\n• SquashFS Unico: $root_part\n\nAl apagar o reiniciar podras elegir si guardar o descartar los cambios de la sesion (estilo Puppy Linux)."
INST_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-installer"

    # --- Guardado de Sesion estilo Puppy Linux (/usr/local/bin/flatos-save-session) ---
    sudo tee "$rootfs/usr/local/bin/flatos-save-session" >/dev/null <<'SAVE_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

USE_GUI=0
QUIET=0
for a in "$@"; do
    case "$a" in
        --gui) USE_GUI=1 ;;
        --quiet) QUIET=1 ;;
    esac
done

L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)
RAM_UP="/mnt/flatos-ram/upper"
DISK_SAVE="/mnt/flatos-disk/flatos/save/upper"
SQ_RO="/mnt/flatos-ro"

if [ ! -d "$RAM_UP" ] || [ ! -d "$DISK_SAVE" ]; then
    if [ "$USE_GUI" -eq 1 ] && [ -n "${DISPLAY:-}" ]; then
        [ "$L" = "es" ] && m="Estas en modo LiveCD en RAM.\nInstala FlatOS en disco primero para poder guardar estados persistentes." || m="Running in Live RAM mode.\nInstall FlatOS to disk first to save persistent session states."
        zenity --info --title="FlatOS Save" --text="$m" --width=420 2>/dev/null || true
    elif [ "$QUIET" -eq 0 ]; then
        echo "LiveCD RAM mode: no disk save partition active."
    fi
    exit 1
fi

if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    exec sudo -E "$0" "$@"
fi

do_save() {
    mkdir -p "$DISK_SAVE"
    cd "$RAM_UP" || return 1

    # 1. Crear directorios y respetar opacos (directorios borrados y recreados)
    find . -mindepth 1 -type d \
        ! -path './proc' ! -path './proc/*' \
        ! -path './sys' ! -path './sys/*' \
        ! -path './dev' ! -path './dev/*' \
        ! -path './run' ! -path './run/*' \
        ! -path './tmp' ! -path './tmp/*' \
        ! -path './mnt' ! -path './mnt/*' \
        ! -path './var/tmp' ! -path './var/tmp/*' \
        ! -path './var/run' ! -path './var/run/*' \
        ! -path './var/lock' ! -path './var/lock/*' \
        ! -path './*/.cache/thumbnails' ! -path './*/.cache/thumbnails/*' \
        ! -path './*/*/.cache/thumbnails' ! -path './*/*/.cache/thumbnails/*' | while IFS= read -r d; do
        rel="${d#./}"
        src="$RAM_UP/$rel"
        dst="$DISK_SAVE/$rel"
        if command -v getfattr >/dev/null 2>&1; then
            op=$(getfattr -n trusted.overlay.opaque --only-values "$src" 2>/dev/null || true)
            if [ "$op" = "y" ] && [ -e "$dst" ]; then
                rm -rf "$dst" 2>/dev/null || true
            fi
        fi
        [ -e "$dst" ] && [ ! -d "$dst" ] && rm -rf "$dst" 2>/dev/null || true
        if [ ! -d "$dst" ]; then
            mkdir -p "$dst" 2>/dev/null || true
        fi
        chmod --reference="$src" "$dst" 2>/dev/null || true
        chown --reference="$src" "$dst" 2>/dev/null || true
        touch -r "$src" "$dst" 2>/dev/null || true
        if command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
            op=$(getfattr -n trusted.overlay.opaque --only-values "$src" 2>/dev/null || true)
            [ "$op" = "y" ] && setfattr -n trusted.overlay.opaque -v "y" "$dst" 2>/dev/null || true
        fi
    done

    # 2. Copiar archivos, enlaces y whiteouts (borrados 0:0)
    find . -mindepth 1 ! -type d \
        ! -path './proc/*' ! -path './sys/*' ! -path './dev/*' \
        ! -path './run/*' ! -path './tmp/*' ! -path './mnt/*' \
        ! -path './var/tmp/*' ! -path './var/run/*' ! -path './var/lock/*' \
        ! -path './var/cache/apt/archives/*.deb' \
        ! -path './*/.cache/thumbnails/*' ! -path './*/*/.cache/thumbnails/*' | while IFS= read -r f; do
        rel="${f#./}"
        src="$RAM_UP/$rel"
        dst="$DISK_SAVE/$rel"
        if [ -c "$src" ] && [ "$(stat -c '%t:%T' "$src" 2>/dev/null)" = "0:0" ]; then
            rm -rf "$dst" 2>/dev/null || true
            if [ -e "$SQ_RO/$rel" ] || [ -L "$SQ_RO/$rel" ]; then
                mkdir -p "$(dirname "$dst")" 2>/dev/null || true
                mknod "$dst" c 0 0 2>/dev/null || true
            fi
        else
            [ -d "$dst" ] && [ ! -L "$dst" ] && rm -rf "$dst" 2>/dev/null || true
            mkdir -p "$(dirname "$dst")" 2>/dev/null || true
            cp -af --preserve=all "$src" "$dst" 2>/dev/null || cp -af "$src" "$dst" 2>/dev/null || true
        fi
    done

    sync
    touch /run/flatos-save-done 2>/dev/null || true
    return 0
}

if [ "$USE_GUI" -eq 1 ] && [ -n "${DISPLAY:-}" ]; then
    [ "$L" = "es" ] && ptxt="Guardando estado de la sesion en disco..." || ptxt="Saving session changes to disk..."
    (do_save) | zenity --progress --pulsate --auto-close --title="FlatOS Save" --text="$ptxt" --width=420 2>/dev/null
    [ "$L" = "es" ] && oktxt="Estado de la sesion guardado correctamente en disco." || oktxt="Session state saved to disk successfully."
    zenity --info --title="FlatOS Save" --text="$oktxt" --width=360 2>/dev/null || true
else
    do_save
fi
SAVE_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-save-session"

    # --- Apagado / Reinicio estilo Puppy Linux (/usr/local/bin/flatos-power) ---
    sudo tee "$rootfs/usr/local/bin/flatos-power" >/dev/null <<'PWR_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
export GDK_BACKEND=x11

ACTION="${1:-}"
L=$(/usr/local/bin/flatos-lang --get 2>/dev/null || echo en)

if [ -z "$ACTION" ]; then
    if [ -n "${DISPLAY:-}" ]; then
        if [ "$L" = "es" ]; then
            ACTION=$(zenity --list --title="Energia" --column="ID" --column="Accion" \
                "poweroff" "Apagar PC" \
                "reboot"   "Reiniciar PC" \
                --print-column=1 --hide-column=1 --width=320 --height=200 2>/dev/null) || exit 0
        else
            ACTION=$(zenity --list --title="Power" --column="ID" --column="Action" \
                "poweroff" "Power Off PC" \
                "reboot"   "Reboot PC" \
                --print-column=1 --hide-column=1 --width=320 --height=200 2>/dev/null) || exit 0
        fi
    else
        ACTION="poweroff"
    fi
fi

case "$ACTION" in
    reboot|poweroff) ;;
    *) exit 0 ;;
esac

DO_SAVE="no"
if [ -d /mnt/flatos-ram/upper ] && [ -d /mnt/flatos-disk/flatos/save/upper ]; then
    SAVE_MODE="ask"
    [ -f /mnt/flatos-disk/flatos/save.conf ] && . /mnt/flatos-disk/flatos/save.conf 2>/dev/null || true
    case "$SAVE_MODE" in
        always)
            DO_SAVE="yes" ;;
        never)
            DO_SAVE="no" ;;
        *)
            if [ -n "${DISPLAY:-}" ] && command -v yad >/dev/null 2>&1; then
                if [ "$L" = "es" ]; then
                    [ "$ACTION" = "reboot" ] && b_ok="Guardar y Reiniciar" || b_ok="Guardar y Apagar"
                    ttl="¿Guardar Estado de la Sesion?"
                    msg="¿Deseas guardar los cambios realizados en esta sesion antes de salir?"
                    b_no="No guardar"
                    b_can="Cancelar"
                else
                    [ "$ACTION" = "reboot" ] && b_ok="Save & Reboot" || b_ok="Save & Power Off"
                    ttl="Save Session State?"
                    msg="Do you want to save the changes from this session to disk before exiting?"
                    b_no="Don't Save"
                    b_can="Cancel"
                fi
                yad --no-markup --center --question --title="$ttl" --text="$msg" \
                    --button="${b_ok}:0" --button="${b_no}:2" --button="${b_can}:1" \
                    --width=470 2>/dev/null
                rc=$?
                case "$rc" in
                    0) DO_SAVE="yes" ;;
                    2) DO_SAVE="no" ;;
                    *) exit 0 ;;
                esac
            elif [ -n "${DISPLAY:-}" ]; then
                if [ "$L" = "es" ]; then
                    pick=$(zenity --list --radiolist --print-column=2 --title="Guardar Sesion" \
                        --column="Sel" --column="ID" --column="Opcion" \
                        TRUE "yes" "Guardar estado y salir" \
                        FALSE "no" "Salir sin guardar" \
                        FALSE "cancel" "Cancelar" --width=400 --height=220 2>/dev/null) || exit 0
                else
                    pick=$(zenity --list --radiolist --print-column=2 --title="Save Session" \
                        --column="Sel" --column="ID" --column="Option" \
                        TRUE "yes" "Save changes and exit" \
                        FALSE "no" "Exit without saving" \
                        FALSE "cancel" "Cancel" --width=400 --height=220 2>/dev/null) || exit 0
                fi
                [ "$pick" = "cancel" ] && exit 0
                DO_SAVE="$pick"
            else
                DO_SAVE="yes"
            fi ;;
    esac

    if [ "$DO_SAVE" = "yes" ]; then
        if [ -n "${DISPLAY:-}" ]; then
            [ "$L" = "es" ] && ptxt="Guardando estado de sesion en disco..." || ptxt="Saving session state to disk..."
            (sudo /usr/local/bin/flatos-save-session --quiet) | zenity --progress --pulsate --auto-close --title="FlatOS Save" --text="$ptxt" --width=420 2>/dev/null || true
        else
            sudo /usr/local/bin/flatos-save-session --quiet || true
        fi
    fi
elif [ -n "${DISPLAY:-}" ]; then
    if [ "$L" = "es" ]; then
        [ "$ACTION" = "reboot" ] && qmsg="¿Reiniciar? (La sesion Live en RAM no se guarda sin instalar)" || qmsg="¿Apagar? (La sesion Live en RAM no se guarda sin instalar)"
    else
        [ "$ACTION" = "reboot" ] && qmsg="Reboot? (RAM session is not saved unless installed)" || qmsg="Power Off? (RAM session is not saved unless installed)"
    fi
    zenity --question --title="FlatOS Power" --text="$qmsg" --width=430 2>/dev/null || exit 0
fi

sync
if [ "$ACTION" = "reboot" ]; then
    sudo /bin/systemctl reboot 2>/dev/null || sudo /sbin/reboot
else
    sudo /bin/systemctl poweroff 2>/dev/null || sudo /sbin/poweroff
fi
PWR_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-power"

    # --- Servicio Hardware Rapido (GPU/VM/FUSE/ZRAM/Audio/Bluetooth/Brillo/Touchpad + Coldplug) ---
    sudo tee "$rootfs/usr/local/bin/flatos-hw-init" >/dev/null <<'HW_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

MODE="${1:-all}"
kver=$(uname -r 2>/dev/null || true)
if [ -n "$kver" ] && [ ! -s "/lib/modules/$kver/modules.dep" ] && [ ! -s "/usr/lib/modules/$kver/modules.dep" ]; then
    depmod -a 2>/dev/null || true
fi

probe_modalias_buses() {
    set --
    for pat in /sys/bus/pci/devices/*/modalias /sys/bus/usb/devices/*/modalias \
               /sys/bus/hdaudio/devices/*/modalias /sys/bus/acpi/devices/*/modalias \
               /sys/bus/sdio/devices/*/modalias /sys/bus/serio/devices/*/modalias \
               /sys/bus/platform/devices/*/modalias /sys/bus/i2c/devices/*/modalias \
               /sys/bus/hid/devices/*/modalias /sys/bus/spi/devices/*/modalias \
               /sys/bus/wmi/devices/*/modalias; do
        [ -r "$pat" ] || continue
        ma=$(cat "$pat" 2>/dev/null || true)
        [ -n "$ma" ] && set -- "$@" "$ma"
    done
    [ "$#" -gt 0 ] && modprobe -abq "$@" 2>/dev/null || true
}

has_alsa_cards() {
    [ -r /proc/asound/cards ] && awk '/^[[:space:]]*[0-9]+ /{c=1} END{exit !c}' /proc/asound/cards 2>/dev/null
}

load_audio_hw() {
    for m in soundcore snd snd_timer snd_pcm snd_hwdep snd_seq snd_rawmidi \
        snd_intel_dspcfg snd_hda_core snd_hda_codec snd_hda_codec_generic \
        snd_hda_codec_realtek snd_hda_codec_realtek_lib snd_hda_codec_alc269 snd_hda_codec_alc882 \
        snd_hda_codec_hdmi snd_hda_codec_hdmi_intel snd_hda_codec_hdmi_amd \
        snd_hda_codec_conexant snd_hda_codec_cirrus snd_hda_codec_sigmatel snd_hda_codec_via \
        snd_hda_intel snd_intel8x0 snd_ac97_codec snd_ens1370 snd_ens1371 snd_via82xx \
        snd_cmipci snd_ca0106 snd_emu10k1 snd_atiixp snd_usb_audio snd_virtio \
        snd_soc_core snd_sof snd_sof_pci snd_sof_acpi \
        snd_sof_pci_intel_apl snd_sof_pci_intel_cnl snd_sof_pci_intel_icl \
        snd_sof_pci_intel_tgl snd_sof_pci_intel_mtl snd_sof_pci_intel_lnl \
        snd_sof_amd_renoir snd_sof_amd_rembrandt snd_sof_amd_vangogh snd_sof_amd_acp63 \
        snd_pci_acp3x snd_pci_acp5x snd_pci_acp6x snd_rpl_pci_acp6x snd_pci_ps \
        snd_soc_skl snd_soc_avs; do
        modprobe -qb "$m" 2>/dev/null || true
    done
    set --
    for ma_file in /sys/bus/pci/devices/*/modalias /sys/bus/usb/devices/*/modalias \
                   /sys/bus/hdaudio/devices/*/modalias /sys/bus/acpi/devices/*/modalias \
                   /sys/bus/platform/devices/*/modalias /sys/bus/i2c/devices/*/modalias \
                   /sys/bus/soundwire/devices/*/modalias; do
        [ -r "$ma_file" ] || continue
        ma=$(cat "$ma_file" 2>/dev/null || true)
        [ -n "$ma" ] && set -- "$@" "$ma"
    done
    [ "$#" -gt 0 ] && modprobe -abq "$@" 2>/dev/null || true
    if command -v udevadm >/dev/null 2>&1; then
        udevadm trigger --subsystem-match=sound --action=add 2>/dev/null || true
        udevadm trigger --subsystem-match=hdaudio --action=add 2>/dev/null || true
        udevadm trigger --subsystem-match=soundwire --action=add 2>/dev/null || true
        udevadm settle --timeout=3 2>/dev/null || true
    fi
    _w=0
    while [ "$_w" -lt 5 ]; do
        has_alsa_cards && break
        sleep 0.5
        _w=$((_w + 1))
    done
    if ! has_alsa_cards; then
        has_intel_hda=0
        for pdev in /sys/bus/pci/devices/*; do
            [ -r "$pdev/vendor" ] && [ -r "$pdev/class" ] || continue
            v=$(cat "$pdev/vendor" 2>/dev/null || true)
            c=$(cat "$pdev/class" 2>/dev/null || true)
            case "$v:$c" in
                0x8086:0x0403*|0x8086:0x0401*) has_intel_hda=1; break ;;
            esac
        done
        if [ "$has_intel_hda" -eq 1 ]; then
            for rm_m in snd_sof_pci_intel_ptl snd_sof_pci_intel_lnl snd_sof_pci_intel_mtl \
                        snd_sof_pci_intel_tgl snd_sof_pci_intel_icl snd_sof_pci_intel_cnl \
                        snd_sof_pci_intel_apl snd_sof_pci snd_soc_avs snd_soc_skl \
                        snd_hda_intel snd_intel_dspcfg; do
                modprobe -r "$rm_m" 2>/dev/null || true
            done
            modprobe -q snd_intel_dspcfg dsp_driver=1 2>/dev/null || true
            modprobe -q snd_hda_intel 2>/dev/null || true
            for _m in snd_hda_codec_realtek snd_hda_codec_realtek_lib snd_hda_codec_alc269 snd_hda_codec_alc882 snd_hda_codec_conexant snd_hda_codec_cirrus snd_hda_codec_sigmatel snd_hda_codec_generic snd_hda_codec_hdmi; do
                modprobe -qb "$_m" 2>/dev/null || true
            done
            sleep 1
        fi
    fi
    if [ -d /dev/snd ]; then
        chgrp -R audio /dev/snd 2>/dev/null || true
        chmod 666 /dev/snd/* 2>/dev/null || true
    fi
    if command -v alsactl >/dev/null 2>&1; then
        if [ -s /var/lib/alsa/asound.state ]; then
            alsactl restore >/dev/null 2>&1 || true
        elif has_alsa_cards; then
            for cid in $(awk '/^[[:space:]]*[0-9]+ /{print $1}' /proc/asound/cards 2>/dev/null); do
                alsactl init "$cid" >/dev/null 2>&1 || true
            done
        fi
    fi
    if has_alsa_cards; then
        if [ ! -s /etc/asound.conf ]; then
            def_cid=$(awk '/^[[:space:]]*[0-9]+ /{c=$1; l=tolower($0); if (l !~ /hdmi/) {print c; exit}}' /proc/asound/cards 2>/dev/null || true)
            [ -z "$def_cid" ] && def_cid=$(awk '/^[[:space:]]*[0-9]+ /{print $1; exit}' /proc/asound/cards 2>/dev/null || true)
            if [ -n "$def_cid" ]; then
                printf 'defaults.pcm.card %s\ndefaults.ctl.card %s\n' "$def_cid" "$def_cid" > /etc/asound.conf 2>/dev/null || true
            fi
        fi
        if command -v amixer >/dev/null 2>&1; then
            for cid in $(awk '/^[[:space:]]*[0-9]+ /{print $1}' /proc/asound/cards 2>/dev/null); do
                for ctrl in Master PCM Speaker Headphone Front DAC "Line Out" "Headphone Mic"; do
                    amixer -c "$cid" sset "$ctrl" 85% unmute >/dev/null 2>&1 || true
                done
            done
        fi
    fi
}

load_bt_hw() {
    modprobe -q rfkill 2>/dev/null || true
    rfkill unblock all 2>/dev/null || true
    modprobe -abq bluetooth bnep rfcomm hidp btusb btrtl btintel btbcm btqca btmtk hci_uart ath3k btsdio btmrvl btmrvl_sdio 2>/dev/null || true
    set --
    for ma_file in /sys/bus/usb/devices/*/modalias /sys/bus/pci/devices/*/modalias /sys/bus/sdio/devices/*/modalias /sys/bus/acpi/devices/*/modalias; do
        [ -r "$ma_file" ] || continue
        ma=$(cat "$ma_file" 2>/dev/null || true)
        [ -n "$ma" ] && set -- "$@" "$ma"
    done
    [ "$#" -gt 0 ] && modprobe -abq "$@" 2>/dev/null || true
    if command -v udevadm >/dev/null 2>&1; then
        udevadm trigger --subsystem-match=bluetooth --action=add 2>/dev/null || true
        udevadm settle --timeout=3 2>/dev/null || true
    fi
    rfkill unblock bluetooth 2>/dev/null || rfkill unblock all 2>/dev/null || true
    if command -v hciconfig >/dev/null 2>&1; then
        for h in $(hciconfig 2>/dev/null | awk -F: '/^hci[0-9]+:/{print $1}'); do
            hciconfig "$h" up 2>/dev/null || true
        done
    fi
    if [ "$MODE" = "--bt-only" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl start --no-block bluetooth.service >/dev/null 2>&1 || true
    fi
    if ls /sys/class/bluetooth/hci* >/dev/null 2>&1 && command -v btmgmt >/dev/null 2>&1; then
        timeout 2 btmgmt power on >/dev/null 2>&1 || true
    fi
}

case "$MODE" in
    --sound-only)
        load_audio_hw
        exit 0
        ;;
    --bt-only)
        load_bt_hw
        exit 0
        ;;
esac

for m in fuse zram drm drm_kms_helper vboxvideo vmwgfx bochs virtio_gpu i915 radeon amdgpu simpledrm fbcon \
         ac battery sbs button thermal wmi video dw_dmac dw_dmac_pci \
         intel_lpss intel_lpss_pci intel_lpss_acpi pinctrl_amd \
         pinctrl_intel pinctrl_intel_platform pinctrl_lynxpoint pinctrl_baytrail pinctrl_cherryview \
         pinctrl_broxton pinctrl_geminilake pinctrl_jasperlake pinctrl_elkhartlake \
         pinctrl_sunrisepoint pinctrl_cannonlake pinctrl_icelake pinctrl_tigerlake pinctrl_alderlake pinctrl_meteorlake \
         i2c_designware_core i2c_designware_platform i2c_designware_pci i2c_i801 i2c_piix4 i2c_smbus i2c_amd_mp2_pci i2c_amd_mp2_plat \
         spi_pxa2xx_platform spi_pxa2xx_pci spi_amd intel_thc_hid intel_quicki2c intel_quickspi intel_ish_hid amd_sfh_hid \
         usbhid hid_generic hid_multitouch hid_elan hid_alps hid_rmi hid_asus hid_lenovo hid_ite \
         i2c_hid i2c_hid_acpi elan_i2c synaptics_i2c cyapa bcm5974 \
         rmi_core rmi_i2c rmi_smbus rmi_spi rmi_f03 rmi_f11 rmi_f12 rmi_f30 rmi_f34 rmi_f54 rmi_f55 \
         serio_raw i8042 psmouse evdev uinput; do
    modprobe -q "$m" 2>/dev/null || true
done

probe_modalias_buses

if command -v udevadm >/dev/null 2>&1; then
    for sub in pinctrl acpi platform i2c spi hid serio input pci usb block sound hdaudio bluetooth backlight; do
        udevadm trigger --subsystem-match="$sub" --action=add 2>/dev/null || true
    done
    udevadm settle --timeout=4 2>/dev/null || true
fi

[ -e /dev/fuse ] && chmod 666 /dev/fuse 2>/dev/null || true
[ -d /dev/dri ] && chmod 666 /dev/dri/* 2>/dev/null || true
for bl in /sys/class/backlight/*/brightness; do
    [ -e "$bl" ] || continue
    chgrp video "$bl" 2>/dev/null || true
    chmod 664 "$bl" 2>/dev/null || true
done

load_audio_hw
load_bt_hw

if [ -f /usr/share/applications/flatos-installer.desktop ]; then
    sed -i '/^NoDisplay=/d' /usr/share/applications/flatos-installer.desktop 2>/dev/null || true
    if grep -qE '(^|[[:space:]])(flatos_frugal=|flatos_root=)' /proc/cmdline 2>/dev/null \
        || [ -f /etc/flatos-root-uuid ] \
        || [ -f /mnt/flatos-disk/flatos/.frugal-uuid ]; then
        printf 'NoDisplay=true\n' >> /usr/share/applications/flatos-installer.desktop 2>/dev/null || true
    fi
fi
sys_kdevs=""
for mp in /mnt/flatos-disk /boot; do
    d=$(awk -v m="$mp" '$2==m && $1~/^\/dev\//{print $1; exit}' /proc/mounts 2>/dev/null || true)
    [ -n "$d" ] && sys_kdevs="${sys_kdevs:+${sys_kdevs}|}$(basename "$d")"
done
if [ -n "$sys_kdevs" ]; then
    mkdir -p /run/udev/rules.d
    printf 'KERNEL=="%s", ENV{UDISKS_IGNORE}="1"\n' "$sys_kdevs" > /run/udev/rules.d/90-flatos-sysmounts.rules
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload 2>/dev/null || true
        udevadm trigger --subsystem-match=block --action=change 2>/dev/null || true
    fi
fi
exit 0
HW_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-hw-init"

    # --- Bootsplash Grafico en Consola (barra de porcentaje hasta llegar al desktop) ---
    sudo tee "$rootfs/usr/local/bin/flatos-bootsplash" >/dev/null <<'SPLASH_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

if grep -qE '(^|[[:space:]])(loglevel=[4-9]|systemd\.show_status=true)' /proc/cmdline 2>/dev/null; then
    exit 0
fi
[ -c /dev/tty1 ] || exit 0
[ -e /tmp/.flatos-boot-done ] || [ -e /run/flatos-boot-done ] && exit 0

if [ ! -S /tmp/.X11-unix/X0 ]; then
    command -v chvt >/dev/null 2>&1 && chvt 1 2>/dev/null || true
fi
printf '\033[?25l\033[2J\033[H' > /dev/tty1 2>/dev/null || exit 0

draw_bar() {
    pct="$1"
    [ "$pct" -lt 0 ] 2>/dev/null && pct=0
    [ "$pct" -gt 100 ] 2>/dev/null && pct=100
    cols=$(stty size < /dev/tty1 2>/dev/null | awk '{print $2}')
    rows=$(stty size < /dev/tty1 2>/dev/null | awk '{print $1}')
    [ -z "$cols" ] || [ "$cols" -lt 40 ] 2>/dev/null && cols=80
    [ -z "$rows" ] || [ "$rows" -lt 12 ] 2>/dev/null && rows=25
    mid_r=$((rows / 2))
    bw=40
    [ "$cols" -lt 52 ] && bw=$((cols - 12))
    fill=$((pct * bw / 100))
    empty=$((bw - fill))
    bar=""
    i=0
    while [ "$i" -lt "$fill" ]; do
        bar="${bar}#"
        i=$((i + 1))
    done
    sp=""
    j=0
    while [ "$j" -lt "$empty" ]; do
        sp="${sp}-"
        j=$((j + 1))
    done
    pad_t=$(( (cols - 16) / 2 ))
    pad_b=$(( (cols - bw - 9) / 2 ))
    [ "$pad_t" -lt 1 ] && pad_t=1
    [ "$pad_b" -lt 1 ] && pad_b=1
    printf '\033[%d;%dH\033[1;36mFlatOS\033[0m\033[%d;%dH[\033[1;32m%s\033[0;90m%s\033[0m] %3d%%' \
        "$((mid_r - 1))" "$pad_t" "$((mid_r + 1))" "$pad_b" "$bar" "$sp" "$pct" > /dev/tty1 2>/dev/null || true
}

pct=58
draw_bar "$pct"
tick=0
while [ ! -e /tmp/.flatos-boot-done ] && [ ! -e /run/flatos-boot-done ] && [ "$tick" -lt 200 ]; do
    sleep 0.25
    tick=$((tick + 1))
    if [ -S /tmp/.X11-unix/X0 ]; then
        pct=94
    elif [ "$pct" -lt 88 ]; then
        pct=$((pct + 2))
    fi
    draw_bar "$pct"
done

if [ -e /tmp/.flatos-boot-done ] || [ -e /run/flatos-boot-done ]; then
    draw_bar 100
    sleep 0.15
fi
printf '\033[2J\033[H\033[?25h' > /dev/tty1 2>/dev/null || true
exit 0
SPLASH_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-bootsplash"

    # --- Servicio Fluxbox Desktop (systemd, auto-fallback Xorg, multi-usuario) ---
    sudo tee "$rootfs/usr/local/bin/flatos-session-start" >/dev/null <<'DESK_EOF'
#!/bin/sh
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

rm -f /run/nologin /tmp/.flatos-boot-done /run/flatos-boot-done 2>/dev/null || true

DESKTOP_USER=$(cat /etc/flatos-autologin 2>/dev/null | tr -d '[:space:]')
[ -z "$DESKTOP_USER" ] && DESKTOP_USER="flatos"
id "$DESKTOP_USER" >/dev/null 2>&1 || DESKTOP_USER="root"
USER_HOME=$(awk -F: -v u="$DESKTOP_USER" '$1==u{print $6}' /etc/passwd)
[ -z "$USER_HOME" ] && USER_HOME="/root"

if [ ! -f "$USER_HOME/.xinitrc" ] && [ -d /etc/skel ]; then
    cp -a /etc/skel/. "$USER_HOME/" 2>/dev/null || true
    sed -i "s|/root|${USER_HOME}|g" "$USER_HOME/.config/gtk-3.0/bookmarks" "$USER_HOME/.fluxbox/init" 2>/dev/null || true
    chown -R "$DESKTOP_USER:$DESKTOP_USER" "$USER_HOME" 2>/dev/null || true
fi

mkdir -p /tmp /tmp/.X11-unix "/tmp/runtime-$DESKTOP_USER" /etc/X11
chmod 1777 /tmp /tmp/.X11-unix
chmod 700 "/tmp/runtime-$DESKTOP_USER"
chown "$DESKTOP_USER:$DESKTOP_USER" "/tmp/runtime-$DESKTOP_USER" 2>/dev/null || true

printf 'allowed_users=anybody\nneeds_root_rights=yes\n' > /etc/X11/Xwrapper.config

XORG_BIN="/usr/bin/Xorg"
[ -x "$XORG_BIN" ] || XORG_BIN="/usr/lib/xorg/Xorg"

XORG_PID=""
cleanup_xorg() {
    killall -q fluxbox tint2 conky pulseaudio cbatticon xterm flatos-bootsplash 2>/dev/null || true
    [ -n "${XORG_PID:-}" ] && kill "$XORG_PID" 2>/dev/null || true
    sleep 0.3
    killall -q Xorg 2>/dev/null || true
    rm -f /tmp/.X0-lock /tmp/.X11-unix/X0 2>/dev/null || true
}
trap cleanup_xorg EXIT INT TERM

try_start_xorg() {
    x_conf="${1:-}"
    rm -f /tmp/.X0-lock /tmp/.X11-unix/X0 2>/dev/null || true
    mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix
    command -v chvt >/dev/null 2>&1 && chvt 7 2>/dev/null || true
    if [ -n "$x_conf" ]; then
        "$XORG_BIN" :0 vt7 -nolisten tcp -ac -noreset -config "$x_conf" >>/tmp/flatos-xorg.log 2>&1 &
    else
        "$XORG_BIN" :0 vt7 -nolisten tcp -ac -noreset >/tmp/flatos-xorg.log 2>&1 &
    fi
    XORG_PID=$!
    w=0
    while [ ! -S /tmp/.X11-unix/X0 ] && [ "$w" -lt 75 ]; do
        kill -0 "$XORG_PID" 2>/dev/null || break
        sleep 0.2
        w=$((w + 1))
    done
    if [ -S /tmp/.X11-unix/X0 ] && kill -0 "$XORG_PID" 2>/dev/null; then
        sleep 0.4
        if [ -S /tmp/.X11-unix/X0 ] && kill -0 "$XORG_PID" 2>/dev/null; then
            return 0
        fi
    fi
    kill "$XORG_PID" 2>/dev/null || true
    XORG_PID=""
    rm -f /tmp/.X0-lock /tmp/.X11-unix/X0 2>/dev/null || true
    return 1
}

if ! try_start_xorg ""; then
    cat <<'KMS_SW_EOF' > /tmp/flatos-xorg-kms-sw.conf
Section "Module"
    Disable "glamoregl"
EndSection
Section "Device"
    Identifier "FlatOSKMS"
    Driver "modesetting"
    Option "AccelMethod" "none"
    Option "SWcursor" "true"
EndSection
Section "Screen"
    Identifier "Screen0"
    Device "FlatOSKMS"
EndSection
KMS_SW_EOF
    if ! try_start_xorg "/tmp/flatos-xorg-kms-sw.conf"; then
        printf 'Section "Device"\n    Identifier "FlatOSFB"\n    Driver "fbdev"\nEndSection\nSection "Screen"\n    Identifier "Screen0"\n    Device "FlatOSFB"\nEndSection\n' > /tmp/flatos-xorg-fbdev.conf
        if ! try_start_xorg "/tmp/flatos-xorg-fbdev.conf"; then
            printf 'Section "Device"\n    Identifier "FlatOSVESA"\n    Driver "vesa"\nEndSection\nSection "Screen"\n    Identifier "Screen0"\n    Device "FlatOSVESA"\nEndSection\n' > /tmp/flatos-xorg-vesa.conf
            try_start_xorg "/tmp/flatos-xorg-vesa.conf" || true
        fi
    fi
fi

open_tty1_rescue() {
    touch /tmp/.flatos-boot-done /run/flatos-boot-done 2>/dev/null || true
    systemctl stop flatos-bootsplash.service 2>/dev/null || true
    cleanup_xorg
    command -v chvt >/dev/null 2>&1 && chvt 1 2>/dev/null || true
    if [ -c /dev/tty1 ]; then
        printf '\033[?25h\033[0m' > /dev/tty1 2>/dev/null || true
        command -v kbd_mode >/dev/null 2>&1 && kbd_mode -a </dev/tty1 2>/dev/null || true
        stty sane </dev/tty1 2>/dev/null || true
        {
            echo ""
            echo "=== FlatOS: Graphical desktop failed to start ==="
            echo "--- /tmp/flatos-xorg.log ---"
            tail -n 20 /tmp/flatos-xorg.log 2>/dev/null || true
            echo "--- /tmp/fluxbox-${DESKTOP_USER}.log ---"
            tail -n 15 "/tmp/fluxbox-${DESKTOP_USER}.log" 2>/dev/null || true
            echo "Opening rescue shell on tty1..."
        } > /dev/tty1 2>/dev/null || true
        if command -v setsid >/dev/null 2>&1; then
            setsid -cw /bin/sh </dev/tty1 >/dev/tty1 2>&1 || setsid -w /bin/sh </dev/tty1 >/dev/tty1 2>&1 || true
        else
            /bin/sh </dev/tty1 >/dev/tty1 2>&1 || true
        fi
    fi
}

if [ ! -S /tmp/.X11-unix/X0 ]; then
    open_tty1_rescue
    exit 0
fi

command -v chvt >/dev/null 2>&1 && chvt 7 2>/dev/null || true

start_ts=$(date +%s 2>/dev/null || echo 0)
if [ "$DESKTOP_USER" = "root" ]; then
    HOME=/root USER=root DISPLAY=:0 XDG_RUNTIME_DIR=/tmp/runtime-root sh /root/.xinitrc
elif command -v runuser >/dev/null 2>&1; then
    runuser -u "$DESKTOP_USER" -- env HOME="$USER_HOME" USER="$DESKTOP_USER" DISPLAY=:0 XDG_RUNTIME_DIR="/tmp/runtime-$DESKTOP_USER" sh "$USER_HOME/.xinitrc"
else
    su -s /bin/bash "$DESKTOP_USER" -c "export HOME='$USER_HOME' USER='$DESKTOP_USER' DISPLAY=:0 XDG_RUNTIME_DIR='/tmp/runtime-$DESKTOP_USER'; exec sh '$USER_HOME/.xinitrc'"
fi
rc=$?
end_ts=$(date +%s 2>/dev/null || echo 0)
cleanup_xorg
if [ "$rc" -ne 0 ] && [ $((end_ts - start_ts)) -lt 10 ]; then
    open_tty1_rescue
    exit 0
fi
exit "$rc"
DESK_EOF
    sudo chmod 755 "$rootfs/usr/local/bin/flatos-session-start"

    # Registrar unidades systemd y acelerar arranque Live/Instalado
    sudo mkdir -p "$rootfs/etc/systemd/system/multi-user.target.wants"
    sudo tee "$rootfs/etc/systemd/system/flatos-bootsplash.service" >/dev/null <<'USPLASH_EOF'
[Unit]
Description=FlatOS Boot Progress Bar
DefaultDependencies=no
After=systemd-udevd.service local-fs.target
Before=flatos-desktop.service
Conflicts=getty@tty1.service

[Service]
Type=simple
ExecStart=/usr/local/bin/flatos-bootsplash
StandardInput=null
StandardOutput=null
StandardError=null

[Install]
WantedBy=multi-user.target
USPLASH_EOF

    sudo tee "$rootfs/etc/systemd/system/flatos-hw.service" >/dev/null <<'UHW_EOF'
[Unit]
Description=FlatOS Hardware Drivers Coldplug
DefaultDependencies=no
After=systemd-udevd.service local-fs.target
Before=NetworkManager.service bluetooth.service flatos-desktop.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/flatos-hw-init

[Install]
WantedBy=multi-user.target
UHW_EOF

    sudo tee "$rootfs/etc/systemd/system/flatos-zram.service" >/dev/null <<'UZRAM_EOF'
[Unit]
Description=FlatOS ZRAM Compressed Swap
After=local-fs.target flatos-hw.service
Before=flatos-desktop.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/flatos-zram-start start
ExecStop=/usr/local/bin/flatos-zram-start stop

[Install]
WantedBy=multi-user.target
UZRAM_EOF

    sudo tee "$rootfs/etc/systemd/system/flatos-desktop.service" >/dev/null <<'UDESK_EOF'
[Unit]
Description=FlatOS Fluxbox Desktop
After=systemd-user-sessions.service systemd-logind.service systemd-tmpfiles-setup.service dbus.service flatos-hw.service flatos-zram.service
Wants=dbus.service NetworkManager.service
Conflicts=getty@tty1.service
StartLimitIntervalSec=30
StartLimitBurst=2

[Service]
Type=simple
ExecStart=/usr/local/bin/flatos-session-start
Restart=on-failure
RestartSec=3
StandardInput=null
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UDESK_EOF

    for unit in flatos-bootsplash.service flatos-hw.service flatos-zram.service flatos-desktop.service; do
        sudo ln -sf "/etc/systemd/system/$unit" "$rootfs/etc/systemd/system/multi-user.target.wants/$unit"
    done
    if [ -e "$rootfs/lib/systemd/system/NetworkManager.service" ] || [ -e "$rootfs/usr/lib/systemd/system/NetworkManager.service" ]; then
        sudo ln -sf /lib/systemd/system/NetworkManager.service "$rootfs/etc/systemd/system/multi-user.target.wants/NetworkManager.service"
    fi
    if [ -e "$rootfs/lib/systemd/system/bluetooth.service" ]; then
        sudo mkdir -p "$rootfs/etc/systemd/system/bluetooth.target.wants"
        sudo ln -sf /lib/systemd/system/bluetooth.service "$rootfs/etc/systemd/system/bluetooth.target.wants/bluetooth.service"
        sudo ln -sf /lib/systemd/system/bluetooth.service "$rootfs/etc/systemd/system/multi-user.target.wants/bluetooth.service"
    elif [ -e "$rootfs/usr/lib/systemd/system/bluetooth.service" ]; then
        sudo mkdir -p "$rootfs/etc/systemd/system/bluetooth.target.wants"
        sudo ln -sf /usr/lib/systemd/system/bluetooth.service "$rootfs/etc/systemd/system/bluetooth.target.wants/bluetooth.service"
        sudo ln -sf /usr/lib/systemd/system/bluetooth.service "$rootfs/etc/systemd/system/multi-user.target.wants/bluetooth.service"
    fi
    sudo mkdir -p "$rootfs/etc/systemd/system/sysinit.target.wants"
    if [ -e "$rootfs/usr/lib/systemd/system/systemd-timesyncd.service" ]; then
        sudo ln -sf /usr/lib/systemd/system/systemd-timesyncd.service "$rootfs/etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service"
    elif [ -e "$rootfs/lib/systemd/system/systemd-timesyncd.service" ]; then
        sudo ln -sf /lib/systemd/system/systemd-timesyncd.service "$rootfs/etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service"
    fi
    sudo ln -sf /lib/systemd/system/multi-user.target "$rootfs/etc/systemd/system/default.target"
    for masked in getty@tty1.service systemd-udev-settle.service NetworkManager-wait-online.service systemd-networkd-wait-online.service apt-daily.timer apt-daily-upgrade.timer; do
        sudo ln -sf /dev/null "$rootfs/etc/systemd/system/$masked"
    done

    # Poblar /etc/skel y usuario por defecto /home/flatos desde la plantilla de escritorio
    sudo mkdir -p "$rootfs/etc/skel" "$rootfs/home/flatos"
    for item in .fluxbox .config .gtkrc-2.0 .xinitrc AppImages .local; do
        if [ -e "$rootfs/root/$item" ]; then
            sudo rm -rf "$rootfs/etc/skel/$item" "$rootfs/home/flatos/$item"
            sudo cp -a "$rootfs/root/$item" "$rootfs/etc/skel/$item"
            sudo cp -a "$rootfs/root/$item" "$rootfs/home/flatos/$item"
        fi
    done
    sudo sed -i 's|/root|/home/flatos|g' \
        "$rootfs/home/flatos/.config/gtk-3.0/bookmarks" \
        "$rootfs/home/flatos/.fluxbox/init" 2>/dev/null || true

    # Actualizar base MIME, .desktop, iconos SVG y permisos de /home/flatos
    sudo ${chroot_prefix[@]+"${chroot_prefix[@]}"} chroot "$rootfs" /bin/bash -c '
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        chown -R flatos:flatos /home/flatos 2>/dev/null || true
        gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true
        gtk-update-icon-cache -f /usr/share/icons/Adwaita 2>/dev/null || true
        update-mime-database /usr/share/mime 2>/dev/null || true
        update-desktop-database /usr/share/applications 2>/dev/null || true
    ' || true
}

# --- 5. Generar Initramfs, SquashFS e ISO Hibrida (VirtualBox BIOS+UEFI) -----
build_iso_arch() {
    local arch="$1"
    local rootfs="$BUILD_DIR/rootfs-${arch}"
    local k_img k_lbl
    k_img="$(arch_kernel_image "$arch")"
    k_lbl="$(arch_kernel_label "$arch")"
    if [ ! -s "$k_img" ]; then
        echo "ERROR: No se encontro la imagen del kernel ($k_img)." >&2
        exit 1
    fi
    for req_bin in usr/bin/fluxbox usr/bin/tint2 usr/bin/pcmanfm usr/bin/yad usr/bin/xterm; do
        if [ ! -e "$rootfs/$req_bin" ]; then
            echo "ERROR: Falta /$req_bin en $rootfs. Ejecuta sin --skip-rootfs para reinstalar paquetes de escritorio." >&2
            exit 1
        fi
    done
    local initrd_dir="$BUILD_DIR/initrd-${arch}"
    local iso_stage="$BUILD_DIR/iso-${arch}"
    local iso_out="$OUT_DIR/${DISTRO_NAME}-debian${DEBIAN_VERSION}-k${k_lbl}-${arch}.iso"

    log "5/5 Empaquetando ISO bootable ($arch) -> $(basename "$iso_out")..."

    local bb_bin=""
    if [ -x "$rootfs/bin/busybox" ]; then
        bb_bin="$rootfs/bin/busybox"
    elif [ -x "$rootfs/usr/bin/busybox" ]; then
        bb_bin="$rootfs/usr/bin/busybox"
    else
        echo "ERROR: No se encontro busybox estatico en $rootfs." >&2
        exit 1
    fi

    sudo rm -rf "$initrd_dir"
    mkdir -p "$initrd_dir"/{bin,sbin,etc,proc,sys,dev,mnt/cdrom,mnt/iso_host,mnt/ro,mnt/rw,newroot}
    cp "$bb_bin" "$initrd_dir/bin/busybox"
    chmod 755 "$initrd_dir/bin/busybox"
    for cmd in sh mount umount mkdir sleep switch_root mdev ls cat echo chmod awk grep dmesg tail find tr mknod losetup blkid head printf sort uname cp wc mv rm touch; do
        ln -sf busybox "$initrd_dir/bin/$cmd"
    done
    printf 'iso9660\nvfat\nexfat\nntfs3\next4\next3\next2\nudf\nbtrfs\nxfs\nf2fs\n' > "$initrd_dir/etc/filesystems"

    # Si hay modulos .ko* (ej. kernel precompilado), resolver dependencias desde modules.dep en Bash puro sin find/awk
    local mod_root="" kver_dir="" mod_cand
    if [ -d "$rootfs/usr/lib/modules" ] && [ -n "$(ls -A "$rootfs/usr/lib/modules" 2>/dev/null || true)" ]; then
        mod_root="$rootfs/usr/lib/modules"
    elif [ -d "$rootfs/lib/modules" ] && [ -n "$(ls -A "$rootfs/lib/modules" 2>/dev/null || true)" ]; then
        mod_root="$rootfs/lib/modules"
    fi
    if [ -n "$mod_root" ]; then
        kver_dir="$(for mod_cand in "$mod_root"/*; do [ -d "$mod_cand" ] && basename "$mod_cand"; done | (sort -V 2>/dev/null || sort) | tail -n1 || true)"
    fi

    if [ -n "$kver_dir" ] && [ -f "$mod_root/$kver_dir/modules.dep" ]; then
        local mod_src="$mod_root/$kver_dir"
        local mod_dst="$initrd_dir/lib/modules/$kver_dir"
        local -A mod_deps=()
        local -A mod_need=()
        local -a mod_queue=()
        local mod_key dep_str dep_item qi cur_mod

        while IFS=':' read -r mod_key dep_str || [ -n "$mod_key" ]; do
            mod_key="${mod_key#"${mod_key%%[![:space:]]*}"}"
            mod_key="${mod_key%"${mod_key##*[![:space:]]}"}"
            [ -n "$mod_key" ] || continue
            mod_deps["$mod_key"]="$dep_str"
            case "$mod_key" in
                kernel/drivers/ata/*|kernel/drivers/nvme/*|kernel/drivers/mmc/*|\
                kernel/drivers/usb/common/*|kernel/drivers/usb/core/*|kernel/drivers/usb/host/*|kernel/drivers/usb/storage/*|\
                kernel/drivers/hid/*|kernel/drivers/input/serio/*|kernel/drivers/input/keyboard/*|\
                kernel/drivers/cdrom/*|kernel/drivers/virtio/*|\
                kernel/fs/squashfs/*|kernel/fs/overlayfs/*|kernel/fs/isofs/*|kernel/fs/fat/*|kernel/fs/nls/*|\
                kernel/fs/exfat/*|kernel/fs/ntfs3/*|kernel/fs/ext4/*|kernel/fs/jbd2/*|\
                kernel/fs/btrfs/*|kernel/fs/xfs/*|kernel/fs/f2fs/*|kernel/fs/fuse/*|kernel/fs/udf/*|\
                kernel/drivers/block/loop*|kernel/drivers/md/dm-mod*|\
                kernel/drivers/scsi/scsi_mod*|kernel/drivers/scsi/scsi_common*|\
                kernel/drivers/scsi/sd_mod*|kernel/drivers/scsi/sr_mod*|kernel/drivers/scsi/sg*|\
                kernel/drivers/scsi/virtio_scsi*|kernel/drivers/scsi/vmw_pvscsi*|kernel/drivers/scsi/hv_storvsc*|\
                kernel/fs/mbcache*)
                    if [ -z "${mod_need[$mod_key]+x}" ]; then
                        mod_need["$mod_key"]=1
                        mod_queue+=("$mod_key")
                    fi
                    ;;
            esac
        done < "$mod_src/modules.dep"

        qi=0
        while [ "$qi" -lt "${#mod_queue[@]}" ]; do
            cur_mod="${mod_queue[$qi]}"
            qi=$((qi + 1))
            for dep_item in ${mod_deps["$cur_mod"]-}; do
                if [ -n "$dep_item" ] && [ -z "${mod_need[$dep_item]+x}" ]; then
                    mod_need["$dep_item"]=1
                    mod_queue+=("$dep_item")
                fi
            done
        done

        if [ "${#mod_queue[@]}" -gt 0 ]; then
            mkdir -p "$mod_dst"

            local kmod_rel=""
            if [ -x "$rootfs/usr/bin/kmod" ]; then
                kmod_rel="/usr/bin/kmod"
            elif [ -x "$rootfs/bin/kmod" ]; then
                kmod_rel="/bin/kmod"
            fi
            if [ -n "$kmod_rel" ]; then
                get_chroot_prefix_for_arch "$arch"
                cp -L "$rootfs$kmod_rel" "$initrd_dir/bin/kmod"
                chmod 755 "$initrd_dir/bin/kmod"
                ln -sf ../bin/kmod "$initrd_dir/sbin/modprobe"
                ln -sf ../bin/kmod "$initrd_dir/sbin/insmod"
                ln -sf ../bin/kmod "$initrd_dir/sbin/lsmod"
                ln -sf ../bin/kmod "$initrd_dir/sbin/depmod"

                local lib_list so_path real_so
                lib_list="$(sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$rootfs" ldd "$kmod_rel" 2>/dev/null \
                    | grep -oE '/[^[:space:]]+' | sort -u || true)"
                for so_path in $lib_list; do
                    real_so="$(sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$rootfs" readlink -f "$so_path" 2>/dev/null || echo "$so_path")"
                    if [ -f "$rootfs$real_so" ]; then
                        mkdir -p "$initrd_dir$(dirname "$so_path")"
                        cp -f "$rootfs$real_so" "$initrd_dir$so_path"
                        chmod 755 "$initrd_dir$so_path" 2>/dev/null || true
                    fi
                done
            fi

            local f_rel
            for f_rel in "${mod_queue[@]}"; do
                if [ -f "$mod_src/$f_rel" ] && [ ! -f "$mod_dst/$f_rel" ]; then
                    mkdir -p "$mod_dst/$(dirname "$f_rel")"
                    cp -a "$mod_src/$f_rel" "$mod_dst/$f_rel"
                fi
            done

            local meta
            for meta in modules.order modules.builtin modules.builtin.modinfo modules.builtin.bin; do
                [ -f "$mod_src/$meta" ] && cp -a "$mod_src/$meta" "$mod_dst/"
            done

            get_chroot_prefix_for_arch "$arch"
            sudo mkdir -p "$rootfs/tmp/_initrd_depmod"
            sudo mount --bind "$initrd_dir" "$rootfs/tmp/_initrd_depmod"
            ACTIVE_MOUNTS+=("$rootfs/tmp/_initrd_depmod")
            sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$rootfs" /sbin/depmod -a -b /tmp/_initrd_depmod "$kver_dir" 2>/dev/null \
                || sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$rootfs" /usr/sbin/depmod -a -b /tmp/_initrd_depmod "$kver_dir" 2>/dev/null \
                || true
            cleanup_mounts
            sudo rmdir "$rootfs/tmp/_initrd_depmod" 2>/dev/null || true
        fi
    fi

    cat <<'INIT_EOF' > "$initrd_dir/init"
#!/bin/sh
export PATH=/bin:/sbin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mkdir -p /dev/pts /mnt/cdrom /mnt/iso_host /mnt/ro /mnt/rw /newroot

DIAG=0
TORAM=0
ROOT_UUID=""
FRUGAL_UUID=""
ISO_HINT=""
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        loglevel=[4-9]|systemd.show_status=true) DIAG=1 ;;
        flatos_toram=1|toram) TORAM=1 ;;
        flatos_root=*)        ROOT_UUID="${arg#flatos_root=}" ;;
        flatos_frugal=*)      FRUGAL_UUID="${arg#flatos_frugal=}" ;;
        flatos_iso=*)         ISO_HINT="${arg#flatos_iso=}" ;;
        findiso=*)            ISO_HINT="${arg#findiso=}" ;;
        iso-scan/filename=*)  ISO_HINT="${arg#iso-scan/filename=}" ;;
    esac
done

splash_pct() {
    [ "$DIAG" -eq 0 ] || return 0
    [ -c /dev/tty1 ] || return 0
    pct="$1"
    [ "$pct" -lt 0 ] 2>/dev/null && pct=0
    [ "$pct" -gt 100 ] 2>/dev/null && pct=100
    bw=40
    fill=$((pct * bw / 100))
    empty=$((bw - fill))
    bar=""
    i=0
    while [ "$i" -lt "$fill" ]; do
        bar="${bar}#"
        i=$((i + 1))
    done
    sp=""
    j=0
    while [ "$j" -lt "$empty" ]; do
        sp="${sp}-"
        j=$((j + 1))
    done
    printf '\033[11;32H\033[1;36mFlatOS\033[0m\033[13;15H[\033[1;32m%s\033[0;90m%s\033[0m] %3d%%' \
        "$bar" "$sp" "$pct" > /dev/tty1 2>/dev/null || true
}

splash_fail() {
    echo "7 4 1 7" > /proc/sys/kernel/printk 2>/dev/null || true
    [ -c /dev/tty1 ] && printf '\033[?25h\033[0m\n' > /dev/tty1 2>/dev/null || true
}

if [ "$DIAG" -eq 0 ]; then
    echo "0 0 0 0" > /proc/sys/kernel/printk 2>/dev/null || true
    [ -c /dev/tty1 ] && printf '\033[?25l\033[2J\033[H' > /dev/tty1 2>/dev/null || true
fi
splash_pct 5

load_init_modules() {
    [ -x /sbin/modprobe ] || return 0
    for m in loop squashfs overlay isofs vfat nls_cp437 nls_iso8859-1 nls_utf8 ext4 exfat ntfs3 \
             sd_mod sr_mod cdrom usb-storage uas xhci-pci xhci-hcd ehci-pci ehci-hcd \
             uhci-hcd ohci-hcd ahci ata_piix ata_generic nvme mmc_block sdhci-pci \
             virtio_blk virtio_scsi vmw_pvscsi hv_storvsc dm-mod usbhid hid-generic atkbd; do
        /sbin/modprobe -q "$m" 2>/dev/null || true
    done
    if [ -d /sys/devices ]; then
        find /sys/devices -name modalias -exec cat {} + 2>/dev/null | sort -u | while read -r ma; do
            [ -n "$ma" ] && /sbin/modprobe -q "$ma" 2>/dev/null || true
        done
    fi
}

splash_pct 14
load_init_modules
mdev -s 2>/dev/null || true
if [ -x /sbin/modprobe ]; then
    sleep 1
    load_init_modules
    mdev -s 2>/dev/null || true
fi
splash_pct 24

# Asegurar nodos loop0..loop7 disponibles
i=0
while [ "$i" -lt 8 ]; do
    [ -b "/dev/loop$i" ] || mknod -m 660 "/dev/loop$i" b 7 "$i" 2>/dev/null || true
    i=$((i + 1))
done

list_block_devs() {
    for d in /dev/sr* /dev/scd* /dev/dm-*; do
        [ -b "$d" ] && echo "$d"
    done
    awk 'NR>2 && $4!="" {print $4}' /proc/partitions 2>/dev/null | while read -r name; do
        case "$name" in
            loop*|ram*|zram*|dm-*|sr*|scd*|fd*) continue ;;
        esac
        [ -b "/dev/$name" ] && echo "/dev/$name"
    done
}

try_mount_ro() {
    dev="$1"
    mp="$2"
    for fs in iso9660 vfat exfat ntfs3 ext4 ext3 ext2 udf btrfs xfs f2fs; do
        mount -t "$fs" -o ro "$dev" "$mp" 2>/dev/null && return 0
    done
    mount -o ro "$dev" "$mp" 2>/dev/null && return 0
    return 1
}

try_mount_rw() {
    dev="$1"
    mp="$2"
    mount -o rw "$dev" "$mp" 2>/dev/null && return 0
    for fs in ext4 ext3 ext2 btrfs xfs f2fs; do
        mount -t "$fs" -o rw "$dev" "$mp" 2>/dev/null && return 0
    done
    return 1
}

if [ -n "$FRUGAL_UUID" ]; then
    [ "$DIAG" -eq 1 ] && echo "Starting FlatOS (Frugal SquashFS)..."
    FOUND_FRUG=0
    mkdir -p /mnt/disk
    t=1
    while [ "$t" -le 25 ]; do
        p=$((26 + t)); [ "$p" -gt 44 ] && p=44
        splash_pct "$p"
        mdev -s 2>/dev/null || true
        for dev in $(list_block_devs); do
            [ -b "$dev" ] || continue
            if try_mount_rw "$dev" /mnt/disk; then
                if [ -f /mnt/disk/flatos/.frugal-uuid ] && [ "$(cat /mnt/disk/flatos/.frugal-uuid 2>/dev/null)" = "$FRUGAL_UUID" ] && [ -f /mnt/disk/flatos/filesystem.squashfs ]; then
                    FOUND_FRUG=1
                    break 2
                fi
                umount /mnt/disk 2>/dev/null || true
            fi
        done
        sleep 1
        t=$((t + 1))
    done

    if [ "$FOUND_FRUG" -ne 1 ]; then
        splash_fail
        echo "ERROR: SquashFS installation not found ($FRUGAL_UUID)"
        cat /proc/partitions 2>/dev/null || true
        exec /bin/sh
    fi

    splash_pct 46
    TORAM_ACTIVE=0
    if [ "$TORAM" -eq 1 ]; then
        mem_kb=$(awk '/^MemTotal:/{print $2+0; exit}' /proc/meminfo 2>/dev/null || echo 0)
        sq_b=$(wc -c < /mnt/disk/flatos/filesystem.squashfs 2>/dev/null || echo 0)
        sq_kb=$((sq_b / 1024))
        if [ "$mem_kb" -gt $((sq_kb + 393216)) ] && [ "$sq_kb" -gt 1024 ]; then
            mkdir -p /mnt/toram
            if mount -t tmpfs -o "size=$((sq_kb + 16384))k" tmpfs /mnt/toram 2>/dev/null; then
                splash_pct 48
                if cp /mnt/disk/flatos/filesystem.squashfs /mnt/toram/filesystem.squashfs 2>/dev/null; then
                    splash_pct 52
                    if mount -t squashfs -o loop,ro /mnt/toram/filesystem.squashfs /mnt/ro 2>/dev/null; then
                        TORAM_ACTIVE=1
                    fi
                fi
                if [ "$TORAM_ACTIVE" -ne 1 ]; then
                    umount /mnt/toram 2>/dev/null || true
                fi
            fi
        fi
    fi

    if [ "$TORAM_ACTIVE" -ne 1 ]; then
        splash_pct 48
        if ! mount -t squashfs -o loop,ro /mnt/disk/flatos/filesystem.squashfs /mnt/ro; then
            splash_fail
            echo "ERROR: Failed to mount /mnt/disk/flatos/filesystem.squashfs."
            dmesg | tail -n 15 2>/dev/null || true
            exec /bin/sh
        fi
    fi

    mkdir -p /mnt/disk/flatos/save/upper
    mount -t tmpfs -o size=50% tmpfs /mnt/rw
    mkdir -p /mnt/rw/upper /mnt/rw/work
    if ! mount -t overlay overlay -o "lowerdir=/mnt/disk/flatos/save/upper:/mnt/ro,upperdir=/mnt/rw/upper,workdir=/mnt/rw/work" /newroot 2>/dev/null; then
        mount -t overlay overlay -o "lowerdir=/mnt/ro,upperdir=/mnt/rw/upper,workdir=/mnt/rw/work" /newroot
    fi
    mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/run /newroot/tmp \
             /newroot/mnt/flatos-disk /newroot/mnt/flatos-ram /newroot/mnt/flatos-ro /newroot/mnt/flatos-toram /newroot/var/lib/dbus
    chmod 1777 /newroot/tmp
    if [ ! -s /newroot/etc/machine-id ] && [ -r /proc/sys/kernel/random/uuid ]; then
        tr -d '-' < /proc/sys/kernel/random/uuid > /newroot/etc/machine-id 2>/dev/null || true
    fi
    if [ -s /newroot/etc/machine-id ] && [ ! -s /newroot/var/lib/dbus/machine-id ]; then
        cp /newroot/etc/machine-id /newroot/var/lib/dbus/machine-id 2>/dev/null || true
    fi
    splash_pct 55
    mount --move /proc /newroot/proc
    mount --move /sys /newroot/sys
    mount --move /dev /newroot/dev
    mount --move /mnt/ro /newroot/mnt/flatos-ro 2>/dev/null || true
    mount --move /mnt/disk /newroot/mnt/flatos-disk 2>/dev/null || true
    mount --move /mnt/rw /newroot/mnt/flatos-ram 2>/dev/null || true
    if [ "$TORAM_ACTIVE" -eq 1 ]; then
        mount --move /mnt/toram /newroot/mnt/flatos-toram 2>/dev/null || true
        : > /newroot/mnt/flatos-toram/.active 2>/dev/null || true
    fi
    exec switch_root /newroot /sbin/init
fi

if [ -n "$ROOT_UUID" ]; then
    [ "$DIAG" -eq 1 ] && echo "Starting FlatOS (Installed RW)..."
    FOUND_INST=0
    t=1
    while [ "$t" -le 25 ]; do
        p=$((26 + t)); [ "$p" -gt 44 ] && p=44
        splash_pct "$p"
        mdev -s 2>/dev/null || true
        for dev in $(list_block_devs); do
            [ -b "$dev" ] || continue
            if try_mount_ro "$dev" /mnt/ro; then
                if [ -f /mnt/ro/etc/flatos-root-uuid ] && [ "$(cat /mnt/ro/etc/flatos-root-uuid 2>/dev/null)" = "$ROOT_UUID" ]; then
                    umount /mnt/ro
                    if try_mount_rw "$dev" /newroot; then
                        FOUND_INST=1
                        break 2
                    fi
                fi
                umount /mnt/ro 2>/dev/null || true
            fi
        done
        sleep 1
        t=$((t + 1))
    done

    if [ "$FOUND_INST" -ne 1 ]; then
        splash_fail
        echo "ERROR: Installed root partition not found ($ROOT_UUID)"
        echo "=== /proc/partitions ==="
        cat /proc/partitions 2>/dev/null || true
        echo "=== Kernel messages ==="
        dmesg | tail -n 15 2>/dev/null || true
        exec /bin/sh
    fi

    splash_pct 55
    mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/run /newroot/tmp
    chmod 1777 /newroot/tmp
    mount --move /proc /newroot/proc
    mount --move /sys /newroot/sys
    mount --move /dev /newroot/dev
    exec switch_root /newroot /sbin/init
fi

[ "$DIAG" -eq 1 ] && echo "Starting FlatOS Live..."
FOUND=0
FOUND_ISO_HOST=0
SQ_REL=""

find_sq_in_dir() {
    base="$1"
    for rel in flatos/filesystem.squashfs FLATOS/FILESYSTEM.SQUASHFS flatos/FILESYSTEM.SQUASHFS; do
        if [ -f "${base}/${rel}" ]; then
            SQ_REL="$rel"
            return 0
        fi
    done
    return 1
}

try_iso_on_host() {
    cand_iso="$1"
    [ -f "$cand_iso" ] || return 1
    if mount -t iso9660 -o loop,ro "$cand_iso" /mnt/cdrom 2>/dev/null || mount -o loop,ro "$cand_iso" /mnt/cdrom 2>/dev/null; then
        if find_sq_in_dir /mnt/cdrom; then
            return 0
        fi
        umount /mnt/cdrom 2>/dev/null || true
    fi
    return 1
}

t=1
while [ "$t" -le 25 ]; do
    p=$((26 + t)); [ "$p" -gt 44 ] && p=44
    splash_pct "$p"
    [ "$t" -eq 2 ] || [ "$t" -eq 5 ] && load_init_modules
    mdev -s 2>/dev/null || true
    for dev in $(list_block_devs); do
        [ -b "$dev" ] || continue
        if try_mount_ro "$dev" /mnt/cdrom; then
            if find_sq_in_dir /mnt/cdrom; then
                FOUND=1
                [ "$DIAG" -eq 1 ] && echo "Live media found on $dev"
                break 2
            fi
            iso_match=""
            if [ -n "$ISO_HINT" ]; then
                hint_clean="${ISO_HINT#/}"
                if [ -f "/mnt/cdrom/$hint_clean" ]; then
                    iso_match="/mnt/iso_host/$hint_clean"
                elif [ "$t" -ge 2 ]; then
                    found_h=$(find /mnt/cdrom -maxdepth 3 -type f -name "$hint_clean" 2>/dev/null | head -n1)
                    [ -n "$found_h" ] && iso_match="/mnt/iso_host/${found_h#/mnt/cdrom/}"
                fi
            fi
            if [ -z "$iso_match" ] && [ "$t" -ge 3 ]; then
                found_f=$(find /mnt/cdrom -maxdepth 2 -type f -name 'FlatOS*.iso' 2>/dev/null | head -n1)
                [ -n "$found_f" ] && iso_match="/mnt/iso_host/${found_f#/mnt/cdrom/}"
            fi
            if [ -n "$iso_match" ]; then
                umount /mnt/cdrom 2>/dev/null || true
                if try_mount_ro "$dev" /mnt/iso_host; then
                    if try_iso_on_host "$iso_match"; then
                        FOUND=1
                        FOUND_ISO_HOST=1
                        [ "$DIAG" -eq 1 ] && echo "Live ISO found on $dev ($iso_match)"
                        break 2
                    fi
                    umount /mnt/iso_host 2>/dev/null || true
                fi
            else
                umount /mnt/cdrom 2>/dev/null || true
            fi
        fi
    done
    if [ "$DIAG" -eq 1 ]; then
        [ "$t" -eq 3 ] || [ "$t" -eq 8 ] || [ "$t" -eq 15 ] && echo "Waiting for USB/CD/NVMe device ($t/25)..."
    fi
    sleep 1
    t=$((t + 1))
done

if [ "$FOUND" -ne 1 ]; then
    splash_fail
    echo "ERROR: /flatos/filesystem.squashfs not found after 25s."
    echo "=== /proc/partitions ==="
    cat /proc/partitions 2>/dev/null || true
    echo "=== Kernel filesystems ==="
    cat /proc/filesystems 2>/dev/null | tr '\n' ' '
    echo ""
    echo "=== Recent kernel storage messages ==="
    dmesg 2>/dev/null | grep -iE 'usb|xhci|ehci|ohci|uhci|scsi|ata|ahci|sata|nvme|mmc|sr0|sd[a-z]|iso9660|squashfs|dm-' | tail -n 20 || true
    exec /bin/sh
fi

splash_pct 48
if ! mount -t squashfs -o loop,ro "/mnt/cdrom/${SQ_REL}" /mnt/ro; then
    splash_fail
    echo "ERROR: Failed to mount SquashFS /mnt/cdrom/${SQ_REL}."
    dmesg | tail -n 15 2>/dev/null || true
    exec /bin/sh
fi

mount -t tmpfs -o size=75% tmpfs /mnt/rw
mkdir -p /mnt/rw/upper /mnt/rw/work
mount -t overlay overlay -o lowerdir=/mnt/ro,upperdir=/mnt/rw/upper,workdir=/mnt/rw/work /newroot

mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/run /newroot/tmp /newroot/mnt/live-media /newroot/mnt/live-host /newroot/var/lib/dbus
chmod 1777 /newroot/tmp
if [ ! -s /newroot/etc/machine-id ] && [ -r /proc/sys/kernel/random/uuid ]; then
    tr -d '-' < /proc/sys/kernel/random/uuid > /newroot/etc/machine-id 2>/dev/null || true
fi
if [ -s /newroot/etc/machine-id ] && [ ! -s /newroot/var/lib/dbus/machine-id ]; then
    cp /newroot/etc/machine-id /newroot/var/lib/dbus/machine-id 2>/dev/null || true
fi
splash_pct 55
mount --move /proc /newroot/proc
mount --move /sys /newroot/sys
mount --move /dev /newroot/dev
[ "$FOUND_ISO_HOST" -eq 1 ] && mount --move /mnt/iso_host /newroot/mnt/live-host 2>/dev/null || true
mount --move /mnt/cdrom /newroot/mnt/live-media

exec switch_root /newroot /sbin/init
INIT_EOF
    chmod 755 "$initrd_dir/init"

    local use_chroot_pack=0
    if ! host_has_pack_tools; then
        use_chroot_pack=1
        warn "Faltan herramientas de empaquetado (mksquashfs/xorriso/grub-mkrescue) en el host; usando entorno Debian 13."
        prepare_debian_builder "$arch"
    fi

    sudo rm -rf "$iso_stage"
    mkdir -p "$iso_stage/boot/grub" "$iso_stage/flatos" "$BUILD_DIR/tmp" "$OUT_DIR"
    if [ "$use_chroot_pack" -eq 0 ]; then
        (cd "$initrd_dir" && find . | cpio -H newc -o --quiet | gzip -9 > "$iso_stage/boot/initramfs.gz")
    else
        sudo mkdir -p "$BUILDER_DIR/work/initrd" "$BUILDER_DIR/work/stage"
        mount_chroot_fs "$BUILDER_DIR"
        sudo mount --bind "$initrd_dir" "$BUILDER_DIR/work/initrd"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/initrd")
        sudo mount --bind "$iso_stage" "$BUILDER_DIR/work/stage"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/stage")
        sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$BUILDER_DIR" /bin/sh -e -c "
            export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
            cd /work/initrd && find . | cpio -H newc -o --quiet | gzip -9 > /work/stage/boot/initramfs.gz
        "
        cleanup_mounts
    fi

    cp "$k_img" "$iso_stage/boot/vmlinuz"

    # Eliminar simbolos de depuracion residuales, initrds redundantes, locales sobrantes y caches apt para mantener <1 GB
    sudo rm -f "$rootfs/lib/modules/"*/build "$rootfs/lib/modules/"*/source "$rootfs/usr/lib/modules/"*/build "$rootfs/usr/lib/modules/"*/source 2>/dev/null || true
    sudo rm -f "$rootfs/boot/initrd.img-"* "$rootfs/initrd.img"* 2>/dev/null || true
    if [ -d "$rootfs/usr/lib/modules" ] && command -v strip >/dev/null 2>&1; then
        sudo find "$rootfs/usr/lib/modules" -type f -name '*.ko' -exec strip --strip-debug {} + 2>/dev/null || true
    elif [ -d "$rootfs/lib/modules" ] && command -v strip >/dev/null 2>&1; then
        sudo find "$rootfs/lib/modules" -type f -name '*.ko' -exec strip --strip-debug {} + 2>/dev/null || true
    fi
    if [ -d "$rootfs/usr/share/locale" ]; then
        sudo find "$rootfs/usr/share/locale" -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name 'es*' ! -name 'pt*' ! -name 'fr*' ! -name 'de*' ! -name 'it*' ! -name 'nl*' ! -name 'pl*' ! -name 'tr*' ! -name 'ru*' ! -name 'locale.alias' -exec rm -rf {} + 2>/dev/null || true
    fi
    if [ -d "$rootfs/usr/share/help" ]; then
        sudo find "$rootfs/usr/share/help" -mindepth 1 -maxdepth 1 ! -name 'C' ! -name 'en*' ! -name 'es*' ! -name 'pt*' ! -name 'fr*' ! -name 'de*' ! -name 'it*' ! -name 'nl*' ! -name 'pl*' ! -name 'tr*' ! -name 'ru*' -exec rm -rf {} + 2>/dev/null || true
    fi
    if [ -d "$rootfs/usr/share/i18n/charmaps" ]; then
        sudo find "$rootfs/usr/share/i18n/charmaps" -mindepth 1 -maxdepth 1 ! -name 'UTF-8*' -exec rm -rf {} + 2>/dev/null || true
    fi
    if [ -d "$rootfs/usr/share/i18n/locales" ]; then
        sudo find "$rootfs/usr/share/i18n/locales" -mindepth 1 -maxdepth 1 ! -name 'en_*' ! -name 'es_*' ! -name 'pt_*' ! -name 'fr_*' ! -name 'de_*' ! -name 'it_*' ! -name 'nl_*' ! -name 'pl_*' ! -name 'tr_*' ! -name 'ru_*' ! -name 'i18n*' ! -name 'iso*' ! -name 'translit*' ! -name 'C' ! -name 'POSIX' -exec rm -rf {} + 2>/dev/null || true
    fi
    if [ -d "$rootfs/usr/share/X11/locale" ]; then
        sudo find "$rootfs/usr/share/X11/locale" -mindepth 1 -maxdepth 1 ! -name 'C' ! -name 'en_US.UTF-8' ! -name 'iso8859-1' ! -name 'compose.dir' ! -name 'locale.*' -exec rm -rf {} + 2>/dev/null || true
    fi
    sudo find "$rootfs/var/cache/apt/archives" -maxdepth 1 -type f -name '*.deb' -delete 2>/dev/null || true
    sudo rm -rf "$rootfs/var/lib/apt/lists/"* "$rootfs/var/cache/apt/"*.bin \
        "$rootfs/usr/share/man/"* "$rootfs/usr/share/doc/"* "$rootfs/usr/share/info/"* \
        "$rootfs/usr/share/gtk-doc/"* "$rootfs/usr/share/groff/"* "$rootfs/usr/share/lintian/"* \
        "$rootfs/usr/share/linda/"* "$rootfs/usr/share/zoneinfo/right" "$rootfs/usr/share/zoneinfo/posix" \
        "$rootfs/usr/share/bash-completion/"* "$rootfs/usr/share/zsh/"* "$rootfs/usr/share/fish/"* \
        "$rootfs/usr/share/icons/Adwaita/512x512" "$rootfs/usr/share/icons/Adwaita/256x256" \
        "$rootfs/usr/share/icons/Adwaita/96x96" "$rootfs/usr/share/icons/Adwaita/64x64" \
        "$rootfs/usr/share/icons/Adwaita/cursors" "$rootfs/usr/share/themes/HighContrast" \
        "$rootfs/usr/lib/firmware/nvidia" "$rootfs/usr/lib/firmware/netronome" "$rootfs/usr/lib/firmware/qlogic" \
        "$rootfs/usr/lib/firmware/mellanox" "$rootfs/usr/lib/firmware/liquidio" "$rootfs/usr/lib/firmware/qed" \
        "$rootfs/var/cache/debconf/"*-old "$rootfs/var/log/"*.log \
        "$rootfs/var/log/apt/"* 2>/dev/null || true

    local rootfs_kb rootfs_mb
    rootfs_kb="$(sudo du -sk --exclude="$rootfs/proc" --exclude="$rootfs/sys" --exclude="$rootfs/dev" \
        --exclude="$rootfs/tmp" --exclude="$rootfs/run" "$rootfs" 2>/dev/null | awk 'NR==1{print $1}' || true)"
    [ -z "$rootfs_kb" ] && rootfs_kb=900000
    rootfs_mb=$((rootfs_kb / 1024))
    printf '%s\n' "$rootfs_kb" | sudo tee "$rootfs/etc/flatos-rootfs-kb" >/dev/null

    local sq_out="$iso_stage/flatos/filesystem.squashfs"
    local sq_opts=(-comp xz -Xbcj x86 -b 1M -Xdict-size 100% -noappend -processors "$JOBS")
    if [ "$FAST_COMPACT" -eq 1 ]; then
        sq_opts=(-comp zstd -b 1M -noappend -processors "$JOBS")
    fi

    local iso_base
    iso_base="$(basename "$iso_out")"
    cat <<GRUB_EOF > "$iso_stage/boot/grub/grub.cfg"
set timeout=5
set default=0

menuentry "FlatOS ($arch) - Kernel $k_lbl" {
    linux /boot/vmlinuz flatos_iso=$iso_base quiet loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 consoleblank=0 selinux=0 apparmor=0
    initrd /boot/initramfs.gz
}

menuentry "FlatOS ($arch) - Safe Graphics (nomodeset)" {
    linux /boot/vmlinuz flatos_iso=$iso_base nomodeset quiet loglevel=0 rd.udev.log_level=0 udev.log_level=0 systemd.show_status=false rd.systemd.show_status=false vt.global_cursor_default=0 consoleblank=0 selinux=0 apparmor=0
    initrd /boot/initramfs.gz
}

menuentry "FlatOS ($arch) - Diagnostic Mode" {
    linux /boot/vmlinuz flatos_iso=$iso_base loglevel=6 systemd.show_status=true selinux=0 apparmor=0
    initrd /boot/initramfs.gz
}
GRUB_EOF

    sudo rm -f "$iso_out"
    log "Compactando rootfs (~${rootfs_mb} MB instalados) en filesystem.squashfs..."
    if [ "$use_chroot_pack" -eq 0 ]; then
        sudo mksquashfs "$rootfs" "$sq_out" "${sq_opts[@]}" \
            -e proc sys dev tmp run var/cache/apt/archives
        sudo chmod 644 "$sq_out"
        if [ ! -s "$sq_out" ]; then
            echo "ERROR: No se genero $sq_out" >&2
            df -h "$BUILD_DIR" "$OUT_DIR" /tmp >&2 || true
            exit 1
        fi
        ok "SquashFS compactado: $(du -h "$sq_out" | awk '{print $1}')"

        local sq_bytes xorriso_extra=(-volid "FLATOS")
        sq_bytes="$(stat -c%s "$sq_out" 2>/dev/null || echo 0)"
        [ "$sq_bytes" -ge 4000000000 ] && xorriso_extra+=(-iso-level 3)
        log "Generando imagen ISO hibrida BIOS+UEFI ($iso_base)..."
        TMPDIR="$BUILD_DIR/tmp" grub-mkrescue -o "$iso_out" "$iso_stage" -- "${xorriso_extra[@]}"
    else
        sudo mkdir -p "$BUILDER_DIR/work/rootfs" "$BUILDER_DIR/work/stage" "$BUILDER_DIR/work/out" "$BUILDER_DIR/work/tmp"
        mount_chroot_fs "$BUILDER_DIR"
        sudo mount --bind "$rootfs" "$BUILDER_DIR/work/rootfs"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/rootfs")
        sudo mount --bind "$iso_stage" "$BUILDER_DIR/work/stage"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/stage")
        sudo mount --bind "$OUT_DIR" "$BUILDER_DIR/work/out"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/out")
        sudo mount --bind "$BUILD_DIR/tmp" "$BUILDER_DIR/work/tmp"
        ACTIVE_MOUNTS+=("$BUILDER_DIR/work/tmp")
        sudo ${CHROOT_PFX[@]+"${CHROOT_PFX[@]}"} chroot "$BUILDER_DIR" /bin/bash -e -c "
            export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
            find /work/rootfs/usr/lib/modules /work/rootfs/lib/modules -type f -name '*.ko' -exec strip --strip-debug {} + 2>/dev/null || true
            mksquashfs /work/rootfs /work/stage/flatos/filesystem.squashfs ${sq_opts[*]} -e proc sys dev tmp run var/cache/apt/archives
            chmod 644 /work/stage/flatos/filesystem.squashfs
            sq_b=\$(stat -c%s /work/stage/flatos/filesystem.squashfs 2>/dev/null || echo 0)
            if [ \"\$sq_b\" -ge 4000000000 ]; then
                TMPDIR=/work/tmp grub-mkrescue -o '/work/out/${iso_base}' /work/stage -- -volid FLATOS -iso-level 3
            else
                TMPDIR=/work/tmp grub-mkrescue -o '/work/out/${iso_base}' /work/stage -- -volid FLATOS
            fi
        "
        cleanup_mounts
        ok "SquashFS compactado: $(du -h "$sq_out" 2>/dev/null | awk '{print $1}')"
    fi

    local sq_bytes iso_bytes
    sq_bytes="$(stat -c%s "$sq_out" 2>/dev/null || echo 0)"
    iso_bytes="$(stat -c%s "$iso_out" 2>/dev/null || echo 0)"
    if [ ! -s "$iso_out" ] || [ "$iso_bytes" -le "$sq_bytes" ]; then
        echo "ERROR: La ISO generada ($iso_out) esta incompleta (${iso_bytes} bytes vs SquashFS ${sq_bytes} bytes)." >&2
        df -h "$BUILD_DIR" "$OUT_DIR" /tmp >&2 || true
        ls -lh "$iso_stage/flatos" "$OUT_DIR" >&2 || true
        exit 1
    fi
    sudo rm -rf "$iso_stage"
    ok "ISO generada y verificada: $iso_out ($(du -h "$iso_out" | awk '{print $1}'))"
}

# --- Ejecucion principal todo-en-uno (solo si se invoca directamente) -------
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    resolve_arch_list
    if [ "$PACK_ONLY" -eq 1 ]; then
        log "=== FLATOS TODO-EN-UNO (MODO SOLO COMPACTAR) (${ARCH_LIST[*]}) ==="
        for arch in "${ARCH_LIST[@]}"; do
            rf="$BUILD_DIR/rootfs-${arch}"
            k_chk="$(arch_kernel_image "$arch")"
            if [ ! -f "$rf/etc/debian_version" ] || [ ! -s "$k_chk" ]; then
                echo "ERROR: Falta rootfs Debian 13 o imagen del kernel ($k_chk) para $arch en $BUILD_DIR." >&2
                exit 1
            fi
            build_iso_arch "$arch"
        done
    else
        log "=== FLATOS TODO-EN-UNO: DESCARGA + COMPILACION + ISO (${ARCH_LIST[*]}) ==="
        install_host_deps
        verify_debian_mirror
        prepare_kernel_source
        for arch in "${ARCH_LIST[@]}"; do
            if [ "$SKIP_KERNEL" -eq 0 ]; then
                compile_kernel_arch "$arch"
            fi
            if [ "$SKIP_ROOTFS" -eq 0 ]; then
                build_rootfs_arch "$arch"
            fi
            build_iso_arch "$arch"
        done
    fi

    log "Proceso completado. ISOs listas en: $OUT_DIR"
    ls -lh "$OUT_DIR"/*.iso
fi
