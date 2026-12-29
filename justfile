# List commands
default:
    @just --list

# Internal check to start Docker daemon on WSL if not running
_ensure-docker:
    @docker info > /dev/null 2>&1 || (echo "Starting Docker daemon..." && sudo sh -c 'ulimit -Sn 1024 && service docker start' && sleep 2)

# Start services
up: _ensure-docker
    docker compose up -d
    lazydocker

# Stop services
down: _ensure-docker
    docker compose down

# Restart services
restart: _ensure-docker
    docker compose restart
    lazydocker

# View logs
logs: _ensure-docker
    docker compose logs -f

# Check status
status: _ensure-docker
    docker compose ps

# Update images and restart
update: _ensure-docker
    docker compose pull
    docker compose up -d
    lazydocker

# Download an Ollama model (e.g., just ollama-pull llama3.2)
ollama-pull model="llama3.2": _ensure-docker
    docker exec -it ollama ollama pull {{model}}

# List downloaded Ollama models
ollama-list: _ensure-docker
    docker exec -it ollama ollama list

# Chat with a model in the terminal (e.g., just ollama-chat llama3.2)
ollama-chat model="llama3.2": _ensure-docker
    docker exec -it ollama ollama run {{model}}

# Remove an Ollama model (e.g., just ollama-rm llama3.2)
ollama-rm model: _ensure-docker
    docker exec -it ollama ollama rm {{model}}
