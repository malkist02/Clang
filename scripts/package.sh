#!/usr/bin/env bash
# Merge binutils, strip, write README, and pack Clang-<version>-<date>.tar.gz.
# usage: package.sh <out-dir>   (prints the tarball path on the last line)
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

out="$(mkdir -p "${1:?out dir}" && cd "$1" && pwd)"
p="$INSTALL_PREFIX"
bin="$p/bin"

if [[ -d "${BINUTILS_PREFIX:-$WORK/binutils}/bin" ]]; then
    cp -a "${BINUTILS_PREFIX:-$WORK/binutils}/." "$p/"
    echo "binutils: $(cat "$p/VERSION")" >>"$p/share/zyc/build-info.txt"
    rm -f "$p/VERSION"
fi

log "Stripping"
# Executables and shared objects only; archives and crt objects keep their symbols.
while IFS= read -r -d '' f; do
    case "$(file -b "$f")" in
        ELF*executable* | ELF*shared\ object*) "$bin/llvm-strip" --strip-all --keep-section=.note.bolt_info "$f" ;;
    esac
done < <(find "$p" -type f -print0)

ver="$("$bin/clang" -dumpversion)"
date="${BUILD_DATE:-$(date -u +%Y%m%d)}"
name="Clang-$ver-$date"
{
    echo "# Quick Info"
    echo "* Build Date : $date"
    echo "* Clang Version : $("$bin/clang" --version | head -n1)"
    echo "* LLD Version : $("$bin/ld.lld" --version | head -n1)"
    echo "* Compiled Based : https://github.com/llvm/llvm-project/commit/$(sed -n 's/^llvm: //p' "$p/share/zyc/build-info.txt")"
    echo
    echo '```'
    cat "$p/share/malkist/build-info.txt"
    echo '```'
} >"$p/README.md"

log "Packing $name.tar.gz"
tar -C "$p" -cf - . | pigz -9 >"$out/$name.tar.gz"
(cd "$out" && sha256sum "$name.tar.gz" >"$name.tar.gz.sha256")
du -sh "$p" "$out/$name.tar.gz"
echo "$out/$name.tar.gz"
