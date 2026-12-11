# syntax=docker/dockerfile:1

ARG ROCM_IMAGE="docker.io/mixa3607/rocm-gfx906:10.1-complete"
ARG ROCM_ARCH="gfx906"
ARG STRATA_REPO="https://github.com/Niko1221/Strata.git"
ARG STRATA_BRANCH="v0.2.29"
ARG STRATA_COMMIT=""
ARG STRATA_PATCH="v0.2.29.patch"
ARG CMAKE_HIP_FLAGS=""
ARG CCACHE_MAXSIZE="2G"
# Which picture reader(s) the component carries: cpu = strata-vision (the CPU
# reader a card under 24 GB of VRAM gets by default, and the fallback of the GPU
# one), gpu = strata-vision-hip, both = the two programs upstream's AMD packages
# carry. cpu is the default here: gfx906 pictures run on the processor, which
# keeps the ~1-1.4 GB of VRAM for the experts and stays off the GPU reader that
# upstream checks on no gfx906 card (docs/AMD_HIP.md).
ARG STRATA_PICTURE_READER="cpu"
# The image carries two engines: strata (the Flash-Next geometry, Qwen3.8-Flash-Next)
# under components/engine/, and the same source built at -DSTRATA_GEOMETRY=q4_lite
# (Qwen4-35B-A3B, the Unsloth GGUF builds) as the shape component strata-q4-lite
# under components/shapes/q4_lite/engine/ — the layout upstream's release images
# use (terminal/strata_control/shape_engine.py). The Hy4-Flash engine is no longer
# built here; its gfx906 kernel routing lives in the shjszwh/mi50-Strata fork
# (upstream PR #7121) for whoever needs it.

############# Base image #############
FROM ${ROCM_IMAGE} AS rocm_base

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates libatomic1 libgomp1 python3 tini git python3-venv && \
    rm -rf /var/lib/apt/lists/*

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8
WORKDIR /src

############# Prepare code #############
FROM rocm_base AS files_strata
ARG STRATA_REPO
ARG STRATA_BRANCH
ARG STRATA_COMMIT
ARG STRATA_PATCH

RUN <<'EOF' bash
  set -euo pipefail
  git clone --depth 1 --branch "${STRATA_BRANCH}" "${STRATA_REPO}" .
  if [ -n "${STRATA_COMMIT:-}" ]; then
      git fetch --depth 1 origin "$STRATA_COMMIT"
      git checkout --detach FETCH_HEAD
  fi
  git rev-parse HEAD > SOURCE_COMMIT
EOF

COPY patch/${STRATA_PATCH} /tmp/strata.patch
RUN git apply --allow-empty /tmp/strata.patch && rm -rf .git

############# Build #############
FROM rocm_base AS build_strata
ARG ROCM_ARCH
ARG CMAKE_HIP_FLAGS
ARG CCACHE_MAXSIZE
ARG STRATA_PICTURE_READER

RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential cmake ninja-build ccache && \
    rm -rf /var/lib/apt/lists/*
COPY --from=files_strata /src /src
WORKDIR /src

ENV CCACHE_DIR=/ccache CCACHE_MAXSIZE=${CCACHE_MAXSIZE}
RUN --mount=type=cache,target=/ccache <<'EOF_DOCKERFILE' bash
set -eo pipefail

CMAKE_COMMON_ARGS=(
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_C_COMPILER="$ROCM_PATH/llvm/bin/clang"
  -DCMAKE_CXX_COMPILER="$ROCM_PATH/llvm/bin/clang++"
  -DCMAKE_C_COMPILER_LAUNCHER=ccache
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
  -DCMAKE_C_FLAGS="-w"
  -DCMAKE_CXX_FLAGS="-w"
  -DSTRATA_PORTABLE=ON
)

CMAKE_HIP_ARGS=(
  "${CMAKE_COMMON_ARGS[@]}"
  -DCMAKE_HIP_ARCHITECTURES="$ROCM_ARCH"
  -DCMAKE_HIP_COMPILER="$ROCM_PATH/llvm/bin/clang++"
  -DCMAKE_HIP_COMPILER_LAUNCHER=ccache
  -DCMAKE_HIP_FLAGS="${CMAKE_HIP_FLAGS} -w"
  -DCMAKE_HIP_COMPILER_ROCM_ROOT="$ROCM_PATH"
  -DCMAKE_PREFIX_PATH="$ROCM_PATH"
)

# The engine: the gfx906 source build of docs/AMD_HIP.md (wave64 compat layer,
# STRATA_HIP_GFX906, no wave32 HIP backend).  strata-inkling is off: STRATA_HIP_GFX906
# forces STRATA_ENABLE_CUDA on (every .cu is compiled as HIP) and inkling2's CUDA
# lane reacts to that flag with enable_language(CUDA), which stops configure at
# "Failed to find nvcc" (src/inkling2/CMakeLists.txt:197, new since v0.2.16).  It is
# not part of the package, and upstream's own Dockerfile.src has the same switch.
# strata-hy4 is off: the image no longer carries the Hy4-Flash engine.
cmake -S engine -B build -G Ninja \
  "${CMAKE_HIP_ARGS[@]}" \
  -DSTRATA_HIP_GFX906=ON \
  -DSTRATA_ENABLE_HIP=OFF \
  -DSTRATA_BUILD_INKLING=OFF \
  -DSTRATA_BUILD_HY4=OFF \
  -DSTRATA_BUILD_TESTS=OFF

# tools/packaging/engine_targets.sh answers "strata strata_kq" even where ninja
# rejects strata_kq (its dry-run probe exits 0), so decide from the build graph.
targets="strata"
if grep -qE '^build [^:]*libstrata_kq\.so' build/build.ninja 2>/dev/null; then
  targets="strata strata_kq"
fi
echo "engine targets: $targets"
cmake --build build --target $targets --parallel "$(nproc)"

# The Qwen4-35B-A3B engine: the same gfx906 source build at the q4_lite geometry
# (-DSTRATA_GEOMETRY=q4_lite, cmake/strata_geometry.cmake), in its own build tree.
# It is the Strata engine program compiled for the q4_lite shape (the Unsloth GGUF
# builds of Qwen4-35B-A3B). The geometry adds STRATA_WITH_LOOP (loop_adapter.cu,
# its cuda names all mapped by the compat layer) and the fp8 KV code (kv_fp8.hpp)
# the patch's force-include keeps compiling; STRATA_Q4_OPT stays off (the CUDA
# lane only).
#
# The standalone strata-q4-lite host of the .strata packs (Compact / Balanced /
# Ultra) is built further down, in its own CMake project (engine/src/q4lite), and
# packaged into this same component: a .strata tier runs on that program, and a
# package without it makes the Terminal say "needs a newer engine"
# (shape_engine.check_program).
cmake -S engine -B build-q4lite -G Ninja \
  "${CMAKE_HIP_ARGS[@]}" \
  -DSTRATA_HIP_GFX906=ON \
  -DSTRATA_ENABLE_HIP=OFF \
  -DSTRATA_BUILD_INKLING=OFF \
  -DSTRATA_BUILD_HY4=OFF \
  -DSTRATA_GEOMETRY=q4_lite \
  -DSTRATA_BUILD_TESTS=OFF
targets_q4lite="strata"
if grep -qE '^build [^:]*libstrata_kq\.so' build-q4lite/build.ninja 2>/dev/null; then
  targets_q4lite="strata strata_kq"
fi
echo "q4_lite engine targets: $targets_q4lite"
cmake --build build-q4lite --target $targets_q4lite --parallel "$(nproc)"

# strata-q4-lite: the standalone host of the owner's .strata packs (Compact /
# Balanced / Ultra), a CMake project of its own (engine/src/q4lite) that compiles
# Ling's S_K kernels and the Flash-Next kernels at the q4_lite geometry into its
# own target. Its Q4LITE_HIP lane is written for wave32 RDNA, which is why the
# v0.2.29 preset patch makes the gfx906 arch take the platform compat layer
# (logical-32-lane warps) and STRATA_HIP_GFX906 instead of STRATA_WMMA_GFX11; the
# wave32-only intrinsics stay behind their own __gfx11__/__gfx12__ guards and the
# WMMA bodies are never selected on this card at run time (the host checks
# gcnArchName). A wave32 card is unaffected: the branch is gated on the arch name.
cmake -S engine/src/q4lite -B build-q4lite-host -G Ninja \
  "${CMAKE_HIP_ARGS[@]}" \
  -DQ4LITE_HIP=ON \
  -DQ4LITE_HIP_ARCH="$ROCM_ARCH" \
  -DQ4LITE_VENDORED_ZSTD=ON \
  -DCMAKE_CXX_FLAGS="-DSTRATA_GGUF_MAIN_DISABLED=1"
cmake --build build-q4lite-host --target strata-q4-lite --parallel "$(nproc)"
[ -x build-q4lite-host/strata-q4-lite ] || { echo "strata-q4-lite was not built"; exit 1; }

# The picture readers: terminal/tools/vision, its own tower as plain C++17 on the
# CPU and on hipBLAS for the card. The CPU program is named strata-vision and is
# the reader a card under 24 GB of VRAM gets by default (strata_control/
# vision_reader.py); the GPU one is strata-vision-hip, built only when asked for.
case "$STRATA_PICTURE_READER" in
cpu|gpu|both) ;;
*)
  echo "STRATA_PICTURE_READER must be cpu, gpu or both (got '$STRATA_PICTURE_READER')" >&2
  exit 1
  ;;
esac

if [ "$STRATA_PICTURE_READER" != "gpu" ]; then
  # No CUDA/HIP switch: this builds the CPU reader, so the program keeps its
  # default name strata-vision.
  cmake -S terminal/tools/vision -B build-vision-cpu -G Ninja \
    "${CMAKE_COMMON_ARGS[@]}" \
    -DSTRATA_PORTABLE=ON
  cmake --build build-vision-cpu --target strata-vision --parallel "$(nproc)"
fi

if [ "$STRATA_PICTURE_READER" != "cpu" ]; then
  # The GPU reader (its own tower on hipBLAS). Upstream checks pictures on no
  # gfx906 card (docs/AMD_HIP.md), which is why this is not the default here.
  cmake -S terminal/tools/vision -B build-vision -G Ninja \
    "${CMAKE_HIP_ARGS[@]}" \
    -DSTRATA_VISION_HIP=ON \
    -DSTRATA_VISION_HIP_ARCHS="$ROCM_ARCH"
  cmake --build build-vision --target strata-vision --parallel "$(nproc)"
fi

mkdir -p /stage
cp build/strata /stage/
[ -f build/libstrata_kq.so ] && cp build/libstrata_kq.so /stage/ || true
# A component without its reader starts text-only, and the `[ -f ] && cp || true`
# used here once dropped the CPU reader for a whole release: stage the reader the
# parameter asked for, and stop the build when it is not there.
if [ "$STRATA_PICTURE_READER" != "gpu" ]; then
  cp build-vision-cpu/bin/strata-vision /stage/
  if [ ! -x /stage/strata-vision ]; then
    echo "the CPU picture reader was not built: ${STRATA_PICTURE_READER} needs build-vision-cpu/bin/strata-vision" >&2
    exit 1
  fi
fi
if [ "$STRATA_PICTURE_READER" != "cpu" ]; then
  cp build-vision/bin/strata-vision-hip /stage/
  if [ ! -x /stage/strata-vision-hip ]; then
    echo "the GPU picture reader was not built: ${STRATA_PICTURE_READER} needs build-vision/bin/strata-vision-hip" >&2
    exit 1
  fi
fi

version="$(sed -n 's/^[[:space:]]*project([^)]*VERSION[[:space:]]*\([0-9][0-9.]*\).*/\1/p' engine/CMakeLists.txt | head -1)"
# vision_archs only when a GPU reader is in the package: the CPU one has no gfx
# code, and the field is what hip_reader() reads as "built for these cards".
vision_archs=""
[ "$STRATA_PICTURE_READER" = "cpu" ] || vision_archs=", \"vision_archs\": \"$ROCM_ARCH\""
cat > /stage/BUILD.json <<JSON
{"version": "${version:-dev}", "source": "docker build", "archs": "$ROCM_ARCH", "portable": true, "vision": "$STRATA_PICTURE_READER"$vision_archs}
JSON
cat /stage/BUILD.json

python3 tools/packaging/stage_tuning.py --stage /stage --archs "$ROCM_ARCH" --rocm "$ROCM_PATH"
python3 tools/packaging/package_engine.py \
  --src /stage --backend hip --arch "$ROCM_ARCH" \
  --version "${version:-dev}" --variant "$ROCM_ARCH" \
  --out /out/components/engine \
  --build-id "$(cat SOURCE_COMMIT 2>/dev/null || echo unknown)" \
  --allow-lib libhipblas.so.3 \
  --allow-lib libhipblaslt.so.1 \
  --allow-lib librocblas.so.5 \
  --allow-lib libamdhip64.so.7

# The Qwen4-35B-A3B engine as its own component under components/shapes/q4_lite/engine/
# (strata_control/shape_engine.py: component strata-q4-lite, beside the Strata
# engine's components/engine/ and never inside it; package_engine.py --shape
# q4_lite writes "shape": "q4_lite" into the manifest and keeps strata as the
# entrypoint). Unlike the custom hy4 runner, q4_lite is a compile of the Strata
# engine: the package goes through the same hipBLASLt tuning check (q4_lite is not
# a CUSTOM_SHAPE) and carries the same picture reader; the engine must name its
# geometry (strata --geometry = q4_lite, checked in the final stage).
mkdir -p /stage-q4lite /out/components/shapes/q4_lite/engine
cp build-q4lite/strata /stage-q4lite/
[ -f build-q4lite/libstrata_kq.so ] && cp build-q4lite/libstrata_kq.so /stage-q4lite/ || true
# The second program of this component: the standalone host the .strata tiers run
# on (qwen4_family.STRATA_PROGRAM; the Terminal resolves it with
# engine_component.program_path and starts it after check_program asks it for
# --version). Its own name, so the GGUF builds keep using `strata`.
cp build-q4lite-host/strata-q4-lite /stage-q4lite/
# The same reader binaries the main component carries (the reader is
# geometry-independent); their presence was already enforced above.
if [ "$STRATA_PICTURE_READER" != "gpu" ]; then
  cp build-vision-cpu/bin/strata-vision /stage-q4lite/
fi
if [ "$STRATA_PICTURE_READER" != "cpu" ]; then
  cp build-vision/bin/strata-vision-hip /stage-q4lite/
fi
cat > /stage-q4lite/BUILD.json <<JSON
{"version": "${version:-dev}", "source": "docker build", "archs": "$ROCM_ARCH", "portable": true, "vision": "$STRATA_PICTURE_READER"$vision_archs, "shape": "q4_lite"}
JSON
cat /stage-q4lite/BUILD.json
python3 tools/packaging/stage_tuning.py --stage /stage-q4lite --archs "$ROCM_ARCH" --rocm "$ROCM_PATH"
# --tree is what upstream's shape packages pass (tools/packaging/build_hip_linux.sh:
# `--tree $shape_pkg`). Without it package_engine.py's select() only takes its
# `wanted()` whitelist at the top level, which does not name a shape's extra
# program, so strata-q4-lite was dropped from the manifest and the component
# claimed to have it while check_program could not find it.
python3 tools/packaging/package_engine.py \
  --src /stage-q4lite --backend hip --arch "$ROCM_ARCH" --shape q4_lite \
  --version "${version:-dev}" --variant "${ROCM_ARCH}-q4-lite" \
  --out /out/components/shapes/q4_lite/engine \
  --build-id "$(cat SOURCE_COMMIT 2>/dev/null || echo unknown)" \
  --tree --notes "AMD $ROCM_ARCH build: engine at q4_lite (GGUF) and strata-q4-lite (.strata tiers)" \
  --allow-lib libhipblas.so.3 \
  --allow-lib libhipblaslt.so.1 \
  --allow-lib librocblas.so.5 \
  --allow-lib libamdhip64.so.7
EOF_DOCKERFILE

############# Copy and install all #############
FROM rocm_base AS final

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      tini ca-certificates libgomp1 libatomic1 python3 python3-venv \
      libdrm2 libdrm-amdgpu1 libelf1t64 libtinfo6 libpci3 && \
    rm -rf /var/lib/apt/lists/*

COPY --from=files_strata /src/terminal /opt/strata/terminal
COPY --from=build_strata /out/components/engine/ /opt/strata/components/engine/
COPY --from=build_strata /out/components/shapes/ /opt/strata/components/shapes/
COPY --from=files_strata /src/tools/docker/entrypoint.sh /opt/strata/entrypoint.sh
COPY --from=files_strata /src/tools/docker/healthcheck.sh /opt/strata/healthcheck.sh
COPY --from=files_strata /src/tools/docker/strata-wrapper.sh /usr/local/bin/strata
RUN chmod 0755 /opt/strata/entrypoint.sh /opt/strata/healthcheck.sh /usr/local/bin/strata

# The Terminal's private runtime: upstream ships a pinned CPython in the release
# archive, here a venv with the same pins of terminal/requirements*.txt.
RUN set -eux; \
    cd /opt/strata/terminal; \
    python3 -m venv python; \
    python/bin/pip install --no-cache-dir -r requirements.txt -r requirements-monitor.txt; \
    bin/strata --version

# The component manifest hashes, every library of the programs resolves against
# the package or the base image's ROCm, and the programs start: the engine
# (strata --version, no card needed), the picture reader this image was built
# with, and a shape component's engine names its geometry (strata --geometry =
# the shape's folder name, the same check strata_control/shape_engine.py
# check_geometry runs when a shape engine is installed).
RUN set -e; \
    for d in /opt/strata/components/engine/*/ /opt/strata/components/shapes/*/engine/*/; do \
      [ -d "$d" ] || continue; \
      echo "== $d"; \
      PYTHONPATH=/opt/strata/terminal /opt/strata/terminal/python/bin/python3 -c 'import sys; from pathlib import Path; from strata_control import engine_component as ec; ec.verify(ec.read_manifest_any(Path(sys.argv[1])), full=True)' "$d"; \
      readers=0; \
      for f in "$d"strata "$d"strata-q4-lite "$d"strata-vision "$d"strata-vision-hip; do \
        [ -f "$f" ] || continue; \
        miss=$(LD_LIBRARY_PATH="$d:/opt/rocm/lib" ldd "$f" 2>/dev/null | grep 'not found' | grep -v -E 'libcuda\.so|libnvidia|libhsa-runtime64|libdrm_amdgpu' || true); \
        if [ -n "$miss" ]; then echo "MISSING LIBS in $f"; echo "$miss"; exit 1; fi; \
        case "${f##*/}" in strata-vision|strata-vision-hip) readers=$((readers + 1)); "$f" --version;; *) LD_LIBRARY_PATH="$d:/opt/rocm/lib" "$f" --version;; esac; \
      done; \
      case "$d" in */shapes/*/engine/*) \
        shape=$(printf '%s' "$d" | sed 's|.*/shapes/\([^/]*\)/engine/.*|\1|'); \
        said=$(LD_LIBRARY_PATH="$d:/opt/rocm/lib" "$d"strata --geometry 2>/dev/null | head -1); \
        if [ "$said" != "$shape" ]; then echo "the engine in $d says --geometry '$said', not '$shape'"; exit 1; fi;; \
      esac; \
      case "$d" in */shapes/q4_lite/*) \
        if [ ! -f "$d"strata-q4-lite ]; then echo "the q4_lite component has no strata-q4-lite: the .strata tiers would say 'needs a newer engine'"; exit 1; fi; \
        q4=$(LD_LIBRARY_PATH="$d:/opt/rocm/lib" "$d"strata-q4-lite --version 2>/dev/null | head -1 | cut -d' ' -f1); \
        if [ "$q4" != "strata-q4-lite" ]; then echo "'$d'strata-q4-lite does not name itself ('$q4'): check_program would refuse the component"; exit 1; fi;; \
      esac; \
      if [ "$readers" -lt 1 ]; then echo "no picture reader in $d: this image was built without one"; exit 1; fi; \
      echo "libraries of $d resolve inside this image, and its programs start"; \
    done

WORKDIR /opt/strata
ENV STRATA_COMPONENTS_DIR=/opt/strata/components \
    STRATA_INSTALL_DIR=/data/install \
    XDG_STATE_HOME=/data/state \
    XDG_CONFIG_HOME=/data/config \
    HOME=/data/home \
    PORT=8080 \
    LANG=C.UTF-8 \
    PYTHONUNBUFFERED=1 \
    PYTHONNOUSERSITE=1 \
    STRATA_IN_DOCKER=1

VOLUME ["/data"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=8s --start-period=2h --retries=3 CMD ["/opt/strata/healthcheck.sh"]
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/bin/tini", "--", "/opt/strata/entrypoint.sh"]
CMD ["run"]
