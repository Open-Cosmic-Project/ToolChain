#!/usr/bin/env bash
# Pila gráfica COMPARTIDA para phanteonwm (Vulkan + GBM + EGL) dentro de toolchain/sysroot-arm64.
# Aparte de sysroot.sh a propósito: aquello es todo estático; Vulkan/GBM/EGL cargan sus drivers con dlopen
# y por eso Mesa y el loader DEBEN ser .so (y phanteonwm se enlaza dinámico contra glibc).
#   toolchain/sysroot-gpu.sh --update-sysroot   resuelve la última etiqueta y reescribe sysroot-gpu.lock
#   toolchain/sysroot-gpu.sh                    compila exactamente lo que dice sysroot-gpu.lock
# Variables: CROSS (por defecto aarch64-linux-gnu-), JOBS, WORK.
# Mesa SOLO se compila con Python 3 + mako + pyyaml en el HOST (herramienta de compilación de un tercero; no entra
# en la imagen). Por eso hay que aceptar expresamente:   ALLOW_PYTHON_BUILDTOOLS=1 toolchain/sysroot-gpu.sh
# v5: Wayland. Vulkan-Loader y Mesa se compilan con soporte Wayland (WSI) para que los clientes Vulkan (iced, wgpu,
#     CreationDE) puedan presentar en PhanteonWM; añade libffi, wayland (bibliotecas) y wayland-protocols.
#     wayland-scanner se compila NATIVO (corre en el host al generar código) y no entra en la imagen.
# v6: libxkbcommon COMPARTIDA (libxkbcommon.so.0). PhanteonWM la usa estática (sysroot.sh), pero winit/iced (cosmic-term,
#     CreationDE) la abren con dlopen y por tanto necesitan el .so en la imagen. Los datos xkb ya los instala install_xkb.
# Host extra respecto a v4: autoconf, automake, libtool, make y expat (cabeceras) para el wayland-scanner nativo.
# SIN PROBAR de punta a punta (Mesa): lo que sí se probó por separado es libffi, wayland y wayland-protocols en cruzado
# y el Vulkan-Loader con WSI Wayland. Pega el primer error tal cual.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYSROOT="$HERE/sysroot-arm64"
LOCK="$HERE/sysroot-gpu.lock"
WLV="wl1"   # variante de configuración: Vulkan-Loader y Mesa recompilan cuando cambia (v5 = con Wayland)
WORK="${WORK:-${XDG_CACHE_HOME:-$HOME/.cache}/cosmicos/sysroot-gpu-build}"   # fuera del repo a propósito (fuentes de Mesa: 200+ MiB)
CROSS="${CROSS:-aarch64-linux-gnu-}"
JOBS="${JOBS:-$(nproc)}"
NATIVE="$WORK/native"   # herramientas que corren en el HOST (wayland-scanner)

# nombre|url|filtro de etiquetas (regex)
LIBS=(
  "zlib|https://github.com/madler/zlib.git|^v[0-9]+\.[0-9]+\.[0-9]+$"
  "expat|https://github.com/libexpat/libexpat.git|^R_[0-9]+_[0-9]+_[0-9]+$"
  "libffi|https://github.com/libffi/libffi.git|^v[0-9]+\.[0-9]+\.[0-9]+$"
  "wayland|https://gitlab.freedesktop.org/wayland/wayland.git|^1\.[0-9]+\.([0-9]|[1-8][0-9])$"
  "wayland-protocols|https://gitlab.freedesktop.org/wayland/wayland-protocols.git|^1\.[0-9]+$"
  "libxkbcommon|https://github.com/xkbcommon/libxkbcommon.git|^xkbcommon-[0-9]+\.[0-9]+\.[0-9]+$"
  "vulkan-headers|https://github.com/KhronosGroup/Vulkan-Headers.git|^v1\.[0-9]+\.[0-9]+$"
  "vulkan-loader|https://github.com/KhronosGroup/Vulkan-Loader.git|^v1\.[0-9]+\.[0-9]+$"
  "mesa|https://gitlab.freedesktop.org/mesa/mesa.git|^mesa-[0-9]+\.[0-9]+\.[0-9]+$"
)

latest_tag() { git ls-remote --tags --refs "$1" | sed 's|.*refs/tags/||' | grep -E "$2" | sort -V | tail -n1; }

update_lock() {
  local tmp; tmp="$(mktemp)"
  echo "# nombre tag commit   (generado por sysroot-gpu.sh --update-sysroot; revisa el diff antes de subirlo)" > "$tmp"
  for e in "${LIBS[@]}"; do
    IFS='|' read -r name url re <<<"$e"
    local tag commit
    tag="$(latest_tag "$url" "$re")"
    [ -n "$tag" ] || { echo "sin etiquetas para $name" >&2; exit 1; }
    commit="$(git ls-remote "$url" "refs/tags/$tag^{}" "refs/tags/$tag" | awk 'NR==1{c=$1} /\^\{\}/{c=$1} END{print c}')"
    echo "$name $tag $commit" >> "$tmp"
  done
  [ -f "$LOCK" ] && diff -u "$LOCK" "$tmp" || true
  mv "$tmp" "$LOCK"; echo "lock actualizado: $LOCK"
}

cross_files() {
  cat > "$WORK/cross.ini" <<INI
[binaries]
c = '${CROSS}gcc'
cpp = '${CROSS}g++'
ar = '${CROSS}ar'
strip = '${CROSS}strip'
pkg-config = 'pkg-config'
[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
[built-in options]
c_args = ['-O2', '-fPIC']
cpp_args = ['-O2', '-fPIC']
[properties]
sys_root = '$SYSROOT'
pkg_config_libdir = ['$SYSROOT/usr/lib/pkgconfig', '$SYSROOT/usr/share/pkgconfig']
needs_exe_wrapper = true
INI
  # Búsquedas del HOST en una compilación cruzada: meson NO lee PKG_CONFIG_PATH del entorno, hay que dárselo aquí.
  cat > "$WORK/native.ini" <<INI
[built-in options]
pkg_config_path = ['$NATIVE/lib/pkgconfig']
INI
  cat > "$WORK/toolchain.cmake" <<CM
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER ${CROSS}gcc)
set(CMAKE_CXX_COMPILER ${CROSS}g++)
set(CMAKE_FIND_ROOT_PATH $SYSROOT/usr)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
CM
}

fetch() { # name tag commit url
  local d="$WORK/src/$1"
  rm -rf "$d"; mkdir -p "$WORK/src"
  git clone --quiet --depth 1 --branch "$2" "$4" "$d"
  local got; got="$(git -C "$d" rev-parse HEAD)"
  [ "$got" = "$3" ] || { echo "ERROR: $1 $2 es $got y el lock dice $3" >&2; exit 1; }
}

meson_shared() { # name opts...
  local name="$1"; shift
  rm -rf "$WORK/b/$name"
  # Búsquedas del HOST (native: true): native.ini las limita a $NATIVE (wayland-scanner), nunca al sysroot aarch64.
  # Búsquedas del TARGET: las resuelve meson con pkg_config_libdir/sys_root del fichero cruzado.
  env PATH="$NATIVE/bin:$PATH" \
    meson setup "$WORK/b/$name" "$WORK/src/$name" --cross-file "$WORK/cross.ini" --native-file "$WORK/native.ini" \
    --prefix=/usr --libdir=lib --buildtype=release --default-library=shared "$@"
  meson compile -C "$WORK/b/$name" -j "$JOBS"
  DESTDIR="$SYSROOT" meson install -C "$WORK/b/$name"
}

# CMake busca con el pkg-config del host: se le apunta al sysroot solo en sus llamadas
with_cross_pc() {
  env PKG_CONFIG_SYSROOT_DIR="$SYSROOT" PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/pkgconfig:$SYSROOT/usr/share/pkgconfig" \
    PKG_CONFIG_ALLOW_CROSS=1 "$@"
}

cmake_shared() { # name srcsubdir opts...
  local name="$1" sub="$2"; shift 2
  with_cross_pc cmake -S "$WORK/src/$name/$sub" -B "$WORK/b/$name" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$WORK/toolchain.cmake" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=ON "$@"
  with_cross_pc cmake --build "$WORK/b/$name" -j "$JOBS"
  DESTDIR="$SYSROOT" cmake --install "$WORK/b/$name"
}

check_host() {
  [ "${ALLOW_PYTHON_BUILDTOOLS:-0}" = 1 ] || {
    echo "Mesa necesita Python 3 + mako + pyyaml en el HOST solo para compilar (no entra en la imagen)." >&2
    echo "Si lo aceptas:  ALLOW_PYTHON_BUILDTOOLS=1 $0" >&2
    echo "Con cosmic-build: ./cosmic-build -allow-python-buildtools -product <p> -target <t> <meta>" >&2; exit 1; }
  local c
  for c in meson ninja cmake pkg-config git bison flex make autoconf automake libtoolize "${CROSS}gcc" "${CROSS}g++"; do
    command -v "$c" >/dev/null || { echo "falta en el host: $c" >&2; exit 1; }
  done
  # libxkbcommon (última versión) exige meson >= 1.4.0
  [ "$(printf '%s\n1.4.0\n' "$(meson --version)" | sort -V | head -n1)" = "1.4.0" ] || { echo "meson $(meson --version) es demasiado viejo: libxkbcommon pide >= 1.4.0 (Arch: pacman -S meson)" >&2; exit 1; }
  pkg-config --exists expat 2>/dev/null || { echo "falta expat (cabeceras) en el host: lo necesita el wayland-scanner nativo (Arch: pacman -S expat)" >&2; exit 1; }
  python3 -c 'import mako, yaml' 2>/dev/null || { echo "falta python3 con mako y pyyaml (Arch: pacman -S python-mako python-yaml)" >&2; exit 1; }
  [ -f "$SYSROOT/usr/lib/pkgconfig/libdrm.pc" ] || { echo "falta libdrm en el sysroot: ejecuta primero toolchain/sysroot.sh" >&2; exit 1; }
}

# Marca de "ya compilado". Loader y Mesa llevan además la variante ($WLV): al pasar a Wayland se recompilan solo ellos.
stamp_of() { # name commit
  case "$1" in
    vulkan-loader|mesa) echo "$SYSROOT/.built-gpu-$1-$2-$WLV" ;;
    *)                  echo "$SYSROOT/.built-gpu-$1-$2" ;;
  esac
}

# Si el lock (de una versión anterior) no tiene alguna biblioteca nueva, se añade SOLO esa con su última etiqueta;
# las demás no se tocan (subir Mesa de versión es decisión de --update-sysroot, no un efecto secundario).
ensure_lock_entries() {
  local e name url re tag commit
  for e in "${LIBS[@]}"; do
    IFS='|' read -r name url re <<<"$e"
    grep -qE "^$name " "$LOCK" && continue
    tag="$(latest_tag "$url" "$re")"
    [ -n "$tag" ] || { echo "sin etiquetas para $name" >&2; exit 1; }
    commit="$(git ls-remote "$url" "refs/tags/$tag^{}" "refs/tags/$tag" | awk 'NR==1{c=$1} /\^\{\}/{c=$1} END{print c}')"
    echo "$name $tag $commit" >> "$LOCK"
    echo "lock: añadido $name $tag (el resto no cambia)"
  done
}

# wayland-scanner corre en el HOST mientras se compila (genera el código de los protocolos): compilación nativa aparte.
build_native_scanner() {
  local b="$WORK/b/wayland-native"
  rm -rf "$b"
  meson setup "$b" "$WORK/src/wayland" --prefix="$NATIVE" --libdir=lib --buildtype=release \
    -Dscanner=true -Dlibraries=false -Dtests=false -Ddocumentation=false -Ddtd_validation=false
  meson install -C "$b"
}

build_one() { # name   (las fuentes ya están en $WORK/src/<name>)
  case "$1" in
    zlib)           cmake_shared zlib . -DZLIB_BUILD_EXAMPLES=OFF ;;
    expat)          cmake_shared expat expat -DEXPAT_BUILD_TOOLS=OFF -DEXPAT_BUILD_EXAMPLES=OFF -DEXPAT_BUILD_TESTS=OFF -DEXPAT_BUILD_DOCS=OFF ;;
    libffi)         # autotools: el repositorio git no trae ./configure, se genera con autogen.sh
                    ( cd "$WORK/src/libffi" && ./autogen.sh )
                    rm -rf "$WORK/b/libffi"; mkdir -p "$WORK/b/libffi"
                    ( cd "$WORK/b/libffi" && "$WORK/src/libffi/configure" --host="${CROSS%-}" --prefix=/usr --libdir=/usr/lib \
                        --enable-shared --disable-static --disable-docs --disable-multi-os-directory CFLAGS="-O2 -fPIC" \
                      && make -j "$JOBS" && make DESTDIR="$SYSROOT" install ) ;;
    wayland-protocols) meson_shared wayland-protocols -Dtests=false ;;
    wayland)        build_native_scanner
                    meson_shared wayland -Dscanner=false -Dlibraries=true -Dtests=false -Ddocumentation=false -Ddtd_validation=false ;;
    libxkbcommon)   # solo la biblioteca: sin X11, herramientas, documentación, Wayland (cliente de pruebas) ni xkbregistry (libxml2)
                    local of="$WORK/src/libxkbcommon/meson.options"; [ -f "$of" ] || of="$WORK/src/libxkbcommon/meson_options.txt"
                    local xo=() xk xv xkv
                    for xkv in enable-x11=false enable-tools=false enable-docs=false enable-wayland=false enable-xkbregistry=false \
                               enable-bash-completion=false enable-zsh-completion=false xkb-config-root=/usr/share/X11/xkb; do
                      xk="${xkv%%=*}"; xv="${xkv#*=}"
                      if grep -qE "(^|option\()[[:space:]]*'$xk'[[:space:]]*," "$of"; then xo+=("-D$xk=$xv"); else echo "   (libxkbcommon no tiene la opción '$xk': omitida)"; fi
                    done
                    meson_shared libxkbcommon "${xo[@]}" ;;
    vulkan-headers) cmake_shared vulkan-headers . ;;
    vulkan-loader)  cmake_shared vulkan-loader . -DBUILD_TESTS=OFF -DUSE_GAS=ON \
                      -DBUILD_WSI_XCB_SUPPORT=OFF -DBUILD_WSI_XLIB_SUPPORT=OFF -DBUILD_WSI_WAYLAND_SUPPORT=ON \
                      -DCMAKE_PREFIX_PATH="$SYSROOT/usr" ;;
    mesa)           # Venus (Vulkan sobre virtio-gpu) + virgl (GL/GLES para el respaldo) + GBM + EGL + plataforma Wayland. Sin LLVM ni X11.
                    # Mesa renombra/borra opciones entre versiones: solo se pasan las que existen en ESTA versión.
                    local of="$WORK/src/mesa/meson.options"; [ -f "$of" ] || of="$WORK/src/mesa/meson_options.txt"
                    local mo=() k v kv
                    for kv in platforms=wayland gbm=enabled egl=enabled gles1=disabled gles2=enabled opengl=true glx=disabled \
                              glvnd=disabled llvm=disabled gallium-drivers=virgl vulkan-drivers=virtio vulkan-layers= \
                              gallium-va=disabled gallium-vdpau=disabled gallium-rusticl=false video-codecs= \
                              libunwind=disabled lmsensors=disabled valgrind=disabled zstd=disabled build-tests=false \
                              intel-rt=disabled xlib-lease=disabled; do
                      k="${kv%%=*}"; v="${kv#*=}"
                      if grep -qE "(^|option\()[[:space:]]*'$k'[[:space:]]*," "$of"; then mo+=("-D$k=$v"); else echo "   (Mesa no tiene la opción '$k': omitida)"; fi
                    done
                    meson_shared mesa "${mo[@]}" ;;
    *) echo "biblioteca desconocida: $1" >&2; exit 1 ;;
  esac
}

build_all() {
  [ -f "$LOCK" ] || { echo "falta $LOCK: ejecuta primero --update-sysroot" >&2; exit 1; }
  # Si todo está compilado según el lock, no se exige nada del host (ni Python): no hay nada que construir.
  # (Antes se mira si el lock está completo; resolver etiquetas nuevas necesita red pero no el resto del host.)
  ensure_lock_entries
  local pending=0 n c
  for e in "${LIBS[@]}"; do
    IFS='|' read -r n _ _ <<<"$e"
    read -r _ _ c < <(grep -E "^$n " "$LOCK") || { echo "$n no está en el lock" >&2; exit 1; }
    [ -f "$(stamp_of "$n" "$c")" ] || { pending=1; break; }
  done
  if [ "$pending" = 0 ]; then echo "==> pila gráfica al día según $(basename "$LOCK") (nada que compilar)"; return 0; fi
  check_host
  mkdir -p "$SYSROOT" "$WORK/b" "$NATIVE"; cross_files
  local name tag commit url
  for e in "${LIBS[@]}"; do
    IFS='|' read -r name url _ <<<"$e"
    read -r _ tag commit < <(grep -E "^$name " "$LOCK") || { echo "$name no está en el lock" >&2; exit 1; }
    local stamp; stamp="$(stamp_of "$name" "$commit")"
    if [ -f "$stamp" ]; then echo "==> $name $tag (ya compilado)"; continue; fi
    echo "==> $name $tag"
    fetch "$name" "$tag" "$commit" "$url"
    build_one "$name"
    touch "$stamp"
  done
  find "$SYSROOT/usr/lib" -name '*.la' -delete
  echo "listo (compartido): $SYSROOT/usr/lib  (libvulkan.so.1, libgbm.so.1, libEGL.so.1, libwayland-client.so.0, libxkbcommon.so.0, dri/, libvulkan_virtio.so)"
}

# Se puede cargar con `source` (para probar las funciones) sin que arranque nada.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    --update-sysroot) update_lock ;;
    "") build_all ;;
    *) echo "uso: $0 [--update-sysroot]" >&2; exit 2 ;;
  esac
fi
