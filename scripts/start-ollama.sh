#!/bin/bash
# Start Ollama with Metal acceleration for Apple Silicon GPUs

# Check if Ollama is already installed
if ! command -v ollama &> /dev/null; then
    echo "Ollama is not installed. Install the macOS app from https://ollama.com/download"
    echo "(/usr/local/bin/ollama is a symlink into /Applications/Ollama.app — not a brew install.)"
    echo "Then run this script again."
    exit 1
fi

# Use default Ollama models directory if not already set
if [ -z "$OLLAMA_DATA_DIR" ]; then
    OLLAMA_DATA_DIR="$HOME/.ollama"
fi

# Ensure the directory exists
mkdir -p "$OLLAMA_DATA_DIR"

# Environment variables for Metal optimization
# Deliberately NOT setting OLLAMA_CONTEXT_LENGTH: since 0.40 the server sizes the
# default context from available VRAM ("vram-based default context" in the server
# log). On this 128GB M2 Ultra it reports 107.5 GiB and picks 262144. Pinning the
# old 131072 here would halve that. Set it only to cap context below the
# VRAM-derived default, e.g. to limit KV-cache memory.
export OLLAMA_HOST=0.0.0.0:11434  # Make accessible from Docker
export OLLAMA_MODELS="$OLLAMA_DATA_DIR/models"
export METAL_DEVICE_WRAPPER_ENABLED=1  # Enable Metal acceleration
export METAL_DEBUG_ERROR_MODE=1        # Show detailed Metal errors

# Optional: Set number of threads based on CPU cores
# Adjust these values based on your specific M2 Ultra configuration
export OLLAMA_NUM_CPU=20

# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

# Check if Ollama is already running
if ollama_running; then
    echo "Ollama is already running on port 11434."
    echo "If you want to restart with new settings, please stop it first."
    exit 0
fi

# Start Ollama service
echo "Starting Ollama with Metal acceleration..."
echo "Models will be stored in: $OLLAMA_DATA_DIR"
echo "API will be available at: http://localhost:11434"
echo "Metal acceleration: ENABLED"

# Run ollama serve in the background using nohup
LOG_FILE="$OLLAMA_DATA_DIR/ollama.log"
echo "Starting Ollama in background mode. Logs will be written to: $LOG_FILE"
nohup ollama serve > "$LOG_FILE" 2>&1 &
PID=$!
echo "Ollama started with PID: $PID"
