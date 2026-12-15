# Running Maya

Minimal runtime reference for this image. For model-specific pack builders,
vision files, flags, and environment variables, consult upstream's
[MODELS.md](https://github.com/mw00/project-maya/blob/main/docs/MODELS.md),
[AMD_MAYA.md](https://github.com/mw00/project-maya/blob/main/docs/AMD_MAYA.md),
and [SETTINGS.md](https://github.com/mw00/project-maya/blob/main/docs/SETTINGS.md).

## Image layout

- Prebuilt HIP engines: `/opt/maya/build-hip/` (`maya`, `maya-ds4`, `maya-mm3`,
  `maya-hy4`, `maya-ik2`, `maya-ling`, `maya-qwen4moe`) with `MAYA-BUILD.json`.
- Prebuilt HIP vision encoder: `/opt/maya/build-vision/bin/maya-vision` with
  `MAYA-BUILD.json`.
- Python virtualenv: `/opt/maya/.venv` (includes upstream `PY_PACKAGES`,
  `tokenizers`, and `huggingface_hub` / `hf` CLI).
- `MAYA_UPDATE_CHECK=0` is set in the image.

## Storage mounts

Use the same mount paths during preparation and serving:

- `/data`: writable persistent storage for packs, `/data/config/*.json`, and
  logs.
- `/root/.cache/huggingface`: Hugging Face cache. Mount the full cache root
  (not a single snapshot) because files symlink into `blobs/`, and packs record
  absolute paths. Do not copy large GGUF shards into `/data`.
- `/dev/shm`: shared memory (`--shm-size 2g` in Docker; memory-backed
  `emptyDir` in Kubernetes).

## Entrypoint modes

`entrypoint.sh` delegates to `python maya.py --backend hip`:

- `serve [args...]`: requires `MAYA_CONFIG=/data/config/<file>.json`; binds
  `0.0.0.0:${PORT:-8080}` (pass `--api-key ...` or set it in the JSON config
  when exposing the API).
- `setup [args...]`: runs `maya.py --backend hip --setup --no-start --plain`
  and copies generated `/opt/maya/maya-*.json` configs into `/data/config/`.
  Interactive setup writes packs into the model directory — use a dedicated
  writable model directory, not a shared HF cache. For unattended/Kubernetes
  preparation against a shared cache, override the entrypoint (`bash -ec ...`)
  and run the model's `tools/*/pack_*.py` script directly.
- Any other arguments are passed straight to `python maya.py --backend hip`.

## Docker example

```bash
docker run -d --name maya \
  --device /dev/kfd --device /dev/dri \
  --group-add video --group-add "$(getent group render | cut -d: -f3)" \
  --cap-add IPC_LOCK --shm-size 2g --ulimit memlock=-1:-1 \
  -p 127.0.0.1:8080:8080 \
  -v "$PWD/data:/data" \
  -v /srv/ml/shared-hf-cache:/root/.cache/huggingface \
  -e MAYA_CONFIG=/data/config/maya-ds4-hip.json \
  YOUR_IMAGE serve
```

See also [docker-compose.example.yaml](docker-compose.example.yaml).

## Kubernetes notes

- Use `replicas: 1` with `strategy: {type: Recreate}`. Keep model downloads and
  pack generation in separate preparation Jobs using the same `/data`,
  `/root/.cache/huggingface`, and node placement as the serving Deployment.
- Request GPUs via the AMD device plugin. Without a device plugin, mounting
  `/dev/kfd` and `/dev/dri` via `hostPath` is not enough: the container also
  needs `securityContext.privileged: true` (otherwise the engine fails with
  `no CUDA device`).
- Grant `capabilities.add: ["IPC_LOCK"]` and leave memory headroom for
  `/dev/shm` and file cache.
- Probe `/health` for startup/readiness (allow enough startup time for model
  load; avoid aggressive liveness probes during long prompts). Check models via
  `GET /v1/models`.
