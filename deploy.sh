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

log "STEP: Transfering project to remote server using rsync..."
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
APP_PORT="$2"

log_remote "Received APP_DIR: $APP_DIR"
log_remote "Received APP_PORT: $APP_PORT"

# Validate arguments
if [ -z "$APP_DIR" ]; then
  log_remote "ERROR: APP_DIR not provided"
  exit 3
fi

if [ -z "$APP_PORT" ]; then
  log_remote "ERROR: APP_PORT not provided"
  exit 3
fi

# Change to app directory
if ! cd "$APP_DIR"; then
  log_remote "ERROR: Cannot access directory $APP_DIR"
  exit 3
fi

log_remote "Working directory: $(pwd)"

# Determine Docker Compose command (v1 vs v2 compatibility)
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD="docker compose"
  log_remote "Using Docker Compose v2 (plugin)"
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_CMD="docker-compose"
  log_remote "Using Docker Compose v1 (standalone)"
else
  COMPOSE_CMD=""
  log_remote "No docker compose found, will try Dockerfile"
fi

# Stop existing docker-compose or container(s) safely
if [ -f docker-compose.yml ] || [ -f docker-compose.yaml ]; then
  if [ -z "$COMPOSE_CMD" ]; then
    log_remote "ERROR: docker-compose.yml found but no compose command available"
    exit 4
  fi
  
  log_remote "docker-compose detected - attempting graceful update"
  
  # Stop and remove existing containers
  $COMPOSE_CMD down || true
  
  # Pull images if they're pre-built (ignore errors for local builds)
  $COMPOSE_CMD pull || true
  
  # Build and start containers
  $COMPOSE_CMD up -d --build
  
  # Get the project name for validation
  PROJECT_NAME=$(basename "$APP_DIR" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]//g')
  
else
  log_remote "No docker-compose file found, using Dockerfile"
  
  # Verify Dockerfile exists
  if [ ! -f Dockerfile ]; then
    log_remote "ERROR: No Dockerfile found in $APP_DIR"
    exit 4
  fi
  
  # Build image
  IMAGE_TAG="deployed_$(basename "$APP_DIR")"
  log_remote "Building Docker image: $IMAGE_TAG"
  
  if ! docker build -t "$IMAGE_TAG" .; then
    log_remote "ERROR: Docker build failed"
    exit 5
  fi
  
  # Stop & remove old container if present
  if docker ps -a --format '{{.Names}}' | grep -q "^${IMAGE_TAG}$"; then
    log_remote "Stopping existing container: $IMAGE_TAG"
    docker stop "$IMAGE_TAG" || true
    docker rm "$IMAGE_TAG" || true
  fi
  
  # Run container with port mapping
  log_remote "Starting container on port 127.0.0.1:${APP_PORT}:${APP_PORT}"
  if ! docker run -d \
    --name "$IMAGE_TAG" \
    -p "127.0.0.1:${APP_PORT}:${APP_PORT}" \
    --restart unless-stopped \
    "$IMAGE_TAG"; then
    log_remote "ERROR: Failed to start container"
    exit 5
  fi
fi

# Give containers time to initialize
log_remote "Waiting for containers to initialize..."
sleep 10

# Enhanced container health check
log_remote "Checking container status..."
RUNNING_CONTAINERS=$(docker ps --format '{{.Names}}' 2>/dev/null | wc -l)

if [ "$RUNNING_CONTAINERS" -gt 0 ]; then
  log_remote "Found $RUNNING_CONTAINERS running container(s):"
  docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true
  
  # Test if the app port is responding (basic check)
  log_remote "Testing if port $APP_PORT is accessible..."
  if command -v nc >/dev/null 2>&1; then
    if nc -z 127.0.0.1 "$APP_PORT" 2>/dev/null; then
      log_remote "✓ Port $APP_PORT is open and responding"
    else
      log_remote "WARNING: Port $APP_PORT is not responding yet (may need more time)"
    fi
  elif command -v curl >/dev/null 2>&1; then
    if curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${APP_PORT}/" 2>/dev/null | grep -q "[0-9]"; then
      log_remote "✓ Application responding on port $APP_PORT"
    else
      log_remote "WARNING: Application not responding on port $APP_PORT yet"
    fi
  fi
else
  log_remote "ERROR: No running containers detected!"
  log_remote "Checking recent container logs..."
  
  # Try to show logs from failed containers
  if [ -n "${IMAGE_TAG:-}" ]; then
    docker logs "$IMAGE_TAG" 2>&1 | tail -20 || true
  fi
  exit 6
fi

log_remote "✓ Deploy run complete"
REMOTE_RUN
)


log "STEP: Starting remote deploy (build or run containers)"

# Create remote app directory if it doesn't exist
log "Creating remote directory structure..."
ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" "mkdir -p ~/deployed_apps" || die "Failed to create remote directory"

# Execute deployment
if ! ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" bash -s "$REMOTE_APP_DIR" "$APP_PORT" <<EOF
$REMOTE_DEPLOY_RUN
EOF
then
  die "Remote deployment failed. Check logs above for details."
fi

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

# Validate argument
if [ -z "$APP_PORT" ]; then
  log_remote "ERROR: APP_PORT not provided"
  exit 7
fi

log_remote "Configuring Nginx for port $APP_PORT"

# Backup existing config
if [ -f "$NGINX_SITE" ]; then
  sudo cp "$NGINX_SITE" "${NGINX_SITE}.bak_$(date +%s)" || true
  log_remote "Backed up existing nginx config"
fi

# Remove conflicting default site
if [ -f /etc/nginx/sites-enabled/default ]; then
  log_remote "Removing default nginx site to avoid conflicts"
  sudo rm /etc/nginx/sites-enabled/default || true
fi

# Create nginx configuration
log_remote "Writing nginx configuration..."
sudo tee "$NGINX_SITE" > /dev/null <<'EOF_NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    # Security headers
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;

    # Logging
    access_log /var/log/nginx/deployed_app_access.log;
    error_log /var/log/nginx/deployed_app_error.log;

    location / {
        proxy_pass http://127.0.0.1:__APP_PORT__;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port $server_port;
        
        # WebSocket support
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        
        # Timeouts
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;
        
        # Buffering
        proxy_buffering on;
        proxy_buffer_size 4k;
        proxy_buffers 8 4k;
        proxy_busy_buffers_size 8k;
    }

    # Health check endpoint (optional - returns 200 if nginx is up)
    location /nginx-health {
        access_log off;
        return 200 "healthy\n";
        add_header Content-Type text/plain;
    }
}
EOF_NGINX

# Replace port placeholder
log_remote "Setting port to $APP_PORT"
sudo sed -i "s|__APP_PORT__|${APP_PORT}|g" "$NGINX_SITE"

# Enable site
if [ ! -L "$NGINX_LINK" ]; then
  log_remote "Enabling site"
  sudo ln -sf "$NGINX_SITE" "$NGINX_LINK"
else
  log_remote "Site already enabled"
fi

# Test configuration
log_remote "Testing nginx configuration..."
if sudo nginx -t 2>&1; then
  log_remote "✓ Nginx configuration valid"
  
  # Reload nginx
  log_remote "Reloading nginx..."
  if sudo systemctl reload nginx; then
    log_remote "✓ Nginx reloaded successfully"
  else
    log_remote "ERROR: Nginx reload failed"
    exit 8
  fi
else
  log_remote "ERROR: Nginx configuration test failed"
  sudo nginx -t 2>&1 || true
  exit 7
fi

# Verify nginx is running
if sudo systemctl is-active --quiet nginx; then
  log_remote "✓ Nginx is active and running"
else
  log_remote "WARNING: Nginx is not active"
  exit 9
fi

log_remote "✓ Nginx configuration complete"
NGINX_CONF
)

# Execute nginx configuration on remote server
if ! ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" bash -s "$APP_PORT" <<EOF
$REMOTE_NGINX_CONF
EOF
then
  die "Nginx configuration failed. Check logs above for details."
fi

log "✅ Nginx configured to proxy HTTP -> localhost:$APP_PORT"
pause_if_debug



#############################################
# SECTION F: VALIDATION & HEALTH CHECKS (REMOTE + LOCAL)
#############################################

# Remote check: docker service, container listing, nginx status
REMOTE_HEALTH_CHECK=$(cat <<'HEALTH_EOF'
set -euo pipefail
GREEN="\033[32m"
RED="\033[31m"
YELLOW="\033[33m"
RESET="\033[0m"
log_remote() { printf "${GREEN}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
log_error() { printf "${RED}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
log_warn() { printf "${YELLOW}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }

APP_PORT="$1"
REPO_DIR="$2"

log_remote "========== HEALTH CHECK START =========="

# Check 1: Docker Service
log_remote "CHECK 1: Docker service status"
if systemctl is-active --quiet docker; then
    log_remote "✓ Docker service: ACTIVE"
    DOCKER_VERSION=$(docker --version 2>/dev/null || echo "unknown")
    log_remote "  Version: $DOCKER_VERSION"
else
    log_error "✗ Docker service: NOT ACTIVE"
    exit 10
fi

# Check 2: Nginx Service
log_remote "CHECK 2: Nginx service status"
if systemctl is-active --quiet nginx; then
    log_remote "✓ Nginx service: ACTIVE"
    NGINX_VERSION=$(nginx -v 2>&1 | cut -d'/' -f2 || echo "unknown")
    log_remote "  Version: nginx/$NGINX_VERSION"
else
    log_error "✗ Nginx service: NOT ACTIVE"
    exit 11
fi

# Check 3: Running Containers
log_remote "CHECK 3: Container status"
RUNNING_CONTAINERS=$(docker ps --format '{{.Names}}' 2>/dev/null | wc -l)
log_remote "  Running containers: $RUNNING_CONTAINERS"

if [ "$RUNNING_CONTAINERS" -eq 0 ]; then
    log_error "✗ No containers are running!"
    exit 12
fi

# Display container details
log_remote "  Container details:"
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' | while IFS= read -r line; do
    log_remote "    $line"
done

# Check 4: Specific Container (if using Dockerfile)
IMAGE_TAG="deployed_${REPO_DIR}"
if docker ps --format '{{.Names}}' | grep -q "^${IMAGE_TAG}$"; then
    log_remote "✓ Container '$IMAGE_TAG' is running"
    
    # Get container status
    CONTAINER_STATUS=$(docker inspect --format='{{.State.Status}}' "$IMAGE_TAG" 2>/dev/null || echo "unknown")
    log_remote "  Status: $CONTAINER_STATUS"
    
    # Check if container has health check
    HEALTH_STATUS=$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$IMAGE_TAG" 2>/dev/null || echo "unknown")
    
    if [ "$HEALTH_STATUS" = "healthy" ]; then
        log_remote "  Health: HEALTHY ✓"
    elif [ "$HEALTH_STATUS" = "no-healthcheck" ]; then
        log_warn "  Health: No health check configured"
    else
        log_warn "  Health: $HEALTH_STATUS"
    fi
    
    # Show container uptime
    UPTIME=$(docker inspect --format='{{.State.StartedAt}}' "$IMAGE_TAG" 2>/dev/null | xargs -I {} date -d {} +"%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "unknown")
    log_remote "  Started: $UPTIME"
else
    log_warn "Container '$IMAGE_TAG' not found (might be using docker-compose)"
fi

# Check 5: Port Accessibility (Internal)
log_remote "CHECK 4: Port $APP_PORT accessibility"
if command -v nc >/dev/null 2>&1; then
    if timeout 5 nc -z 127.0.0.1 "$APP_PORT" 2>/dev/null; then
        log_remote "✓ Port $APP_PORT is open and listening"
    else
        log_error "✗ Port $APP_PORT is NOT accessible"
        exit 13
    fi
elif command -v curl >/dev/null 2>&1; then
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 5 "http://127.0.0.1:${APP_PORT}/" 2>/dev/null || echo "000")
    if [ "$HTTP_CODE" != "000" ]; then
        log_remote "✓ Port $APP_PORT is responding (HTTP $HTTP_CODE)"
    else
        log_error "✗ Port $APP_PORT not responding"
        exit 13
    fi
else
    log_warn "Neither nc nor curl available - skipping port check"
fi

# Check 6: Nginx Configuration
log_remote "CHECK 5: Nginx configuration"
if sudo nginx -t >/dev/null 2>&1; then
    log_remote "✓ Nginx configuration is valid"
else
    log_error "✗ Nginx configuration has errors"
    sudo nginx -t 2>&1 | head -10 || true
    exit 14
fi

# Check 7: Nginx Port 80
log_remote "CHECK 6: Nginx port 80"
if ss -tlnp 2>/dev/null | grep -q ':80 '; then
    log_remote "✓ Nginx listening on port 80"
elif netstat -tlnp 2>/dev/null | grep -q ':80 '; then
    log_remote "✓ Nginx listening on port 80"
else
    log_error "✗ Nothing listening on port 80"
    exit 15
fi

# Check 8: Recent Container Logs (for debugging)
log_remote "CHECK 7: Recent container logs (last 5 lines)"
if docker ps --format '{{.Names}}' | grep -q "^${IMAGE_TAG}$"; then
    docker logs --tail 5 "$IMAGE_TAG" 2>&1 | while IFS= read -r line; do
        log_remote "  LOG: $line"
    done
elif docker-compose ps -q 2>/dev/null | head -1 | xargs -I {} docker logs --tail 5 {} 2>&1 | while IFS= read -r line; do
    log_remote "  LOG: $line"
done 2>/dev/null || log_warn "Could not retrieve container logs"

log_remote "========== HEALTH CHECK COMPLETE =========="
HEALTH_EOF
)

log "Running remote health checks..."
if ! ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" bash -s "$APP_PORT" "$(basename "$REPO_DIR")" <<EOF
$REMOTE_HEALTH_CHECK
EOF
then
    log "WARNING: Some remote health checks failed (see above)"
else
    log "✅ All remote health checks passed"
fi


# Local check: try curl to server public IP
log "Testing remote endpoint from local machine..."

if ! command -v curl >/dev/null 2>&1; then
    log "⚠️  curl not available locally - skipping endpoint test"
    log "   Please manually test: http://${SERVER_IP}/"
else
    log "Sending HTTP request to http://${SERVER_IP}/ ..."
    
    HTTP_RESPONSE="$(curl -sS -o /dev/null -w '%{http_code}' \
      --connect-timeout 10 \
      --max-time 30 \
      "http://${SERVER_IP}/" 2>/dev/null || echo "000")"
    
    # More comprehensive status code checking
    if [ "$HTTP_RESPONSE" = "000" ]; then
        log "❌ ENDPOINT UNREACHABLE: Cannot connect to http://${SERVER_IP}/"
        log "   Possible causes:"
        log "   - Firewall blocking port 80"
        log "   - Nginx not running"
        log "   - Wrong SERVER_IP"
    elif [ "$HTTP_RESPONSE" -ge 200 ] && [ "$HTTP_RESPONSE" -lt 300 ]; then
        log "✅ ENDPOINT OK: http://${SERVER_IP}/ returned HTTP $HTTP_RESPONSE"
        
        # Try to get response time
        RESPONSE_TIME="$(curl -sS -o /dev/null -w '%{time_total}' \
          --connect-timeout 10 \
          --max-time 30 \
          "http://${SERVER_IP}/" 2>/dev/null || echo "N/A")"
        log "   Response time: ${RESPONSE_TIME}s"
    elif [ "$HTTP_RESPONSE" -ge 300 ] && [ "$HTTP_RESPONSE" -lt 400 ]; then
        log "✅ ENDPOINT OK: http://${SERVER_IP}/ returned HTTP $HTTP_RESPONSE (redirect)"
        
        # Follow redirect to see final destination
        FINAL_URL="$(curl -sS -o /dev/null -w '%{url_effective}' \
          -L \
          --connect-timeout 10 \
          --max-time 30 \
          "http://${SERVER_IP}/" 2>/dev/null || echo "unknown")"
        log "   Redirects to: $FINAL_URL"
    elif [ "$HTTP_RESPONSE" -ge 400 ] && [ "$HTTP_RESPONSE" -lt 500 ]; then
        log "⚠️  CLIENT ERROR: http://${SERVER_IP}/ returned HTTP $HTTP_RESPONSE"
        log "   App is running but returned client error"
        log "   Common codes: 401=auth required, 403=forbidden, 404=not found"
    elif [ "$HTTP_RESPONSE" -ge 500 ]; then
        log "❌ SERVER ERROR: http://${SERVER_IP}/ returned HTTP $HTTP_RESPONSE"
        log "   App is running but has internal errors"
        log "   Check container logs: ssh $SSH_USER@$SERVER_IP 'docker logs <container>'"
    else
        log "⚠️  UNKNOWN RESPONSE: HTTP $HTTP_RESPONSE"
    fi
    
    # Additional checks
    log "Running additional connectivity tests..."
    
    # Test if port 80 is reachable
    if command -v nc >/dev/null 2>&1; then
        if timeout 5 nc -zv "$SERVER_IP" 80 2>&1 | grep -q "succeeded"; then
            log "✅ Port 80 is reachable from local machine"
        else
            log "❌ Port 80 is NOT reachable from local machine"
            log "   Check firewall rules or security groups"
        fi
    fi
    
    # Test DNS resolution (if SERVER_IP is a domain)
    if ! echo "$SERVER_IP" | grep -Eq '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'; then
        log "Resolving domain: $SERVER_IP"
        if RESOLVED_IP=$(dig +short "$SERVER_IP" 2>/dev/null | head -1); then
            log "   Resolved to: $RESOLVED_IP"
        elif RESOLVED_IP=$(nslookup "$SERVER_IP" 2>/dev/null | grep "Address:" | tail -1 | awk '{print $2}'); then
            log "   Resolved to: $RESOLVED_IP"
        else
            log "⚠️  Could not resolve domain"
        fi
    fi
fi

echo ""
log "========================================="
log "DEPLOYMENT VALIDATION SUMMARY"
log "========================================="
log "Remote Server: $SSH_USER@$SERVER_IP"
log "Application Port: $APP_PORT"
log "Endpoint: http://${SERVER_IP}/"
log "========================================="


#############################################
# FINISH
#############################################
log "==== DEPLOYMENT COMPLETE ===="
log "Log file: $(realpath "$LOG_FILE")"
if [ ! "$CLEANUP" = true ]; then
    cleanup_and_exit 0
fi
pause_if_debug


#############################################
# SECTION G: CLEANUP MODE (optional)
#############################################
if [ "$CLEANUP" = true ]; then
  log "========================================="
  log "CLEANUP MODE ACTIVATED"
  log "========================================="
  log "WARNING: This will remove all deployed artifacts from the remote server!"
  log "  - Stop and remove Docker containers"
  log "  - Remove application directory: $REMOTE_APP_DIR"
  log "  - Remove Nginx configuration"
  echo ""
  
  read -rp "Are you SURE you want to proceed with cleanup? (type 'yes' to confirm): " CLEANUP_CONFIRM
  if [ "$CLEANUP_CONFIRM" != "yes" ]; then
    log "Cleanup aborted by user."
    cleanup_and_exit 0
  fi
  
  log "Proceeding with cleanup..."
  
  REMOTE_CLEANUP=$(cat <<'CLEANUP_EOF'
set -euo pipefail
RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
RESET="\033[0m"
log_remote() { printf "${GREEN}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
log_error() { printf "${RED}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }
log_warn() { printf "${YELLOW}%s${RESET}:\t%s\n" "$(date +%Y-%m-%d_%H:%M:%S)" "$*"; }

APP_DIR="$1"
REPO_NAME="$2"

log_remote "========== CLEANUP START =========="
log_remote "Target directory: $APP_DIR"

# Validation: Ensure APP_DIR is not empty or dangerous
if [ -z "$APP_DIR" ]; then
  log_error "ERROR: APP_DIR is empty, refusing to delete"
  exit 20
fi

# Ensure it's under home directory
if ! echo "$APP_DIR" | grep -q "^$HOME"; then
  log_error "ERROR: APP_DIR not under home directory, refusing to delete"
  log_error "  APP_DIR: $APP_DIR"
  log_error "  HOME: $HOME"
  exit 20
fi

# Ensure path has minimum depth (safety check)
DIR_DEPTH=$(echo "$APP_DIR" | tr -cd '/' | wc -c)
if [ "$DIR_DEPTH" -lt 2 ]; then
  log_error "ERROR: APP_DIR path suspiciously short, refusing to delete"
  log_error "  Depth: $DIR_DEPTH (minimum 2 required)"
  exit 20
fi

log_remote "✓ Safety checks passed"

# Step 1: Stop and remove Docker containers
log_remote "Step 1: Stopping Docker containers..."

if [ -d "$APP_DIR" ]; then
  cd "$APP_DIR" || exit 0
  
  # Check for docker-compose
  if [ -f docker-compose.yml ] || [ -f docker-compose.yaml ]; then
    log_remote "Found docker-compose file, stopping containers..."
    
    # Determine compose command
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
      COMPOSE_CMD="docker compose"
    elif command -v docker-compose >/dev/null 2>&1; then
      COMPOSE_CMD="docker-compose"
    else
      log_warn "No compose command found"
      COMPOSE_CMD=""
    fi
    
    if [ -n "$COMPOSE_CMD" ]; then
      # Show what will be removed
      log_remote "Containers to be removed:"
      $COMPOSE_CMD ps 2>/dev/null | tail -n +2 || true
      
      # Stop and remove (with volumes option)
      log_remote "Executing: $COMPOSE_CMD down -v --remove-orphans"
      if $COMPOSE_CMD down -v --remove-orphans 2>&1; then
        log_remote "✓ Docker compose cleanup successful"
      else
        log_warn "Docker compose cleanup had issues (may be already cleaned)"
      fi
    fi
  else
    # Standalone container cleanup
    IMAGE_TAG="deployed_${REPO_NAME}"
    log_remote "Checking for standalone container: $IMAGE_TAG"
    
    if docker ps -a --format '{{.Names}}' | grep -q "^${IMAGE_TAG}$"; then
      log_remote "Found container: $IMAGE_TAG"
      
      # Show container info
      docker ps -a --filter "name=${IMAGE_TAG}" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' || true
      
      # Stop container
      if docker stop "$IMAGE_TAG" 2>/dev/null; then
        log_remote "✓ Container stopped"
      else
        log_warn "Container was already stopped or not found"
      fi
      
      # Remove container
      if docker rm "$IMAGE_TAG" 2>/dev/null; then
        log_remote "✓ Container removed"
      else
        log_warn "Container removal failed or already removed"
      fi
      
      # Remove image
      log_remote "Removing Docker image: $IMAGE_TAG"
      if docker rmi "$IMAGE_TAG" 2>/dev/null; then
        log_remote "✓ Image removed"
      else
        log_warn "Image removal failed or not found"
      fi
    else
      log_remote "No container found with name: $IMAGE_TAG"
    fi
  fi
  
  cd - >/dev/null || true
else
  log_remote "Application directory not found: $APP_DIR"
fi

# Step 2: Remove application directory
log_remote "Step 2: Removing application directory..."
if [ -d "$APP_DIR" ]; then
  # Show directory size before deletion
  DIR_SIZE=$(du -sh "$APP_DIR" 2>/dev/null | cut -f1 || echo "unknown")
  log_remote "Directory size: $DIR_SIZE"
  
  # Count files
  FILE_COUNT=$(find "$APP_DIR" -type f 2>/dev/null | wc -l || echo "unknown")
  log_remote "Files to delete: $FILE_COUNT"
  
  # Delete directory
  if sudo rm -rf "$APP_DIR" 2>&1; then
    log_remote "✓ Directory removed: $APP_DIR"
  else
    log_error "Failed to remove directory"
    exit 21
  fi
else
  log_remote "Directory already removed or doesn't exist"
fi

# Step 3: Remove Nginx configuration
log_remote "Step 3: Removing Nginx configuration..."

NGINX_SITE="/etc/nginx/sites-available/deployed_app"
NGINX_LINK="/etc/nginx/sites-enabled/deployed_app"

# Backup before removing
if [ -f "$NGINX_SITE" ]; then
  BACKUP_FILE="${NGINX_SITE}.removed_$(date +%s)"
  log_remote "Backing up Nginx config to: $BACKUP_FILE"
  sudo cp "$NGINX_SITE" "$BACKUP_FILE" || true
fi

# Remove enabled link
if [ -L "$NGINX_LINK" ] || [ -f "$NGINX_LINK" ]; then
  if sudo rm -f "$NGINX_LINK"; then
    log_remote "✓ Removed: $NGINX_LINK"
  else
    log_warn "Failed to remove: $NGINX_LINK"
  fi
else
  log_remote "Not found: $NGINX_LINK"
fi

# Remove config file
if [ -f "$NGINX_SITE" ]; then
  if sudo rm -f "$NGINX_SITE"; then
    log_remote "✓ Removed: $NGINX_SITE"
  else
    log_warn "Failed to remove: $NGINX_SITE"
  fi
else
  log_remote "Not found: $NGINX_SITE"
fi

# Restore default Nginx site if it was removed earlier
if [ ! -f /etc/nginx/sites-enabled/default ] && [ -f /etc/nginx/sites-available/default ]; then
  log_remote "Restoring default Nginx site..."
  sudo ln -sf /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default || true
fi

# Step 4: Test and reload Nginx
log_remote "Step 4: Reloading Nginx..."
if sudo nginx -t 2>&1; then
  log_remote "✓ Nginx configuration valid"
  if sudo systemctl reload nginx; then
    log_remote "✓ Nginx reloaded successfully"
  else
    log_warn "Nginx reload failed"
  fi
else
  log_error "Nginx configuration test failed"
  sudo nginx -t 2>&1 || true
fi

# Step 5: Optional - Clean up unused Docker resources
log_remote "Step 5: Cleaning up unused Docker resources..."
log_remote "(Removing dangling images, stopped containers, unused networks)"

docker system prune -f 2>&1 | while IFS= read -r line; do
  log_remote "  $line"
done || true

# Final summary
log_remote "========== CLEANUP COMPLETE =========="
log_remote "✓ Containers stopped and removed"
log_remote "✓ Application directory removed"
log_remote "✓ Nginx configuration removed"
log_remote "✓ Docker resources cleaned up"
log_remote "======================================"
CLEANUP_EOF
)

  # Execute cleanup on remote server
  log "Executing cleanup on remote server..."
  if ! ssh "${SSH_OPTN[@]}" "$SSH_USER@$SERVER_IP" bash -s "$REMOTE_APP_DIR" "$(basename "$REPO_DIR")" <<EOF
$REMOTE_CLEANUP
EOF
  then
    log "❌ Cleanup encountered errors (see above for details)"
    cleanup_and_exit 22
  fi
  
  log ""
  log "========================================="
  log "✅ CLEANUP COMPLETED SUCCESSFULLY"
  log "========================================="
  log "The following have been removed from $SERVER_IP:"
  log "  • Docker containers"
  log "  • Application directory: $REMOTE_APP_DIR"
  log "  • Nginx configuration"
  log "  • Unused Docker resources"
  log ""
  log "Server is now in pre-deployment state."
  log "========================================="
  
  cleanup_and_exit 0
fi


