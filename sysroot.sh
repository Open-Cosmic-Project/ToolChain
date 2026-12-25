#!/usr/bin/env bash
# Construye las librerías C estáticas de phanteonwm dentro de toolchain/sysroot-arm64.
#   toolchain/sysroot.sh --update-sysroot   resuelve la última etiqueta de cada librería y reescribe sysroot.lock
#   toolchain/sysroot.sh                    compila exactamente lo que dice sysroot.lock
# Variables: CROSS (prefijo del compilador, por defecto aarch64-linux-gnu-), JOBS.
# SIN PROBAR por quien lo escribió: es la primera ejecución real.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYSROOT="$HERE/sysroot-arm64"
LOCK="$HERE/sysroot.lock"
WORK="${WORK:-$HERE/.sysroot-build}"
CROSS="${CROSS:-aarch64-linux-gnu-}"
JOBS="${JOBS:-$(nproc)}"

# nombre|url|filtro de etiquetas (regex)
LIBS=(
  "ncurses|https://github.com/ThomasDickey/ncurses-snapshots.git|^v[0-9]+_[0-9]+$"
  "libudev-zero|https://github.com/illiliti/libudev-zero.git|^[0-9]+\.[0-9]+\.[0-9]+$"
  "libdrm|https://gitlab.freedesktop.org/mesa/drm.git|^libdrm-[0-9]+\.[0-9]+\.[0-9]+$"
  "libevdev|https://gitlab.freedesktop.org/libevdev/libevdev.git|^libevdev-[0-9]+\.[0-9]+\.[0-9]+$"
  "mtdev|https://github.com/rydberg/mtdev.git|^v[0-9]+\.[0-9]+\.[0-9]+$"
  "libxkbcommon|https://github.com/xkbcommon/libxkbcommon.git|^xkbcommon-[0-9]+\.[0-9]+\.[0-9]+$"
  "seatd|https://git.sr.ht/~kennylevinsen/seatd|^[0-9]+\.[0-9]+\.[0-9]+$"
  "libinput|https://gitlab.freedesktop.org/libinput/libinput.git|^[0-9]+\.[0-9]+\.[0-9]+$"
)

latest_tag() { # url regex
  git ls-remote --tags --refs "$1" | sed 's|.*refs/tags/||' | grep -E "$2" | sort -V | tail -n1
}

update_lock() {
  local tmp; tmp="$(mktemp)"
  echo "# nombre tag commit   (generado por sysroot.sh --update-sysroot; revisa el diff antes de subirlo)" > "$tmp"
  for e in "${LIBS[@]}"; do
    IFS='|' read -r name url re <<<"$e"
    local tag commit
    tag="$(latest_tag "$url" "$re")"
    [ -n "$tag" ] || { echo "sin etiquetas para $name" >&2; exit 1; }
    commit="$(git ls-remote "$url" "refs/tags/$tag^{}" "refs/tags/$tag" | awk 'NR==1{c=$1} /\^\{\}/{c=$1} END{print c}')"
    echo "$name $tag $commit" >> "$tmp"
  done
  [ -f "$LOCK" ] && diff -u "$LOCK" "$tmp" || true
  mv "$tmp" "$LOCK"
  echo "lock actualizado: $LOCK"
}

cross_file() {
  cat > "$WORK/cross.ini" <<INI
[binaries]
c = '${CROSS}gcc'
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
[properties]
sys_root = '$SYSROOT'
INI
}

fetch() { # name tag commit url
  local d="$WORK/src/$1"
  rm -rf "$d"; mkdir -p "$WORK/src"
  git clone --quiet --depth 1 --branch "$2" "$4" "$d"
  local got; got="$(git -C "$d" rev-parse HEAD)"
  [ "$got" = "$3" ] || { echo "ERROR: $1 $2 es $got y el lock dice $3" >&2; exit 1; }
}

meson_build() { # name opts...
  local name="$1"; shift
  meson setup "$WORK/b/$name" "$WORK/src/$name" --cross-file "$WORK/cross.ini" \
    --prefix=/usr --libdir=lib --default-library=static "$@"
  meson compile -C "$WORK/b/$name" -j "$JOBS"
  DESTDIR="$SYSROOT" meson install -C "$WORK/b/$name"
}

# ncurses con caracteres anchos (ncursesw + tinfow) y estático: lo enlaza csh (build_csh.sh). Solo se instalan
# bibliotecas y cabeceras: la base de datos terminfo necesita `tic` del equipo y no hace falta para compilar.
ncurses_build() {
  local src="$WORK/src/ncurses" host_args=()
  [ -n "$CROSS" ] && host_args=(--host="${CROSS%-}" --build="$("$src/config.guess")")
  ( cd "$src" && CC="${CROSS}gcc" AR="${CROSS}ar" RANLIB="${CROSS}ranlib" CFLAGS="-O2 -fPIC" ./configure "${host_args[@]}" \
      --prefix=/usr --libdir=/usr/lib --without-shared --with-normal --without-debug --enable-widec --with-termlib \
      --without-cxx --without-cxx-binding --without-ada --without-progs --without-tests --without-manpages \
      --without-gpm --enable-pc-files --with-pkg-config-libdir=/usr/lib/pkgconfig --disable-stripping \
    && make -j "$JOBS" libs \
    && make DESTDIR="$SYSROOT" install.libs install.includes )
}

build_all() {
  [ -f "$LOCK" ] || { echo "falta $LOCK: ejecuta primero --update-sysroot" >&2; exit 1; }
  command -v meson >/dev/null && command -v "${CROSS}gcc" >/dev/null || { echo "faltan meson o ${CROSS}gcc" >&2; exit 1; }
  mkdir -p "$SYSROOT" "$WORK/b"; cross_file
  export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
  export PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/pkgconfig:$SYSROOT/usr/share/pkgconfig"
  export PKG_CONFIG_ALLOW_CROSS=1
  local name tag commit url
  for e in "${LIBS[@]}"; do
    IFS='|' read -r name url _ <<<"$e"
    read -r _ tag commit < <(grep -E "^$name " "$LOCK") || { echo "$name no está en el lock" >&2; exit 1; }
    local stamp="$SYSROOT/.built-$name-$commit"
    if [ -f "$stamp" ]; then echo "==> $name $tag (ya compilado)"; continue; fi
    echo "==> $name $tag"
    fetch "$name" "$tag" "$commit" "$url"
    case "$name" in
      libudev-zero)
        make -C "$WORK/src/$name" -j "$JOBS" CC="${CROSS}gcc" AR="${CROSS}ar" CFLAGS="-O2 -fPIC" PREFIX=/usr \
          && make -C "$WORK/src/$name" PREFIX=/usr DESTDIR="$SYSROOT" install-static install-headers install-pkgconfig ;;
      ncurses)      ncurses_build ;;
      libdrm)       meson_build libdrm -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled -Dnouveau=disabled -Dvmwgfx=disabled -Dtests=false -Dman-pages=disabled -Dvalgrind=disabled ;;
      libevdev)     meson_build libevdev -Dtests=disabled -Ddocumentation=disabled ;;
      mtdev)        ( cd "$WORK/src/mtdev" && autoreconf -fi && ./configure --host="${CROSS%-}" --prefix=/usr --enable-static --disable-shared \
                        && make -j "$JOBS" && make DESTDIR="$SYSROOT" install ) ;;
      libxkbcommon) meson_build libxkbcommon -Denable-x11=false -Denable-wayland=false -Denable-docs=false -Denable-tools=false -Denable-xkbregistry=false ;;
      seatd)        meson_build seatd -Dserver=disabled -Dlibseat-seatd=enabled -Dlibseat-builtin=enabled -Dlibseat-logind=disabled -Dexamples=disabled -Dman-pages=disabled ;;
      libinput)     meson_build libinput -Dlibwacom=false -Ddebug-gui=false -Dtests=false -Ddocumentation=false ;;
    esac
    touch "$stamp"
  done
  find "$SYSROOT/usr/lib" -name '*.la' -delete   # libtool .la engañan al enlazador
  # pkg-config con rutas dentro del sysroot: se quita el prefijo si algún .pc lo trae fijo
  echo "listo: $SYSROOT"
}

case "${1:-}" in
  --update-sysroot) update_lock ;;
  "") build_all ;;
  *) echo "uso: $0 [--update-sysroot]" >&2; exit 2 ;;
esac
