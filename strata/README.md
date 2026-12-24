# Strata gfx906

[Strata](https://github.com/Niko1221/Strata) inference image for AMD `gfx906`.
The image builds the engines from source: the main Strata engine (Qwen3.8-Flash-Next
and the Qwen4-35B-A3B `.strata` tiers), the DeepSeek-V4.1-Flash-1214 engine
(`strata-dsv41`), the Qwen4-35B-A3B engine compiled at the
`q4_lite` geometry (the Unsloth GGUF builds), the NemoChonk engine
(`strata-nemochonk`, Mistral 5 NemoChonk Nano `.strata` packs) and the CPU picture
reader; model weights are downloaded separately.

> **Community-maintained subproject.** This `strata/` subproject is **not
> maintained by the repository owner ([mixa3607](https://github.com/mixa3607))**;
> it is maintained by [@shjszwh](https://github.com/shjszwh) as a community
> contribution, and issues and updates for it are tracked in the
> [shjszwh/ML-gfx906 fork](https://github.com/shjszwh/ML-gfx906).

## Build

Requires Docker Buildx and a ROCm base image that still ships gfx906 kernels
(see [ROCm](../rocm/README.md)); the current image builds on
`docker.io/mixa3607/rocm-gfx906:10.1-complete`.

The recipe follows the gfx906 source build of
[`docs/AMD_HIP.md`](https://github.com/Niko1221/Strata/blob/v0.2.41/docs/AMD_HIP.md):
`-DSTRATA_HIP_GFX906=ON` on `engine/` (the default Flash-Next geometry and, in a
second build tree, `-DSTRATA_GEOMETRY=q4_lite`), `strata-dsv41` from the same
`engine/` build (`-DSTRATA_BUILD_DSV41=ON -DSTRATA_BUILD_DSV41_GFX906=ON`), the
NemoChonk engine from
`engine/src/nemochonk/hip` (`NC_HIP_ARCH=gfx906`, target `ncx`, packaged as
`strata-nemochonk`), and a reader from `terminal/tools/vision`; all are packaged
with `tools/packaging/package_engine.py`.

`engine/` is configured with `-DSTRATA_BUILD_INKLING=OFF`: `STRATA_HIP_GFX906`
forces `STRATA_ENABLE_CUDA` on (every `.cu` is compiled as HIP) and the
`src/inkling2` subproject reacts to that flag with `enable_language(CUDA)` and
stops configure at `Failed to find nvcc`. The image does not package
`strata-inkling`, and upstream's own `tools/docker/Dockerfile.src` exposes the
same switch as `BUILD_INKLING`. `-DSTRATA_BUILD_HY4=OFF` and the other optional
shape engines stay off.

The current preset is Strata `v0.2.41`, built with
`build-context/patch/v0.2.41.patch`. The patch carries the gfx906-specific fixes
that upstream does not have yet:

- **gfx906 toolchain and compat shim** (`engine/cmake/backends/hip.cmake`,
  `engine/include/strata/platform/hip_compat/`): the force-include of the compat
  `cuda_runtime.h` into every HIP translation unit (clang HIP does not inject it
  the way nvcc does), the `cudaErrorInvalidValue`, `cudaDevAttrIntegrated`,
  `cudaMemset2DAsync`, `cudaPointerAttributes`/`cudaPointerGetAttributes`,
  `cudaOccupancyMaxActiveBlocksPerMultiprocessor`, `cudaGraphInstantiateWithFlags`,
  `cudaErrorNoKernelImageForDevice`, host-pointer helper and the cuBLAS names
  (`CUBLAS_GEMM_DEFAULT_TENSOR_OP`, `CUBLAS_COMPUTE_32F_FAST_TF32`,
  `cudaDataType_t`, `cublasComputeType_t`, `cublasSgemmStridedBatched`,
  `cublasGemmStridedBatchedEx`) that the 0.2.41 sources and the NemoChonk
  runtime use, plus a compat `cuda_bf16.h`.
- **deferred-GDN and grouped-append fallbacks** (`engine/src/core/verify.cpp`):
  the fast paths are compiled out for the gfx906 toolchain (`!STRATA_HIP_GFX906`)
  as they were in the previous preset; upstream already carries the
  `session.cpp` guards and the MTP-cluster guard that the older patch had.
- **DeepSeek-V4.1-Flash-1214 engine on gfx906** (`engine/CMakeLists.txt`,
  `engine/src/dsv41/CMakeLists.txt`): upstream skips `strata-dsv41` on gfx906.
  The opt-in `STRATA_BUILD_DSV41_GFX906` compiles this engine's `.cu` sources as
  HIP through the platform compat layer, defines `STRATA_USE_HIP=1` for its
  cleanroom HIP paths, force-includes its `hip_extra.h` CUDA-name shim, and
  links `src/prefill/wmma_gemm.cu`'s non-GFX11 fallback stub so dense prefill
  uses hipBLAS. Its component (`components/shapes/dsv41/engine/`) bundles the
  gfx906 rocBLAS Tensile kernels, which the engine needs at prompt time.
- **q4_lite gfx906 build** (`engine/src/q4lite/CMakeLists.txt`): the gfx906 arch
  takes the platform compat layer (logical 32-lane warps) and `STRATA_HIP_GFX906`
  instead of the wave32 `STRATA_WMMA_GFX11` marker, so the shared headers keep
  the wave32-only intrinsics out of this compile. This project is no longer
  packaged as a separate program: since 0.2.34 the Qwen4 `.strata` tiers run on
  the main `strata` engine, and `package_engine.py` refuses a q4_lite package
  that contains `strata-q4-lite`.
- **NemoChonk engine on gfx906** (`engine/src/nemochonk/hip/CMakeLists.txt`,
  `engine/src/nemochonk/nc_kernels.cu`, `engine/src/nemochonk/ncx/ncx_arch.hpp`):
  a gfx906 build of the `ncx` runtime through the platform compat layer. gfx906
  has wave64, no WMMA and no FDOT2, and its rocBLAS has no BF16 GEMM kernels:
  the patch keeps the RDNA WMMA/FDOT2 kernels off, adds a conservative
  `GFX906` arch-table entry, makes the SM query report a pre-Ampere device and
  implements the prefill linear path with an FP16 hipBLAS GEMM (BF16 operands
  converted in a per-device scratch) with a GEMV fallback. The `.strata` pack
  loader, tokenizer, CPU picture reader and generic expert path are otherwise
  upstream's.
- **runtime fixes for multi-card hosts and `--set`** (`terminal/setup.py`,
  `terminal/strata_cli/launch/runner.py`, `tools/docker/entrypoint.sh`): the
  Qwen4 installers write every card selected with `--gpus` instead of only the
  main card; the entrypoint compares the saved card **set** with `GPUS` instead
  of comparing text (`"0"` vs `"0,1"`), so a two-card run config is not deleted
  and re-created on every start; `--set repeat_penalty=...` and the other
  sampling defaults are written to the run config's `sampling` block instead of
  being passed to the engine as unknown flags; `--set engine_silence_s=...` is
  accepted as a server setting so a slow CPU-vision / CPU-expert picture prompt
  can raise the default 300 s silence limit.

`build-context/patch/empty.patch` is for a release that needs none; a release
that needs another one gets a patch file named after it and a preset bump.

## Qwen4-35B-A3B (q4_lite)

Qwen4-35B-A3B is the `qwen4exp` architecture at the `q4_lite` geometry, so its
engine is the Strata source configured with `-DSTRATA_GEOMETRY=q4_lite`
(`cmake/strata_geometry.cmake`), built in a second build tree and packaged as the
shape component `strata-q4-lite` under `components/shapes/q4_lite/engine/`
(`package_engine.py --shape q4_lite`). The component carries `strata` (the
Unsloth GGUF builds: `UD-Q4_K_XL`, `UD-IQ4_XS`, `UD-IQ3_XXS`, ...) and the
picture reader. The Terminal picks it by the model: `FAMILY=qwen4-35b-a3b` runs
on this component.

The `q4_lite` geometry adds the Loop adapter (`STRATA_WITH_LOOP`) and the fp8 KV
code; `STRATA_Q4_OPT` is off (its fused router kernel is CUDA-only). The engine
is start-checked in the image (`strata --version`, `strata --geometry` must
answer `q4_lite`, library resolution), and `package_engine.py` writes the
`strata_on_main` capability word for the shape package.

The `.strata` tiers (Compact / Balanced / Ultra) run on the main `strata` engine
since upstream 0.2.34; `strata-q4-lite` is not part of this image (upstream's
packaging refuses it). The Unsloth GGUF builds remain the maintained Qwen4 path
here. On gfx906 there is no Qwen4 DFlash2 pack support (upstream's DFlash2 card
list is gfx103x/gfx110x/gfx115x/gfx120x); MTP is the available draft path when a
sidecar or in-file draft layer is supplied.

## Mistral 5 NemoChonk Nano (strata-nemochonk)

The NemoChonk engine is the shape component `strata-nemochonk`
(`components/shapes/nemochonk/engine/`), built from `engine/src/nemochonk/hip`
(target `ncx`, the `.strata` v3.1 runtime) and packaged by
`tools/packaging/nemochonk/build.py --backend hip --hip-archs gfx906`. It reads
the `.strata` packs (`NemoChonk-Nano-95B-A7B-Ultra.strata` /
`Compact.strata`), the `DMTP5` drafter and the `Vision` sidecar, plus the
`tokenizer/` folder beside the pack (or under
`<data>/models/nemochonk/tokenizer/`). Model GGUFs are not supported by the
shipped engine.

gfx906 support is new in this preset and is a compatibility path, not an
upstream-supported target:

- The engine runs with the platform compat layer (logical 32-lane warps). The
  RDNA WMMA/FDOT2 kernels are compiled out; prefill linear layers use FP16
  hipBLAS and the routed-expert path uses the generic per-pair kernels. Expect
  low prompt speed and unverified numerical parity; see the verification status
  below.
- Pictures use the CPU reader (`VISION=cpu`, `--vision-mode cpu`); the GPU vision
  path needs BF16 GEMM and is not enabled for gfx906.
- The Terminal's DMTP-5 drafting auto rule does not include gfx906, so drafting
  is off by default and the drafter is not loaded on this card.

## Pictures

Pictures are on by default and read on the CPU: `strata-vision` needs nothing
from the ROCm runtime, takes no VRAM from the experts (the GPU reader keeps about
1-1.4 GB) and costs a few seconds per picture instead of a fraction of one.

- `VISION=cpu` (or `strata launch --vision cpu`) forces the CPU reader;
  `VISION=off` turns pictures off; `VISION=on` takes the Terminal's default.
- The reader weights (`mmproj`, about 0.9 GB) are the family's pinned projector
  (`terminal/strata_control/pictures.py`): families `qwen`, `coder`, `unsloth` and
  `gyro` read `mmproj-Qwen3.8-Flash-Next-BF16.gguf`, family `swift` reads
  `mmproj-Swift-Qwen3.8-Flash-Next-BF16.gguf`, family `qwen4-35b-a3b` reads
  `mmproj-BF16.gguf` (`qwen4_family.GGUF_FILES`). NemoChonk reads its
  `NemoChonk-Nano-95B-A7B-Vision.strata` sidecar. A projector file of another
  model is not used, whatever its name is, and pictures stay off for it; a
  0-byte placeholder in a quant folder is not a valid projector (mount the real
  file at the expected path instead).
- The CPU reader is built for an AVX2 baseline (its kernels pick a tier at run
  time), so the machine must be Haswell or newer. An older CPU needs
  `-DSTRATA_PORTABLE=OFF -DSTRATA_ISA_FLOOR=avx` on the CPU build in the
  Dockerfile.
- A running container keeps its prepared settings: after this reader appears,
  the Terminal re-runs setup because the saved settings still say pictures are
  off. When it does not, start once with `VISION=cpu`.

## Run

[upstream Docker documentation](https://github.com/Niko1221/Strata/blob/v0.2.41/docs/DOCKER.md).

`docker-compose.example.yaml` starts the Strata engine (Qwen3.8-Flash-Next);
`docker-compose.q4lite.example.yaml` starts Qwen4-35B-A3B from the `q4_lite`
component this image carries (`FAMILY: qwen4-35b-a3b`, the Unsloth GGUF; setup
prepares the trunk view, the expert pack and the MTP draft runtime on first
start). NemoChonk uses `FAMILY=nemochonk`, `MODEL=Ultra` (or `Compact`),
`MODEL_PATH=/models` and a `tokenizer/` folder beside the pack.
DeepSeek-V4.1-Flash-1214 uses `FAMILY=deepseek41`, `MODEL=GSQ-RCO-IQ1_M` (or
`GSQ-RCO-IQ1_S` / `GSQ-RCO-IQ2_XXS`), `MODEL_PATH=/models` holding the 5 GGUF
shards, the Engram GGUF (`DeepSeek-V4.1-Flash-1214-Engram-IQ4_NL.gguf`), the
DSpark-3 drafter (`dspark-DeepSeek-V4.1-Flash-1214-MXFP4.gguf`) and the
`mmproj-DeepSeek-V4.1-Flash-1214-BF16.gguf` projector; no pack step is needed.

Log in to the destination registry and run from this directory:

```bash
export STRATA_IMAGE=registry.arkprojects.space/apps/strata-gfx906
export STRATA_CMAKE_HIP_FLAGS="-mllvm -amdgpu-sched-strategy=max-ilp"
./build-and-push.image.sh
```

For a local build without a registry push, set `STRATA_PUSH=0`, point `ROCM_IMAGE`
at a locally present base image, set `STRATA_PULL=0`, and use
`STRATA_LOG_DIR` for the build log. `STRATA_BUILD_PROXY` passes an HTTP proxy to
the build containers (apt/pip/git) without changing the Docker daemon, and
`STRATA_PIP_INDEX_URL` selects the package index for the Terminal venv.

### Verification status

- **Qwen3.8-Flash-Next (GGUF and `.strata`)**: the main gfx906 engine path is
  the maintained path. On 2x Radeon Pro VII (2x16 GiB, 126 GiB RAM) the v0.2.41
  image ran `UD-IQ4_XS-v31` (local 4-shard files) with `KV=int8`, `VISION=cpu`,
  `GPUS=0,1` and DFlash2 drafting on both cards: the intro reply was coherent
  Chinese, the CPU picture reader described `image-test.jpg` correctly, and the
  two test requests reported 107 accepted drafts out of 265 offered (40.4%).
- **Qwen4-35B-A3B (GGUF)**: the maintained GGUF path. The same host ran
  `GSQ-RCO-IQ3_XXS` with the local BF16 n-gram table, `KV=int8`, `VISION=cpu`,
  `GPUS=0,1` and MTP: the intro and picture answers were coherent, the picture
  reader described the Go-board scene correctly, and the two test requests
  reported 118 accepted drafts out of 198 offered (59.6%). The default Q8_0
  n-gram table is not in the local model folder; the BF16 table in `ngram/` was
  found and used instead.
- **Mistral 5 NemoChonk Nano**: newly enabled gfx906 compatibility build
  (`strata-nemochonk`). The same host ran `Ultra` with `KV=bf16`,
  `VISION=cpu` and `DRAFTING=off`: the intro and picture answers were coherent,
  the CPU vision path described the Go-board scene correctly, and the run used
  one card (the `.strata` runtime loads one GPU). DMTP-5 is not enabled for
  gfx906 (the Terminal prints that this card does not draft with DMTP-5 and
  does not load the shard); no acceptance rate applies. The engine uses the
  generic expert path and FP16 hipBLAS prefill (no WMMA/FDOT2 kernels), so it is
  a correctness-first compatibility path, not a performance path. The runtime
  loads the pack, tokenizer and CPU Vision sidecar from `MODEL_PATH` (or a
  `tokenizer/` folder beside the pack).
- **DeepSeek-V4.1-Flash-1214**: newly enabled gfx906 compatibility build
  (`strata-dsv41`). The same host ran `GSQ-RCO-IQ1_M` (5 GGUF shards, Engram
  IQ4_NL, DSpark-3, BF16 mmproj) with `GPUS=0,1`, `CONTEXT=32768`,
  `VISION=cpu`, `DRAFTING=auto`. Both cards loaded 16.8 / 16.9 GiB and the
  intro and picture answers were coherent Chinese; the CPU vision tower
  described the Go-board scene correctly. DSpark-3 drafting accepted 185 of 361
  offered drafts (51.3%; engine log `drafts ... kept` and `/metrics` totals).
  With 104.2 GiB of routed experts on the CPU lane, the 969-token picture
  prompt took 832 s (1.2 tok/s), so picture requests need
  `engine_silence_s` raised above the default 300 s; text prompts read at
  28 tok/s and decoded at ~10 tok/s.
