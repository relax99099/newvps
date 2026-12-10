#!/bin/bash
#
# Marzban One-Click v2 — Install / Restore / Fix / Backup-cron, all in one run.
#   [1] Fresh install   — Marzban + SSL + template + .env + Xray 26.10.21 + backup cron
#   [2] Restore backup  — install (if needed) + restore backup file + auto-fix + backup cron
#   [3] Fix only        — repair an existing panel (xray exec bit, compose mount,
#                         cert key mismatch, backup cron) and verify it is healthy
#
# Fixes baked in from real incidents:
#   - Restored xray-new loses its execute bit -> container crash-loops with
#     "Permission denied: '/usr/local/bin/xray'". We always chmod +x it.
#   - Trojan dies after cert renewal when xray_config points at privkey.pem
#     but renewal updated key.pem (or the reverse). We sync the two files.
#   - The nightly backup cron lives in root's crontab, which is NOT inside a
#     Marzban backup — a restore silently loses it. We always re-add it.
#   - Bundled Xray 24.12.31 breaks VLESS Reality — we install Xray 26.10.21
#     at /var/lib/marzban/xray-new and mount it into the container, so official
#     `marzban backup` archives carry the binary too.

XRAY_VERSION="26.10.21"
MARZBAN_DATA="/var/lib/marzban"
MARZBAN_HOME="/opt/marzban"
BACKUP_CRON="0 0 * * * marzban backup"
CHANGED=0

GREEN='\e[1;32m'
RED='\e[1;31m'
YELLOW='\e[1;33m'
PLAIN='\e[0m'

info() { echo -e "${YELLOW}$1${PLAIN}"; }
ok()   { echo -e "${GREEN}$1${PLAIN}"; }
err()  { echo -e "${RED}$1${PLAIN}"; }

clear
echo "------------------------------------------------------------"
echo -e "\e[1;36m"
cat << "EOF"
███████╗███╗   ███╗████████╗
╚══███╔╝████╗ ████║╚══██╔══╝
  ███╔╝ ██╔████╔██╗   ██║
 ███╔╝  ██║╚██╔╝██║   ██║
███████╗██║ ╚═╝ ██║   ██║
╚══════╝╚═╝     ╚═╝   ╚═╝
EOF
echo -e "\e[0m"
echo "            Marzban One Line Setup v2"
echo "------------------------------------------------------------"

if [[ $EUID -ne 0 ]]; then
    err "Error: Root access ဖြင့် run ပေးပါ။ (sudo -i)"
    exit 1
fi

echo "📦 Checking necessary packages..."
apt update -qq && apt install -y -qq curl socat wget sed psmisc unzip cron > /dev/null 2>&1
systemctl enable --now cron > /dev/null 2>&1 || service cron start > /dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# Shared steps
# ---------------------------------------------------------------------------

install_marzban_if_missing() {
    if [[ ! -f "$MARZBAN_HOME/docker-compose.yml" ]]; then
        info "🚀 Installing Marzban..."
        bash -c "$(curl -sL https://github.com/Gozargah/Marzban-scripts/raw/master/marzban.sh)" @ install
        CHANGED=1
    else
        echo "✅ Marzban already installed."
    fi
}

install_xray_new() {
    # Xray 26.10.21 at /var/lib/marzban/xray-new (backup-self-contained location)
    local current=""
    if [[ -x "$MARZBAN_DATA/xray-new" ]]; then
        current=$("$MARZBAN_DATA/xray-new" version 2>/dev/null | head -1 | awk '{print $2}')
    fi
    if [[ "$current" != "$XRAY_VERSION" ]]; then
        info "⬇️ Installing Xray $XRAY_VERSION..."
        curl -sL -o /tmp/xray.zip "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/Xray-linux-64.zip"
        unzip -o /tmp/xray.zip xray -d /tmp/xray-new-bin > /dev/null 2>&1
        if [[ -f /tmp/xray-new-bin/xray ]]; then
            cp -f /tmp/xray-new-bin/xray "$MARZBAN_DATA/xray-new"
            CHANGED=1
        else
            err "⚠️ Xray download failed — bundled Xray will be used (Reality may break)."
        fi
        rm -rf /tmp/xray.zip /tmp/xray-new-bin
    fi
    [[ -f "$MARZBAN_DATA/xray-new" ]] && chmod +x "$MARZBAN_DATA/xray-new"

    # Mount it over the container's bundled xray
    local compose="$MARZBAN_HOME/docker-compose.yml"
    if [[ -f "$compose" ]] && ! grep -q "xray-new" "$compose"; then
        info "🔧 Adding xray-new mount to docker-compose.yml..."
        cp -f "$compose" "$compose.bak-oneclick"
        sed -i '\|/var/lib/marzban:/var/lib/marzban|a\      - /var/lib/marzban/xray-new:/usr/local/bin/xray' "$compose"
        grep -q "xray-new" "$compose" && CHANGED=1 || err "⚠️ Could not add xray mount — check $compose manually."
    fi
}

fix_cert_keys() {
    # Keep key.pem and privkey.pem identical in every cert dir, so a renewal
    # that updates one name can never break the inbound pointing at the other.
    local d
    for d in "$MARZBAN_DATA"/certs/*/; do
        [[ -d "$d" ]] || continue
        if [[ -f "$d/key.pem" && ! -f "$d/privkey.pem" ]]; then
            cp -f "$d/key.pem" "$d/privkey.pem"; CHANGED=1
        elif [[ -f "$d/privkey.pem" && ! -f "$d/key.pem" ]]; then
            cp -f "$d/privkey.pem" "$d/key.pem"; CHANGED=1
        elif [[ -f "$d/key.pem" && -f "$d/privkey.pem" ]] && ! cmp -s "$d/key.pem" "$d/privkey.pem"; then
            # Both exist but differ: the newer file wins (renewal updates in place)
            if [[ "$d/key.pem" -nt "$d/privkey.pem" ]]; then
                cp -f "$d/key.pem" "$d/privkey.pem"
            else
                cp -f "$d/privkey.pem" "$d/key.pem"
            fi
            CHANGED=1
        fi
    done
}

fix_all() {
    info "🛠 Fixing known problems..."
    # 1) xray-new execute bit (THE restore crash-loop cause)
    if [[ -f "$MARZBAN_DATA/xray-new" && ! -x "$MARZBAN_DATA/xray-new" ]]; then
        chmod +x "$MARZBAN_DATA/xray-new"
        echo "  ✔ xray-new execute permission restored"
        CHANGED=1
    fi
    # 2) xray-new presence + compose mount
    install_xray_new
    # 3) cert key name mismatch (Trojan killer)
    fix_cert_keys
}

ensure_backup_cron() {
    if crontab -l 2>/dev/null | grep -q "marzban backup"; then
        echo "✅ Backup cron already set."
    else
        ( crontab -l 2>/dev/null; echo "$BACKUP_CRON" ) | crontab -
        ok "✅ Backup cron added: $BACKUP_CRON"
    fi
}

restart_panel() {
    # NOTE: `marzban restart` ends by following the container logs forever
    # (docker compose logs -f). Run it under timeout — the restart itself
    # finishes in the first seconds; timeout just cuts the log tail.
    timeout 30 marzban restart < /dev/null > /dev/null 2>&1 || true
}

restart_and_verify() {
    if [[ $CHANGED -eq 1 ]]; then
        info "🔄 Restarting Marzban..."
        restart_panel
    fi
    info "🔍 Verifying panel health..."
    local i state
    for i in $(seq 1 30); do
        state=$(docker inspect -f '{{.State.Status}}' marzban-marzban-1 2>/dev/null)
        if [[ "$state" == "running" ]] && ss -tln 2>/dev/null | grep -q ':8000 '; then
            ok "✅ Marzban is UP — panel port 8000 listening."
            break
        fi
        sleep 3
    done
    if [[ "$state" != "running" ]]; then
        err "❌ Marzban container is not healthy (state: ${state:-unknown}). Last log lines:"
        docker logs --tail 20 marzban-marzban-1 2>&1 | tail -20
        return 1
    fi
    local ports users=""
    ports=$(ss -tln 2>/dev/null | grep -oE ':(4427|443|2096|1080|8443|2083|2053) ' | tr -d ': ' | sort -u | tr '\n' ' ')
    [[ -n "$ports" ]] && echo "  Inbound ports listening: $ports"
    if [[ -f "$MARZBAN_DATA/db.sqlite3" ]] && command -v python3 > /dev/null; then
        users=$(python3 -c "import sqlite3; print(sqlite3.connect('$MARZBAN_DATA/db.sqlite3').execute('SELECT count(*) FROM users').fetchone()[0])" 2>/dev/null)
        [[ -n "$users" ]] && echo "  Users in database: $users"
    fi
    return 0
}

update_env() {
    local key=$1 value=$2 env_file="$MARZBAN_HOME/.env"
    if grep -iqE "^#?\s*$key\s*=" "$env_file"; then
        sed -i "s|^#*\s*$key\s*=.*|$key = \"$value\"|gI" "$env_file"
    else
        echo "$key = \"$value\"" >> "$env_file"
    fi
}

# ---------------------------------------------------------------------------
# [1] Fresh install
# ---------------------------------------------------------------------------
fresh_install() {
    read -p "Enter Domain Name (e.g., mar.example.com): " DOMAIN
    while [[ -z "$DOMAIN" ]]; do
        err "Domain Name မဖြစ်မနေ ထည့်ပေးရပါမည်!"
        read -p "Enter Domain Name (e.g., mar.example.com): " DOMAIN
    done
    read -p "Enter Email for SSL (Press Enter for default): " EMAIL
    [[ -z "$EMAIL" ]] && EMAIL="admin@${DOMAIN}"
    read -p "Enter Telegram Bot Token: " BOT_TOKEN
    read -p "Enter Telegram Admin ID: " ADMIN_ID
    read -p "Enter Subscription Title: " SUB_TITLE
    read -p "Create Admin Username: " ADMIN_USER
    read -s -p "Create Admin Password: " ADMIN_PASS
    echo -e "\n--------------------------------------------------"

    install_marzban_if_missing

    info "🔐 Generating SSL Certificates..."
    curl -sL https://raw.githubusercontent.com/zinmyothan25/Marzban-Setup/refs/heads/main/essl.sh -o /tmp/essl.sh
    chmod +x /tmp/essl.sh
    bash /tmp/essl.sh "$DOMAIN" "$EMAIL"
    rm -f /tmp/essl.sh

    info "🎨 Setting up Custom Template..."
    mkdir -p "$MARZBAN_DATA/templates/subscription/"
    wget -N -P "$MARZBAN_DATA/templates/subscription/" https://raw.githubusercontent.com/zinmyothan25/template/main/index.html 2>/dev/null || true

    info "📝 Updating .env configuration..."
    update_env "UVICORN_HOST" "0.0.0.0"
    update_env "UVICORN_PORT" "8000"
    update_env "UVICORN_SSL_CERTFILE" "/var/lib/marzban/certs/$DOMAIN/fullchain.pem"
    update_env "UVICORN_SSL_KEYFILE" "/var/lib/marzban/certs/$DOMAIN/key.pem"
    update_env "TELEGRAM_API_TOKEN" "$BOT_TOKEN"
    update_env "TELEGRAM_ADMIN_ID" "$ADMIN_ID"
    update_env "SUB_PROFILE_TITLE" "$SUB_TITLE"
    update_env "XRAY_SUBSCRIPTION_URL_PREFIX" "https://$DOMAIN:8000"
    update_env "CUSTOM_TEMPLATES_DIRECTORY" "/var/lib/marzban/templates/"
    update_env "SUBSCRIPTION_PAGE_TEMPLATE" "subscription/index.html"
    sed -i "/^UNICORN_SSL_/d" "$MARZBAN_HOME/.env"
    CHANGED=1

    fix_all
    ensure_backup_cron
    restart_and_verify

    info "👤 Creating Admin User..."
    marzban cli admin create --username "$ADMIN_USER" --password "$ADMIN_PASS" --sudo || echo "Admin setup skipped (may already exist)."

    echo "--------------------------------------------------"
    ok "✅ Setup အောင်မြင်စွာ ပြီးဆုံးပါပြီ!"
    echo "🌐 Dashboard: https://$DOMAIN:8000/dashboard"
    echo "👤 Username: $ADMIN_USER"
    echo "--------------------------------------------------"
}

# ---------------------------------------------------------------------------
# [2] Restore from backup
# ---------------------------------------------------------------------------
restore_backup() {
    local default_file
    default_file=$(ls -t /root/backup_*.tar.gz /root/*.tar.gz /root/*.zip "$MARZBAN_HOME"/backup/*.tar.gz 2>/dev/null | head -1)
    if [[ -n "$default_file" ]]; then
        read -p "Backup file path [Enter = $default_file]: " BACKUP_FILE
        [[ -z "$BACKUP_FILE" ]] && BACKUP_FILE="$default_file"
    else
        read -p "Backup file path (upload it to the VPS first, e.g. /root/backup.tar.gz): " BACKUP_FILE
    fi
    if [[ ! -f "$BACKUP_FILE" ]]; then
        err "❌ Backup file မတွေ့ပါ: $BACKUP_FILE"
        exit 1
    fi
    echo "📦 Backup file: $BACKUP_FILE"

    install_marzban_if_missing

    info "⏸ Stopping Marzban..."
    marzban down > /dev/null 2>&1 || docker stop marzban-marzban-1 > /dev/null 2>&1 || true

    # Safety snapshot of whatever is currently in place
    if [[ -f "$MARZBAN_DATA/db.sqlite3" ]]; then
        local snap="/root/pre-restore-$(date +%Y%m%d%H%M%S)"
        mkdir -p "$snap"
        cp -a "$MARZBAN_DATA/db.sqlite3" "$snap/" 2>/dev/null
        cp -a "$MARZBAN_HOME/.env" "$snap/" 2>/dev/null
        echo "  Current data snapshotted to $snap"
    fi

    info "📂 Extracting backup..."
    local tmp="/tmp/marzban-restore"
    rm -rf "$tmp" && mkdir -p "$tmp"
    case "$BACKUP_FILE" in
        *.zip) unzip -o "$BACKUP_FILE" -d "$tmp" > /dev/null 2>&1 ;;
        *)     tar -xzf "$BACKUP_FILE" -C "$tmp" 2>/dev/null || tar -xf "$BACKUP_FILE" -C "$tmp" ;;
    esac

    # Official backups contain marzban_data/ (+ opt/marzban/). Loose backups
    # contain the /var/lib/marzban files directly. Handle both.
    local src=""
    if [[ -d "$tmp/marzban_data" ]]; then
        src="$tmp/marzban_data"
    elif [[ -f "$tmp/db.sqlite3" ]]; then
        src="$tmp"
    else
        err "❌ Backup layout နားမလည်ပါ — marzban_data/ or db.sqlite3 မတွေ့ပါ။"
        ls "$tmp" | head
        exit 1
    fi
    mkdir -p "$MARZBAN_DATA"
    cp -a "$src"/. "$MARZBAN_DATA"/
    if [[ -d "$tmp/opt/marzban" ]]; then
        cp -a "$tmp/opt/marzban/.env" "$MARZBAN_HOME/.env" 2>/dev/null
        cp -a "$tmp/opt/marzban/docker-compose.yml" "$MARZBAN_HOME/docker-compose.yml" 2>/dev/null
    fi
    [[ -f "$src/.env" && ! -d "$tmp/opt/marzban" ]] && cp -a "$src/.env" "$MARZBAN_HOME/.env" 2>/dev/null
    rm -rf "$tmp"
    CHANGED=1
    ok "✅ Backup data restored."

    fix_all
    ensure_backup_cron

    info "▶️ Starting Marzban..."
    timeout 30 marzban up < /dev/null > /dev/null 2>&1 || restart_panel
    CHANGED=0
    restart_and_verify

    local domain=""
    domain=$(grep -oP 'XRAY_SUBSCRIPTION_URL_PREFIX\s*=\s*"https://\K[^":]+' "$MARZBAN_HOME/.env" 2>/dev/null | head -1)
    echo "--------------------------------------------------"
    ok "✅ Restore အောင်မြင်စွာ ပြီးဆုံးပါပြီ!"
    [[ -n "$domain" ]] && echo "🌐 Dashboard: https://$domain:8000/dashboard"
    echo "--------------------------------------------------"
}

# ---------------------------------------------------------------------------
# [3] Fix only
# ---------------------------------------------------------------------------
fix_only() {
    if [[ ! -f "$MARZBAN_HOME/docker-compose.yml" ]]; then
        err "❌ Marzban မတွေ့ပါ — အရင်ဆုံး [1] or [2] ကို run ပါ။"
        exit 1
    fi
    fix_all
    ensure_backup_cron
    restart_and_verify
    echo "--------------------------------------------------"
    ok "✅ Fix ပြီးဆုံးပါပြီ!"
    echo "--------------------------------------------------"
}

# ---------------------------------------------------------------------------
# Menu
# ---------------------------------------------------------------------------
echo "ဘာလုပ်ချင်ပါသလဲ?"
echo "  [1] Fresh install (အသစ် တင်မယ်)"
echo "  [2] Restore from backup file (backup ပြန်ထည့်မယ်)"
echo "  [3] Fix only (ပြဿနာပဲ ပြင်မယ်)"
read -p "Choose [1/2/3] (default 1): " MODE
case "$MODE" in
    2) restore_backup ;;
    3) fix_only ;;
    *) fresh_install ;;
esac
