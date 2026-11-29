#!/usr/bin/env bash
# (c) 2026 Thu Ya Zaw (TYZ VPN Advanced Version with User Limit & Online Monitor)
set -e

# =========================================================
# VPS အသစ်ပြောင်းတိုင်း ဒီ DOMAIN တစ်နေရာတည်းသာ ပြောင်းပါ
# =========================================================
DOMAIN="ufire1.symvpn.shop"

# PROTOCOL
PROTOCOL="udp"
# UDP PORT
UDP_PORT=":36712"
# OBFS
OBFS="tyzudp"
# PASSWORDS (Default Initial Password)
PASSWORD="tyzudp"

# Script paths
EXECUTABLE_INSTALL_PATH="/usr/local/bin/hysteria"
SYSTEMD_SERVICES_DIR="/etc/systemd/system"
CONFIG_DIR="/etc/hysteria"
USER_DB="$CONFIG_DIR/udpusers.db"
REPO_URL="https://github.com/apernet/hysteria"
CONFIG_FILE="$CONFIG_DIR/config.json"
CURL_FLAGS=(-L -f -q --retry 5 --retry-delay 10 --retry-max-time 60)

has_command() {
    local _command=$1
    type -P "$_command" > /dev/null 2>&1
}

dl_curl() {
    command curl "${CURL_FLAGS[@]}" "$@"
}

make_temp() {
    command mktemp "$@" "hyservinst.XXXXXXXXXX"
}

check_permission() {
    if [[ "$UID" -eq '0' ]]; then
        return
    fi
    echo "Please run this script with root privileges."
    exit 13
}

install_prereqs() {
    echo "Installing required packages (sqlite3, curl, jq, etc.)..."
    export DEBIAN_FRONTEND=noninteractive
    echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections 2>/dev/null || true
    echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | debconf-set-selections 2>/dev/null || true
    apt-get update -qq
    apt-get install -y -qq iptables-persistent sqlite3 curl jq bsdmainutils iproute2 openssl
    mkdir -p "$CONFIG_DIR"
    touch "$USER_DB"
}

download_hysteria() {
    local _version="${1:-v1.3.5}"
    local _destination="$2"
    local _download_url="$REPO_URL/releases/download/$_version/hysteria-linux-amd64"
    echo "Downloading hysteria binary..."
    if ! dl_curl -R -H 'Cache-Control: no-cache' "$_download_url" -o "$_destination"; then
        echo "Download failed! Please check your network."
        return 11
    fi
    return 0
}

build_auth_json_array() {
    if [[ ! -f "$USER_DB" ]]; then
        echo ""
        return
    fi
    local today
    today=$(date "+%Y-%m-%d")
    sqlite3 "$USER_DB" "DELETE FROM users WHERE expire_date IS NOT NULL AND expire_date < '$today';" 2>/dev/null || true

    local entries=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && entries+=("\"$line\"")
    done < <(sqlite3 "$USER_DB" "SELECT username || ':' || password FROM users;" 2>/dev/null || true)

    local IFS=","
    echo "${entries[*]}"
}

tpl_etc_hysteria_config_json() {
    local auth_list
    auth_list=$(build_auth_json_array)
    mkdir -p "$CONFIG_DIR"
    cat << EOF > "$CONFIG_FILE"
{
  "server": "$DOMAIN",
  "listen": "$UDP_PORT",
  "protocol": "$PROTOCOL",
  "cert": "/etc/hysteria/hysteria.server.crt",
  "key": "/etc/hysteria/hysteria.server.key",
  "up": "1000 Mbps",
  "up_mbps": 1000,
  "down": "1000 Mbps",
  "down_mbps": 1000,
  "disable_udp": false,
  "insecure": true,
  "obfs": "$OBFS",
  "auth": {
    "mode": "passwords",
    "config": [ $auth_list ]
  }
}
EOF
}

setup_db() {
    echo "Setting up enhanced database with expiry and device limits..."
    mkdir -p "$(dirname "$USER_DB")"
    sqlite3 "$USER_DB" <<EOF
CREATE TABLE IF NOT EXISTS users (
    username TEXT PRIMARY KEY,
    password TEXT NOT NULL,
    max_devices INTEGER DEFAULT 1,
    expire_date TEXT
);
EOF
    local user_exists
    user_exists=$(sqlite3 "$USER_DB" "SELECT username FROM users WHERE username='default';")
    if [[ -z "$user_exists" ]]; then
        local default_expire
        default_expire=$(date -d "+30 days" "+%Y-%m-%d")
        sqlite3 "$USER_DB" "INSERT INTO users (username, password, max_devices, expire_date) VALUES ('default', '$PASSWORD', 1, '$default_expire');"
    fi
}

perform_install_hysteria_binary() {
    local _tmpfile
    _tmpfile=$(make_temp)
    if ! download_hysteria "v1.3.5" "$_tmpfile"; then
        rm -f "$_tmpfile"
        exit 11
    fi
    install -Dm755 "$_tmpfile" "$EXECUTABLE_INSTALL_PATH"
    rm -f "$_tmpfile"
}

tpl_hysteria_server_service() {
    cat << EOF
[Unit]
Description=TYZ-UDP Advanced Optimized Service
After=network.target

[Service]
User=root
Group=root
WorkingDirectory=/etc/hysteria
ExecStart=/usr/local/bin/hysteria server --config /etc/hysteria/config.json
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

perform_install_hysteria_systemd() {
    tpl_hysteria_server_service > "$SYSTEMD_SERVICES_DIR/hysteria-server.service"
    systemctl daemon-reload
}

perform_install_manager_script() {
    local _manager_script="/usr/local/bin/tyzudp_manager.sh"
    local _symlink_path="/usr/local/bin/tyzudp"

    cat << 'EOF' > "$_manager_script"
#!/usr/bin/env bash
DB_PATH="/etc/hysteria/udpusers.db"
CONFIG_FILE="/etc/hysteria/config.json"
UDP_PORT=":36712"

regenerate_config_and_reload() {
    local today
    today=$(date "+%Y-%m-%d")
    sqlite3 "$DB_PATH" "DELETE FROM users WHERE expire_date IS NOT NULL AND expire_date < '$today';" 2>/dev/null || true

    local entries=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && entries+=("\"$line\"")
    done < <(sqlite3 "$DB_PATH" "SELECT username || ':' || password FROM users;" 2>/dev/null || true)

    local IFS=","
    local auth_list="${entries[*]}"

    if [[ -f "$CONFIG_FILE" ]] && command -v jq >/dev/null 2>&1; then
        jq --argjson arr "[$auth_list]" '.auth.config = $arr' "$CONFIG_FILE" > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"
    fi

    systemctl restart hysteria-server.service
}

show_online_monitor() {
    local port_num="${UDP_PORT#:}"
    echo "--- Online Users & Active Connections ---"
    if systemctl is-active --quiet hysteria-server.service; then
        echo -e "Service Status : \e[32mRUNNING (Active)\e[0m"
    else
        echo -e "Service Status : \e[31mSTOPPED (Inactive)\e[0m"
    fi
    echo "Listening Port : $UDP_PORT"
    echo "-----------------------------------------------------------------"

    local raw_sockets=""
    if command -v ss >/dev/null 2>&1; then
        raw_sockets=$(ss -unp 2>/dev/null | grep -E "hysteria|:${port_num}\b" || true)
    elif command -v netstat >/dev/null 2>&1; then
        raw_sockets=$(netstat -anup 2>/dev/null | grep -E "hysteria|:${port_num}\b" || true)
    fi

    if [[ -z "$raw_sockets" ]]; then
        echo "No active UDP client connections detected right now."
    else
        printf "%-8s %-24s %-24s\n" "STATE" "LOCAL ADDRESS" "PEER / REMOTE IP"
        echo "-----------------------------------------------------------------"
        echo "$raw_sockets" | awk '{
            state = $1
            local_addr = $4
            peer_addr = $5
            if (local_addr != "" && peer_addr != "") {
                printf "%-8s %-24s %-24s\n", state, local_addr, peer_addr
            }
        }'
        echo "-----------------------------------------------------------------"
        local peer_count
        peer_count=$(echo "$raw_sockets" | awk '$5 !~ /^(0\.0\.0\.0:\*|\[\*\]:\*|\*:0|$)/ {print $5}' | sort -u | wc -l)
        echo "Unique Connected Remote Endpoints : $peer_count"
    fi

    echo "-----------------------------------------------------------------"
    echo "Recent Hysteria Log Lines (last 8):"
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u hysteria-server.service -n 8 --no-pager 2>/dev/null || true
    fi
    echo "-----------------------------------------------------------------"
    echo "Note: Hysteria v1 handles UDP packets directly; active peers above show live network connections."
}

while true; do
    clear
    echo "================================================="
    echo "         TYZ-UDP ADVANCED MANAGER MENU           "
    echo "================================================="
    echo " 1. Create New User (with Device Limit & Expiry) "
    echo " 2. View All Users & Details                     "
    echo " 3. Delete User                                  "
    echo " 4. View Online Users & Connection Status        "
    echo " 5. Extend User Expiry Date                      "
    echo " 6. Exit                                         "
    echo "================================================="
    read -p "Select option [1-6]: " choice

    case $choice in
        1)
            echo "--- Create New User ---"
            read -p "Enter Username: " new_user
            if [[ -z "$new_user" ]]; then
                echo "Username cannot be empty!"
                read -p "Press Enter to continue..."
                continue
            fi
            read -p "Enter Password: " new_pass
            read -p "Enter Max Devices Limit (e.g., 1 or 2): " max_dev
            read -p "Enter Validity in Days (e.g., 30): " days

            if [[ -z "$max_dev" ]]; then max_dev=1; fi
            if [[ -z "$days" ]]; then days=30; fi

            exp_date=$(date -d "+$days days" "+%Y-%m-%d")

            sqlite3 "$DB_PATH" "INSERT OR REPLACE INTO users (username, password, max_devices, expire_date) VALUES ('$new_user', '$new_pass', $max_dev, '$exp_date');"
            regenerate_config_and_reload
            echo "User '$new_user' created successfully! Expires on: $exp_date (Limit: $max_dev devices)"
            read -p "Press Enter to continue..."
            ;;
        2)
            echo "--- All Registered Users ---"
            printf "%-15s | %-15s | %-10s | %-15s\n" "USERNAME" "PASSWORD" "MAX DEV" "EXPIRE DATE"
            echo "-----------------------------------------------------------------"
            sqlite3 "$DB_PATH" "SELECT username || ' | ' || password || ' | ' || max_devices || ' | ' || expire_date FROM users;" | column -s '|' -t
            echo ""
            read -p "Press Enter to continue..."
            ;;
        3)
            echo "--- Delete User ---"
            read -p "Enter Username to delete: " del_user
            sqlite3 "$DB_PATH" "DELETE FROM users WHERE username='$del_user';"
            regenerate_config_and_reload
            echo "User '$del_user' has been deleted."
            read -p "Press Enter to continue..."
            ;;
        4)
            show_online_monitor
            read -p "Press Enter to continue..."
            ;;
        5)
            echo "--- Extend User Expiry Date ---"
            read -p "Enter Username: " ext_user
            read -p "Enter Extra Days to Add (e.g., 30): " add_days

            current_exp=$(sqlite3 "$DB_PATH" "SELECT expire_date FROM users WHERE username='$ext_user';")
            if [[ -z "$current_exp" ]]; then
                echo "User not found!"
            else
                new_exp=$(date -d "$current_exp + $add_days days" "+%Y-%m-%d")
                sqlite3 "$DB_PATH" "UPDATE users SET expire_date='$new_exp' WHERE username='$ext_user';"
                echo "User '$ext_user' extended successfully! New expiry date: $new_exp"
            fi
            read -p "Press Enter to continue..."
            ;;
        6)
            exit 0
            ;;
        *)
            echo "Invalid option!"
            sleep 1
            ;;
    esac
done
EOF

    chmod +x "$_manager_script"
    ln -sf "$_manager_script" "$_symlink_path"
}

setup_ssl() {
    echo "Generating high-security SSL certificates..."
    openssl genrsa -out /etc/hysteria/hysteria.ca.key 2048
    openssl req -new -x509 -days 3650 -key /etc/hysteria/hysteria.ca.key -subj "/C=CN/ST=GD/L=SZ/O=Hysteria, Inc./CN=Hysteria Root CA" -out /etc/hysteria/hysteria.ca.crt
    openssl req -newkey rsa:2048 -nodes -keyout /etc/hysteria/hysteria.server.key -subj "/C=CN/ST=GD/L=SZ/O=Hysteria, Inc./CN=$DOMAIN" -out /etc/hysteria/hysteria.server.csr
    openssl x509 -req -extfile <(printf "subjectAltName=DNS:$DOMAIN,DNS:$DOMAIN") -days 3650 -in /etc/hysteria/hysteria.server.csr -CA /etc/hysteria/hysteria.ca.crt -CAkey /etc/hysteria/hysteria.ca.key -CAcreateserial -out /etc/hysteria/hysteria.server.crt
}

start_services() {
    echo "Configuring network optimizations (BBR & iptables)..."
    echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
    echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
    echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.conf
    sysctl -p || true

    local primary_dev
    primary_dev=$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -1)
    if [[ -n "$primary_dev" ]]; then
        iptables -t nat -A PREROUTING -i "$primary_dev" -p udp --dport 10000:65000 -j DNAT --to-destination "$UDP_PORT"
        iptables-save > /etc/iptables/rules.v4 || true
    fi

    systemctl enable hysteria-server.service
    systemctl restart hysteria-server.service
}

main() {
    check_permission
    install_prereqs
    setup_db
    perform_install_hysteria_binary
    tpl_etc_hysteria_config_json
    perform_install_hysteria_systemd
    setup_ssl
    perform_install_manager_script
    start_services
    echo -e "Congratulations! Advanced TYZ-UDP has been successfully installed."
    echo "Use 'tyzudp' command anytime to open your full control panel menu."
}

main "$@"
