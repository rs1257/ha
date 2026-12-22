#!/usr/bin/env bash
set -euxo pipefail

# 0. Clean up broken Docker repo files from previous attempts
sudo rm -f /etc/apt/sources.list.d/docker.list /etc/apt/keyrings/docker.asc /etc/apt/keyrings/docker.gpg

# 1. Install prerequisites
sudo apt-get update
sudo apt-get install -y ca-certificates curl

# 2. Install or update 'just' in ~/.local/bin
mkdir -p ~/.local/bin
curl --proto '=https' --tlsv1.2 -sSf https://just.systems/install.sh | bash -s -- --to ~/.local/bin --force

# Add ~/.local/bin to ~/.zshrc if not already present
if ! grep -q 'export PATH="$HOME/.local/bin:$PATH"' ~/.zshrc 2>/dev/null; then
  echo 'export PATH="$HOME/.local/bin:$PATH"' >>~/.zshrc
fi

# 3. Set up Docker's official repository and GPG key
DOCKER_BASE="https://download.docker.com/linux/ubuntu"
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL "${DOCKER_BASE}/gpg" -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  sudo tee /etc/apt/sources.list.d/docker.list >/dev/null

# 4. Install Docker Engine & Docker Compose plugin
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# 5. Add current user to the docker group
sudo usermod -aG docker "$USER"

# 6. Pre-create volume directories and fix n8n permissions (UID/GID 1000)
mkdir -p ./config ./ollama-data ./n8n-data
sudo chown -R 1000:1000 ./n8n-data

# 7. Install lazydocker
curl https://raw.githubusercontent.com/jesseduffield/lazydocker/master/scripts/install_update_linux.sh | bash

curl -fsSL https://mise.run/zsh | sh
mise trust
mise install
uv init --no-workspace
uv add langchain langchain-openai
mise reshim

echo 'eval "$(mise activate zsh)"' >>~/.zshrc
# source ~/.zshrc

echo "Installation complete! Restart your terminal (or run 'exec zsh') to apply PATH and Docker group changes."
