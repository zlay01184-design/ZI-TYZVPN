cat << 'EOF' > /tmp/tyzudp_setup.sh
#!/usr/bin/env bash
set -e

if [[ "$EUID" -ne 0 ]]; then
  echo "Please run as root or sudo."
  exit 1
fi

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl sqlite3 openssl iptables-persistent iproute2 python3

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) H_ARCH="amd64" ;;
  aarch64|arm64) H_ARCH="arm64" ;;
  armv7l) H_ARCH="arm" ;;
  i386|i686) H_ARCH="386" ;;
  *) echo "Unsupported architecture: $ARCH"; exit 1 ;;
esac

DEFAULT_IP=$(curl -4 -s --connect-timeout 4 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')

echo ""
echo "========================================="
echo "        TYZ-UDP INSTALLER SETUP"
echo "========================================="
read -rp "Enter VPS IP (default: ${DEFAULT_IP}): " VPS_IP
VPS_IP="${VPS_IP:-$DEFAULT_IP}"

read -rp "Enter Host / Domain (default: ${VPS_IP}): " HOST_DOMAIN
HOST_DOMAIN="${HOST_DOMAIN:-$VPS_IP}"

read -rp "Enter OBFS string (default: tyzudp): " OBFS_VAL
OBFS_VAL="${OBFS_VAL:-tyzudp}"

UDP_PORT=":36712"
CONFIG_DIR="/etc/hysteria"
CONFIG_FILE="$CONFIG_DIR/config.json"
USER_DB="$CONFIG_DIR/udpusers.db"
BIN_PATH="/usr/local/bin/hysteria"
MANAGER_PATH="/usr/local/bin/tyzudp_manager.sh"
SYMLINK_PATH="/usr/local/bin/tyzudp"
WEB_SCRIPT="/usr/local/bin/tyzudp_web.py"

curl -fsSL "https://github.com/apernet/hysteria/releases/download/v1.3.5/hysteria-linux-${H_ARCH}" -o "$BIN_PATH"
chmod +x "$BIN_PATH"

mkdir -p "$CONFIG_DIR" /var/log/hysteria

sqlite3 "$USER_DB" << 'SQL'
CREATE TABLE IF NOT EXISTS users (
  username TEXT PRIMARY KEY,
  password TEXT NOT NULL,
  expiry_ts INTEGER NOT NULL,
  created_at TEXT NOT NULL
);
SQL

cat << ENVEOF > "$CONFIG_DIR/tyzudp.env"
VPS_IP="$VPS_IP"
HOST_DOMAIN="$HOST_DOMAIN"
OBFS_VAL="$OBFS_VAL"
UDP_PORT="$UDP_PORT"
ENVEOF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$CONFIG_DIR/hysteria.server.key" \
  -out "$CONFIG_DIR/hysteria.server.crt" \
  -days 3650 \
  -subj "/CN=${HOST_DOMAIN}" \
  -addext "subjectAltName=DNS:${HOST_DOMAIN},IP:${VPS_IP}" 2>/dev/null || \
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$CONFIG_DIR/hysteria.server.key" \
  -out "$CONFIG_DIR/hysteria.server.crt" \
  -days 3650 \
  -subj "/CN=${HOST_DOMAIN}"

cat << 'PYEOF' > "$WEB_SCRIPT"
#!/usr/bin/env python3
import http.server
import json
import sqlite3
import time
import urllib.parse

DB_PATH = "/etc/hysteria/udpusers.db"
ENV_PATH = "/etc/hysteria/tyzudp.env"

def get_env():
    data = {}
    try:
        with open(ENV_PATH) as f:
            for line in f:
                if "=" in line:
                    k, v = line.strip().split("=", 1)
                    data[k] = v.strip('"')
    except Exception:
        pass
    return data

def get_stats():
    now = int(time.time())
    conn = sqlite3.connect(DB_PATH)
    cur = conn.cursor()
    cur.execute("SELECT username, password, expiry_ts, created_at FROM users ORDER BY username ASC")
    rows = cur.fetchall()
    conn.close()

    users = []
    active_count = 0
    expired_count = 0
    for u, p, exp, created in rows:
        is_active = exp > now
        if is_active:
            active_count += 1
        else:
            expired_count += 1
        rem_days = max(0, (exp - now) // 86400)
        exp_str = time.strftime("%Y-%m-%d %H:%M", time.localtime(exp))
        users.append({
            "username": u,
            "password": p,
            "status": "ACTIVE" if is_active else "EXPIRED",
            "remaining_days": rem_days,
            "expiry": exp_str,
            "created": created
        })

    return {
        "total_users": len(users),
        "active_users": active_count,
        "expired_users": expired_count,
        "users": users
    }

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        env = get_env()
        stats = get_stats()

        if parsed.path == "/api/stats":
            body = json.dumps(stats, indent=2).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        rows_html = ""
        for u in stats["users"]:
            badge = '<span style="color:#16a34a;font-weight:bold;">ACTIVE</span>' if u["status"] == "ACTIVE" else '<span style="color:#dc2626;font-weight:bold;">EXPIRED</span>'
            rows_html += f"""
            <tr>
              <td>{u['username']}</td>
              <td>{u['password']}</td>
              <td>{badge}</td>
              <td>{u['remaining_days']} days</td>
              <td>{u['expiry']}</td>
            </tr>
            """

        if not rows_html:
            rows_html = '<tr><td colspan="5" style="text-align:center;">No users found</td></tr>'

        html = f"""<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="5">
<title>TYZ-UDP Live Users</title>
<style>
  body {{ font-family: Arial, sans-serif; background: #0f172a; color: #f8fafc; margin: 0; padding: 20px; }}
  .box {{ max-width: 900px; margin: auto; background: #1e293b; padding: 20px; border-radius: 10px; }}
  h2 {{ margin-top: 0; color: #38bdf8; }}
  .cards {{ display: flex; gap: 12px; flex-wrap: wrap; margin-bottom: 20px; }}
  .card {{ flex: 1; min-width: 160px; background: #0f172a; padding: 15px; border-radius: 8px; border: 1px solid #334155; }}
  .num {{ font-size: 28px; font-weight: bold; color: #22c55e; }}
  table {{ width: 100%; border-collapse: collapse; background: #0f172a; }}
  th, td {{ padding: 10px; border: 1px solid #334155; text-align: left; font-size: 14px; }}
  th {{ background: #334155; }}
  .meta {{ color: #94a3b8; font-size: 13px; margin-bottom: 15px; }}
</style>
</head>
<body>
<div class="box">
  <h2>TYZ-UDP Live User Monitor</h2>
  <div class="meta">IP: {env.get('VPS_IP','')} | Host: {env.get('HOST_DOMAIN','')} | OBFS: {env.get('OBFS_VAL','')} | Auto-refresh: 5s</div>
  <div class="cards">
    <div class="card"><div>Total Users</div><div class="num">{stats['total_users']}</div></div>
    <div class="card"><div>Active Users</div><div class="num">{stats['active_users']}</div></div>
    <div class="card"><div>Expired Users</div><div class="num" style="color:#f87171;">{stats['expired_users']}</div></div>
  </div>
  <table>
    <thead>
      <tr><th>Username</th><th>Password</th><th>Status</th><th>Left</th><th>Expiry</th></tr>
    </thead>
    <tbody>{rows_html}</tbody>
  </table>
</div>
</body>
</html>"""
        body = html.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        return

if __name__ == "__main__":
    server = http.server.ThreadingHTTPServer(("0.0.0.0", 8899), Handler)
    server.serve_forever()
PYEOF
chmod +x "$WEB_SCRIPT"

cat << 'MGR' > "$MANAGER_PATH"
#!/usr/bin/env bash
DB_PATH="/etc/hysteria/udpusers.db"
CONFIG_FILE="/etc/hysteria/config.json"
ENV_FILE="/etc/hysteria/tyzudp.env"

source "$ENV_FILE" 2>/dev/null || true
VPS_IP="${VPS_IP:-127.0.0.1}"
HOST_DOMAIN="${HOST_DOMAIN:-$VPS_IP}"
OBFS_VAL="${OBFS_VAL:-tyzudp}"
UDP_PORT="${UDP_PORT:-:36712}"

sync_active_users_and_restart() {
  local now auth_list
  now=$(date +%s)
  auth_list=$(sqlite3 "$DB_PATH" "SELECT username || ':' || password FROM users WHERE expiry_ts > $now ORDER BY username ASC;" | paste -sd, -)

  cat << JSONCFG > "$CONFIG_FILE"
{
  "server": "${HOST_DOMAIN}",
  "listen": "${UDP_PORT}",
  "protocol": "udp",
  "cert": "/etc/hysteria/hysteria.server.crt",
  "key": "/etc/hysteria/hysteria.server.key",
  "up": "100 Mbps",
  "up_mbps": 100,
  "down": "100 Mbps",
  "down_mbps": 100,
  "disable_udp": false,
  "insecure": true,
  "obfs": "${OBFS_VAL}",
  "auth": {
    "mode": "passwords",
    "config": [
      "${auth_list}"
    ]
  }
}
JSONCFG
  systemctl restart hysteria-server.service
}

create_account() {
  read -rp "Username: " u
  read -rp "Password: " p
  read -rp "Days (e.g. 30): " days
  if [[ -z "$u" || -z "$p" || ! "$days" =~ ^[0-9]+$ || "$days" -le 0 ]]; then
    echo "Invalid input!"
    sleep 1
    return
  fi
  local now exp created
  now=$(date +%s)
  exp=$((now + days * 86400))
  created=$(date "+%Y-%m-%d %H:%M")
  sqlite3 "$DB_PATH" "INSERT OR REPLACE INTO users (username, password, expiry_ts, created_at) VALUES ('$u', '$p', $exp, '$created');"
  sync_active_users_and_restart
  echo "Account '$u' created for $days days."
  sleep 1
}

view_accounts() {
  local now
  now=$(date +%s)
  echo "================ ACCOUNTS ================"
  sqlite3 -header -column "$DB_PATH" "
    SELECT
      username,
      password,
      CASE WHEN expiry_ts > $now THEN 'ACTIVE' ELSE 'EXPIRED' END AS status,
      CASE WHEN expiry_ts > $now THEN ((expiry_ts - $now) / 86400) ELSE 0 END AS days_left,
      datetime(expiry_ts, 'unixepoch', 'localtime') AS expiry_date
    FROM users
    ORDER BY username ASC;
  "
  echo "=========================================="
  read -rp "Press Enter to continue..."
}

renew_account() {
  read -rp "Username to renew: " u
  read -rp "Add days (e.g. 30): " days
  if [[ -z "$u" || ! "$days" =~ ^[0-9]+$ || "$days" -le 0 ]]; then
    echo "Invalid input!"
    sleep 1
    return
  fi
  local cur_exp now base_ts new_exp
  now=$(date +%s)
  cur_exp=$(sqlite3 "$DB_PATH" "SELECT expiry_ts FROM users WHERE username='$u';" 2>/dev/null || true)
  if [[ -z "$cur_exp" ]]; then
    echo "User '$u' not found!"
    sleep 1
    return
  fi
  if [[ "$cur_exp" -gt "$now" ]]; then
    base_ts="$cur_exp"
  else
    base_ts="$now"
  fi
  new_exp=$((base_ts + days * 86400))
  sqlite3 "$DB_PATH" "UPDATE users SET expiry_ts=$new_exp WHERE username='$u';"
  sync_active_users_and_restart
  echo "Renewed '$u' by +$days days."
  sleep 1
}

delete_account() {
  read -rp "Username to delete: " u
  if [[ -z "$u" ]]; then
    echo "Username required!"
    sleep 1
    return
  fi
  sqlite3 "$DB_PATH" "DELETE FROM users WHERE username='$u';"
  sync_active_users_and_restart
  echo "Deleted '$u'."
  sleep 1
}

show_live_link() {
  local now total active expired
  now=$(date +%s)
  total=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM users;")
  active=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM users WHERE expiry_ts > $now;")
  expired=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM users WHERE expiry_ts <= $now;")
  echo ""
  echo "================ LIVE STATS LINK ================"
  echo "Total Users   : $total"
  echo "Active Users  : $active"
  echo "Expired Users : $expired"
  echo "Web Link      : http://${VPS_IP}:8899/"
  echo "JSON API Link : http://${VPS_IP}:8899/api/stats"
  echo "================================================"
  read -rp "Press Enter to continue..."
}

while true; do
  clear
  echo "=============================="
  echo "        TYZ-UDP MENU"
  echo "=============================="
  echo "1. Create Account (Add + Days)"
  echo "2. View Accounts"
  echo "3. Renew Account (+Days)"
  echo "4. Delete Account"
  echo "5. Live User Count Link"
  echo "6. Service Status"
  echo "0. Exit"
  echo "=============================="
  read -rp "Select an option: " opt
  case "$opt" in
    1) create_account ;;
    2) view_accounts ;;
    3) renew_account ;;
    4) delete_account ;;
    5) show_live_link ;;
    6) systemctl status hysteria-server.service --no-pager; read -rp "Press Enter..." ;;
    0) exit 0 ;;
    *) echo "Invalid option"; sleep 1 ;;
  esac
done
MGR
chmod +x "$MANAGER_PATH"
ln -sf "$MANAGER_PATH" "$SYMLINK_PATH"

cat << 'SVC' > /etc/systemd/system/hysteria-server.service
[Unit]
Description=TYZ-UDP Service
After=network.target

[Service]
User=root
Group=root
WorkingDirectory=/etc/hysteria
ExecStart=/usr/local/bin/hysteria server --config /etc/hysteria/config.json
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
SVC

cat << 'WSVC' > /etc/systemd/system/tyzudp-web.service
[Unit]
Description=TYZ-UDP Live User Count Web Server
After=network.target

[Service]
User=root
ExecStart=/usr/bin/python3 /usr/local/bin/tyzudp_web.py
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
WSVC

IFACE=$(ip -4 route ls | awk '/default/ {print $5; exit}')
if [[ -n "$IFACE" ]]; then
  iptables -t nat -C PREROUTING -i "$IFACE" -p udp --dport 10000:65000 -j DNAT --to-destination "$UDP_PORT" 2>/dev/null || \
  iptables -t nat -A PREROUTING -i "$IFACE" -p udp --dport 10000:65000 -j DNAT --to-destination "$UDP_PORT"
  mkdir -p /etc/iptables
  iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
fi

cat << JSONINIT > "$CONFIG_FILE"
{
  "server": "${HOST_DOMAIN}",
  "listen": "${UDP_PORT}",
  "protocol": "udp",
  "cert": "/etc/hysteria/hysteria.server.crt",
  "key": "/etc/hysteria/hysteria.server.key",
  "up": "100 Mbps",
  "up_mbps": 100,
  "down": "100 Mbps",
  "down_mbps": 100,
  "disable_udp": false,
  "insecure": true,
  "obfs": "${OBFS_VAL}",
  "auth": {
    "mode": "passwords",
    "config": []
  }
}
JSONINIT

systemctl daemon-reload
systemctl enable hysteria-server.service tyzudp-web.service
systemctl restart hysteria-server.service tyzudp-web.service
rm -f /tmp/tyzudp_setup.sh

echo ""
echo "Installation completed!"
echo "Type 'tyzudp' to open the menu."
echo "Live user link: http://${VPS_IP}:8899/"
EOF
bash /tmp/tyzudp_setup.sh
