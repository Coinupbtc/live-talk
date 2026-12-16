# Live Talk

**Talk to your local AI stack in real time — hands-free voice, live coding-stream watch, and a confirmation-gated Windows screen companion. Zero cloud voice APIs.**

![Live Talk](docs/hero.png)

---

## At a glance

| | |
|---|---|
| **What it is** | A real-time WebSocket voice AI web app built on local ASR + an OpenAI-compatible local LLM + Kokoro ONNX TTS + vision, paired with **Live Watch** for observing CLI agent runs and an optional Windows screen companion. |
| **What it is for** | Talking to your local AI stack hands-free from phone or desktop with instant barge-in, zero cloud voice APIs, and safe confirmation-gated tools. |
| **How to use** | `./setup.sh`, then start `.venv/bin/uvicorn app.server:app --host 127.0.0.1 --port 8191`. |
| **Requirements** | Python 3.10+, a local OpenAI-compatible LLM server, optional Tailscale HTTPS for mobile mic capture. |
| **License** | MIT |

---

## 60-Second Quickstart

```bash
git clone https://github.com/Coinupbtc/live-talk.git
cd live-talk
./setup.sh
```

`setup.sh` creates a `.venv`, installs dependencies, and copies `.env.example` to `.env` if one does not already exist. To also download the Kokoro-82M ONNX voice weights, run:

```bash
./setup.sh --download-voice
```

Then edit `.env` and point `LIVE_TALK_LLM_URL` at your local OpenAI-compatible server:

```dotenv
LIVE_TALK_LLM_URL=http://127.0.0.1:8888/v1
LIVE_TALK_LLM_MODEL=local-model
```

Start the server:

```bash
.venv/bin/uvicorn app.server:app --host 127.0.0.1 --port 8191
```

Open `http://127.0.0.1:8191` in your browser. For phone mic capture over HTTPS, expose the port through Tailscale Serve (see [Configuration](#configuration)).

---

## Core Capabilities

### Real-Time Voice Loop (`/ws/live`)

A single WebSocket carries the whole conversation:

- **Streaming mic capture** with RMS-based voice activity detection (VAD) — no wake word, no button mashing.
- **Sub-second local ASR** via `app/asr.py` (with `app/asr_rumble.py` as an alternate engine).
- **Parallel Kokoro-82M ONNX TTS** (`app/tts.py`) — speech starts streaming back while the LLM is still generating.
- **Instant barge-in** — start talking and playback stops immediately; the new utterance takes over.

### Live Watch (`app/watch.py`, `app/static/watch.js`)

Observe local coding agent runs as they happen:

- Follow a running CLI agent's output stream in the browser.
- Inspect **bounded, secret-filtered git diffs** — size-capped and scrubbed of credentials before they ever reach the UI.
- Preview local web builds live, side by side with the agent's progress.

### Confirmation-Gated Tools (`app/tools.py`)

Tools are powerful, so they are gated by a **two-tier safety model**:

- **Atomic SQLite confirmation gates** — every mutating server tool requires an explicit, single-use voice confirmation that cannot be replayed or raced.
- **Sensitive-window protection** — the screen companion refuses to capture protected windows.
- **Strict SSRF IP/CIDR checks** — `open_url` validates outbound targets against private, loopback, link-local, and reserved ranges.

### Optional Windows Screen Companion (`scripts/windows-screen-agent.ps1`)

A PowerShell agent that bridges your Windows desktop into Live Talk:

- **Loopback-only** listener with **shared bearer-token** authentication (`LIVE_TALK_SCREEN_TOKEN`, or a token file at `%USERPROFILE%\.livetalk\token`).
- Screen capture and an **Ask-AI** vision bridge — ask "what's on my screen?" and get an answer through the same voice loop.
- Fully optional; Live Talk runs fine without it.

---

## Configuration

Copy `.env.example` to `.env` and adjust:

```dotenv
# --- Server ---
LIVE_TALK_HOST=127.0.0.1
LIVE_TALK_PORT=8191

# --- Local LLM (OpenAI-compatible) ---
LIVE_TALK_LLM_URL=http://127.0.0.1:8888/v1
LIVE_TALK_LLM_MODEL=local-model
LIVE_TALK_LLM_API_KEY=

# --- ASR / TTS ---
LIVE_TALK_ASR_URL=

# --- Model / data directories ---
LIVE_TALK_MODELS_DIR=
LIVE_TALK_DATA_DIR=

# --- Live Watch ---
LIVE_TALK_PROJECTS_DIR=~/projects

# --- Optional context file ---
LIVE_TALK_CONTEXT_FILE=

# --- Windows Screen Companion (optional) ---
LIVE_TALK_DESKTOP_URL=http://127.0.0.1:8795
LIVE_TALK_DESKTOP_TOKEN=
LIVE_TALK_DESKTOP_TOKEN_PATH=~/.config/live-talk/desktop-screen.token

# --- Status tool ---
LIVE_TALK_STATUS_UNITS=live-talk.service

# --- Optional integrations ---
# LIVE_TALK_BRAIN_BIN=
# LIVE_TALK_NOTES_INBOX=
# LIVE_TALK_CODING_AGENT_CMD=
# LIVE_TALK_PREVIEW_PRESETS_JSON=
# LIVE_TALK_DESKTOP_WAKE_CMD=
```

All defaults bind to loopback. Nothing is exposed to the network unless you explicitly choose to.

---

## Testing

```bash
python3 -m unittest -v tests/test_smoke.py
```

The smoke suite covers the voice loop wiring, confirmation-gate behavior, diff filtering, and SSRF guards.

---

## License

MIT — see [LICENSE](LICENSE).