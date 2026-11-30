#!/usr/bin/env bash
#
# mayhem/build.sh — build SingleApplication's fuzz harness and the functional self-test.
#
# SingleApplication is two .cpp files + two QObject headers (needs moc) on top of Qt Core + Network
# (Debian's qtbase5-dev, installed by mayhem/Dockerfile). The library is compiled straight from the
# upstream sources, once instrumented (fuzz) and once with normal flags (self-test), all objects
# under mayhem/build/ (gitignored). Re-runnable and offline: nothing is fetched.
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${STANDALONE_FUZZ_MAIN:=/opt/mayhem/StandaloneFuzzTargetMain.c}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

MOC=/usr/lib/qt5/bin/moc
QTINC=/usr/include/x86_64-linux-gnu/qt5
DEFS="-DQAPPLICATION_CLASS=QCoreApplication"
INC="-I$SRC -I$QTINC -I$QTINC/QtCore -I$QTINC/QtNetwork"
QTLIBS="-lQt5Network -lQt5Core"
B="$SRC/mayhem/build"
mkdir -p "$B/moc" "$B/fuzz" "$B/test"

# moc output (do not pass -fPIC to moc: it turns it into an #include).
$MOC $DEFS $INC "$SRC/singleapplication.h" -o "$B/moc/moc_singleapplication.cpp"
$MOC $DEFS $INC "$SRC/singleapplication_p.h" -o "$B/moc/moc_singleapplication_p.cpp"

LIBSRCS="$SRC/singleapplication.cpp $SRC/singleapplication_p.cpp $B/moc/moc_singleapplication.cpp $B/moc/moc_singleapplication_p.cpp"

# compile <outdir> <flags...> : every library TU into <outdir>
compile_lib() {
  local out="$1"; shift
  local objs=()
  for s in $LIBSRCS; do
    local o="$out/$(basename "${s%.cpp}").o"
    $CXX -std=c++17 -fPIC "$@" $DEFS $INC -c "$s" -o "$o"
    objs+=("$o")
  done
  LIBOBJS="${objs[*]}"
}

# 1) Fuzz build: library + harness instrumented with the sanitizers and SanitizerCoverage
# (-fsanitize=fuzzer-no-link, unconditional so a SANITIZER_FLAGS= build still has coverage), DWARF 3.
# $LIB_FUZZING_ENGINE only instruments at link time, so without this the library has 0 edges.
FFLAGS="-O1 $SANITIZER_FLAGS -fsanitize=fuzzer-no-link $DEBUG_FLAGS"
compile_lib "$B/fuzz" $FFLAGS
FUZZOBJS="$LIBOBJS"
$CXX -std=c++17 -fPIC $FFLAGS $DEFS $INC -c "$SRC/mayhem/fuzz_local_socket.cpp" -o "$B/fuzz/fuzz_local_socket.o"
$CXX $FFLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$B/fuzz/lsan_off.o"
$CC $FFLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$B/fuzz/standalone_main.o"

$CXX $FFLAGS $LIB_FUZZING_ENGINE "$B/fuzz/fuzz_local_socket.o" $FUZZOBJS "$B/fuzz/lsan_off.o" \
    $QTLIBS -o "$SRC/fuzz_local_socket"
$CXX $FFLAGS "$B/fuzz/standalone_main.o" "$B/fuzz/fuzz_local_socket.o" $FUZZOBJS "$B/fuzz/lsan_off.o" \
    $QTLIBS -o "$SRC/fuzz_local_socket-standalone"

# 2) Functional self-test: library with NORMAL flags (no sanitizers) + mayhem/sa_selftest.cpp.
TFLAGS="-O2 $COVERAGE_FLAGS"
compile_lib "$B/test" $TFLAGS
$CXX -std=c++17 -fPIC $TFLAGS $DEFS $INC "$SRC/mayhem/sa_selftest.cpp" $LIBOBJS $QTLIBS \
    -o "$B/test/sa_selftest"

echo "built: $SRC/fuzz_local_socket $SRC/fuzz_local_socket-standalone $B/test/sa_selftest"
