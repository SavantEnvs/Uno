#!/usr/bin/env bash
#
# mayhem/build.sh — builds Uno (sanitized) + the three fuzz harnesses, and the gtest suite (normal flags).
# Dependencies (apt -dev packages + HiGHS under /opt/toolchains/deps) are baked into the image: no network.
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
L=/usr/lib/x86_64-linux-gnu
HIGHS=/opt/toolchains/deps/highs-1.16.0
# MUMPS (sequential) from apt: Debian's library names differ from what cmake/FindMUMPS.cmake searches for
DEP_CMAKE=(-G Ninja -DUSE_OPENMP=OFF
   -DHIGHS="$HIGHS/lib/libhighs.a" -DHIGHS_INCLUDE_DIR="$HIGHS/include/highs"
   -DMUMPS_LIBRARY=$L/libdmumps_seq.a -DMUMPS_COMMON_LIBRARY=$L/libmumps_common_seq.a
   -DMUMPS_PORD_LIBRARY=$L/libpord_seq.a -DMUMPS_MPISEQ_LIBRARY=$L/libmpiseq_seq.a -DMUMPS_INCLUDE_DIR=/usr/include
   "-DAUXILIARY_LIBRARIES=$HIGHS/lib/libhighs_extras.a;-lesmumps;-lscotch;-lscotcherr;-lz")
DEPS_LIBS=("$HIGHS/lib/libhighs.a" "$HIGHS/lib/libhighs_extras.a" $L/libdmumps_seq.a $L/libmumps_common_seq.a $L/libpord_seq.a $L/libmpiseq_seq.a
   -lesmumps -lscotch -lscotcherr -lmetis -lz -llapack -lblas -lgfortran -lpthread -ldl)
DEFS=(-DHAS_HIGHS -DHAS_MUMPS -DHAS_METIS -DHAS_MUMPS_MPISEQ_LIBRARY)

# 1) sanitized Uno library. The first configure runs without the sanitizer flags: CMake's Fortran/C interface
#    probe (FortranCInterface) fails to compile with them, and its result is cached for the second configure.
#    No CMAKE_BUILD_TYPE: upstream's Release flags are "-O3 -DNDEBUG", which would compile out Uno's asserts, so
#    the fuzz builds use an empty build type with explicit -O1 (asserts stay on). The library also gets
#    -fsanitize=fuzzer-no-link so libFuzzer sees edge coverage inside Uno, not just in the harness.
F="$SANITIZER_FLAGS $DEBUG_FLAGS -O1"
FL="$F -fsanitize=fuzzer-no-link"
cmake -S . -B mayhem/build-fuzz "${DEP_CMAKE[@]}" -DCMAKE_BUILD_TYPE= >/dev/null
cmake -S . -B mayhem/build-fuzz -DCMAKE_C_FLAGS="$FL" -DCMAKE_CXX_FLAGS="$FL" >/dev/null
cmake --build mayhem/build-fuzz --target uno_static -j"$MAYHEM_JOBS"

# 2) harnesses: fuzzer binary + standalone reproducer
$CC $FL -c "$STANDALONE_FUZZ_MAIN" -o mayhem/build-fuzz/standalone_main.o
$CXX $F -c mayhem/lsan_off.cc -o mayhem/build-fuzz/lsan_off.o
for h in fuzz_option_file fuzz_option_set fuzz_capi; do
   common=($FL -std=c++17 "${DEFS[@]}" -Iuno -Imayhem/build-fuzz/include -Iinterfaces/C -isystem "$HIGHS/include/highs")
   $CXX "${common[@]}" $LIB_FUZZING_ENGINE mayhem/$h.cpp mayhem/build-fuzz/lsan_off.o mayhem/build-fuzz/libuno.a \
      "${DEPS_LIBS[@]}" -o "/mayhem/$h"
   $CXX "${common[@]}" mayhem/$h.cpp mayhem/build-fuzz/standalone_main.o mayhem/build-fuzz/lsan_off.o \
      mayhem/build-fuzz/libuno.a "${DEPS_LIBS[@]}" -o "/mayhem/$h-standalone"
done

# 3) upstream's gtest suite + AMPL tests, normal flags (gtest from apt's sources: no FetchContent download).
#    ASL2 is built with plain flags here so the AMPL gtests and the uno_ampl ctest cases are part of the oracle.
ASL=/opt/toolchains/deps/asl-ca98a50/src
cmake -S "$ASL" -B mayhem/build-test-asl -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_ASL_LIB=OFF -DBUILD_ASL2_LIB=ON -DUSE_LTO=OFF \
   -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS" >/dev/null
cmake --build mayhem/build-test-asl -j"$MAYHEM_JOBS"
cmake -S . -B mayhem/build-test "${DEP_CMAKE[@]}" -DCMAKE_BUILD_TYPE=Release -DENABLE_TESTS=ON \
   -DAMPLSOLVER="$SRC/mayhem/build-test-asl/lib/libasl2.a" \
   -DFETCHCONTENT_SOURCE_DIR_GOOGLETEST=/usr/src/googletest -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
   -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS" -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" >/dev/null
cmake --build mayhem/build-test --target run_unotest uno_ampl -j"$MAYHEM_JOBS"

# 4) uno_ampl (AFL file-input target): ASL2 and Uno built with afl-clang-fast + the sanitizers. The .nl reader
#    (ASL) calls exit() on malformed files, so this is a file-input target rather than a libFuzzer harness.
export AFL_QUIET=1
# Classic instrumentation: the default (PCGUARD) sizes the map to the edge count (~87k here, > the 64k map the
# fuzzer allocates), which breaks coverage collection; CLASSIC keeps the standard 64k map.
export AFL_LLVM_INSTRUMENT=CLASSIC
AFLENV=(env CC=afl-clang-fast CXX=afl-clang-fast++)
# ASL2 (third-party, built with the fuzz flags) does pointer arithmetic on a null base on every valid .nl file
# (misc.c:864, "applying non-zero offset to null pointer"): relax only that UBSan check, for ASL2 only, so
# the target is not dead on arrival. ASan and the rest of UBSan stay halting.
ASL_F="$F"
[ -z "$SANITIZER_FLAGS" ] || ASL_F="$F -fno-sanitize=pointer-overflow"
"${AFLENV[@]}" cmake -S "$ASL" -B mayhem/build-afl/asl -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_ASL_LIB=OFF \
   -DBUILD_ASL2_LIB=ON -DCMAKE_C_FLAGS="$ASL_F" -DCMAKE_CXX_FLAGS="$ASL_F" >/dev/null
cmake --build mayhem/build-afl/asl -j"$MAYHEM_JOBS"
AFL_AUX="${DEP_CMAKE[-1]#-DAUXILIARY_LIBRARIES=};$SRC/mayhem/build-fuzz/lsan_off.o"
"${AFLENV[@]}" cmake -S . -B mayhem/build-afl/uno "${DEP_CMAKE[@]:0:${#DEP_CMAKE[@]}-1}" -DCMAKE_BUILD_TYPE= "-DAUXILIARY_LIBRARIES=$AFL_AUX" \
   -DAMPLSOLVER="$SRC/mayhem/build-afl/asl/lib/libasl2.a" >/dev/null
"${AFLENV[@]}" cmake -S . -B mayhem/build-afl/uno -DCMAKE_C_FLAGS="$F" -DCMAKE_CXX_FLAGS="$F" >/dev/null
# FortranCInterface's probe cannot link with the afl compilers: reuse the header the plain-clang build generated
mkdir -p mayhem/build-afl/uno/include
cp mayhem/build-fuzz/include/fortran_interface.h mayhem/build-afl/uno/include/fortran_interface.h
cmake --build mayhem/build-afl/uno --target uno_ampl -j"$MAYHEM_JOBS"
cp mayhem/build-afl/uno/uno_ampl /mayhem/uno_ampl
