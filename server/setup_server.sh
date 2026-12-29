#!/bin/bash
# Installs migration_api.py as a systemd service on Ubuntu 22.04/24.04.
# Run with: sudo bash setup_server.sh (from a folder holding migration_api.py and requirements.txt).
# Safe to re-run: that is how you update the code or replace the API token.
set -euo pipefail

SERVICE_NAME="mdmferry"
SERVICE_USER="mdmferry"
APP_DIR="/opt/mdmferry"
STATE_DIR="/var/lib/mdmferry"
ENV_FILE="/etc/mdmferry.env"
UNIT_FILE="/etc/systemd/system/mdmferry.service"
DEFAULT_PORT=80

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() {
	echo "Error: $*" >&2
	exit 1
}

# ask <variable name> <label> <saved value> <secret: yes|no>
ask() {
	local ask_var="$1" ask_label="$2" ask_saved="$3" ask_secret="$4" ask_prompt ask_value
	if [[ -n "$ask_saved" ]]; then
		ask_prompt="$ask_label (leave blank to keep the saved one): "
	else
		ask_prompt="$ask_label (leave blank to skip): "
	fi
	if [[ "$ask_secret" == yes ]]; then
		read -rsp "$ask_prompt" ask_value || true
		echo
	else
		read -rp "$ask_prompt" ask_value || true
	fi
	ask_value="${ask_value:-$ask_saved}"
	if [[ "$ask_value" == *"'"* ]]; then
		die "$ask_label can't contain a single quote (')"
	fi
	if [[ "$ask_value" =~ [[:cntrl:]] ]]; then
		die "$ask_label can't contain control characters or line breaks"
	fi
	printf -v "$ask_var" '%s' "$ask_value"
}

if [[ $EUID -ne 0 ]]; then
	die "run this as root: sudo bash setup_server.sh"
fi
command -v apt-get >/dev/null 2>&1 || die "apt-get not found; this script is for Ubuntu"
command -v systemctl >/dev/null 2>&1 || die "systemctl not found; this script needs systemd"
for file in migration_api.py requirements.txt; do
	[[ -f "$SCRIPT_DIR/$file" ]] || die "$file not found in $SCRIPT_DIR"
done

if grep -q '^API_KEY = ""' "$SCRIPT_DIR/migration_api.py"; then
	die "API_KEY is not set in migration_api.py; set it to the same value as in migrate.sh"
fi

# Read what a previous run saved
saved_api_token=""
saved_org_id=""
saved_graph_tenant_id=""
saved_graph_client_id=""
saved_graph_client_secret=""
saved_jamf_url=""
saved_jamf_client_id=""
saved_jamf_client_secret=""
saved_fleet_url=""
saved_fleet_api_token=""
saved_status_password=""
saved_port=""
saved_simplemdm_api_key=""
if [[ -f "$ENV_FILE" ]]; then
	while IFS= read -r line; do
		case "$line" in
			"ADDIGY_API_TOKEN='"*"'")
				saved_api_token="${line#ADDIGY_API_TOKEN=\'}"
				saved_api_token="${saved_api_token%\'}"
				;;
			"ADDIGY_ORG_ID='"*"'")
				saved_org_id="${line#ADDIGY_ORG_ID=\'}"
				saved_org_id="${saved_org_id%\'}"
				;;
			"GRAPH_TENANT_ID='"*"'")
				saved_graph_tenant_id="${line#GRAPH_TENANT_ID=\'}"
				saved_graph_tenant_id="${saved_graph_tenant_id%\'}"
				;;
			"GRAPH_CLIENT_ID='"*"'")
				saved_graph_client_id="${line#GRAPH_CLIENT_ID=\'}"
				saved_graph_client_id="${saved_graph_client_id%\'}"
				;;
			"GRAPH_CLIENT_SECRET='"*"'")
				saved_graph_client_secret="${line#GRAPH_CLIENT_SECRET=\'}"
				saved_graph_client_secret="${saved_graph_client_secret%\'}"
				;;
			"SIMPLEMDM_API_KEY='"*"'")
				saved_simplemdm_api_key="${line#SIMPLEMDM_API_KEY=\'}"
				saved_simplemdm_api_key="${saved_simplemdm_api_key%\'}"
				;;
			"JAMF_URL='"*"'")
				saved_jamf_url="${line#JAMF_URL=\'}"
				saved_jamf_url="${saved_jamf_url%\'}"
				;;
			"JAMF_CLIENT_ID='"*"'")
				saved_jamf_client_id="${line#JAMF_CLIENT_ID=\'}"
				saved_jamf_client_id="${saved_jamf_client_id%\'}"
				;;
			"JAMF_CLIENT_SECRET='"*"'")
				saved_jamf_client_secret="${line#JAMF_CLIENT_SECRET=\'}"
				saved_jamf_client_secret="${saved_jamf_client_secret%\'}"
				;;
			"FLEET_URL='"*"'")
				saved_fleet_url="${line#FLEET_URL=\'}"
				saved_fleet_url="${saved_fleet_url%\'}"
				;;
			"FLEET_API_TOKEN='"*"'")
				saved_fleet_api_token="${line#FLEET_API_TOKEN=\'}"
				saved_fleet_api_token="${saved_fleet_api_token%\'}"
				;;
			"STATUS_PASSWORD='"*"'")
				saved_status_password="${line#STATUS_PASSWORD=\'}"
				saved_status_password="${saved_status_password%\'}"
				;;
			PORT=*)
				saved_port="${line#PORT=}"
				;;
		esac
	done <"$ENV_FILE"
fi

if [[ -n "$saved_api_token" ]]; then
	read -rsp "Addigy API token (leave blank to keep the saved one): " api_token || true
else
	read -rsp "Addigy API token (leave blank to skip Addigy): " api_token || true
fi
echo
api_token="${api_token:-$saved_api_token}"
if [[ "$api_token" == *"'"* ]]; then
	die "the API token can't contain a single quote (')"
fi
if [[ "$api_token" =~ [[:cntrl:]] ]]; then
	die "the API token can't contain control characters or line breaks"
fi

if [[ -n "$saved_org_id" ]]; then
	read -rp "Addigy organization ID (leave blank to keep the saved one): " org_id || true
else
	read -rp "Addigy organization ID: " org_id || true
fi
org_id="${org_id:-$saved_org_id}"
if [[ "$org_id" == *"'"* ]]; then
	die "the organization ID can't contain a single quote (')"
fi
if [[ "$org_id" =~ [[:cntrl:]] ]]; then
	die "the organization ID can't contain control characters or line breaks"
fi
addigy_configured=false
if [[ -n "$api_token$org_id" ]]; then
	[[ -n "$api_token" && -n "$org_id" ]] || die "the Addigy API token and organization ID must both be set, or both left blank"
	addigy_configured=true
fi

if [[ -n "$saved_graph_tenant_id" ]]; then
	read -rp "Intune (Graph) tenant ID (leave blank to keep the saved one): " graph_tenant_id || true
else
	read -rp "Intune (Graph) tenant ID (leave blank to skip Intune): " graph_tenant_id || true
fi
graph_tenant_id="${graph_tenant_id:-$saved_graph_tenant_id}"
if [[ "$graph_tenant_id" == *"'"* ]]; then
	die "the Graph tenant ID can't contain a single quote (')"
fi
if [[ "$graph_tenant_id" =~ [[:cntrl:]] ]]; then
	die "the Graph tenant ID can't contain control characters or line breaks"
fi

if [[ -n "$saved_graph_client_id" ]]; then
	read -rp "Intune (Graph) client ID (leave blank to keep the saved one): " graph_client_id || true
else
	read -rp "Intune (Graph) client ID: " graph_client_id || true
fi
graph_client_id="${graph_client_id:-$saved_graph_client_id}"
if [[ "$graph_client_id" == *"'"* ]]; then
	die "the Graph client ID can't contain a single quote (')"
fi
if [[ "$graph_client_id" =~ [[:cntrl:]] ]]; then
	die "the Graph client ID can't contain control characters or line breaks"
fi

if [[ -n "$saved_graph_client_secret" ]]; then
	read -rsp "Intune (Graph) client secret (leave blank to keep the saved one): " graph_client_secret || true
else
	read -rsp "Intune (Graph) client secret (leave blank to skip Intune): " graph_client_secret || true
fi
echo
graph_client_secret="${graph_client_secret:-$saved_graph_client_secret}"
if [[ "$graph_client_secret" == *"'"* ]]; then
	die "the Graph client secret can't contain a single quote (')"
fi
if [[ "$graph_client_secret" =~ [[:cntrl:]] ]]; then
	die "the Graph client secret can't contain control characters or line breaks"
fi
graph_configured=false
if [[ -n "$graph_tenant_id$graph_client_id$graph_client_secret" ]]; then
	[[ -n "$graph_tenant_id" && -n "$graph_client_id" && -n "$graph_client_secret" ]] || die "the Graph tenant ID, client ID and client secret must all be set, or all left blank"
	graph_configured=true
fi

ask simplemdm_api_key "SimpleMDM API key" "$saved_simplemdm_api_key" yes
ask jamf_url "Jamf Pro URL" "$saved_jamf_url" no
ask jamf_client_id "Jamf Pro client ID" "$saved_jamf_client_id" no
ask jamf_client_secret "Jamf Pro client secret" "$saved_jamf_client_secret" yes
ask fleet_url "Fleet URL" "$saved_fleet_url" no
ask fleet_api_token "Fleet API token" "$saved_fleet_api_token" yes

simplemdm_configured=false
if [[ -n "$simplemdm_api_key" ]]; then
	simplemdm_configured=true
fi
jamf_configured=false
if [[ -n "$jamf_url$jamf_client_id$jamf_client_secret" ]]; then
	[[ -n "$jamf_url" && -n "$jamf_client_id" && -n "$jamf_client_secret" ]] || die "the Jamf Pro URL, client ID and client secret must all be set, or all left blank"
	[[ "$jamf_url" == https://* ]] || die "the Jamf Pro URL must start with https://"
	jamf_configured=true
fi
fleet_configured=false
if [[ -n "$fleet_url$fleet_api_token" ]]; then
	[[ -n "$fleet_url" && -n "$fleet_api_token" ]] || die "the Fleet URL and API token must both be set, or both left blank"
	[[ "$fleet_url" == https://* ]] || die "the Fleet URL must start with https://"
	fleet_configured=true
fi

if [[ "$addigy_configured" != true && "$graph_configured" != true && "$simplemdm_configured" != true && "$jamf_configured" != true && "$fleet_configured" != true ]]; then
	die "enter at least one complete set: Addigy (API token and organization ID), Intune (tenant ID, client ID and client secret), SimpleMDM (API key), Jamf Pro (URL, client ID and client secret) or Fleet (URL and API token)"
fi

if [[ -n "$saved_status_password" ]]; then
	read -rsp "Status page password (leave blank to keep the saved one): " status_password || true
else
	read -rsp "Status page password (leave blank to turn the status page off): " status_password || true
fi
echo
status_password="${status_password:-$saved_status_password}"
if [[ "$status_password" == *"'"* ]]; then
	die "the status password can't contain a single quote (')"
fi
if [[ "$status_password" =~ [[:cntrl:]] ]]; then
	die "the status password can't contain control characters or line breaks"
fi

default_port="${saved_port:-$DEFAULT_PORT}"
read -rp "Port [$default_port]: " port || true
port="${port:-$default_port}"
if ! [[ "$port" =~ ^[0-9]+$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
	die "the port must be a number from 1 to 65535"
fi
port=$((10#$port))

echo "Installing packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq python3 python3-venv curl >/dev/null

if ! id "$SERVICE_USER" >/dev/null 2>&1; then
	echo "Creating the $SERVICE_USER user..."
	useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi

echo "Installing the code into $APP_DIR..."
install -d -o root -g root -m 755 "$APP_DIR"
# migration_api.py holds API_KEY, so only root and the service can read it
install -o root -g "$(id -gn "$SERVICE_USER")" -m 640 "$SCRIPT_DIR/migration_api.py" "$APP_DIR/migration_api.py"
install -o root -g root -m 644 "$SCRIPT_DIR/requirements.txt" "$APP_DIR/requirements.txt"
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet --disable-pip-version-check -r "$APP_DIR/requirements.txt"

# The service's working directory: TinyDB writes db.json here and /retire reads retire_serials.txt
install -d -o "$SERVICE_USER" -g "$(id -gn "$SERVICE_USER")" -m 755 "$STATE_DIR"
if [[ -f "$SCRIPT_DIR/retire_serials.txt" ]]; then
	install -o root -g "$(id -gn "$SERVICE_USER")" -m 640 "$SCRIPT_DIR/retire_serials.txt" "$STATE_DIR/retire_serials.txt"
elif [[ ( "$graph_configured" == true || "$simplemdm_configured" == true || "$jamf_configured" == true || "$fleet_configured" == true ) && ! -f "$STATE_DIR/retire_serials.txt" ]]; then
	echo "Note: there is no retire_serials.txt beside this script, so /retire refuses every Mac until $STATE_DIR/retire_serials.txt exists."
fi

# mktemp creates the file as 600 so the API token is never readable by others
env_tmp="$(mktemp /etc/mdmferry.env.XXXXXX)"
trap 'rm -f "$env_tmp"' EXIT
{
	if [[ "$addigy_configured" == true ]]; then
		printf "ADDIGY_API_TOKEN='%s'\nADDIGY_ORG_ID='%s'\n" "$api_token" "$org_id"
	fi
	if [[ "$graph_configured" == true ]]; then
		printf "GRAPH_TENANT_ID='%s'\nGRAPH_CLIENT_ID='%s'\nGRAPH_CLIENT_SECRET='%s'\n" "$graph_tenant_id" "$graph_client_id" "$graph_client_secret"
	fi
	if [[ "$simplemdm_configured" == true ]]; then
		printf "SIMPLEMDM_API_KEY='%s'\n" "$simplemdm_api_key"
	fi
	if [[ "$jamf_configured" == true ]]; then
		printf "JAMF_URL='%s'\nJAMF_CLIENT_ID='%s'\nJAMF_CLIENT_SECRET='%s'\n" "$jamf_url" "$jamf_client_id" "$jamf_client_secret"
	fi
	if [[ "$fleet_configured" == true ]]; then
		printf "FLEET_URL='%s'\nFLEET_API_TOKEN='%s'\n" "$fleet_url" "$fleet_api_token"
	fi
	printf "PORT=%s\n" "$port"
	if [[ -n "$status_password" ]]; then
		printf "STATUS_PASSWORD='%s'\n" "$status_password"
	fi
} >"$env_tmp"
chown root:root "$env_tmp"
chmod 600 "$env_tmp"
mv -f "$env_tmp" "$ENV_FILE"

cat >"$UNIT_FILE" <<EOF
[Unit]
Description=MdmFerry migration API
After=network-online.target
Wants=network-online.target

[Service]
User=$SERVICE_USER
EnvironmentFile=$ENV_FILE
Environment=PYTHONUNBUFFERED=1
StateDirectory=$SERVICE_NAME
WorkingDirectory=$STATE_DIR
ExecStart=$APP_DIR/venv/bin/python $APP_DIR/migration_api.py
Restart=always
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
# The file under its old name holds API_KEY, and the unit no longer runs it
rm -f "$APP_DIR/migrationApi.py"
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
systemctl restart "$SERVICE_NAME"

echo "Waiting for the server to answer..."
ok=false
for _ in $(seq 1 20); do
	body="$(curl -fsS --max-time 2 "http://127.0.0.1:$port/" 2>/dev/null || true)"
	if [[ "$body" == *"PC load letter"* ]] && systemctl is-active --quiet "$SERVICE_NAME"; then
		ok=true
		break
	fi
	sleep 1
done

if [[ "$ok" != true ]]; then
	echo "Error: the server did not start. Check: sudo journalctl -u $SERVICE_NAME -n 50" >&2
	exit 1
fi

address="$(hostname -I 2>/dev/null | awk '{print $1}')"
echo
echo "Done. The migration API is running on port $port (http://${address:-<this server>}:$port/)."
echo "Status:    sudo systemctl status $SERVICE_NAME"
echo "Live logs: sudo journalctl -u $SERVICE_NAME -f"
echo "To update the code or replace the API token, run this script again."
