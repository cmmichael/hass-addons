#!/bin/bash
set -e

echo "========================================"
echo "  Playwright Browser Add-on Starting"
echo "========================================"

# Read and validate configuration
CDP_PORT=$(jq -r '.cdp_port // 9222' /data/options.json)
INTERNAL_PORT=9223

if [[ ! "$CDP_PORT" =~ ^[0-9]+$ ]] || [ "$CDP_PORT" -lt 1 ] || [ "$CDP_PORT" -gt 65535 ]; then
    echo "[ERROR] Invalid cdp_port: ${CDP_PORT} (must be an integer in 1..65535)"
    exit 1
fi
if [ "$CDP_PORT" -eq "$INTERNAL_PORT" ]; then
    echo "[ERROR] cdp_port cannot equal internal Chromium port ${INTERNAL_PORT}"
    exit 1
fi

echo "[INFO] CDP port: ${CDP_PORT}"

# Find Chromium executable (Playwright installs it in /ms-playwright/)
CHROMIUM_PATH=$(find /ms-playwright -name "chrome" -type f 2>/dev/null | head -1)

if [ -z "$CHROMIUM_PATH" ]; then
    # Fallback to system chromium
    CHROMIUM_PATH=$(command -v chromium-browser 2>/dev/null || command -v chromium 2>/dev/null || command -v google-chrome 2>/dev/null || echo "")
fi

if [ -z "$CHROMIUM_PATH" ]; then
    echo "[ERROR] Chromium not found!"
    exit 1
fi

echo "[INFO] Using Chromium: ${CHROMIUM_PATH}"

# Create user data directory (owned by unprivileged pwuser when available)
USER_DATA_DIR="/tmp/chromium-data"
mkdir -p "$USER_DATA_DIR"
chmod 700 "$USER_DATA_DIR"

CHROME_USER=""
if id -u pwuser >/dev/null 2>&1; then
    CHROME_USER="pwuser"
    chown pwuser:pwuser "$USER_DATA_DIR"
fi

# Get container hostname and IPs for Host allowlist and response rewriting
CONTAINER_HOSTNAME=$(hostname)
echo "[INFO] Container hostname: ${CONTAINER_HOSTNAME}"

ALLOWED_HOSTS="localhost 127.0.0.1"
if [[ "$CONTAINER_HOSTNAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    ALLOWED_HOSTS="${ALLOWED_HOSTS} ${CONTAINER_HOSTNAME} ${CONTAINER_HOSTNAME}.local.hass.io"
fi
for ip in $(hostname -i 2>/dev/null || true); do
    if [[ "$ip" =~ ^[0-9.]+$ ]] || [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]]; then
        ALLOWED_HOSTS="${ALLOWED_HOSTS} ${ip}"
    fi
done

# Create nginx config to proxy CDP with Host allowlist and Origin rejection
cat > /tmp/nginx.conf << EOF
worker_processes 1;
error_log /dev/stderr warn;
pid /tmp/nginx.pid;

events {
    worker_connections 1024;
}

http {
    # Do not log CDP target UUIDs or /json/new?<url> query strings
    access_log off;

    # WebSocket support
    map \$http_upgrade \$connection_upgrade {
        default upgrade;
        '' close;
    }

    # Reject unexpected Host headers (DNS-rebinding defense)
    server {
        listen ${CDP_PORT} default_server;
        server_name _;
        return 403;
    }

    server {
        listen ${CDP_PORT};
        server_name ${ALLOWED_HOSTS};

        location / {
            # Reject cross-origin browser requests (CSWSH defense); non-browser
            # CDP clients such as Playwright / @playwright/mcp omit Origin.
            if (\$http_origin != "") {
                return 403;
            }

            proxy_pass http://127.0.0.1:${INTERNAL_PORT};
            proxy_http_version 1.1;

            # Rewrite Host header to localhost for internal Chrome CDP check
            proxy_set_header Host localhost;

            # Rewrite response body: replace localhost URLs with container hostname
            # This fixes Chrome returning ws://localhost/... which doesn't work across containers
            sub_filter_types application/json text/plain;
            sub_filter_once off;
            sub_filter 'ws://localhost/' 'ws://${CONTAINER_HOSTNAME}:${CDP_PORT}/';
            sub_filter 'ws://127.0.0.1:${INTERNAL_PORT}/' 'ws://${CONTAINER_HOSTNAME}:${CDP_PORT}/';

            # WebSocket support
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;

            # Timeouts for long-running connections
            proxy_read_timeout 86400s;
            proxy_send_timeout 86400s;
        }
    }
}
EOF

echo "[INFO] Starting Chromium on 127.0.0.1:${INTERNAL_PORT} (user: ${CHROME_USER:-root})..."
echo "[INFO] CDP endpoint: http://${CONTAINER_HOSTNAME}:${CDP_PORT}"
echo "[INFO] (dbus errors below are harmless - no system bus in container)"

CHROME_ARGS=(
    --headless
    --disable-gpu
    --no-sandbox
    --disable-setuid-sandbox
    --disable-dev-shm-usage
    --disable-software-rasterizer
    --remote-debugging-address=127.0.0.1
    --remote-debugging-port="${INTERNAL_PORT}"
    --user-data-dir="$USER_DATA_DIR"
    --disable-background-networking
    --disable-default-apps
    --disable-extensions
    --disable-sync
    --disable-translate
    "--disable-features=TranslateUI,BlinkGenPropertyTrees"
    --metrics-recording-only
    --mute-audio
    --no-first-run
    --safebrowsing-disable-auto-update
    --disable-breakpad
    --disable-component-update
    --disable-domain-reliability
    --disable-features=AudioServiceOutOfProcess
    --disable-print-preview
    --disable-speech-api
    --no-pings
    --disable-notifications
    --disable-permissions-api
    --disable-background-mode
    --disable-client-side-phishing-detection
    --disable-hang-monitor
    --disable-popup-blocking
    --disable-prompt-on-repost
    --password-store=basic
    --use-mock-keychain
)

# Start Chromium in background on loopback, dropping root privileges and HA tokens
if [ -n "$CHROME_USER" ]; then
    setpriv --reuid="$CHROME_USER" --regid="$CHROME_USER" --init-groups \
        env -u SUPERVISOR_TOKEN -u HASSIO_TOKEN HOME="/home/${CHROME_USER}" \
        "$CHROMIUM_PATH" "${CHROME_ARGS[@]}" &
else
    env -u SUPERVISOR_TOKEN -u HASSIO_TOKEN \
        "$CHROMIUM_PATH" "${CHROME_ARGS[@]}" &
fi

CHROME_PID=$!

# Wait for Chrome to start
echo "[INFO] Waiting for Chromium to start..."
for _ in {1..30}; do
    if curl -sf "http://127.0.0.1:${INTERNAL_PORT}/json/version" > /dev/null 2>&1; then
        echo "[INFO] Chromium is ready!"
        break
    fi
    sleep 1
done

# Start nginx reverse proxy
echo "[INFO] Starting nginx reverse proxy on 0.0.0.0:${CDP_PORT} -> 127.0.0.1:${INTERNAL_PORT}"
nginx -g 'daemon off;' -c /tmp/nginx.conf &
NGINX_PID=$!

echo "[INFO] CDP endpoint ready at http://${CONTAINER_HOSTNAME}:${CDP_PORT}"

# Give nginx a moment to start
sleep 2

# Monitor both processes
while true; do
    if ! kill -0 "$CHROME_PID" 2>/dev/null; then
        echo "[ERROR] Chrome process exited!"
        kill "$NGINX_PID" 2>/dev/null || true
        exit 1
    fi
    if ! kill -0 "$NGINX_PID" 2>/dev/null; then
        echo "[ERROR] nginx process exited!"
        kill "$CHROME_PID" 2>/dev/null || true
        exit 1
    fi
    sleep 5
done
