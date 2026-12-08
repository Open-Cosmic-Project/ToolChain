# needed_libs.sh — copia al rootfs las bibliotecas dinámicas (NEEDED) que le faltan, de forma
# transitiva (si libinput necesita libX, también se copia libX). Se hace "source" desde package_image.sh.
#
# Uso:  install_needed_libs <rootfs> [otro-rootfs-que-ya-tiene-libs ...]
# Busca en: $GLIBC_LIBDIR y en toolchain/sysroot-$ARCH/{lib,usr/lib,lib64} (hasta 2 niveles, por multiarch).
# Necesita: $ARCH, $ROOT_DIR, $CROSS_PREFIX, $GLIBC_LIBDIR y la función log (las define package_image.sh).
install_needed_libs() {
  local rootfs="$1"; shift
  local others=("$@")
  local readelf="${CROSS_PREFIX:-}readelf"
  command -v "$readelf" >/dev/null 2>&1 || { log "  ! [libs] $readelf no disponible; no resuelvo dependencias"; return 0; }

  local search=() d
  for d in "${GLIBC_LIBDIR:-}" "$ROOT_DIR/toolchain/sysroot-$ARCH/lib" "$ROOT_DIR/toolchain/sysroot-$ARCH/usr/lib" "$ROOT_DIR/toolchain/sysroot-$ARCH/lib64"; do
    [ -n "$d" ] && [ -d "$d" ] && search+=("$d")
  done

  mkdir -p "$rootfs/usr/lib"
  local pass changed f lib found o have
  local -A missing=()
  for pass in 1 2 3 4 5 6 7 8; do
    changed=0
    while IFS= read -r f; do
      "$readelf" -h "$f" >/dev/null 2>&1 || continue            # no es ELF
      while IFS= read -r lib; do
        have=0
        [ -e "$rootfs/usr/lib/$lib" ] && have=1
        if [ "$have" -eq 0 ]; then
          for o in "${others[@]+"${others[@]}"}"; do [ -e "$o/usr/lib/$lib" ] && have=1; done
        fi
        [ "$have" -eq 1 ] && continue
        found=""
        for d in "${search[@]+"${search[@]}"}"; do
          found="$(find "$d" -maxdepth 2 \( -type f -o -type l \) -name "$lib" 2>/dev/null | head -n1 || true)"
          [ -n "$found" ] && break
        done
        if [ -n "$found" ]; then
          cp -L "$found" "$rootfs/usr/lib/$lib"
          log "  + [libs] usr/lib/$lib  (de ${found#"$ROOT_DIR"/})"
          changed=1
        else
          missing["$lib"]=1
        fi
      done < <("$readelf" -d "$f" 2>/dev/null | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
    done < <(find "$rootfs/usr/bin" "$rootfs/usr/lib" -type f 2>/dev/null)
    [ "$changed" -eq 1 ] || break
  done
  for lib in "${!missing[@]}"; do
    [ -e "$rootfs/usr/lib/$lib" ] || log "  ! [libs] no encuentro $lib en glibc ni en el sysroot"
  done
  return 0
}
