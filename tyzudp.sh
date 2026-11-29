#!/usr/bin/env bash
# (c) 2026 Thu Ya Zaw (TYZ VPN Advanced Version)
set -e

# =========================================================
# VPS အသစ်ပြောင်းတိုင်း ဒီ DOMAIN တစ်နေရာတည်းသာ ပြောင်းပါ
# =========================================================
DOMAIN="ufire1.symvpn.shop"

# PROTOCOL & PORTS
PROTOCOL="udp"
UDP_PORT=":36712"
ONLINE_WEB_PORT="8888"
OBFS="tyzudp"
PASSWORD="tyzudp"

# Script paths
EXECUTABLE_INSTALL_PATH="/usr/local/bin/hysteria"
SYSTEMD_SERVICES_DIR="/etc/systemd/system"
CONFIG_DIR="/etc/hysteria"
USER_DB="$CONFIG_DIR/udpusers.db"
REPO_URL="https://github.com/apernet/hysteria"
CONFIG_FILE="$CONFIG_DIR/config.json"
ONLINE_SCRIPT_PATH="/usr/local/bin/tyzudp_online_web.py"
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
    echo "Installing required packages (sqlite3, curl, jq, python3, conntrack, etc.)..."
    export DEBIAN_FRONTEND=noninteractive
    echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections 2>/dev/null || true
    echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | debconf-set-selections 2>/dev/null || true
    apt-get update -qq
    apt-get install -y -qq iptables-persistent sqlite3 curl jq bsdmainutils iproute2 openssl python3 conntrack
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

install_online_web_service() {
    cat << EOF > "$ONLINE_SCRIPT_PATH"
#!/usr/bin/env python3
import json
import re
import subprocess
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = "0.0.0.0"
PORT = $ONLINE_WEB_PORT
UDP_PORT_NUM = "${UDP_PORT#:}"
DOMAIN_NAME = "$DOMAIN"

def get_online_peers():
    peers = set()
    try:
        out = subprocess.check_output(["ss", "-unp"], stderr=subprocess.DEVNULL, text=True)
        for line in out.splitlines():
            if "hysteria" in line or f":{UDP_PORT_NUM}" in line:
                parts = line.split()
                if len(parts) >= 5:
                    peer = parts[4].strip()
                    if peer and not re.match(r"^(0\.0\.0\.0:\*|\[\*\]:\*|\*:0)$", peer):
                        peers.add(peer)
    except Exception:
        pass

    try:
        out = subprocess.check_output(["conntrack", "-L", "-p", "udp"], stderr=subprocess.DEVNULL, text=True)
        for line in out.splitlines():
            if f"dport={UDP_PORT_NUM}" in line or f"sport={UDP_PORT_NUM}" in line:
                m = re.search(r"src=([0-9a-fA-F\.:]+)\s+dst=([0-9a-fA-F\.:]+)\s+sport=(\d+)\s+dport=(\d+)", line)
                if m:
                    src_ip, dst_ip, sport, dport = m.groups()
                    if dport == UDP_PORT_NUM and not src_ip.startswith("127."):
                        peers.add(f"{src_ip}:{sport}")
                    elif sport == UDP_PORT_NUM and not dst_ip.startswith("127."):
                        peers.add(f"{dst_ip}:{dport}")
    except Exception:
        pass

    return sorted(peers)

def service_running():
    try:
        res = subprocess.run(
            ["systemctl", "is-active", "--quiet", "hysteria-server.service"],
            check=False,
        )
        return res.returncode == 0
    except Exception:
        return False

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?", 1)[0].rstrip("/")
        if path in ("", "/udpserver/online_app", "/server/online_app", "/online_app"):
            peers = get_online_peers()
            count = len(peers)
            payload = {
                "domain": DOMAIN_NAME,
                "udp_port": f":{UDP_PORT_NUM}",
                "service_running": service_running(),
                "online": count,
                "online_count": count,
                "count": count,
                "total": count,
                "users": peers,
                "online_peers": peers,
                "updated_at": datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC"),
            }
            body = json.dumps(payload, indent=2).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            body = b'{"error":"Not found. Use /udpserver/online_app"}'
            self.send_response(404)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def log_message(self, format, *args):
        return

if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    server.serve_forever()
EOF
    chmod +x "$ONLINE_SCRIPT_PATH"

    cat << EOF > "$SYSTEMD_SERVICES_DIR/tyzudp-online.service"
[Unit]
Description=TYZ-UDP Web Online Monitor Service
After=network.target hysteria-server.service

[Service]
User=root
Group=root
ExecStart=/usr/bin/python3 $ONLINE_SCRIPT_PATH
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable tyzudp-online.service
    systemctl restart tyzudp-online.service
}

perform_install_hysteria_systemd() {
    tpl_hysteria_server_service > "$SYSTEMD_SERVICES_DIR/hysteria-server.service"
    systemctl daemon-reload
}

perform_install_manager_script() {
    local _manager_script="/usr/local/bin/tyzudp_manager.sh"
    local _symlink_path="/usr/local/bin/tyzudp"

    cat << EOF > "$_manager_script"
#!/usr/bin/env bash
DB_PATH="/etc/hysteria/udpusers.db"
CONFIG_FILE="/etc/hysteria/config.json"
DOMAIN="$DOMAIN"
UDP_PORT="$UDP_PORT"
ONLINE_WEB_PORT="$ONLINE_WEB_PORT"
OBFS="$OBFS"

get_vps_ip() {
    local ip_addr
    ip_addr=\$(curl -4 -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || curl -4 -fsSL --max-time 3 https://ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print \$1}')
    echo "\${ip_addr:-Unknown}"
}

get_os_info() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        echo "\${PRETTY_NAME:-\$NAME \$VERSION_ID}"
    else
        uname -srm
    fi
}

get_cpu_cores() {
    nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null || echo "1"
}

get_ram_info() {
    free -h 2>/dev/null | awk '/^Mem:/ {print \$3 " / " \$2}' || echo "N/A"
}

regenerate_config_and_reload() {
    local today
    today=\$(date "+%Y-%m-%d")
    sqlite3 "\$DB_PATH" "DELETE FROM users WHERE expire_date IS NOT NULL AND expire_date < '\$today';" 2>/dev/null || true

    local entries=()
    while IFS= read -r line; do
        [[ -n "\$line" ]] && entries+=("\"\\\$line\"")
    done < <(sqlite3 "\$DB_PATH" "SELECT username || ':' || password FROM users;" 2>/dev/null || true)

    local IFS=","
    local auth_list="\${entries[*]}"

    if [[ -f "\$CONFIG_FILE" ]] && command -v jq >/dev/null 2>&1; then
        jq --argjson arr "[\$auth_list]" '.auth.config = \$arr' "\$CONFIG_FILE" > "\${CONFIG_FILE}.tmp" && mv "\${CONFIG_FILE}.tmp" "\$CONFIG_FILE"
    fi

    systemctl restart hysteria-server.service
}

show_online_monitor() {
    local port_num="\${UDP_PORT#:}"
    local vps_ip
    vps_ip=\$(get_vps_ip)
    echo "================================================================="
    echo "              TYZ-UDP LIVE ONLINE MONITOR (OPTION 4)             "
    echo "================================================================="
    if systemctl is-active --quiet hysteria-server.service; then
        echo -e "VPN Service  : \\e[32mONLINE / RUNNING\\e[0m"
    else
        echo -e "VPN Service  : \\e[31mOFFLINE / STOPPED\\e[0m"
    fi
    if systemctl is-active --quiet tyzudp-online.service; then
        echo -e "Web Monitor  : \\e[32mON (RUNNING)\\e[0m"
    else
        echo -e "Web Monitor  : \\e[31mOFF (STOPPED)\\e[0m"
    fi
    echo "UDP Port     : \$UDP_PORT | OBFS: \$OBFS"
    echo "Gen Link     : http://\${vps_ip}:\${ONLINE_WEB_PORT}/udpserver/online_app"
    echo "Domain Link  : http://\${DOMAIN}:\${ONLINE_WEB_PORT}/udpserver/online_app"
    echo "-----------------------------------------------------------------"

    local peers=""
    if command -v ss >/dev/null 2>&1; then
        peers=\$(ss -unp 2>/dev/null | grep -E "hysteria|:\${port_num}\\b" | awk '\$5 !~ /^(0\\.0\\.0\\.0:\\*|\\[\\*\\]:\\*|\\*:0|\$)/ {print \$5}' | sort -u)
    fi
    if command -v conntrack >/dev/null 2>&1; then
        local ct_peers
        ct_peers=\$(conntrack -L -p udp 2>/dev/null | grep -E "dport=\${port_num}\\b|sport=\${port_num}\\b" | awk '{
            src=""; dst=""; sport=""; dport="";
            for (i=1; i<=NF; i++) {
                if (\$i ~ /^src=/) src=substr(\$i,5);
                else if (\$i ~ /^dst=/) dst=substr(\$i,5);
                else if (\$i ~ /^sport=/) sport=substr(\$i,7);
                else if (\$i ~ /^dport=/) dport=substr(\$i,7);
            }
            if (dport == "\${port_num}" && src !~ /^127\\./) print src ":" sport;
            else if (sport == "\${port_num}" && dst !~ /^127\\./) print dst ":" dport;
        }' | sort -u)
        if [[ -n "\$ct_peers" ]]; then
            peers=\$(printf "%s\n%s\n" "\$peers" "\$ct_peers" | sed '/^\$/d' | sort -u)
        fi
    fi

    local online_count=0
    if [[ -n "\$peers" ]]; then
        online_count=\$(echo "\$peers" | wc -l)
    fi

    echo "Online Users / Peers : \$online_count"
    echo "-----------------------------------------------------------------"
    if [[ "\$online_count" -eq 0 ]]; then
        echo "No active VPN client connections right now."
    else
        printf "%-6s %-28s %-12s\\n" "NO." "CONNECTED CLIENT IP:PORT" "STATUS"
        echo "-----------------------------------------------------------------"
        local idx=1
        while IFS= read -r p; do
            [[ -n "\$p" ]] && printf "%-6s %-28s %-12s\\n" "\$idx" "\$p" "ONLINE"
            idx=\$((idx + 1))
        done <<< "\$peers"
    fi
    echo "================================================================="
}

VPS_IP_CACHE=\$(get_vps_ip)
OS_INFO_CACHE=\$(get_os_info)
CPU_CORES_CACHE=\$(get_cpu_cores)

while true; do
    clear
    RAM_NOW=\$(get_ram_info)
    WEB_STATUS="OFF"
    if systemctl is-active --quiet tyzudp-online.service; then
        WEB_STATUS="ON"
    fi
    echo "================================================================="
    echo "                TYZ-UDP ADVANCED MANAGER MENU                  "
    echo "================================================================="
    echo " OS / VPS   : \$OS_INFO_CACHE | CPU: \$CPU_CORES_CACHE Cores | RAM: \$RAM_NOW"
    echo " IP / Domain: \$VPS_IP_CACHE | \$DOMAIN"
    echo " UDP / OBFS : \$UDP_PORT | \$OBFS | Web(\$ONLINE_WEB_PORT): \$WEB_STATUS"
    echo "================================================================="
    echo " 1. Create New Account (User / Pass / Device / Days)"
    echo " 2. View All Accounts & Details"
    echo " 3. Delete Account"
    echo " 4. View Online Users & Toggle Gen Link (Port \$ONLINE_WEB_PORT)"
    echo " 5. Extend Account Expiry Date"
    echo " 6. Exit"
    echo "================================================================="
    read -p "Select option [1-6]: " choice

    case \$choice in
        1)
            echo "--- Create New Account ---"
            read -p "Enter Username: " new_user
            if [[ -z "\$new_user" ]]; then
                echo "Username cannot be empty!"
                read -p "Press Enter to continue..."
                continue
            fi
            read -p "Enter Password: " new_pass
            read -p "Enter Max Devices Limit (e.g., 1 or 2): " max_dev
            read -p "Enter Validity in Days (e.g., 30): " days

            if [[ -z "\$max_dev" ]]; then max_dev=1; fi
            if [[ -z "\$days" ]]; then days=30; fi

            exp_date=\$(date -d "+\$days days" "+%Y-%m-%d")

            sqlite3 "\$DB_PATH" "INSERT OR REPLACE INTO users (username, password, max_devices, expire_date) VALUES ('\$new_user', '\$new_pass', \$max_dev, '\$exp_date');"
            regenerate_config_and_reload
            echo "Account '\$new_user' created successfully! Expires on: \$exp_date (Limit: \$max_dev devices)"
            read -p "Press Enter to continue..."
            ;;
        2)
            echo "--- All Registered Accounts ---"
            printf "%-15s | %-15s | %-10s | %-15s\\n" "USERNAME" "PASSWORD" "MAX DEV" "EXPIRE DATE"
            echo "-----------------------------------------------------------------"
            sqlite3 "\$DB_PATH" "SELECT username || ' | ' || password || ' | ' || max_devices || ' | ' || expire_date FROM users;" | column -s '|' -t
            echo ""
            read -p "Press Enter to continue..."
            ;;
        3)
            echo "--- Delete Account ---"
            read -p "Enter Username to delete: " del_user
            if [[ -z "\$del_user" ]]; then
                echo "Username cannot be empty!"
            else
                sqlite3 "\$DB_PATH" "DELETE FROM users WHERE username='\$del_user';"
                regenerate_config_and_reload
                echo "Account '\$del_user' has been deleted."
            fi
            read -p "Press Enter to continue..."
            ;;
        4)
            show_online_monitor
            echo ""
            read -p "Toggle Online Web Service (ON/OFF)? (y/N): " tog
            if [[ "\$tog" =~ ^[Yy]\$ ]]; then
                if systemctl is-active --quiet tyzudp-online.service; then
                    systemctl stop tyzudp-online.service && systemctl disable tyzudp-online.service
                    echo "Online Web Service turned OFF."
                else
                    systemctl enable tyzudp-online.service && systemctl start tyzudp-online.service
                    echo "Online Web Service turned ON."
                    echo "Gen Link: http://\${VPS_IP_CACHE}:\${ONLINE_WEB_PORT}/udpserver/online_app"
                fi
                read -p "Press Enter to continue..."
            fi
            ;;
        5)
            echo "--- Extend Account Expiry Date ---"
            read -p "Enter Username: " ext_user
            read -p "Enter Extra Days to Add (e.g., 30): " add_days

            current_exp=\$(sqlite3 "\$DB_PATH" "SELECT expire_date FROM users WHERE username='\$ext_user';")
            if [[ -z "\$current_exp" ]]; then
                echo "Account not found!"
            else
                new_exp=\$(date -d "\$current_exp + \$add_days days" "+%Y-%m-%d")
                sqlite3 "\$DB_PATH" "UPDATE users SET expire_date='\$new_exp' WHERE username='\$ext_user';"
                echo "Account '\$ext_user' extended successfully! New expiry date: \$new_exp"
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
        iptables -I INPUT -p tcp --dport "$ONLINE_WEB_PORT" -j ACCEPT 2>/dev/null || true
        iptables-save > /etc/iptables/rules.v4 || true
    fi

    systemctl enable hysteria-server.service
    systemctl restart hysteria-server.service
    install_online_web_service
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
    echo "Online Web URL: http://$DOMAIN:$ONLINE_WEB_PORT/udpserver/online_app"
    echo "Use 'tyzudp' command anytime to open your full control panel menu."
}

main "$@"
