#!/usr/bin/env bash
# ==============================================================================
# FlatOS - Paso 1 de 3: DESCARGAR / VERIFICAR
# - Instala/verifica herramientas necesarias en Linux Mint / Ubuntu / Debian / Puppy
# - Verifica acceso al repositorio Debian 13 Trixie
# - Descarga y extrae la fuente del Kernel Linux 7.3.8 (o verifica APT si usas --prebuilt-kernel)
# ==============================================================================
set -Eeuo pipefail

STEP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=build-flatos.sh
source "$STEP_DIR/build-flatos.sh"

parse_flatos_args "$@"
resolve_arch_list

log "=== PASO 1/3: VERIFICACION DE DEPENDENCIAS, REPOSITORIOS DEBIAN Y KERNEL ==="
install_host_deps
verify_debian_mirror

prepare_kernel_source

ok "Paso 1 completado. Listo para construir en: $CACHE_DIR"
printf "\nSiguiente paso:\n  bash 2-compilar.sh"
[ "$TARGET_ARCH" != "both" ] && printf " --arch %s" "$TARGET_ARCH"
[ "$KERNEL_MODE" = "compile" ] && printf " --compile-kernel"
[ "$KERNEL_VERSION" != "7.3.8" ] && printf " --kernel %s" "$KERNEL_VERSION"
printf "\n\n"
