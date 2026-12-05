# Strata gfx906

[Strata](https://github.com/Niko1221/Strata) inference image for AMD `gfx906`.
Two engines and a picture reader are built from source into the image: the Strata
engine (Qwen3.8-Flash-Next) and the Qwen4-35B-A3B engine (the `q4_lite` shape);
model weights are downloaded separately.

> **Community-maintained subproject.** This `strata/` subproject is **not
> maintained by the repository owner ([mixa3607](https://github.com/mixa3607))**;
> it is maintained by [@shjszwh](https://github.com/shjszwh) as a community
> contribution, and issues and updates for it are tracked in the
> [shjszwh/ML-gfx906 fork](https://github.com/shjszwh/ML-gfx906).

## Build

Requires Docker Buildx and a ROCm base image that still ships gfx906 kernels
(see [ROCm](../rocm/README.md)); the current image builds on
`docker.io/mixa3607/rocm-gfx906:10.1-complete`.

The recipe is the gfx906 source build of
[`docs/AMD_HIP.md`](https://github.com/Niko1221/Strata/blob/v0.2.28/docs/AMD_HIP.md):
`-DSTRATA_HIP_GFX906=ON` on `engine/`, a reader from `terminal/tools/vision`,
both packaged with `tools/packaging/package_engine.py`. The engine is built
twice: the default Flash-Next geometry and `-DSTRATA_GEOMETRY=q4_lite`
(Qwen4-35B-A3B, see below).

`engine/` is configured with `-DSTRATA_BUILD_INKLING=OFF`: `STRATA_HIP_GFX906`
forces `STRATA_ENABLE_CUDA` on (every `.cu` is compiled as HIP) and the
`src/inkling2` subproject, new after `v0.2.16` and on by default, reacts to that
flag with `enable_language(CUDA)` and stops configure at `Failed to find nvcc`.
The image does not package `strata-inkling`, and upstream's own
`tools/docker/Dockerfile.src` exposes the same switch as `BUILD_INKLING`.

The current preset is Strata `v0.2.28`, built with
`build-context/patch/v0.2.28.patch`. Since `v0.2.17` upstream maps the two HIP
stream-priority aliases the gfx906 build uses and lists `gfx906` in the
architectures the Terminal accepts, both of them fixes from the
`shjszwh/mi50-Strata` fork, so the patch carries only what is still missing:

- `cudaDeviceGetP2PAttribute`, `cudaDeviceP2PAttr`,
  `cudaDevP2PAttrNativeAtomicSupported` and `cudaDeviceGetPCIBusId`, which the
  peer-access code added after `v0.2.16` uses
  (`engine/src/core/peer_experts.cpp`; upstream PR
  [Niko1221/Strata#7121](https://github.com/Niko1221/Strata/pull/7121)).
- The gfx906 toolchain force-includes the compat `cuda_runtime.h` into every HIP
  translation unit (`engine/cmake/backends/hip.cmake`). nvcc injects its runtime
  header implicitly and clang HIP does not; upstream's wave32 HIP backend solves
  this with `strata_hip_runtime`, the gfx906 toolchain had no equivalent. Since
  `v0.2.25` the `q4_lite` geometry's `kv_fp8.hpp` reaches `qsa.cu` through
  `kv_stream.hpp` ahead of its own `<cuda_runtime.h>` and uses `__forceinline__`
  there, which stopped every daily build at `unknown type name '__forceinline__'`
  (the `uint8_t` errors after it are the same parse cascade).
- `cudaErrorInvalidValue` → `hipErrorInvalidValue` in the compat shim
  (`engine/include/strata/platform/hip_compat/strata_hip.h`). The shim maps the
  error enums the gfx906 build uses but this one was missing: `gdn_chunk.cu`
  (the GDN chunked recurrence) returns it on the HIP branch, where there is no
  wmma variant, and the build stopped at `use of undeclared identifier
  'cudaErrorInvalidValue'`. Upstream's wave32 HIP build force-includes the older
  `strata/hip_compat` shim, which already carries the mapping; the gfx906
  toolchain uses the `platform/hip_compat` one.

`build-context/patch/empty.patch` is for a release that needs none; a release
that needs another one gets a patch file named after it and a preset bump.

## Qwen4-35B-A3B engine (q4_lite)

Qwen4-35B-A3B is the `qwen4exp` architecture at the `q4_lite` geometry, so its
engine is the same Strata source configured with `-DSTRATA_GEOMETRY=q4_lite`
(`cmake/strata_geometry.cmake`) in a second build tree. It is packaged as the
shape component `strata-q4-lite` under `components/shapes/q4_lite/engine/`
(`package_engine.py --shape q4_lite`), beside the Strata engine's
`components/engine/` — the layout upstream's release images use
(`terminal/strata_control/shape_engine.py`). The Terminal picks it by the model:
`FAMILY=qwen4-35b-a3b` runs on this component, `FAMILY=unsloth`
(Qwen3.8-Flash-Next) on the main engine.

Unlike the custom Hy4-Flash runner, `q4_lite` is a compile of the Strata engine:
the package passes the same hipBLASLt tuning check and carries the same picture
reader, and the image's component check asks the engine its geometry
(`strata --geometry` must answer `q4_lite`, the same check the Terminal runs when
a shape engine is installed). The geometry adds the Loop adapter
(`STRATA_WITH_LOOP`, `loop_adapter.cu`) and the fp8 KV code the patch's
force-include keeps compiling; `STRATA_Q4_OPT` stays off (its fused router kernel
is CUDA-only).

**GGUF-only.** Upstream's `q4_lite` package also carries `strata-q4-lite`, the
standalone host of the owner's `.strata` packs (Compact / Balanced / Ultra). That
program's `Q4LITE_HIP` lane is wave32 WMMA code (gfx11/gfx12) with no gfx906 path,
so it is not built here: the Unsloth GGUF builds (`UD-Q4_K_XL`, `UD-IQ4_XS`,
`UD-IQ3_XXS`, ...) run on the component's `strata` program, and a `.strata` pack
says "needs a newer engine" — the Terminal's own words for a package without that
program (`shape_engine.check_program`), not a broken install.

The engine is built, packaged and start-checked in the image (`strata --version`,
`strata --geometry`, library resolution), and **verified on real gfx906 hardware**
(2× MI50 16 GB, ROCm 10.1): Chinese sanity and a 2500-token generation are
correct, the CPU picture reader answers an image prompt, and the decode rates
below were measured through the OpenAI-compatible API.

Test configuration: `UD-Q4_K_XL` GGUF with the BF16 engram (PLE) table pinned in
RAM, 512 K context (YaRN `--rope-scale 1.95`), the MTP draft runtime (`--spec 3`),
`int8` KV, `--vram-reserve-mib 256`, CPU picture reader, both cards on a layer
split. A single request uses MTP speculative decode; concurrent requests pipeline
plain decode across the two cards (the engine switches by request count, so
`--batch-mtp` is left off — it would force `--batch-groups 0` and disable that
pipeline).

| Concurrent requests | Per-request tok/s | Aggregate tok/s | Decode path |
| --- | --- | --- | --- |
| 1 | 71.9 | 71.9 | MTP speculative, 73.7% draft acceptance |
| 2 | 53.0 / 52.9 | 105.9 | pipelined plain decode |
| 4 | 41.0 × 4 | 163.2 | pipelined plain, 2 groups of 2, 100% expert cache hit |

The BF16 engram table is **optional**. It is lossless (RMSE 0) but pins ~41 GB in
RAM; where RAM is not abundant, skip the `--ple-gguf` edit and use the quant's own
shard-2 PLE table (the default, ~11.5 GB for `UD-Q4_K_XL`). That needs ~30 GB less
RAM and decodes at essentially the same speed — the table is RAM-resident either
way — so it greatly lowers the deployment footprint. BF16 only buys lossless
precision (RMSE 0 vs ~0.076 for the default IQ4_NL table).

The Qwen3.8-Flash-Next engine (`FAMILY=unsloth`) is built and start-checked in the
same image but has **not yet been measured on a real card**; treat it as built,
not measured, until that run is done.

The Hy4-Flash engine (`strata-hy4`) is no longer part of this image. Its gfx906
kernel routing (the sdot4/fdot2 set, verified on 2× MI50 at the `v0.2.22` preset:
SQ-128 served correct Chinese at about 10 tok/s decode) lives in the
`shjszwh/mi50-Strata` fork and upstream PR
[Niko1221/Strata#7121](https://github.com/Niko1221/Strata/pull/7121); the
`v0.2.22` preset's images remain on the registry for whoever needs it.

`STRATA_PICTURE_READER` picks the reader the component carries:

| Value | Reader in the package | Use |
| --- | --- | --- |
| `cpu` (default) | `strata-vision` | Pictures are read on the processor |
| `gpu` | `strata-vision-hip` | `terminal/tools/vision` with `STRATA_VISION_HIP` |
| `both` | both programs | Upstream's AMD package layout |

`cpu` is the default because the reader the Terminal picks is the CPU one on a
card under 24 GB of VRAM, and gfx906 cards are 16 GB (MI50, Radeon VII) or 32 GB
(MI60); upstream also checks pictures on no gfx906 card. A package with only
`strata-vision-hip` makes the Terminal turn pictures off on a 16 GB card (its
`Pictures could not be switched on` line), so the CPU reader is required, not
optional, and the build fails when the reader it was asked for is missing.

Log in to the destination registry and run from this directory:

```bash
export STRATA_IMAGE=registry.arkprojects.space/apps/strata-gfx906
export STRATA_CMAKE_HIP_FLAGS="-mllvm -amdgpu-sched-strategy=max-ilp"
./build-and-push.image.sh
```

## Run

[upstream Docker documentation](https://github.com/Niko1221/Strata/blob/v0.2.28/docs/DOCKER.md).

`docker-compose.example.yaml` starts the Strata engine (Qwen3.8-Flash-Next);
`docker-compose.q4lite.example.yaml` starts Qwen4-35B-A3B from the `q4_lite`
component this image carries (`FAMILY: qwen4-35b-a3b`, the Unsloth GGUF; setup
prepares the trunk view, the expert pack and the MTP draft runtime on first
start).

### Pictures

Pictures are on by default and read on the CPU: `strata-vision` needs nothing
from the ROCm runtime, takes no VRAM from the experts (the GPU reader keeps about
1-1.4 GB) and costs a few seconds per picture instead of a fraction of one.

- `VISION=cpu` (or `strata launch --vision cpu`) forces the CPU reader;
  `VISION=off` turns pictures off; `VISION=on` takes the Terminal's default.
- The reader weights (`mmproj`, about 0.9 GB) are the family's pinned projector
  (`terminal/strata_control/pictures.py`): families `qwen`, `coder`, `unsloth` and
  `gyro` read `mmproj-Qwen3.8-Flash-Next-BF16.gguf`, family `swift` reads
  `mmproj-Swift-Qwen3.8-Flash-Next-BF16.gguf`, family `qwen4-35b-a3b` reads
  `mmproj-BF16.gguf` (`qwen4_family.GGUF_FILES`). A copy of that same file under
  another name, in the model folder or the folder above it, is accepted (same
  size, then the pinned SHA-256 is checked); a projector of another model is not
  used, whatever its name is, and pictures stay off for it.
- The CPU reader is built for an AVX2 baseline (its kernels pick a tier at run
  time), so the machine must be Haswell or newer. An older CPU needs
  `-DSTRATA_PORTABLE=OFF -DSTRATA_ISA_FLOOR=avx` on the CPU build in the
  Dockerfile.
- A running container keeps its prepared settings: after this reader appears,
  the Terminal re-runs setup because the saved settings still say pictures are
  off. When it does not, start once with `VISION=cpu`.
