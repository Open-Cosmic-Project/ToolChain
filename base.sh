#!/usr/bin/env bash
# Utilidades base de GNU para la imagen de CosmicOS: grep, sed, findutils, diffutils, gawk, tar, gzip y less.
#   toolchain/base.sh --update-base   resuelve la última versión de cada una, verifica la firma GPG,
#                                     y reescribe toolchain/base.lock (muestra el diff)
#   toolchain/base.sh                 compila exactamente lo que dice base.lock en toolchain/base-<arch>
# Variables: ARCH (arm64 por defecto), CROSS (prefijo del compilador), JOBS, BASE_MIRROR
#            (por defecto https://ftp.gnu.org/gnu), BASE_ALLOW_UNSIGNED=1 (solo pruebas: salta GPG).
# Necesita en el host: curl, tar, xz, make, sha256sum, sort con -V; y gpg para verificar firmas.
# SIN PROBAR contra el servidor real de GNU: la lógica sí se probó con un espejo local.
set -Eeuo pipefail
trap 'rc=$?; echo "ERROR: falló (código $rc) en la línea $LINENO: $BASH_COMMAND" >&2' ERR

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="${ARCH:-arm64}"
case "$ARCH" in
  arm64) CROSS_DEFAULT="aarch64-linux-gnu-" ;;
  riscv64) CROSS_DEFAULT="riscv64-linux-gnu-" ;;
  x86_64) CROSS_DEFAULT="" ;;
  *) echo "ARCH no soportada: $ARCH" >&2; exit 2 ;;
esac
CROSS="${CROSS-$CROSS_DEFAULT}"
JOBS="${JOBS:-$(nproc)}"
MIRROR="${BASE_MIRROR:-https://ftp.gnu.org/gnu}"
OUT="$HERE/base-$ARCH"
LOCK="$HERE/base.lock"
CACHE="$HERE/.base-cache"
WORK="$HERE/.base-build-$ARCH"
SITE="$HERE/base-cross.site"
SYSROOT="$HERE/sysroot-$ARCH"
KEYRING_URL="$MIRROR/gnu-keyring.gpg"

# nombre carpeta-en-el-espejo
PKGS=(grep sed findutils diffutils gawk tar gzip less)

die() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "falta $1 en el host"; }

# ---------- resolución ----------
latest_file() { # nombre -> nombre-X.Y.tar.xz|gz (la versión más alta, xz mejor que gz)
  local name="$1" listing best
  listing="$(curl -fsSL "$MIRROR/$name/")" || die "no se pudo leer $MIRROR/$name/"
  best="$(printf '%s\n' "$listing" | grep -oE "$name-[0-9]+(\.[0-9]+)*\.tar\.(xz|gz)" | sed -E 's/\.tar\.(xz|gz)$//' | sort -uV | tail -n1)"
  [ -n "$best" ] || die "sin versiones de $name en $MIRROR/$name/"
  if printf '%s\n' "$listing" | grep -q "$best\.tar\.xz"; then echo "$best.tar.xz"; else echo "$best.tar.gz"; fi
}

fetch() { # url destino
  [ -s "$2" ] || { mkdir -p "$(dirname "$2")"; curl -fsSL -o "$2.part" "$1" && mv "$2.part" "$2"; }
}

verify_sig() { # archivo url (la firma es url.sig)
  if [ "${BASE_ALLOW_UNSIGNED:-0}" = 1 ]; then echo "  ! sin verificar firma (BASE_ALLOW_UNSIGNED=1)"; return 0; fi
  need gpg
  local f="$1" url="$2" gh
  fetch "$url.sig" "$f.sig" || die "no hay firma para $(basename "$f")"
  gh="$CACHE/gnupg"; mkdir -p "$gh"; chmod 700 "$gh"
  fetch "$KEYRING_URL" "$CACHE/gnu-keyring.gpg"
  gpg --homedir "$gh" --quiet --no-default-keyring --keyring "$CACHE/gnu-keyring.gpg" --verify "$f.sig" "$f" 2>/dev/null \
    || die "firma GPG NO válida: $(basename "$f")"
}

update_lock() {
  need curl; need sha256sum
  local tmp; tmp="$(mktemp)"
  echo "# nombre versión archivo sha256   (generado por base.sh --update-base; revisa el diff antes de subirlo)" > "$tmp"
  local name file ver sum
  for name in "${PKGS[@]}"; do
    file="$(latest_file "$name")"
    ver="${file#"$name"-}"; ver="${ver%.tar.*}"
    echo "==> $name $ver" >&2
    fetch "$MIRROR/$name/$file" "$CACHE/$file"
    verify_sig "$CACHE/$file" "$MIRROR/$name/$file"
    sum="$(sha256sum "$CACHE/$file" | cut -d' ' -f1)"
    echo "$name $ver $file $sum" >> "$tmp"
  done
  [ -f "$LOCK" ] && diff -u "$LOCK" "$tmp" || true
  mv "$tmp" "$LOCK"
  echo "lock actualizado: $LOCK"
}

# ---------- compilación ----------
extra_flags() { # nombre
  case "$1" in
    grep)     echo "--disable-perl-regexp" ;;
    sed)      echo "--without-selinux --disable-acl" ;;
    findutils) echo "--without-selinux" ;;
    gawk)     echo "--without-readline --without-mpfr --disable-extensions" ;;
    tar)      echo "--without-selinux --without-posix-acls --without-xattrs" ;;
    less)     echo "--with-regex=posix" ;;
    *)        echo "" ;;
  esac
}

# ¿Hay un intérprete de usuario (qemu-user) registrado en binfmt_misc para esta arquitectura?
# Con él, configure puede EJECUTAR sus programas de prueba aunque compilemos cruzado.
have_binfmt() {
  local d="${BINFMT_DIR:-/proc/sys/fs/binfmt_misc}" want f
  case "$ARCH" in arm64) want=aarch64 ;; *) want="$ARCH" ;; esac
  [ -d "$d" ] || return 1
  for f in "$d"/*; do
    case "$(basename "$f")" in *"$want"*) grep -q '^enabled' "$f" 2>/dev/null && return 0 ;; esac
  done
  return 1
}

# Sysroot del compilador cruzado (donde está ld-linux), para QEMU_LD_PREFIX.
cross_sysroot() {
  local r
  r="$("${CROSS}gcc" -print-sysroot 2>/dev/null || true)"
  [ -n "$r" ] && [ -d "$r" ] || r="/usr/${CROSS%-}"
  echo "$r"
}

# Respuestas para configure cuando NO se pueden ejecutar los programas de prueba (glibc).
# Añade aquí `variable=valor` si algún paquete se queja de "cannot run test program".
write_site() {
  [ -f "$SITE" ] && return 0
  cat > "$SITE" <<'SITE_EOF'
# config.site para compilar cruzado a glibc: respuestas que configure no puede probar.
gl_cv_func_strcasecmp_works=yes
SITE_EOF
}

build_one() { # nombre versión archivo sha
  local name="$1" ver="$2" file="$3" sha="$4"
  local stamp="$OUT/.built-$name-$sha"
  if [ -f "$stamp" ]; then echo "==> $name $ver (ya compilado)"; return 0; fi
  echo "==> $name $ver"
  fetch "$MIRROR/$name/$file" "$CACHE/$file"
  [ "$(sha256sum "$CACHE/$file" | cut -d' ' -f1)" = "$sha" ] \
    || die "$file no coincide con el sha256 del lock (¿cambió el archivo upstream?)"
  verify_sig "$CACHE/$file" "$MIRROR/$name/$file"

  local src="$WORK/$name"
  rm -rf "$src"; mkdir -p "$src"
  tar -xf "$CACHE/$file" -C "$src" --strip-components=1

  local cfg=(--prefix=/usr --sysconfdir=/etc --localstatedir=/var --disable-nls --disable-dependency-tracking)
  local env_extra=(FORCE_UNSAFE_CONFIGURE=1 "CFLAGS=-O2")
  local cross_mode=""
  local make_extra=()
  if [ -n "$CROSS" ]; then
    cfg+=(--host="${CROSS%-}")
    env_extra+=("STRIP=${CROSS}strip")
    if have_binfmt; then
      # sin --build, configure intenta ejecutar los programas de prueba y funciona vía qemu-user
      env_extra+=("QEMU_LD_PREFIX=$(cross_sysroot)")
      cross_mode="qemu-user"
    else
      local build_triple
      build_triple="$(sh "$src/build-aux/config.guess" 2>/dev/null || sh "$src/config.guess" 2>/dev/null || true)"
      [ -z "$build_triple" ] || cfg+=(--build="$build_triple")
      write_site
      env_extra+=("CONFIG_SITE=$SITE")
      cross_mode="cache"
    fi
    echo "  (compilación cruzada: ${cross_mode})"
  fi
  if [ "$name" = gzip ] && [ "$ARCH" = arm64 ]; then
    # gzip.h hace `#define head (prev+WSIZE)` y luego <signal.h> arrastra asm/sigcontext.h, que en
    # aarch64 tiene un campo llamado `head`: el macro lo rompe. Incluir ese header ANTES (tiene
    # guarda) evita que se lea con el macro activo.
    # Se pasa SOLO a make (no a configure): con CPPFLAGS en configure, el Makefile salió con el
    # contenido preprocesado del header pegado a la variable y el shell reventaba.
    make_extra+=("CPPFLAGS=-include asm/sigcontext.h")
  fi
  if [ "$name" = less ]; then
    # less necesita una biblioteca de terminal: la ncurses estática del sysroot
    local lib dir
    lib=""
    [ -d "$SYSROOT" ] && lib="$(find "$SYSROOT" \( -name 'libncursesw.a' -o -name 'libncurses.a' -o -name 'libtinfo.a' \) 2>/dev/null | head -n1 || true)"
    if [ -z "$lib" ]; then echo "  ! less omitido: no hay ncurses estática en $SYSROOT" >&2; return 0; fi
    # además de la biblioteca hacen falta los headers (termcap.h o curses.h)
    if [ -z "$(find "$SYSROOT" \( -name termcap.h -o -name curses.h \) 2>/dev/null | head -n1 || true)" ]; then
      echo "  ! less omitido: $lib existe pero faltan los headers (termcap.h/curses.h) en $SYSROOT" >&2; return 0
    fi
    dir="$(dirname "$lib")"
    env_extra+=("CPPFLAGS=-I$SYSROOT/include -I$SYSROOT/include/ncursesw -I$SYSROOT/usr/include -I$SYSROOT/usr/include/ncursesw" "LDFLAGS=-L$dir" "LIBS=-l$(basename "$lib" .a | sed 's/^lib//')")
  fi

  mkdir -p "$src/_b"
  # shellcheck disable=SC2046
  ( cd "$src/_b" && env "${env_extra[@]}" ../configure "${cfg[@]}" $(extra_flags "$name") >configure.log 2>&1 ) \
    || {
      tail -n 30 "$src/_b/configure.log" >&2
      if grep -q "cannot run test program" "$src/_b/configure.log" 2>/dev/null; then
        echo "PISTA: configure no puede ejecutar programas de prueba. O registras qemu-user en binfmt_misc" >&2
        echo "       (en NixOS: boot.binfmt.emulatedSystems = [ \"aarch64-linux\" ];), o añades la variable que" >&2
        echo "       pregunta la última línea \"checking ...\" a $SITE (mira config.log)." >&2
      fi
      die "configure de $name falló (log completo: $src/_b/configure.log)"
    }
  # no todos los Makefile (less, por ejemplo) tienen install-strip: si falta, install y strip a mano
  local inst=install-strip
  grep -q '^install-strip:' "$src/_b/Makefile" 2>/dev/null || inst=install
  # less tiene install-strip, pero llama a `install -s` con el strip DEL HOST (x86) sobre un binario
  # aarch64 y falla: lo instalamos sin strip y hacemos el strip cruzado después.
  if [ "$name" = less ]; then inst=install; fi
  ( cd "$src/_b" && make -j"$JOBS" ${make_extra[@]+"${make_extra[@]}"} >make.log 2>&1 \
      && make DESTDIR="$OUT" ${make_extra[@]+"${make_extra[@]}"} "$inst" >install.log 2>&1 ) \
    || {
      # primer error con contexto (el último suele ser ruido de otros trabajos en paralelo)
      { grep -n -m1 -B14 -A4 -E 'error|Error [0-9]' "$src/_b/make.log" 2>/dev/null || true; } >&2
      { tail -n 8 "$src/_b/make.log" 2>/dev/null || true; } >&2
      { tail -n 15 "$src/_b/install.log" 2>/dev/null || true; } >&2
      die "compilar/instalar $name falló (logs en $src/_b)"
    }
  if [ "$inst" = install ]; then
    find "$OUT/usr/bin" -type f -newer "$src/_b/make.log" -exec "${CROSS}strip" --strip-unneeded {} + 2>/dev/null || true
  fi
  touch "$stamp"
}

build_all() {
  need curl; need sha256sum; need tar; need make
  [ -f "$LOCK" ] || die "falta $LOCK: ejecuta primero --update-base"
  mkdir -p "$OUT" "$WORK" "$CACHE"
  local name ver file sha
  while read -r name ver file sha; do
    case "$name" in ''|'#'*) continue ;; esac
    build_one "$name" "$ver" "$file" "$sha"
  done < "$LOCK"
  rm -rf "$OUT"/usr/share/{man,info,doc,locale} "$OUT"/usr/lib/charset.alias "$OUT"/usr/lib/*.la 2>/dev/null || true
  echo "listo: $OUT/usr/bin ($(find "$OUT/usr/bin" -type f 2>/dev/null | wc -l) archivos)"
}

case "${1:-}" in
  --update-base) update_lock ;;
  "") build_all ;;
  *) echo "uso: $0 [--update-base]" >&2; exit 2 ;;
esac
