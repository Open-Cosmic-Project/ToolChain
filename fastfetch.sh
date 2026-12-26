#!/usr/bin/env bash
# fastfetch para CosmicOS, listo para empaquetar como .sps de tipo "tool".
#   toolchain/fastfetch.sh --update   resuelve la última versión estable (tag X.Y.Z), baja el fuente
#                                     y reescribe toolchain/fastfetch.lock (muestra el diff)
#   toolchain/fastfetch.sh            compila exactamente lo que dice fastfetch.lock y deja el árbol
#                                     del paquete en toolchain/fastfetch-<arch>/ (raíz del paquete)
# Variables: ARCH (arm64 por defecto), CROSS (prefijo del compilador), JOBS, FASTFETCH_REPO.
# Parches: todo *.patch de patches/fastfetch/ (repo Patches) se aplica con `patch -p1` al fuente recién extraído
# (hoy: sps-package-manager.patch, que le enseña a fastfetch a contar los paquetes de SPS). Si cambian o llega
# una versión nueva que ya no los acepta, el script se detiene y dice cuál falló.
# Necesita en el host: curl, git, patch, tar, cmake (>= 3.21), make o ninja, sha256sum, sort con -V,
# y el compilador cruzado (aarch64-linux-gnu-gcc) si ARCH no es la del host.
# Nota de confianza: los tarballs de tags de GitHub no vienen firmados. El sha256 del lock es de
# primer uso (TOFU); revisa el diff de fastfetch.lock antes de subirlo.
set -Eeuo pipefail
trap 'rc=$?; echo "ERROR: falló (código $rc) en la línea $LINENO: $BASH_COMMAND" >&2' ERR

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="${ARCH:-arm64}"
case "$ARCH" in
  arm64)   CROSS_DEFAULT="aarch64-linux-gnu-"; CMAKE_ARCH="aarch64" ;;
  riscv64) CROSS_DEFAULT="riscv64-linux-gnu-"; CMAKE_ARCH="riscv64" ;;
  x86_64)  CROSS_DEFAULT="";                   CMAKE_ARCH="x86_64" ;;
  *) echo "ARCH no soportada: $ARCH" >&2; exit 2 ;;
esac
CROSS="${CROSS-$CROSS_DEFAULT}"
JOBS="${JOBS:-$(nproc)}"
REPO="${FASTFETCH_REPO:-https://github.com/fastfetch-cli/fastfetch}"
LOCK="$HERE/fastfetch.lock"
CACHE="$HERE/.fastfetch-cache"
OUT="$HERE/fastfetch-$ARCH"
PREFIX="/usr/apps/tools/fastfetch"   # donde vivirá el paquete en el sistema (rutas absolutas del binario)

die() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "falta $1 en el host"; }

latest_tag() {
  need git
  git ls-remote --tags --refs "$REPO" | sed 's#.*refs/tags/##' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1
}

fetch() { # url destino
  [ -s "$2" ] || { mkdir -p "$(dirname "$2")"; curl -fsSL -o "$2.part" "$1" && mv "$2.part" "$2"; }
}

update_lock() {
  need curl; need sha256sum
  local ver file sum tmp
  ver="$(latest_tag)"; [ -n "$ver" ] || die "no se encontró ninguna versión estable en $REPO"
  file="fastfetch-$ver.tar.gz"
  echo "==> fastfetch $ver" >&2
  fetch "$REPO/archive/refs/tags/$ver.tar.gz" "$CACHE/$file"
  sum="$(sha256sum "$CACHE/$file" | cut -d' ' -f1)"
  tmp="$(mktemp)"
  { echo "# nombre versión archivo sha256   (generado por fastfetch.sh --update; revisa el diff antes de subirlo)"
    echo "fastfetch $ver $file $sum"; } > "$tmp"
  [ -f "$LOCK" ] && diff -u "$LOCK" "$tmp" || true
  mv "$tmp" "$LOCK"
  echo "lock actualizado: $LOCK"
}

build() {
  need curl; need cmake; need tar; need patch; need sha256sum
  [ -f "$LOCK" ] || die "no hay $LOCK; corre primero: $0 --update"
  local name ver file sum
  read -r name ver file sum < <(grep -v '^#' "$LOCK" | head -n1)
  [ "$name" = fastfetch ] && [ -n "$ver" ] && [ -n "$sum" ] || die "fastfetch.lock mal formado"
  fetch "$REPO/archive/refs/tags/$ver.tar.gz" "$CACHE/$file"
  [ "$(sha256sum "$CACHE/$file" | cut -d' ' -f1)" = "$sum" ] || die "sha256 de $file NO coincide con fastfetch.lock"

  local work="$HERE/.fastfetch-build-$ARCH"
  local src="$work/fastfetch-$ver" bld="$work/build-$ver" stage="$work/stage-$ver"
  mkdir -p "$work"
  # Huella de los parches: si cambian, se vuelve a extraer el fuente limpio y a parchear.
  local pdir="$HERE/../patches/fastfetch" stamp="$work/.patched-$ver" want="none" pt
  if compgen -G "$pdir/*.patch" >/dev/null; then want="$(cat "$pdir"/*.patch | sha256sum | cut -d' ' -f1)"; fi
  if [ -d "$src" ] && [ "$(cat "$stamp" 2>/dev/null || true)" != "$want" ]; then rm -rf -- "$src"; fi
  if [ ! -d "$src" ]; then
    tar -xzf "$CACHE/$file" -C "$work"
    [ -d "$src" ] || die "el tarball no contiene fastfetch-$ver/"
    for pt in "$pdir"/*.patch; do
      [ -e "$pt" ] || continue
      echo "==> parche: $(basename "$pt")"
      patch -p1 -d "$src" < "$pt" >/dev/null || die "el parche $(basename "$pt") no aplica a fastfetch $ver (¿versión nueva?): hay que rehacerlo"
    done
    echo "$want" > "$stamp"
  fi
  if [ -d "$stage" ]; then rm -rf -- "$stage"; fi

  local cross_args=()
  if [ -n "$CROSS" ]; then
    need "${CROSS}gcc"
    cross_args=(-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR="$CMAKE_ARCH"
                -DCMAKE_C_COMPILER="${CROSS}gcc" -DCMAKE_CXX_COMPILER="${CROSS}g++"
                -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER)
  fi

  # Sin dependencias externas: todo lo que usa librerías opcionales (X11, Wayland, DRM, Vulkan, DBus,
  # ImageMagick...) va apagado para que el binario solo necesite glibc y el resultado no dependa de lo
  # que tenga el host. Más adelante se pueden ir encendiendo, con su permiso declarado en el manifiesto.
  cmake -S "$src" -B "$bld" -DCMAKE_BUILD_TYPE=Release "${cross_args[@]}" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_FLASHFETCH=OFF -DBUILD_TESTS=OFF -DSET_TWEAK=OFF -DINSTALL_LICENSE=OFF \
    -DENABLE_IMAGE_LOGO=OFF -DENABLE_ZLIB=OFF -DENABLE_LUA=OFF -DENABLE_LIBZFS=OFF -DENABLE_ELF=OFF \
    -DENABLE_VULKAN=OFF -DENABLE_WAYLAND=OFF -DENABLE_XCB_RANDR=OFF -DENABLE_XRANDR=OFF \
    -DENABLE_DRM=OFF -DENABLE_VADRM=OFF -DENABLE_VAX11=OFF -DENABLE_VDPAU=OFF \
    -DENABLE_GIO=OFF -DENABLE_DCONF=OFF -DENABLE_EET=OFF -DENABLE_DBUS=OFF -DENABLE_SQLITE3=OFF \
    -DENABLE_RPM=OFF -DENABLE_EGL=OFF -DENABLE_GLX=OFF -DENABLE_OPENCL=OFF \
    -DENABLE_IMAGEMAGICK7=OFF -DENABLE_IMAGEMAGICK6=OFF -DENABLE_CHAFA=OFF
  cmake --build "$bld" -j"$JOBS"
  DESTDIR="$stage" cmake --install "$bld"

  local root="$stage$PREFIX"
  [ -x "$root/bin/fastfetch" ] || die "la instalación no dejó $PREFIX/bin/fastfetch"
  "${CROSS}strip" "$root/bin/fastfetch"
  mkdir -p "$root/share/licenses/fastfetch"
  cp "$src/LICENSE" "$root/share/licenses/fastfetch/LICENSE"
  # Archivos propios de CosmicOS (logo y configuración por omisión): patches/fastfetch/overlay/ se copia encima
  # del árbol instalado. fastfetch busca sus datos en <ejecutable>/../share y clauncher apunta XDG_CONFIG_DIRS
  # a <paquete>/etc/xdg, así que no hace falta nada más.
  if [ -d "$pdir/overlay" ]; then cp -a "$pdir/overlay/." "$root/"; fi

  if [ -d "$OUT" ]; then rm -rf -- "$OUT"; fi
  mv "$root" "$OUT"
  echo "$ver" > "$OUT/.version"
  echo
  echo "listo: $OUT   (fastfetch $ver, $ARCH)"
  echo "bibliotecas dinámicas que pide el binario (deben existir en la imagen):"
  "${CROSS}readelf" -d "$OUT/bin/fastfetch" | grep NEEDED | sed 's/^/  /'
  ( cd "$OUT" && find . -type f ! -name .version | sort | sed 's/^/  /' )
}

case "${1:-}" in
  --update) update_lock ;;
  "")       build ;;
  *) echo "uso: $0 [--update]" >&2; exit 2 ;;
esac
