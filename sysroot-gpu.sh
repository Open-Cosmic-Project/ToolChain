#!/usr/bin/env bash
# Pila gráfica COMPARTIDA para phanteonwm (Vulkan + GBM + EGL) dentro de toolchain/sysroot-arm64.
# Aparte de sysroot.sh a propósito: aquello es todo estático; Vulkan/GBM/EGL cargan sus drivers con dlopen
# y por eso Mesa y el loader DEBEN ser .so (y phanteonwm se enlaza dinámico contra glibc).
#   toolchain/sysroot-gpu.sh --update-sysroot   resuelve la última etiqueta y reescribe sysroot-gpu.lock
#   toolchain/sysroot-gpu.sh                    compila exactamente lo que dice sysroot-gpu.lock
# Variables: CROSS (por defecto aarch64-linux-gnu-), JOBS, WORK.
# Mesa SOLO se compila con Python 3 + mako + pyyaml en el HOST (herramienta de compilación de un tercero; no entra
# en la imagen). Por eso hay que aceptar expresamente:   ALLOW_PYTHON_BUILDTOOLS=1 toolchain/sysroot-gpu.sh
# SIN PROBAR: primera ejecución real. Pega el primer error tal cual.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYSROOT="$HERE/sysroot-arm64"
LOCK="$HERE/sysroot-gpu.lock"
WORK="${WORK:-${XDG_CACHE_HOME:-$HOME/.cache}/cosmicos/sysroot-gpu-build}"   # fuera del repo a propósito (fuentes de Mesa: 200+ MiB)
CROSS="${CROSS:-aarch64-linux-gnu-}"
JOBS="${JOBS:-$(nproc)}"

# nombre|url|filtro de etiquetas (regex)
LIBS=(
  "zlib|https://github.com/madler/zlib.git|^v[0-9]+\.[0-9]+\.[0-9]+$"
  "expat|https://github.com/libexpat/libexpat.git|^R_[0-9]+_[0-9]+_[0-9]+$"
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
needs_exe_wrapper = true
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
  meson setup "$WORK/b/$name" "$WORK/src/$name" --cross-file "$WORK/cross.ini" \
    --prefix=/usr --libdir=lib --buildtype=release --default-library=shared "$@"
  meson compile -C "$WORK/b/$name" -j "$JOBS"
  DESTDIR="$SYSROOT" meson install -C "$WORK/b/$name"
}

cmake_shared() { # name srcsubdir opts...
  local name="$1" sub="$2"; shift 2
  cmake -S "$WORK/src/$name/$sub" -B "$WORK/b/$name" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$WORK/toolchain.cmake" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=ON "$@"
  cmake --build "$WORK/b/$name" -j "$JOBS"
  DESTDIR="$SYSROOT" cmake --install "$WORK/b/$name"
}

check_host() {
  [ "${ALLOW_PYTHON_BUILDTOOLS:-0}" = 1 ] || {
    echo "Mesa necesita Python 3 + mako + pyyaml en el HOST solo para compilar (no entra en la imagen)." >&2
    echo "Si lo aceptas:  ALLOW_PYTHON_BUILDTOOLS=1 $0" >&2
    echo "Con cosmic-build: ./cosmic-build -allow-python-buildtools -product <p> -target <t> <meta>" >&2; exit 1; }
  local c
  for c in meson ninja cmake pkg-config git bison flex "${CROSS}gcc" "${CROSS}g++"; do
    command -v "$c" >/dev/null || { echo "falta en el host: $c" >&2; exit 1; }
  done
  python3 -c 'import mako, yaml' 2>/dev/null || { echo "falta python3 con mako y pyyaml (Arch: pacman -S python-mako python-yaml)" >&2; exit 1; }
  [ -f "$SYSROOT/usr/lib/pkgconfig/libdrm.pc" ] || { echo "falta libdrm en el sysroot: ejecuta primero toolchain/sysroot.sh" >&2; exit 1; }
}

build_all() {
  [ -f "$LOCK" ] || { echo "falta $LOCK: ejecuta primero --update-sysroot" >&2; exit 1; }
  # Si todo está compilado según el lock, no se exige nada del host (ni Python): no hay nada que construir.
  local pending=0 n t c
  for e in "${LIBS[@]}"; do
    IFS='|' read -r n _ _ <<<"$e"
    read -r _ t c < <(grep -E "^$n " "$LOCK") || { echo "$n no está en el lock" >&2; exit 1; }
    [ -f "$SYSROOT/.built-gpu-$n-$c" ] || { pending=1; break; }
  done
  if [ "$pending" = 0 ]; then echo "==> pila gráfica al día según $(basename "$LOCK") (nada que compilar)"; return 0; fi
  check_host
  mkdir -p "$SYSROOT" "$WORK/b"; cross_files
  export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
  export PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/pkgconfig:$SYSROOT/usr/share/pkgconfig"
  export PKG_CONFIG_ALLOW_CROSS=1
  local name tag commit url
  for e in "${LIBS[@]}"; do
    IFS='|' read -r name url _ <<<"$e"
    read -r _ tag commit < <(grep -E "^$name " "$LOCK") || { echo "$name no está en el lock" >&2; exit 1; }
    local stamp="$SYSROOT/.built-gpu-$name-$commit"
    if [ -f "$stamp" ]; then echo "==> $name $tag (ya compilado)"; continue; fi
    echo "==> $name $tag"
    fetch "$name" "$tag" "$commit" "$url"
    case "$name" in
      zlib)           cmake_shared zlib . -DZLIB_BUILD_EXAMPLES=OFF ;;
      expat)          cmake_shared expat expat -DEXPAT_BUILD_TOOLS=OFF -DEXPAT_BUILD_EXAMPLES=OFF -DEXPAT_BUILD_TESTS=OFF -DEXPAT_BUILD_DOCS=OFF ;;
      vulkan-headers) cmake_shared vulkan-headers . ;;
      vulkan-loader)  cmake_shared vulkan-loader . -DBUILD_TESTS=OFF -DUSE_GAS=ON \
                        -DBUILD_WSI_XCB_SUPPORT=OFF -DBUILD_WSI_XLIB_SUPPORT=OFF -DBUILD_WSI_WAYLAND_SUPPORT=OFF \
                        -DCMAKE_PREFIX_PATH="$SYSROOT/usr" ;;
      mesa)           # Venus (Vulkan sobre virtio-gpu) + virgl (GL/GLES para el respaldo) + GBM + EGL. Sin LLVM, X11/Wayland.
                      # Mesa renombra/borra opciones entre versiones: solo se pasan las que existen en ESTA versión.
                      local of="$WORK/src/mesa/meson.options"; [ -f "$of" ] || of="$WORK/src/mesa/meson_options.txt"
                      local mo=() k v
                      for kv in platforms= gbm=enabled egl=enabled gles1=disabled gles2=enabled opengl=true glx=disabled \
                                glvnd=disabled llvm=disabled gallium-drivers=virgl vulkan-drivers=virtio vulkan-layers= \
                                gallium-va=disabled gallium-vdpau=disabled gallium-rusticl=false video-codecs= \
                                libunwind=disabled lmsensors=disabled valgrind=disabled zstd=disabled build-tests=false \
                                intel-rt=disabled xlib-lease=disabled; do
                        k="${kv%%=*}"; v="${kv#*=}"
                        if grep -qE "(^|option\()[[:space:]]*'$k'[[:space:]]*," "$of"; then mo+=("-D$k=$v"); else echo "   (Mesa no tiene la opción '$k': omitida)"; fi
                      done
                      meson_shared mesa "${mo[@]}" ;;
    esac
    touch "$stamp"
  done
  find "$SYSROOT/usr/lib" -name '*.la' -delete
  echo "listo (compartido): $SYSROOT/usr/lib  (libvulkan.so.1, libgbm.so.1, libEGL.so.1, dri/, libvulkan_virtio.so)"
}

case "${1:-}" in
  --update-sysroot) update_lock ;;
  "") build_all ;;
  *) echo "uso: $0 [--update-sysroot]" >&2; exit 2 ;;
esac
