#!/bin/bash
# qwen-edit.sh - RunPod setup for Qwen Image 2.1 image editing in ComfyUI.
#
# Container image: airebels/comfyui:stablev2 (the same image as the H3 template;
#   ComfyUI lives in /workspace/runpod-slim/ComfyUI and serves port 8188).
# Start command: the same pattern as the H3 template, pointing at this file's raw link.
#
# What it does, in the background while the pod boots:
#   1. Downloads Qwen Image 2.1 (int8), its Qwen3-VL 8B text encoder and VAE (~17 GB),
#      skipping any file already on the volume.
#   2. Updates ComfyUI if it's older than v0.37.0 (the first release with Qwen Image 2.1).
#   3. Optionally (TORCH_CU130=true) upgrades PyTorch to the CUDA 13 build for ComfyUI's
#      fast int8 routines. Off by default: on this image the upgraded PyTorch crashed
#      during Qwen sampling (cuDNN couldn't load libnvrtc, then a segfault).
#   4. Adds Seth's pose-edit workflow and ComfyUI's official Qwen 2.1 image-edit
#      workflow to the Workflows sidebar (folder "Qwen Image Edit"), plus the example images.
#
# Environment variables (all optional):
#   TORCH_CU130             default false  upgrade PyTorch to CUDA 13 (see step 3; experimental)
#   UPDATE_COMFYUI          default auto   auto = only if older than v0.37.0; always; never
#   INCLUDE_PROMPT_ENHANCER default false  also download the Qwen 3.5 9B prompt-enhancer
#                                          text encoder (~10 GB) used by the official template
#   MAX_PARALLEL            default 3      downloads at once
#
# Log: /workspace/qwen-edit-background.log. Finished when it says "QWEN IMAGE EDIT READY".
set -uo pipefail

LOG_FILE="/workspace/qwen-edit-background.log"
touch "$LOG_FILE" 2>/dev/null || LOG_FILE="/dev/null"

(
  set -uo pipefail
  COMFY_ROOT="/workspace/runpod-slim/ComfyUI"
  MODELS_DIR="$COMFY_ROOT/models"
  TMP_DIR="/workspace/hf-downloads"
  HEALTH_URL="http://127.0.0.1:8188"
  ARGS_FILE="/workspace/runpod-slim/comfyui_args.txt"
  MIN_COMFY="v0.37.0"
  MAX_PARALLEL="${MAX_PARALLEL:-3}"
  HF="https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main"

  is_true() { case "$(echo "${1:-}" | tr '[:upper:]' '[:lower:]')" in 1|true|yes|on) return 0;; *) return 1;; esac; }

  export HF_HUB_ENABLE_HF_TRANSFER=1
  export HF_XET_HIGH_PERFORMANCE=1
  export HF_HUB_DOWNLOAD_TIMEOUT=60

  if command -v timeout >/dev/null 2>&1; then
    DL_TIMEOUT_CMD="timeout --kill-after=30 1800"
    SHORT_TIMEOUT_CMD="timeout --kill-after=30 900"
  else
    DL_TIMEOUT_CMD=""; SHORT_TIMEOUT_CMD=""
  fi

  # aria2c with 8 connections per file is much faster than Hugging Face's own
  # downloader on these pods; hf download is only the fallback.
  ARIA2_OPTS=(-x 8 -s 8 -k 16M -c --file-allocation=none --auto-file-renaming=false
    --allow-overwrite=true --connect-timeout=30 --timeout=60 --max-tries=5 --retry-wait=3
    --summary-interval=0 --console-log-level=warn --download-result=hide --show-console-readout=false)

  download_hf_file() {
    local url="$1" dest_dir="$2"
    local repo repo_path filename dl_tmp attempt rc start tool
    repo="$(echo "$url" | sed -E 's#https://huggingface.co/([^/]+/[^/]+)/.*#\1#')"
    repo_path="$(echo "$url" | sed -E 's#https://huggingface.co/[^/]+/[^/]+/resolve/[^/]+/##')"
    filename="$(basename "$url")"
    dl_tmp="$TMP_DIR/$filename"
    mkdir -p "$dest_dir" "$dl_tmp"
    # Files are moved into place only when complete, so one that's there is whole.
    if [ -s "$dest_dir/$filename" ]; then
      echo "Already present, skipping: $filename"
      return 0
    fi
    if command -v aria2c >/dev/null 2>&1; then tool="aria2c"; else tool="hf"; fi
    for attempt in 1 2 3; do
      echo "Downloading: $filename (attempt $attempt/3, via $tool)"
      start=$SECONDS; rc=0
      if [ "$tool" = "aria2c" ]; then
        $DL_TIMEOUT_CMD aria2c "${ARIA2_OPTS[@]}" -d "$dl_tmp" -o "$filename" "$url" || rc=$?
        [ "$rc" -eq 0 ] && mv -f "$dl_tmp/$filename" "$dest_dir/$filename"
      else
        $DL_TIMEOUT_CMD env -u HF_TOKEN -u HUGGING_FACE_HUB_TOKEN HF_HUB_DISABLE_IMPLICIT_TOKEN=1 \
          hf download "$repo" "$repo_path" --local-dir "$dl_tmp" || rc=$?
        [ "$rc" -eq 0 ] && mv -f "$dl_tmp/$repo_path" "$dest_dir/$filename"
      fi
      if [ "$rc" -eq 0 ]; then
        echo "Finished: $filename in $((SECONDS - start))s."
        return 0
      fi
      echo "Download of $filename failed (exit $rc) after $((SECONDS - start))s (attempt $attempt/3)."
    done
    return 1
  }

  echo "-------------------------------------------------------"
  echo "BACKGROUND WATCHER STARTED: QWEN IMAGE EDIT"
  echo "-------------------------------------------------------"

  echo "Waiting for ComfyUI..."
  for _ in $(seq 1 300); do [ -d "$COMFY_ROOT" ] && break; sleep 2; done
  for _ in $(seq 1 600); do curl -fsS "$HEALTH_URL" >/dev/null 2>&1 && break; sleep 2; done
  if ! curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    echo "SETUP FAILED: ComfyUI never came up at $HEALTH_URL. Redeploy the pod."
    exit 1
  fi
  # The version file is accurate even after an archive update (git's tag isn't).
  CUR_VER="$(sed -n 's/^__version__ = "\(.*\)"/v\1/p' "$COMFY_ROOT/comfyui_version.py" 2>/dev/null)"
  [ -n "$CUR_VER" ] || CUR_VER="$(git -C "$COMFY_ROOT" describe --tags 2>/dev/null || echo unknown)"
  echo "ComfyUI is live at $CUR_VER."

  # Use ComfyUI's own virtual environment. (Resolving the running process's binary
  # gives the system Python the venv links to, which would install packages in the
  # wrong place and restart ComfyUI outside its venv.)
  COMFY_PY="$COMFY_ROOT/.venv-cu128/bin/python"
  if [ ! -x "$COMFY_PY" ]; then
    COMFY_PY="$(readlink -f "/proc/$(pgrep -f 'main\.py' | head -1)/exe" 2>/dev/null || true)"
  fi
  echo "Using interpreter: $COMFY_PY"

  if ! command -v aria2c >/dev/null 2>&1; then
    echo "Installing aria2c for fast downloads..."
    if (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq aria2) >/dev/null 2>&1; then
      echo "aria2c installed."
    else
      echo "aria2c install failed, using hf download (slower)."
    fi
  fi
  if ! command -v aria2c >/dev/null 2>&1 && ! command -v hf >/dev/null 2>&1; then
    "$COMFY_PY" -m pip install -q -U "huggingface_hub[hf_transfer]"
  fi

  # --- Downloads (run in the background while ComfyUI is updated) ------------------
  QUEUE=(
    "$HF/text_encoders/qwen3vl_8b_int8_convrot.safetensors|$MODELS_DIR/text_encoders"
    "$HF/diffusion_models/qwen_image_2.1_int8_convrot.safetensors|$MODELS_DIR/diffusion_models"
    "$HF/vae/qwen_image_2.1_vae_bf16.safetensors|$MODELS_DIR/vae"
  )
  NEED_GB=20
  if is_true "${INCLUDE_PROMPT_ENHANCER:-false}"; then
    QUEUE+=("$HF/text_encoders/qwen3.5_9b_qwen_image_2.1_pe_i2i.int8_convrot.safetensors|$MODELS_DIR/text_encoders")
    NEED_GB=30
  fi
  FREE_GB="$(df -BG --output=avail "$COMFY_ROOT" 2>/dev/null | tail -1 | tr -dc '0-9')"
  if [ -n "$FREE_GB" ] && [ "$FREE_GB" -lt "$NEED_GB" ]; then
    echo "WARNING: only ${FREE_GB} GB free, about ${NEED_GB} GB needed (less if files are already there)."
  fi

  rm -rf /workspace/hf-downloads
  mkdir -p "$TMP_DIR"
  FAIL_LIST="$TMP_DIR/failed.txt"
  : > "$FAIL_LIST"
  run_downloads() {
    local entry
    for entry in "${QUEUE[@]}"; do
      while [ "$(jobs -rp | wc -l)" -ge "$MAX_PARALLEL" ]; do wait -n || true; done
      ( download_hf_file "${entry%%|*}" "${entry##*|}" || basename "${entry%%|*}" >> "$FAIL_LIST" ) &
    done
    wait
  }
  echo "Downloading ${#QUEUE[@]} files (max $MAX_PARALLEL at once)..."
  run_downloads &
  DL_PID=$!

  # --- ComfyUI version and PyTorch ----------------------------------------------------
  NEED_UPDATE=false
  case "$(echo "${UPDATE_COMFYUI:-auto}" | tr '[:upper:]' '[:lower:]')" in
    always) NEED_UPDATE=true ;;
    never|false|off|no) NEED_UPDATE=false ;;
    *)
      base="${CUR_VER%%-*}"
      if [ "$base" = "unknown" ] || [ "$(printf '%s\n%s\n' "$MIN_COMFY" "$base" | sort -V | head -1)" != "$MIN_COMFY" ]; then
        NEED_UPDATE=true
      fi ;;
  esac

  NEED_TORCH=false
  DRV=""
  if is_true "${TORCH_CU130:-false}"; then
    DRV="$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version: *\([0-9][0-9.]*\).*/\1/p' | head -1)"
    TORCH_CUDA="$("$COMFY_PY" -c 'import torch; print(torch.version.cuda or "")' 2>/dev/null)"
    if [ -z "$DRV" ] || [ "${DRV%%.*}" -lt 13 ]; then
      echo "Driver supports CUDA ${DRV:-unknown}; keeping the image's PyTorch (int8 still works, just slower)."
    elif [[ "$TORCH_CUDA" == 13* ]]; then
      echo "PyTorch already uses CUDA $TORCH_CUDA."
    else
      NEED_TORCH=true
    fi
  else
    echo "TORCH_CU130 is off (default) - keeping the image's PyTorch."
  fi

  update_comfyui() {
    # Downloads the newest ComfyUI release as an archive from GitHub and unpacks it over
    # the old copy (models, custom nodes, inputs and outputs are kept). Git isn't used:
    # on this image git fetches from GitHub hung or failed, while plain downloads work.
    local repo="https://github.com/comfyanonymous/ComfyUI" tag="" attempt
    local archive="/workspace/comfyui-update.tar.gz"
    echo "Updating ComfyUI (currently $CUR_VER) to the newest release..."
    for attempt in 1 2 3; do
      tag="$(curl -fsSL -o /dev/null -w '%{url_effective}' --connect-timeout 20 --max-time 60 \
               "$repo/releases/latest" 2>/dev/null | sed -n 's#.*/releases/tag/##p')"
      [ -n "$tag" ] && break
      echo "Couldn't look up the newest ComfyUI release (attempt $attempt/3)."
      sleep 5
    done
    if [ -z "$tag" ]; then
      echo "WARNING: couldn't find the newest ComfyUI release - keeping $CUR_VER. Qwen Image 2.1 needs $MIN_COMFY or newer."
      return 0
    fi
    echo "Newest release is $tag. Downloading..."
    if ! curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 20 --max-time 600 \
           -o "$archive" "$repo/archive/refs/tags/$tag.tar.gz"; then
      echo "WARNING: couldn't download ComfyUI $tag - keeping $CUR_VER."
      rm -f /workspace/comfyui-update.tar.gz
      return 0
    fi
    if ! tar -xzf "$archive" -C "$COMFY_ROOT" --strip-components=1; then
      echo "WARNING: couldn't unpack ComfyUI $tag - keeping $CUR_VER."
      rm -f /workspace/comfyui-update.tar.gz
      return 0
    fi
    rm -f /workspace/comfyui-update.tar.gz
    echo "Installing ComfyUI $tag requirements..."
    "$COMFY_PY" -m pip install -q -r "$COMFY_ROOT/requirements.txt" \
      || echo "WARNING: ComfyUI's requirements didn't fully install."
    echo "ComfyUI updated from $CUR_VER to $tag."
  }

  upgrade_torch() {
    local old new old_cuda start=$SECONDS inst
    old="$("$COMFY_PY" - <<'PY'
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
    if [ -z "$old" ]; then
      echo "Couldn't read the PyTorch version - skipping the upgrade."
      return 0
    fi
    new="$(echo "$old" | sed -E 's/\+cu[0-9]+//g; s/(==[^ ]+)/\1+cu130/g')"
    old_cuda="$(echo "$old" | grep -o '+cu[0-9]*' | head -1 | tr -d '+')"
    if "$COMFY_PY" -m uv --version >/dev/null 2>&1; then
      inst=("$COMFY_PY" -m uv pip install --python "$COMFY_PY")
    else
      inst=("$COMFY_PY" -m pip install --quiet)
    fi
    echo "Driver supports CUDA $DRV - upgrading PyTorch ($old) to the CUDA 13 build..."
    # shellcheck disable=SC2086
    if $SHORT_TIMEOUT_CMD "${inst[@]}" $new --index-url https://pypi.org/simple \
         --extra-index-url https://download.pytorch.org/whl/cu130 >/tmp/torch-cu130.log 2>&1 \
       && "$COMFY_PY" - >>/tmp/torch-cu130.log 2>&1 <<'PY'
import torch
assert (torch.version.cuda or "").startswith("13"), torch.version.cuda
a = torch.randn(512, 512, device="cuda")
torch.cuda.synchronize()
print("GPU test ok:", torch.__version__, float((a @ a).sum()))
PY
    then
      echo "PyTorch now uses CUDA 13 - took $((SECONDS - start))s."
      return 0
    fi
    echo "WARNING: the CUDA 13 PyTorch didn't work (see /tmp/torch-cu130.log). Switching back..."
    if [ -n "$old_cuda" ]; then
      # shellcheck disable=SC2086
      if $SHORT_TIMEOUT_CMD "${inst[@]}" $old --index-url https://pypi.org/simple \
           --extra-index-url "https://download.pytorch.org/whl/$old_cuda" >>/tmp/torch-cu130.log 2>&1; then
        echo "Original PyTorch restored."
      else
        echo "WARNING: couldn't restore the original PyTorch. If ComfyUI won't start, set TORCH_CU130=false and start a new pod."
      fi
    fi
  }

  RESTARTED=false
  if [ "$NEED_UPDATE" = true ] || [ "$NEED_TORCH" = true ]; then
    # Stop ComfyUI first so nothing is replaced under a running process.
    echo "Stopping ComfyUI for the update..."
    pkill -f "main.py" || true
    sleep 3
    if [ "$NEED_UPDATE" = true ]; then update_comfyui; fi
    if [ "$NEED_TORCH" = true ]; then upgrade_torch; fi
    # Keep the template's own startup options.
    EXTRA_ARGS=""
    if [ -f "$ARGS_FILE" ]; then
      EXTRA_ARGS="$(grep -v '^[[:space:]]*#' "$ARGS_FILE" | tr '\n' ' ')"
    fi
    case " $EXTRA_ARGS " in
      *" --enable-cors-header "*) ;;
      *) EXTRA_ARGS="$EXTRA_ARGS --enable-cors-header" ;;
    esac
    echo "Starting ComfyUI..."
    # shellcheck disable=SC2086
    (cd "$COMFY_ROOT" && "$COMFY_PY" main.py --listen 0.0.0.0 --port 8188 $EXTRA_ARGS >> /proc/1/fd/1 2>> /proc/1/fd/2) &
    RESTARTED=true
  else
    echo "ComfyUI $CUR_VER is new enough; no restart needed."
  fi

  # --- Workflows and example images -----------------------------------------------
  WF_DIR="$COMFY_ROOT/user/default/workflows/Qwen Image Edit"
  mkdir -p "$WF_DIR" "$COMFY_ROOT/input"
  if [ ! -s "$WF_DIR/Qwen-2.1-Edit-Pose.json" ]; then
    cat > "$WF_DIR/Qwen-2.1-Edit-Pose.json" <<'QWEN_WORKFLOW_EOF'
{"id":"a7c3e915-2d4b-4f86-b1e0-6c9f3d8a2b57","revision":0,"last_node_id":524,"last_link_id":843,"nodes":[{"id":463,"type":"MarkdownNote","pos":[-400,2410],"size":[420,620],"flags":{},"order":0,"mode":0,"inputs":[],"outputs":[],"title":"Note: Usage","properties":{},"widgets_values":["## Size\nQwen Image 2.1 has native 2K (2048*2048) support for direct output.\n\n- resolution is a total pixel budget (not width or height). Aspect ratio is preserved.\n- Official default is 1024. The model supports up to 2048.\n- This template starts at 0: no resize beyond a multiple of 32.\n- Output follows image_1. Extra refs can differ in size or aspect.\n- custom_size off: canvas comes from the encode latent (image_1).\n- custom_size on: use ResolutionSelector width/height. Keep it close to the resized image_1 size, or the edit can shift.\n\n## Reference images\n- Up to 10 reference images (image_1 to image_10).\n- Mention them in the prompt as `<image1>`, `<image2>`, ...\n- image_1 is the edit target. The rest are references.\n\n## Custom settings\nIf you need custom settings, enter or unpack the subgraph to edit it. See the [Subgraph](https://docs.comfy.org/interface/features/subgraph) guide.\n\n## Parameters\n- prompt: edit instruction. Use `<image1>` ... `<image10>`.\n- negative_prompt: unused while cfg is 1.\n- cfg: keep 1 for the Qwen Image 2.1 official path. Raise it only if you use a negative prompt.\n- steps: Qwen Image 2.1 official pipeline uses about 40-50 with euler. This template starts at 25. More advanced samplers need fewer steps."],"widgets_values_named":{"text":"## Size\nQwen Image 2.1 has native 2K (2048*2048) support for direct output.\n\n- resolution is a total pixel budget (not width or height). Aspect ratio is preserved.\n- Official default is 1024. The model supports up to 2048.\n- This template starts at 0: no resize beyond a multiple of 32.\n- Output follows image_1. Extra refs can differ in size or aspect.\n- custom_size off: canvas comes from the encode latent (image_1).\n- custom_size on: use ResolutionSelector width/height. Keep it close to the resized image_1 size, or the edit can shift.\n\n## Reference images\n- Up to 10 reference images (image_1 to image_10).\n- Mention them in the prompt as `<image1>`, `<image2>`, ...\n- image_1 is the edit target. The rest are references.\n\n## Custom settings\nIf you need custom settings, enter or unpack the subgraph to edit it. See the [Subgraph](https://docs.comfy.org/interface/features/subgraph) guide.\n\n## Parameters\n- prompt: edit instruction. Use `<image1>` ... `<image10>`.\n- negative_prompt: unused while cfg is 1.\n- cfg: keep 1 for the Qwen Image 2.1 official path. Raise it only if you use a negative prompt.\n- steps: Qwen Image 2.1 official pipeline uses about 40-50 with euler. This template starts at 25. More advanced samplers need fewer steps."},"color":"#222","bgcolor":"#000"},{"id":476,"type":"MarkdownNote","pos":[-840,2410],"size":[420,620],"flags":{},"order":1,"mode":0,"inputs":[],"outputs":[],"title":"Note: Model links","properties":{},"widgets_values":["Guide: [Subgraph](https://docs.comfy.org/interface/features/subgraph)\n\n## Input Assets\n\n- [portrait_model_denim.png](https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/portrait_model_denim.png)\n- [clothing_light_blue_denim_shirt.png](https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/clothing_light_blue_denim_shirt.png)\n\n\n## Model Links\n\n- [Hugging Face:Comfy-Org/Qwen-Image-2.1](https://huggingface.co/Comfy-Org/Qwen-Image-2.1)\n- [ModelScope:Comfy-Org/Qwen-Image-2.1](https://modelscope.cn/models/Comfy-Org/Qwen-Image-2.1)\n\n**diffusion_models**\n\n- [qwen_image_2.1_bf16.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_bf16.safetensors)\n- [qwen_image_2.1_int8_convrot.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_int8_convrot.safetensors)\n\n**text_encoders**\n\n- [qwen3vl_8b_bf16.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3vl_8b_bf16.safetensors)\n- [qwen3vl_8b_int8_convrot.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3vl_8b_int8_convrot.safetensors) \n- [qwen3.5_9b_qwen_image_2.1_pe_i2i.int8_convrot.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3.5_9b_qwen_image_2.1_pe_i2i.int8_convrot.safetensors)\n\n**vae**\n\n- [qwen_image_2.1_vae_bf16.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/vae/qwen_image_2.1_vae_bf16.safetensors)\n\n\n## Model Storage Location\n\n```\n\ud83d\udcc2 ComfyUI/\n\u251c\u2500\u2500 \ud83d\udcc2 models/\n\u2502   \u251c\u2500\u2500 \ud83d\udcc2 diffusion_models/\n\u2502   \u2502   \u251c\u2500\u2500 qwen_image_2.1_bf16.safetensors\n\u2502   \u2502   \u2514\u2500\u2500 qwen_image_2.1_int8_convrot.safetensors\n\u2502   \u251c\u2500\u2500 \ud83d\udcc2 text_encoders/\n\u2502   \u2502   \u251c\u2500\u2500 qwen3vl_8b_bf16.safetensors\n\u2502   \u2502   \u251c\u2500\u2500 qwen3vl_8b_int8_convrot.safetensors\n\u2502   \u2502   \u2514\u2500\u2500 qwen3.5_9b_qwen_image_2.1_pe_i2i.int8_convrot.safetensors\u2502   \u2514\u2500\u2500 \ud83d\udcc2 vae/\n\u2502       \u2514\u2500\u2500 qwen_image_2.1_vae_bf16.safetensors\n```\n\n## Report Issue\n\nNote: Please update ComfyUI first ([guide](https://docs.comfy.org/installation/update_comfyui)) and prepare required models. Desktop/Cloud updates follow stable releases, so some nightly-supported models may not be available yet.\n\n- Cannot run / runtime errors: [ComfyUI/issues](https://github.com/comfyanonymous/ComfyUI/issues)\n- UI / frontend issues: [ComfyUI_frontend/issues](https://github.com/Comfy-Org/ComfyUI_frontend/issues)\n- Workflow issues: [workflow_templates/issues](https://github.com/Comfy-Org/workflow_templates/issues)\n"],"widgets_values_named":{"text":"Guide: [Subgraph](https://docs.comfy.org/interface/features/subgraph)\n\n## Input Assets\n\n- [portrait_model_denim.png](https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/portrait_model_denim.png)\n- [clothing_light_blue_denim_shirt.png](https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/clothing_light_blue_denim_shirt.png)\n\n\n## Model Links\n\n- [Hugging Face:Comfy-Org/Qwen-Image-2.1](https://huggingface.co/Comfy-Org/Qwen-Image-2.1)\n- [ModelScope:Comfy-Org/Qwen-Image-2.1](https://modelscope.cn/models/Comfy-Org/Qwen-Image-2.1)\n\n**diffusion_models**\n\n- [qwen_image_2.1_bf16.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_bf16.safetensors)\n- [qwen_image_2.1_int8_convrot.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_int8_convrot.safetensors)\n\n**text_encoders**\n\n- [qwen3vl_8b_bf16.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3vl_8b_bf16.safetensors)\n- [qwen3vl_8b_int8_convrot.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3vl_8b_int8_convrot.safetensors) \n- [qwen3.5_9b_qwen_image_2.1_pe_i2i.int8_convrot.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3.5_9b_qwen_image_2.1_pe_i2i.int8_convrot.safetensors)\n\n**vae**\n\n- [qwen_image_2.1_vae_bf16.safetensors](https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/vae/qwen_image_2.1_vae_bf16.safetensors)\n\n\n## Model Storage Location\n\n```\n\ud83d\udcc2 ComfyUI/\n\u251c\u2500\u2500 \ud83d\udcc2 models/\n\u2502   \u251c\u2500\u2500 \ud83d\udcc2 diffusion_models/\n\u2502   \u2502   \u251c\u2500\u2500 qwen_image_2.1_bf16.safetensors\n\u2502   \u2502   \u2514\u2500\u2500 qwen_image_2.1_int8_convrot.safetensors\n\u2502   \u251c\u2500\u2500 \ud83d\udcc2 text_encoders/\n\u2502   \u2502   \u251c\u2500\u2500 qwen3vl_8b_bf16.safetensors\n\u2502   \u2502   \u251c\u2500\u2500 qwen3vl_8b_int8_convrot.safetensors\n\u2502   \u2502   \u2514\u2500\u2500 qwen3.5_9b_qwen_image_2.1_pe_i2i.int8_convrot.safetensors\u2502   \u2514\u2500\u2500 \ud83d\udcc2 vae/\n\u2502       \u2514\u2500\u2500 qwen_image_2.1_vae_bf16.safetensors\n```\n\n## Report Issue\n\nNote: Please update ComfyUI first ([guide](https://docs.comfy.org/installation/update_comfyui)) and prepare required models. Desktop/Cloud updates follow stable releases, so some nightly-supported models may not be available yet.\n\n- Cannot run / runtime errors: [ComfyUI/issues](https://github.com/comfyanonymous/ComfyUI/issues)\n- UI / frontend issues: [ComfyUI_frontend/issues](https://github.com/Comfy-Org/ComfyUI_frontend/issues)\n- Workflow issues: [workflow_templates/issues](https://github.com/Comfy-Org/workflow_templates/issues)\n"},"color":"#222","bgcolor":"#000"},{"id":502,"type":"CLIPLoader","pos":[202.3529368831232,2203.1706114581953],"size":[510,120],"flags":{},"order":2,"mode":0,"inputs":[],"outputs":[{"name":"CLIP","type":"CLIP","links":[819]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"CLIPLoader","models":[{"name":"qwen3vl_8b_int8_convrot.safetensors","url":"https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/text_encoders/qwen3vl_8b_int8_convrot.safetensors","directory":"text_encoders"}]},"widgets_values":["qwen3vl_8b_int8_convrot.safetensors","qwen_image","default"],"widgets_values_named":{"clip_name":"qwen3vl_8b_int8_convrot.safetensors","type":"qwen_image","device":"default"}},{"id":508,"type":"QwenImage21Cache","pos":[2481.3987208165,2130.0724637913854],"size":[270,90],"flags":{},"order":8,"mode":0,"inputs":[{"name":"model","type":"MODEL","link":812}],"outputs":[{"name":"MODEL","type":"MODEL","links":[813]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"QwenImage21Cache"},"widgets_values":["auto","default"],"widgets_values_named":{"device":"auto","dtype":"default"}},{"id":503,"type":"VAELoader","pos":[202.3529368831232,2403.1706114581953],"size":[510,70],"flags":{},"order":3,"mode":0,"inputs":[],"outputs":[{"name":"VAE","type":"VAE","links":[807,821]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"VAELoader","models":[{"name":"qwen_image_2.1_vae_bf16.safetensors","url":"https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/vae/qwen_image_2.1_vae_bf16.safetensors","directory":"vae"}]},"widgets_values":["qwen_image_2.1_vae_bf16.safetensors"],"widgets_values_named":{"vae_name":"qwen_image_2.1_vae_bf16.safetensors"}},{"id":505,"type":"VAEDecode","pos":[2879.876006097957,2214.365098715167],"size":[230,60],"flags":{},"order":12,"mode":0,"inputs":[{"name":"samples","type":"LATENT","link":809},{"name":"vae","type":"VAE","link":807}],"outputs":[{"name":"IMAGE","type":"IMAGE","links":[842]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"VAEDecode"}},{"id":506,"type":"KSampler","pos":[2481.3987208165,2310.0724637913854],"size":[270,270],"flags":{},"order":11,"mode":0,"inputs":[{"name":"model","type":"MODEL","link":813},{"name":"positive","type":"CONDITIONING","link":814},{"name":"negative","type":"CONDITIONING","link":815},{"name":"latent_image","type":"LATENT","link":843}],"outputs":[{"name":"LATENT","type":"LATENT","links":[809]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"KSampler"},"widgets_values":[532774458033391,"randomize",40,1,"euler","simple",1],"widgets_values_named":{"seed":532774458033391,"control_after_generate":"randomize","steps":40,"cfg":1,"sampler_name":"euler","scheduler":"simple","denoise":1}},{"id":501,"type":"UNETLoader","pos":[202.3529368831232,2043.1706114581953],"size":[510,90],"flags":{},"order":4,"mode":0,"inputs":[],"outputs":[{"name":"MODEL","type":"MODEL","links":[812]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"UNETLoader","models":[{"name":"qwen_image_2.1_int8_convrot.safetensors","url":"https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_int8_convrot.safetensors","directory":"diffusion_models"}]},"widgets_values":["qwen_image_2.1_int8_convrot.safetensors","default"],"widgets_values_named":{"unet_name":"qwen_image_2.1_int8_convrot.safetensors","weight_dtype":"default"}},{"id":470,"type":"LoadImage","pos":[1113.0014034996614,1933.282568887526],"size":[222.798828125,393.69329164971464],"flags":{},"order":5,"mode":0,"inputs":[],"outputs":[{"name":"IMAGE","type":"IMAGE","links":[820]},{"name":"MASK","type":"MASK","links":null}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"LoadImage","image":"clipspace-painted-masked-1790508011720.png [input]"},"widgets_values":["portrait_model_denim.png","image"],"widgets_values_named":{"image":"clipspace-painted-masked-1790508011720.png [input]","upload":"image"},"title":"image_1: Image to edit (use a clean original)"},{"id":475,"type":"LoadImage","pos":[1101.8266682889916,2373.744126920589],"size":[268.5096741618747,445.6282457585171],"flags":{},"order":6,"mode":4,"inputs":[],"outputs":[{"name":"IMAGE","type":"IMAGE","links":[823]},{"name":"MASK","type":"MASK","links":[]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"LoadImage"},"widgets_values":["clothing_light_blue_denim_shirt.png","image"],"widgets_values_named":{"image":"rgthree.compare._temp_mqsdi_00001_vbyer_1788959488_cleaned.jpg","upload":"image"},"title":"image_2: Pose reference (optional, bypassed)"},{"id":523,"type":"SaveImage","pos":[3212.5779667182587,2183.578669537623],"size":[264.66940400333806,464.57238961253097],"flags":{},"order":13,"mode":0,"inputs":[{"name":"images","type":"IMAGE","link":842}],"outputs":[{"name":"images","type":"IMAGE","links":null}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4"},"widgets_values":["qwen"],"widgets_values_named":{"filename_prefix":"qwen"}},{"id":509,"type":"TextEncodeQwenImage21","pos":[1676.0603517592322,2080.7280023452427],"size":[460,520],"flags":{},"order":9,"mode":0,"inputs":[{"name":"clip","type":"CLIP","link":819},{"name":"images.image_1","shape":7,"type":"IMAGE","link":820},{"name":"vae","shape":7,"type":"VAE","link":821},{"name":"images.image_12","shape":7,"type":"IMAGE","link":null},{"name":"images.image_11","shape":7,"type":"IMAGE","link":null},{"name":"images.image_4","shape":7,"type":"IMAGE","link":null},{"name":"images.image_5","shape":7,"type":"IMAGE","link":null},{"name":"images.image_6","shape":7,"type":"IMAGE","link":null},{"name":"images.image_7","shape":7,"type":"IMAGE","link":null},{"name":"images.image_8","shape":7,"type":"IMAGE","link":null},{"name":"images.image_9","shape":7,"type":"IMAGE","link":null},{"name":"images.image_10","shape":7,"type":"IMAGE","link":null},{"name":"images.image_2","shape":7,"type":"IMAGE","link":823},{"name":"images.image_3","shape":7,"type":"IMAGE","link":null}],"outputs":[{"name":"positive","type":"CONDITIONING","links":[814]},{"name":"negative","type":"CONDITIONING","links":[815]},{"name":"latent","type":"LATENT","links":[843]}],"properties":{"cnr_id":"comfy-core","ver":"0.37.4","Node name for S&R":"TextEncodeQwenImage21"},"widgets_values":["Change the pose of the woman in <image1> so that she is sitting on the edge of the bed with her hands resting in her lap. Keep her face, hair, clothing, the room, the lighting and the camera angle unchanged.","",2048],"widgets_values_named":{"prompt":"Change the pose of the woman in <image1> so that she is sitting on the edge of the bed with her hands resting in her lap. Keep her face, hair, clothing, the room, the lighting and the camera angle unchanged.","negative_prompt":"","resolution":2048},"color":"#232","bgcolor":"#353"},{"id":524,"type":"MarkdownNote","pos":[1100,1450],"size":[620,420],"flags":{},"order":14,"mode":0,"inputs":[],"outputs":[],"title":"Note: Pose edits","properties":{},"widgets_values":["## Changing poses\n\n**Basic use (one image):**\n1. Load your image in **image_1**.\n2. Describe the pose change, referring to it as `<image1>`, and list what should stay the same (faces, clothing, background, lighting, camera angle).\n\n**With a pose reference:**\n1. Select **image_2: Pose reference** and press **Ctrl+B** to turn it on.\n2. Load a photo of someone in the pose you want.\n3. Write a prompt like: *Change the pose of the woman in `<image1>` to match the pose of the person in `<image2>`. Keep everything else in `<image1>` the same.*\n4. Press **Ctrl+B** again to turn it off when you go back to text-only edits.\n\n**Output size:** Matches image_1 automatically. The `resolution` setting on the encoder controls the total pixel count (1024 is the official default; 2048 is the maximum).\n\n**Tips:** Make one small change at a time, refer to people by position or appearance, and try several seeds."],"widgets_values_named":{"text":"## Changing poses\n\n**Basic use (one image):**\n1. Load your image in **image_1**.\n2. Describe the pose change, referring to it as `<image1>`, and list what should stay the same (faces, clothing, background, lighting, camera angle).\n\n**With a pose reference:**\n1. Select **image_2: Pose reference** and press **Ctrl+B** to turn it on.\n2. Load a photo of someone in the pose you want.\n3. Write a prompt like: *Change the pose of the woman in `<image1>` to match the pose of the person in `<image2>`. Keep everything else in `<image1>` the same.*\n4. Press **Ctrl+B** again to turn it off when you go back to text-only edits.\n\n**Output size:** Matches image_1 automatically. The `resolution` setting on the encoder controls the total pixel count (1024 is the official default; 2048 is the maximum).\n\n**Tips:** Make one small change at a time, refer to people by position or appearance, and try several seeds."}}],"links":[[807,503,0,505,1,"VAE"],[809,506,0,505,0,"LATENT"],[812,501,0,508,0,"MODEL"],[813,508,0,506,0,"MODEL"],[814,509,0,506,1,"CONDITIONING"],[815,509,1,506,2,"CONDITIONING"],[819,502,0,509,0,"CLIP"],[820,470,0,509,1,"IMAGE"],[821,503,0,509,2,"VAE"],[823,475,0,509,12,"IMAGE"],[842,505,0,523,0,"IMAGE"],[843,509,2,506,3,"LATENT"]],"groups":[{"id":36,"title":"Conditioning","bounding":[1653.6386153157366,1981.87159837049,700,860],"color":"#3f789e","flags":{}},{"id":37,"title":"Sampling","bounding":[2391.3987208164995,1970.0724637913881,470,860],"color":"#3f789e","flags":{}}],"config":{},"extra":{"frontendVersion":"1.52.7","VHS_latentpreview":false,"VHS_latentpreviewrate":0,"VHS_MetadataImage":true,"VHS_KeepIntermediate":true,"ds":{"scale":1.2284597357367644,"offset":[-2410.318624340707,-2094.9950279214822]}},"version":0.4}
QWEN_WORKFLOW_EOF
    echo "Added workflow Qwen-2.1-Edit-Pose."
  fi
  OFFICIAL="https://raw.githubusercontent.com/Comfy-Org/workflow_templates/main"
  if [ ! -s "$WF_DIR/Official Qwen 2.1 Image Edit.json" ]; then
    if curl -fsSL --retry 2 --connect-timeout 30 -o "$WF_DIR/Official Qwen 2.1 Image Edit.json" \
         "$OFFICIAL/templates/image_qwen_image_2_1_image_edit.json"; then
      echo "Added the official Qwen 2.1 image-edit workflow."
    else
      echo "WARNING: couldn't download the official workflow (it's also in ComfyUI's Templates)."
    fi
  fi
  for img in portrait_model_denim.png clothing_light_blue_denim_shirt.png; do
    if [ ! -s "$COMFY_ROOT/input/$img" ]; then
      curl -fsSL --retry 2 --connect-timeout 30 -o "$COMFY_ROOT/input/$img" "$OFFICIAL/input/$img" \
        || echo "WARNING: couldn't download example image $img."
    fi
  done

  # --- Wait for downloads and ComfyUI ---------------------------------------------
  wait "$DL_PID" || true
  PROBLEMS=0
  if [ -s "$FAIL_LIST" ]; then
    echo "FAILED DOWNLOADS:"
    sed 's/^/  - /' "$FAIL_LIST"
    PROBLEMS=$((PROBLEMS + $(wc -l < "$FAIL_LIST")))
  fi
  rm -rf /workspace/hf-downloads

  if [ "$RESTARTED" = true ]; then
    for _ in $(seq 1 300); do curl -fsS "$HEALTH_URL" >/dev/null 2>&1 && break; sleep 2; done
    if ! curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
      echo "ComfyUI didn't come back after the update. If this repeats, set TORCH_CU130=false."
      PROBLEMS=$((PROBLEMS + 1))
    fi
  fi
  if curl -fsS "$HEALTH_URL/object_info/TextEncodeQwenImage21" 2>/dev/null | grep -q TextEncodeQwenImage21; then
    echo "Qwen Image 2.1 nodes are loaded."
  else
    echo "WARNING: ComfyUI doesn't list the Qwen Image 2.1 nodes. It may be older than $MIN_COMFY."
    PROBLEMS=$((PROBLEMS + 1))
  fi

  echo "-------------------------------------------------------"
  if [ "$PROBLEMS" -eq 0 ]; then
    echo "QWEN IMAGE EDIT READY in $((SECONDS / 60))m$((SECONDS % 60))s"
    echo "Open Workflows > Qwen Image Edit in ComfyUI (press R if the model lists look empty)."
  else
    echo "SETUP FINISHED WITH $PROBLEMS PROBLEM(S) - see above."
  fi
  echo "-------------------------------------------------------"

) 2>&1 | tee -a "$LOG_FILE" >> /proc/1/fd/1 &

echo "qwen-edit.sh: background setup started, main boot can continue"
echo "qwen-edit.sh: tail -f $LOG_FILE"
exit 0
