#!/usr/bin/env bash
# Single-call MSVC + build-slot.sh + CMake configure/build wrapper with compact output.
# Full build output is saved to <worktree>/build/.last-build.log.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${REPO_DIR:-$HOME/projects/cockatrice}"
QT_DIR="${QT_DIR:-C:/Qt/6.10.3/msvc2022_64}"
VCPKG_TOOLCHAIN_FILE="${VCPKG_TOOLCHAIN_FILE:-$REPO_DIR/vcpkg/scripts/buildsystems/vcpkg.cmake}"
VCPKG_INSTALLED_DIR="${VCPKG_INSTALLED_DIR:-$REPO_DIR/build/vcpkg_installed}"
VS_VCVARS="${VS_VCVARS:-C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat}"

usage() {
  cat <<'EOF'
Usage: bash scripts/quiet-build.sh [--light|--heavy] [--configure] <worktree> [target...]

Options:
  --light       Reserve 1 build-slot (-j 2). Default for warm incremental builds.
  --heavy       Reserve 2 build-slots (-j 4). Default for cold/configure builds.
  --configure   Force CMake configure even if build/build.ninja already exists.
  -h, --help    Show this help message and exit.
EOF
}

slot_override=""
force_configure=0

while [ $# -gt 0 ]; do
  case "$1" in
    --light) slot_override="--light"; shift ;;
    --heavy) slot_override="--heavy"; shift ;;
    --configure) force_configure=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "quiet-build: unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
done

if [ $# -lt 1 ]; then
  usage >&2
  exit 2
fi

wt_arg="$1"
shift
targets=("$@")

wt=$(cd "$wt_arg" 2>/dev/null && pwd)
if [ -z "$wt" ] || [ ! -f "$wt/CMakeLists.txt" ]; then
  echo "FAIL (exit 2, 0s): invalid worktree '$wt_arg' (missing CMakeLists.txt)" >&2
  exit 2
fi

ccache_bin="${CCACHE_BIN:-$(command -v ccache 2>/dev/null || echo "${LOCALAPPDATA:-}/Programs/ccache/ccache.exe")}"
if [ "${SLICE_NO_CCACHE:-0}" = "1" ] || [ ! -f "$ccache_bin" ]; then
  ccache_flags="-DUSE_CCACHE=OFF"
else
  ccache_flags="-DUSE_CCACHE=ON -DCCACHE_PROGRAM=$ccache_bin"
fi

need_configure=0
if [ "$force_configure" -eq 1 ] || [ ! -f "$wt/build/build.ninja" ] || [ ! -f "$wt/build/CMakeCache.txt" ]; then
  need_configure=1
elif [ "${SLICE_DEBUG_INFO:-0}" != "1" ] && ! grep -q '^COCKATRICE_DEBUG_INFO_LEVEL:STRING=0$' "$wt/build/CMakeCache.txt" 2>/dev/null; then
  need_configure=1
elif [ "${SLICE_NO_CCACHE:-0}" != "1" ] && [ -f "$ccache_bin" ] && ! grep -q '^USE_CCACHE:BOOL=ON$' "$wt/build/CMakeCache.txt" 2>/dev/null; then
  need_configure=1
fi

if [ -n "$slot_override" ]; then
  slot_flag="$slot_override"
elif [ "$need_configure" -eq 1 ]; then
  slot_flag="--heavy"
else
  slot_flag="--light"
fi

mkdir -p "$wt/build"
log="$wt/build/.last-build.log"
cmd_file="$wt/build/.quiet-build-$$.cmd"

cleanup() {
  rm -f "$cmd_file" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

debug_flag=""
if [ "${SLICE_DEBUG_INFO:-0}" != "1" ]; then
  debug_flag="-DCOCKATRICE_DEBUG_INFO_LEVEL=0"
fi

target_args=""
target_desc="default"
if [ ${#targets[@]} -gt 0 ]; then
  target_desc="${targets[*]}"
  target_args="--target"
  for t in "${targets[@]}"; do
    target_args="$target_args $t"
  done
fi

{
  echo "@echo off"
  echo "call \"$VS_VCVARS\" >nul || exit /b 1"
  qt_win=$(cygpath -w "$QT_DIR" 2>/dev/null || echo "$QT_DIR")
  echo "set \"PATH=${qt_win}\\bin;C:\\Program Files\\CMake\\bin;%PATH%\""
  if [ "$need_configure" -eq 1 ]; then
    echo "cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Debug -DCMAKE_PREFIX_PATH=$QT_DIR -DCMAKE_TOOLCHAIN_FILE=$VCPKG_TOOLCHAIN_FILE -DVCPKG_INSTALLED_DIR=$VCPKG_INSTALLED_DIR -DWITH_CLIENT=0 -DWITH_ORACLE=0 -DWITH_SERVER=1 -DTEST=1 $debug_flag $ccache_flags || exit /b 1"
  fi
  echo "cmake --build build -j %BUILD_JOBS% $target_args || exit /b 1"
} > "$cmd_file"

cmd_win=$(cygpath -w "$cmd_file" 2>/dev/null || echo "$cmd_file")

cd "$wt" || exit 2
start_ts=$(date +%s)
bash "$SCRIPT_DIR/build-slot.sh" "$slot_flag" cmd.exe //c "$cmd_win" > "$log" 2>&1
rc=$?
elapsed=$(( $(date +%s) - start_ts ))

if [ "$rc" -eq 0 ]; then
  echo "OK (${elapsed}s): ${target_desc}"
  exit 0
fi

echo "FAIL (exit ${rc}, ${elapsed}s): ${target_desc} [log: ${log}]"
failed_lines=$(grep -E '^FAILED:' "$log" 2>/dev/null | sed -E 's/[[:space:]]+cmd\.exe.*//' | head -n 10)
err_lines=$(grep -E 'error C|error LNK|fatal error|CMake Error|ninja: error|corrupt COFF|undefined reference' "$log" 2>/dev/null | head -n 40)
if [ -n "$failed_lines" ] || [ -n "$err_lines" ]; then
  [ -n "$failed_lines" ] && printf '%s\n' "$failed_lines"
  [ -n "$err_lines" ] && printf '%s\n' "$err_lines"
else
  tail -n 30 "$log" 2>/dev/null
fi
exit "$rc"
