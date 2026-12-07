#!/bin/bash
# krea2-lora.sh - setup for a Krea 2 character-LoRA training pod.
#
# Container image: ostris/aitoolkit:latest (official AI Toolkit image; its own
# /start.sh launches the AI Toolkit web UI on port 8675).
#
# RunPod "Container Start Command" (runs this script, then the image's normal start):
#   bash -c "curl -fsSL <RAW URL OF THIS FILE> -o /krea2-lora.sh && bash /krea2-lora.sh; exec /start.sh"
#
# What it does (takes a few seconds, then the UI starts):
#   1. Keeps datasets, trained LoRAs, the job database and the model cache on
#      /workspace, so nothing is lost when the pod is stopped and restarted.
#   2. Writes a ready-made character LoRA config to /workspace/aitk/config.
#   3. Pre-downloads Krea 2 Raw, the Qwen3-VL-4B text encoder and the Qwen-Image VAE
#      in the background, so the first training run doesn't sit waiting on ~33 GB.
#
# Environment variables (set in the RunPod template):
#   HF_TOKEN          required. Krea 2 Raw is gated: accept the license at
#                     https://huggingface.co/krea/Krea-2-Raw with the same HF account first.
#   AI_TOOLKIT_AUTH   strongly recommended. Password for the web UI. Without it, anyone
#                     who finds the pod's proxy URL can use your GPU.
#   PREFETCH_MODELS   optional, default true. Set to false to skip the pre-download.
set -uo pipefail

WS="/workspace/aitk"
APP="/app/ai-toolkit"
LOG_FILE="/workspace/krea2-lora-setup.log"
mkdir -p "$WS" 2>/dev/null || { WS="/root/aitk"; mkdir -p "$WS"; }
touch "$LOG_FILE" 2>/dev/null || LOG_FILE="/dev/null"

log() { echo "[krea2-lora] $*" | tee -a "$LOG_FILE"; }

log "-------------------------------------------------------"
log "KREA 2 LORA TRAINING POD SETUP"
log "-------------------------------------------------------"

if [ ! -d "$APP" ]; then
  log "WARNING: $APP not found. Is the container image ostris/aitoolkit? Skipping setup."
  exit 0
fi

# --- 1. Persistent storage --------------------------------------------------------
# Move a folder of the image onto /workspace and leave a symlink in its place.
# Anything already in the image's folder is copied over the first time only.
persist_dir() {
  local src="$1" dest="$2"
  mkdir -p "$dest"
  if [ -L "$src" ]; then
    return 0
  fi
  if [ -d "$src" ]; then
    cp -an "$src/." "$dest/" 2>/dev/null || true
    rm -rf "$src"
  fi
  mkdir -p "$(dirname "$src")"
  ln -s "$dest" "$src"
  log "$src -> $dest"
}

persist_dir "$APP/datasets" "$WS/datasets"
persist_dir "$APP/output"   "$WS/output"
persist_dir "$APP/config"   "$WS/config"
persist_dir "/root/.cache/huggingface" "$WS/hf-cache"

# The UI's job list lives in one SQLite file. Keep it on /workspace too, so
# finished jobs and their sample images still show up after a restart.
if [ ! -L "$APP/aitk_db.db" ]; then
  if [ -f "$APP/aitk_db.db" ] && [ ! -f "$WS/aitk_db.db" ]; then
    cp "$APP/aitk_db.db" "$WS/aitk_db.db"
  fi
  if [ -f "$WS/aitk_db.db" ]; then
    rm -f "$APP/aitk_db.db"
    ln -s "$WS/aitk_db.db" "$APP/aitk_db.db"
    log "$APP/aitk_db.db -> $WS/aitk_db.db"
  fi
fi

mkdir -p "$WS/datasets/my_character"

# --- 2. Ready-made training config -----------------------------------------------
# Never overwrite a config you've edited: write it only if it isn't there yet.
CONFIG="$WS/config/krea2_character_lora.yaml"
if [ ! -f "$CONFIG" ]; then
  cat > "$CONFIG" <<'YAML'
# Krea 2 character LoRA - ai-toolkit config.
# Train on Krea 2 Raw, generate with Krea 2 Turbo (or Muse) in ComfyUI.
#
# Before you start:
#   1. Put your images AND matching .txt captions in /workspace/aitk/datasets/my_character
#      (image01.jpg + image01.txt, ...). Write the trigger word into every caption.
#   2. Change "name" and "trigger_word" below.
#   3. Rough step guide: 15-25 images -> 1500-2000 steps; 25-40 images -> 2000-3000.
---
job: extension
config:
  name: "my_character_krea2_v1"        # also the LoRA's filename
  process:
    - type: "sd_trainer"
      training_folder: "/app/ai-toolkit/output"
      device: cuda:0
      trigger_word: "zxq_person"        # change to your own made-up word
      network:
        type: "lora"
        linear: 32
        linear_alpha: 32
      save:
        dtype: bf16
        save_every: 250                 # a checkpoint every 250 steps
        max_step_saves_to_keep: 12      # keep them all so you can compare
      datasets:
        - folder_path: "/app/ai-toolkit/datasets/my_character"
          caption_ext: "txt"
          caption_dropout_rate: 0.05
          shuffle_tokens: false
          cache_latents_to_disk: true
          resolution: [768, 1024]
      train:
        batch_size: 1
        steps: 2000
        gradient_accumulation: 1
        train_unet: true
        train_text_encoder: false
        gradient_checkpointing: true
        noise_scheduler: "flowmatch"
        timestep_type: "linear"
        optimizer: "adamw8bit"
        lr: 1e-4
        dtype: bf16
      model:
        name_or_path: "krea/Krea-2-Raw"
        arch: "krea2"
        quantize: true                  # fp8 base, fits a 32 GB card (5090)
        quantize_te: true
        low_vram: false                 # set true on a 24 GB card
      sample:
        sampler: "flowmatch"
        sample_every: 250
        width: 1024
        height: 1024
        prompts:
          - "[trigger], close-up portrait, soft window light, neutral background"
          - "[trigger] walking down a rainy city street at night, neon reflections, full body"
          - "[trigger] sitting at a cafe table, laughing, candid photo, afternoon light"
          - "[trigger] as an oil painting, dramatic lighting, three-quarter view"
        neg: ""
        seed: 42
        walk_seed: true
        guidance_scale: 4
        sample_steps: 25
meta:
  name: "[name]"
  version: "1.0"
YAML
  log "Wrote training config: $CONFIG"
else
  log "Training config already exists, leaving it alone: $CONFIG"
fi

# --- 3. Checks ---------------------------------------------------------------------
if [ -z "${HF_TOKEN:-}" ]; then
  log "WARNING: HF_TOKEN is not set. Krea 2 Raw is gated, so downloads and training will fail."
  log "         Add HF_TOKEN to the template's environment variables (or in the UI's Settings page)."
fi
if [ -z "${AI_TOOLKIT_AUTH:-}" ]; then
  log "WARNING: AI_TOOLKIT_AUTH is not set, so the web UI has no password."
fi
FREE_GB="$(df -BG --output=avail "$WS" 2>/dev/null | tail -1 | tr -dc '0-9')"
if [ -n "$FREE_GB" ] && [ "$FREE_GB" -lt 50 ]; then
  log "WARNING: only ${FREE_GB} GB free on $WS. Models need ~33 GB plus room for checkpoints and samples."
fi

# --- 4. Background model pre-download ---------------------------------------------
# Runs while you upload your dataset. If you start a job before it finishes, the job
# waits on the same files instead of downloading them twice (huggingface_hub locks them).
if [ "${PREFETCH_MODELS:-true}" = "true" ]; then
  (
    export HF_XET_HIGH_PERFORMANCE=1
    export HF_HUB_DOWNLOAD_TIMEOUT=60
    start=$SECONDS
    for attempt in 1 2 3; do
      echo "[krea2-lora] Pre-downloading models (attempt $attempt/3)..."
      if python3 - <<'PY'
from huggingface_hub import hf_hub_download, snapshot_download
print("[krea2-lora] Krea 2 Raw (~24 GB)...", flush=True)
hf_hub_download("krea/Krea-2-Raw", "raw.safetensors")
print("[krea2-lora] Qwen3-VL-4B text encoder (~9 GB)...", flush=True)
snapshot_download("Qwen/Qwen3-VL-4B-Instruct")
print("[krea2-lora] Qwen-Image VAE...", flush=True)
snapshot_download("Qwen/Qwen-Image", allow_patterns=["vae/*"])
PY
      then
        echo "[krea2-lora] MODELS READY after $(( (SECONDS - start) / 60 ))m$(( (SECONDS - start) % 60 ))s. You can start training."
        exit 0
      fi
      sleep 10
    done
    echo "[krea2-lora] Pre-download FAILED. Check HF_TOKEN and that you accepted the Krea 2 Raw license."
    echo "[krea2-lora] Training will try to download the models itself when a job starts."
  ) >> "$LOG_FILE" 2>&1 &
  log "Model pre-download running in the background. Follow it with: tail -f $LOG_FILE"
else
  log "PREFETCH_MODELS=false: models will download when the first job starts."
fi

log "Setup done. AI Toolkit UI is starting on port 8675."
exit 0
