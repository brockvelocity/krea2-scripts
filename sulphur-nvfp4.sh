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
#   5. Adds workflows to ComfyUI's Workflows sidebar (Sulphur_NVFP4):
#      text to video and image to video (both with audio), a refine pass for
#      finished clips, and subtitle removal (if DOWNLOAD_SUBTITLE_REMOVER is on).
#   6. Adds extra ComfyUI startup options (default: --disable-pinned-memory).
#   7. Installs the SeedVR2 node + 3B model and adds a SeedVR2 restore workflow
#      (sharpens and cleans up finished clips). DOWNLOAD_SEEDVR2=false skips it.
#
# RunPod start command:
#   bash -c "for i in 1 2 3 4 5 6 7 8 9 10 11 12; do curl -fsSL <RAW_LINK> -o /tmp/sulphur-nvfp4.sh && break; echo 'Waiting for network to fetch setup script...'; sleep 5; done; bash /tmp/sulphur-nvfp4.sh; exec /app/startup_unix.sh"
#   (it retries for up to a minute, because the pod's network is sometimes not ready
#   in the first few seconds)
#
# Environment variables (set in the RunPod template). true/false switches:
#   DOWNLOAD_SULPHUR_DISTIL_NVFP4  default true   distilled checkpoint (needed by the workflows)
#   DOWNLOAD_SULPHUR_DEV_NVFP4     default false  full dev checkpoint (only for your own dev workflows)
#   DOWNLOAD_SEEDVR2               default true   SeedVR2 node, 3B model (~7 GB) and restore workflow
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
# Subtitle-removal IC-LoRA (LTX 2.3, from the LTX2.3-ICEdit-Insight set) for the
# LTX23_Remove_Subtitles workflow. DOWNLOAD_SUBTITLE_REMOVER=false skips it.
if is_true "${DOWNLOAD_SUBTITLE_REMOVER:-true}"; then
  HF_FILES+=("joyfox/LTX2.3-ICEdit-Insight|ltx2.3-ic-subtitles-remove-general.safetensors|loras")
fi

# SeedVR2 (restore/sharpen finished clips) for the SeedVR2_Restore_Video workflow.
# DOWNLOAD_SEEDVR2=false skips the models, the custom node and the workflow.
if is_true "${DOWNLOAD_SEEDVR2:-true}"; then
  HF_FILES+=("numz/SeedVR2_comfyUI|seedvr2_ema_3b_fp16.safetensors|SEEDVR2")
  HF_FILES+=("numz/SeedVR2_comfyUI|ema_vae_fp16.safetensors|SEEDVR2")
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
  #"https://civitai.red/api/download/models/3082662?fileId=2961952|loras" #DR34ML4Y
  "https://civitai.red/api/download/models/2849716?fileId=2735885|loras" #Enhancers
  #"https://civitai.red/api/download/models/2767135?fileId=2653360|loras" #Anal Insertion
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
from huggingface_hub import hf_hub_download, list_repo_files
repo, path, tok = os.environ["HF_DL_REPO"], os.environ["HF_DL_PATH"], os.environ.get("HF_TOKEN") or None
def get(p):
    return hf_hub_download(repo_id=repo, filename=p, local_dir=os.environ["HF_DL_DIR"], token=tok)
try:
    print(get(path))
except Exception as e:
    # Not at that path? Look for a file with the same name anywhere in the repo.
    try:
        name = path.rsplit("/", 1)[-1]
        hits = [f for f in list_repo_files(repo, token=tok) if f.rsplit("/", 1)[-1] == name and f != path]
        if not hits:
            raise e
        print(get(hits[0]))
    except Exception as e2:
        sys.stderr.write("download failed: %s\n" % e2); sys.exit(1)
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
    # PyTorch compiles some GPU routines on the fly (NVRTC). Its helper library
    # (libnvrtc-builtins) sits in the venv where the loader can't find it, which
    # breaks e.g. the audio encoder. Link it into a standard library folder.
    local f
    while IFS= read -r f; do
      ln -sf "$f" /usr/lib/x86_64-linux-gnu/ 2>/dev/null
    done < <(find "$(dirname "$(dirname "$py")")" -name 'libnvrtc-builtins*.so*' 2>/dev/null)
    "$py" - >>/tmp/torch-cu130.log 2>&1 <<'PY'
import torch
assert (torch.version.cuda or "").startswith("13"), torch.version.cuda
a = torch.randn(512, 512, device="cuda")
torch.cuda.synchronize()
print("GPU test ok:", torch.__version__, float((a @ a).sum()))
PY
  }
  nvrtc_test() {
    # A runtime-compiled routine, as used by the audio encoder (refine workflow).
    "$py" - >>/tmp/torch-cu130.log 2>&1 <<'PY'
import torch
c = torch.randn(1024, dtype=torch.complex64, device="cuda").abs()
torch.cuda.synchronize()
print("NVRTC test ok:", float(c.sum()))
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
    nvrtc_test || log "WARNING: PyTorch's runtime compiler (NVRTC) isn't working - video generation is fine, but workflows that read a video's audio (Refine, Remove Subtitles) may fail. Details in /tmp/torch-cu130.log."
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
 "last_node_id": 78,
 "last_link_id": 148,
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
     "link": 146
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 147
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
     "links": [
      148
     ]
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
     "link": 148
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
      141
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
      138
     ]
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "links": [
      139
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
     "link": 145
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
      81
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
     "link": 143
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 144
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
      135,
      140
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
    "LANCZOS"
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
      95,
      142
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
    "## Sulphur 2 image to video (distilled, NVFP4)\n\n1. Load your starting image in **Load Image**. The shape comes from the image. The number in **ResizeImageResolution** is a pixel budget, not the longest side: the output has about that number squared in pixels (generated at half size, then upscaled 2x). For a 2:3 portrait, 1024 gives about 832 x 1216 and 1280 gives 1024 x 1536.\n2. Write the prompt. Describe motion, camera and sound; the video has audio.\n3. **Length** is in frames at 24 fps: 121 = 5 s, 241 = 10 s. Keep it 8 times a number, plus 1.\n\nThe Sulphur look and the speed-up are built into the checkpoint, so there are no Sulphur or distill LoRAs. Add your own LoRAs in **Your LoRAs**; they apply to both passes. Every LoRA adds start-up time to the first run."
   ],
   "color": "#432",
   "bgcolor": "#653"
  },
  {
   "id": 77,
   "type": "LTXVAddGuide",
   "pos": [
    2710,
    330
   ],
   "size": [
    300,
    170
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "title": "Re-anchor face (Ctrl+B to turn off)",
   "color": "#322",
   "bgcolor": "#533",
   "inputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 138
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 139
    },
    {
     "name": "vae",
     "type": "VAE",
     "link": 140
    },
    {
     "name": "latent",
     "type": "LATENT",
     "link": 141
    },
    {
     "name": "image",
     "type": "IMAGE",
     "link": 142
    }
   ],
   "outputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "links": [
      143,
      146
     ]
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "links": [
      144,
      147
     ]
    },
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      145
     ]
    }
   ],
   "widgets_values": [
    -1,
    0.4
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVAddGuide"
   }
  },
  {
   "id": 78,
   "type": "MarkdownNote",
   "pos": [
    2710,
    540
   ],
   "size": [
    300,
    260
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "title": "Re-anchor face",
   "inputs": [],
   "outputs": [],
   "widgets_values": [
    "**Re-anchor face** shows the model your starting image again at the end of the clip, so the face can't wander far from it.\n\n- **strength**: 0.3 = gentle, 0.4 = default, 0.6 = strong. Too strong and the clip drifts back toward the starting pose at the end.\n- **frame_idx**: -1 = last frame. Use e.g. 64 to anchor in the middle of a 121-frame clip.\n- Off: select the red node and press **Ctrl+B** (Cmd+B on Mac)."
   ],
   "properties": {}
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
   81,
   35,
   0,
   10,
   2,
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
  ],
  [
   138,
   31,
   0,
   77,
   0,
   "CONDITIONING"
  ],
  [
   139,
   31,
   1,
   77,
   1,
   "CONDITIONING"
  ],
  [
   140,
   44,
   2,
   77,
   2,
   "VAE"
  ],
  [
   141,
   22,
   0,
   77,
   3,
   "LATENT"
  ],
  [
   142,
   70,
   0,
   77,
   4,
   "IMAGE"
  ],
  [
   143,
   77,
   0,
   42,
   1,
   "CONDITIONING"
  ],
  [
   144,
   77,
   1,
   42,
   2,
   "CONDITIONING"
  ],
  [
   145,
   77,
   2,
   32,
   0,
   "LATENT"
  ],
  [
   146,
   77,
   0,
   10,
   0,
   "CONDITIONING"
  ],
  [
   147,
   77,
   1,
   10,
   1,
   "CONDITIONING"
  ],
  [
   148,
   10,
   2,
   13,
   0,
   "LATENT"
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

if is_true "${DOWNLOAD_SUBTITLE_REMOVER:-true}" && [ ! -f "$APP_WORKFLOWS/LTX23_Remove_Subtitles.json" ]; then
cat > "$APP_WORKFLOWS/LTX23_Remove_Subtitles.json" <<'WORKFLOW_EOF_2'
{
 "id": "932a2506-ef72-494c-bc13-97865a260c37",
 "revision": 0,
 "last_node_id": 6006,
 "last_link_id": 13655,
 "nodes": [
  {
   "id": 5159,
   "type": "SaveVideo",
   "pos": [
    -1300,
    3830
   ],
   "size": [
    450,
    500
   ],
   "flags": {
    "collapsed": false
   },
   "order": 3,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 13598
    }
   ],
   "outputs": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.14.1"
   },
   "widgets_values": [
    "video/SubtitlesRemoved",
    "auto",
    "auto"
   ]
  },
  {
   "id": 5160,
   "type": "LoadVideo",
   "pos": [
    -2340,
    3830
   ],
   "size": [
    440,
    500
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      13638,
      13639,
      13640
     ]
    }
   ],
   "properties": {
    "Node name for S&R": "LoadVideo",
    "cnr_id": "comfy-core",
    "ver": "0.19.3"
   },
   "widgets_values": [
    "upload_your_video.mp4",
    "image"
   ],
   "color": "#232",
   "bgcolor": "#353"
  },
  {
   "id": 5161,
   "type": "3b019976-c705-40af-8f45-081975d72105",
   "pos": [
    -1800,
    3830
   ],
   "size": [
    400,
    500
   ],
   "flags": {},
   "order": 2,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 13638
    },
    {
     "name": "audio",
     "shape": 7,
     "type": "AUDIO",
     "link": 13600
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      13598,
      13618
     ]
    },
    {
     "label": "images",
     "name": "image",
     "type": "IMAGE",
     "links": []
    }
   ],
   "properties": {
    "proxyWidgets": [
     [
      "5091",
      "text"
     ],
     [
      "5058",
      "noise_seed"
     ],
     [
      "5087",
      "strength_model"
     ],
     [
      "5087",
      "lora_name"
     ],
     [
      "5084",
      "ckpt_name"
     ],
     [
      "5084",
      "text_encoder"
     ]
    ],
    "cnr_id": "comfy-core",
    "ver": "0.20.1"
   },
   "widgets_values": []
  },
  {
   "id": 5162,
   "type": "GetVideoComponents",
   "pos": [
    -2130,
    3670
   ],
   "size": [
    230,
    120
   ],
   "flags": {
    "collapsed": false
   },
   "order": 1,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 13639
    }
   ],
   "outputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "links": []
    },
    {
     "name": "audio",
     "type": "AUDIO",
     "links": [
      13600
     ]
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "links": []
    }
   ],
   "properties": {
    "Node name for S&R": "GetVideoComponents",
    "cnr_id": "comfy-core",
    "ver": "0.20.1"
   },
   "widgets_values": []
  },
  {
   "id": 5174,
   "type": "83cfc570-fff1-4869-8c43-d39ef189634b",
   "pos": [
    -1140,
    3600
   ],
   "size": [
    290,
    186.65625
   ],
   "flags": {},
   "order": 4,
   "mode": 0,
   "inputs": [
    {
     "label": "Before Video",
     "name": "video",
     "type": "VIDEO",
     "link": 13640
    },
    {
     "label": "After Video",
     "name": "video_1",
     "type": "VIDEO",
     "link": 13618
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      13620
     ]
    }
   ],
   "properties": {
    "proxyWidgets": [
     [
      "79",
      "direction"
     ],
     [
      "79",
      "match_image_size"
     ],
     [
      "79",
      "spacing_width"
     ],
     [
      "79",
      "spacing_color"
     ]
    ],
    "cnr_id": "comfy-core",
    "ver": "0.13.0"
   },
   "widgets_values": []
  },
  {
   "id": 5175,
   "type": "SaveVideo",
   "pos": [
    -750,
    3830
   ],
   "size": [
    460,
    690
   ],
   "flags": {
    "collapsed": false
   },
   "order": 5,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 13620
    }
   ],
   "outputs": [],
   "title": "Save Comparison Video",
   "properties": {},
   "widgets_values": [
    "video/SubtitlesRemoved_compare",
    "auto",
    "auto"
   ]
  },
  {
   "id": 5190,
   "type": "MarkdownNote",
   "pos": [
    -2340,
    3410
   ],
   "size": [
    520,
    380
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "inputs": [],
   "outputs": [],
   "title": "How to use",
   "properties": {},
   "widgets_values": [
    "## Remove subtitles (LTX 2.3 IC-LoRA)\n\n1. Upload your video in **Load Video**.\n2. Queue. You get the cleaned video plus a side-by-side comparison (top: original, bottom: cleaned).\n\n**How it works:** LTX regenerates the whole clip guided by your video, with the subtitle-removal IC-LoRA (strength 1.2). Your original audio is kept.\n\n**Models:** uses the Sulphur distilled checkpoint and the fp4 Gemma text encoder your template already downloads (the official template uses the 46 GB LTX 2.3 dev file instead). If results look off, the LoRA may prefer base LTX 2.3.\n\n**Size:** double-click the Video Generation node and change **Stage 1 size** (960 = about 1080p output, 640 = about 720p and faster).\n\n**Works best** when the text sits in one place and isn't huge. Check faces afterward: every frame is redrawn.\n\n**Missing (red) nodes?** The template's LTX nodes may be too old. Set SKIP_NODE_UPDATES=false in the template's environment variables and start a new pod."
   ],
   "color": "#432",
   "bgcolor": "#653"
  }
 ],
 "links": [
  [
   13598,
   5161,
   0,
   5159,
   0,
   "VIDEO"
  ],
  [
   13600,
   5162,
   1,
   5161,
   1,
   "AUDIO"
  ],
  [
   13618,
   5161,
   0,
   5174,
   1,
   "VIDEO"
  ],
  [
   13620,
   5174,
   0,
   5175,
   0,
   "VIDEO"
  ],
  [
   13638,
   5160,
   0,
   5161,
   0,
   "VIDEO"
  ],
  [
   13639,
   5160,
   0,
   5162,
   0,
   "VIDEO"
  ],
  [
   13640,
   5160,
   0,
   5174,
   0,
   "VIDEO"
  ]
 ],
 "groups": [],
 "definitions": {
  "subgraphs": [
   {
    "id": "3b019976-c705-40af-8f45-081975d72105",
    "version": 1,
    "state": {
     "lastGroupId": 151,
     "lastNodeId": 6006,
     "lastLinkId": 13655,
     "lastRerouteId": 95
    },
    "revision": 0,
    "config": {},
    "name": "Video Generation (LTX-2.3 Remove Subtitles)",
    "inputNode": {
     "id": -10,
     "bounding": [
      -5358,
      3403.4493759599845,
      128,
      108
     ]
    },
    "outputNode": {
     "id": -20,
     "bounding": [
      1590,
      3413.4493759599845,
      128,
      88
     ]
    },
    "inputs": [
     {
      "id": "791f9314-4157-4174-89b4-18da8847f5a3",
      "name": "video",
      "type": "VIDEO",
      "linkIds": [
       13440
      ],
      "localized_name": "video",
      "pos": [
       -5254,
       3427.4493759599845
      ]
     },
     {
      "id": "7712a284-e1da-49cb-8f7a-6e1c710d6c33",
      "name": "text",
      "type": "STRING",
      "linkIds": [
       13512
      ],
      "localized_name": "text",
      "pos": [
       -5254,
       3447.4493759599845
      ]
     },
     {
      "id": "1940f3f3-046d-4fa8-b410-4b9988936cc3",
      "name": "audio",
      "type": "AUDIO",
      "linkIds": [
       13558
      ],
      "pos": [
       -5254,
       3467.4493759599845
      ]
     }
    ],
    "outputs": [
     {
      "id": "d6d6f34e-5d37-4db5-a09c-3bf09c4d95a6",
      "name": "VIDEO",
      "type": "VIDEO",
      "linkIds": [
       13112
      ],
      "localized_name": "VIDEO",
      "pos": [
       1614,
       3437.4493759599845
      ]
     },
     {
      "id": "b8b966d8-1683-487a-ad34-2c364bde5d88",
      "name": "image",
      "type": "IMAGE",
      "linkIds": [
       13526
      ],
      "label": "images",
      "pos": [
       1614,
       3457.4493759599845
      ]
     }
    ],
    "widgets": [],
    "nodes": [
     {
      "id": 5057,
      "type": "CLIPTextEncode",
      "pos": [
       -3400,
       3710
      ],
      "size": [
       330,
       120
      ],
      "flags": {},
      "order": 12,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "clip",
        "name": "clip",
        "type": "CLIP",
        "link": 13369
       }
      ],
      "outputs": [
       {
        "localized_name": "CONDITIONING",
        "name": "CONDITIONING",
        "type": "CONDITIONING",
        "slot_index": 0,
        "links": [
         7652
        ]
       }
      ],
      "title": "CLIP Text Encode (Negative Prompt)",
      "properties": {
       "Node name for S&R": "CLIPTextEncode",
       "cnr_id": "comfy-core",
       "ver": "0.3.28"
      },
      "widgets_values": [
       "pc game, console game, video game, cartoon, childish, ugly"
      ],
      "color": "#322",
      "bgcolor": "#533"
     },
     {
      "id": 5058,
      "type": "RandomNoise",
      "pos": [
       -1610,
       3190
      ],
      "size": [
       280,
       90
      ],
      "flags": {},
      "order": 0,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "NOISE",
        "name": "NOISE",
        "type": "NOISE",
        "links": [
         13093
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "RandomNoise",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       858557846959350,
       "randomize"
      ],
      "color": "#232",
      "bgcolor": "#353"
     },
     {
      "id": 5059,
      "type": "LatentUpscaleModelLoader",
      "pos": [
       -4170,
       2840
      ],
      "size": [
       450,
       120
      ],
      "flags": {},
      "order": 1,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "LATENT_UPSCALE_MODEL",
        "name": "LATENT_UPSCALE_MODEL",
        "type": "LATENT_UPSCALE_MODEL",
        "links": [
         13336
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LatentUpscaleModelLoader",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       "ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
      ]
     },
     {
      "id": 5060,
      "type": "LTXVConditioning",
      "pos": [
       -3040,
       3450
      ],
      "size": [
       230,
       110
      ],
      "flags": {},
      "order": 14,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 7065
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 7652
       },
       {
        "localized_name": "frame_rate",
        "name": "frame_rate",
        "type": "FLOAT",
        "widget": {
         "name": "frame_rate"
        },
        "link": 13505
       }
      ],
      "outputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "slot_index": 0,
        "links": [
         13434
        ]
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "slot_index": 1,
        "links": [
         13435
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVConditioning",
       "cnr_id": "comfy-core",
       "ver": "0.3.28"
      },
      "widgets_values": [
       24
      ]
     },
     {
      "id": 5061,
      "type": "CFGGuider",
      "pos": [
       -1610,
       3330
      ],
      "size": [
       280,
       130
      ],
      "flags": {},
      "order": 15,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "model",
        "name": "model",
        "type": "MODEL",
        "link": 13454
       },
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13448
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13449
       }
      ],
      "outputs": [
       {
        "localized_name": "GUIDER",
        "name": "GUIDER",
        "type": "GUIDER",
        "links": [
         13089
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "CFGGuider",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       1
      ]
     },
     {
      "id": 5062,
      "type": "CreateVideo",
      "pos": [
       1250,
       3160
      ],
      "size": [
       270,
       110
      ],
      "flags": {},
      "order": 16,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "images",
        "name": "images",
        "type": "IMAGE",
        "link": 13420
       },
       {
        "localized_name": "audio",
        "name": "audio",
        "shape": 7,
        "type": "AUDIO",
        "link": 13558
       },
       {
        "localized_name": "fps",
        "name": "fps",
        "type": "FLOAT",
        "widget": {
         "name": "fps"
        },
        "link": 13506
       }
      ],
      "outputs": [
       {
        "localized_name": "VIDEO",
        "name": "VIDEO",
        "type": "VIDEO",
        "links": [
         13112
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "CreateVideo",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       30
      ]
     },
     {
      "id": 5063,
      "type": "KSamplerSelect",
      "pos": [
       -1610,
       3500
      ],
      "size": [
       280,
       90
      ],
      "flags": {},
      "order": 2,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "SAMPLER",
        "name": "SAMPLER",
        "type": "SAMPLER",
        "links": [
         13090
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "KSamplerSelect",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       "euler"
      ]
     },
     {
      "id": 5064,
      "type": "ManualSigmas",
      "pos": [
       -1610,
       3640
      ],
      "size": [
       280,
       110
      ],
      "flags": {},
      "order": 3,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "SIGMAS",
        "name": "SIGMAS",
        "type": "SIGMAS",
        "links": [
         13374
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "ManualSigmas",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       "1.0, 0.99375, 0.9875, 0.98125, 0.975, 0.909375, 0.725, 0.421875, 0.0"
      ]
     },
     {
      "id": 5065,
      "type": "LTXVEmptyLatentAudio",
      "pos": [
       -2310,
       3570
      ],
      "size": [
       310,
       150
      ],
      "flags": {
       "collapsed": false
      },
      "order": 17,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "audio_vae",
        "name": "audio_vae",
        "type": "VAE",
        "link": 13482
       },
       {
        "localized_name": "frames_number",
        "name": "frames_number",
        "type": "INT",
        "widget": {
         "name": "frames_number"
        },
        "link": 13511
       },
       {
        "localized_name": "frame_rate",
        "name": "frame_rate",
        "type": "INT",
        "widget": {
         "name": "frame_rate"
        },
        "link": 13424
       }
      ],
      "outputs": [
       {
        "localized_name": "Latent",
        "name": "Latent",
        "type": "LATENT",
        "links": [
         12457
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVEmptyLatentAudio",
       "cnr_id": "comfy-core",
       "ver": "0.3.64"
      },
      "widgets_values": [
       97,
       25,
       1
      ]
     },
     {
      "id": 5066,
      "type": "LTXVConcatAVLatent",
      "pos": [
       -1940,
       3570
      ],
      "size": [
       230,
       80
      ],
      "flags": {},
      "order": 18,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "video_latent",
        "name": "video_latent",
        "type": "LATENT",
        "link": 13445
       },
       {
        "localized_name": "audio_latent",
        "name": "audio_latent",
        "type": "LATENT",
        "link": 12457
       }
      ],
      "outputs": [
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "links": [
         13302
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVConcatAVLatent",
       "cnr_id": "comfy-core",
       "ver": "0.10.0"
      },
      "widgets_values": []
     },
     {
      "id": 5067,
      "type": "SamplerCustomAdvanced",
      "pos": [
       -1270,
       3330
      ],
      "size": [
       230,
       150
      ],
      "flags": {},
      "order": 19,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "noise",
        "name": "noise",
        "type": "NOISE",
        "link": 13093
       },
       {
        "localized_name": "guider",
        "name": "guider",
        "type": "GUIDER",
        "link": 13089
       },
       {
        "localized_name": "sampler",
        "name": "sampler",
        "type": "SAMPLER",
        "link": 13090
       },
       {
        "localized_name": "sigmas",
        "name": "sigmas",
        "type": "SIGMAS",
        "link": 13374
       },
       {
        "localized_name": "latent_image",
        "name": "latent_image",
        "type": "LATENT",
        "link": 13302
       }
      ],
      "outputs": [
       {
        "localized_name": "output",
        "name": "output",
        "type": "LATENT",
        "links": [
         13363
        ]
       },
       {
        "localized_name": "denoised_output",
        "name": "denoised_output",
        "type": "LATENT",
        "links": []
       }
      ],
      "properties": {
       "Node name for S&R": "SamplerCustomAdvanced",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": []
     },
     {
      "id": 5069,
      "type": "LTXVLatentUpsampler",
      "pos": [
       -660,
       3410
      ],
      "size": [
       230,
       120
      ],
      "flags": {},
      "order": 21,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "samples",
        "name": "samples",
        "type": "LATENT",
        "link": 13475
       },
       {
        "localized_name": "upscale_model",
        "name": "upscale_model",
        "type": "LATENT_UPSCALE_MODEL",
        "link": 13336
       },
       {
        "localized_name": "vae",
        "name": "vae",
        "type": "VAE",
        "link": 13495
       }
      ],
      "outputs": [
       {
        "localized_name": "LATENT",
        "name": "LATENT",
        "type": "LATENT",
        "links": [
         13463
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVLatentUpsampler",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": []
     },
     {
      "id": 5070,
      "type": "LTXVSeparateAVLatent",
      "pos": [
       -1260,
       3540
      ],
      "size": [
       230,
       80
      ],
      "flags": {},
      "order": 22,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "av_latent",
        "name": "av_latent",
        "type": "LATENT",
        "link": 13363
       }
      ],
      "outputs": [
       {
        "localized_name": "video_latent",
        "name": "video_latent",
        "type": "LATENT",
        "links": [
         13450
        ]
       },
       {
        "localized_name": "audio_latent",
        "name": "audio_latent",
        "type": "LATENT",
        "links": [
         13485
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVSeparateAVLatent",
       "cnr_id": "comfy-core",
       "ver": "0.10.0"
      },
      "widgets_values": []
     },
     {
      "id": 5071,
      "type": "LTXAddVideoICLoRAGuide",
      "pos": [
       -350,
       3410
      ],
      "size": [
       320,
       400
      ],
      "flags": {},
      "order": 23,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13460
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13461
       },
       {
        "localized_name": "vae",
        "name": "vae",
        "type": "VAE",
        "link": 13497
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "link": 13463
       },
       {
        "localized_name": "image",
        "name": "image",
        "type": "IMAGE",
        "link": 13465
       }
      ],
      "outputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "links": [
         13467,
         13486
        ]
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "links": [
         13468,
         13487
        ]
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "links": [
         13469
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXAddVideoICLoRAGuide",
       "cnr_id": "ComfyUI-LTXVideo",
       "aux_id": "Lightricks/ComfyUI-LTXVideo",
       "ver": "2acf7af8991f33b5cc06ec26753cb6e88e057d04"
      },
      "widgets_values": [
       0,
       1,
       1,
       "disabled",
       true,
       256,
       64
      ]
     },
     {
      "id": 5072,
      "type": "KSamplerSelect",
      "pos": [
       50,
       3440
      ],
      "size": [
       280,
       90
      ],
      "flags": {},
      "order": 4,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "SAMPLER",
        "name": "SAMPLER",
        "type": "SAMPLER",
        "links": [
         13330
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "KSamplerSelect",
       "cnr_id": "comfy-core",
       "ver": "0.3.71"
      },
      "widgets_values": [
       "euler"
      ]
     },
     {
      "id": 5073,
      "type": "SamplerCustomAdvanced",
      "pos": [
       410,
       3270
      ],
      "size": [
       230,
       150
      ],
      "flags": {},
      "order": 24,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "noise",
        "name": "noise",
        "type": "NOISE",
        "link": 13328
       },
       {
        "localized_name": "guider",
        "name": "guider",
        "type": "GUIDER",
        "link": 13329
       },
       {
        "localized_name": "sampler",
        "name": "sampler",
        "type": "SAMPLER",
        "link": 13330
       },
       {
        "localized_name": "sigmas",
        "name": "sigmas",
        "type": "SIGMAS",
        "link": 13375
       },
       {
        "localized_name": "latent_image",
        "name": "latent_image",
        "type": "LATENT",
        "link": 13332
       }
      ],
      "outputs": [
       {
        "localized_name": "output",
        "name": "output",
        "type": "LATENT",
        "links": [
         13362
        ]
       },
       {
        "localized_name": "denoised_output",
        "name": "denoised_output",
        "type": "LATENT",
        "links": []
       }
      ],
      "properties": {
       "Node name for S&R": "SamplerCustomAdvanced",
       "cnr_id": "comfy-core",
       "ver": "0.3.71"
      },
      "widgets_values": []
     },
     {
      "id": 5074,
      "type": "LTXVCropGuides",
      "pos": [
       680,
       3540
      ],
      "size": [
       230,
       100
      ],
      "flags": {},
      "order": 25,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13486
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13487
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "link": 13476
       }
      ],
      "outputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "links": null
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "links": null
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "links": [
         13477
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVCropGuides",
       "cnr_id": "comfy-core",
       "ver": "0.18.1"
      },
      "widgets_values": []
     },
     {
      "id": 5075,
      "type": "ManualSigmas",
      "pos": [
       50,
       3580
      ],
      "size": [
       300,
       110
      ],
      "flags": {},
      "order": 5,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "SIGMAS",
        "name": "SIGMAS",
        "type": "SIGMAS",
        "links": [
         13375
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "ManualSigmas",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       "0.909375, 0.725, 0.421875, 0.0"
      ]
     },
     {
      "id": 5076,
      "type": "CFGGuider",
      "pos": [
       50,
       3260
      ],
      "size": [
       230,
       130
      ],
      "flags": {},
      "order": 26,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "model",
        "name": "model",
        "type": "MODEL",
        "link": 13455
       },
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13467
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13468
       }
      ],
      "outputs": [
       {
        "localized_name": "GUIDER",
        "name": "GUIDER",
        "type": "GUIDER",
        "links": [
         13329
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "CFGGuider",
       "cnr_id": "comfy-core",
       "ver": "0.3.71"
      },
      "widgets_values": [
       1
      ]
     },
     {
      "id": 5077,
      "type": "LTXVConcatAVLatent",
      "pos": [
       50,
       3740
      ],
      "size": [
       270,
       80
      ],
      "flags": {},
      "order": 27,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "video_latent",
        "name": "video_latent",
        "type": "LATENT",
        "link": 13469
       },
       {
        "localized_name": "audio_latent",
        "name": "audio_latent",
        "type": "LATENT",
        "link": 13459
       }
      ],
      "outputs": [
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "links": [
         13332
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVConcatAVLatent",
       "cnr_id": "comfy-core",
       "ver": "0.5.1"
      },
      "widgets_values": []
     },
     {
      "id": 5078,
      "type": "RandomNoise",
      "pos": [
       50,
       3130
      ],
      "size": [
       250,
       90
      ],
      "flags": {
       "collapsed": false
      },
      "order": 6,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "NOISE",
        "name": "NOISE",
        "type": "NOISE",
        "links": [
         13328
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "RandomNoise",
       "cnr_id": "comfy-core",
       "ver": "0.3.71"
      },
      "widgets_values": [
       29,
       "fixed"
      ],
      "color": "#232",
      "bgcolor": "#353"
     },
     {
      "id": 5079,
      "type": "LTXVAudioVAEDecode",
      "pos": [
       950,
       3540
      ],
      "size": [
       250,
       80
      ],
      "flags": {},
      "order": 28,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "samples",
        "name": "samples",
        "type": "LATENT",
        "link": 13488
       },
       {
        "localized_name": "audio_vae",
        "name": "audio_vae",
        "type": "VAE",
        "link": 13275
       }
      ],
      "outputs": [
       {
        "localized_name": "Audio",
        "name": "Audio",
        "type": "AUDIO",
        "links": [
         13108
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVAudioVAEDecode",
       "cnr_id": "comfy-core",
       "ver": "0.3.64"
      },
      "widgets_values": []
     },
     {
      "id": 5080,
      "type": "LTXVSeparateAVLatent",
      "pos": [
       410,
       3540
      ],
      "size": [
       230,
       80
      ],
      "flags": {},
      "order": 29,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "av_latent",
        "name": "av_latent",
        "type": "LATENT",
        "link": 13362
       }
      ],
      "outputs": [
       {
        "localized_name": "video_latent",
        "name": "video_latent",
        "type": "LATENT",
        "links": [
         13476
        ]
       },
       {
        "localized_name": "audio_latent",
        "name": "audio_latent",
        "type": "LATENT",
        "links": [
         13488
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVSeparateAVLatent",
       "cnr_id": "comfy-core",
       "ver": "0.5.1"
      },
      "widgets_values": []
     },
     {
      "id": 5081,
      "type": "Note",
      "pos": [
       930,
       2870
      ],
      "size": [
       260,
       210
      ],
      "flags": {},
      "order": 7,
      "mode": 0,
      "inputs": [],
      "outputs": [],
      "properties": {},
      "widgets_values": [
       "Make sure to adjust the number of tiles and overlap to fit your hardware.\n(fewer tiles will result in faster execution, but will require more memory) "
      ],
      "color": "#432",
      "bgcolor": "#653"
     },
     {
      "id": 5082,
      "type": "LTXVCropGuides",
      "pos": [
       -990,
       3410
      ],
      "size": [
       230,
       110
      ],
      "flags": {},
      "order": 30,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13484
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13483
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "link": 13450
       }
      ],
      "outputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "links": [
         13456
        ]
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "links": [
         13457
        ]
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "links": [
         13475
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVCropGuides",
       "cnr_id": "comfy-core",
       "ver": "0.3.75"
      },
      "widgets_values": []
     },
     {
      "id": 5083,
      "type": "LTXVAudioVAEEncode",
      "pos": [
       -2150,
       3340
      ],
      "size": [
       230,
       80
      ],
      "flags": {},
      "order": 31,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "audio",
        "name": "audio",
        "type": "AUDIO",
        "link": 13470
       },
       {
        "label": "Audio VAE",
        "localized_name": "audio_vae",
        "name": "audio_vae",
        "type": "VAE",
        "link": 13437
       }
      ],
      "outputs": [
       {
        "localized_name": "Audio Latent",
        "name": "Audio Latent",
        "type": "LATENT",
        "links": [
         13429
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVAudioVAEEncode",
       "cnr_id": "comfy-core",
       "ver": "0.19.3"
      },
      "widgets_values": []
     },
     {
      "id": 5084,
      "type": "LTXAVTextEncoderLoader",
      "pos": [
       -4170,
       3450
      ],
      "size": [
       480,
       150
      ],
      "flags": {},
      "order": 8,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "CLIP",
        "name": "CLIP",
        "type": "CLIP",
        "links": [
         13368,
         13369
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXAVTextEncoderLoader",
       "cnr_id": "comfy-core",
       "ver": "0.14.1"
      },
      "widgets_values": [
       "gemma_3_12B_it_fp4_mixed.safetensors",
       "sulphur_distil_nvfp4.safetensors",
       "default"
      ]
     },
     {
      "id": 5085,
      "type": "CheckpointLoaderSimple",
      "pos": [
       -4620,
       3020
      ],
      "size": [
       430,
       160
      ],
      "flags": {},
      "order": 9,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "MODEL",
        "name": "MODEL",
        "type": "MODEL",
        "links": [
         13542
        ]
       },
       {
        "localized_name": "CLIP",
        "name": "CLIP",
        "type": "CLIP",
        "links": []
       },
       {
        "localized_name": "VAE",
        "name": "VAE",
        "type": "VAE",
        "links": [
         13492,
         13495,
         13496,
         13497
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "CheckpointLoaderSimple",
       "cnr_id": "comfy-core",
       "ver": "0.3.56"
      },
      "widgets_values": [
       "sulphur_distil_nvfp4.safetensors"
      ]
     },
     {
      "id": 5086,
      "type": "LTXVAudioVAELoader",
      "pos": [
       -4620,
       2840
      ],
      "size": [
       430,
       120
      ],
      "flags": {},
      "order": 10,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "localized_name": "Audio VAE",
        "name": "Audio VAE",
        "type": "VAE",
        "links": [
         13275,
         13437,
         13482
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVAudioVAELoader",
       "cnr_id": "comfy-core",
       "ver": "0.3.64"
      },
      "widgets_values": [
       "sulphur_distil_nvfp4.safetensors"
      ]
     },
     {
      "id": 5087,
      "type": "LTXICLoRALoaderModelOnly",
      "pos": [
       -4170,
       3220
      ],
      "size": [
       480,
       170
      ],
      "flags": {},
      "order": 13,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "model",
        "name": "model",
        "type": "MODEL",
        "link": 13542
       }
      ],
      "outputs": [
       {
        "localized_name": "model",
        "name": "model",
        "type": "MODEL",
        "links": [
         13454,
         13455
        ]
       },
       {
        "localized_name": "latent_downscale_factor",
        "name": "latent_downscale_factor",
        "type": "FLOAT",
        "links": []
       }
      ],
      "properties": {
       "Node name for S&R": "LTXICLoRALoaderModelOnly",
       "cnr_id": "ComfyUI-LTXVideo",
       "aux_id": "Lightricks/ComfyUI-LTXVideo",
       "ver": "2acf7af8991f33b5cc06ec26753cb6e88e057d04"
      },
      "widgets_values": [
       "ltx2.3-ic-subtitles-remove-general.safetensors",
       1.2
      ]
     },
     {
      "id": 5088,
      "type": "GetVideoComponents",
      "pos": [
       -4160,
       3850
      ],
      "size": [
       230,
       100
      ],
      "flags": {},
      "order": 32,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "video",
        "name": "video",
        "type": "VIDEO",
        "link": 13440
       }
      ],
      "outputs": [
       {
        "localized_name": "images",
        "name": "images",
        "type": "IMAGE",
        "links": [
         13442,
         13472,
         13647
        ]
       },
       {
        "localized_name": "audio",
        "name": "audio",
        "type": "AUDIO",
        "links": [
         13470
        ]
       },
       {
        "localized_name": "fps",
        "name": "fps",
        "type": "FLOAT",
        "links": [
         13505,
         13506,
         13507
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "GetVideoComponents",
       "cnr_id": "comfy-core",
       "ver": "0.18.1"
      },
      "widgets_values": []
     },
     {
      "id": 5090,
      "type": "LTXVTiledVAEDecode",
      "pos": [
       930,
       3160
      ],
      "size": [
       270,
       290
      ],
      "flags": {},
      "order": 34,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "vae",
        "name": "vae",
        "type": "VAE",
        "link": 13496
       },
       {
        "localized_name": "latents",
        "name": "latents",
        "type": "LATENT",
        "link": 13477
       }
      ],
      "outputs": [
       {
        "localized_name": "image",
        "name": "image",
        "type": "IMAGE",
        "links": [
         13420,
         13526
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVTiledVAEDecode",
       "cnr_id": "ComfyUI-LTXVideo",
       "aux_id": "Lightricks/ComfyUI-LTXVideo",
       "ver": "2acf7af8991f33b5cc06ec26753cb6e88e057d04"
      },
      "widgets_values": [
       2,
       2,
       6,
       false,
       "auto",
       "auto"
      ]
     },
     {
      "id": 5091,
      "type": "CLIPTextEncode",
      "pos": [
       -3390,
       3450
      ],
      "size": [
       310,
       210
      ],
      "flags": {},
      "order": 35,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "clip",
        "name": "clip",
        "type": "CLIP",
        "link": 13368
       },
       {
        "localized_name": "text",
        "name": "text",
        "type": "STRING",
        "widget": {
         "name": "text"
        },
        "link": 13512
       }
      ],
      "outputs": [
       {
        "localized_name": "CONDITIONING",
        "name": "CONDITIONING",
        "type": "CONDITIONING",
        "slot_index": 0,
        "links": [
         7065
        ]
       }
      ],
      "title": "CLIP Text Encode (Positive Prompt)",
      "properties": {
       "Node name for S&R": "CLIPTextEncode",
       "cnr_id": "comfy-core",
       "ver": "0.3.28"
      },
      "widgets_values": [
       "Remove subtitles, captions, and related text occlusions from the video, restoring a clean and natural underlying image."
      ],
      "color": "#232",
      "bgcolor": "#353"
     },
     {
      "id": 5092,
      "type": "MarkdownNote",
      "pos": [
       -5170,
       2840
      ],
      "size": [
       520,
       210
      ],
      "flags": {},
      "order": 11,
      "mode": 0,
      "inputs": [],
      "outputs": [],
      "properties": {},
      "widgets_values": [
       "Size: set 'Stage 1 long side' (960 by default). The shape comes from your video; stage 1 runs at that long side, and stage 2 doubles it. 960 gives about 1920 x 1088 (or 1088 x 1920 portrait); 640 gives about 1280 x 720 and runs much faster. Sizes are rounded to multiples of 32."
      ],
      "color": "#432",
      "bgcolor": "#653",
      "title": "Size"
     },
     {
      "id": 5093,
      "type": "EmptyLTXVLatentVideo",
      "pos": [
       -2590,
       3570
      ],
      "size": [
       230,
       200
      ],
      "flags": {},
      "order": 36,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "length",
        "name": "length",
        "type": "INT",
        "widget": {
         "name": "length"
        },
        "link": 13510
       },
       {
        "name": "width",
        "type": "INT",
        "widget": {
         "name": "width"
        },
        "link": 13645
       },
       {
        "name": "height",
        "type": "INT",
        "widget": {
         "name": "height"
        },
        "link": 13646
       }
      ],
      "outputs": [
       {
        "localized_name": "LATENT",
        "name": "LATENT",
        "type": "LATENT",
        "links": [
         13446
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "EmptyLTXVLatentVideo",
       "cnr_id": "comfy-core",
       "ver": "0.3.43"
      },
      "widgets_values": [
       960,
       544,
       121,
       1
      ]
     },
     {
      "id": 5094,
      "type": "LTXAddVideoICLoRAGuide",
      "pos": [
       -2570,
       3130
      ],
      "size": [
       350,
       400
      ],
      "flags": {
       "collapsed": false
      },
      "order": 37,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13434
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13435
       },
       {
        "localized_name": "vae",
        "name": "vae",
        "type": "VAE",
        "link": 13492
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "link": 13446
       },
       {
        "localized_name": "image",
        "name": "image",
        "type": "IMAGE",
        "link": 13481
       }
      ],
      "outputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "links": [
         13427,
         13484
        ]
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "links": [
         13428,
         13483
        ]
       },
       {
        "localized_name": "latent",
        "name": "latent",
        "type": "LATENT",
        "links": [
         13445
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXAddVideoICLoRAGuide",
       "cnr_id": "ComfyUI-LTXVideo",
       "aux_id": "Lightricks/ComfyUI-LTXVideo",
       "ver": "2acf7af8991f33b5cc06ec26753cb6e88e057d04"
      },
      "widgets_values": [
       0,
       1,
       1,
       "disabled",
       true,
       256,
       64
      ]
     },
     {
      "id": 5095,
      "type": "LTXFloatToInt",
      "pos": [
       -2550,
       3820
      ],
      "size": [
       230,
       40
      ],
      "flags": {
       "collapsed": true
      },
      "order": 38,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "a",
        "name": "a",
        "type": "FLOAT",
        "widget": {
         "name": "a"
        },
        "link": 13507
       }
      ],
      "outputs": [
       {
        "localized_name": "INT",
        "name": "INT",
        "type": "INT",
        "links": [
         13424
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXFloatToInt",
       "cnr_id": "ComfyUI-LTXVideo",
       "aux_id": "Lightricks/ComfyUI-LTXVideo",
       "ver": "2acf7af8991f33b5cc06ec26753cb6e88e057d04"
      },
      "widgets_values": [
       0
      ]
     },
     {
      "id": 5096,
      "type": "GetImageSizeAndCount",
      "pos": [
       -3680,
       4030
      ],
      "size": [
       230,
       150
      ],
      "flags": {},
      "order": 39,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "image",
        "name": "image",
        "type": "IMAGE",
        "link": 13504
       }
      ],
      "outputs": [
       {
        "localized_name": "image",
        "name": "image",
        "type": "IMAGE",
        "links": null
       },
       {
        "label": "960 width",
        "localized_name": "width",
        "name": "width",
        "type": "INT",
        "links": null
       },
       {
        "label": "544 height",
        "localized_name": "height",
        "name": "height",
        "type": "INT",
        "links": null
       },
       {
        "label": "122 count",
        "localized_name": "count",
        "name": "count",
        "type": "INT",
        "links": [
         13508
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "GetImageSizeAndCount",
       "cnr_id": "comfyui-kjnodes",
       "aux_id": "kijai/ComfyUI-KJNodes",
       "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55"
      },
      "widgets_values": []
     },
     {
      "id": 5097,
      "type": "ComfyMathExpression",
      "pos": [
       -3430,
       4030
      ],
      "size": [
       230,
       170
      ],
      "flags": {},
      "order": 40,
      "mode": 0,
      "inputs": [
       {
        "label": "a",
        "localized_name": "values.a",
        "name": "values.a",
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13508
       },
       {
        "label": "b",
        "localized_name": "values.b",
        "name": "values.b",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": null
       }
      ],
      "outputs": [
       {
        "localized_name": "FLOAT",
        "name": "FLOAT",
        "type": "FLOAT",
        "links": null
       },
       {
        "localized_name": "INT",
        "name": "INT",
        "type": "INT",
        "links": [
         13510,
         13511
        ]
       },
       {
        "localized_name": "BOOL",
        "name": "BOOL",
        "type": "BOOLEAN",
        "links": null
       }
      ],
      "properties": {
       "Node name for S&R": "ComfyMathExpression",
       "cnr_id": "comfy-core",
       "ver": "0.20.1"
      },
      "widgets_values": [
       "(int((a - 1) / 8)) * 8 + 1"
      ]
     },
     {
      "id": 5098,
      "type": "LTXVSetAudioRefTokens",
      "pos": [
       -1910,
       3160
      ],
      "size": [
       230,
       120
      ],
      "flags": {},
      "order": 41,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13427
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13428
       },
       {
        "localized_name": "audio_latent",
        "name": "audio_latent",
        "type": "LATENT",
        "link": 13429
       }
      ],
      "outputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "links": [
         13448
        ]
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "links": [
         13449
        ]
       },
       {
        "localized_name": "frozen_audio",
        "name": "frozen_audio",
        "type": "LATENT",
        "links": null
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVSetAudioRefTokens",
       "cnr_id": "ComfyUI-LTXVideo",
       "aux_id": "Lightricks/ComfyUI-LTXVideo",
       "ver": "229437c6b65796d6a7a63ae34be2bd5ba31fa543"
      },
      "widgets_values": []
     },
     {
      "id": 5099,
      "type": "LTXVSetAudioRefTokens",
      "pos": [
       -660,
       3190
      ],
      "size": [
       230,
       120
      ],
      "flags": {},
      "order": 42,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "link": 13456
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "link": 13457
       },
       {
        "localized_name": "audio_latent",
        "name": "audio_latent",
        "type": "LATENT",
        "link": 13485
       }
      ],
      "outputs": [
       {
        "localized_name": "positive",
        "name": "positive",
        "type": "CONDITIONING",
        "links": [
         13460
        ]
       },
       {
        "localized_name": "negative",
        "name": "negative",
        "type": "CONDITIONING",
        "links": [
         13461
        ]
       },
       {
        "localized_name": "frozen_audio",
        "name": "frozen_audio",
        "type": "LATENT",
        "links": [
         13459
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "LTXVSetAudioRefTokens",
       "cnr_id": "ComfyUI-LTXVideo",
       "aux_id": "Lightricks/ComfyUI-LTXVideo",
       "ver": "229437c6b65796d6a7a63ae34be2bd5ba31fa543"
      },
      "widgets_values": []
     },
     {
      "id": 5089,
      "type": "ImageResizeKJv2",
      "pos": [
       -4160,
       4000
      ],
      "size": [
       270,
       336
      ],
      "flags": {},
      "order": 33,
      "mode": 0,
      "inputs": [
       {
        "name": "image",
        "type": "IMAGE",
        "link": 13442
       },
       {
        "name": "mask",
        "shape": 7,
        "type": "MASK",
        "link": null
       },
       {
        "name": "width",
        "type": "INT",
        "widget": {
         "name": "width"
        },
        "link": 13654
       },
       {
        "name": "height",
        "type": "INT",
        "widget": {
         "name": "height"
        },
        "link": 13655
       }
      ],
      "outputs": [
       {
        "name": "IMAGE",
        "type": "IMAGE",
        "links": [
         13481,
         13504
        ]
       },
       {
        "name": "width",
        "type": "INT",
        "links": [
         13641,
         13645
        ]
       },
       {
        "name": "height",
        "type": "INT",
        "links": [
         13642,
         13646
        ]
       },
       {
        "name": "mask",
        "type": "MASK",
        "links": null
       }
      ],
      "title": "Stage 1 resize (size set by Stage 1 long side)",
      "properties": {
       "aux_id": "kijai/ComfyUI-KJNodes",
       "Node name for S&R": "ImageResizeKJv2"
      },
      "widgets_values": [
       960,
       960,
       "lanczos",
       "stretch",
       "0, 0, 0",
       "center",
       32,
       "cpu"
      ],
      "color": "#233",
      "bgcolor": "#355"
     },
     {
      "id": 5068,
      "type": "ImageResizeKJv2",
      "pos": [
       -660,
       3620
      ],
      "size": [
       270,
       336
      ],
      "flags": {},
      "order": 20,
      "mode": 0,
      "inputs": [
       {
        "name": "image",
        "type": "IMAGE",
        "link": 13472
       },
       {
        "name": "mask",
        "shape": 7,
        "type": "MASK",
        "link": null
       },
       {
        "name": "width",
        "type": "INT",
        "widget": {
         "name": "width"
        },
        "link": 13643
       },
       {
        "name": "height",
        "type": "INT",
        "widget": {
         "name": "height"
        },
        "link": 13644
       }
      ],
      "outputs": [
       {
        "name": "IMAGE",
        "type": "IMAGE",
        "links": [
         13465
        ]
       },
       {
        "name": "width",
        "type": "INT",
        "links": []
       },
       {
        "name": "height",
        "type": "INT",
        "links": []
       },
       {
        "name": "mask",
        "type": "MASK",
        "links": null
       }
      ],
      "title": "Stage 2 size (2x stage 1, automatic)",
      "properties": {
       "aux_id": "kijai/ComfyUI-KJNodes",
       "Node name for S&R": "ImageResizeKJv2"
      },
      "widgets_values": [
       1920,
       1088,
       "lanczos",
       "stretch",
       "0, 0, 0",
       "center",
       32,
       "cpu"
      ],
      "color": "#233",
      "bgcolor": "#355"
     },
     {
      "id": 6001,
      "type": "ComfyMathExpression",
      "pos": [
       -920,
       3360
      ],
      "size": [
       220,
       120
      ],
      "flags": {},
      "order": 10,
      "mode": 0,
      "inputs": [
       {
        "label": "a",
        "name": "values.a",
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13641
       },
       {
        "label": "b",
        "name": "values.b",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": null
       }
      ],
      "outputs": [
       {
        "name": "FLOAT",
        "type": "FLOAT",
        "links": []
       },
       {
        "name": "INT",
        "type": "INT",
        "links": [
         13643
        ]
       },
       {
        "name": "BOOL",
        "type": "BOOLEAN",
        "links": []
       }
      ],
      "title": "width x2",
      "properties": {
       "cnr_id": "comfy-core",
       "Node name for S&R": "ComfyMathExpression"
      },
      "widgets_values": [
       "a * 2"
      ]
     },
     {
      "id": 6002,
      "type": "ComfyMathExpression",
      "pos": [
       -920,
       3490
      ],
      "size": [
       220,
       120
      ],
      "flags": {},
      "order": 10,
      "mode": 0,
      "inputs": [
       {
        "label": "a",
        "name": "values.a",
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13642
       },
       {
        "label": "b",
        "name": "values.b",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": null
       }
      ],
      "outputs": [
       {
        "name": "FLOAT",
        "type": "FLOAT",
        "links": []
       },
       {
        "name": "INT",
        "type": "INT",
        "links": [
         13644
        ]
       },
       {
        "name": "BOOL",
        "type": "BOOLEAN",
        "links": []
       }
      ],
      "title": "height x2",
      "properties": {
       "cnr_id": "comfy-core",
       "Node name for S&R": "ComfyMathExpression"
      },
      "widgets_values": [
       "a * 2"
      ]
     },
     {
      "id": 6003,
      "type": "GetImageSizeAndCount",
      "pos": [
       -4720,
       3700
      ],
      "size": [
       220,
       100
      ],
      "flags": {},
      "order": 5,
      "mode": 0,
      "inputs": [
       {
        "name": "image",
        "type": "IMAGE",
        "link": 13647
       }
      ],
      "outputs": [
       {
        "name": "image",
        "type": "IMAGE",
        "links": []
       },
       {
        "name": "width",
        "type": "INT",
        "links": [
         13648,
         13651
        ]
       },
       {
        "name": "height",
        "type": "INT",
        "links": [
         13649,
         13652
        ]
       },
       {
        "name": "count",
        "type": "INT",
        "links": []
       }
      ],
      "title": "Source size",
      "properties": {
       "aux_id": "kijai/ComfyUI-KJNodes",
       "Node name for S&R": "GetImageSizeAndCount"
      },
      "widgets_values": []
     },
     {
      "id": 6004,
      "type": "PrimitiveInt",
      "pos": [
       -4720,
       3840
      ],
      "size": [
       260,
       90
      ],
      "flags": {},
      "order": 5,
      "mode": 0,
      "inputs": [],
      "outputs": [
       {
        "name": "INT",
        "type": "INT",
        "links": [
         13650,
         13653
        ]
       }
      ],
      "title": "Stage 1 long side (960 = ~1080p output, 640 = ~720p)",
      "properties": {
       "cnr_id": "comfy-core",
       "Node name for S&R": "PrimitiveInt"
      },
      "widgets_values": [
       960,
       "fixed"
      ],
      "color": "#322",
      "bgcolor": "#533"
     },
     {
      "id": 6005,
      "type": "ComfyMathExpression",
      "pos": [
       -4440,
       3700
      ],
      "size": [
       300,
       140
      ],
      "flags": {},
      "order": 6,
      "mode": 0,
      "inputs": [
       {
        "label": "a",
        "name": "values.a",
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13648
       },
       {
        "label": "b",
        "name": "values.b",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13649
       },
       {
        "label": "c",
        "name": "values.c",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13650
       }
      ],
      "outputs": [
       {
        "name": "FLOAT",
        "type": "FLOAT",
        "links": []
       },
       {
        "name": "INT",
        "type": "INT",
        "links": [
         13654
        ]
       },
       {
        "name": "BOOL",
        "type": "BOOLEAN",
        "links": []
       }
      ],
      "title": "Stage 1 width",
      "properties": {
       "cnr_id": "comfy-core",
       "Node name for S&R": "ComfyMathExpression"
      },
      "widgets_values": [
       "round(a * c / max(a, b) / 32) * 32"
      ]
     },
     {
      "id": 6006,
      "type": "ComfyMathExpression",
      "pos": [
       -4440,
       3860
      ],
      "size": [
       300,
       140
      ],
      "flags": {},
      "order": 6,
      "mode": 0,
      "inputs": [
       {
        "label": "a",
        "name": "values.a",
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13651
       },
       {
        "label": "b",
        "name": "values.b",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13652
       },
       {
        "label": "c",
        "name": "values.c",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13653
       }
      ],
      "outputs": [
       {
        "name": "FLOAT",
        "type": "FLOAT",
        "links": []
       },
       {
        "name": "INT",
        "type": "INT",
        "links": [
         13655
        ]
       },
       {
        "name": "BOOL",
        "type": "BOOLEAN",
        "links": []
       }
      ],
      "title": "Stage 1 height",
      "properties": {
       "cnr_id": "comfy-core",
       "Node name for S&R": "ComfyMathExpression"
      },
      "widgets_values": [
       "round(b * c / max(a, b) / 32) * 32"
      ]
     }
    ],
    "groups": [
     {
      "id": 54,
      "title": "Set prompts     -> use API Text Encode for more memory efficient run",
      "bounding": [
       -3630,
       3060,
       951.3749571995722,
       781.2255855466248
      ],
      "color": "#3f789e",
      "flags": {}
     },
     {
      "id": 106,
      "title": "Preprocess",
      "bounding": [
       -2600,
       3070,
       901.2675948537758,
       767.8359367272315
      ],
      "color": "#3f789e",
      "flags": {}
     },
     {
      "id": 110,
      "title": "Load Models",
      "bounding": [
       -4630,
       2770,
       960,
       602.65625
      ],
      "color": "#3f789e",
      "flags": {}
     },
     {
      "id": 147,
      "title": "Generate Low Resolution",
      "bounding": [
       -1620,
       3120,
       870,
       640.0002841117071
      ],
      "color": "#b58b2a",
      "flags": {}
     },
     {
      "id": 150,
      "title": "Decode",
      "bounding": [
       920,
       3090,
       610,
       540
      ],
      "color": "#b58b2a",
      "flags": {}
     },
     {
      "id": 151,
      "title": "Generate High Resolution",
      "bounding": [
       -700,
       3090,
       1543.063078739718,
       721.4021500376444
      ],
      "color": "#b58b2a",
      "flags": {}
     }
    ],
    "links": [
     {
      "id": 13369,
      "origin_id": 5084,
      "origin_slot": 0,
      "target_id": 5057,
      "target_slot": 0,
      "type": "CLIP"
     },
     {
      "id": 7065,
      "origin_id": 5091,
      "origin_slot": 0,
      "target_id": 5060,
      "target_slot": 0,
      "type": "CONDITIONING"
     },
     {
      "id": 7652,
      "origin_id": 5057,
      "origin_slot": 0,
      "target_id": 5060,
      "target_slot": 1,
      "type": "CONDITIONING"
     },
     {
      "id": 13505,
      "origin_id": 5088,
      "origin_slot": 2,
      "target_id": 5060,
      "target_slot": 2,
      "type": "FLOAT",
      "parentId": 88
     },
     {
      "id": 13454,
      "origin_id": 5087,
      "origin_slot": 0,
      "target_id": 5061,
      "target_slot": 0,
      "type": "MODEL",
      "parentId": 3
     },
     {
      "id": 13448,
      "origin_id": 5098,
      "origin_slot": 0,
      "target_id": 5061,
      "target_slot": 1,
      "type": "CONDITIONING"
     },
     {
      "id": 13449,
      "origin_id": 5098,
      "origin_slot": 1,
      "target_id": 5061,
      "target_slot": 2,
      "type": "CONDITIONING"
     },
     {
      "id": 13420,
      "origin_id": 5090,
      "origin_slot": 0,
      "target_id": 5062,
      "target_slot": 0,
      "type": "IMAGE"
     },
     {
      "id": 13506,
      "origin_id": 5088,
      "origin_slot": 2,
      "target_id": 5062,
      "target_slot": 2,
      "type": "FLOAT",
      "parentId": 43
     },
     {
      "id": 13482,
      "origin_id": 5086,
      "origin_slot": 0,
      "target_id": 5065,
      "target_slot": 0,
      "type": "VAE",
      "parentId": 60
     },
     {
      "id": 13511,
      "origin_id": 5097,
      "origin_slot": 1,
      "target_id": 5065,
      "target_slot": 1,
      "type": "INT",
      "parentId": 90
     },
     {
      "id": 13424,
      "origin_id": 5095,
      "origin_slot": 0,
      "target_id": 5065,
      "target_slot": 2,
      "type": "INT"
     },
     {
      "id": 13445,
      "origin_id": 5094,
      "origin_slot": 2,
      "target_id": 5066,
      "target_slot": 0,
      "type": "LATENT"
     },
     {
      "id": 12457,
      "origin_id": 5065,
      "origin_slot": 0,
      "target_id": 5066,
      "target_slot": 1,
      "type": "LATENT"
     },
     {
      "id": 13093,
      "origin_id": 5058,
      "origin_slot": 0,
      "target_id": 5067,
      "target_slot": 0,
      "type": "NOISE"
     },
     {
      "id": 13089,
      "origin_id": 5061,
      "origin_slot": 0,
      "target_id": 5067,
      "target_slot": 1,
      "type": "GUIDER"
     },
     {
      "id": 13090,
      "origin_id": 5063,
      "origin_slot": 0,
      "target_id": 5067,
      "target_slot": 2,
      "type": "SAMPLER"
     },
     {
      "id": 13374,
      "origin_id": 5064,
      "origin_slot": 0,
      "target_id": 5067,
      "target_slot": 3,
      "type": "SIGMAS"
     },
     {
      "id": 13302,
      "origin_id": 5066,
      "origin_slot": 0,
      "target_id": 5067,
      "target_slot": 4,
      "type": "LATENT",
      "parentId": 34
     },
     {
      "id": 13472,
      "origin_id": 5088,
      "origin_slot": 0,
      "target_id": 5068,
      "target_slot": 0,
      "type": "IMAGE",
      "parentId": 47
     },
     {
      "id": 13475,
      "origin_id": 5082,
      "origin_slot": 2,
      "target_id": 5069,
      "target_slot": 0,
      "type": "LATENT"
     },
     {
      "id": 13336,
      "origin_id": 5059,
      "origin_slot": 0,
      "target_id": 5069,
      "target_slot": 1,
      "type": "LATENT_UPSCALE_MODEL",
      "parentId": 45
     },
     {
      "id": 13495,
      "origin_id": 5085,
      "origin_slot": 2,
      "target_id": 5069,
      "target_slot": 2,
      "type": "VAE",
      "parentId": 17
     },
     {
      "id": 13363,
      "origin_id": 5067,
      "origin_slot": 0,
      "target_id": 5070,
      "target_slot": 0,
      "type": "LATENT"
     },
     {
      "id": 13460,
      "origin_id": 5099,
      "origin_slot": 0,
      "target_id": 5071,
      "target_slot": 0,
      "type": "CONDITIONING"
     },
     {
      "id": 13461,
      "origin_id": 5099,
      "origin_slot": 1,
      "target_id": 5071,
      "target_slot": 1,
      "type": "CONDITIONING"
     },
     {
      "id": 13497,
      "origin_id": 5085,
      "origin_slot": 2,
      "target_id": 5071,
      "target_slot": 2,
      "type": "VAE",
      "parentId": 83
     },
     {
      "id": 13463,
      "origin_id": 5069,
      "origin_slot": 0,
      "target_id": 5071,
      "target_slot": 3,
      "type": "LATENT"
     },
     {
      "id": 13465,
      "origin_id": 5068,
      "origin_slot": 0,
      "target_id": 5071,
      "target_slot": 4,
      "type": "IMAGE"
     },
     {
      "id": 13328,
      "origin_id": 5078,
      "origin_slot": 0,
      "target_id": 5073,
      "target_slot": 0,
      "type": "NOISE"
     },
     {
      "id": 13329,
      "origin_id": 5076,
      "origin_slot": 0,
      "target_id": 5073,
      "target_slot": 1,
      "type": "GUIDER"
     },
     {
      "id": 13330,
      "origin_id": 5072,
      "origin_slot": 0,
      "target_id": 5073,
      "target_slot": 2,
      "type": "SAMPLER"
     },
     {
      "id": 13375,
      "origin_id": 5075,
      "origin_slot": 0,
      "target_id": 5073,
      "target_slot": 3,
      "type": "SIGMAS"
     },
     {
      "id": 13332,
      "origin_id": 5077,
      "origin_slot": 0,
      "target_id": 5073,
      "target_slot": 4,
      "type": "LATENT"
     },
     {
      "id": 13486,
      "origin_id": 5071,
      "origin_slot": 0,
      "target_id": 5074,
      "target_slot": 0,
      "type": "CONDITIONING",
      "parentId": 78
     },
     {
      "id": 13487,
      "origin_id": 5071,
      "origin_slot": 1,
      "target_id": 5074,
      "target_slot": 1,
      "type": "CONDITIONING",
      "parentId": 80
     },
     {
      "id": 13476,
      "origin_id": 5080,
      "origin_slot": 0,
      "target_id": 5074,
      "target_slot": 2,
      "type": "LATENT"
     },
     {
      "id": 13455,
      "origin_id": 5087,
      "origin_slot": 0,
      "target_id": 5076,
      "target_slot": 0,
      "type": "MODEL",
      "parentId": 55
     },
     {
      "id": 13467,
      "origin_id": 5071,
      "origin_slot": 0,
      "target_id": 5076,
      "target_slot": 1,
      "type": "CONDITIONING"
     },
     {
      "id": 13468,
      "origin_id": 5071,
      "origin_slot": 1,
      "target_id": 5076,
      "target_slot": 2,
      "type": "CONDITIONING"
     },
     {
      "id": 13469,
      "origin_id": 5071,
      "origin_slot": 2,
      "target_id": 5077,
      "target_slot": 0,
      "type": "LATENT"
     },
     {
      "id": 13459,
      "origin_id": 5099,
      "origin_slot": 2,
      "target_id": 5077,
      "target_slot": 1,
      "type": "LATENT",
      "parentId": 52
     },
     {
      "id": 13488,
      "origin_id": 5080,
      "origin_slot": 1,
      "target_id": 5079,
      "target_slot": 0,
      "type": "LATENT",
      "parentId": 82
     },
     {
      "id": 13275,
      "origin_id": 5086,
      "origin_slot": 0,
      "target_id": 5079,
      "target_slot": 1,
      "type": "VAE",
      "parentId": 10
     },
     {
      "id": 13362,
      "origin_id": 5073,
      "origin_slot": 0,
      "target_id": 5080,
      "target_slot": 0,
      "type": "LATENT"
     },
     {
      "id": 13484,
      "origin_id": 5094,
      "origin_slot": 0,
      "target_id": 5082,
      "target_slot": 0,
      "type": "CONDITIONING",
      "parentId": 74
     },
     {
      "id": 13483,
      "origin_id": 5094,
      "origin_slot": 1,
      "target_id": 5082,
      "target_slot": 1,
      "type": "CONDITIONING",
      "parentId": 73
     },
     {
      "id": 13450,
      "origin_id": 5070,
      "origin_slot": 0,
      "target_id": 5082,
      "target_slot": 2,
      "type": "LATENT"
     },
     {
      "id": 13470,
      "origin_id": 5088,
      "origin_slot": 1,
      "target_id": 5083,
      "target_slot": 0,
      "type": "AUDIO",
      "parentId": 68
     },
     {
      "id": 13437,
      "origin_id": 5086,
      "origin_slot": 0,
      "target_id": 5083,
      "target_slot": 1,
      "type": "VAE",
      "parentId": 60
     },
     {
      "id": 13442,
      "origin_id": 5088,
      "origin_slot": 0,
      "target_id": 5089,
      "target_slot": 0,
      "type": "IMAGE"
     },
     {
      "id": 13496,
      "origin_id": 5085,
      "origin_slot": 2,
      "target_id": 5090,
      "target_slot": 0,
      "type": "VAE",
      "parentId": 84
     },
     {
      "id": 13477,
      "origin_id": 5074,
      "origin_slot": 2,
      "target_id": 5090,
      "target_slot": 1,
      "type": "LATENT"
     },
     {
      "id": 13368,
      "origin_id": 5084,
      "origin_slot": 0,
      "target_id": 5091,
      "target_slot": 0,
      "type": "CLIP"
     },
     {
      "id": 13510,
      "origin_id": 5097,
      "origin_slot": 1,
      "target_id": 5093,
      "target_slot": 0,
      "type": "INT",
      "parentId": 89
     },
     {
      "id": 13434,
      "origin_id": 5060,
      "origin_slot": 0,
      "target_id": 5094,
      "target_slot": 0,
      "type": "CONDITIONING"
     },
     {
      "id": 13435,
      "origin_id": 5060,
      "origin_slot": 1,
      "target_id": 5094,
      "target_slot": 1,
      "type": "CONDITIONING"
     },
     {
      "id": 13492,
      "origin_id": 5085,
      "origin_slot": 2,
      "target_id": 5094,
      "target_slot": 2,
      "type": "VAE",
      "parentId": 62
     },
     {
      "id": 13446,
      "origin_id": 5093,
      "origin_slot": 0,
      "target_id": 5094,
      "target_slot": 3,
      "type": "LATENT"
     },
     {
      "id": 13481,
      "origin_id": 5089,
      "origin_slot": 0,
      "target_id": 5094,
      "target_slot": 4,
      "type": "IMAGE",
      "parentId": 70
     },
     {
      "id": 13507,
      "origin_id": 5088,
      "origin_slot": 2,
      "target_id": 5095,
      "target_slot": 0,
      "type": "FLOAT",
      "parentId": 23
     },
     {
      "id": 13504,
      "origin_id": 5089,
      "origin_slot": 0,
      "target_id": 5096,
      "target_slot": 0,
      "type": "IMAGE",
      "parentId": 69
     },
     {
      "id": 13508,
      "origin_id": 5096,
      "origin_slot": 3,
      "target_id": 5097,
      "target_slot": 0,
      "type": "INT"
     },
     {
      "id": 13427,
      "origin_id": 5094,
      "origin_slot": 0,
      "target_id": 5098,
      "target_slot": 0,
      "type": "CONDITIONING"
     },
     {
      "id": 13428,
      "origin_id": 5094,
      "origin_slot": 1,
      "target_id": 5098,
      "target_slot": 1,
      "type": "CONDITIONING"
     },
     {
      "id": 13429,
      "origin_id": 5083,
      "origin_slot": 0,
      "target_id": 5098,
      "target_slot": 2,
      "type": "LATENT"
     },
     {
      "id": 13456,
      "origin_id": 5082,
      "origin_slot": 0,
      "target_id": 5099,
      "target_slot": 0,
      "type": "CONDITIONING"
     },
     {
      "id": 13457,
      "origin_id": 5082,
      "origin_slot": 1,
      "target_id": 5099,
      "target_slot": 1,
      "type": "CONDITIONING"
     },
     {
      "id": 13485,
      "origin_id": 5070,
      "origin_slot": 1,
      "target_id": 5099,
      "target_slot": 2,
      "type": "LATENT",
      "parentId": 76
     },
     {
      "id": 13440,
      "origin_id": -10,
      "origin_slot": 0,
      "target_id": 5088,
      "target_slot": 0,
      "type": "VIDEO"
     },
     {
      "id": 13512,
      "origin_id": -10,
      "origin_slot": 1,
      "target_id": 5091,
      "target_slot": 1,
      "type": "STRING"
     },
     {
      "id": 13112,
      "origin_id": 5062,
      "origin_slot": 0,
      "target_id": -20,
      "target_slot": 0,
      "type": "VIDEO"
     },
     {
      "id": 13526,
      "origin_id": 5090,
      "origin_slot": 0,
      "target_id": -20,
      "target_slot": 1,
      "type": "IMAGE"
     },
     {
      "id": 13542,
      "origin_id": 5085,
      "origin_slot": 0,
      "target_id": 5087,
      "target_slot": 0,
      "type": "MODEL"
     },
     {
      "id": 13558,
      "origin_id": -10,
      "origin_slot": 2,
      "target_id": 5062,
      "target_slot": 1,
      "type": "AUDIO"
     },
     {
      "id": 13641,
      "origin_id": 5089,
      "origin_slot": 1,
      "target_id": 6001,
      "target_slot": 0,
      "type": "INT"
     },
     {
      "id": 13642,
      "origin_id": 5089,
      "origin_slot": 2,
      "target_id": 6002,
      "target_slot": 0,
      "type": "INT"
     },
     {
      "id": 13643,
      "origin_id": 6001,
      "origin_slot": 1,
      "target_id": 5068,
      "target_slot": 2,
      "type": "INT"
     },
     {
      "id": 13644,
      "origin_id": 6002,
      "origin_slot": 1,
      "target_id": 5068,
      "target_slot": 3,
      "type": "INT"
     },
     {
      "id": 13645,
      "origin_id": 5089,
      "origin_slot": 1,
      "target_id": 5093,
      "target_slot": 1,
      "type": "INT"
     },
     {
      "id": 13646,
      "origin_id": 5089,
      "origin_slot": 2,
      "target_id": 5093,
      "target_slot": 2,
      "type": "INT"
     },
     {
      "id": 13647,
      "origin_id": 5088,
      "origin_slot": 0,
      "target_id": 6003,
      "target_slot": 0,
      "type": "IMAGE"
     },
     {
      "id": 13648,
      "origin_id": 6003,
      "origin_slot": 1,
      "target_id": 6005,
      "target_slot": 0,
      "type": "INT"
     },
     {
      "id": 13649,
      "origin_id": 6003,
      "origin_slot": 2,
      "target_id": 6005,
      "target_slot": 1,
      "type": "INT"
     },
     {
      "id": 13650,
      "origin_id": 6004,
      "origin_slot": 0,
      "target_id": 6005,
      "target_slot": 2,
      "type": "INT"
     },
     {
      "id": 13651,
      "origin_id": 6003,
      "origin_slot": 1,
      "target_id": 6006,
      "target_slot": 0,
      "type": "INT"
     },
     {
      "id": 13652,
      "origin_id": 6003,
      "origin_slot": 2,
      "target_id": 6006,
      "target_slot": 1,
      "type": "INT"
     },
     {
      "id": 13653,
      "origin_id": 6004,
      "origin_slot": 0,
      "target_id": 6006,
      "target_slot": 2,
      "type": "INT"
     },
     {
      "id": 13654,
      "origin_id": 6005,
      "origin_slot": 1,
      "target_id": 5089,
      "target_slot": 2,
      "type": "INT"
     },
     {
      "id": 13655,
      "origin_id": 6006,
      "origin_slot": 1,
      "target_id": 5089,
      "target_slot": 3,
      "type": "INT"
     }
    ],
    "reroutes": [
     {
      "id": 2,
      "pos": [
       -3643.4219874566934,
       2820.516957454969
      ],
      "linkIds": [
       13454,
       13455
      ]
     },
     {
      "id": 3,
      "parentId": 2,
      "pos": [
       -1624.0186574470135,
       2793.1041834261428
      ],
      "linkIds": [
       13454,
       13455
      ]
     },
     {
      "id": 4,
      "pos": [
       -3636.882018142989,
       3003.2410296990583
      ],
      "linkIds": [
       13472
      ]
     },
     {
      "id": 8,
      "pos": [
       -4230.899685611355,
       2756.972589410309
      ],
      "linkIds": [
       13275,
       13437,
       13482
      ]
     },
     {
      "id": 10,
      "parentId": 60,
      "pos": [
       857.2149012716495,
       2738.447103708422
      ],
      "linkIds": [
       13275
      ]
     },
     {
      "id": 15,
      "pos": [
       -4188.980109713664,
       2691.3493716900653
      ],
      "linkIds": [
       13492,
       13495,
       13496,
       13497
      ]
     },
     {
      "id": 17,
      "parentId": 62,
      "pos": [
       -763.9664585268713,
       2691.5703594930856
      ],
      "linkIds": [
       13495,
       13496,
       13497
      ]
     },
     {
      "id": 23,
      "parentId": 88,
      "pos": [
       -2571.783171648163,
       3939.3410594907605
      ],
      "linkIds": [
       13506,
       13507
      ]
     },
     {
      "id": 33,
      "pos": [
       -1651.6333102115932,
       3746.2373623369435
      ],
      "linkIds": [
       13302
      ]
     },
     {
      "id": 34,
      "parentId": 33,
      "pos": [
       -1312.7494144256164,
       3751.240302660107
      ],
      "linkIds": [
       13302
      ]
     },
     {
      "id": 43,
      "parentId": 23,
      "pos": [
       1164.5305746741062,
       3926.8437356670493
      ],
      "linkIds": [
       13506
      ]
     },
     {
      "id": 44,
      "pos": [
       -3676.823082308054,
       2919.036121894977
      ],
      "linkIds": [
       13336
      ]
     },
     {
      "id": 45,
      "parentId": 44,
      "pos": [
       -726.4083478609339,
       2914.2648247848347
      ],
      "linkIds": [
       13336
      ]
     },
     {
      "id": 47,
      "parentId": 4,
      "pos": [
       -767.563741958393,
       2985.212142477627
      ],
      "linkIds": [
       13472
      ]
     },
     {
      "id": 52,
      "pos": [
       -369.4834777783071,
       3721.1665436483945
      ],
      "linkIds": [
       13459
      ]
     },
     {
      "id": 55,
      "parentId": 3,
      "pos": [
       50.518126480362625,
       2793.459005271197
      ],
      "linkIds": [
       13455
      ]
     },
     {
      "id": 60,
      "parentId": 8,
      "pos": [
       -2491.661307069401,
       2745.5420095825934
      ],
      "linkIds": [
       13275,
       13437,
       13482
      ]
     },
     {
      "id": 62,
      "parentId": 15,
      "pos": [
       -2430.853239367023,
       2688.9143769199686
      ],
      "linkIds": [
       13492,
       13495,
       13496,
       13497
      ]
     },
     {
      "id": 65,
      "pos": [
       -3631.661691788505,
       3889.2159269700514
      ],
      "linkIds": [
       13470
      ]
     },
     {
      "id": 68,
      "parentId": 65,
      "pos": [
       -2263.4006058241343,
       3902.4104234173024
      ],
      "linkIds": [
       13470
      ]
     },
     {
      "id": 69,
      "pos": [
       -3686.8776226493433,
       3963.8611191889036
      ],
      "linkIds": [
       13481,
       13504
      ]
     },
     {
      "id": 70,
      "parentId": 69,
      "pos": [
       -2491.597380242139,
       3968.6509136149575
      ],
      "linkIds": [
       13481
      ]
     },
     {
      "id": 71,
      "pos": [
       -1948.854029889847,
       2963.64484794948
      ],
      "linkIds": [
       13484
      ]
     },
     {
      "id": 72,
      "pos": [
       -1925.3390056646726,
       3052.819120198879
      ],
      "linkIds": [
       13483
      ]
     },
     {
      "id": 73,
      "parentId": 72,
      "pos": [
       -1096.6751130621246,
       3049.7477536764886
      ],
      "linkIds": [
       13483
      ]
     },
     {
      "id": 74,
      "parentId": 71,
      "pos": [
       -1062.0296760698448,
       2960.4899953994454
      ],
      "linkIds": [
       13484
      ]
     },
     {
      "id": 75,
      "pos": [
       -1025.685956035364,
       3740.000284111707
      ],
      "linkIds": [
       13485
      ]
     },
     {
      "id": 76,
      "parentId": 75,
      "pos": [
       -747.7766354631075,
       3741.71959522942
      ],
      "linkIds": [
       13485
      ]
     },
     {
      "id": 77,
      "pos": [
       42.56898102621756,
       3856.9829779545103
      ],
      "linkIds": [
       13486
      ]
     },
     {
      "id": 78,
      "parentId": 77,
      "pos": [
       622.5419812013376,
       3856.3636604109406
      ],
      "linkIds": [
       13486
      ]
     },
     {
      "id": 79,
      "pos": [
       10.530618644244731,
       3886.77090695267
      ],
      "linkIds": [
       13487
      ]
     },
     {
      "id": 80,
      "parentId": 79,
      "pos": [
       657.0985986856303,
       3882.99029042173
      ],
      "linkIds": [
       13487
      ]
     },
     {
      "id": 82,
      "pos": [
       878.4596066776505,
       3619.8844083604563
      ],
      "linkIds": [
       13488
      ]
     },
     {
      "id": 83,
      "parentId": 17,
      "pos": [
       -509.46191213964767,
       2694.399725641618
      ],
      "linkIds": [
       13496,
       13497
      ]
     },
     {
      "id": 84,
      "parentId": 83,
      "pos": [
       901.1740448573363,
       2701.406113317329
      ],
      "linkIds": [
       13496
      ]
     },
     {
      "id": 87,
      "pos": [
       -3659.7459066328393,
       3931.3210741605703
      ],
      "linkIds": [
       13505,
       13506,
       13507
      ]
     },
     {
      "id": 88,
      "parentId": 87,
      "pos": [
       -2979.0315283822065,
       3934.730738538911
      ],
      "linkIds": [
       13505,
       13506,
       13507
      ]
     },
     {
      "id": 89,
      "pos": [
       -2726.2536316100977,
       4057.809957398681
      ],
      "linkIds": [
       13510,
       13511
      ]
     },
     {
      "id": 90,
      "parentId": 89,
      "pos": [
       -2397.3260635189035,
       4049.327192147547
      ],
      "linkIds": [
       13511
      ]
     }
    ],
    "extra": {
     "reroutes": [
      {
       "id": 2,
       "pos": [
        -3643.4219874566934,
        2820.516957454969
       ],
       "linkIds": [
        13454,
        13455
       ]
      },
      {
       "id": 3,
       "parentId": 2,
       "pos": [
        -1624.0186574470135,
        2793.1041834261428
       ],
       "linkIds": [
        13454,
        13455
       ]
      },
      {
       "id": 4,
       "pos": [
        -3636.882018142989,
        3003.2410296990583
       ],
       "linkIds": [
        13472
       ]
      },
      {
       "id": 8,
       "pos": [
        -4230.899685611355,
        2756.972589410309
       ],
       "linkIds": [
        13275,
        13437,
        13482
       ]
      },
      {
       "id": 10,
       "parentId": 60,
       "pos": [
        857.2149012716495,
        2738.447103708422
       ],
       "linkIds": [
        13275
       ]
      },
      {
       "id": 15,
       "pos": [
        -4188.980109713664,
        2691.3493716900653
       ],
       "linkIds": [
        13492,
        13495,
        13496,
        13497
       ]
      },
      {
       "id": 17,
       "parentId": 62,
       "pos": [
        -763.9664585268713,
        2691.5703594930856
       ],
       "linkIds": [
        13495,
        13496,
        13497
       ]
      },
      {
       "id": 23,
       "parentId": 88,
       "pos": [
        -2571.783171648163,
        3939.3410594907605
       ],
       "linkIds": [
        13506,
        13507
       ]
      },
      {
       "id": 33,
       "pos": [
        -1651.6333102115932,
        3746.2373623369435
       ],
       "linkIds": [
        13302
       ]
      },
      {
       "id": 34,
       "parentId": 33,
       "pos": [
        -1312.7494144256164,
        3751.240302660107
       ],
       "linkIds": [
        13302
       ]
      },
      {
       "id": 43,
       "parentId": 23,
       "pos": [
        1164.5305746741062,
        3926.8437356670493
       ],
       "linkIds": [
        13506
       ]
      },
      {
       "id": 44,
       "pos": [
        -3676.823082308054,
        2919.036121894977
       ],
       "linkIds": [
        13336
       ]
      },
      {
       "id": 45,
       "parentId": 44,
       "pos": [
        -726.4083478609339,
        2914.2648247848347
       ],
       "linkIds": [
        13336
       ]
      },
      {
       "id": 47,
       "parentId": 4,
       "pos": [
        -767.563741958393,
        2985.212142477627
       ],
       "linkIds": [
        13472
       ]
      },
      {
       "id": 52,
       "pos": [
        -369.4834777783071,
        3721.1665436483945
       ],
       "linkIds": [
        13459
       ]
      },
      {
       "id": 55,
       "parentId": 3,
       "pos": [
        50.518126480362625,
        2793.459005271197
       ],
       "linkIds": [
        13455
       ]
      },
      {
       "id": 60,
       "parentId": 8,
       "pos": [
        -2491.661307069401,
        2745.5420095825934
       ],
       "linkIds": [
        13275,
        13437,
        13482
       ]
      },
      {
       "id": 62,
       "parentId": 15,
       "pos": [
        -2430.853239367023,
        2688.9143769199686
       ],
       "linkIds": [
        13492,
        13495,
        13496,
        13497
       ]
      },
      {
       "id": 65,
       "pos": [
        -3631.661691788505,
        3889.2159269700514
       ],
       "linkIds": [
        13470
       ]
      },
      {
       "id": 68,
       "parentId": 65,
       "pos": [
        -2263.4006058241343,
        3902.4104234173024
       ],
       "linkIds": [
        13470
       ]
      },
      {
       "id": 69,
       "pos": [
        -3686.8776226493433,
        3963.8611191889036
       ],
       "linkIds": [
        13481,
        13504
       ]
      },
      {
       "id": 70,
       "parentId": 69,
       "pos": [
        -2491.597380242139,
        3968.6509136149575
       ],
       "linkIds": [
        13481
       ]
      },
      {
       "id": 71,
       "pos": [
        -1948.854029889847,
        2963.64484794948
       ],
       "linkIds": [
        13484
       ]
      },
      {
       "id": 72,
       "pos": [
        -1925.3390056646726,
        3052.819120198879
       ],
       "linkIds": [
        13483
       ]
      },
      {
       "id": 73,
       "parentId": 72,
       "pos": [
        -1096.6751130621246,
        3049.7477536764886
       ],
       "linkIds": [
        13483
       ]
      },
      {
       "id": 74,
       "parentId": 71,
       "pos": [
        -1062.0296760698448,
        2960.4899953994454
       ],
       "linkIds": [
        13484
       ]
      },
      {
       "id": 75,
       "pos": [
        -1025.685956035364,
        3740.000284111707
       ],
       "linkIds": [
        13485
       ]
      },
      {
       "id": 76,
       "parentId": 75,
       "pos": [
        -747.7766354631075,
        3741.71959522942
       ],
       "linkIds": [
        13485
       ]
      },
      {
       "id": 77,
       "pos": [
        42.56898102621756,
        3856.9829779545103
       ],
       "linkIds": [
        13486
       ]
      },
      {
       "id": 78,
       "parentId": 77,
       "pos": [
        622.5419812013376,
        3856.3636604109406
       ],
       "linkIds": [
        13486
       ]
      },
      {
       "id": 79,
       "pos": [
        10.530618644244731,
        3886.77090695267
       ],
       "linkIds": [
        13487
       ]
      },
      {
       "id": 80,
       "parentId": 79,
       "pos": [
        657.0985986856303,
        3882.99029042173
       ],
       "linkIds": [
        13487
       ]
      },
      {
       "id": 82,
       "pos": [
        878.4596066776505,
        3619.8844083604563
       ],
       "linkIds": [
        13488
       ]
      },
      {
       "id": 83,
       "parentId": 17,
       "pos": [
        -509.46191213964767,
        2694.399725641618
       ],
       "linkIds": [
        13496,
        13497
       ]
      },
      {
       "id": 84,
       "parentId": 83,
       "pos": [
        901.1740448573363,
        2701.406113317329
       ],
       "linkIds": [
        13496
       ]
      },
      {
       "id": 87,
       "pos": [
        -3659.7459066328393,
        3931.3210741605703
       ],
       "linkIds": [
        13505,
        13506,
        13507
       ]
      },
      {
       "id": 88,
       "parentId": 87,
       "pos": [
        -2979.0315283822065,
        3934.730738538911
       ],
       "linkIds": [
        13505,
        13506,
        13507
       ]
      },
      {
       "id": 89,
       "pos": [
        -2726.2536316100977,
        4057.809957398681
       ],
       "linkIds": [
        13510,
        13511
       ]
      },
      {
       "id": 90,
       "parentId": 89,
       "pos": [
        -2397.3260635189035,
        4049.327192147547
       ],
       "linkIds": [
        13511
       ]
      }
     ]
    }
   },
   {
    "id": "83cfc570-fff1-4869-8c43-d39ef189634b",
    "version": 1,
    "state": {
     "lastGroupId": 151,
     "lastNodeId": 5186,
     "lastLinkId": 13640,
     "lastRerouteId": 95
    },
    "revision": 0,
    "config": {},
    "name": "Video Stitch",
    "inputNode": {
     "id": -10,
     "bounding": [
      -6580,
      2649,
      151.55859375,
      168
     ]
    },
    "outputNode": {
     "id": -20,
     "bounding": [
      -5140,
      2660,
      128,
      68
     ]
    },
    "inputs": [
     {
      "id": "85555afe-c7a1-4f6e-b073-7c37f7bace7f",
      "name": "video",
      "type": "VIDEO",
      "linkIds": [
       253
      ],
      "localized_name": "video",
      "label": "Before Video",
      "pos": [
       -6452.44140625,
       2673
      ]
     },
     {
      "id": "022773ee-6b4f-4e3d-bead-68b3e75e2d20",
      "name": "video_1",
      "type": "VIDEO",
      "linkIds": [
       254
      ],
      "localized_name": "video_1",
      "label": "After Video",
      "pos": [
       -6452.44140625,
       2693
      ]
     },
     {
      "id": "7bcd7cbc-e918-472a-a0cf-2e0900545372",
      "name": "direction",
      "type": "COMBO",
      "linkIds": [
       259
      ],
      "pos": [
       -6452.44140625,
       2713
      ]
     },
     {
      "id": "9a00389d-c1c8-40d5-87fe-f41019b61fbc",
      "name": "match_image_size",
      "type": "BOOLEAN",
      "linkIds": [
       260
      ],
      "pos": [
       -6452.44140625,
       2733
      ]
     },
     {
      "id": "b95e0440-3ea8-4ae0-887e-12e75701042a",
      "name": "spacing_width",
      "type": "INT",
      "linkIds": [
       261
      ],
      "pos": [
       -6452.44140625,
       2753
      ]
     },
     {
      "id": "83ab9382-0a70-4169-b26a-66ab026b43c4",
      "name": "spacing_color",
      "type": "COMBO",
      "linkIds": [
       262
      ],
      "pos": [
       -6452.44140625,
       2773
      ]
     }
    ],
    "outputs": [
     {
      "id": "09707f43-7552-4a6e-bd23-d962d31801c2",
      "name": "VIDEO",
      "type": "VIDEO",
      "linkIds": [
       255
      ],
      "localized_name": "VIDEO",
      "pos": [
       -5116,
       2684
      ]
     }
    ],
    "widgets": [],
    "nodes": [
     {
      "id": 78,
      "type": "GetVideoComponents",
      "pos": [
       -6390,
       2560
      ],
      "size": [
       230,
       100
      ],
      "flags": {},
      "order": 1,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "video",
        "name": "video",
        "type": "VIDEO",
        "link": 254
       }
      ],
      "outputs": [
       {
        "localized_name": "images",
        "name": "images",
        "type": "IMAGE",
        "links": [
         249,
         13623
        ]
       },
       {
        "localized_name": "audio",
        "name": "audio",
        "type": "AUDIO",
        "links": null
       },
       {
        "localized_name": "fps",
        "name": "fps",
        "type": "FLOAT",
        "links": null
       }
      ],
      "properties": {
       "Node name for S&R": "GetVideoComponents",
       "cnr_id": "comfy-core",
       "ver": "0.13.0"
      },
      "widgets_values": []
     },
     {
      "id": 77,
      "type": "GetVideoComponents",
      "pos": [
       -6390,
       2420
      ],
      "size": [
       230,
       100
      ],
      "flags": {},
      "order": 0,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "video",
        "name": "video",
        "type": "VIDEO",
        "link": 253
       }
      ],
      "outputs": [
       {
        "localized_name": "images",
        "name": "images",
        "type": "IMAGE",
        "links": [
         248
        ]
       },
       {
        "localized_name": "audio",
        "name": "audio",
        "type": "AUDIO",
        "links": [
         251
        ]
       },
       {
        "localized_name": "fps",
        "name": "fps",
        "type": "FLOAT",
        "links": [
         252
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "GetVideoComponents",
       "cnr_id": "comfy-core",
       "ver": "0.13.0"
      },
      "widgets_values": []
     },
     {
      "id": 79,
      "type": "ImageStitch",
      "pos": [
       -6390,
       2700
      ],
      "size": [
       270,
       230
      ],
      "flags": {},
      "order": 2,
      "mode": 0,
      "showAdvanced": true,
      "inputs": [
       {
        "localized_name": "image1",
        "name": "image1",
        "type": "IMAGE",
        "link": 248
       },
       {
        "localized_name": "image2",
        "name": "image2",
        "shape": 7,
        "type": "IMAGE",
        "link": 249
       },
       {
        "localized_name": "direction",
        "name": "direction",
        "type": "COMBO",
        "widget": {
         "name": "direction"
        },
        "link": 259
       },
       {
        "localized_name": "match_image_size",
        "name": "match_image_size",
        "type": "BOOLEAN",
        "widget": {
         "name": "match_image_size"
        },
        "link": 260
       },
       {
        "localized_name": "spacing_width",
        "name": "spacing_width",
        "type": "INT",
        "widget": {
         "name": "spacing_width"
        },
        "link": 261
       },
       {
        "localized_name": "spacing_color",
        "name": "spacing_color",
        "type": "COMBO",
        "widget": {
         "name": "spacing_color"
        },
        "link": 262
       }
      ],
      "outputs": [
       {
        "localized_name": "IMAGE",
        "name": "IMAGE",
        "type": "IMAGE",
        "links": [
         13622
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "ImageStitch",
       "cnr_id": "comfy-core",
       "ver": "0.13.0"
      },
      "widgets_values": [
       "down",
       false,
       0,
       "white"
      ]
     },
     {
      "id": 80,
      "type": "CreateVideo",
      "pos": [
       -5490,
       2460
      ],
      "size": [
       270,
       110
      ],
      "flags": {},
      "order": 3,
      "mode": 0,
      "inputs": [
       {
        "localized_name": "images",
        "name": "images",
        "type": "IMAGE",
        "link": 13626
       },
       {
        "localized_name": "audio",
        "name": "audio",
        "shape": 7,
        "type": "AUDIO",
        "link": 251
       },
       {
        "localized_name": "fps",
        "name": "fps",
        "type": "FLOAT",
        "widget": {
         "name": "fps"
        },
        "link": 252
       }
      ],
      "outputs": [
       {
        "localized_name": "VIDEO",
        "name": "VIDEO",
        "type": "VIDEO",
        "links": [
         255
        ]
       }
      ],
      "properties": {
       "Node name for S&R": "CreateVideo",
       "cnr_id": "comfy-core",
       "ver": "0.13.0"
      },
      "widgets_values": [
       30
      ]
     },
     {
      "id": 5178,
      "type": "ImageResizeKJv2",
      "pos": [
       -5810,
       2460
      ],
      "size": [
       270,
       420
      ],
      "flags": {},
      "order": 4,
      "mode": 4,
      "inputs": [
       {
        "localized_name": "image",
        "name": "image",
        "type": "IMAGE",
        "link": 13622
       },
       {
        "localized_name": "mask",
        "name": "mask",
        "shape": 7,
        "type": "MASK",
        "link": null
       },
       {
        "localized_name": "width",
        "name": "width",
        "type": "INT",
        "widget": {
         "name": "width"
        },
        "link": 13633
       },
       {
        "localized_name": "height",
        "name": "height",
        "type": "INT",
        "widget": {
         "name": "height"
        },
        "link": 13634
       }
      ],
      "outputs": [
       {
        "localized_name": "IMAGE",
        "name": "IMAGE",
        "type": "IMAGE",
        "links": [
         13626
        ]
       },
       {
        "localized_name": "width",
        "name": "width",
        "type": "INT",
        "links": null
       },
       {
        "localized_name": "height",
        "name": "height",
        "type": "INT",
        "links": null
       },
       {
        "localized_name": "mask",
        "name": "mask",
        "type": "MASK",
        "links": null
       }
      ],
      "properties": {
       "Node name for S&R": "ImageResizeKJv2"
      },
      "widgets_values": [
       512,
       512,
       "nearest-exact",
       "resize",
       "0, 0, 0",
       "center",
       2,
       "cpu"
      ]
     },
     {
      "id": 5179,
      "type": "GetImageSize",
      "pos": [
       -6060,
       2300
      ],
      "size": [
       230,
       100
      ],
      "flags": {},
      "order": 5,
      "mode": 4,
      "inputs": [
       {
        "localized_name": "image",
        "name": "image",
        "type": "IMAGE",
        "link": 13623
       }
      ],
      "outputs": [
       {
        "localized_name": "width",
        "name": "width",
        "type": "INT",
        "links": [
         13635
        ]
       },
       {
        "localized_name": "height",
        "name": "height",
        "type": "INT",
        "links": [
         13636
        ]
       },
       {
        "localized_name": "batch_size",
        "name": "batch_size",
        "type": "INT",
        "links": null
       }
      ],
      "properties": {
       "Node name for S&R": "GetImageSize"
      },
      "widgets_values": []
     },
     {
      "id": 5183,
      "type": "ComfyMathExpression",
      "pos": [
       -6080,
       2950
      ],
      "size": [
       230,
       170
      ],
      "flags": {},
      "order": 6,
      "mode": 4,
      "inputs": [
       {
        "label": "a",
        "localized_name": "values.a",
        "name": "values.a",
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13635
       },
       {
        "label": "b",
        "localized_name": "values.b",
        "name": "values.b",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": null
       }
      ],
      "outputs": [
       {
        "localized_name": "FLOAT",
        "name": "FLOAT",
        "type": "FLOAT",
        "links": null
       },
       {
        "localized_name": "INT",
        "name": "INT",
        "type": "INT",
        "links": [
         13633
        ]
       },
       {
        "localized_name": "BOOL",
        "name": "BOOL",
        "type": "BOOLEAN",
        "links": null
       }
      ],
      "properties": {
       "Node name for S&R": "ComfyMathExpression"
      },
      "widgets_values": [
       "a * 2"
      ]
     },
     {
      "id": 5184,
      "type": "ComfyMathExpression",
      "pos": [
       -6090,
       3160
      ],
      "size": [
       230,
       170
      ],
      "flags": {},
      "order": 7,
      "mode": 4,
      "inputs": [
       {
        "label": "a",
        "localized_name": "values.a",
        "name": "values.a",
        "type": "FLOAT,INT,BOOLEAN",
        "link": 13636
       },
       {
        "label": "b",
        "localized_name": "values.b",
        "name": "values.b",
        "shape": 7,
        "type": "FLOAT,INT,BOOLEAN",
        "link": null
       }
      ],
      "outputs": [
       {
        "localized_name": "FLOAT",
        "name": "FLOAT",
        "type": "FLOAT",
        "links": null
       },
       {
        "localized_name": "INT",
        "name": "INT",
        "type": "INT",
        "links": [
         13634
        ]
       },
       {
        "localized_name": "BOOL",
        "name": "BOOL",
        "type": "BOOLEAN",
        "links": null
       }
      ],
      "properties": {
       "Node name for S&R": "ComfyMathExpression"
      },
      "widgets_values": [
       "a * 2"
      ]
     }
    ],
    "groups": [],
    "links": [
     {
      "id": 248,
      "origin_id": 77,
      "origin_slot": 0,
      "target_id": 79,
      "target_slot": 0,
      "type": "IMAGE"
     },
     {
      "id": 249,
      "origin_id": 78,
      "origin_slot": 0,
      "target_id": 79,
      "target_slot": 1,
      "type": "IMAGE"
     },
     {
      "id": 251,
      "origin_id": 77,
      "origin_slot": 1,
      "target_id": 80,
      "target_slot": 1,
      "type": "AUDIO"
     },
     {
      "id": 252,
      "origin_id": 77,
      "origin_slot": 2,
      "target_id": 80,
      "target_slot": 2,
      "type": "FLOAT"
     },
     {
      "id": 253,
      "origin_id": -10,
      "origin_slot": 0,
      "target_id": 77,
      "target_slot": 0,
      "type": "VIDEO"
     },
     {
      "id": 254,
      "origin_id": -10,
      "origin_slot": 1,
      "target_id": 78,
      "target_slot": 0,
      "type": "VIDEO"
     },
     {
      "id": 255,
      "origin_id": 80,
      "origin_slot": 0,
      "target_id": -20,
      "target_slot": 0,
      "type": "VIDEO"
     },
     {
      "id": 259,
      "origin_id": -10,
      "origin_slot": 2,
      "target_id": 79,
      "target_slot": 2,
      "type": "COMBO"
     },
     {
      "id": 260,
      "origin_id": -10,
      "origin_slot": 3,
      "target_id": 79,
      "target_slot": 3,
      "type": "BOOLEAN"
     },
     {
      "id": 261,
      "origin_id": -10,
      "origin_slot": 4,
      "target_id": 79,
      "target_slot": 4,
      "type": "INT"
     },
     {
      "id": 262,
      "origin_id": -10,
      "origin_slot": 5,
      "target_id": 79,
      "target_slot": 5,
      "type": "COMBO"
     },
     {
      "id": 13622,
      "origin_id": 79,
      "origin_slot": 0,
      "target_id": 5178,
      "target_slot": 0,
      "type": "IMAGE"
     },
     {
      "id": 13623,
      "origin_id": 78,
      "origin_slot": 0,
      "target_id": 5179,
      "target_slot": 0,
      "type": "IMAGE"
     },
     {
      "id": 13626,
      "origin_id": 5178,
      "origin_slot": 0,
      "target_id": 80,
      "target_slot": 0,
      "type": "IMAGE"
     },
     {
      "id": 13633,
      "origin_id": 5183,
      "origin_slot": 1,
      "target_id": 5178,
      "target_slot": 2,
      "type": "INT"
     },
     {
      "id": 13634,
      "origin_id": 5184,
      "origin_slot": 1,
      "target_id": 5178,
      "target_slot": 3,
      "type": "INT"
     },
     {
      "id": 13635,
      "origin_id": 5179,
      "origin_slot": 0,
      "target_id": 5183,
      "target_slot": 0,
      "type": "INT"
     },
     {
      "id": 13636,
      "origin_id": 5179,
      "origin_slot": 1,
      "target_id": 5184,
      "target_slot": 0,
      "type": "INT"
     }
    ],
    "extra": {
     "workflowRendererVersion": "LG"
    }
   }
  ]
 },
 "config": {},
 "extra": {
  "ds": {
   "scale": 0.6260869565217392,
   "offset": [
    2695.193413628472,
    -3247.288519965278
   ]
  },
  "frontendVersion": "1.44.18",
  "linearData": {
   "inputs": [
    [
     "5160",
     "file"
    ],
    [
     "5087",
     "strength_model"
    ]
   ],
   "outputs": []
  },
  "VHS_KeepIntermediate": true,
  "VHS_MetadataImage": true,
  "VHS_latentpreview": false,
  "VHS_latentpreviewrate": 0
 },
 "version": 0.4
}
WORKFLOW_EOF_2
fi

# Refine pass for finished clips (uses only the models above).
if [ ! -f "$APP_WORKFLOWS/LTX23_Refine_Video.json" ]; then
cat > "$APP_WORKFLOWS/LTX23_Refine_Video.json" <<'WORKFLOW_EOF_3'
{
 "id": "51bb16fd-2a26-45a2-88c6-1ac3cca2e1fd",
 "revision": 0,
 "last_node_id": 34,
 "last_link_id": 49,
 "nodes": [
  {
   "id": 1,
   "type": "LoadVideo",
   "pos": [
    0,
    0
   ],
   "size": [
    380,
    520
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      1
     ]
    }
   ],
   "widgets_values": [
    "your_video.mp4",
    "image"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LoadVideo"
   },
   "title": "Load Video (your LTX clip)"
  },
  {
   "id": 2,
   "type": "GetVideoComponents",
   "pos": [
    420,
    0
   ],
   "size": [
    230,
    90
   ],
   "flags": {},
   "order": 1,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 1
    }
   ],
   "outputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "links": [
      2,
      9
     ]
    },
    {
     "name": "audio",
     "type": "AUDIO",
     "links": [
      25,
      41,
      47
     ]
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "links": [
      22,
      42,
      48
     ]
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "GetVideoComponents"
   }
  },
  {
   "id": 3,
   "type": "GetImageSizeAndCount",
   "pos": [
    420,
    140
   ],
   "size": [
    230,
    110
   ],
   "flags": {},
   "order": 2,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 2
    }
   ],
   "outputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "links": []
    },
    {
     "name": "width",
     "type": "INT",
     "links": [
      3,
      6
     ]
    },
    {
     "name": "height",
     "type": "INT",
     "links": [
      4,
      7
     ]
    },
    {
     "name": "count",
     "type": "INT",
     "links": []
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "GetImageSizeAndCount"
   },
   "title": "Source size"
  },
  {
   "id": 4,
   "type": "PrimitiveInt",
   "pos": [
    420,
    300
   ],
   "size": [
    300,
    82
   ],
   "flags": {},
   "order": 3,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "INT",
     "type": "INT",
     "links": [
      5,
      8
     ]
    }
   ],
   "widgets_values": [
    1536,
    "fixed"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveInt"
   },
   "title": "Long side (your video's larger dimension, e.g. 1536)",
   "color": "#322",
   "bgcolor": "#533"
  },
  {
   "id": 5,
   "type": "ComfyMathExpression",
   "pos": [
    760,
    140
   ],
   "size": [
    300,
    120
   ],
   "flags": {},
   "order": 4,
   "mode": 0,
   "inputs": [
    {
     "name": "values.a",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 3,
     "label": "a"
    },
    {
     "name": "values.b",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 4,
     "shape": 7,
     "label": "b"
    },
    {
     "name": "values.c",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 5,
     "shape": 7,
     "label": "c"
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": []
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      10
     ]
    },
    {
     "name": "BOOL",
     "type": "BOOLEAN",
     "links": []
    }
   ],
   "widgets_values": [
    "round(a * c / max(a, b) / 32) * 32"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression"
   },
   "title": "Width"
  },
  {
   "id": 6,
   "type": "ComfyMathExpression",
   "pos": [
    760,
    300
   ],
   "size": [
    300,
    120
   ],
   "flags": {},
   "order": 5,
   "mode": 0,
   "inputs": [
    {
     "name": "values.a",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 6,
     "label": "a"
    },
    {
     "name": "values.b",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 7,
     "shape": 7,
     "label": "b"
    },
    {
     "name": "values.c",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 8,
     "shape": 7,
     "label": "c"
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": []
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      11
     ]
    },
    {
     "name": "BOOL",
     "type": "BOOLEAN",
     "links": []
    }
   ],
   "widgets_values": [
    "round(b * c / max(a, b) / 32) * 32"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression"
   },
   "title": "Height"
  },
  {
   "id": 7,
   "type": "ImageResizeKJv2",
   "pos": [
    1100,
    0
   ],
   "size": [
    300,
    260
   ],
   "flags": {},
   "order": 6,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 9
    },
    {
     "name": "mask",
     "type": "MASK",
     "link": null,
     "shape": 7
    },
    {
     "name": "width",
     "type": "INT",
     "link": 10,
     "widget": {
      "name": "width"
     }
    },
    {
     "name": "height",
     "type": "INT",
     "link": 11,
     "widget": {
      "name": "height"
     }
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      12
     ]
    },
    {
     "name": "width",
     "type": "INT",
     "links": []
    },
    {
     "name": "height",
     "type": "INT",
     "links": []
    },
    {
     "name": "mask",
     "type": "MASK",
     "links": []
    }
   ],
   "widgets_values": [
    1280,
    720,
    "lanczos",
    "stretch",
    "0, 0, 0",
    "center",
    32,
    "cpu"
   ],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "ImageResizeKJv2"
   },
   "title": "Resize (size from Long side)"
  },
  {
   "id": 8,
   "type": "GetImageSizeAndCount",
   "pos": [
    1100,
    300
   ],
   "size": [
    230,
    110
   ],
   "flags": {},
   "order": 7,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 12
    }
   ],
   "outputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "links": [
      14
     ]
    },
    {
     "name": "width",
     "type": "INT",
     "links": []
    },
    {
     "name": "height",
     "type": "INT",
     "links": []
    },
    {
     "name": "count",
     "type": "INT",
     "links": [
      13
     ]
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "GetImageSizeAndCount"
   },
   "title": "Frame count"
  },
  {
   "id": 9,
   "type": "ComfyMathExpression",
   "pos": [
    1100,
    450
   ],
   "size": [
    300,
    100
   ],
   "flags": {},
   "order": 8,
   "mode": 0,
   "inputs": [
    {
     "name": "values.a",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 13,
     "label": "a"
    },
    {
     "name": "values.b",
     "type": "FLOAT,INT,BOOLEAN",
     "link": null,
     "shape": 7,
     "label": "b"
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": []
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      15
     ]
    },
    {
     "name": "BOOL",
     "type": "BOOLEAN",
     "links": []
    }
   ],
   "widgets_values": [
    "(int((a - 1) / 8)) * 8 + 1"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression"
   },
   "title": "Frames (8n+1)"
  },
  {
   "id": 10,
   "type": "ImageFromBatch",
   "pos": [
    1440,
    300
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 9,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 14
    },
    {
     "name": "batch_index",
     "type": "INT",
     "link": null,
     "widget": {
      "name": "batch_index"
     }
    },
    {
     "name": "length",
     "type": "INT",
     "link": 15,
     "widget": {
      "name": "length"
     }
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      23,
      44
     ]
    }
   ],
   "widgets_values": [
    0,
    121
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ImageFromBatch"
   },
   "title": "Trim to 8n+1 frames"
  },
  {
   "id": 11,
   "type": "CheckpointLoaderSimple",
   "pos": [
    0,
    600
   ],
   "size": [
    380,
    100
   ],
   "flags": {},
   "order": 10,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "MODEL",
     "type": "MODEL",
     "links": [
      16
     ]
    },
    {
     "name": "CLIP",
     "type": "CLIP",
     "links": []
    },
    {
     "name": "VAE",
     "type": "VAE",
     "links": [
      24,
      38
     ]
    }
   ],
   "widgets_values": [
    "sulphur_distil_nvfp4.safetensors"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CheckpointLoaderSimple"
   }
  },
  {
   "id": 12,
   "type": "Power Lora Loader (rgthree)",
   "pos": [
    420,
    600
   ],
   "size": [
    380,
    150
   ],
   "flags": {},
   "order": 11,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 16,
     "dir": 3
    },
    {
     "name": "clip",
     "type": "CLIP",
     "link": null,
     "dir": 3
    }
   ],
   "outputs": [
    {
     "name": "MODEL",
     "type": "MODEL",
     "links": [
      29
     ],
     "dir": 4,
     "shape": 3
    },
    {
     "name": "CLIP",
     "type": "CLIP",
     "links": [],
     "dir": 4,
     "shape": 3
    }
   ],
   "widgets_values": [
    {},
    {
     "type": "PowerLoraLoaderHeaderWidget"
    },
    {},
    ""
   ],
   "properties": {
    "aux_id": "rgthree/rgthree-comfy",
    "Show Strengths": "Single Strength",
    "Match": "",
    "Node name for S&R": "Power Lora Loader (rgthree)"
   },
   "title": "Your LoRAs (optional, click + Add Lora)"
  },
  {
   "id": 13,
   "type": "LTXAVTextEncoderLoader",
   "pos": [
    0,
    750
   ],
   "size": [
    380,
    106
   ],
   "flags": {},
   "order": 12,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "CLIP",
     "type": "CLIP",
     "links": [
      17,
      19
     ]
    }
   ],
   "widgets_values": [
    "gemma_3_12B_it_fp4_mixed.safetensors",
    "sulphur_distil_nvfp4.safetensors",
    "default"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXAVTextEncoderLoader"
   }
  },
  {
   "id": 14,
   "type": "LTXVAudioVAELoader",
   "pos": [
    0,
    900
   ],
   "size": [
    380,
    60
   ],
   "flags": {},
   "order": 13,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "Audio VAE",
     "type": "VAE",
     "links": [
      26
     ]
    }
   ],
   "widgets_values": [
    "sulphur_distil_nvfp4.safetensors"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVAudioVAELoader"
   }
  },
  {
   "id": 15,
   "type": "PrimitiveStringMultiline",
   "pos": [
    420,
    800
   ],
   "size": [
    420,
    200
   ],
   "flags": {},
   "order": 14,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "STRING",
     "type": "STRING",
     "links": [
      18
     ]
    }
   ],
   "widgets_values": [
    "Paste the prompt you used for this clip here. Sharp focus, crisp detailed eyes, clear stable faces, natural skin texture, high quality video."
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveStringMultiline"
   },
   "title": "Prompt (describe the clip)",
   "color": "#322",
   "bgcolor": "#533"
  },
  {
   "id": 16,
   "type": "CLIPTextEncode",
   "pos": [
    880,
    800
   ],
   "size": [
    300,
    90
   ],
   "flags": {},
   "order": 15,
   "mode": 0,
   "inputs": [
    {
     "name": "clip",
     "type": "CLIP",
     "link": 17
    },
    {
     "name": "text",
     "type": "STRING",
     "link": 18,
     "widget": {
      "name": "text"
     }
    }
   ],
   "outputs": [
    {
     "name": "CONDITIONING",
     "type": "CONDITIONING",
     "links": [
      20
     ]
    }
   ],
   "widgets_values": [
    ""
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CLIPTextEncode"
   }
  },
  {
   "id": 17,
   "type": "CLIPTextEncode",
   "pos": [
    880,
    930
   ],
   "size": [
    300,
    120
   ],
   "flags": {},
   "order": 16,
   "mode": 0,
   "inputs": [
    {
     "name": "clip",
     "type": "CLIP",
     "link": 19
    }
   ],
   "outputs": [
    {
     "name": "CONDITIONING",
     "type": "CONDITIONING",
     "links": [
      21
     ]
    }
   ],
   "widgets_values": [
    "pc game, console game, video game, cartoon, childish, ugly"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CLIPTextEncode"
   },
   "title": "Negative (no effect at CFG 1)"
  },
  {
   "id": 18,
   "type": "LTXVConditioning",
   "pos": [
    1220,
    800
   ],
   "size": [
    260,
    80
   ],
   "flags": {},
   "order": 17,
   "mode": 0,
   "inputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 20
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 21
    },
    {
     "name": "frame_rate",
     "type": "FLOAT",
     "link": 22,
     "widget": {
      "name": "frame_rate"
     }
    }
   ],
   "outputs": [
    {
     "name": "positive",
     "type": "CONDITIONING",
     "links": [
      30
     ]
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "links": [
      31
     ]
    }
   ],
   "widgets_values": [
    24
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConditioning"
   }
  },
  {
   "id": 19,
   "type": "VAEEncodeTiled",
   "pos": [
    1760,
    300
   ],
   "size": [
    270,
    150
   ],
   "flags": {},
   "order": 18,
   "mode": 0,
   "inputs": [
    {
     "name": "pixels",
     "type": "IMAGE",
     "link": 23
    },
    {
     "name": "vae",
     "type": "VAE",
     "link": 24
    }
   ],
   "outputs": [
    {
     "name": "LATENT",
     "type": "LATENT",
     "links": [
      27
     ]
    }
   ],
   "widgets_values": [
    512,
    64,
    64,
    8
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "VAEEncodeTiled"
   },
   "title": "Encode video"
  },
  {
   "id": 20,
   "type": "LTXVAudioVAEEncode",
   "pos": [
    1760,
    500
   ],
   "size": [
    270,
    50
   ],
   "flags": {},
   "order": 19,
   "mode": 0,
   "inputs": [
    {
     "name": "audio",
     "type": "AUDIO",
     "link": 25
    },
    {
     "name": "audio_vae",
     "type": "VAE",
     "link": 26,
     "label": "Audio VAE"
    }
   ],
   "outputs": [
    {
     "name": "Audio Latent",
     "type": "LATENT",
     "links": [
      28
     ]
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVAudioVAEEncode"
   }
  },
  {
   "id": 21,
   "type": "LTXVConcatAVLatent",
   "pos": [
    2070,
    400
   ],
   "size": [
    230,
    50
   ],
   "flags": {},
   "order": 20,
   "mode": 0,
   "inputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "link": 27
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "link": 28
    }
   ],
   "outputs": [
    {
     "name": "latent",
     "type": "LATENT",
     "links": [
      36
     ]
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVConcatAVLatent"
   }
  },
  {
   "id": 22,
   "type": "RandomNoise",
   "pos": [
    1760,
    620
   ],
   "size": [
    270,
    82
   ],
   "flags": {},
   "order": 21,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "NOISE",
     "type": "NOISE",
     "links": [
      32
     ]
    }
   ],
   "widgets_values": [
    42,
    "fixed"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "RandomNoise"
   },
   "title": "Seed"
  },
  {
   "id": 23,
   "type": "KSamplerSelect",
   "pos": [
    1760,
    740
   ],
   "size": [
    270,
    60
   ],
   "flags": {},
   "order": 22,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SAMPLER",
     "type": "SAMPLER",
     "links": [
      34
     ]
    }
   ],
   "widgets_values": [
    "euler"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "KSamplerSelect"
   }
  },
  {
   "id": 24,
   "type": "ManualSigmas",
   "pos": [
    1760,
    840
   ],
   "size": [
    380,
    60
   ],
   "flags": {},
   "order": 23,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "SIGMAS",
     "type": "SIGMAS",
     "links": [
      35
     ]
    }
   ],
   "widgets_values": [
    "0.45, 0.3, 0.15, 0.0"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ManualSigmas"
   },
   "title": "Refine strength (first number = how much it redraws)",
   "color": "#322",
   "bgcolor": "#533"
  },
  {
   "id": 25,
   "type": "CFGGuider",
   "pos": [
    1760,
    960
   ],
   "size": [
    270,
    100
   ],
   "flags": {},
   "order": 24,
   "mode": 0,
   "inputs": [
    {
     "name": "model",
     "type": "MODEL",
     "link": 29
    },
    {
     "name": "positive",
     "type": "CONDITIONING",
     "link": 30
    },
    {
     "name": "negative",
     "type": "CONDITIONING",
     "link": 31
    }
   ],
   "outputs": [
    {
     "name": "GUIDER",
     "type": "GUIDER",
     "links": [
      33
     ]
    }
   ],
   "widgets_values": [
    1
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CFGGuider"
   }
  },
  {
   "id": 26,
   "type": "SamplerCustomAdvanced",
   "pos": [
    2340,
    400
   ],
   "size": [
    270,
    130
   ],
   "flags": {},
   "order": 25,
   "mode": 0,
   "inputs": [
    {
     "name": "noise",
     "type": "NOISE",
     "link": 32
    },
    {
     "name": "guider",
     "type": "GUIDER",
     "link": 33
    },
    {
     "name": "sampler",
     "type": "SAMPLER",
     "link": 34
    },
    {
     "name": "sigmas",
     "type": "SIGMAS",
     "link": 35
    },
    {
     "name": "latent_image",
     "type": "LATENT",
     "link": 36
    }
   ],
   "outputs": [
    {
     "name": "output",
     "type": "LATENT",
     "links": [
      37
     ]
    },
    {
     "name": "denoised_output",
     "type": "LATENT",
     "links": []
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SamplerCustomAdvanced"
   }
  },
  {
   "id": 27,
   "type": "LTXVSeparateAVLatent",
   "pos": [
    2650,
    400
   ],
   "size": [
    240,
    50
   ],
   "flags": {},
   "order": 26,
   "mode": 0,
   "inputs": [
    {
     "name": "av_latent",
     "type": "LATENT",
     "link": 37
    }
   ],
   "outputs": [
    {
     "name": "video_latent",
     "type": "LATENT",
     "links": [
      39
     ]
    },
    {
     "name": "audio_latent",
     "type": "LATENT",
     "links": []
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVSeparateAVLatent"
   }
  },
  {
   "id": 28,
   "type": "LTXVTiledVAEDecode",
   "pos": [
    2650,
    500
   ],
   "size": [
    270,
    180
   ],
   "flags": {},
   "order": 27,
   "mode": 0,
   "inputs": [
    {
     "name": "vae",
     "type": "VAE",
     "link": 38
    },
    {
     "name": "latents",
     "type": "LATENT",
     "link": 39
    }
   ],
   "outputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "links": [
      40,
      45
     ]
    }
   ],
   "widgets_values": [
    2,
    2,
    6,
    false,
    "auto",
    "auto"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LTXVTiledVAEDecode"
   }
  },
  {
   "id": 29,
   "type": "CreateVideo",
   "pos": [
    2960,
    300
   ],
   "size": [
    240,
    80
   ],
   "flags": {},
   "order": 28,
   "mode": 0,
   "inputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "link": 40
    },
    {
     "name": "audio",
     "type": "AUDIO",
     "link": 41,
     "shape": 7
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "link": 42,
     "widget": {
      "name": "fps"
     }
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      43
     ]
    }
   ],
   "widgets_values": [
    24
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CreateVideo"
   }
  },
  {
   "id": 30,
   "type": "SaveVideo",
   "pos": [
    3240,
    0
   ],
   "size": [
    420,
    560
   ],
   "flags": {},
   "order": 29,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 43
    }
   ],
   "outputs": [],
   "widgets_values": [
    "video/Refined",
    "auto",
    "auto"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SaveVideo"
   },
   "title": "Refined video"
  },
  {
   "id": 31,
   "type": "ImageStitch",
   "pos": [
    2960,
    600
   ],
   "size": [
    270,
    150
   ],
   "flags": {},
   "order": 30,
   "mode": 0,
   "inputs": [
    {
     "name": "image1",
     "type": "IMAGE",
     "link": 44
    },
    {
     "name": "image2",
     "type": "IMAGE",
     "link": 45,
     "shape": 7
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      46
     ]
    }
   ],
   "widgets_values": [
    "right",
    false,
    0,
    "white"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ImageStitch"
   },
   "title": "Side by side (before | after)"
  },
  {
   "id": 32,
   "type": "CreateVideo",
   "pos": [
    2960,
    800
   ],
   "size": [
    240,
    80
   ],
   "flags": {},
   "order": 31,
   "mode": 0,
   "inputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "link": 46
    },
    {
     "name": "audio",
     "type": "AUDIO",
     "link": 47,
     "shape": 7
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "link": 48,
     "widget": {
      "name": "fps"
     }
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      49
     ]
    }
   ],
   "widgets_values": [
    24
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CreateVideo"
   }
  },
  {
   "id": 33,
   "type": "SaveVideo",
   "pos": [
    3700,
    0
   ],
   "size": [
    600,
    560
   ],
   "flags": {},
   "order": 32,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 49
    }
   ],
   "outputs": [],
   "widgets_values": [
    "video/Refined_compare",
    "auto",
    "auto"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SaveVideo"
   },
   "title": "Before | after comparison"
  },
  {
   "id": 34,
   "type": "MarkdownNote",
   "pos": [
    0,
    -560
   ],
   "size": [
    560,
    520
   ],
   "flags": {},
   "order": 33,
   "mode": 0,
   "inputs": [],
   "outputs": [],
   "widgets_values": [
    "## Refine an LTX video (Sulphur, same resolution)\n\nRedraws fine detail (eyes, faces, textures) in a finished clip without changing what happens in it. The audio is copied from your original.\n\n1. **Load Video**: upload the clip.\n2. **Long side** (red): set it to the larger number of your clip's resolution (1536 for a 1024 x 1536 clip). The shape comes from the video.\n3. **Prompt** (red): paste the prompt you made the clip with. It tells the model what it is looking at.\n4. Queue. You get the refined video and a before | after comparison in `output/video`.\n\n**Refine strength** (red) is the main control. The first number is how much gets redrawn:\n- `0.3, 0.15, 0.0`: light. Sharpens, barely changes anything.\n- `0.45, 0.3, 0.15, 0.0`: default.\n- `0.6, 0.42, 0.25, 0.0`: strong. Fixes worse damage, but faces and details may start to change.\n\nThe seed is fixed so you can compare strengths fairly. Change it if one result has a glitch.\n**LoRAs** are optional; a detail/enhancer LoRA can help. Clips must have audio.\nOut of memory: lower Long side, or raise the tile numbers in **LTXV Tiled VAE Decode**."
   ],
   "properties": {
    "Node name for S&R": "MarkdownNote"
   },
   "title": "How to use"
  }
 ],
 "links": [
  [
   1,
   1,
   0,
   2,
   0,
   "VIDEO"
  ],
  [
   2,
   2,
   0,
   3,
   0,
   "IMAGE"
  ],
  [
   3,
   3,
   1,
   5,
   0,
   "INT"
  ],
  [
   4,
   3,
   2,
   5,
   1,
   "INT"
  ],
  [
   5,
   4,
   0,
   5,
   2,
   "INT"
  ],
  [
   6,
   3,
   1,
   6,
   0,
   "INT"
  ],
  [
   7,
   3,
   2,
   6,
   1,
   "INT"
  ],
  [
   8,
   4,
   0,
   6,
   2,
   "INT"
  ],
  [
   9,
   2,
   0,
   7,
   0,
   "IMAGE"
  ],
  [
   10,
   5,
   1,
   7,
   2,
   "INT"
  ],
  [
   11,
   6,
   1,
   7,
   3,
   "INT"
  ],
  [
   12,
   7,
   0,
   8,
   0,
   "IMAGE"
  ],
  [
   13,
   8,
   3,
   9,
   0,
   "INT"
  ],
  [
   14,
   8,
   0,
   10,
   0,
   "IMAGE"
  ],
  [
   15,
   9,
   1,
   10,
   2,
   "INT"
  ],
  [
   16,
   11,
   0,
   12,
   0,
   "MODEL"
  ],
  [
   17,
   13,
   0,
   16,
   0,
   "CLIP"
  ],
  [
   18,
   15,
   0,
   16,
   1,
   "STRING"
  ],
  [
   19,
   13,
   0,
   17,
   0,
   "CLIP"
  ],
  [
   20,
   16,
   0,
   18,
   0,
   "CONDITIONING"
  ],
  [
   21,
   17,
   0,
   18,
   1,
   "CONDITIONING"
  ],
  [
   22,
   2,
   2,
   18,
   2,
   "FLOAT"
  ],
  [
   23,
   10,
   0,
   19,
   0,
   "IMAGE"
  ],
  [
   24,
   11,
   2,
   19,
   1,
   "VAE"
  ],
  [
   25,
   2,
   1,
   20,
   0,
   "AUDIO"
  ],
  [
   26,
   14,
   0,
   20,
   1,
   "VAE"
  ],
  [
   27,
   19,
   0,
   21,
   0,
   "LATENT"
  ],
  [
   28,
   20,
   0,
   21,
   1,
   "LATENT"
  ],
  [
   29,
   12,
   0,
   25,
   0,
   "MODEL"
  ],
  [
   30,
   18,
   0,
   25,
   1,
   "CONDITIONING"
  ],
  [
   31,
   18,
   1,
   25,
   2,
   "CONDITIONING"
  ],
  [
   32,
   22,
   0,
   26,
   0,
   "NOISE"
  ],
  [
   33,
   25,
   0,
   26,
   1,
   "GUIDER"
  ],
  [
   34,
   23,
   0,
   26,
   2,
   "SAMPLER"
  ],
  [
   35,
   24,
   0,
   26,
   3,
   "SIGMAS"
  ],
  [
   36,
   21,
   0,
   26,
   4,
   "LATENT"
  ],
  [
   37,
   26,
   0,
   27,
   0,
   "LATENT"
  ],
  [
   38,
   11,
   2,
   28,
   0,
   "VAE"
  ],
  [
   39,
   27,
   0,
   28,
   1,
   "LATENT"
  ],
  [
   40,
   28,
   0,
   29,
   0,
   "IMAGE"
  ],
  [
   41,
   2,
   1,
   29,
   1,
   "AUDIO"
  ],
  [
   42,
   2,
   2,
   29,
   2,
   "FLOAT"
  ],
  [
   43,
   29,
   0,
   30,
   0,
   "VIDEO"
  ],
  [
   44,
   10,
   0,
   31,
   0,
   "IMAGE"
  ],
  [
   45,
   28,
   0,
   31,
   1,
   "IMAGE"
  ],
  [
   46,
   31,
   0,
   32,
   0,
   "IMAGE"
  ],
  [
   47,
   2,
   1,
   32,
   1,
   "AUDIO"
  ],
  [
   48,
   2,
   2,
   32,
   2,
   "FLOAT"
  ],
  [
   49,
   32,
   0,
   33,
   0,
   "VIDEO"
  ]
 ],
 "groups": [],
 "config": {},
 "extra": {
  "ds": {
   "scale": 0.55,
   "offset": [
    100,
    700
   ]
  },
  "frontendVersion": "1.42.8"
 },
 "version": 0.4
}
WORKFLOW_EOF_3
fi

# SeedVR2 restore workflow (needs the SeedVR2 node and models above).
if is_true "${DOWNLOAD_SEEDVR2:-true}" && [ ! -f "$APP_WORKFLOWS/SeedVR2_Restore_Video.json" ]; then
cat > "$APP_WORKFLOWS/SeedVR2_Restore_Video.json" <<'WORKFLOW_EOF_4'
{
 "id": "43584161-fa2a-460f-ae4a-6c89c3d9e5e5",
 "revision": 0,
 "last_node_id": 16,
 "last_link_id": 23,
 "nodes": [
  {
   "id": 1,
   "type": "LoadVideo",
   "pos": [
    0,
    0
   ],
   "size": [
    380,
    520
   ],
   "flags": {},
   "order": 0,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      1
     ]
    }
   ],
   "widgets_values": [
    "your_video.mp4",
    "image"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "LoadVideo"
   },
   "title": "Load Video (your clip)"
  },
  {
   "id": 2,
   "type": "GetVideoComponents",
   "pos": [
    420,
    0
   ],
   "size": [
    230,
    90
   ],
   "flags": {},
   "order": 1,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 1
    }
   ],
   "outputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "links": [
      2,
      6,
      15
     ]
    },
    {
     "name": "audio",
     "type": "AUDIO",
     "links": [
      11,
      21
     ]
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "links": [
      12,
      22
     ]
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "GetVideoComponents"
   }
  },
  {
   "id": 3,
   "type": "GetImageSizeAndCount",
   "pos": [
    420,
    140
   ],
   "size": [
    230,
    110
   ],
   "flags": {},
   "order": 2,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 2
    }
   ],
   "outputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "links": []
    },
    {
     "name": "width",
     "type": "INT",
     "links": [
      3
     ]
    },
    {
     "name": "height",
     "type": "INT",
     "links": [
      4
     ]
    },
    {
     "name": "count",
     "type": "INT",
     "links": []
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "GetImageSizeAndCount"
   },
   "title": "Source size"
  },
  {
   "id": 4,
   "type": "PrimitiveFloat",
   "pos": [
    420,
    300
   ],
   "size": [
    300,
    60
   ],
   "flags": {},
   "order": 3,
   "mode": 0,
   "inputs": [],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": [
      5
     ]
    }
   ],
   "widgets_values": [
    1.0
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "PrimitiveFloat"
   },
   "title": "Scale (1.0 = same size, 2.0 = double)",
   "color": "#322",
   "bgcolor": "#533"
  },
  {
   "id": 5,
   "type": "ComfyMathExpression",
   "pos": [
    760,
    140
   ],
   "size": [
    300,
    120
   ],
   "flags": {},
   "order": 4,
   "mode": 0,
   "inputs": [
    {
     "name": "values.a",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 3,
     "label": "a"
    },
    {
     "name": "values.b",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 4,
     "shape": 7,
     "label": "b"
    },
    {
     "name": "values.c",
     "type": "FLOAT,INT,BOOLEAN",
     "link": 5,
     "shape": 7,
     "label": "c"
    }
   ],
   "outputs": [
    {
     "name": "FLOAT",
     "type": "FLOAT",
     "links": []
    },
    {
     "name": "INT",
     "type": "INT",
     "links": [
      9
     ]
    },
    {
     "name": "BOOL",
     "type": "BOOLEAN",
     "links": []
    }
   ],
   "widgets_values": [
    "round(min(a, b) * c / 2) * 2"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ComfyMathExpression"
   },
   "title": "Short side x scale"
  },
  {
   "id": 6,
   "type": "SeedVR2LoadDiTModel",
   "pos": [
    0,
    600
   ],
   "size": [
    380,
    230
   ],
   "flags": {},
   "order": 5,
   "mode": 0,
   "inputs": [
    {
     "name": "torch_compile_args",
     "shape": 7,
     "type": "TORCH_COMPILE_ARGS",
     "link": null
    },
    {
     "name": "model",
     "type": "COMBO",
     "widget": {
      "name": "model"
     },
     "link": null
    },
    {
     "name": "device",
     "type": "COMBO",
     "widget": {
      "name": "device"
     },
     "link": null
    },
    {
     "name": "blocks_to_swap",
     "shape": 7,
     "type": "INT",
     "widget": {
      "name": "blocks_to_swap"
     },
     "link": null
    },
    {
     "name": "swap_io_components",
     "shape": 7,
     "type": "BOOLEAN",
     "widget": {
      "name": "swap_io_components"
     },
     "link": null
    },
    {
     "name": "offload_device",
     "shape": 7,
     "type": "COMBO",
     "widget": {
      "name": "offload_device"
     },
     "link": null
    },
    {
     "name": "cache_model",
     "shape": 7,
     "type": "BOOLEAN",
     "widget": {
      "name": "cache_model"
     },
     "link": null
    },
    {
     "name": "attention_mode",
     "shape": 7,
     "type": "COMBO",
     "widget": {
      "name": "attention_mode"
     },
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "SEEDVR2_DIT",
     "type": "SEEDVR2_DIT",
     "links": [
      7
     ]
    }
   ],
   "widgets_values": [
    "seedvr2_ema_3b_fp16.safetensors",
    "cuda:0",
    0,
    false,
    "cpu",
    false,
    "sdpa"
   ],
   "properties": {
    "aux_id": "numz/ComfyUI-SeedVR2_VideoUpscaler",
    "ver": "f7362118d67db1045f4374428a0f5c814c7d0b7a",
    "Node name for S&R": "SeedVR2LoadDiTModel"
   },
   "title": "SeedVR2 model (3B = gentle, 7B = stronger)",
   "color": "#322",
   "bgcolor": "#533"
  },
  {
   "id": 7,
   "type": "SeedVR2LoadVAEModel",
   "pos": [
    0,
    870
   ],
   "size": [
    380,
    330
   ],
   "flags": {},
   "order": 6,
   "mode": 0,
   "inputs": [
    {
     "name": "torch_compile_args",
     "shape": 7,
     "type": "TORCH_COMPILE_ARGS",
     "link": null
    },
    {
     "name": "model",
     "type": "COMBO",
     "widget": {
      "name": "model"
     },
     "link": null
    },
    {
     "name": "device",
     "type": "COMBO",
     "widget": {
      "name": "device"
     },
     "link": null
    },
    {
     "name": "encode_tiled",
     "shape": 7,
     "type": "BOOLEAN",
     "widget": {
      "name": "encode_tiled"
     },
     "link": null
    },
    {
     "name": "encode_tile_size",
     "shape": 7,
     "type": "INT",
     "widget": {
      "name": "encode_tile_size"
     },
     "link": null
    },
    {
     "name": "encode_tile_overlap",
     "shape": 7,
     "type": "INT",
     "widget": {
      "name": "encode_tile_overlap"
     },
     "link": null
    },
    {
     "name": "decode_tiled",
     "shape": 7,
     "type": "BOOLEAN",
     "widget": {
      "name": "decode_tiled"
     },
     "link": null
    },
    {
     "name": "decode_tile_size",
     "shape": 7,
     "type": "INT",
     "widget": {
      "name": "decode_tile_size"
     },
     "link": null
    },
    {
     "name": "decode_tile_overlap",
     "shape": 7,
     "type": "INT",
     "widget": {
      "name": "decode_tile_overlap"
     },
     "link": null
    },
    {
     "name": "tile_debug",
     "shape": 7,
     "type": "COMBO",
     "widget": {
      "name": "tile_debug"
     },
     "link": null
    },
    {
     "name": "offload_device",
     "shape": 7,
     "type": "COMBO",
     "widget": {
      "name": "offload_device"
     },
     "link": null
    },
    {
     "name": "cache_model",
     "shape": 7,
     "type": "BOOLEAN",
     "widget": {
      "name": "cache_model"
     },
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "SEEDVR2_VAE",
     "type": "SEEDVR2_VAE",
     "links": [
      8
     ]
    }
   ],
   "widgets_values": [
    "ema_vae_fp16.safetensors",
    "cuda:0",
    true,
    1024,
    128,
    true,
    768,
    128,
    "false",
    "cpu",
    false
   ],
   "properties": {
    "aux_id": "numz/ComfyUI-SeedVR2_VideoUpscaler",
    "ver": "f7362118d67db1045f4374428a0f5c814c7d0b7a",
    "Node name for S&R": "SeedVR2LoadVAEModel"
   }
  },
  {
   "id": 8,
   "type": "SeedVR2VideoUpscaler",
   "pos": [
    1100,
    0
   ],
   "size": [
    380,
    420
   ],
   "flags": {},
   "order": 7,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 6
    },
    {
     "name": "dit",
     "type": "SEEDVR2_DIT",
     "link": 7
    },
    {
     "name": "vae",
     "type": "SEEDVR2_VAE",
     "link": 8
    },
    {
     "name": "seed",
     "type": "INT",
     "widget": {
      "name": "seed"
     },
     "link": null
    },
    {
     "name": "resolution",
     "type": "INT",
     "widget": {
      "name": "resolution"
     },
     "link": 9
    },
    {
     "name": "max_resolution",
     "type": "INT",
     "widget": {
      "name": "max_resolution"
     },
     "link": null
    },
    {
     "name": "batch_size",
     "type": "INT",
     "widget": {
      "name": "batch_size"
     },
     "link": null
    },
    {
     "name": "uniform_batch_size",
     "type": "BOOLEAN",
     "widget": {
      "name": "uniform_batch_size"
     },
     "link": null
    },
    {
     "name": "color_correction",
     "type": "COMBO",
     "widget": {
      "name": "color_correction"
     },
     "link": null
    },
    {
     "name": "temporal_overlap",
     "shape": 7,
     "type": "INT",
     "widget": {
      "name": "temporal_overlap"
     },
     "link": null
    },
    {
     "name": "prepend_frames",
     "shape": 7,
     "type": "INT",
     "widget": {
      "name": "prepend_frames"
     },
     "link": null
    },
    {
     "name": "input_noise_scale",
     "shape": 7,
     "type": "FLOAT",
     "widget": {
      "name": "input_noise_scale"
     },
     "link": null
    },
    {
     "name": "latent_noise_scale",
     "shape": 7,
     "type": "FLOAT",
     "widget": {
      "name": "latent_noise_scale"
     },
     "link": null
    },
    {
     "name": "offload_device",
     "shape": 7,
     "type": "COMBO",
     "widget": {
      "name": "offload_device"
     },
     "link": null
    },
    {
     "name": "enable_debug",
     "shape": 7,
     "type": "BOOLEAN",
     "widget": {
      "name": "enable_debug"
     },
     "link": null
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      10,
      14
     ]
    }
   ],
   "widgets_values": [
    42,
    "fixed",
    1080,
    0,
    33,
    true,
    "lab",
    3,
    0,
    0.0,
    0.0,
    "cpu",
    false
   ],
   "properties": {
    "aux_id": "numz/ComfyUI-SeedVR2_VideoUpscaler",
    "ver": "f7362118d67db1045f4374428a0f5c814c7d0b7a",
    "Node name for S&R": "SeedVR2VideoUpscaler"
   },
   "title": "SeedVR2 restore"
  },
  {
   "id": 9,
   "type": "CreateVideo",
   "pos": [
    1520,
    0
   ],
   "size": [
    240,
    80
   ],
   "flags": {},
   "order": 8,
   "mode": 0,
   "inputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "link": 10
    },
    {
     "name": "audio",
     "type": "AUDIO",
     "link": 11,
     "shape": 7
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "link": 12,
     "widget": {
      "name": "fps"
     }
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      13
     ]
    }
   ],
   "widgets_values": [
    24
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CreateVideo"
   }
  },
  {
   "id": 10,
   "type": "SaveVideo",
   "pos": [
    1800,
    0
   ],
   "size": [
    420,
    560
   ],
   "flags": {},
   "order": 9,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 13
    }
   ],
   "outputs": [],
   "widgets_values": [
    "video/SeedVR2",
    "auto",
    "auto"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SaveVideo"
   },
   "title": "Restored video"
  },
  {
   "id": 11,
   "type": "ImageResizeKJv2",
   "pos": [
    1520,
    600
   ],
   "size": [
    300,
    260
   ],
   "flags": {},
   "order": 10,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 15
    },
    {
     "name": "mask",
     "type": "MASK",
     "link": null,
     "shape": 7
    },
    {
     "name": "width",
     "type": "INT",
     "link": 16,
     "widget": {
      "name": "width"
     }
    },
    {
     "name": "height",
     "type": "INT",
     "link": 17,
     "widget": {
      "name": "height"
     }
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      18
     ]
    },
    {
     "name": "width",
     "type": "INT",
     "links": []
    },
    {
     "name": "height",
     "type": "INT",
     "links": []
    },
    {
     "name": "mask",
     "type": "MASK",
     "links": []
    }
   ],
   "widgets_values": [
    1024,
    1536,
    "lanczos",
    "stretch",
    "0, 0, 0",
    "center",
    2,
    "cpu"
   ],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "ImageResizeKJv2"
   },
   "title": "Original at output size (for comparison)"
  },
  {
   "id": 12,
   "type": "GetImageSizeAndCount",
   "pos": [
    1520,
    900
   ],
   "size": [
    230,
    110
   ],
   "flags": {},
   "order": 11,
   "mode": 0,
   "inputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "link": 14
    }
   ],
   "outputs": [
    {
     "name": "image",
     "type": "IMAGE",
     "links": [
      19
     ]
    },
    {
     "name": "width",
     "type": "INT",
     "links": [
      16
     ]
    },
    {
     "name": "height",
     "type": "INT",
     "links": [
      17
     ]
    },
    {
     "name": "count",
     "type": "INT",
     "links": []
    }
   ],
   "widgets_values": [],
   "properties": {
    "cnr_id": "comfyui-kjnodes",
    "ver": "d0d61754bf7fa57f2abb4714cdf79058f5862a55",
    "Node name for S&R": "GetImageSizeAndCount"
   },
   "title": "Output size"
  },
  {
   "id": 13,
   "type": "ImageStitch",
   "pos": [
    1860,
    600
   ],
   "size": [
    270,
    150
   ],
   "flags": {},
   "order": 12,
   "mode": 0,
   "inputs": [
    {
     "name": "image1",
     "type": "IMAGE",
     "link": 18
    },
    {
     "name": "image2",
     "type": "IMAGE",
     "link": 19,
     "shape": 7
    }
   ],
   "outputs": [
    {
     "name": "IMAGE",
     "type": "IMAGE",
     "links": [
      20
     ]
    }
   ],
   "widgets_values": [
    "right",
    false,
    0,
    "white"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "ImageStitch"
   },
   "title": "Side by side (before | after)"
  },
  {
   "id": 14,
   "type": "CreateVideo",
   "pos": [
    1860,
    800
   ],
   "size": [
    240,
    80
   ],
   "flags": {},
   "order": 13,
   "mode": 0,
   "inputs": [
    {
     "name": "images",
     "type": "IMAGE",
     "link": 20
    },
    {
     "name": "audio",
     "type": "AUDIO",
     "link": 21,
     "shape": 7
    },
    {
     "name": "fps",
     "type": "FLOAT",
     "link": 22,
     "widget": {
      "name": "fps"
     }
    }
   ],
   "outputs": [
    {
     "name": "VIDEO",
     "type": "VIDEO",
     "links": [
      23
     ]
    }
   ],
   "widgets_values": [
    24
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "CreateVideo"
   }
  },
  {
   "id": 15,
   "type": "SaveVideo",
   "pos": [
    2260,
    0
   ],
   "size": [
    600,
    560
   ],
   "flags": {},
   "order": 14,
   "mode": 0,
   "inputs": [
    {
     "name": "video",
     "type": "VIDEO",
     "link": 23
    }
   ],
   "outputs": [],
   "widgets_values": [
    "video/SeedVR2_compare",
    "auto",
    "auto"
   ],
   "properties": {
    "cnr_id": "comfy-core",
    "ver": "0.18.2",
    "Node name for S&R": "SaveVideo"
   },
   "title": "Before | after comparison"
  },
  {
   "id": 16,
   "type": "MarkdownNote",
   "pos": [
    0,
    -560
   ],
   "size": [
    560,
    520
   ],
   "flags": {},
   "order": 15,
   "mode": 0,
   "inputs": [],
   "outputs": [],
   "widgets_values": [
    "## SeedVR2 restore (sharpen and clean up a finished clip)\n\n1. **Load Video**: upload the clip.\n2. Queue. You get the restored video and a before | after comparison in `output/video`. The audio is copied from your original.\n\nSettings (red):\n- **Scale**: 1.0 keeps the size (just adds detail). 1.5 or 2.0 also upscales, and takes much longer.\n- **SeedVR2 model**: `seedvr2_ema_3b_fp16` (default) is gentler and faster. `seedvr2_ema_7b_fp16` restores more but is about twice as slow; `..._7b_sharp_...` pushes detail further. Models not on the pod download themselves the first time you pick them (several GB, a few minutes).\n\nIn **SeedVR2 restore**:\n- **color_correction** `lab` keeps the original colors.\n- **batch_size** (33): frames processed together. Bigger = steadier but more memory. Use 4n+1 numbers (17, 33, 49...). Out of memory: lower it to 17.\n- **input_noise_scale**: if the result looks plasticky or over-sharpened, try 0.1-0.2.\n\nFirst run takes longer (model loading)."
   ],
   "properties": {
    "Node name for S&R": "MarkdownNote"
   },
   "title": "How to use"
  }
 ],
 "links": [
  [
   1,
   1,
   0,
   2,
   0,
   "VIDEO"
  ],
  [
   2,
   2,
   0,
   3,
   0,
   "IMAGE"
  ],
  [
   3,
   3,
   1,
   5,
   0,
   "INT"
  ],
  [
   4,
   3,
   2,
   5,
   1,
   "INT"
  ],
  [
   5,
   4,
   0,
   5,
   2,
   "FLOAT"
  ],
  [
   6,
   2,
   0,
   8,
   0,
   "IMAGE"
  ],
  [
   7,
   6,
   0,
   8,
   1,
   "SEEDVR2_DIT"
  ],
  [
   8,
   7,
   0,
   8,
   2,
   "SEEDVR2_VAE"
  ],
  [
   9,
   5,
   1,
   8,
   4,
   "INT"
  ],
  [
   10,
   8,
   0,
   9,
   0,
   "IMAGE"
  ],
  [
   11,
   2,
   1,
   9,
   1,
   "AUDIO"
  ],
  [
   12,
   2,
   2,
   9,
   2,
   "FLOAT"
  ],
  [
   13,
   9,
   0,
   10,
   0,
   "VIDEO"
  ],
  [
   14,
   8,
   0,
   12,
   0,
   "IMAGE"
  ],
  [
   15,
   2,
   0,
   11,
   0,
   "IMAGE"
  ],
  [
   16,
   12,
   1,
   11,
   2,
   "INT"
  ],
  [
   17,
   12,
   2,
   11,
   3,
   "INT"
  ],
  [
   18,
   11,
   0,
   13,
   0,
   "IMAGE"
  ],
  [
   19,
   12,
   0,
   13,
   1,
   "IMAGE"
  ],
  [
   20,
   13,
   0,
   14,
   0,
   "IMAGE"
  ],
  [
   21,
   2,
   1,
   14,
   1,
   "AUDIO"
  ],
  [
   22,
   2,
   2,
   14,
   2,
   "FLOAT"
  ],
  [
   23,
   14,
   0,
   15,
   0,
   "VIDEO"
  ]
 ],
 "groups": [],
 "config": {},
 "extra": {
  "ds": {
   "scale": 0.6,
   "offset": [
    100,
    700
   ]
  },
  "frontendVersion": "1.42.8"
 },
 "version": 0.4
}
WORKFLOW_EOF_4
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

# --- 7. SeedVR2 custom node (after the PyTorch upgrade, so it can't change PyTorch) --
SEEDVR2_COMMIT="f7362118d67db1045f4374428a0f5c814c7d0b7a"   # version the workflow was built for
install_seedvr2() {
  local dir="/app/ComfyUI/custom_nodes/ComfyUI-SeedVR2_VideoUpscaler"
  local py="$BLACKWELL_PYTHON"
  if [ ! -f "$dir/__init__.py" ]; then
    rm -rf "$dir"
    if ! { git clone -q https://github.com/numz/ComfyUI-SeedVR2_VideoUpscaler "$dir" \
           && git -C "$dir" checkout -q "$SEEDVR2_COMMIT"; } 2>/dev/null; then
      rm -rf "$dir"; mkdir -p "$dir"
      curl -fsSL "https://github.com/numz/ComfyUI-SeedVR2_VideoUpscaler/archive/$SEEDVR2_COMMIT.tar.gz" \
        | tar -xz --strip-components=1 -C "$dir" || { rm -rf "$dir"; log "WARNING: couldn't download the SeedVR2 node"; return 1; }
    fi
  fi
  [ -x "$py" ] || return 0
  # Install only what's missing, and pin PyTorch so nothing replaces it.
  local missing
  missing="$("$py" - <<'PY'
import importlib.util
mods = {"omegaconf": "omegaconf>=2.3.0", "diffusers": "diffusers>=0.33.1", "peft": "peft>=0.17.0",
        "rotary_embedding_torch": "rotary_embedding_torch>=0.5.3", "gguf": "gguf",
        "cv2": "opencv-python-headless", "matplotlib": "matplotlib"}
print(" ".join(v for k, v in mods.items() if importlib.util.find_spec(k) is None))
PY
)"
  if [ -n "$missing" ]; then
    local pins; pins="$(mktemp)"
    "$py" - >"$pins" <<'PY'
from importlib.metadata import version, PackageNotFoundError
for p in ("torch", "torchvision", "torchaudio"):
    try:
        print("%s==%s" % (p, version(p)))
    except PackageNotFoundError:
        pass
PY
    local inst
    if "$py" -m uv --version >/dev/null 2>&1; then inst=("$py" -m uv pip install --python "$py")
    else inst=("$py" -m pip install --quiet); fi
    # shellcheck disable=SC2086
    if ! "${inst[@]}" $missing -c "$pins" >/tmp/seedvr2-install.log 2>&1; then
      rm -f "$pins"
      log "WARNING: couldn't install SeedVR2's Python packages (see /tmp/seedvr2-install.log)"; return 1
    fi
    rm -f "$pins"
  fi
  log "SeedVR2 node ready"
}
if is_true "${DOWNLOAD_SEEDVR2:-true}"; then install_seedvr2 || true; fi

if [ "$FAILED" -gt 0 ]; then
  log "DONE with $FAILED failed download(s) in $((SECONDS - START))s - see WARNING lines above."
else
  log "DONE - all downloads finished in $((SECONDS - START))s. Handing over to the template's setup."
fi
exit 0
