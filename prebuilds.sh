#!/usr/bin/env bash
#
# prebuilds.sh (BETA) — Prepara el equipo anfitrión para compilar CosmicOS
#
# Uso:
#   ./prebuilds.sh                       Informa de lo que falta y muestra el comando de instalación
#   ./prebuilds.sh --check               Solo comprueba (código de salida 1 si falta algo); para cosmic-build
#   ./prebuilds.sh --install             Instala los paquetes del sistema (pide confirmación)
#   ./prebuilds.sh --install --yes       Igual, sin confirmación
#   ./prebuilds.sh --install --dry-run   Muestra el comando sin ejecutarlo
#   ./prebuilds.sh --print-packages      Lista los paquetes de la distro detectada, uno por línea
#   ./prebuilds.sh --fetch-stub          Descarga el stub EFI de aarch64 (requiere hash fijado abajo)
#   ./prebuilds.sh --fetch-gnulib        Clona gnulib (espejo de GitHub) al commit que fija core/gcu-fc/GNULIB_COMMIT
#
# Estado por distro (beta):
#   Debian/Ubuntu (apt)  nombres validados contra el índice de Ubuntu 24.04 (apt-get -s)
#   Arch (pacman)        nombres según el conocimiento del autor; a probar en un Arch limpio
#   Fedora (dnf)         SIN VERIFICAR
#   Void (xbps)          SIN VERIFICAR
#   NixOS, Slackware, sistemas inmutables (Kinoite/Silverblue): no soportado todavía
#
# El script nunca llama a sudo por su cuenta fuera de --install y siempre muestra antes el comando.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${COSMIC_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

UKI_STUB_PATH="$ROOT_DIR/toolchain/uki/linuxaa64.efi.stub"
GNULIB_DIR="${GNULIB_SRCDIR:-$ROOT_DIR/out/cache/gnulib}"
GNULIB_COMMIT_FILE="$ROOT_DIR/core/gcu-fc/GNULIB_COMMIT"
GNULIB_URL="${GNULIB_URL:-https://github.com/coreutils/gnulib.git}"

# --- Stub EFI de aarch64 (no sale de ningún gestor de paquetes de x86) ---------------------------
# Se extrae del paquete systemd de Arch Linux ARM. El mirror borra versiones viejas, así que la URL
# puede dejar de existir: actualízala junto con el hash. Con el hash vacío NO se instala nada.
STUB_PKG_URL="http://mirror.archlinuxarm.org/aarch64/core/systemd-262.2-1-aarch64.pkg.tar.xz"
STUB_PKG_SHA256=""   # sha256sum del .pkg.tar.xz que descargaste y revisaste

# --- Paquetes por familia ----------------------------------------------------------------------
PKGS_pacman=(
    git curl base-devel ninja bc openssl libelf ccache lld cpio perl
    automake gettext gperf texinfo rsync
    erofs-utils dosfstools mtools util-linux
    qemu-system-aarch64 edk2-aarch64 go rustup
    aarch64-linux-gnu-gcc aarch64-linux-gnu-binutils aarch64-linux-gnu-glibc
    aarch64-linux-gnu-linux-api-headers
)
PKGS_apt=(
    git curl ca-certificates build-essential ninja-build bc flex bison libssl-dev libelf-dev
    ccache lld cpio perl autoconf gawk
    automake autopoint gettext gperf texinfo rsync
    erofs-utils dosfstools mtools fdisk
    qemu-system-arm qemu-efi-aarch64 golang-go repo rustup
    gcc-aarch64-linux-gnu g++-aarch64-linux-gnu binutils-aarch64-linux-gnu
    libc6-dev-arm64-cross libc6-arm64-cross libgcc-s1-arm64-cross
)
PKGS_dnf=(   # SIN VERIFICAR
    git curl make gcc gcc-c++ ninja-build bc flex bison openssl-devel elfutils-libelf-devel
    ccache lld autoconf gawk cpio perl
    automake gettext-devel gperf texinfo rsync
    erofs-utils dosfstools mtools util-linux
    qemu-system-aarch64 edk2-aarch64 golang
    gcc-aarch64-linux-gnu gcc-c++-aarch64-linux-gnu binutils-aarch64-linux-gnu
)
PKGS_xbps=(  # SIN VERIFICAR
    git curl make ninja bc flex bison openssl-devel elfutils-devel ccache lld autoconf gawk cpio perl
    automake gettext gettext-devel gperf texinfo rsync
    erofs-utils dosfstools mtools util-linux
    qemu-system-aarch64 go rustup cross-aarch64-linux-gnu
)

# --- Argumentos ----------------------------------------------------------------------------------
MODE="report"
ASSUME_YES=0
DRY_RUN=0

usage() { sed -n '3,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

for arg in "$@"; do
    case "$arg" in
        --check)          MODE="check" ;;
        --install)        MODE="install" ;;
        --print-packages) MODE="packages" ;;
        --fetch-stub)     MODE="stub" ;;
        --fetch-gnulib)   MODE="gnulib" ;;
        --yes|-y)         ASSUME_YES=1 ;;
        --dry-run)        DRY_RUN=1 ;;
        -h|--help)        usage; exit 0 ;;
        *) echo "Opción desconocida: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

# --- Utilidades ----------------------------------------------------------------------------------
if [ -t 1 ]; then C_OK=$'\033[32m'; C_BAD=$'\033[31m'; C_WARN=$'\033[33m'; C_OFF=$'\033[0m'
else C_OK=""; C_BAD=""; C_WARN=""; C_OFF=""; fi

MISSING=0
ok()   { printf '  %s✓%s %s\n' "$C_OK" "$C_OFF" "$1"; }
bad()  { printf '  %s✗%s %s\n' "$C_BAD" "$C_OFF" "$1"; MISSING=$((MISSING + 1)); }
note() { printf '    %s\n' "$1"; }
warn() { printf '%s! %s%s\n' "$C_WARN" "$1" "$C_OFF" >&2; }
die()  { printf '%s✗ %s%s\n' "$C_BAD" "$1" "$C_OFF" >&2; exit 1; }

need_cmd() {   # <etiqueta> <comando> [alternativas...]
    local label="$1" c; shift
    for c in "$@"; do
        if command -v "$c" >/dev/null 2>&1; then ok "$label"; return 0; fi
    done
    bad "$label (falta: $*)"
}

need_file() {  # <etiqueta> <ruta> [alternativas...]
    local label="$1" f; shift
    for f in "$@"; do
        if [ -e "$f" ]; then ok "$label"; return 0; fi
    done
    bad "$label (no encontrado: $1)"
}

detect_family() {
    if [ -n "${PREBUILDS_FAMILY:-}" ]; then echo "$PREBUILDS_FAMILY"; return; fi
    local ids=""
    if [ -r /etc/os-release ]; then
        ids=" $(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}") "
    fi
    case "$ids" in
        *" arch "*)                  echo pacman ;;
        *" debian "*|*" ubuntu "*)   echo apt ;;
        *" fedora "*|*" rhel "*)     echo dnf ;;
        *" void "*)                  echo xbps ;;
        *)                           echo unsupported ;;
    esac
}

# Directorio donde el compilador cruzado encuentra libc (portable entre distros)
cross_libdir() {
    local p
    p="$(aarch64-linux-gnu-gcc -print-file-name=libc.so.6 2>/dev/null)" || return 1
    [ "$p" != "libc.so.6" ] && [ -e "$p" ] || return 1
    dirname "$(realpath -s "$p")"
}

FAMILY="$(detect_family)"

case "$FAMILY" in pacman|apt|dnf|xbps) ;; *) FAMILY=unsupported ;; esac
if [ "$FAMILY" = "unsupported" ]; then
    die "Distribución no soportada todavía (beta). Soportadas: Arch, Debian/Ubuntu; en pruebas: Fedora, Void.
   Puedes definir PREBUILDS_FAMILY=pacman|apt|dnf|xbps para forzar una familia."
fi
if [ -e /run/ostree-booted ] && [ -z "${PREBUILDS_FAMILY:-}" ]; then
    die "Sistema inmutable (rpm-ostree) detectado. Usa una caja mutable: 'distrobox create --image fedora' o toolbox, y ejecuta esto dentro."
fi
case "$FAMILY" in dnf|xbps) warn "BETA: los nombres de paquete de '$FAMILY' están SIN VERIFICAR." ;; esac

declare -n PKGS="PKGS_$FAMILY"

if [ "$MODE" = "packages" ]; then
    printf '%s\n' "${PKGS[@]}"
    exit 0
fi

# --- Instalación del stub EFI ----------------------------------------------------------------------
fetch_stub() {
    local tmp pkg actual
    [ ! -f "$UKI_STUB_PATH" ] || { echo "Ya existe: $UKI_STUB_PATH"; return 0; }
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' RETURN
    pkg="$tmp/systemd.pkg.tar.xz"
    echo "Descargando $STUB_PKG_URL ..."
    curl -fL --retry 2 -o "$pkg" "$STUB_PKG_URL" || die "No se pudo descargar el paquete (¿la versión ya no está en el mirror?)"
    actual="$(sha256sum "$pkg" | cut -d' ' -f1)"
    if [ -z "$STUB_PKG_SHA256" ]; then
        echo "sha256 del paquete descargado: $actual"
        die "No hay hash fijado (STUB_PKG_SHA256 vacío); no instalo nada. Revisa el paquete y pega ese hash en el script."
    fi
    [ "$actual" = "$STUB_PKG_SHA256" ] || die "El hash no coincide (esperado $STUB_PKG_SHA256, obtenido $actual)"
    tar -xf "$pkg" -C "$tmp" usr/lib/systemd/boot/efi/linuxaa64.efi.stub
    mkdir -p "$(dirname "$UKI_STUB_PATH")"
    cp "$tmp/usr/lib/systemd/boot/efi/linuxaa64.efi.stub" "$UKI_STUB_PATH"
    echo "Stub instalado en $UKI_STUB_PATH"
}

if [ "$MODE" = "stub" ]; then fetch_stub; exit 0; fi

fetch_gnulib() {
    [ -f "$GNULIB_COMMIT_FILE" ] || die "Falta $GNULIB_COMMIT_FILE (¿hiciste 'repo sync' del grupo con core?)"
    local want have
    want="$(tr -d '[:space:]' < "$GNULIB_COMMIT_FILE")"
    have="$(git -C "$GNULIB_DIR" rev-parse HEAD 2>/dev/null || true)"
    if [ "$have" = "$want" ] && [ -x "$GNULIB_DIR/gnulib-tool" ]; then
        echo "gnulib ya está en $want ($GNULIB_DIR)"; return 0
    fi
    echo "Clonando gnulib $want en $GNULIB_DIR ..."
    rm -rf "$GNULIB_DIR"; mkdir -p "$GNULIB_DIR"
    git -C "$GNULIB_DIR" init -q
    git -C "$GNULIB_DIR" remote add origin "$GNULIB_URL"
    git -C "$GNULIB_DIR" fetch -q --depth 1 origin "$want" || die "No se pudo bajar el commit $want de $GNULIB_URL"
    git -C "$GNULIB_DIR" checkout -q FETCH_HEAD
    [ "$(git -C "$GNULIB_DIR" rev-parse HEAD)" = "$want" ] || die "El commit obtenido no coincide con $want"
    echo "gnulib listo en $GNULIB_DIR"
}

if [ "$MODE" = "gnulib" ]; then fetch_gnulib; exit 0; fi

# --- Comprobaciones ----------------------------------------------------------------------------------
run_checks() {
    echo "Herramientas base"
    need_cmd "git" git
    need_cmd "curl" curl
    need_cmd "repo (git-repo de Google)" repo
    need_cmd "make" make
    need_cmd "ninja" ninja
    need_cmd "ccache" ccache
    need_cmd "lld" ld.lld lld
    need_cmd "autoconf" autoconf
    need_cmd "automake (bootstrap de gcu-fc)" automake
    need_cmd "autopoint (bootstrap de gcu-fc)" autopoint
    need_cmd "gperf (bootstrap de gcu-fc)" gperf
    need_cmd "makeinfo/texinfo (bootstrap de gcu-fc)" makeinfo
    need_cmd "rsync" rsync
    need_cmd "gawk" gawk
    need_cmd "cpio" cpio
    need_cmd "perl" perl
    need_cmd "bc (kernel)" bc
    need_cmd "flex (kernel)" flex
    need_cmd "bison (kernel)" bison
    need_file "cabeceras de OpenSSL (kernel)" /usr/include/openssl/ssl.h
    need_file "cabeceras de libelf (kernel)" /usr/include/libelf.h /usr/include/elfutils/libelf.h

    echo "Compilador cruzado aarch64"
    need_cmd "aarch64-linux-gnu-gcc" aarch64-linux-gnu-gcc
    need_cmd "aarch64-linux-gnu-g++" aarch64-linux-gnu-g++
    need_cmd "aarch64-linux-gnu-objcopy" aarch64-linux-gnu-objcopy
    need_cmd "aarch64-linux-gnu-objdump" aarch64-linux-gnu-objdump
    need_cmd "aarch64-linux-gnu-readelf" aarch64-linux-gnu-readelf
    local libdir=""
    if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 && libdir="$(cross_libdir)"; then
        local l
        for l in ld-linux-aarch64.so.1 libc.so.6 libm.so.6 libgcc_s.so.1; do
            need_file "glibc cruzada: $l" "$libdir/$l"
        done
        note "(ruta detectada: $libdir)"
    else
        bad "glibc cruzada de aarch64 (el compilador no encuentra libc.so.6)"
    fi

    echo "Lenguajes"
    need_cmd "go" go
    need_cmd "rustup" rustup
    need_cmd "cargo" cargo
    if command -v rustup >/dev/null 2>&1; then
        if rustup target list --installed 2>/dev/null | grep -q '^aarch64-unknown-linux-gnu$'; then
            ok "target de Rust aarch64-unknown-linux-gnu"
        else
            bad "target de Rust aarch64-unknown-linux-gnu (se añade con: rustup target add aarch64-unknown-linux-gnu)"
        fi
    fi

    echo "Imágenes de disco"
    need_cmd "mkfs.erofs (erofs-utils)" mkfs.erofs
    need_cmd "mkfs.vfat (dosfstools)" mkfs.vfat
    need_cmd "mcopy (mtools)" mcopy
    need_cmd "mmd (mtools)" mmd
    need_cmd "sfdisk (util-linux/fdisk)" sfdisk

    echo "Pruebas en QEMU"
    need_cmd "qemu-system-aarch64" qemu-system-aarch64
    need_file "firmware UEFI de aarch64" \
        /usr/share/edk2/aarch64/QEMU_EFI.fd \
        /usr/share/qemu-efi-aarch64/QEMU_EFI.fd \
        /usr/share/AAVMF/AAVMF_CODE.fd \
        /usr/share/edk2/aarch64/QEMU_EFI-silent-pflash.raw

    echo "Piezas que no vienen de la distro"
    if [ -x "$GNULIB_DIR/gnulib-tool" ]; then
        ok "gnulib para gcu-fc ($GNULIB_DIR)"
    else
        bad "gnulib para gcu-fc (se obtiene con: toolchain/prebuilds.sh --fetch-gnulib)"
    fi
    if [ -f "$UKI_STUB_PATH" ]; then
        ok "stub EFI de aarch64 (toolchain/uki/linuxaa64.efi.stub)"
    else
        bad "stub EFI de aarch64 (se obtiene con: toolchain/prebuilds.sh --fetch-stub)"
    fi
}

install_packages() {
    local sudo_cmd=() cmd
    if [ "$(id -u)" -ne 0 ]; then sudo_cmd=(sudo); fi
    case "$FAMILY" in
        pacman) cmd=(pacman -S --needed) ;;
        apt)    cmd=(apt-get install -y) ;;
        dnf)    cmd=(dnf install -y) ;;
        xbps)   cmd=(xbps-install -S) ;;
    esac
    local full=("${sudo_cmd[@]}" "${cmd[@]}" "${PKGS[@]}")
    echo "Comando de instalación ($FAMILY):"
    printf '  %q' "${full[@]}"; echo
    if [ "$DRY_RUN" -eq 1 ]; then echo "(--dry-run: no se ejecuta)"; return 0; fi
    if [ "$MODE" != "install" ]; then return 0; fi
    if [ "$ASSUME_YES" -ne 1 ]; then
        read -r -p "¿Ejecutar ahora? [s/N] " ans
        case "$ans" in s|S|y|Y) ;; *) echo "Cancelado."; return 0 ;; esac
    fi
    if [ "$FAMILY" = "apt" ]; then "${sudo_cmd[@]}" apt-get update; fi
    "${full[@]}"
    if command -v rustup >/dev/null 2>&1 && ! rustup target list --installed 2>/dev/null | grep -q '^aarch64-unknown-linux-gnu$'; then
        rustup target add aarch64-unknown-linux-gnu
    fi
}

case "$MODE" in
    check)
        run_checks >/dev/null
        if [ "$MISSING" -ne 0 ]; then
            echo "prebuilds: faltan $MISSING requisitos (ejecuta toolchain/prebuilds.sh para ver el detalle)" >&2
            exit 1
        fi
        echo "prebuilds: todo en orden"
        ;;
    install)
        install_packages
        echo
        run_checks
        [ "$MISSING" -eq 0 ] || { echo; echo "Aún faltan $MISSING requisitos."; exit 1; }
        ;;
    report)
        run_checks
        echo
        if [ "$MISSING" -eq 0 ]; then
            echo "Todo en orden."
        else
            echo "Faltan $MISSING requisitos."
            DRY_RUN=1
            install_packages
            echo "Para ejecutarlo: toolchain/prebuilds.sh --install"
            exit 1
        fi
        ;;
esac
