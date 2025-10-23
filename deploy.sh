#!/usr/bin/env bash
# deploy.sh - Production-minded deploy script for a Dockerized app on a remote Linux server
# Features:
#  - First-run interactive .env creation (stores PAT) and subsequent non-interactive runs
#  - --reconfigure to recreate .env
#  - --cleanup to remove deployed resources
#  - --debug to pause after each major step (for testing/visual)
#
# NOTE: This script assumes an Ubuntu/Debian remote server. Adjust package manager commands for other distros.
set -euo pipefail
IFS=$'\n\t'



#############################################
# GLOBALS, LOGGING, TRAPS
#############################################
SCRIPT_NAME="$(basename "$0")"
START_TS="$(date '+%Y%m%d_%H%M%S')"
LOG_FILE="deploy_${START_TS}.log"

# Stream stdout+stderr to logfile and console
exec > >(tee -a "$LOG_FILE") 2>&1

# colors
RED="\033[31m"
YELLOW="\033[33m"
GREEN="\033[32m"
RESET="\033[0m"

# helpers
# log() { printf '%s:\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
log() { 
  printf "${GREEN}%s${RESET}:\t%s\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}
die() { 
  printf '\n'
  printf "${RED}%s: [ERROR] %s${RESET}\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; exit "${2:-1}"; 
}

# # helpers
# log() { printf '%s:\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*";}
# die()  { 
#   printf '\n\n' 
#   log "${RED}%s:\tFATAL: $*"; 
#   exit "${2:-1}"; 
# }

cleanup_and_exit() {
  local rc=${1:-0}   
  log "Exiting with code $rc. Log saved to $LOG_FILE"
  if [ "${DEBUG:-false}" = true ]; then
  read -rp "DEBUG: Press ENTER to close the script..."
  fi
  exit "$rc"
}


trap 'log "ERROR: unexpected failure. Check $LOG_FILE"; cleanup_and_exit 2' ERR
trap 'log "Received SIGINT or SIGTERM - exiting"; cleanup_and_exit 130' INT TERM



#############################################
# FLAGS: --cleanup, --reconfigure, --debug
#############################################
CLEANUP=false
RECONFIGURE=false
DEBUG=false

while [ "${1:-}" != "" ]; do
  case "$1" in
    --cleanup) CLEANUP=true; shift ;;
    --reconfigure) RECONFIGURE=true; shift ;;
    --debug) DEBUG=true; shift ;;
    -h|--help) echo "Usage: $SCRIPT_NAME [--cleanup] [--reconfigure] [--debug]"; exit 0 ;;
    *) break ;;
  esac
done

log "==== $SCRIPT_NAME START ===="



#############################################
# CONFIG FILE (.env) HANDLING
#############################################
ENV_FILE=".deploy.env"

ensure_gitignored_env() {
  if [ ! -f .gitignore ]; then
    echo "$ENV_FILE" > .gitignore
    log "Created .gitignore and added $ENV_FILE"
  elif ! grep -qxF "$ENV_FILE" .gitignore 2>/dev/null; then
     # Ensure we append on a new line
    printf '\n%s' "$ENV_FILE" >> .gitignore
    log "Added $ENV_FILE to .gitignore"
  fi
}

validate_env() {
  [ -n "$GIT_REPO" ] || die "Git repository URL is required"
  [ -n "$SSH_USER" ] || die "SSH username is required"
  [ -n "$SERVER_IP" ] || die "Server IP is required"
  [ -n "$SSH_KEY" ] || die "SSH key path is required"
  [ -f "${SSH_KEY/#\~/$HOME}" ] || die "SSH key not found at $SSH_KEY"

  if ! printf '%s\n' "$APP_PORT" | grep -Eq '^[0-9]+$'; then
    die "APP_PORT must be a number"
  fi
  if [ "$APP_PORT" -lt 1 ] || [ "$APP_PORT" -gt 65535 ]; then
    die "APP_PORT must be between 1 and 65535"
  fi
}


first_run_onboard() {
  log "Interactive onboarding: creating $ENV_FILE"

  read -rp "Git repository URL (HTTPS or git@...): " GIT_REPO
  read -rsp "Personal Access Token (PAT) (will be saved to $ENV_FILE): " PAT
  printf "\n"
  read -rp "Branch name [default: main]: " BRANCH
  BRANCH=${BRANCH:-main}
  read -rp "SSH username (e.g. ubuntu): " SSH_USER
  read -rp "Server IP or hostname: " SERVER_IP
  read -rp "Path to SSH private key (absolute or ~, e.g. ~/.ssh/id_rsa): " SSH_KEY
  read -rp "Application internal container port (e.g. 3000): " APP_PORT

  # validation
  validate_env

  # write .env
  {
    echo "GIT_REPO='$GIT_REPO'"
    echo "PAT='$PAT'"
    echo "BRANCH='$BRANCH'"
    echo "SSH_USER='$SSH_USER'"
    echo "SERVER_IP='$SERVER_IP'"
    echo "SSH_KEY='$SSH_KEY'"
    echo "APP_PORT='$APP_PORT'"
  } > "$ENV_FILE"

  chmod 600 "$ENV_FILE" || true
  log "Saved configuration to $ENV_FILE (permissions set to 600 where possible)"
  ensure_gitignored_env
}


# Load or create .env
if [ "$RECONFIGURE" = true ]; then
  log "--reconfigure requested: removing existing $ENV_FILE if present"
  rm -f "$ENV_FILE"
fi

if [ ! -f "$ENV_FILE" ]; then
  first_run_onboard
else
  # shellcheck disable=SC1090
  # source .env (we use eval to ensure quotes are respected)
  log "Loading config from $ENV_FILE"
  # Use a safe source: read line by line
  while IFS= read -r line; do
    # ignore empty and comments
    case "$line" in
      ''|\#*) continue ;;
    esac
    # eval line to set variable
    eval "$line"
  done < "$ENV_FILE"
fi

# Validation for subsequent deployments
validate_env
ensure_gitignored_env

#############################################
# SUMMARY & CONFIRMATION
#############################################
echo
log "=========== CONFIG SUMMARY ==========="
log "Server: ${SSH_USER}@${SERVER_IP}"
log "Repo: ${GIT_REPO}"
log "Branch: ${BRANCH}"
log "App internal port: ${APP_PORT}"
log "Env file: ${ENV_FILE}"
log "Debug mode: ${DEBUG}"
log "Cleanup mode: ${CLEANUP}"
log "======================================="
echo


# Ask for final confirmation before proceeding (only when not cleanup)
if [ "$CLEANUP" = false ]; then
  read -rp "Proceed with deployment? (y/N): " CONFIRM
  printf '\n'
  case "$CONFIRM" in
    [yY][eE][sS]|[yY]) log "User confirmed; proceeding." ;;
    *) log "Deployment aborted by user."; cleanup_and_exit 10 ;;
  esac
fi

# If debug, pause
pause_if_debug() {
  if [ "${DEBUG:-false}" = true ]; then
    printf '\n'
    read -rp "DEBUG: Press ENTER to continue to next step..."
    printf '\n'
  fi
}



#############################################
# SECTION A: LOCAL GIT CLONE / PULL
#############################################
REPO_DIR="$(basename -s .git "$GIT_REPO")"
if [ -z "$REPO_DIR" ]; then
  REPO_DIR="repo_$(date +%s)"
fi

# Function to detect if running in WSL
is_wsl() {
  grep -qi microsoft /proc/version 2>/dev/null
}

if is_wsl; then
  log "WSL detected - testing git connectivity..."
  if ! timeout 5 git ls-remote "$GIT_REPO" >/dev/null 2>&1; then
    die "Possible WSL git connectivity issue detected.
    Please confirm that your repository url is correct before trying again.
    If the issue persists, please fix with: wsl --shutdown (in PowerShell), then restart WSL 
    Restart windows entirely if the issue persists Or run this script in Git Bash instead."
  else 
    log "✅ Git connectivity confirmed";     
  fi
fi

log "STEP: Local repo prepare (dir: $REPO_DIR)"
if [ -d "$REPO_DIR/.git" ]; then
  log "Repo exists locally -> fetching latest..."
  cd "$REPO_DIR"
  git fetch --all --prune || die "git fetch failed"
  git checkout "$BRANCH" || die "git checkout $BRANCH failed"
  git pull origin "$BRANCH" || die "git pull failed"
  cd - >/dev/null || true
else
  log "Cloning repository locally..."
  # If GIT_REPO is HTTPS, inject token. If ssh URL, use as-is.
  if printf '%s\n' "$GIT_REPO" | grep -Eq '^https://'; then
    # Note: PAT may contain special characters; attempt simple substitution.
    printf '\n'
    AUTH_URL="${GIT_REPO/https:\/\//https://$PAT@}"
    git clone --progress --verbose --branch "$BRANCH" "$AUTH_URL" "$REPO_DIR" \
      && log "✅ Clone Completed" \
      || die "git clone failed"
  else
    git clone --progress  --branch "$BRANCH" "$GIT_REPO" "$REPO_DIR" || die "git clone failed"
  fi
fi
pause_if_debug


# Validate presence of Dockerfile or docker-compose.yml
if [ ! -d "$REPO_DIR" ]; then
  die "Repository directory $REPO_DIR does not exist after clone"
fi

log "STEP: Checking for Dockerfile/docker-compose presence..."
cd "$REPO_DIR" || die "Cannot enter repository directory $REPO_DIR"
if [ ! -f "Dockerfile" ] && [ ! -f "docker-compose.yml" ] && [ ! -f "docker-compose.yaml" ]; then
  die "No Dockerfile or docker-compose.yml found in project root: $(pwd)"
fi
log "✅ Dockerfile/docker-compose presence validated in $(pwd)"
cd - >/dev/null || true
pause_if_debug  


#############################################
# SECTION B: TEST SSH CONNECTIVITY (LOCAL)
#############################################
SSH_OPT="BatchMode=yes"
SSH_HOST_OPT="StrictHostKeyChecking=accept-new"
SSH_OPTS="-o BatchMode=yes -o StrictHostKeyChecking=accept-new -i ${SSH_KEY/#\~/$HOME}"
SSH_OPTN=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
  -i "${SSH_KEY/#\~/$HOME}"
)

# printf "ssh ${SSH_OPTS} $SSH_USER@$SERVER_IP"


log "STEP: Testing SSH connectivity to $SSH_USER@$SERVER_IP"
if ! ssh -v "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" "echo SSH_OK" >/dev/null 2>&1; then
  die "SSH connectivity test failed. Check SSH_USER, SERVER_IP and SSH_KEY"
fi
log "✅ SSH connectivity OK"
pause_if_debug



#############################################
# SECTION C: PREPARE REMOTE SERVER (REMOTE)
#############################################
REMOTE_SCRIPT_PREP=$(cat <<'REMOTE_PREP'
set -euo pipefail
# Basic remote bootstrap (Ubuntu/Debian)
 GREEN="\033[32m"
 RESET="\033[0m"
log_remote() { printf "${GREEN}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
log_remote "REMOTE: updating packages..."
if command -v apt-get >/dev/null 2>&1; then
  sudo apt-get update -y
  # Install docker if missing
  if ! command -v docker >/dev/null 2>&1; then
    log_remote "REMOTE: installing docker..."
    sudo apt-get install -y ca-certificates curl gnupg lsb-release
    sudo mkdir -p /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
    sudo apt-get update -y
    sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
    sudo systemctl enable --now docker
  else
    log_remote "REMOTE: docker already installed: $(docker --version 2>/dev/null || true)"
  fi
  # Install docker-compose (legacy) if docker-compose not present
  if ! command -v docker-compose >/dev/null 2>&1; then
    sudo apt-get install -y docker-compose || true
  fi
  # Install nginx if missing
  if ! command -v nginx >/dev/null 2>&1; then
    log_remote "REMOTE: installing nginx..."
    sudo apt-get install -y nginx
    sudo systemctl enable --now nginx
  else
    log_remote "REMOTE: nginx already installed: $(nginx -v 2>&1 || true)"
  fi
else
  log_remote "REMOTE: Non-apt system detected, please install Docker, Docker Compose and Nginx manually."
  exit 2
fi

# Add user to docker group if docker installed and group exists
if getent group docker >/dev/null 2>&1; then
  sudo usermod -aG docker "$USER" || true
fi

log_remote "REMOTE: preparation complete"
REMOTE_PREP
)

log "STEP: Preparing remote server (may require sudo on remote)"
ssh -v "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" "bash -s" <<EOF
$REMOTE_SCRIPT_PREP
EOF
log "✅ Remote server prepared (Docker, Nginx checked/installed where possible)"
pause_if_debug



#############################################
# SECTION D: TRANSFER FILES & DEPLOY (REMOTE)
#############################################
REMOTE_APP_DIR="~/deployed_apps/${REPO_DIR}"

log "STEP: Preparing remote directory"
ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" "mkdir -p $REMOTE_APP_DIR" || die "Failed to prepare remote directory"


SSH_KEY_EXPANDED="${SSH_KEY/#\~/$HOME}"
RSYNC_SSH="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i $SSH_KEY_EXPANDED"

log "STEP: Transfer project to remote server using rsync"
# Use rsync for efficient transfers
rsync -avz -e "$RSYNC_SSH" --delete --exclude='.git' "$REPO_DIR/" "$SSH_USER@$SERVER_IP:${REMOTE_APP_DIR}/" || die "rsync transfer failed"

log "✅ Project files transferred to $SSH_USER@$SERVER_IP:$REMOTE_APP_DIR"
pause_if_debug

# Build & run containers remotely
REMOTE_DEPLOY_RUN=$(cat <<'REMOTE_RUN'
set -euo pipefail
 GREEN="\033[32m"
 RESET="\033[0m"
log_remote() { printf "${GREEN}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
APP_DIR="$1"
cd "$APP_DIR" || exit 3

# Stop existing docker-compose or container(s) safely
if [ -f docker-compose.yml ] || [ -f docker-compose.yaml ]; then
  log_remote "REMOTE: docker-compose detected - attempting graceful update"
  # ensure no duplicate named networks, use project dir name
  docker compose down || true
  docker compose pull || true
  docker compose up -d --build
else
  # try Dockerfile flow - build and restart container (assumes Dockerfile provides EXPOSE and startup)
  IMAGE_TAG="deployed_$(basename "$APP_DIR")"
  docker build -t "$IMAGE_TAG" .
  # stop & remove old container if present
  if docker ps -a --format '{{.Names}}' | grep -q "^${IMAGE_TAG}$"; then
    docker stop "$IMAGE_TAG" || true
    docker rm "$IMAGE_TAG" || true
  fi
  # run container
  docker run -d --name "$IMAGE_TAG" -p 127.0.0.1:${2}:${2} "$IMAGE_TAG"
fi

# Give containers a moment to initialize
sleep 5

# Basic container health check
if docker ps --format '{{.Names}} {{.Status}}' | grep -q '.'; then
  log_remote "REMOTE: Docker containers appear running"
else
  log_remote "REMOTE: No running containers detected"
fi

log_remote "REMOTE: deploy run complete"
REMOTE_RUN
)


log "STEP: Starting remote deploy (build/run containers)"
ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" "bash -s" <<EOF
$REMOTE_DEPLOY_RUN
"$REMOTE_APP_DIR" "$APP_PORT"
EOF

log "✅ Containers built and started on remote"
pause_if_debug



#############################################
# SECTION E: NGINX CONFIGURATION (REMOTE)
#############################################
NGINX_SITE="/etc/nginx/sites-available/deployed_app"
NGINX_LINK="/etc/nginx/sites-enabled/deployed_app"

log "STEP: Configuring Nginx to reverse-proxy to localhost:$APP_PORT"

REMOTE_NGINX_CONF=$(cat <<'NGINX_CONF'
set -euo pipefail
 GREEN="\033[32m"
 RESET="\033[0m"
log_remote() { printf "${GREEN}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
APP_PORT="$1"
NGINX_SITE="/etc/nginx/sites-available/deployed_app"
NGINX_LINK="/etc/nginx/sites-enabled/deployed_app"

# Backup existing config
if [ -f "$NGINX_SITE" ]; then
  sudo cp "$NGINX_SITE" "${NGINX_SITE}.bak_$(date +%s)" || true
fi

sudo tee "$NGINX_SITE" > /dev/null <<'EOF_NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    location / {
        proxy_pass http://127.0.0.1:__APP_PORT__;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
EOF_NGINX

sudo sed -i "s/__APP_PORT__/${APP_PORT}/g" "$NGINX_SITE"

# Enable site
if [ ! -L "$NGINX_LINK" ]; then
  sudo ln -sf "$NGINX_SITE" "$NGINX_LINK"
fi

# Test and reload nginx
if sudo nginx -t; then
  sudo systemctl reload nginx
  log_remote "REMOTE: Nginx reloaded successfully"
else
  log_remote "REMOTE: Nginx test failed"
  exit 6
fi
NGINX_CONF
)

# Send nginx config block to remote and fill APP_PORT
ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" "bash -s" <<EOF
$REMOTE_NGINX_CONF
"$APP_PORT"
EOF

log "✅ Nginx configured to proxy HTTP -> localhost:$APP_PORT"
pause_if_debug



#############################################
# SECTION F: VALIDATION & HEALTH CHECKS (REMOTE + LOCAL)
#############################################
log "STEP: Performing health checks"

# Remote check: docker service, container listing, nginx status
ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" "bash -s" <<'EOF'
set -euo pipefail
 GREEN="\033[32m"
 RESET="\033[0m"
log_remote() { printf "${GREEN}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
log_remote "REMOTE CHECK: docker service status"
if systemctl is-active --quiet docker; then log_remote "docker: active"; else log_remote "docker: NOT ACTIVE"; fi

log_remote "REMOTE CHECK: nginx status"
if systemctl is-active --quiet nginx; then log_remote "nginx: active"; else log_remote "nginx: NOT ACTIVE"; fi

log_remote "REMOTE CHECK: docker ps"
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
EOF

# Local check: try curl to server public IP
if command -v curl >/dev/null 2>&1; then
  HTTP_RESPONSE="$(curl -sS -o /dev/null -w '%{http_code}' "http://${SERVER_IP}/" || true)"
  if [ "$HTTP_RESPONSE" = "200" ] || [ "$HTTP_RESPONSE" = "301" ] || [ "$HTTP_RESPONSE" = "302" ]; then
    log "REMOTE ENDPOINT OK: http://${SERVER_IP}/ returned HTTP $HTTP_RESPONSE"
  else
    log "WARNING: http://${SERVER_IP}/ returned HTTP $HTTP_RESPONSE (not 200/301/302). Check app logs."
  fi
else
  log "curl not available locally to test endpoint; please test http://${SERVER_IP}/ manually."
fi



#############################################
# FINISH
#############################################
log "==== DEPLOYMENT COMPLETE ===="
log "Log file: $(realpath "$LOG_FILE")"
cleanup_and_exit 0