# syntax=docker/dockerfile:1
ARG ROCM_IMAGE="docker.io/mixa3607/rocm-gfx906:10.1-complete"
ARG ROCM_ARCH="gfx906"
ARG MAYA_REPO="https://github.com/mw00/project-maya.git"
ARG MAYA_BRANCH="main"
ARG MAYA_COMMIT
ARG MAYA_PATCH="empty.patch"
ARG MAYA_BUILD_JOBS
ARG CMAKE_HIP_FLAGS=""
ARG CCACHE_MAXSIZE="2G"

############# Base image #############
FROM ${ROCM_IMAGE} AS rocm_base
# g++/make stay in the runtime: maya.py --setup checks for a host C++ compiler
# even when it reuses the prebuilt engines. Ninja comes from pip; make is the
# fallback generator.
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      bash ca-certificates curl python3 python3-venv tini libatomic1 libgomp1 git g++ make && \
    rm -rf /var/lib/apt/lists/*

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8
WORKDIR /opt/maya

############# Prepare code #############
FROM rocm_base AS files_maya
ARG MAYA_REPO
ARG MAYA_BRANCH
ARG MAYA_COMMIT
ARG MAYA_PATCH

RUN <<'EOF' bash
  set -euo pipefail
  git clone --depth 1 --branch "$MAYA_BRANCH" "$MAYA_REPO" .
  if [ -n "${MAYA_COMMIT:-}" ]; then
      git fetch --depth 1 origin "$MAYA_COMMIT"
      git checkout --detach FETCH_HEAD
  fi
  git rev-parse HEAD > SOURCE_COMMIT
  git rev-parse HEAD > BUILD_ID
EOF

COPY patch/${MAYA_PATCH} /tmp/${MAYA_PATCH}
RUN <<'EOF' bash
  set -euo pipefail
  patch_path="/tmp/${MAYA_PATCH}"
  if [ -d "$patch_path" ]; then
      for patch in "$patch_path"/*.patch; do
          [ -f "$patch" ] || continue
          git apply --allow-empty "$patch"
      done
  else
      git apply --allow-empty "$patch_path"
  fi
  rm -rf .git
EOF
RUN python3 -c 'import setup; setup.get_llama_cpp()'
RUN python3 tools/vision/glm5next_patch.py third_party/llama.cpp && \
    python3 tools/vision/inkling2v_patch.py third_party/llama.cpp

############# Build #############
FROM rocm_base AS build_maya
ARG ROCM_ARCH
ARG MAYA_BUILD_JOBS
ARG CMAKE_HIP_FLAGS
ARG CCACHE_MAXSIZE

RUN apt-get update && \
    apt-get install -y --no-install-recommends cmake ninja-build ccache && \
    rm -rf /var/lib/apt/lists/*
COPY --from=files_maya /opt/maya /opt/maya

ENV CCACHE_DIR=/ccache CCACHE_MAXSIZE=${CCACHE_MAXSIZE}
RUN --mount=type=cache,target=/ccache <<'EOF' bash
set -euo pipefail

CMAKE_COMMON_ARGS=(
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_C_COMPILER="$ROCM_PATH/llvm/bin/clang"
  -DCMAKE_CXX_COMPILER="$ROCM_PATH/llvm/bin/clang++"
  -DCMAKE_C_COMPILER_LAUNCHER=ccache
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
  -DCMAKE_C_FLAGS="-w"
  -DCMAKE_CXX_FLAGS="-w"
  -DMAYA_PORTABLE=ON
)

MAYA_TARGETS=(
  maya
  maya-ds4
  maya-mm3
  maya-hy4
  maya-ik2
  maya-ling
  maya-qwen4moe
)
Q4_VERSION="0.1.0-dev+$(head -c 12 SOURCE_COMMIT)"

CMAKE_ARGS=(
  "${CMAKE_COMMON_ARGS[@]}"
  -DCMAKE_HIP_COMPILER="$ROCM_PATH/llvm/bin/clang++"
  -DCMAKE_HIP_COMPILER_LAUNCHER=ccache
  -DCMAKE_PREFIX_PATH="$ROCM_PATH"
  -DCMAKE_HIP_COMPILER_ROCM_ROOT="$ROCM_PATH"
  -DCMAKE_HIP_ARCHITECTURES="$ROCM_ARCH"
  -DQ4_HIP_ARCHITECTURES="$ROCM_ARCH"
  -DQ4_VERSION="$Q4_VERSION"
  -DCMAKE_HIP_FLAGS="$CMAKE_HIP_FLAGS -w"
  -DMAYA_ENABLE_HIP=ON
  -DMAYA_ENABLE_CUDA=OFF
  -DMAYA_PREFILL_MMQ=ON
  -DMAYA_NATIVE_EXPERTS=ON
  -DMAYA_BUILD_TESTS=OFF
  -DMAYA_GGML_DIR="$PWD/third_party/llama.cpp"
)
cmake -S . -B build-hip -G Ninja "${CMAKE_ARGS[@]}"
cmake --build build-hip --target "${MAYA_TARGETS[@]}" --parallel "${MAYA_BUILD_JOBS:-$(nproc)}"

CMAKE_ARGS=(
  "${CMAKE_COMMON_ARGS[@]}"
  -DCMAKE_HIP_COMPILER="$ROCM_PATH/llvm/bin/clang++"
  -DCMAKE_HIP_COMPILER_LAUNCHER=ccache
  -DCMAKE_PREFIX_PATH="$ROCM_PATH"
  -DCMAKE_HIP_COMPILER_ROCM_ROOT="$ROCM_PATH"
  -DCMAKE_HIP_ARCHITECTURES="$ROCM_ARCH"
  -DCMAKE_HIP_FLAGS="$CMAKE_HIP_FLAGS -w"
  -DCMAKE_EXE_LINKER_FLAGS="-no-pie"
  -DLLAMA_DIR="$PWD/third_party/llama.cpp"
  -DMAYA_VISION_HIP=ON
  -DMAYA_VISION_CUDA=OFF
  -DMAYA_VISION_HIP_TARGETS="$ROCM_ARCH"
  -DAMDGPU_TARGETS="$ROCM_ARCH"
)
cmake -S tools/vision -B build-vision -G Ninja "${CMAKE_ARGS[@]}"
cmake --build build-vision --target maya-vision --parallel "${MAYA_BUILD_JOBS:-$(nproc)}"

# Let upstream setup reuse the precompiled engines and vision encoder instead of rebuilding them.
python3 - <<'PY'
import json
import os
from pathlib import Path
import setup

rocm = str(Path(os.environ.get('ROCM_PATH', '/opt/rocm')).resolve())
archs = os.environ['ROCM_ARCH'].split(';')
llama = str(Path('third_party/llama.cpp').resolve())
meta = {
  'backend': 'hip',
  'src': setup.source_hash(setup.ENGINE_SOURCES),
  'archs': archs,
  'rocm': rocm,
  'gpu_ids': [0],
  'llama': llama,
  'lib_dirs': [rocm + '/lib'],
  'targets': ['maya', 'maya-ds4', 'maya-hy4', 'maya-ik2', 'maya-ling', 'maya-mm3', 'maya-qwen4moe'],
}
Path('build-hip/MAYA-BUILD.json').write_text(json.dumps(meta, indent=1) + '\n')

vmeta = {
  'backend': 'hip',
  'src': setup.source_hash(('tools/vision',)),
  'archs': archs,
  'llama': llama,
}
Path('build-vision/MAYA-BUILD.json').write_text(json.dumps(vmeta, indent=1) + '\n')
PY
EOF

############# Runtime #############
FROM rocm_base AS final
ENV CMAKE_GENERATOR=Ninja \
    MAYA_UPDATE_CHECK=0
RUN python3 -m venv .venv
ENV PATH="/opt/maya/.venv/bin:${PATH}"
COPY --from=files_maya /opt/maya /opt/maya
COPY --from=build_maya \
    /opt/maya/build-hip/maya \
    /opt/maya/build-hip/maya-ds4 \
    /opt/maya/build-hip/maya-mm3 \
    /opt/maya/build-hip/maya-hy4 \
    /opt/maya/build-hip/maya-ik2 \
    /opt/maya/build-hip/maya-ling \
    /opt/maya/build-hip/maya-qwen4moe \
    /opt/maya/build-hip/MAYA-BUILD.json \
    ./build-hip/
COPY --from=build_maya /opt/maya/build-vision/bin/maya-vision ./build-vision/bin/
COPY --from=build_maya /opt/maya/build-vision/MAYA-BUILD.json ./build-vision/
COPY extra/ /opt/maya/
RUN /opt/maya/install-python-deps.sh && /opt/maya/validate-build.sh

EXPOSE 8080
VOLUME ["/data"]
ENTRYPOINT ["/usr/bin/tini", "--", "/opt/maya/entrypoint.sh"]
CMD ["--help"]
