#!/usr/bin/env bash
set -euo pipefail
trap 'rc=$?; echo "::error::DEPLOY FAILED at line ${LINENO}: ${BASH_COMMAND} (exit ${rc})"; exit $rc' ERR

APP_DIR="/var/www/ai-crm-backend"
BACKEND_DOMAIN="crm-api.positivemoments.store"
REPO_URL="${REPO_URL:?REPO_URL is required}"
BRANCH="${BRANCH:-main}"

echo "=== 1. Server check ==="
echo "WHOAMI: $(whoami) | UID: $(id -u) | HOST: $(hostname)"
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    echo "::error::VPS_USER '$(whoami)' is not root and sudo is not installed."
    exit 1
  fi
fi

for cmd in git curl nginx; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Installing missing package: $cmd"
    $SUDO apt-get update -y
    $SUDO apt-get install -y "$cmd"
  fi
done

NODE_MAJOR=0
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR=$(node -v | sed 's/v//' | cut -d. -f1)
fi
if [ "$NODE_MAJOR" -lt 18 ]; then
  echo "Installing Node.js 20 LTS..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | $SUDO bash -
  $SUDO apt-get install -y nodejs
fi
echo "Node: $(node -v) | npm: $(npm -v)"

if ! command -v pm2 >/dev/null 2>&1; then
  echo "Installing PM2 globally..."
  $SUDO npm install -g pm2
fi
echo "PM2: $(pm2 -v)"

echo "=== 2. Syncing repository in ${APP_DIR} ==="
$SUDO mkdir -p "$APP_DIR"
$SUDO chown -R "$(id -u):$(id -g)" "$APP_DIR"
git config --global --add safe.directory "$APP_DIR" || true

# Preserve .env and .deploy-port if they exist
if [ -f "${APP_DIR}/Backend/.env" ]; then
  cp "${APP_DIR}/Backend/.env" /tmp/ai-crm-backend.env.bak
fi
if [ -f "${APP_DIR}/.deploy-port" ]; then
  cp "${APP_DIR}/.deploy-port" /tmp/ai-crm-backend.port.bak
fi

# Clean re-clone or hard reset
if [ -d "${APP_DIR}/.git" ]; then
  cd "$APP_DIR"
  echo "Fetching origin/${BRANCH}..."
  git remote set-url origin "$REPO_URL"
  git fetch origin "$BRANCH"
  git reset --hard "origin/${BRANCH}"
else
  echo "Cloning ${REPO_URL} (branch ${BRANCH})..."
  rm -rf "$APP_DIR"
  git clone --depth 1 --branch "$BRANCH" "$REPO_URL" "$APP_DIR"
fi

# Restore preserved files
if [ -f /tmp/ai-crm-backend.env.bak ]; then
  mv /tmp/ai-crm-backend.env.bak "${APP_DIR}/Backend/.env"
fi
if [ -f /tmp/ai-crm-backend.port.bak ]; then
  mv /tmp/ai-crm-backend.port.bak "${APP_DIR}/.deploy-port"
fi

echo "=== 3. Picking isolated free port ==="
PORT_FILE="${APP_DIR}/.deploy-port"
BACKEND_PORT=""
if [ -f "$PORT_FILE" ]; then
  # shellcheck disable=SC1090
  source "$PORT_FILE"
fi
if [ -z "${BACKEND_PORT:-}" ]; then
  for p in $(seq 5010 5090); do
    if ! ss -tlnH | awk '{print $4}' | grep -Eq "(:|\\])${p}\$"; then
      BACKEND_PORT="$p"
      break
    fi
  done
fi
echo "BACKEND_PORT=${BACKEND_PORT}" > "$PORT_FILE"
echo "Using isolated backend port: ${BACKEND_PORT}"

echo "=== 4. Building & starting Backend (ai-crm-backend) ==="
cd "${APP_DIR}/Backend"
if [ ! -f .env ]; then
  JWT_GEN=$(openssl rand -hex 32)
  cat > .env <<EOF
PORT=${BACKEND_PORT}
NODE_ENV=production
JWT_SECRET=${JWT_GEN}
REDIS_HOST=127.0.0.1
REDIS_PORT=6379
EOF
  echo "Created Backend/.env with random JWT_SECRET (sandbox mode until DATABASE_URL is added)."
else
  if grep -q '^PORT=' .env; then
    sed -i "s/^PORT=.*/PORT=${BACKEND_PORT}/" .env
  else
    echo "PORT=${BACKEND_PORT}" >> .env
  fi
  echo "Kept existing Backend/.env (updated PORT=${BACKEND_PORT})."
fi

# Safely upsert optional SMTP env vars from GitHub Secrets (never logs values)
upsert_env() {
  local key=$1
  local val=$2
  if [ -n "$val" ]; then
    local tmpfile
    tmpfile=$(mktemp)
    grep -v "^${key}=" .env > "$tmpfile" || true
    printf '%s=%s\n' "$key" "$val" >> "$tmpfile"
    mv "$tmpfile" .env
    echo "Updated ${key} in Backend/.env"
  fi
}
upsert_env "SMTP_HOST" "${SMTP_HOST:-}"
upsert_env "SMTP_PORT" "${SMTP_PORT:-}"
upsert_env "SMTP_USER" "${SMTP_USER:-}"
upsert_env "SMTP_PASS" "${SMTP_PASS:-}"
upsert_env "SMTP_ENCRYPTION" "${SMTP_ENCRYPTION:-}"
upsert_env "SMTP_FROM" "${SMTP_FROM:-}"

echo "-> npm install..."
npm install --no-audit --no-fund
echo "-> prisma generate..."
npx prisma generate
echo "-> tsc build..."
npm run build
ls -la dist/index.js

if grep -qE '^DATABASE_URL=.+' .env; then
  echo "-> DATABASE_URL found; running prisma db push..."
  npx prisma db push --skip-generate || echo "::warning::prisma db push failed; falling back to sandbox mode if DB is unreachable."
else
  echo "-> No DATABASE_URL in .env; running in sandbox fallback mode."
fi

echo "-> Starting PM2 process ai-crm-backend..."
if pm2 describe ai-crm-backend >/dev/null 2>&1; then
  pm2 delete ai-crm-backend || true
fi
pm2 start dist/index.js --name ai-crm-backend --cwd "${APP_DIR}/Backend" --update-env
pm2 save || true

echo "-> Waiting 4s for Backend health check..."
sleep 4
CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${BACKEND_PORT}/" || echo "000")
echo "Local Backend health check (127.0.0.1:${BACKEND_PORT}): HTTP ${CODE}"
if [ "$CODE" != "200" ]; then
  echo "--- PM2 logs ---"
  pm2 logs ai-crm-backend --lines 40 --nostream || true
  echo "--- Direct node test ---"
  timeout 5 node dist/index.js || true
  exit 1
fi

echo "=== 5. Configuring Nginx for ${BACKEND_DOMAIN} ==="
NGINX_AVAIL="/etc/nginx/sites-available/ai-crm-backend"
NGINX_ENABLED="/etc/nginx/sites-enabled/ai-crm-backend"

if [ -f "$NGINX_AVAIL" ] && grep -q "ssl_certificate" "$NGINX_AVAIL"; then
  echo "Preserving existing SSL Nginx config and updating proxy port to ${BACKEND_PORT}..."
  $SUDO sed -i -E "s|http://127\.0\.0\.1:50[0-9]{2}|http://127.0.0.1:${BACKEND_PORT}|g" "$NGINX_AVAIL"
else
  $SUDO tee "$NGINX_AVAIL" >/dev/null <<EOF
server {
    listen 80;
    server_name ${BACKEND_DOMAIN};

    client_max_body_size 15M;

    location / {
        proxy_pass http://127.0.0.1:${BACKEND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
        proxy_buffering off;
        proxy_read_timeout 300s;
    }
}
EOF
fi

$SUDO ln -sf "$NGINX_AVAIL" "$NGINX_ENABLED"
$SUDO nginx -t
$SUDO systemctl reload nginx

echo "=== 6. SSL via Certbot for ${BACKEND_DOMAIN} ==="
SERVER_IP=$(curl -4fsS https://api.ipify.org || hostname -I | awk '{print $1}')
if ! command -v certbot >/dev/null 2>&1; then
  $SUDO apt-get update -y
  $SUDO apt-get install -y certbot python3-certbot-nginx || echo "::warning::Could not install certbot automatically."
fi

DNS_IPS=$(getent ahostsv4 "$BACKEND_DOMAIN" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')
echo "DNS ${BACKEND_DOMAIN} -> ${DNS_IPS:-NONE} | VPS IP -> ${SERVER_IP}"

if command -v certbot >/dev/null 2>&1 && echo "$DNS_IPS" | grep -qw "$SERVER_IP"; then
  if [ ! -d "/etc/letsencrypt/live/${BACKEND_DOMAIN}" ]; then
    echo "Issuing SSL certificate for ${BACKEND_DOMAIN}..."
    $SUDO certbot --nginx -d "$BACKEND_DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --redirect || echo "::warning::Certbot failed for ${BACKEND_DOMAIN}."
  else
    echo "SSL certificate already exists for ${BACKEND_DOMAIN}."
  fi
else
  echo "::warning::DNS for ${BACKEND_DOMAIN} does not resolve to ${SERVER_IP} on this server yet."
fi

echo "=== Backend deploy finished ==="
pm2 status
