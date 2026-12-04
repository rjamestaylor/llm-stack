#!/bin/bash
# Pull recommended models for Ollama with Metal acceleration (FP16 variants)
# Optimized for MacStudio Pro M2 Ultra
echo "Deprecated."
exit 0

# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

echo -e "${GREEN}Pulling LLM Models with Metal Acceleration (FP16 variants)${NC}"
echo -e "${BLUE}Optimized for MacStudio Pro M2 Ultra${NC}"
echo "===================================================="

# Check if Ollama is installed
if ! command -v ollama &> /dev/null; then
    echo -e "${RED}Error: Ollama is not installed.${NC}"
    echo "Please install Ollama with: brew install ollama"
    exit 1
fi

# Check if Ollama is running
if ! ollama_running; then
    echo -e "${RED}Error: Ollama is not running.${NC}"
    echo "Please start Ollama first with: gollm start"
    exit 1
fi

# Define models optimized for Apple Silicon with Metal
# For best Metal acceleration, prefer fp16 models when available
models=(
    #"llama3.1:70b-instruct-fp16"    # Full precision works better with Metal
    #"mixtral:8x7b-instruct-v0.1-fp16"
    #"qwen2.5:72b-instruct"
    #"codestral:22b-instruct-v0.1"
    #"llama3.1:8b-instruct"
    #"mistral:7b-instruct"
    "gpt-oss:120b"
    #"gpt-oss:20b"
    "qwen3.5:35b"
    "qwen3.5:122b"
    #"ministral-3:8b"
    #"devstral-2:latest"
)

# Get list of already pulled models
echo -e "${BLUE}Checking existing models...${NC}"
existing_models=$(ollama list | tail -n +2 | awk '{print $1}')

# Counter for pulled models
pulled_count=0

# Pull each model
for model in "${models[@]}"; do
    # Check if model is already pulled
    if echo "$existing_models" | grep -qx "$model"; then
        echo -e "${YELLOW}Model $model is already pulled. Skipping.${NC}"
        continue
    fi
    
    # Pull the model
    echo -e "${BLUE}Pulling $model...${NC}"
    if ollama pull "$model"; then
        echo -e "${GREEN}Successfully pulled $model${NC}"
        pulled_count=$((pulled_count + 1))
    else
        echo -e "${RED}Failed to pull $model${NC}"
    fi
    
    echo "----------------------------------------------------"
done

# Show summary
echo -e "${GREEN}Model pulling complete!${NC}"
if [ $pulled_count -gt 0 ]; then
    echo -e "${BLUE}Pulled $pulled_count new models.${NC}"
else
    echo -e "${YELLOW}No new models were pulled. All requested models were already available.${NC}"
fi

echo -e "${BLUE}Available models with Metal acceleration:${NC}"
ollama list

echo ""
echo -e "${YELLOW}IMPORTANT NOTES:${NC}"
echo -e "• Models are optimized for Metal acceleration on Apple Silicon"
echo -e "• These models use FP16 variants when available for optimal performance"
echo -e "• The models are stored in ~/ollama-data"
echo "===================================================="
