#!/usr/bin/env bash
# Set up Live Talk in a local Python virtualenv (zero cloud voice APIs required).
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

DOWNLOAD_VOICE=0
for arg in "$@"; do
  case "$arg" in
    --download-voice) DOWNLOAD_VOICE=1 ;;
    -h|--help)
      echo "Usage: ./setup.sh [--download-voice]"
      echo "  --download-voice  Download kokoro-v1.0.onnx and voices-v1.0.bin from GitHub releases"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: ./setup.sh [--download-voice]" >&2
      exit 1
      ;;
  esac
done

if [[ ! -f requirements.txt ]]; then
  echo "Error: requirements.txt not found in $REPO_DIR" >&2
  exit 1
fi

if [[ ! -f .env ]]; then
  if [[ -f .env.example ]]; then
    cp .env.example .env
    echo "Created .env from .env.example"
  else
    echo "Warning: .env.example not found; skipping .env creation" >&2
  fi
fi

mkdir -p data models

if [[ ! -d .venv ]]; then
  python3 -m venv .venv
fi
.venv/bin/pip install --upgrade pip >/dev/null
.venv/bin/pip install -r requirements.txt

MODEL_FILE="models/kokoro-v1.0.onnx"
VOICES_FILE="models/voices-v1.0.bin"
MODEL_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx"
VOICES_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin"

download_file() {
  local url="$1"
  local dest="$2"
  local tmp="${dest}.part"
  echo "Downloading $(basename "$dest") ..."
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --retry-delay 2 -o "$tmp" "$url"
  else
    python3 - "$url" "$tmp" <<'PY'
import sys, urllib.request
url, dest = sys.argv[1], sys.argv[2]
with urllib.request.urlopen(url) as r, open(dest, "wb") as f:
    while True:
        chunk = r.read(1024 * 1024)
        if not chunk:
            break
        f.write(chunk)
PY
  fi
  mv "$tmp" "$dest"
}

if [[ "$DOWNLOAD_VOICE" -eq 1 ]]; then
  if [[ ! -f "$MODEL_FILE" ]]; then
    download_file "$MODEL_URL" "$MODEL_FILE"
  else
    echo "Already present: $MODEL_FILE"
  fi
  if [[ ! -f "$VOICES_FILE" ]]; then
    download_file "$VOICES_URL" "$VOICES_FILE"
  else
    echo "Already present: $VOICES_FILE"
  fi
fi

if [[ ! -f "$MODEL_FILE" || ! -f "$VOICES_FILE" ]]; then
  echo ""
  echo "Voice model files are required before starting Live Talk."
  echo "Place these two files in the models/ directory:"
  echo "  models/kokoro-v1.0.onnx"
  echo "  models/voices-v1.0.bin"
  echo ""
  echo "You can download them automatically by re-running:"
  echo "  ./setup.sh --download-voice"
  echo ""
  echo "Or fetch them manually from:"
  echo "  $MODEL_URL"
  echo "  $VOICES_URL"
fi

echo ""
echo "Setup complete! Start Live Talk with:"
echo "  .venv/bin/uvicorn app.server:app --host 127.0.0.1 --port 8191"