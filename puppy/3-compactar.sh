#!/usr/bin/env bash
# ==============================================================================
# FlatOS - Paso 3 de 3: COMPACTAR ISO (funciona 100% offline)
# - Genera initramfs.gz con soporte USB/SATA/NVMe/MMC/Ventoy
# - Limpia simbolos de depuracion en .ko, cache apt y manuales
# - Compacta el RootFS Debian 13 en filesystem.squashfs (xz o zstd con --fast)
# - Empaqueta y verifica la ISO hibrida BIOS+UEFI en out/
# Opciones utiles:
#   --arch x86 | x86_64 | both
#   --kernel 7.3.8
#   --fast              Usa compresion zstd (mucho mas rapida para pruebas)
# ==============================================================================
set -Eeuo pipefail

STEP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=build-flatos.sh
source "$STEP_DIR/build-flatos.sh"

parse_flatos_args "$@"
resolve_arch_list

log "=== PASO 3/3: COMPACTACION DE SQUASHFS E ISO (${ARCH_LIST[*]}) ==="
log "Espacio disponible antes de compactar:"
df -h "$BUILD_DIR" "$OUT_DIR" /tmp 2>/dev/null || true

for arch in "${ARCH_LIST[@]}"; do
    rf="$BUILD_DIR/rootfs-${arch}"
    k_img="$(arch_kernel_image "$arch")"
    if [ ! -s "$k_img" ]; then
        echo "ERROR: Falta imagen del kernel ($k_img)." >&2
        echo "Ejecuta primero: bash 2-compilar.sh --arch $arch" >&2
        exit 1
    fi
    if [ ! -f "$rf/etc/debian_version" ] || { [ ! -x "$rf/bin/busybox" ] && [ ! -x "$rf/usr/bin/busybox" ]; }; then
        echo "ERROR: Falta rootfs Debian 13 construido ($rf)." >&2
        echo "Ejecuta primero: bash 2-compilar.sh --arch $arch" >&2
        exit 1
    fi
    build_iso_arch "$arch"
done

log "Paso 3 completado. ISOs finales listas en: $OUT_DIR"
ls -lh "$OUT_DIR"/*.iso
