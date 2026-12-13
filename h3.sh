#!/bin/bash
set -euo pipefail

LOG_FILE="/workspace/h3-background.log"
# If the log file can't be created (e.g. /workspace not mounted yet), fall back
# to /dev/null so tee never kills the watcher.
touch "$LOG_FILE" 2>/dev/null || LOG_FILE="/dev/null"

(
  set -euo pipefail

  COMFY_ROOT="/workspace/runpod-slim/ComfyUI"
  CUSTOM_NODES_DIR="$COMFY_ROOT/custom_nodes"
  RGTHREE_NODE_DIR="$CUSTOM_NODES_DIR/rgthree-comfy"
  MODELS_DIR="$COMFY_ROOT/models"
  TMP_DIR="/workspace/hf-downloads"
  HEALTH_URL="http://127.0.0.1:8188"

  source <(curl -fsSL "https://raw.githubusercontent.com/samh-ai/AI-Rebels-config/main/registry.sh")
  # If that fetch fails, `source` still succeeds on empty input and the script would
  # crash later with a confusing "unbound variable". Catch it here with a clear message.
  if ! declare -p HF_MODELS >/dev/null 2>&1; then
    echo "SETUP FAILED: could not load registry.sh (HF_MODELS missing). Redeploy the pod."
    exit 1
  fi

  # Set INCLUDE_H3_BASE=true (RunPod env var) to also download the stock H3 models:
  # the first/last-frame i2v model, the stock ref2va model and the FL2V Turbo LoRA.
  # Default false: PRISM alone, which saves ~40 GB of disk and download time.
  # You need the base models only for your older MiniMax_H3-i2v workflow.
  INCLUDE_H3_BASE="${INCLUDE_H3_BASE:-false}"
  # TORCH_CU130 (default true): see the CUDA 13 PyTorch section below.
  PRISM_URL="https://huggingface.co/OliviaRossi/Minimax-h3_Singularity-x-10Eros-Max_PRISM/resolve/main/PRISM_DMAD_PDMD_int8.safetensors"

  # Keep Xet's high-performance transfers, but bound its buffers and run no more
  # than two model downloads at once to reduce OOM risk on the 28GB pod.
  export HF_HUB_ENABLE_HF_TRANSFER=1
  export HF_XET_HIGH_PERFORMANCE=1
  export HF_XET_RECONSTRUCTION_DOWNLOAD_BUFFER_SIZE=4gb
  export HF_XET_RECONSTRUCTION_DOWNLOAD_BUFFER_PERFILE_SIZE=2gb
  export HF_XET_RECONSTRUCTION_DOWNLOAD_BUFFER_LIMIT=4gb
  export HF_HUB_DOWNLOAD_TIMEOUT=60
  # aria2c writes straight to disk (no Xet buffering), so 4 files at once is safe.
  # 4 files x 8 connections = 32 connections, same order as the measured 261 MB/s test.
  # The Xet settings above only matter if we fall back to hf download.
  MAX_PARALLEL_DOWNLOADS=4

  # Belt-and-suspenders even with xet disabled: HF_HUB_DOWNLOAD_TIMEOUT only bounds the
  # HTTP read timeout, not the whole `hf download` process, so a stuck download could still
  # hang the script indefinitely otherwise. Same fix as clone_node: wrap in `timeout
  # --kill-after` (plain `timeout N` only sends SIGTERM at N and then waits for the child -
  # if the child ignores it, timeout blocks forever too; measured elsewhere in this script).
  # 3 attempts, since huggingface_hub resumes partial local-dir downloads from where they
  # left off rather than restarting, so a retry after a timeout is cheap, not a full redo.
  # 1800s here rather than the 600s the other configs use. This queue's two big files are
  # 19.5GB (the diffusion model) and 14.6GB (the 32B text encoder) - far larger than anything
  # krea2v2.sh pulls - and with 4 downloads sharing bandwidth a 600s cap would burn all 3
  # attempts on a transfer that was progressing fine. Resume-on-retry means the longer cap
  # costs nothing on the happy path; it only stops a slow-but-working download being killed.
  DOWNLOAD_TIMEOUT=1800
  DOWNLOAD_KILL_GRACE=30
  if command -v timeout >/dev/null 2>&1; then
    DL_TIMEOUT_CMD="timeout --kill-after=$DOWNLOAD_KILL_GRACE $DOWNLOAD_TIMEOUT"
    DOWNLOAD_LIMIT_DESC="${DOWNLOAD_TIMEOUT}s timeout, SIGKILL at $((DOWNLOAD_TIMEOUT + DOWNLOAD_KILL_GRACE))s"
  else
    DL_TIMEOUT_CMD=""
    DOWNLOAD_LIMIT_DESC="NO TIMEOUT - 'timeout' not found on PATH"
  fi

  # Dec 2026: HF's Xet path (what `hf download` uses) dropped to ~20 MB/s per file,
  # while plain HTTPS on the same resolve URL with parallel connections measured
  # 261 MB/s from the same pod. So model files come down via aria2c, 8 connections
  # per file. Falls back to `hf download` only if aria2c could not be installed.
  ARIA2_OPTS=(-x 8 -s 8 -k 16M -c --file-allocation=none --auto-file-renaming=false
    --allow-overwrite=true --connect-timeout=30 --timeout=60 --max-tries=5 --retry-wait=3
    --summary-interval=0 --console-log-level=warn --download-result=hide --show-console-readout=false)

  download_hf_file() {
    local url="$1"
    local dest_dir="$2"
    local repo repo_path filename dl_tmp attempt rc start tool
    repo="$(echo "$url" | sed -E 's#https://huggingface.co/([^/]+/[^/]+)/.*#\1#')"
    repo_path="$(echo "$url" | sed -E 's#https://huggingface.co/[^/]+/[^/]+/resolve/[^/]+/##')"
    filename="$(basename "$url")"
    dl_tmp="$TMP_DIR/$filename"
    mkdir -p "$dest_dir" "$dl_tmp"
    # Files are only moved into place after a complete download, so a file already in
    # the models folder (e.g. on a network volume) is whole. Don't fetch it again.
    if [ -s "$dest_dir/$filename" ]; then
      echo "Already present, skipping: $filename"
      return 0
    fi
    if command -v aria2c >/dev/null 2>&1; then tool="aria2c"; else tool="hf"; fi
    for attempt in 1 2 3; do
      echo "Downloading: $url (attempt $attempt/3, via $tool, $DOWNLOAD_LIMIT_DESC)"
      start=$SECONDS
      rc=0
      if [ "$tool" = "aria2c" ]; then
        # Spaces in some filenames must be encoded for aria2c. -c resumes a partial
        # file on retry, so a timeout never restarts from zero.
        $DL_TIMEOUT_CMD aria2c "${ARIA2_OPTS[@]}" -d "$dl_tmp" -o "$filename" "${url// /%20}" || rc=$?
        if [ "$rc" -eq 0 ]; then
          mv -f "$dl_tmp/$filename" "$dest_dir/$filename"
        fi
      else
        # All models are public: ignore any HF token so a dead or throttled one can't break downloads.
        $DL_TIMEOUT_CMD env -u HF_TOKEN -u HUGGING_FACE_HUB_TOKEN HF_HUB_DISABLE_IMPLICIT_TOKEN=1 hf download "$repo" "$repo_path" --local-dir "$dl_tmp" || rc=$?
        if [ "$rc" -eq 0 ]; then
          mv -f "$dl_tmp/$repo_path" "$dest_dir/$filename"
        fi
      fi
      if [ "$rc" -eq 0 ]; then
        echo "Finished: $filename in $((SECONDS - start))s (attempt $attempt/3)."
        return 0
      fi
      case "$rc" in
        124) echo "Download of $filename TIMED OUT after $((SECONDS - start))s (attempt $attempt/3)." ;;
        137) echo "Download of $filename ignored SIGTERM, SIGKILLed after $((SECONDS - start))s (attempt $attempt/3)." ;;
        *)   echo "Download of $filename FAILED, $tool exit $rc after $((SECONDS - start))s (attempt $attempt/3)." ;;
      esac
    done
    echo "Download of $filename failed after 3 attempts."
    return 1
  }

  echo "-------------------------------------------------------"
  echo "BACKGROUND WATCHER STARTED: H3 CONFIG"
  echo "-------------------------------------------------------"

  echo "Waiting for ComfyUI root to exist..."
  for i in $(seq 1 300); do
    if [ -d "$COMFY_ROOT" ]; then break; fi
    sleep 2
  done

  if [ ! -d "$COMFY_ROOT" ]; then
    echo "Timed out waiting for ComfyUI root: $COMFY_ROOT"
    exit 1
  fi

  echo "Waiting for ComfyUI server on 8188..."
  for i in $(seq 1 600); do
    if curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then break; fi
    sleep 2
  done

  if ! curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    echo "Timed out waiting for ComfyUI server: $HEALTH_URL"
    exit 1
  fi

  echo "ComfyUI is live at $(git -C "$COMFY_ROOT" describe --tags 2>/dev/null || echo unknown)."
  echo "No core update needed (image bakes a current ComfyUI). Installing custom node(s) and downloading models..."

  # Use ComfyUI's own environment (.venv-cu128) when it exists - that's what the
  # template starts ComfyUI with. (Following the running process with readlink -f
  # resolved the venv's python symlink to /usr/bin/python3.12 and lost the venv.)
  COMFY_PY="$COMFY_ROOT/.venv-cu128/bin/python"
  if [ ! -x "$COMFY_PY" ]; then
    COMFY_PY="$(tr '\0' '\n' < "/proc/$(pgrep -f 'main\.py' | head -1)/cmdline" 2>/dev/null | head -1 || true)"
    [ -x "$COMFY_PY" ] || COMFY_PY="$(command -v python3)"
  fi
  echo "Using interpreter: $COMFY_PY"

  if ! command -v hf >/dev/null 2>&1; then
    "$COMFY_PY" -m pip install -q -U "huggingface_hub[hf_transfer]"
  fi

  # aria2c is not in the image yet. Install it; if apt fails, downloads fall back to hf.
  if ! command -v aria2c >/dev/null 2>&1; then
    echo "Installing aria2c for fast parallel model downloads..."
    if (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq aria2) >/dev/null 2>&1; then
      echo "aria2c installed."
    else
      echo "aria2c install FAILED, falling back to hf download (slower)."
    fi
  fi

  # A pod missing a node is unusable and has to be redeployed, so fail fast and loud
  # rather than spending 20 more minutes downloading models nobody will use.
  # CLONE_TIMEOUT caps the stall: a bad host once hung a clone for 12 minutes before
  # erroring out. HTTP/1.1 avoids the HTTP/2 "curl 92 stream not closed cleanly" failure.
  #
  # Deliberately NOT a shallow clone. --depth 1 saved nothing here (RES4LYF is ~250MB
  # packed and its bulk is blobs at HEAD, not history) while forcing the server to build
  # a custom pack without reachability bitmaps - a long pre-transfer stall that GitHub
  # documents as more expensive than a full fetch, and the likely trigger for the
  # "fetch-pack: unexpected disconnect while reading sideband packet" on attempt 1.
  CLONE_TIMEOUT=1200
  CLONE_KILL_GRACE=30
  if command -v timeout >/dev/null 2>&1; then
    # --kill-after is not optional. Plain `timeout N` only sends SIGTERM at N and then
    # blocks waiting for the child; if the child does not die from SIGTERM it waits
    # forever, so it caps nothing. Measured: `timeout 3` against a SIGTERM-ignoring child
    # returned after 60s, not 3s. That is what left a res4lyf clone silent for 12+ minutes
    # past a 240s "timeout". --kill-after escalates to SIGKILL so the bound is real.
    TIMEOUT_CMD="timeout --kill-after=$CLONE_KILL_GRACE $CLONE_TIMEOUT"
    CLONE_LIMIT_DESC="${CLONE_TIMEOUT}s timeout, SIGKILL at $((CLONE_TIMEOUT + CLONE_KILL_GRACE))s"
  else
    # Never claim a timeout we are not applying - the old code printed "240s timeout"
    # even in this branch, which made an uncapped hang impossible to diagnose from the log.
    TIMEOUT_CMD=""
    CLONE_LIMIT_DESC="NO TIMEOUT - 'timeout' not found on PATH"
  fi

  die() {
    echo "======================================================="
    echo "SETUP FAILED: $1"
    echo "Nothing further will run. Redeploy the pod."
    echo "Failed after $((SECONDS / 60))m$((SECONDS % 60))s."
    echo "======================================================="
    exit 1
  }

  # Trailing args (if any) are top-level directory names to exclude via a partial
  # clone + sparse-checkout, instead of a normal full clone. Use this for repos that
  # bundle large example/doc assets nothing at runtime imports - e.g. RES4LYF is
  # 216MB, of which 212MB (98%) is example_workflows/ and workflows/ screenshots;
  # neither __init__.py nor web/js references either dir. --filter=blob:none means
  # git never transfers blobs for excluded paths at all (this is not the --depth 1
  # shallow clone already ruled out above - that still forces a full custom pack on
  # GitHub's side; blob filtering shrinks the pack itself). Measured against the real
  # repo: 2.9s and 5.6MB instead of the multi-minute stall that was timing out here.
  clone_node() {
    local name="$1" url="$2" dest="$3"; shift 3
    local sparse_exclude=("$@")
    local branch="${CUSTOM_NODE_BRANCH[$name]:-}"
    if [ -d "$dest" ]; then
      # A node left on the volume can be stale: rgthree-comfy's default branch (dev) is
      # frozen at 2023 and hooks execution.recursive_output_delete_if_changed, which
      # current ComfyUI removed, so it fails to import. Move it to the branch pinned in
      # CUSTOM_NODE_BRANCH (or just fast-forward). A failed update is not fatal, the
      # existing copy is still used.
      echo "$name already present, updating instead of cloning."
      if [ -n "$branch" ]; then
        $TIMEOUT_CMD bash -c '
          set -e
          git -C "$1" -c http.version=HTTP/1.1 fetch --quiet origin "$2"
          git -C "$1" checkout --quiet -B "$2" "origin/$2"
        ' _ "$dest" "$branch" || echo "WARNING: could not update $name to $branch, keeping the existing copy."
      else
        $TIMEOUT_CMD git -C "$dest" -c http.version=HTTP/1.1 pull --quiet --ff-only \
          || echo "WARNING: could not update $name, keeping the existing copy."
      fi
      return 0
    fi
    local attempt rc start sparse_pattern p
    for attempt in 1 2; do
      if [ "${#sparse_exclude[@]}" -gt 0 ]; then
        echo "Cloning $name sparse, excluding [${sparse_exclude[*]}] (attempt $attempt/2, $CLONE_LIMIT_DESC)..."
      else
        echo "Cloning $name (attempt $attempt/2, $CLONE_LIMIT_DESC)..."
      fi
      start=$SECONDS
      rc=0
      if [ "${#sparse_exclude[@]}" -gt 0 ]; then
        sparse_pattern="/*"
        for p in "${sparse_exclude[@]}"; do sparse_pattern="$sparse_pattern
!/$p/"; done
        # Whole clone+sparse-checkout+checkout sequence runs under one timeout, same
        # "never hang forever" guarantee as the plain-clone path below.
        $TIMEOUT_CMD bash -c '
          set -e
          git -c http.version=HTTP/1.1 clone --quiet --filter=blob:none --no-checkout --sparse ${4:+--branch "$4"} "$1" "$2"
          git -C "$2" sparse-checkout init --no-cone
          printf "%s\n" "$3" > "$2/.git/info/sparse-checkout"
          git -C "$2" checkout --quiet
        ' _ "$url" "$dest" "$sparse_pattern" "$branch" || rc=$?
      else
        $TIMEOUT_CMD git -c http.version=HTTP/1.1 clone --quiet ${branch:+--branch "$branch"} "$url" "$dest" || rc=$?
      fi
      if [ "$rc" -eq 0 ]; then
        echo "Cloned $name in $((SECONDS - start))s ($(du -sh "$dest" 2>/dev/null | cut -f1))."
        return 0
      fi
      # Say which failure this was. The old code printed one message for every case, so a
      # timeout and a git error were indistinguishable in the log.
      case "$rc" in
        124) echo "Clone of $name TIMED OUT after $((SECONDS - start))s (attempt $attempt/2)." ;;
        137) echo "Clone of $name ignored SIGTERM, SIGKILLed after $((SECONDS - start))s (attempt $attempt/2)." ;;
        *)   echo "Clone of $name FAILED, git exit $rc after $((SECONDS - start))s (attempt $attempt/2)." ;;
      esac
      rm -rf "$dest"
    done
    die "could not clone $name after 2 attempts"
  }

  install_node_reqs() {
    local name="$1" dir="$2"
    if [ -f "$dir/requirements.txt" ]; then
      "$COMFY_PY" -m pip install -q -r "$dir/requirements.txt"
      echo "$name requirements installed."
    fi
  }

  # Newer ComfyUI 403s cross-site browser requests (Sec-Fetch-Site check),
  # which breaks access through the RunPod proxy. --enable-cors-header disables that middleware.
  ARGS_FILE="/workspace/runpod-slim/comfyui_args.txt"
  if [ -f "$ARGS_FILE" ] && ! grep -q "enable-cors-header" "$ARGS_FILE"; then
    echo "--enable-cors-header" >> "$ARGS_FILE"
  fi

  # --- custom node installs ---
  clone_node "rgthree" "${CUSTOM_NODES[rgthree]}" "$RGTHREE_NODE_DIR"
  install_node_reqs "rgthree" "$RGTHREE_NODE_DIR"
  clone_node "MiniMaxH3Mod" "${CUSTOM_NODES[minimaxh3mod]}" "$CUSTOM_NODES_DIR/ComfyUI-MiniMaxH3Mod"
  install_node_reqs "MiniMaxH3Mod" "$CUSTOM_NODES_DIR/ComfyUI-MiniMaxH3Mod"
  # --- end custom node installs ---

  # ComfyUI 0.30.0 renamed comfy/logging.py -> comfy/internal_logging.py.
  # Flag any custom node still importing the old path so a failed import is
  # obvious in the log instead of showing up as a missing node in the UI.
  if grep -rn "comfy\.logging\|from comfy import logging" "$CUSTOM_NODES_DIR" 2>/dev/null; then
    echo "WARNING: custom node(s) above import comfy.logging, removed in ComfyUI 0.30.0."
  else
    echo "No custom node references to the removed comfy.logging module."
  fi

  rm -rf "$TMP_DIR"
  mkdir -p "$TMP_DIR"

  # Download registered models in bounded batches to limit memory use.
  # Biggest files first, so they start at once and the small LoRAs fill in around them.
  ALL_DOWNLOAD_QUEUE=(
    "$PRISM_URL|$MODELS_DIR/diffusion_models"
    "${HF_MODELS[qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors]}|$MODELS_DIR/text_encoders"
  )
  if [ "$INCLUDE_H3_BASE" = "true" ]; then
    echo "INCLUDE_H3_BASE=true: also downloading the stock H3 models."
    ALL_DOWNLOAD_QUEUE+=(
      "${HF_MODELS[minimax_h3_fl2va_pruned_int8_convrot.safetensors]}|$MODELS_DIR/diffusion_models"
      "${HF_MODELS[minimax_h3_ref2va_pruned_int8_convrot.safetensors]}|$MODELS_DIR/diffusion_models"
      "${HF_MODELS[minimax_h3_fl2v_turbo_8step_v1.0_comfyui_bf16.safetensors]}|$MODELS_DIR/loras"
    )
  else
    echo "Skipping stock H3 models (set INCLUDE_H3_BASE=true to include them)."
  fi
  ALL_DOWNLOAD_QUEUE+=(
    "${HF_MODELS[minimax_h3_video_vae_fp16.safetensors]}|$MODELS_DIR/vae"
    "${HF_MODELS[minimax_h3_audio_vae_fp32.safetensors]}|$MODELS_DIR/vae"
    "${HF_MODELS[MysticXXX_MMH3-V4.safetensors]}|$MODELS_DIR/loras"
    "${HF_MODELS[MysticXXX_MMH3-V5.safetensors]}|$MODELS_DIR/loras"
    "${HF_MODELS[MysticXXX_MMH3-V5-ref2va.safetensors]}|$MODELS_DIR/loras"
    "${HF_MODELS[hmmasturbation_v2.safetensors]}|$MODELS_DIR/loras"
    "${HF_MODELS[H3_VBVR_Pro_attn_only.safetensors]}|$MODELS_DIR/loras"
    "${HF_MODELS[h3_character_swap_pro4500_1000.safetensors]}|$MODELS_DIR/loras"
    # Frame interpolation model (66 MB) used by the Civitai PRISM workflow's final step.
    "https://huggingface.co/Comfy-Org/frame_interpolation/resolve/main/frame_interpolation/film_net_fp16.safetensors|$MODELS_DIR/frame_interpolation"
  )

  # Warn (don't stop) if the disk looks too small: ~20 GB PRISM + ~15 GB text encoder
  # + LoRAs/VAEs, plus ~40 GB more with the base models.
  NEED_GB=45
  if [ "$INCLUDE_H3_BASE" = "true" ]; then NEED_GB=85; fi
  FREE_GB="$(df -BG --output=avail "$MODELS_DIR" 2>/dev/null | tail -1 | tr -dc '0-9')"
  if [ -n "$FREE_GB" ] && [ "$FREE_GB" -lt "$NEED_GB" ]; then
    echo "WARNING: only ${FREE_GB} GB free in $MODELS_DIR, about ${NEED_GB} GB needed (less if files are already there)."
  fi

  # Refill pool: keep MAX_PARALLEL_DOWNLOADS files in flight and start the next one the
  # moment any finishes, so a big model never holds up the queue. Each file is still its
  # own download_hf_file process with its own log lines, timeout and retries. Failures
  # don't stop the others; every failed filename is listed at the end, then we die.
  declare -A DOWNLOAD_PID_FILE=()
  FAILED_DOWNLOADS=()

  reap_one_download() {
    local done_pid="" rc=0
    wait -n -p done_pid "${!DOWNLOAD_PID_FILE[@]}" || rc=$?
    if [ -z "$done_pid" ]; then return 0; fi
    if [ "$rc" -ne 0 ]; then FAILED_DOWNLOADS+=("${DOWNLOAD_PID_FILE[$done_pid]}"); fi
    unset "DOWNLOAD_PID_FILE[$done_pid]"
  }


  # ---- Optional: CUDA 13 PyTorch (fast NVFP4 path for H3's text encoder) ------------
  # TORCH_CU130=false (RunPod env var) skips this. Installs the CUDA 13 build of the
  # same PyTorch version into ComfyUI's venv, in the background while models download.
  # The image's own PyTorch (in system site-packages) is never touched: if anything
  # fails, the packages added to the venv are removed again and ComfyUI uses the
  # original. Details: /workspace/torch-cu130.log
  TORCH_CU130="${TORCH_CU130:-true}"
  TORCH_LOG=/workspace/torch-cu130.log
  TORCH_RESULT=/workspace/.torch-cu130-result

  torch_cu130_upgrade() {
    local py="$COMFY_PY" drv old new sp before deps start=$SECONDS attempt
    drv="$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9][0-9]*\).*/\1/p' | head -1 || true)"
    if [ -z "$drv" ] || [ "$drv" -lt 13 ]; then
      echo "[torch] Driver supports CUDA ${drv:-unknown} - keeping the image's PyTorch."
      echo skipped > "$TORCH_RESULT"; return 0
    fi
    old="$("$py" - 2>/dev/null <<'PY' || true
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
    case "$old" in
      "") echo "[torch] Couldn't read the PyTorch version - skipping."; echo skipped > "$TORCH_RESULT"; return 0 ;;
      *+cu13*) echo "[torch] PyTorch already uses CUDA 13."; echo ok > "$TORCH_RESULT"; return 0 ;;
    esac
    new="$(echo "$old" | sed -E 's/\+cu[0-9]+//g; s/(==[^ ]+)/\1+cu130/g')"
    sp="$("$py" -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])' 2>/dev/null || true)"
    if [ ! -d "$sp" ]; then
      echo "[torch] Couldn't find the venv's site-packages - skipping."; echo skipped > "$TORCH_RESULT"; return 0
    fi
    # Names of packages already in the venv, so a rollback removes only what we add.
    before="$(ls "$sp" | sed -n 's/^\([^-]*\)-.*\.dist-info$/\1/p' | tr '[:upper:]' '[:lower:]' | tr '_' '-' | sort -u || true)"
    echo "[torch] Driver supports CUDA $drv - installing the CUDA 13 build of PyTorch ($old) into ComfyUI's venv..."
    : > "$TORCH_LOG"
    local pipi=("$py" -m pip install --timeout 300 --retries 5 --disable-pip-version-check)
    local tmo=(); command -v timeout >/dev/null 2>&1 && tmo=(timeout --kill-after=30 1200)

    torch_ok=0
    # Step 1: PyTorch itself from PyTorch's server, without dependencies.
    for attempt in 1 2; do
      echo "=== step 1 (PyTorch wheels), try $attempt ===" >> "$TORCH_LOG"
      # shellcheck disable=SC2086
      if "${tmo[@]}" "${pipi[@]}" --no-deps $new --index-url https://download.pytorch.org/whl/cu130 >> "$TORCH_LOG" 2>&1; then
        torch_ok=1; break
      fi
      sleep 10
    done
    # Step 2: its dependencies (with extras such as cuda-toolkit[cudart,...]) from PyPI.
    if [ "$torch_ok" = 1 ]; then
      deps="$("$py" - 2>> "$TORCH_LOG" <<'PY' || true
from importlib.metadata import requires
from packaging.requirements import Requirement
out = []
for pkg in ("torch", "torchvision", "torchaudio"):
    try:
        reqs = requires(pkg) or []
    except Exception:
        continue
    for r in reqs:
        req = Requirement(r)
        if req.marker is not None and not req.marker.evaluate({"extra": ""}):
            continue
        name = req.name.lower()
        if name in ("torch", "torchvision", "torchaudio"):
            continue
        extras = "[" + ",".join(sorted(req.extras)) + "]" if req.extras else ""
        out.append(name + extras + str(req.specifier).replace(" ", ""))
print(" ".join(sorted(set(out))))
PY
)"
      echo "=== step 2 (dependencies from PyPI): $deps ===" >> "$TORCH_LOG"
      torch_ok=0
      for attempt in 1 2; do
        set -f
        # shellcheck disable=SC2086
        if "${tmo[@]}" "${pipi[@]}" $deps --index-url https://pypi.org/simple >> "$TORCH_LOG" 2>&1; then
          torch_ok=1
        fi
        set +f
        [ "$torch_ok" = 1 ] && break
        sleep 10
      done
    fi
    # Test: CUDA 13 build, matmul, cuDNN convolutions, attention, and an NVRTC kernel
    # (a missing NVRTC/cuDNN library broke an earlier CUDA 13 attempt on this image).
    if [ "$torch_ok" = 1 ] && "${tmo[@]}" "$py" - >> "$TORCH_LOG" 2>&1 <<'PY'
import torch, torch.nn.functional as F
assert (torch.version.cuda or "").startswith("13"), torch.version.cuda
assert torch.backends.cudnn.is_available(), "cuDNN not available"
d = "cuda"
a = torch.randn(512, 512, device=d, dtype=torch.bfloat16)
_ = (a @ a).float().sum().item()
x = torch.randn(1, 8, 4, 32, 32, device=d, dtype=torch.bfloat16)
_ = F.conv3d(x, torch.randn(8, 8, 3, 3, 3, device=d, dtype=torch.bfloat16), padding=1).float().sum().item()
_ = F.conv2d(x[:, :, 0], torch.randn(8, 8, 3, 3, device=d, dtype=torch.bfloat16), padding=1).float().sum().item()
q = torch.randn(1, 4, 64, 64, device=d, dtype=torch.bfloat16)
_ = F.scaled_dot_product_attention(q, q, q).float().sum().item()
from torch.cuda import jiterator
f = jiterator._create_jit_fn("template <typename T> T twice(T x) { return x * 2; }")
assert float(f(torch.ones(4, device=d)).sum()) == 8.0
torch.cuda.synchronize()
print("GPU test ok:", torch.__version__, torch.version.cuda, torch.backends.cudnn.version())
PY
    then
      echo "[torch] PyTorch now uses CUDA 13 ($("$py" -c 'import torch; print(torch.__version__)' 2>/dev/null || true)) - took $((SECONDS - start))s."
      echo ok > "$TORCH_RESULT"
      return 0
    fi

    echo "[torch] WARNING: the CUDA 13 PyTorch didn't work (details in $TORCH_LOG). Removing it so ComfyUI uses the image's original PyTorch..."
    local added=() n
    for n in $(ls "$sp" | sed -n 's/^\([^-]*\)-.*\.dist-info$/\1/p' | tr '[:upper:]' '[:lower:]' | tr '_' '-' | sort -u); do
      grep -qx "$n" <<< "$before" || added+=("$n")
    done
    if [ "${#added[@]}" -gt 0 ]; then
      "$py" -m pip uninstall -y --disable-pip-version-check "${added[@]}" >> "$TORCH_LOG" 2>&1 || true
    fi
    if "$py" -c 'import torch, sys; sys.exit(0 if torch.version.cuda and not torch.version.cuda.startswith("13") else 1)' >> "$TORCH_LOG" 2>&1; then
      echo "[torch] Original PyTorch is back ($("$py" -c 'import torch; print(torch.__version__)' 2>/dev/null || true))."
    else
      echo "[torch] WARNING: couldn't confirm the original PyTorch. If ComfyUI won't start, set TORCH_CU130=false and start a new pod."
    fi
    echo failed > "$TORCH_RESULT"
  }

  rm -f "$TORCH_RESULT"
  TORCH_PID=""
  case "$(echo "$TORCH_CU130" | tr '[:upper:]' '[:lower:]')" in
    false|0|no|off) echo "[torch] TORCH_CU130=false - keeping the image's PyTorch." ;;
    *) torch_cu130_upgrade & TORCH_PID=$! ;;
  esac

  echo "Downloading ${#ALL_DOWNLOAD_QUEUE[@]} files (max $MAX_PARALLEL_DOWNLOADS at once, next starts as soon as one finishes)..."
  for entry in "${ALL_DOWNLOAD_QUEUE[@]}"; do
    while [ "${#DOWNLOAD_PID_FILE[@]}" -ge "$MAX_PARALLEL_DOWNLOADS" ]; do
      reap_one_download
    done
    download_hf_file "${entry%%|*}" "${entry##*|}" &
    DOWNLOAD_PID_FILE[$!]="$(basename "${entry%%|*}")"
  done
  while [ "${#DOWNLOAD_PID_FILE[@]}" -gt 0 ]; do
    reap_one_download
  done

  if [ "${#FAILED_DOWNLOADS[@]}" -gt 0 ]; then
    echo "FAILED DOWNLOADS (${#FAILED_DOWNLOADS[@]}/${#ALL_DOWNLOAD_QUEUE[@]}):"
    printf '  - %s\n' "${FAILED_DOWNLOADS[@]}"
    die "${#FAILED_DOWNLOADS[@]} model download(s) failed, see list above"
  fi

  rm -rf "$TMP_DIR"

  if [ -n "$TORCH_PID" ]; then
    echo "[torch] Waiting for the CUDA 13 PyTorch install to finish..."
    wait "$TORCH_PID" || true
  fi

  echo "Downloads complete. Restarting ComfyUI to load custom node(s)..."
  pkill -f "main.py" || true
  sleep 3
  cd "$COMFY_ROOT" && "$COMFY_PY" main.py --listen 0.0.0.0 --port 8188 --enable-cors-header >> /proc/1/fd/1 2>> /proc/1/fd/2 &

  echo "Waiting for ComfyUI to come back online..."
  for i in $(seq 1 300); do
    if curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then break; fi
    sleep 2
  done

  if ! curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    echo "Timed out waiting for ComfyUI to restart."
    exit 1
  fi

  echo "-------------------------------------------------------"
  echo "DOWNLOAD COMPLETE - H3 INSTALLED"
  echo "Total elapsed: $((SECONDS / 60))m$((SECONDS % 60))s"
  echo "-------------------------------------------------------"

) 2>&1 | tee -a "$LOG_FILE" >> /proc/1/fd/1 &

echo "h3.sh: background watcher started, main boot can continue"
echo "h3.sh: tail -f $LOG_FILE"
exit 0