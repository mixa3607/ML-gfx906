# Strata gfx906

[Strata](https://github.com/Niko1221/Strata) inference image for AMD `gfx906`.
Two engines, a `.strata` host and a picture reader are built from source into the
image: the Strata engine (Qwen3.8-Flash-Next), the Qwen4-35B-A3B engine (the
`q4_lite` shape, GGUF), its `strata-q4-lite` host for the `.strata` packs, and the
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

The recipe is the gfx906 source build of
[`docs/AMD_HIP.md`](https://github.com/Niko1221/Strata/blob/v0.2.29/docs/AMD_HIP.md):
`-DSTRATA_HIP_GFX906=ON` on `engine/`, a reader from `terminal/tools/vision`,
both packaged with `tools/packaging/package_engine.py`. The engine is built
three times: the default Flash-Next geometry, `-DSTRATA_GEOMETRY=q4_lite`
(Qwen4-35B-A3B GGUF, see below), and that shape's standalone `.strata` host from
its own project (`engine/src/q4lite`, `-DQ4LITE_HIP=ON`, see below).

`engine/` is configured with `-DSTRATA_BUILD_INKLING=OFF`: `STRATA_HIP_GFX906`
forces `STRATA_ENABLE_CUDA` on (every `.cu` is compiled as HIP) and the
`src/inkling2` subproject, new after `v0.2.16` and on by default, reacts to that
flag with `enable_language(CUDA)` and stops configure at `Failed to find nvcc`.
The image does not package `strata-inkling`, and upstream's own
`tools/docker/Dockerfile.src` exposes the same switch as `BUILD_INKLING`.

The current preset is Strata `v0.2.29`, built with
`build-context/patch/v0.2.29.patch`. Since `v0.2.17` upstream maps the two HIP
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
- `cudaDevAttrIntegrated` → `hipDeviceAttributeIntegrated` and
  `cudaMemset2DAsync` → `hipMemset2DAsync` (same shim), what `v0.2.29` added:
  `qsa_select.cu`'s Strix-Halo gate reads the integrated flag inside its
  `#if defined(__HIPCC__)` host block (the daily build stopped at
  `use of undeclared identifier 'cudaDevAttrIntegrated'`), and `session.cpp`'s
  deferred-GDN reset calls the 2D memset on the `!STRATA_USE_HIP` lane the
  gfx906 build keeps. HIP spells both with the same names and signatures.
- The MTP pick cluster launch stays CUDA-only
  (`engine/src/kernels/cuda/verify_kernels.cu`): `v0.2.29`'s
  `mtp_pick_cluster_ok` and the cluster branch of `mtp_greedy_select_prob` call
  `cudaLaunchKernelEx`/`cudaFuncGetAttributes`/`cudaOccupancyMaxActiveClusters`
  with `cudaLaunchConfig_t`/`cudaLaunchAttribute`, unguarded — the HIP compile
  stops at the undeclared types. `qsa_select.cu` routes the same sm_90+
  cluster pattern through `#if defined(__HIPCC__)` stubs, so this does the
  same; the HIP build keeps the plain `mtp_greedy_select_prob_kernel` launch
  (`STRATA_MTP_PICK_CLUSTER` is 0 without `__CUDA_ARCH__`, the cluster kernel
  body never compiles cluster PTX either).
- The deferred-GDN and grouped-append fast paths stay off the HIP toolchain
  (`engine/src/core/session.cpp`, `engine/src/core/verify.cpp`): `v0.2.29` keeps
  `gdn_deferred_flush`, `gdn_step_norm_groups_deferred`, `kv_append_q8_groups`
  and `native_qsa_indexer_append_groups` under `#if !defined(__HIPCC__)`, but
  calls them on the `!STRATA_USE_HIP` lane — the wave32 HIP and Metal builds
  define `STRATA_USE_HIP` and take the fallbacks, the gfx906 toolchain defines
  neither, so the first v0.2.29 build linked `strata` against kernels that were
  never built (four undefined symbols at the `[150/150]` link). Those kernels
  are wave32-spelled (`__shfl_xor_sync(0xffffffffu, ...)` half-warp sums over
  `blockDim (S, RG)`), so compiling them on wave64 is not the fix: the guards
  now carry `!defined(STRATA_HIP_GFX906)` (a toolchain-wide compile definition)
  and the gfx906 build takes the same fallbacks — no deferred GDN (the session
  core answers "deferred GDN is CUDA-only"), the per-token/steps appends
  instead of the grouped launches.
- `strata-q4-lite` builds on gfx906 (`engine/src/q4lite/CMakeLists.txt`, also
  what lets the image carry the `.strata` host, see below). The project's HIP
  lane hard-coded the wave32 side: it always used `include/strata/hip_compat`
  (whose `__shfl_*` wrappers take HIP's own `width = 32` with no wave64 mapping
  and whose `__ballot_sync` is the whole-wave `__ballot`) and always defined
  `STRATA_WMMA_GFX11`. On `gfx906` it now takes
  `include/strata/platform/hip_compat` — the logical-32-lane warp contract the
  gfx906 engine build uses — and defines `STRATA_HIP_GFX906` instead of the
  wave32 marker; both are gated on `Q4LITE_HIP_ARCH MATCHES "gfx906"`, so the
  wave32 cards keep exactly the old build. Without the define the compile
  stopped at `'__builtin_amdgcn_permlanex16' needs target feature gfx10-insts`
  in `engine/src/kernels/cuda/s26_tsum.cuh` and `dflash2.cu`: both files already
  guard the intrinsic with `!defined(STRATA_HIP_GFX906)` (with `__shfl_xor_sync`
  on the gfx906 side), the q4lite project just never set the macro; the
  `__builtin_amdgcn_wmma_*_w32` bodies of `q4_hc.cu`, `q4_gdn_wmma*.inc`,
  `q4_gdn_halo.cuh` and `q4_moe_i8_dev.inc` stay behind their own
  `__gfx11__`/`__gfx12__` guards, and the host declines those paths at run time
  by `gcnArchName`.

Three further hunks are **runtime** fixes rather than build fixes. They live in
the same `v0.2.29.patch` because the Dockerfile applies exactly one patch file
(`COPY patch/${STRATA_PATCH}`), so a second gfx906 patch would need the build
recipe changed; all three are upstream bugs that a container hits on a
multi-card AMD host rather than gfx906 kernel work, so they are candidates for
an upstream PR once the public build has settled:

- **The GPU count is written as one card.** `install_qwen4` and
  `install_qwen4_gguf` (`terminal/setup.py`) receive `multi` - the cards the
  setup was given, `[0, 1]` for `--gpus 0,1` - and never read it: the only card
  written is `gpu["index"]`, a scalar. Every other install path
  (`install_hy4_flash`, `install_inkling2`) resolves the selection through
  `_multi_gpu_cards(multi, ...)` and writes a list. The patch does the same in
  both Qwen4-35B-A3B installers (`cfg["gpu"] = [int(c["index"]) for c in
  multi_cards]`, `gpu_order` `as_given`), which is what `runner.apply_cards`
  writes for the same launch, so setup and the launcher agree on the shape.
- **The entrypoint deletes the run settings on every start.** With `GPUS="0,1"`
  and a config whose `gpu` is the scalar above, `tools/docker/entrypoint.sh`
  compares the two as text - `"0" != "0,1"` - prints `The saved run settings use
  graphics card '0', GPU/GPUS asks for '0,1': making them again`, and `rm`s the
  file, so setup runs again on every container start. Nothing added to the
  installed config survives a restart (a `sampling` block, a hand-edited
  option), and the log fills with `Preparing ...` lines. The patch compares the
  **card sets** instead of the strings, and treats a config whose `gpu_roles`
  name the requested cards as matching. With the first hunk in place the
  mismatch no longer occurs on a fresh install; this one keeps an existing
  volume usable.
- **`--set <sampling option>` puts a server setting on the engine's command
  line.** `--set repeat_penalty=1.08 presence_penalty=0.2` is the natural way to
  ask for default penalties (`STRATA_SET` in a Docker stack), but
  `take_server_options` only knew `--idle-unload`, so the flags were written into
  `cfg["args"]` and the engine answered `unknown argument: --repeat-penalty` and
  exited 1 - the container then ends with `[X] strata launch stopped with code
  6`. The patch adds `take_sampling_options`, which takes those options out of
  the engine changes and writes them into the run config's `sampling` block
  (where `serve/server.py` reads them), refuses a non-number in plain words, and
  drops the same flags from an earlier launch's `args`/`user_args` so a volume
  that already carries them starts clean.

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

Both programs of the component are built. Beside `strata` (the Unsloth GGUF
builds: `UD-Q4_K_XL`, `UD-IQ4_XS`, `UD-IQ3_XXS`, ...) the package carries
`strata-q4-lite`, the standalone host of the owner's `.strata` packs (Compact /
Balanced / Ultra), from its own CMake project (`engine/src/q4lite`) and packaged
by the same `package_engine.py --shape q4_lite` (it chmods the component's extra
programs through `shape_engine.extra_programs`). One component, two programs: the
Terminal picks the one its source needs (`qwen4_family.PROGRAM_BY_SOURCE_BACKEND`,
`engine_component.program_path`).

That program's `Q4LITE_HIP` lane is written for wave32 RDNA (its defaults key off
`gcnArchName` `gfx11`/`gfx12`), so the patch makes the gfx906 arch take the
platform compat layer instead of the wave32 one and define `STRATA_HIP_GFX906`
instead of `STRATA_WMMA_GFX11`
(`engine/src/q4lite/CMakeLists.txt`, gated on `Q4LITE_HIP_ARCH MATCHES "gfx906"`):
the platform layer is the one that maps a CUDA warp onto a logical half of the
64-lane wavefront (`__shfl_*` width 32, a 32-bit `__ballot_sync` of the caller's
own half), and `STRATA_HIP_GFX906` is what the shared headers test to keep the
wave32-only intrinsics out of this compile. Without the define the build stopped at
`'__builtin_amdgcn_permlanex16' needs target feature gfx10-insts`
(`engine/src/kernels/cuda/s26_tsum.cuh` and `dflash2.cu` both already carry the
`STRATA_HIP_GFX906` clause; q4lite's own project simply never set the macro). The
WMMA bodies are additionally guarded by `__gfx11__`/`__gfx12__` and never selected
on this card at run time (the host checks `gcnArchName`), so the same sources build
and the non-WMMA paths run. A wave32 card is unaffected: the new branch is gated on
the arch name.

The engine is built, packaged and start-checked in the image (`strata --version`,
`strata --geometry`, `strata-q4-lite --version`, library resolution).

**Verification status.** The GGUF path has run on real gfx906 hardware (2× Radeon
Pro VII, `UD-Q4_K_XL`; a bench on this test machine reported about 40-45 tok/s
decode per stream up to 4 concurrent requests). **That is the path this image is
maintained for**: the Unsloth GGUF builds of Qwen4-35B-A3B and Qwen3.8-Flash-Next
are what the stacks on the test machine serve, and a GGUF change is what a
regression here would break first. The `.strata` path has now run on
a card as well: 2× Radeon Pro VII (gfx906), one card, engine 0.1.77 with
`Qwen4-35B-A3B-Balanced.strata` and the `PLE-Q4` table. It loads (12.5-18.1 s:
trunk 2.28 GiB, 6,069 experts in VRAM 11.87 GiB and 4,171 pinned in host memory
6.34 GiB, the PLE table locked in RAM) and decodes at 26.1-35.8 tok/s. Asked
`1+1等于几?只回答数字。` through the model's own ChatML framing it answered
`<think>...</think>2`, correct; repeated runs were token-identical. The GGUF
sibling in the same component is the one measured at the higher figures above.

Note when testing by hand: `strata-q4-lite --ids` takes raw ids and does **not**
apply the chat template, so a bare question is continued rather than answered.
Framing the prompt as `<|im_start|>user\n...<|im_end|>\n<|im_start|>assistant\n`
is what makes the answers meaningful.

**One card only, for a `.strata` tier.** `strata-q4-lite` parses `--gpu` with
`atoi`, so `GPUS=0,1` is read as card 0, and it has no cross-card path (no device
list, no peer code): measured with `GPUS="0,1"` on the pair, card 0 stayed at
10 MiB and only card 1 loaded. This is not a property of the `.strata` container
— the format has no notion of cards — but of the program that reads Qwen4's
tiers. The other readers differ: `strata-hy4` takes `--gpus`/`--layer-split`,
`strata-ling32` and `strata-q4-lite` do not, and the main `strata` engine (the
GGUF path) splits layers with `--layer-split auto` — which is what the
GGUF/Flash-Next stacks on this machine use. A second card therefore sits idle
for a Qwen4 tier; size the tier for one card.

Context and its cost, measured on one card (the mixers' state grows with the
window and the expert cache gives way):

| Context | mixers state | experts in VRAM | pinned in host RAM |
| --- | ---: | ---: | ---: |
| 32K | 553 MiB | 5,968 (11.70 GiB) | 4,272 (6.50 GiB) |
| 256K | 3,202 MiB | 4,286 (8.77 GiB) | 5,954 (9.43 GiB) |
| 512K | 6,228 MiB | 1,951 (4.28 GiB) | 8,289 (13.92 GiB) |

512K is the largest a `.strata` tier takes (`qwen4_fit.MAX_CONTEXT_STRATA`) and
setup warns it is above the model's 256K training, adding rope scaling. Pictures
and the draft layer both work on one card at 512K: a picture encoded in 1.09 s
and was described correctly, and the MTP sidecar loads (203.4 MiB weights,
254 MiB experts) with `--spec 2`.

Two Terminal display bugs were seen while checking, neither a start failure:
the Engine panel prints "MTP drafts up to NaN tokens" because it computes
`(eng.mtp_max || eng.spec) - 1` and this engine's INFO line carries `spec=mtp`
(a word) and no `mtp_max`; and "Experts in VRAM" is empty because that line
needs `expert_slots`, which only the qwen35-style engines print — this one
prints `vram_ranks=`/`host_ranks=` instead (48/207 at 512K, exported by
`/metrics`). Both are in the upstream Terminal and are reported, not patched.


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

[upstream Docker documentation](https://github.com/Niko1221/Strata/blob/v0.2.29/docs/DOCKER.md).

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
