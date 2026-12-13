#!/usr/bin/env bash
# =============================================================================
# sulphur-nvfp4.sh - runs BEFORE the LTX template's own setup (/app/startup_unix.sh)
#
# A leaner, faster setup for Sulphur 2 on an RTX 5090 (Blackwell):
#   1. Downloads the DISTILLED Sulphur 2 checkpoint in NVFP4 (Sulphur look and
#      the 8-step speed-up are built in), so there's no dev model, no Sulphur
#      LoRA and no distill LoRA to download or apply. Plus the text encoder,
#      the spatial upscaler and your Civitai LoRAs, several at a time.
#   2. Upgrades the image's Blackwell PyTorch to the CUDA 13 build, which turns
#      on ComfyUI's fast NVFP4/FP8 routines. It only does this if the pod's
#      driver supports CUDA 13, tests the GPU afterwards, and switches back to
#      the original PyTorch automatically if anything goes wrong.
#   3. Keeps the big files on the /workspace volume if there is one and links
#      them into ComfyUI, so a stopped-then-restarted pod doesn't download again.
#   4. Creates empty placeholders for files the template always downloads but
#      these workflows never use, so the template skips them.
#   5. Adds two workflows to ComfyUI's Workflows sidebar (Sulphur_NVFP4):
#      text to video and image to video, both with audio.
#   6. Adds extra ComfyUI startup options (default: --disable-pinned-memory).
#
# RunPod start command:
#   bash -c "(curl -fsSL <RAW_LINK> || wget -qO- <RAW_LINK>) > /tmp/sulphur-nvfp4.sh; bash /tmp/sulphur-nvfp4.sh; exec /app/startup_unix.sh"
#
# Environment variables (set in the RunPod template). true/false switches:
#   DOWNLOAD_SULPHUR_DISTIL_NVFP4  default true   distilled checkpoint (needed by the workflows)
#   DOWNLOAD_SULPHUR_DEV_NVFP4     default false  full dev checkpoint (only for your own dev workflows)
#   DOWNLOAD_CIVITAI_LORAS         default true   the Civitai LoRAs listed below
#   TORCH_CU130                    default true   upgrade PyTorch to CUDA 13 (see step 2)
# Other settings:
#   CIVITAI_TOKEN    your Civitai API key (needed for the Civitai downloads)
#   HF_TOKEN         optional Hugging Face token
#   COMFY_EXTRA_ARGS optional ComfyUI startup options. If not set, uses
#                    "--disable-pinned-memory". Set it to a single space to add none.
#   MAX_PARALLEL     downloads at once (default 3)
# =============================================================================
set -uo pipefail

APP_MODELS="${APP_MODELS:-/app/ComfyUI/models}"
APP_WORKFLOWS="${APP_WORKFLOWS:-/app/ComfyUI/user/default/workflows/Sulphur_NVFP4}"
VOLUME="${VOLUME:-/workspace}"
MAX_PARALLEL="${MAX_PARALLEL:-3}"
DOWNLOAD_TIMEOUT="${DOWNLOAD_TIMEOUT:-1800}"   # seconds per attempt (big files)
BLACKWELL_PYTHON="${BLACKWELL_PYTHON:-/app/venv_blackwell/bin/python3}"

is_true() { case "$(echo "${1:-}" | tr '[:upper:]' '[:lower:]')" in 1|true|yes|on) return 0;; *) return 1;; esac; }

# -----------------------------------------------------------------------------
# Hugging Face files: "repo|path in repo|ComfyUI models subfolder"
# -----------------------------------------------------------------------------
HF_FILES=(
  "Comfy-Org/ltx-2|split_files/text_encoders/gemma_3_12B_it_fp4_mixed.safetensors|text_encoders"
  "Lightricks/LTX-2.3|ltx-2.3-spatial-upscaler-x2-1.1.safetensors|latent_upscale_models"
)
if is_true "${DOWNLOAD_SULPHUR_DISTIL_NVFP4:-true}"; then
  HF_FILES+=("rockerBOO/sulphur-2-nvfp4|sulphur_distil_nvfp4.safetensors|checkpoints")
fi
if is_true "${DOWNLOAD_SULPHUR_DEV_NVFP4:-false}"; then
  HF_FILES+=("rockerBOO/sulphur-2-nvfp4|sulphur_dev_nvfp4.safetensors|checkpoints")
fi

# -----------------------------------------------------------------------------
# Civitai files: "download link|ComfyUI models subfolder"
# Put a # at the start of a line to skip that LoRA.
# -----------------------------------------------------------------------------
CIVITAI_FILES=(
  #"https://civitai.red/api/download/models/2784573?fileId=2670611|loras" #Daring's deepthroat
  #"https://civitai.red/api/download/models/3105328?fileId=2985158|loras" #BBW Jiggle and bounce
  #"https://civitai.red/api/download/models/3025398?fileId=2904187|loras" #Multi-step reasoning
  #"https://civitai.red/api/download/models/2968696?fileId=2848243|loras" #Buttery smooth
  "https://civitai.red/api/download/models/2986751?fileId=2866267|loras" #Better motion
  #"https://civitai.red/api/download/models/2837052?fileId=2723311|loras" #Smoothmix
  #"https://civitai.red/api/download/models/2859563?fileId=2744846|loras" #Blowjob animation patched
  "https://civitai.red/api/download/models/3082662?fileId=2961952|loras" #DR34ML4Y
  "https://civitai.red/api/download/models/2849716?fileId=2735885|loras" #Enhancers
  "https://civitai.red/api/download/models/2767135?fileId=2653360|loras" #Anal Insertion
)
is_true "${DOWNLOAD_CIVITAI_LORAS:-true}" || CIVITAI_FILES=()

# -----------------------------------------------------------------------------
# Files the template always downloads but these workflows never use.
# An empty file with the same name makes the template skip them.
# (They'll show up in ComfyUI's dropdowns as empty files - don't pick them.)
# -----------------------------------------------------------------------------
PLACEHOLDERS=(
  "text_encoders/t5xxl_fp16.safetensors"
  "loras/ltx-2.3-22b-distilled-lora-384.safetensors"
)

# Keep Hugging Face's fast download mode, but cap its memory use per download.
export HF_XET_HIGH_PERFORMANCE=1
export HF_XET_RECONSTRUCTION_DOWNLOAD_BUFFER_SIZE=4gb
export HF_XET_RECONSTRUCTION_DOWNLOAD_BUFFER_PERFILE_SIZE=2gb
export HF_XET_RECONSTRUCTION_DOWNLOAD_BUFFER_LIMIT=4gb
export HF_HUB_DOWNLOAD_TIMEOUT=60

log() { echo "[sulphur-nvfp4] $*"; }
START=$SECONDS

# --- Where to keep the big files ----------------------------------------------
if [ -d "$VOLUME" ] && touch "$VOLUME/.sulphur-write-test" 2>/dev/null; then
  rm -f "$VOLUME/.sulphur-write-test"
  STORE="$VOLUME/ltx-models"
  log "Storing models on the volume ($STORE) and linking them into ComfyUI."
else
  STORE="$APP_MODELS"
  log "No writable volume at $VOLUME - downloading straight into ComfyUI (not kept after a stop)."
fi
mkdir -p "$STORE"

# --- A Python that has huggingface_hub (the image ships its own) ---------------
PYTHON="${PYTHON:-}"
if [ -z "$PYTHON" ]; then
  for p in /app/venv_stable/bin/python3 /app/venv_blackwell/bin/python3 python3; do
    if command -v "$p" >/dev/null 2>&1 && "$p" -c 'import huggingface_hub' >/dev/null 2>&1; then
      PYTHON="$p"; break
    fi
  done
fi
if [ -z "$PYTHON" ]; then
  log "WARNING: no Python with huggingface_hub found - skipping Hugging Face downloads (the template will still fetch its own)."
fi

if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_CMD=(timeout --kill-after=30 "$DOWNLOAD_TIMEOUT")
else
  TIMEOUT_CMD=()
fi

# Put a file that lives in $STORE into ComfyUI's models folder.
link_into_comfy() {
  local sub="$1" name="$2"
  [ "$STORE" = "$APP_MODELS" ] && return 0
  mkdir -p "$APP_MODELS/$sub"
  ln -sfn "$STORE/$sub/$name" "$APP_MODELS/$sub/$name"
}

# --- Hugging Face download (one file, up to 3 tries) ----------------------------
hf_fetch() {
  local repo="$1" path="$2" sub="$3"
  local name; name="$(basename "$path")"
  local dest="$STORE/$sub/$name"
  if [ -s "$dest" ]; then
    log "already have $name"
    link_into_comfy "$sub" "$name"; return 0
  fi
  [ -n "$PYTHON" ] || return 1
  mkdir -p "$STORE/$sub"
  local attempt start tmp got
  for attempt in 1 2 3; do
    start=$SECONDS
    log "downloading $name (attempt $attempt/3)"
    tmp="$(mktemp -d "$STORE/$sub/.dl.XXXXXX")"
    got="$(HF_DL_REPO="$repo" HF_DL_PATH="$path" HF_DL_DIR="$tmp" "${TIMEOUT_CMD[@]}" "$PYTHON" - <<'PY'
import os, sys
from huggingface_hub import hf_hub_download
try:
    print(hf_hub_download(repo_id=os.environ["HF_DL_REPO"], filename=os.environ["HF_DL_PATH"],
                          local_dir=os.environ["HF_DL_DIR"], token=os.environ.get("HF_TOKEN") or None))
except Exception as e:
    sys.stderr.write("download failed: %s\n" % e); sys.exit(1)
PY
)"
    if [ -n "$got" ] && [ -s "$got" ] && mv -f "$got" "$dest"; then
      rm -rf "$tmp"
      log "finished $name in $((SECONDS - start))s"
      link_into_comfy "$sub" "$name"; return 0
    fi
    rm -rf "$tmp"
    log "attempt $attempt failed for $name after $((SECONDS - start))s"
    sleep 5
  done
  log "WARNING: could not download $name"
  return 1
}

# --- Civitai download (one file, up to 3 tries) ---------------------------------
# A small marker file remembers the real filename, so restarts can skip it.
civitai_fetch() {
  local url="$1" sub="$2"
  local id; id="$(echo "$url" | sed -E 's#.*/models/([0-9]+).*#\1#')"
  local marker="$STORE/$sub/.civitai-$id"
  mkdir -p "$STORE/$sub"
  if [ -f "$marker" ] && [ -s "$STORE/$sub/$(cat "$marker")" ]; then
    log "already have $(cat "$marker") (Civitai $id)"
    link_into_comfy "$sub" "$(cat "$marker")"; return 0
  fi
  local auth=()
  if [ -n "${CIVITAI_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer $CIVITAI_TOKEN")
  else
    log "WARNING: CIVITAI_TOKEN not set - Civitai may refuse $id"
  fi
  local attempt start tmp name rc
  for attempt in 1 2 3; do
    start=$SECONDS
    log "downloading Civitai $id (attempt $attempt/3)"
    tmp="$(mktemp -d "$STORE/$sub/.dl.XXXXXX")"
    rc=0
    (cd "$tmp" && "${TIMEOUT_CMD[@]}" curl -fsSL --retry 2 --connect-timeout 30 "${auth[@]}" -J -O "$url") || rc=$?
    name="$(ls -1 "$tmp" 2>/dev/null | head -1)"
    if [ "$rc" -eq 0 ] && [ -n "$name" ] && [ -s "$tmp/$name" ]; then
      mv -f "$tmp/$name" "$STORE/$sub/$name" && rm -rf "$tmp"
      echo "$name" > "$marker"
      log "finished $name (Civitai $id) in $((SECONDS - start))s"
      link_into_comfy "$sub" "$name"; return 0
    fi
    rm -rf "$tmp"
    if [ "$rc" -eq 22 ]; then
      log "Civitai refused $id - check CIVITAI_TOKEN (attempt $attempt)"
    else
      log "attempt $attempt failed for Civitai $id (curl exit $rc)"
    fi
    sleep 5
  done
  log "WARNING: could not download Civitai $id"
  return 1
}

# Installs the CUDA 13 PyTorch in two steps. PyTorch's own index points the
# NVIDIA libraries (cuDNN etc.) at pypi.nvidia.com, which often times out from
# RunPod. So: torch/torchvision/torchaudio from download.pytorch.org without
# their dependencies, then the dependencies (same versions) from regular PyPI.
# Each step gets two tries; finished downloads are cached, so a retry is quick.
install_torch_cu130() {
  local py="$1" new="$2" deps attempt
  for attempt in 1 2; do
    echo "=== step 1 (PyTorch wheels), try $attempt ===" >>/tmp/torch-cu130.log
    # shellcheck disable=SC2086
    "${tmo[@]}" "${inst[@]}" --no-deps $new \
      --index-url https://download.pytorch.org/whl/cu130 >>/tmp/torch-cu130.log 2>&1 && break
    [ "$attempt" = 2 ] && return 1
    sleep 10
  done
  deps="$("$py" - 2>>/tmp/torch-cu130.log <<'PY'
from importlib.metadata import requires
try:
    from packaging.requirements import Requirement
except ImportError:
    Requirement = None
out = []
for pkg in ("torch", "torchvision", "torchaudio"):
    try:
        reqs = requires(pkg) or []
    except Exception:
        continue
    for r in reqs:
        if Requirement is not None:
            req = Requirement(r)
            if req.marker is not None and not req.marker.evaluate({"extra": ""}):
                continue
            name = req.name.lower()
            # Keep extras such as cuda-toolkit[cudart,cublas,...]: they pull in
            # the actual CUDA libraries.
            extras = "[" + ",".join(sorted(req.extras)) + "]" if req.extras else ""
            spec = extras + str(req.specifier)
        else:
            if "extra ==" in r:
                continue
            r = r.split(";")[0].strip()
            name = r.split("[")[0].split("=")[0].split(">")[0].split("<")[0].split("!")[0].split("~")[0].strip().lower()
            spec = r[len(name):].strip()
        if name in ("torch", "torchvision", "torchaudio"):
            continue
        out.append(name + spec.replace(" ", ""))
print(" ".join(sorted(set(out))))
PY
)"
  echo "=== step 2 (dependencies from PyPI): $deps ===" >>/tmp/torch-cu130.log
  [ -z "$deps" ] && return 0
  for attempt in 1 2; do
    # set -f: don't let the shell treat [extras] as filename patterns.
    set -f
    # shellcheck disable=SC2086
    "${tmo[@]}" "${inst[@]}" $deps --index-url https://pypi.org/simple >>/tmp/torch-cu130.log 2>&1 && { set +f; return 0; }
    set +f
    echo "=== step 2 try $attempt failed ===" >>/tmp/torch-cu130.log
    sleep 10
  done
  # Last resort: the original one-step install via PyTorch's index.
  echo "=== fallback: one-step install ===" >>/tmp/torch-cu130.log
  # shellcheck disable=SC2086
  "${tmo[@]}" "${inst[@]}" $new --index-url https://pypi.org/simple \
    --extra-index-url https://download.pytorch.org/whl/cu130 >>/tmp/torch-cu130.log 2>&1
}

# --- PyTorch CUDA 13 upgrade (runs alongside the downloads) -----------------------
upgrade_torch() {
  local py="$BLACKWELL_PYTHON"
  if ! is_true "${TORCH_CU130:-true}"; then
    log "TORCH_CU130 is off - keeping the image's PyTorch."; return 0
  fi
  if [ ! -x "$py" ]; then
    log "No Blackwell Python at $py - keeping the image's PyTorch."; return 0
  fi
  local drv major
  drv="$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9][0-9.]*\).*/\1/p' | head -1)"
  major="${drv%%.*}"
  if [ -z "$drv" ] || [ "${major:-0}" -lt 13 ]; then
    log "This pod's GPU driver supports CUDA ${drv:-unknown}; CUDA 13 needs a newer driver. Keeping the image's PyTorch (NVFP4 still works, just without the fast routines)."
    return 0
  fi
  local cur
  cur="$("$py" -c 'import torch; print(torch.version.cuda or "")' 2>/dev/null)"
  case "$cur" in 13*) log "PyTorch already uses CUDA $cur."; return 0;; esac

  # Same versions as the image, just the CUDA 13 builds.
  local old new
  old="$("$py" - <<'PY'
from importlib.metadata import version, PackageNotFoundError
out = []
for p in ("torch", "torchvision", "torchaudio"):
    try:
        out.append("%s==%s" % (p, version(p)))
    except PackageNotFoundError:
        pass
print(" ".join(out))
PY
)"
  if [ -z "$old" ]; then log "Couldn't read the PyTorch version - skipping the upgrade."; return 0; fi
  new="$(echo "$old" | sed -E 's/\+cu[0-9]+//g; s/(==[^ ]+)/\1+cu130/g')"
  local old_cuda; old_cuda="$(echo "$old" | grep -o '+cu[0-9]*' | head -1 | tr -d '+')"

  local inst
  if "$py" -m uv --version >/dev/null 2>&1; then
    inst=("$py" -m uv pip install --python "$py")
  else
    inst=("$py" -m pip install --quiet)
  fi
  local tmo=(); command -v timeout >/dev/null 2>&1 && tmo=(timeout --kill-after=30 1200)

  log "Driver supports CUDA $drv - upgrading PyTorch ($old) to the CUDA 13 build..."
  local start=$SECONDS
  # uv waits up to 5 minutes per file instead of 30 seconds.
  export UV_HTTP_TIMEOUT=300 UV_HTTP_RETRIES=5
  : > /tmp/torch-cu130.log
  gpu_test() {
    "$py" - >>/tmp/torch-cu130.log 2>&1 <<'PY'
import torch
assert (torch.version.cuda or "").startswith("13"), torch.version.cuda
a = torch.randn(512, 512, device="cuda")
torch.cuda.synchronize()
print("GPU test ok:", torch.__version__, float((a @ a).sum()))
PY
  }
  local ok=0
  if install_torch_cu130 "$py" "$new" && gpu_test; then
    ok=1
  else
    # Installed but not working (or step 2 failed): try the one-step install,
    # which lets uv resolve everything itself, then test again.
    echo "=== GPU test failed - retrying with the one-step install ===" >>/tmp/torch-cu130.log
    # shellcheck disable=SC2086
    "${tmo[@]}" "${inst[@]}" $new --index-url https://pypi.org/simple \
      --extra-index-url https://download.pytorch.org/whl/cu130 >>/tmp/torch-cu130.log 2>&1 \
      && gpu_test && ok=1
  fi
  if [ "$ok" = 1 ]; then
    local ver; ver="$("$py" -c 'import torch; print(torch.__version__)' 2>/dev/null)"
    log "PyTorch now uses CUDA 13 ($ver) - took $((SECONDS - start))s."
    return 0
  fi

  log "WARNING: the CUDA 13 PyTorch didn't work (details in /tmp/torch-cu130.log). Switching back to the original..."
  if [ -n "$old_cuda" ]; then
    # shellcheck disable=SC2086
    "${tmo[@]}" "${inst[@]}" $old --index-url https://pypi.org/simple \
      --extra-index-url "https://download.pytorch.org/whl/$old_cuda" >>/tmp/torch-cu130.log 2>&1 \
      && log "Original PyTorch restored." \
      || log "WARNING: couldn't restore the original PyTorch - if ComfyUI won't start, set TORCH_CU130=false and start a new pod."
  fi
  return 0
}

# --- 1. Placeholders for unused files -------------------------------------------
for p in "${PLACEHOLDERS[@]}"; do
  mkdir -p "$APP_MODELS/$(dirname "$p")"
  [ -e "$APP_MODELS/$p" ] || : > "$APP_MODELS/$p"
done
log "created placeholders for ${#PLACEHOLDERS[@]} unused files"

# --- 2. PyTorch upgrade in the background ----------------------------------------
upgrade_torch &
TORCH_PID=$!

# --- 3. Downloads, MAX_PARALLEL at a time -----------------------------------------
JOBS=()
for e in "${HF_FILES[@]}"; do
  IFS='|' read -r repo path sub <<< "$e"
  JOBS+=("hf_fetch '$repo' '$path' '$sub'")
done
for e in ${CIVITAI_FILES[@]+"${CIVITAI_FILES[@]}"}; do
  JOBS+=("civitai_fetch '${e%%|*}' '${e##*|}'")
done

log "starting ${#JOBS[@]} downloads, $MAX_PARALLEL at a time"
FAILED_DIR="$(mktemp -d)"
n=0
for job in "${JOBS[@]}"; do
  while [ "$(jobs -rp | grep -vx "$TORCH_PID" | wc -l)" -ge "$MAX_PARALLEL" ]; do sleep 1; done
  n=$((n + 1))
  ( eval "$job" || touch "$FAILED_DIR/$n" ) &
done
for pid in $(jobs -rp | grep -vx "$TORCH_PID"); do wait "$pid" || true; done
FAILED=$(ls "$FAILED_DIR" | wc -l); rm -rf "$FAILED_DIR"

if ! is_true "${DOWNLOAD_SULPHUR_DISTIL_NVFP4:-true}"; then
  log "NOTE: DOWNLOAD_SULPHUR_DISTIL_NVFP4 is off - the Sulphur_NVFP4 workflows need sulphur_distil_nvfp4.safetensors."
fi

# --- 4. Workflows -----------------------------------------------------------------
mkdir -p "$APP_WORKFLOWS"
if [ ! -f "$APP_WORKFLOWS/sulphur_nvfp4_t2v.json" ]; then
cat > "$APP_WORKFLOWS/sulphur_nvfp4_t2v.json" <<'WORKFLOW_EOF_0'
{
 "id": "5f1c2a90-6b7e-4d3a-9c81-2e4f6a7b8c02",
 "revision": 0,
 "last_node_id": 76,
 "last_link_id": 137,
 "nodes": [
  {
   "id": 1,
   "type": "RandomNoise",
   "pos": [
    100,
    130
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "NOISE",
     "type": "NOISE",
     "links": [
      111
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "RandomNoise",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    583502427360064,
    "randomize"
   ]
  },
  {
   "id": 3,
   "type": "LTXVConcatAVLatent",
   "pos": [
    4994.900003051757,
    130
   ],
   "size": [
    181.33333435058594,
    46
   ],
   "flags": {},
   "order": 45,
   "mode": 0,
   "inputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "link": 87
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "link": 70
    }
   ],
   "outputs": [
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      115
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConcatAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 4,
   "type": "LTXVAudioVAELoader",
   "pos": [
    100,
    554
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 1,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "Audio VAE",
     "type": "VAE",
     "links": [
      98,
      109
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVAudioVAELoader",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "sulphur_distil_nvfp4.safetensors"
   ]
  },
  {
   "id": 5,
   "type": "LTXAVTextEncoderLoader",
   "pos": [
    100,
    742
   ],
   "size": [
    318.4500030517578,
    106
   ],
   "flags": {},
   "order": 2,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "CLIP",
     "type": "CLIP",
     "links": [
      102,
      121
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXAVTextEncoderLoader",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "gemma_3_12B_it_fp4_mixed.safetensors",
    "sulphur_distil_nvfp4.safetensors",
    "default"
   ]
  },
  {
   "id": 6,
   "type": "KSamplerSelect",
   "pos": [
    100,
    978
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 3,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SAMPLER",
     "type": "SAMPLER",
     "links": [
      113
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "KSamplerSelect",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "euler_ancestral_cfg_pp"
   ]
  },
  {
   "id": 7,
   "type": "ManualSigmas",
   "pos": [
    100,
    1166
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 4,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": [
      114
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ManualSigmas",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "0.85, 0.7250, 0.4219, 0.0"
   ]
  },
  {
   "id": 8,
   "type": "CFGGuider",
   "pos": [
    4624.900003051757,
    130
   ],
   "size": [
    270,
    98
   ],
   "flags": {},
   "order": 43,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 130
    },
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 72
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 73
    }
   ],
   "outputs": [
    {
     "name": "GUIDER",
     "type": "GUIDER",
     "links": [
      112
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CFGGuider",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    1
   ]
  },
  {
   "id": 9,
   "type": "SamplerCustomAdvanced",
   "pos": [
    3731.333334350586,
    130
   ],
   "size": [
    212.38333740234376,
    106
   ],
   "flags": {},
   "order": 39,
   "mode": 0,
   "inputs": [
    {
     "name": "noise",
     "type": "NOISE",
     "link": 74
    },
    {
     "name": "guider",
     "type": "GUIDER",
     "link": 75
    },
    {
     "name": "sampler",
     "type": "SAMPLER",
     "link": 76
    },
    {
     "name": "sigmas",
     "type": "SIGMAS",
     "link": 77
    },
    {
     "name": "latent_image",
     "type": "LATENT",
     "link": 78
    }
   ],
   "outputs": [
    {
     "name": "output",
     "type": "LATENT",
     "links": [
      110
     ]
    },
    {
     "name": "denoised_output",
     "type": "LATENT",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SamplerCustomAdvanced",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 10,
   "type": "LTXVCropGuides",
   "pos": [
    4337.050006103515,
    130
   ],
   "size": [
    152.70000305175782,
    66
   ],
   "flags": {},
   "order": 41,
   "mode": 0,
   "inputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 79
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 80
    },
    {
     "name": "latent",
     "type": "LATENT",
     "link": 81
    }
   ],
   "outputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "links": [
      72
     ]
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "links": [
      73
     ]
    },
    {
     "name": "latent",
     "type": "LATENT",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVCropGuides",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 13,
   "type": "LTXVLatentUpsampler",
   "pos": [
    4337.050006103515,
    326
   ],
   "size": [
    187.8499969482422,
    66
   ],
   "flags": {},
   "order": 42,
   "mode": 0,
   "inputs": [
    {
     "name": "samples",
     "type": "LATENT",
     "link": 82
    },
    {
     "name": "upscale_model",
     "type": "LATENT_UPSCALE_MODEL",
     "link": 83
    },
    {
     "name": "vae",
     "type": "VAE",
     "link": 84
    }
   ],
   "outputs": [
    {
     "name": "LATENT",
     "type": "LATENT",
     "links": [
      87
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVLatentUpsampler",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 17,
   "type": "KSamplerSelect",
   "pos": [
    100,
    1354
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 5,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SAMPLER",
     "type": "SAMPLER",
     "links": [
      76
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "KSamplerSelect",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "euler_ancestral_cfg_pp"
   ]
  },
  {
   "id": 18,
   "type": "ComfyMathExpression",
   "pos": [
    1840,
    358
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 33,
   "mode": 0,
   "inputs": [
    {
     "label": "a",
     "name": "values.a",
     "type": "FLOAT,INT",
     "link": 89
    },
    {
     "label": "b",
     "name": "values.b",
     "shape": 7,
     "type": "FLOAT,INT",
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": null
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      91
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "a/2"
   ]
  },
  {
   "id": 20,
   "type": "ComfyMathExpression",
   "pos": [
    1840,
    688
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 34,
   "mode": 0,
   "inputs": [
    {
     "label": "a",
     "name": "values.a",
     "type": "FLOAT,INT",
     "link": 90
    },
    {
     "label": "b",
     "name": "values.b",
     "shape": 7,
     "type": "FLOAT,INT",
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": null
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      92
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "a/2"
   ]
  },
  {
   "id": 21,
   "type": "EmptyLTXVLatentVideo",
   "pos": [
    2340,
    130
   ],
   "size": [
    270,
    130
   ],
   "flags": {},
   "order": 35,
   "mode": 0,
   "inputs": [
    {
     "name": "width",
     "type": "INT",
     "widget": {
      "name": "width"
     },
     "link": 91
    },
    {
     "name": "height",
     "type": "INT",
     "widget": {
      "name": "height"
     },
     "link": 92
    },
    {
     "name": "length",
     "type": "INT",
     "widget": {
      "name": "length"
     },
     "link": 93
    }
   ],
   "outputs": [
    {
     "name": "LATENT",
     "type": "LATENT",
     "links": [
      96
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "EmptyLTXVLatentVideo",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    768,
    512,
    97,
    1
   ]
  },
  {
   "id": 23,
   "type": "LTXVAudioVAEDecode",
   "pos": [
    5881.950009155272,
    306
   ],
   "size": [
    203.00000610351563,
    46
   ],
   "flags": {},
   "order": 49,
   "mode": 0,
   "inputs": [
    {
     "name": "samples",
     "type": "LATENT",
     "link": 97
    },
    {
     "label": "Audio VAE",
     "name": "audio_vae",
     "type": "VAE",
     "link": 98
    }
   ],
   "outputs": [
    {
     "name": "Audio",
     "type": "AUDIO",
     "links": [
      119
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVAudioVAEDecode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 24,
   "type": "ComfyMathExpression",
   "pos": [
    600,
    460
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 18,
   "mode": 0,
   "inputs": [
    {
     "label": "a",
     "name": "values.a",
     "type": "FLOAT,INT",
     "link": 99
    },
    {
     "label": "b",
     "name": "values.b",
     "shape": 7,
     "type": "FLOAT,INT",
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": [
      117
     ]
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      108
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "a"
   ]
  },
  {
   "id": 25,
   "type": "PrimitiveInt",
   "pos": [
    1470,
    954
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 31,
   "mode": 0,
   "inputs": [
    {
     "name": "value",
     "type": "INT",
     "widget": {
      "name": "value"
     },
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      90
     ]
    }
   ],
   "title": "Height",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    704,
    "fixed"
   ]
  },
  {
   "id": 30,
   "type": "CLIPTextEncode",
   "pos": [
    600,
    790
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 20,
   "mode": 0,
   "inputs": [
    {
     "name": "clip",
     "type": "CLIP",
     "link": 102
    },
    {
     "name": "text",
     "type": "STRING",
     "widget": {
      "name": "text"
     },
     "link": 101
    }
   ],
   "outputs": [
    {
     "name": "CONDITIONING",
     "type": "CONDITIONING",
     "links": [
      103
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CLIPTextEncode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    ""
   ]
  },
  {
   "id": 31,
   "type": "LTXVConditioning",
   "pos": [
    1100,
    366
   ],
   "size": [
    270,
    78
   ],
   "flags": {},
   "order": 26,
   "mode": 0,
   "inputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 103
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 104
    }
   ],
   "outputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "links": [
      79,
      123
     ]
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "links": [
      80,
      124
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConditioning",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    24
   ]
  },
  {
   "id": 32,
   "type": "LTXVConcatAVLatent",
   "pos": [
    3080,
    130
   ],
   "size": [
    181.33333435058594,
    46
   ],
   "flags": {},
   "order": 37,
   "mode": 0,
   "inputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "link": 96
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "link": 106
    }
   ],
   "outputs": [
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      78,
      127
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConcatAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 33,
   "type": "LTXVEmptyLatentAudio",
   "pos": [
    1100,
    130
   ],
   "size": [
    270,
    106
   ],
   "flags": {},
   "order": 23,
   "mode": 0,
   "inputs": [
    {
     "label": "Audio VAE",
     "name": "audio_vae",
     "type": "VAE",
     "link": 109
    },
    {
     "name": "frames_number",
     "type": "INT",
     "widget": {
      "name": "frames_number"
     },
     "link": 107
    },
    {
     "name": "frame_rate",
     "type": "INT",
     "widget": {
      "name": "frame_rate"
     },
     "link": 108
    }
   ],
   "outputs": [
    {
     "name": "Latent",
     "type": "LATENT",
     "links": [
      106
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVEmptyLatentAudio",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    97,
    25,
    1
   ]
  },
  {
   "id": 35,
   "type": "LTXVSeparateAVLatent",
   "pos": [
    4043.71667175293,
    130
   ],
   "size": [
    193.33333435058594,
    46
   ],
   "flags": {},
   "order": 40,
   "mode": 0,
   "inputs": [
    {
     "name": "av_latent",
     "type": "LATENT",
     "link": 110
    }
   ],
   "outputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "links": [
      81,
      82
     ]
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "links": [
      70
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVSeparateAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 36,
   "type": "SamplerCustomAdvanced",
   "pos": [
    5276.233337402343,
    130
   ],
   "size": [
    212.38333740234376,
    106
   ],
   "flags": {},
   "order": 46,
   "mode": 0,
   "inputs": [
    {
     "name": "noise",
     "type": "NOISE",
     "link": 111
    },
    {
     "name": "guider",
     "type": "GUIDER",
     "link": 112
    },
    {
     "name": "sampler",
     "type": "SAMPLER",
     "link": 113
    },
    {
     "name": "sigmas",
     "type": "SIGMAS",
     "link": 114
    },
    {
     "name": "latent_image",
     "type": "LATENT",
     "link": 115
    }
   ],
   "outputs": [
    {
     "name": "output",
     "type": "LATENT",
     "links": [
      116
     ]
    },
    {
     "name": "denoised_output",
     "type": "LATENT",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SamplerCustomAdvanced",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 37,
   "type": "LTXVSeparateAVLatent",
   "pos": [
    5588.616674804686,
    130
   ],
   "size": [
    193.33333435058594,
    46
   ],
   "flags": {},
   "order": 47,
   "mode": 0,
   "inputs": [
    {
     "name": "av_latent",
     "type": "LATENT",
     "link": 116
    }
   ],
   "outputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "links": [
      134
     ]
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "links": [
      97
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVSeparateAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 38,
   "type": "CreateVideo",
   "pos": [
    6184.950015258787,
    130
   ],
   "size": [
    270,
    78
   ],
   "flags": {},
   "order": 50,
   "mode": 0,
   "inputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "link": 118
    },
    {
     "name": "audio",
     "shape": 7,
     "type": "AUDIO",
     "link": 119
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "widget": {
      "name": "fps"
     },
     "link": 117
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      125
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CreateVideo",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    30
   ]
  },
  {
   "id": 39,
   "type": "LatentUpscaleModelLoader",
   "pos": [
    100,
    2296
   ],
   "size": [
    280.9166625976562,
    58
   ],
   "flags": {},
   "order": 6,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "LATENT_UPSCALE_MODEL",
     "type": "LATENT_UPSCALE_MODEL",
     "links": [
      83
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LatentUpscaleModelLoader",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
   ]
  },
  {
   "id": 40,
   "type": "PrimitiveInt",
   "pos": [
    1470,
    742
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 30,
   "mode": 0,
   "inputs": [
    {
     "name": "value",
     "type": "INT",
     "widget": {
      "name": "value"
     },
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      89
     ]
    }
   ],
   "title": "Width",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    1280,
    "fixed"
   ]
  },
  {
   "id": 41,
   "type": "CLIPTextEncode",
   "pos": [
    600,
    130
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 16,
   "mode": 0,
   "inputs": [
    {
     "name": "clip",
     "type": "CLIP",
     "link": 121
    }
   ],
   "outputs": [
    {
     "name": "CONDITIONING",
     "type": "CONDITIONING",
     "links": [
      104
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CLIPTextEncode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "pc game, console game, video game, cartoon, childish, ugly"
   ]
  },
  {
   "id": 42,
   "type": "CFGGuider",
   "pos": [
    1840,
    130
   ],
   "size": [
    270,
    98
   ],
   "flags": {},
   "order": 32,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 129
    },
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 123
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 124
    }
   ],
   "outputs": [
    {
     "name": "GUIDER",
     "type": "GUIDER",
     "links": [
      75
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CFGGuider",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    1
   ]
  },
  {
   "id": 44,
   "type": "CheckpointLoaderSimple",
   "pos": [
    100,
    2764
   ],
   "size": [
    270,
    98
   ],
   "flags": {},
   "order": 8,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "MODEL",
     "type": "MODEL",
     "links": [
      136
     ]
    },
    {
     "name": "CLIP",
     "type": "CLIP",
     "links": null
    },
    {
     "name": "VAE",
     "type": "VAE",
     "links": [
      84,
      135
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CheckpointLoaderSimple",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "sulphur_distil_nvfp4.safetensors"
   ]
  },
  {
   "id": 45,
   "type": "SaveVideo",
   "pos": [
    6554.950015258787,
    130
   ],
   "size": [
    270,
    368
   ],
   "flags": {},
   "order": 51,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 125
    }
   ],
   "outputs": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SaveVideo",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "video/Sulphur_t2v",
    "auto",
    "auto"
   ]
  },
  {
   "id": 47,
   "type": "LTXVScheduler",
   "pos": [
    3361.333334350586,
    130
   ],
   "size": [
    270,
    154
   ],
   "flags": {},
   "order": 38,
   "mode": 0,
   "inputs": [
    {
     "name": "latent",
     "shape": 7,
     "type": "LATENT",
     "link": 127
    }
   ],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": [
      77
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVScheduler",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    8,
    4,
    1.5,
    true,
    0.1
   ]
  },
  {
   "id": 58,
   "type": "ManualSigmas",
   "pos": [
    100,
    2992
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 9,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ManualSigmas",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "0.85, 0.7933, 0.68, 0.51, 0.2833, 0.0"
   ]
  },
  {
   "id": 65,
   "type": "ManualSigmas",
   "pos": [
    100,
    3180
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 10,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ManualSigmas",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "0.8, 0.55, 0.25, 0.0"
   ]
  },
  {
   "id": 73,
   "type": "VAEDecode",
   "pos": [
    5881.950009155272,
    130
   ],
   "size": [
    140,
    46
   ],
   "flags": {},
   "order": 48,
   "mode": 0,
   "inputs": [
    {
     "name": "samples",
     "type": "LATENT",
     "link": 134
    },
    {
     "name": "vae",
     "type": "VAE",
     "link": 135
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      118
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "VAEDecode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 26,
   "type": "PrimitiveInt",
   "pos": [
    100,
    1542
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 11,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      99
     ]
    }
   ],
   "title": "Frame Rate",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    24,
    "fixed"
   ]
  },
  {
   "id": 27,
   "type": "PrimitiveInt",
   "pos": [
    100,
    1754
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 12,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      93,
      107
     ]
    }
   ],
   "title": "Length",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    241,
    "fixed"
   ]
  },
  {
   "id": 2,
   "type": "RandomNoise",
   "pos": [
    100,
    342
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 13,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "NOISE",
     "type": "NOISE",
     "links": [
      74
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "RandomNoise",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    354250315970852,
    "randomize"
   ]
  },
  {
   "id": 29,
   "type": "PrimitiveStringMultiline",
   "pos": [
    100,
    1966
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 15,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "STRING",
     "type": "STRING",
     "links": [
      101
     ]
    }
   ],
   "title": "Prompt",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveStringMultiline",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "A woman in a red raincoat walks along a rain-soaked city street at night, neon signs reflecting in the puddles. She stops, turns toward the camera and smiles. Steady handheld camera, cinematic lighting, light rain and distant traffic sounds."
   ],
   "color": "#232",
   "bgcolor": "#353"
  },
  {
   "id": 74,
   "type": "PathchSageAttentionKJ",
   "pos": [
    600,
    1120
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 17,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 136
    }
   ],
   "outputs": [
    {
     "name": "MODEL",
     "type": "MODEL",
     "links": [
      137
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "PathchSageAttentionKJ",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "disabled",
    false
   ]
  },
  {
   "id": 75,
   "type": "Power Lora Loader (rgthree)",
   "pos": [
    600,
    790
   ],
   "size": [
    380,
    170
   ],
   "flags": {},
   "order": 18,
   "mode": 0,
   "title": "Your LoRAs (click + Add Lora)",
   "inputs": [
    {
     "dir": 3,
     "name": "model",
     "type": "MODEL",
     "link": 137
    },
    {
     "dir": 3,
     "name": "clip",
     "type": "CLIP",
     "link": null
    }
   ],
   "outputs": [
    {
     "dir": 4,
     "name": "MODEL",
     "shape": 3,
     "type": "MODEL",
     "links": [
      129,
      130
     ]
    },
    {
     "dir": 4,
     "name": "CLIP",
     "shape": 3,
     "type": "CLIP",
     "links": null
    }
   ],
   "properties": {
    "aux_id": "rgthree/rgthree-comfy",
    "Show Strengths": "Single Strength",
    "Match": ""
   },
   "color": "#223",
   "bgcolor": "#335",
   "widgets_values": [
    {},
    {
     "type": "PowerLoraLoaderHeaderWidget"
    },
    {},
    ""
   ]
  },
  {
   "id": 76,
   "type": "MarkdownNote",
   "pos": [
    -500,
    130
   ],
   "size": [
    520,
    420
   ],
   "flags": {},
   "order": 42,
   "mode": 0,
   "inputs": [],
   "outputs": [],
   "title": "How to use",
   "properties": {},
   "widgets_values": [
    "## Sulphur 2 text to video (distilled, NVFP4)\n\n1. Set **Width** and **Height** (final size; it's generated at half size then upscaled 2x). Use multiples of 64, e.g. 1280x704 (landscape), 704x1280 (portrait), 1024x1024.\n2. Write the prompt. Describe the scene, motion, camera and sound; the video has audio.\n3. **Length** is in frames at 24 fps: 121 = 5 s, 241 = 10 s. Keep it 8 times a number, plus 1.\n\nThe Sulphur look and the speed-up are built into the checkpoint, so there are no Sulphur or distill LoRAs. Add your own LoRAs in **Your LoRAs**; they apply to both passes."
   ],
   "color": "#432",
   "bgcolor": "#653"
  }
 ],
 "links": [
  [
   70,
   35,
   1,
   3,
   1,
   "LATENT"
  ],
  [
   72,
   10,
   0,
   8,
   1,
   "CONDITIONING"
  ],
  [
   73,
   10,
   1,
   8,
   2,
   "CONDITIONING"
  ],
  [
   74,
   2,
   0,
   9,
   0,
   "NOISE"
  ],
  [
   75,
   42,
   0,
   9,
   1,
   "GUIDER"
  ],
  [
   76,
   17,
   0,
   9,
   2,
   "SAMPLER"
  ],
  [
   77,
   47,
   0,
   9,
   3,
   "SIGMAS"
  ],
  [
   78,
   32,
   0,
   9,
   4,
   "LATENT"
  ],
  [
   79,
   31,
   0,
   10,
   0,
   "CONDITIONING"
  ],
  [
   80,
   31,
   1,
   10,
   1,
   "CONDITIONING"
  ],
  [
   81,
   35,
   0,
   10,
   2,
   "LATENT"
  ],
  [
   82,
   35,
   0,
   13,
   0,
   "LATENT"
  ],
  [
   83,
   39,
   0,
   13,
   1,
   "LATENT_UPSCALE_MODEL"
  ],
  [
   84,
   44,
   2,
   13,
   2,
   "VAE"
  ],
  [
   87,
   13,
   0,
   3,
   0,
   "LATENT"
  ],
  [
   89,
   40,
   0,
   18,
   0,
   "INT"
  ],
  [
   90,
   25,
   0,
   20,
   0,
   "INT"
  ],
  [
   91,
   18,
   1,
   21,
   0,
   "INT"
  ],
  [
   92,
   20,
   1,
   21,
   1,
   "INT"
  ],
  [
   93,
   27,
   0,
   21,
   2,
   "INT"
  ],
  [
   96,
   21,
   0,
   32,
   0,
   "LATENT"
  ],
  [
   97,
   37,
   1,
   23,
   0,
   "LATENT"
  ],
  [
   98,
   4,
   0,
   23,
   1,
   "VAE"
  ],
  [
   99,
   26,
   0,
   24,
   0,
   "INT"
  ],
  [
   101,
   29,
   0,
   30,
   1,
   "STRING"
  ],
  [
   102,
   5,
   0,
   30,
   0,
   "CLIP"
  ],
  [
   103,
   30,
   0,
   31,
   0,
   "CONDITIONING"
  ],
  [
   104,
   41,
   0,
   31,
   1,
   "CONDITIONING"
  ],
  [
   106,
   33,
   0,
   32,
   1,
   "LATENT"
  ],
  [
   107,
   27,
   0,
   33,
   1,
   "INT"
  ],
  [
   108,
   24,
   1,
   33,
   2,
   "INT"
  ],
  [
   109,
   4,
   0,
   33,
   0,
   "VAE"
  ],
  [
   110,
   9,
   0,
   35,
   0,
   "LATENT"
  ],
  [
   111,
   1,
   0,
   36,
   0,
   "NOISE"
  ],
  [
   112,
   8,
   0,
   36,
   1,
   "GUIDER"
  ],
  [
   113,
   6,
   0,
   36,
   2,
   "SAMPLER"
  ],
  [
   114,
   7,
   0,
   36,
   3,
   "SIGMAS"
  ],
  [
   115,
   3,
   0,
   36,
   4,
   "LATENT"
  ],
  [
   116,
   36,
   0,
   37,
   0,
   "LATENT"
  ],
  [
   117,
   24,
   0,
   38,
   2,
   "FLOAT"
  ],
  [
   118,
   73,
   0,
   38,
   0,
   "IMAGE"
  ],
  [
   119,
   23,
   0,
   38,
   1,
   "AUDIO"
  ],
  [
   121,
   5,
   0,
   41,
   0,
   "CLIP"
  ],
  [
   123,
   31,
   0,
   42,
   1,
   "CONDITIONING"
  ],
  [
   124,
   31,
   1,
   42,
   2,
   "CONDITIONING"
  ],
  [
   125,
   38,
   0,
   45,
   0,
   "VIDEO"
  ],
  [
   127,
   32,
   0,
   47,
   0,
   "LATENT"
  ],
  [
   129,
   75,
   0,
   42,
   0,
   "MODEL"
  ],
  [
   130,
   75,
   0,
   8,
   0,
   "MODEL"
  ],
  [
   134,
   37,
   0,
   73,
   0,
   "LATENT"
  ],
  [
   135,
   44,
   2,
   73,
   1,
   "VAE"
  ],
  [
   136,
   44,
   0,
   74,
   0,
   "MODEL"
  ],
  [
   137,
   74,
   0,
   75,
   0,
   "MODEL"
  ]
 ],
 "groups": [],
 "config": {},
 "extra": {
  "ue_links": [],
  "ds": {
   "scale": 0.7110762169468995,
   "offset": [
    -4814.316727263041,
    516.1340178453138
   ]
  },
  "links_added_by_ue": [],
  "frontendVersion": "1.42.8",
  "VHS_latentpreview": false,
  "VHS_latentpreviewrate": 0,
  "VHS_MetadataImage": true,
  "VHS_KeepIntermediate": true
 },
 "version": 0.4
}
WORKFLOW_EOF_0
fi
if [ ! -f "$APP_WORKFLOWS/sulphur_nvfp4_i2v.json" ]; then
cat > "$APP_WORKFLOWS/sulphur_nvfp4_i2v.json" <<'WORKFLOW_EOF_1'
{
 "id": "5f1c2a90-6b7e-4d3a-9c81-2e4f6a7b8c01",
 "revision": 0,
 "last_node_id": 76,
 "last_link_id": 137,
 "nodes": [
  {
   "id": 1,
   "type": "RandomNoise",
   "pos": [
    100,
    130
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "NOISE",
     "type": "NOISE",
     "links": [
      111
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "RandomNoise",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    583502427360064,
    "randomize"
   ]
  },
  {
   "id": 3,
   "type": "LTXVConcatAVLatent",
   "pos": [
    4994.900003051757,
    130
   ],
   "size": [
    181.33333435058594,
    46
   ],
   "flags": {},
   "order": 45,
   "mode": 0,
   "inputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "link": 69
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "link": 70
    }
   ],
   "outputs": [
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      115
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConcatAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 4,
   "type": "LTXVAudioVAELoader",
   "pos": [
    100,
    554
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 1,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "Audio VAE",
     "type": "VAE",
     "links": [
      98,
      109
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVAudioVAELoader",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "sulphur_distil_nvfp4.safetensors"
   ]
  },
  {
   "id": 5,
   "type": "LTXAVTextEncoderLoader",
   "pos": [
    100,
    742
   ],
   "size": [
    318.4500030517578,
    106
   ],
   "flags": {},
   "order": 2,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "CLIP",
     "type": "CLIP",
     "links": [
      102,
      121
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXAVTextEncoderLoader",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "gemma_3_12B_it_fp4_mixed.safetensors",
    "sulphur_distil_nvfp4.safetensors",
    "default"
   ]
  },
  {
   "id": 6,
   "type": "KSamplerSelect",
   "pos": [
    100,
    978
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 3,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SAMPLER",
     "type": "SAMPLER",
     "links": [
      113
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "KSamplerSelect",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "euler_ancestral_cfg_pp"
   ]
  },
  {
   "id": 7,
   "type": "ManualSigmas",
   "pos": [
    100,
    1166
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 4,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": [
      114
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ManualSigmas",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "0.85, 0.7250, 0.4219, 0.0"
   ]
  },
  {
   "id": 8,
   "type": "CFGGuider",
   "pos": [
    4624.900003051757,
    130
   ],
   "size": [
    270,
    98
   ],
   "flags": {},
   "order": 43,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 130
    },
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 72
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 73
    }
   ],
   "outputs": [
    {
     "name": "GUIDER",
     "type": "GUIDER",
     "links": [
      112
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CFGGuider",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    1
   ]
  },
  {
   "id": 9,
   "type": "SamplerCustomAdvanced",
   "pos": [
    3731.333334350586,
    130
   ],
   "size": [
    212.38333740234376,
    106
   ],
   "flags": {},
   "order": 39,
   "mode": 0,
   "inputs": [
    {
     "name": "noise",
     "type": "NOISE",
     "link": 74
    },
    {
     "name": "guider",
     "type": "GUIDER",
     "link": 75
    },
    {
     "name": "sampler",
     "type": "SAMPLER",
     "link": 76
    },
    {
     "name": "sigmas",
     "type": "SIGMAS",
     "link": 77
    },
    {
     "name": "latent_image",
     "type": "LATENT",
     "link": 78
    }
   ],
   "outputs": [
    {
     "name": "output",
     "type": "LATENT",
     "links": [
      110
     ]
    },
    {
     "name": "denoised_output",
     "type": "LATENT",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SamplerCustomAdvanced",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 10,
   "type": "LTXVCropGuides",
   "pos": [
    4337.050006103515,
    130
   ],
   "size": [
    152.70000305175782,
    66
   ],
   "flags": {},
   "order": 41,
   "mode": 0,
   "inputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 79
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 80
    },
    {
     "name": "latent",
     "type": "LATENT",
     "link": 81
    }
   ],
   "outputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "links": [
      72
     ]
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "links": [
      73
     ]
    },
    {
     "name": "latent",
     "type": "LATENT",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVCropGuides",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 13,
   "type": "LTXVLatentUpsampler",
   "pos": [
    4337.050006103515,
    326
   ],
   "size": [
    187.8499969482422,
    66
   ],
   "flags": {},
   "order": 42,
   "mode": 0,
   "inputs": [
    {
     "name": "samples",
     "type": "LATENT",
     "link": 82
    },
    {
     "name": "upscale_model",
     "type": "LATENT_UPSCALE_MODEL",
     "link": 83
    },
    {
     "name": "vae",
     "type": "VAE",
     "link": 84
    }
   ],
   "outputs": [
    {
     "name": "LATENT",
     "type": "LATENT",
     "links": [
      87
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVLatentUpsampler",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 14,
   "type": "LTXVImgToVideoInplace",
   "pos": [
    4624.900003051757,
    358
   ],
   "size": [
    270,
    122
   ],
   "flags": {},
   "order": 44,
   "mode": 0,
   "inputs": [
    {
     "name": "vae",
     "type": "VAE",
     "link": 85
    },
    {
     "name": "image",
     "type": "IMAGE",
     "link": 86
    },
    {
     "name": "latent",
     "type": "LATENT",
     "link": 87
    }
   ],
   "outputs": [
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      69
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVImgToVideoInplace",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    1,
    false
   ]
  },
  {
   "id": 15,
   "type": "LTXVPreprocess",
   "pos": [
    1100,
    998
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 24,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 88
    }
   ],
   "outputs": [
    {
     "name": "output_image",
     "type": "IMAGE",
     "links": [
      86,
      133
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVPreprocess",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    38
   ]
  },
  {
   "id": 17,
   "type": "KSamplerSelect",
   "pos": [
    100,
    1354
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 5,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SAMPLER",
     "type": "SAMPLER",
     "links": [
      76
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "KSamplerSelect",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "euler_ancestral_cfg_pp"
   ]
  },
  {
   "id": 18,
   "type": "ComfyMathExpression",
   "pos": [
    1840,
    358
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 33,
   "mode": 0,
   "inputs": [
    {
     "label": "a",
     "name": "values.a",
     "type": "FLOAT,INT",
     "link": 89
    },
    {
     "label": "b",
     "name": "values.b",
     "shape": 7,
     "type": "FLOAT,INT",
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": null
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      91
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "a/2"
   ]
  },
  {
   "id": 20,
   "type": "ComfyMathExpression",
   "pos": [
    1840,
    688
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 34,
   "mode": 0,
   "inputs": [
    {
     "label": "a",
     "name": "values.a",
     "type": "FLOAT,INT",
     "link": 90
    },
    {
     "label": "b",
     "name": "values.b",
     "shape": 7,
     "type": "FLOAT,INT",
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": null
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      92
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "a/2"
   ]
  },
  {
   "id": 21,
   "type": "EmptyLTXVLatentVideo",
   "pos": [
    2340,
    130
   ],
   "size": [
    270,
    130
   ],
   "flags": {},
   "order": 35,
   "mode": 0,
   "inputs": [
    {
     "name": "width",
     "type": "INT",
     "widget": {
      "name": "width"
     },
     "link": 91
    },
    {
     "name": "height",
     "type": "INT",
     "widget": {
      "name": "height"
     },
     "link": 92
    },
    {
     "name": "length",
     "type": "INT",
     "widget": {
      "name": "length"
     },
     "link": 93
    }
   ],
   "outputs": [
    {
     "name": "LATENT",
     "type": "LATENT",
     "links": [
      96
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "EmptyLTXVLatentVideo",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    768,
    512,
    97,
    1
   ]
  },
  {
   "id": 22,
   "type": "LTXVImgToVideoInplace",
   "pos": [
    2710,
    130
   ],
   "size": [
    270,
    122
   ],
   "flags": {},
   "order": 36,
   "mode": 0,
   "inputs": [
    {
     "name": "vae",
     "type": "VAE",
     "link": 94
    },
    {
     "name": "image",
     "type": "IMAGE",
     "link": 95
    },
    {
     "name": "latent",
     "type": "LATENT",
     "link": 96
    }
   ],
   "outputs": [
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      105
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVImgToVideoInplace",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    0.8,
    false
   ]
  },
  {
   "id": 23,
   "type": "LTXVAudioVAEDecode",
   "pos": [
    5881.950009155272,
    306
   ],
   "size": [
    203.00000610351563,
    46
   ],
   "flags": {},
   "order": 49,
   "mode": 0,
   "inputs": [
    {
     "name": "samples",
     "type": "LATENT",
     "link": 97
    },
    {
     "label": "Audio VAE",
     "name": "audio_vae",
     "type": "VAE",
     "link": 98
    }
   ],
   "outputs": [
    {
     "name": "Audio",
     "type": "AUDIO",
     "links": [
      119
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVAudioVAEDecode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 24,
   "type": "ComfyMathExpression",
   "pos": [
    600,
    460
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 18,
   "mode": 0,
   "inputs": [
    {
     "label": "a",
     "name": "values.a",
     "type": "FLOAT,INT",
     "link": 99
    },
    {
     "label": "b",
     "name": "values.b",
     "shape": 7,
     "type": "FLOAT,INT",
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": [
      117
     ]
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      108
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "a"
   ]
  },
  {
   "id": 25,
   "type": "PrimitiveInt",
   "pos": [
    1470,
    954
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 31,
   "mode": 0,
   "inputs": [
    {
     "name": "value",
     "type": "INT",
     "widget": {
      "name": "value"
     },
     "link": 100
    }
   ],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      90
     ]
    }
   ],
   "title": "Height",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    -282918202334433,
    "randomize"
   ]
  },
  {
   "id": 30,
   "type": "CLIPTextEncode",
   "pos": [
    600,
    790
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 20,
   "mode": 0,
   "inputs": [
    {
     "name": "clip",
     "type": "CLIP",
     "link": 102
    },
    {
     "name": "text",
     "type": "STRING",
     "widget": {
      "name": "text"
     },
     "link": 101
    }
   ],
   "outputs": [
    {
     "name": "CONDITIONING",
     "type": "CONDITIONING",
     "links": [
      103
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CLIPTextEncode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    ""
   ]
  },
  {
   "id": 31,
   "type": "LTXVConditioning",
   "pos": [
    1100,
    366
   ],
   "size": [
    270,
    78
   ],
   "flags": {},
   "order": 26,
   "mode": 0,
   "inputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 103
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 104
    }
   ],
   "outputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "links": [
      79,
      123
     ]
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "links": [
      80,
      124
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConditioning",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    24
   ]
  },
  {
   "id": 32,
   "type": "LTXVConcatAVLatent",
   "pos": [
    3080,
    130
   ],
   "size": [
    181.33333435058594,
    46
   ],
   "flags": {},
   "order": 37,
   "mode": 0,
   "inputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "link": 105
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "link": 106
    }
   ],
   "outputs": [
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      78,
      127
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConcatAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 33,
   "type": "LTXVEmptyLatentAudio",
   "pos": [
    1100,
    130
   ],
   "size": [
    270,
    106
   ],
   "flags": {},
   "order": 23,
   "mode": 0,
   "inputs": [
    {
     "label": "Audio VAE",
     "name": "audio_vae",
     "type": "VAE",
     "link": 109
    },
    {
     "name": "frames_number",
     "type": "INT",
     "widget": {
      "name": "frames_number"
     },
     "link": 107
    },
    {
     "name": "frame_rate",
     "type": "INT",
     "widget": {
      "name": "frame_rate"
     },
     "link": 108
    }
   ],
   "outputs": [
    {
     "name": "Latent",
     "type": "LATENT",
     "links": [
      106
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVEmptyLatentAudio",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    97,
    25,
    1
   ]
  },
  {
   "id": 35,
   "type": "LTXVSeparateAVLatent",
   "pos": [
    4043.71667175293,
    130
   ],
   "size": [
    193.33333435058594,
    46
   ],
   "flags": {},
   "order": 40,
   "mode": 0,
   "inputs": [
    {
     "name": "av_latent",
     "type": "LATENT",
     "link": 110
    }
   ],
   "outputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "links": [
      81,
      82
     ]
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "links": [
      70
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVSeparateAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 36,
   "type": "SamplerCustomAdvanced",
   "pos": [
    5276.233337402343,
    130
   ],
   "size": [
    212.38333740234376,
    106
   ],
   "flags": {},
   "order": 46,
   "mode": 0,
   "inputs": [
    {
     "name": "noise",
     "type": "NOISE",
     "link": 111
    },
    {
     "name": "guider",
     "type": "GUIDER",
     "link": 112
    },
    {
     "name": "sampler",
     "type": "SAMPLER",
     "link": 113
    },
    {
     "name": "sigmas",
     "type": "SIGMAS",
     "link": 114
    },
    {
     "name": "latent_image",
     "type": "LATENT",
     "link": 115
    }
   ],
   "outputs": [
    {
     "name": "output",
     "type": "LATENT",
     "links": [
      116
     ]
    },
    {
     "name": "denoised_output",
     "type": "LATENT",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SamplerCustomAdvanced",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 37,
   "type": "LTXVSeparateAVLatent",
   "pos": [
    5588.616674804686,
    130
   ],
   "size": [
    193.33333435058594,
    46
   ],
   "flags": {},
   "order": 47,
   "mode": 0,
   "inputs": [
    {
     "name": "av_latent",
     "type": "LATENT",
     "link": 116
    }
   ],
   "outputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "links": [
      134
     ]
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "links": [
      97
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVSeparateAVLatent",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 38,
   "type": "CreateVideo",
   "pos": [
    6184.950015258787,
    130
   ],
   "size": [
    270,
    78
   ],
   "flags": {},
   "order": 50,
   "mode": 0,
   "inputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "link": 118
    },
    {
     "name": "audio",
     "shape": 7,
     "type": "AUDIO",
     "link": 119
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "widget": {
      "name": "fps"
     },
     "link": 117
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      125
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CreateVideo",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    30
   ]
  },
  {
   "id": 39,
   "type": "LatentUpscaleModelLoader",
   "pos": [
    100,
    2296
   ],
   "size": [
    280.9166625976562,
    58
   ],
   "flags": {},
   "order": 6,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "LATENT_UPSCALE_MODEL",
     "type": "LATENT_UPSCALE_MODEL",
     "links": [
      83
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LatentUpscaleModelLoader",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
   ]
  },
  {
   "id": 40,
   "type": "PrimitiveInt",
   "pos": [
    1470,
    742
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 30,
   "mode": 0,
   "inputs": [
    {
     "name": "value",
     "type": "INT",
     "widget": {
      "name": "value"
     },
     "link": 120
    }
   ],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      89
     ]
    }
   ],
   "title": "Width",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    526344308052355,
    "randomize"
   ]
  },
  {
   "id": 41,
   "type": "CLIPTextEncode",
   "pos": [
    600,
    130
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 16,
   "mode": 0,
   "inputs": [
    {
     "name": "clip",
     "type": "CLIP",
     "link": 121
    }
   ],
   "outputs": [
    {
     "name": "CONDITIONING",
     "type": "CONDITIONING",
     "links": [
      104
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CLIPTextEncode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "pc game, console game, video game, cartoon, childish, ugly"
   ]
  },
  {
   "id": 42,
   "type": "CFGGuider",
   "pos": [
    1840,
    130
   ],
   "size": [
    270,
    98
   ],
   "flags": {},
   "order": 32,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 129
    },
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 123
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 124
    }
   ],
   "outputs": [
    {
     "name": "GUIDER",
     "type": "GUIDER",
     "links": [
      75
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CFGGuider",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    1
   ]
  },
  {
   "id": 44,
   "type": "CheckpointLoaderSimple",
   "pos": [
    100,
    2764
   ],
   "size": [
    270,
    98
   ],
   "flags": {},
   "order": 8,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "MODEL",
     "type": "MODEL",
     "links": [
      136
     ]
    },
    {
     "name": "CLIP",
     "type": "CLIP",
     "links": null
    },
    {
     "name": "VAE",
     "type": "VAE",
     "links": [
      84,
      85,
      94,
      135
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CheckpointLoaderSimple",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "sulphur_distil_nvfp4.safetensors"
   ]
  },
  {
   "id": 45,
   "type": "SaveVideo",
   "pos": [
    6554.950015258787,
    130
   ],
   "size": [
    270,
    368
   ],
   "flags": {},
   "order": 51,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 125
    }
   ],
   "outputs": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SaveVideo",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "video/Sulphur_i2v",
    "auto",
    "auto"
   ]
  },
  {
   "id": 47,
   "type": "LTXVScheduler",
   "pos": [
    3361.333334350586,
    130
   ],
   "size": [
    270,
    154
   ],
   "flags": {},
   "order": 38,
   "mode": 0,
   "inputs": [
    {
     "name": "latent",
     "shape": 7,
     "type": "LATENT",
     "link": 127
    }
   ],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": [
      77
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVScheduler",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    8,
    4,
    1.5,
    true,
    0.1
   ]
  },
  {
   "id": 58,
   "type": "ManualSigmas",
   "pos": [
    100,
    2992
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 9,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ManualSigmas",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "0.85, 0.7933, 0.68, 0.51, 0.2833, 0.0"
   ]
  },
  {
   "id": 65,
   "type": "ManualSigmas",
   "pos": [
    100,
    3180
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 10,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ManualSigmas",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "0.8, 0.55, 0.25, 0.0"
   ]
  },
  {
   "id": 68,
   "type": "ResizeImageResolution",
   "pos": [
    600,
    1332
   ],
   "size": [
    294.8833374023437,
    82
   ],
   "flags": {},
   "order": 19,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 131
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      88,
      132
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfyui-logicutils",
    "ver": "f77c699543b8f9977b24581af66ad026d340b663",
    "Node name for S&R": "ResizeImageResolution",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    1024,
    "NEAREST"
   ]
  },
  {
   "id": 69,
   "type": "GetImageSize",
   "pos": [
    1100,
    1186
   ],
   "size": [
    140,
    66
   ],
   "flags": {},
   "order": 25,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 132
    }
   ],
   "outputs": [
    {
     "name": "width",
     "type": "INT",
     "links": [
      120
     ]
    },
    {
     "name": "height",
     "type": "INT",
     "links": [
      100
     ]
    },
    {
     "name": "batch_size",
     "type": "INT",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "GetImageSize",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 70,
   "type": "ImageScaleDownBy",
   "pos": [
    1470,
    554
   ],
   "size": [
    270,
    58
   ],
   "flags": {},
   "order": 29,
   "mode": 0,
   "inputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "link": 133
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      95
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfyui-art-venture",
    "ver": "210dc072b1f103f91be18a33bdeb13ab315aaae5",
    "Node name for S&R": "ImageScaleDownBy",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    0.5
   ]
  },
  {
   "id": 73,
   "type": "VAEDecode",
   "pos": [
    5881.950009155272,
    130
   ],
   "size": [
    140,
    46
   ],
   "flags": {},
   "order": 48,
   "mode": 0,
   "inputs": [
    {
     "name": "samples",
     "type": "LATENT",
     "link": 134
    },
    {
     "name": "vae",
     "type": "VAE",
     "link": 135
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      118
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "VAEDecode",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": []
  },
  {
   "id": 26,
   "type": "PrimitiveInt",
   "pos": [
    100,
    1542
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 11,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      99
     ]
    }
   ],
   "title": "Frame Rate",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    24,
    "fixed"
   ]
  },
  {
   "id": 27,
   "type": "PrimitiveInt",
   "pos": [
    100,
    1754
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 12,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      93,
      107
     ]
    }
   ],
   "title": "Length",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    241,
    "fixed"
   ]
  },
  {
   "id": 2,
   "type": "RandomNoise",
   "pos": [
    100,
    342
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 13,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "NOISE",
     "type": "NOISE",
     "links": [
      74
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "RandomNoise",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    354250315970852,
    "randomize"
   ]
  },
  {
   "id": 67,
   "type": "LoadImage",
   "pos": [
    100,
    3368
   ],
   "size": [
    270,
    102
   ],
   "flags": {},
   "order": 14,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      131
     ]
    },
    {
     "name": "MASK",
     "type": "MASK",
     "links": null
    }
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LoadImage",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "your_image.png",
    "image"
   ]
  },
  {
   "id": 29,
   "type": "PrimitiveStringMultiline",
   "pos": [
    100,
    1966
   ],
   "size": [
    400,
    200
   ],
   "flags": {},
   "order": 15,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "STRING",
     "type": "STRING",
     "links": [
      101
     ]
    }
   ],
   "title": "Prompt",
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveStringMultiline",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "A woman in a red raincoat walks along a rain-soaked city street at night, neon signs reflecting in the puddles. She stops, turns toward the camera and smiles. Steady handheld camera, cinematic lighting, light rain and distant traffic sounds."
   ],
   "color": "#232",
   "bgcolor": "#353"
  },
  {
   "id": 74,
   "type": "PathchSageAttentionKJ",
   "pos": [
    600,
    1120
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 17,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 136
    }
   ],
   "outputs": [
    {
     "name": "MODEL",
     "type": "MODEL",
     "links": [
      137
     ]
    }
   ],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "PathchSageAttentionKJ",
    "ue_properties": {
     "widget_ue_connectable": {},
     "input_ue_unconnectable": {},
     "version": "7.8"
    }
   },
   "widgets_values": [
    "disabled",
    false
   ]
  },
  {
   "id": 75,
   "type": "Power Lora Loader (rgthree)",
   "pos": [
    600,
    790
   ],
   "size": [
    380,
    170
   ],
   "flags": {},
   "order": 18,
   "mode": 0,
   "title": "Your LoRAs (click + Add Lora)",
   "inputs": [
    {
     "dir": 3,
     "name": "model",
     "type": "MODEL",
     "link": 137
    },
    {
     "dir": 3,
     "name": "clip",
     "type": "CLIP",
     "link": null
    }
   ],
   "outputs": [
    {
     "dir": 4,
     "name": "MODEL",
     "shape": 3,
     "type": "MODEL",
     "links": [
      129,
      130
     ]
    },
    {
     "dir": 4,
     "name": "CLIP",
     "shape": 3,
     "type": "CLIP",
     "links": null
    }
   ],
   "properties": {
    "aux_id": "rgthree/rgthree-comfy",
    "Show Strengths": "Single Strength",
    "Match": ""
   },
   "color": "#223",
   "bgcolor": "#335",
   "widgets_values": [
    {},
    {
     "type": "PowerLoraLoaderHeaderWidget"
    },
    {},
    ""
   ]
  },
  {
   "id": 76,
   "type": "MarkdownNote",
   "pos": [
    -500,
    130
   ],
   "size": [
    520,
    420
   ],
   "flags": {},
   "order": 49,
   "mode": 0,
   "inputs": [],
   "outputs": [],
   "title": "How to use",
   "properties": {},
   "widgets_values": [
    "## Sulphur 2 image to video (distilled, NVFP4)\n\n1. Load your starting image in **Load Image**. Width and height come from the image (longest side 1024, generated at half size and then upscaled 2x).\n2. Write the prompt. Describe motion, camera and sound; the video has audio.\n3. **Length** is in frames at 24 fps: 121 = 5 s, 241 = 10 s. Keep it 8 times a number, plus 1.\n\nThe Sulphur look and the speed-up are built into the checkpoint, so there are no Sulphur or distill LoRAs. Add your own LoRAs in **Your LoRAs**; they apply to both passes. Every LoRA adds start-up time to the first run."
   ],
   "color": "#432",
   "bgcolor": "#653"
  }
 ],
 "links": [
  [
   69,
   14,
   0,
   3,
   0,
   "LATENT"
  ],
  [
   70,
   35,
   1,
   3,
   1,
   "LATENT"
  ],
  [
   72,
   10,
   0,
   8,
   1,
   "CONDITIONING"
  ],
  [
   73,
   10,
   1,
   8,
   2,
   "CONDITIONING"
  ],
  [
   74,
   2,
   0,
   9,
   0,
   "NOISE"
  ],
  [
   75,
   42,
   0,
   9,
   1,
   "GUIDER"
  ],
  [
   76,
   17,
   0,
   9,
   2,
   "SAMPLER"
  ],
  [
   77,
   47,
   0,
   9,
   3,
   "SIGMAS"
  ],
  [
   78,
   32,
   0,
   9,
   4,
   "LATENT"
  ],
  [
   79,
   31,
   0,
   10,
   0,
   "CONDITIONING"
  ],
  [
   80,
   31,
   1,
   10,
   1,
   "CONDITIONING"
  ],
  [
   81,
   35,
   0,
   10,
   2,
   "LATENT"
  ],
  [
   82,
   35,
   0,
   13,
   0,
   "LATENT"
  ],
  [
   83,
   39,
   0,
   13,
   1,
   "LATENT_UPSCALE_MODEL"
  ],
  [
   84,
   44,
   2,
   13,
   2,
   "VAE"
  ],
  [
   85,
   44,
   2,
   14,
   0,
   "VAE"
  ],
  [
   86,
   15,
   0,
   14,
   1,
   "IMAGE"
  ],
  [
   87,
   13,
   0,
   14,
   2,
   "LATENT"
  ],
  [
   88,
   68,
   0,
   15,
   0,
   "IMAGE"
  ],
  [
   89,
   40,
   0,
   18,
   0,
   "INT"
  ],
  [
   90,
   25,
   0,
   20,
   0,
   "INT"
  ],
  [
   91,
   18,
   1,
   21,
   0,
   "INT"
  ],
  [
   92,
   20,
   1,
   21,
   1,
   "INT"
  ],
  [
   93,
   27,
   0,
   21,
   2,
   "INT"
  ],
  [
   94,
   44,
   2,
   22,
   0,
   "VAE"
  ],
  [
   95,
   70,
   0,
   22,
   1,
   "IMAGE"
  ],
  [
   96,
   21,
   0,
   22,
   2,
   "LATENT"
  ],
  [
   97,
   37,
   1,
   23,
   0,
   "LATENT"
  ],
  [
   98,
   4,
   0,
   23,
   1,
   "VAE"
  ],
  [
   99,
   26,
   0,
   24,
   0,
   "INT"
  ],
  [
   100,
   69,
   1,
   25,
   0,
   "INT"
  ],
  [
   101,
   29,
   0,
   30,
   1,
   "STRING"
  ],
  [
   102,
   5,
   0,
   30,
   0,
   "CLIP"
  ],
  [
   103,
   30,
   0,
   31,
   0,
   "CONDITIONING"
  ],
  [
   104,
   41,
   0,
   31,
   1,
   "CONDITIONING"
  ],
  [
   105,
   22,
   0,
   32,
   0,
   "LATENT"
  ],
  [
   106,
   33,
   0,
   32,
   1,
   "LATENT"
  ],
  [
   107,
   27,
   0,
   33,
   1,
   "INT"
  ],
  [
   108,
   24,
   1,
   33,
   2,
   "INT"
  ],
  [
   109,
   4,
   0,
   33,
   0,
   "VAE"
  ],
  [
   110,
   9,
   0,
   35,
   0,
   "LATENT"
  ],
  [
   111,
   1,
   0,
   36,
   0,
   "NOISE"
  ],
  [
   112,
   8,
   0,
   36,
   1,
   "GUIDER"
  ],
  [
   113,
   6,
   0,
   36,
   2,
   "SAMPLER"
  ],
  [
   114,
   7,
   0,
   36,
   3,
   "SIGMAS"
  ],
  [
   115,
   3,
   0,
   36,
   4,
   "LATENT"
  ],
  [
   116,
   36,
   0,
   37,
   0,
   "LATENT"
  ],
  [
   117,
   24,
   0,
   38,
   2,
   "FLOAT"
  ],
  [
   118,
   73,
   0,
   38,
   0,
   "IMAGE"
  ],
  [
   119,
   23,
   0,
   38,
   1,
   "AUDIO"
  ],
  [
   120,
   69,
   0,
   40,
   0,
   "INT"
  ],
  [
   121,
   5,
   0,
   41,
   0,
   "CLIP"
  ],
  [
   123,
   31,
   0,
   42,
   1,
   "CONDITIONING"
  ],
  [
   124,
   31,
   1,
   42,
   2,
   "CONDITIONING"
  ],
  [
   125,
   38,
   0,
   45,
   0,
   "VIDEO"
  ],
  [
   127,
   32,
   0,
   47,
   0,
   "LATENT"
  ],
  [
   129,
   75,
   0,
   42,
   0,
   "MODEL"
  ],
  [
   130,
   75,
   0,
   8,
   0,
   "MODEL"
  ],
  [
   131,
   67,
   0,
   68,
   0,
   "IMAGE"
  ],
  [
   132,
   68,
   0,
   69,
   0,
   "IMAGE"
  ],
  [
   133,
   15,
   0,
   70,
   0,
   "IMAGE"
  ],
  [
   134,
   37,
   0,
   73,
   0,
   "LATENT"
  ],
  [
   135,
   44,
   2,
   73,
   1,
   "VAE"
  ],
  [
   136,
   44,
   0,
   74,
   0,
   "MODEL"
  ],
  [
   137,
   74,
   0,
   75,
   0,
   "MODEL"
  ]
 ],
 "groups": [],
 "config": {},
 "extra": {
  "ue_links": [],
  "ds": {
   "scale": 0.7110762169468995,
   "offset": [
    -4814.316727263041,
    516.1340178453138
   ]
  },
  "links_added_by_ue": [],
  "frontendVersion": "1.42.8",
  "VHS_latentpreview": false,
  "VHS_latentpreviewrate": 0,
  "VHS_MetadataImage": true,
  "VHS_KeepIntermediate": true
 },
 "version": 0.4
}
WORKFLOW_EOF_1
fi
log "Workflows are in the sidebar under Sulphur_NVFP4"

# --- 5. Extra ComfyUI startup options ----------------------------------------------
# The template's setup starts ComfyUI with a fixed command; add our options to it.
STARTUP_SCRIPT="${STARTUP_SCRIPT:-/app/startup_unix.sh}"
EXTRA_ARGS="${COMFY_EXTRA_ARGS---disable-pinned-memory}"
EXTRA_ARGS="$(echo "$EXTRA_ARGS" | xargs)"   # trim spaces
if [ -n "$EXTRA_ARGS" ] && [ -f "$STARTUP_SCRIPT" ]; then
  if grep -q "sulphur-extra-args" "$STARTUP_SCRIPT"; then
    log "ComfyUI startup options already added (container restart)"
  elif grep -q 'main.py --listen 0.0.0.0 --port 8188' "$STARTUP_SCRIPT"; then
    sed -i -e "s|main.py --listen 0.0.0.0 --port 8188|main.py --listen 0.0.0.0 --port 8188 $EXTRA_ARGS|" \
           -e "1a # sulphur-extra-args: ComfyUI start options added by sulphur-nvfp4.sh" "$STARTUP_SCRIPT"
    log "ComfyUI will start with: $EXTRA_ARGS"
  else
    log "WARNING: couldn't find ComfyUI's start line in $STARTUP_SCRIPT - extra options not added"
  fi
fi

# --- 6. Wait for the PyTorch upgrade before ComfyUI starts ------------------------
wait "$TORCH_PID" 2>/dev/null || true

if [ "$FAILED" -gt 0 ]; then
  log "DONE with $FAILED failed download(s) in $((SECONDS - START))s - see WARNING lines above."
else
  log "DONE - all downloads finished in $((SECONDS - START))s. Handing over to the template's setup."
fi
exit 0
