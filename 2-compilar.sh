#!/usr/bin/env bash
# ==============================================================================
# FlatOS - Paso 2 de 3: CONSTRUIR SISTEMA Y KERNEL
# - Por defecto compila el Kernel Linux 7.3.8 (32 y 64 bits) desde kernel.org
# - Construye y configura el RootFS completo de Debian 13 Trixie + Fluxbox + Apps
# Opciones utiles:
#   --arch x86 | x86_64 | both
#   --compile-kernel    Compila el kernel Linux 7.3.8 desde fuente (defecto)
#   --prebuilt-kernel   Descarga kernel ya compilado Debian (sin carga de CPU)
#   --clean-rootfs      Reconstruye el rootfs desde cero
#   --skip-kernel       Omite la compilacion del kernel
#   --skip-rootfs       Omite la construccion del rootfs
# ==============================================================================
set -Eeuo pipefail

STEP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=build-flatos.sh
source "$STEP_DIR/build-flatos.sh"

parse_flatos_args "$@"
resolve_arch_list

if [ "$KERNEL_MODE" = "compile" ]; then
    k_src="$CACHE_DIR/linux-${KERNEL_VERSION}"
    if [ ! -d "$k_src" ] || [ ! -f "$k_src/.extracted" ]; then
        echo "ERROR: No se encontro la fuente del kernel en $k_src." >&2
        echo "Ejecuta primero: bash 1-descargar.sh" >&2
        exit 1
    fi
fi

log "=== PASO 2/3: COMPILACION KERNEL ($KERNEL_VERSION) Y ROOTFS (${ARCH_LIST[*]}) ==="
for arch in "${ARCH_LIST[@]}"; do
    if [ "$KERNEL_MODE" = "compile" ]; then
        if [ "$SKIP_KERNEL" -eq 0 ]; then
            compile_kernel_arch "$arch"
        else
            ok "Compilacion de kernel omitida para $arch (--skip-kernel)."
        fi
    else
        compile_kernel_arch "$arch"
    fi

    if [ "$SKIP_ROOTFS" -eq 0 ]; then
        if [ "$KERNEL_MODE" = "compile" ]; then
            k_build="$BUILD_DIR/kernel-${arch}-${KERNEL_VERSION}"
            if [ ! -s "$k_build/arch/x86/boot/bzImage" ]; then
                echo "ERROR: No existe bzImage compilado para $arch en $k_build." >&2
                echo "Ejecuta sin --skip-kernel." >&2
                exit 1
            fi
        fi
        build_rootfs_arch "$arch"
    else
        ok "Construccion de rootfs omitida para $arch (--skip-rootfs)."
    fi
done

ok "Paso 2 completado. Kernel y RootFS listos en: $BUILD_DIR"
printf "\nSiguiente paso:\n  bash 3-compactar.sh"
[ "$TARGET_ARCH" != "both" ] && printf " --arch %s" "$TARGET_ARCH"
[ "$KERNEL_MODE" = "compile" ] && printf " --compile-kernel"
[ "$KERNEL_VERSION" != "7.3.8" ] && printf " --kernel %s" "$KERNEL_VERSION"
printf "\n\n"
