#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== Bug Patrol Installer ==="
echo ""

# --- Detect OS ---

detect_os() {
  if [[ "$OSTYPE" == "darwin"* ]]; then
    echo "macos"
  elif [ -f /etc/os-release ]; then
    . /etc/os-release
    case "$ID" in
      arch|endeavouros|manjaro) echo "arch" ;;
      *) echo "linux" ;;
    esac
  else
    echo "linux"
  fi
}

OS=$(detect_os)
echo "Detected OS: $OS"

# --- Check dependencies ---

MISSING=()
REQUIRED_CMDS=(claude jq curl gh)

# flock isn't available on macOS by default
if [[ "$OS" != "macos" ]]; then
  REQUIRED_CMDS+=(flock)
fi

for cmd in "${REQUIRED_CMDS[@]}"; do
  if ! command -v "$cmd" &>/dev/null; then
    MISSING+=("$cmd")
  fi
done

if [ ${#MISSING[@]} -gt 0 ]; then
  echo "Missing dependencies: ${MISSING[*]}"
  case "$OS" in
    macos)  echo "  brew install ${MISSING[*]}" ;;
    arch)   echo "  pacman -S ${MISSING[*]}" ;;
    linux)  echo "  apt install ${MISSING[*]}" ;;
  esac
  exit 1
fi
echo "All dependencies found."

# --- Create directories ---

mkdir -p "$SCRIPT_DIR/.state" "$SCRIPT_DIR/logs"
echo "Created .state/ and logs/ directories."

# --- Copy config files ---

if [ ! -f "$SCRIPT_DIR/.env" ]; then
  cp "$SCRIPT_DIR/.env.example" "$SCRIPT_DIR/.env"
  echo "Created .env (edit this with your Bugsnag API token)"
else
  echo ".env already exists."
fi

if [ ! -f "$SCRIPT_DIR/projects.conf" ]; then
  cp "$SCRIPT_DIR/projects.conf.example" "$SCRIPT_DIR/projects.conf"
  echo "Created projects.conf (edit this with your projects)"
else
  echo "projects.conf already exists."
fi

chmod +x "$SCRIPT_DIR/bug-patrol.sh"

# --- Load schedule config ---

if [ -f "$SCRIPT_DIR/.env" ]; then
  set -a
  source "$SCRIPT_DIR/.env"
  set +a
fi

SCHEDULE_MINUTES="${SCHEDULE_MINUTES:-120}"
SCHEDULE_SECONDS=$((SCHEDULE_MINUTES * 60))

# Build cron expression from minutes
if [ "$SCHEDULE_MINUTES" -lt 60 ]; then
  CRON_EXPR="*/$SCHEDULE_MINUTES * * * *"
elif [ "$((SCHEDULE_MINUTES % 60))" -eq 0 ]; then
  CRON_EXPR="0 */$((SCHEDULE_MINUTES / 60)) * * *"
else
  CRON_EXPR="*/$SCHEDULE_MINUTES * * * *"
fi

# Build systemd interval
if [ "$((SCHEDULE_MINUTES % 60))" -eq 0 ] && [ "$SCHEDULE_MINUTES" -ge 60 ]; then
  SYSTEMD_INTERVAL="$((SCHEDULE_MINUTES / 60))h"
else
  SYSTEMD_INTERVAL="${SCHEDULE_MINUTES}min"
fi

echo "Schedule: every $SCHEDULE_MINUTES minutes"

# --- Install scheduler ---

install_cron() {
  local cron_cmd="$CRON_EXPR $SCRIPT_DIR/bug-patrol.sh >> $SCRIPT_DIR/logs/cron.log 2>&1"
  local cron_marker="# bug-patrol"

  if crontab -l 2>/dev/null | grep -qF "$cron_marker"; then
    echo "Cron job already installed."
  else
    (crontab -l 2>/dev/null || true; echo "$cron_cmd $cron_marker") | crontab -
    echo "Cron job installed (every $SCHEDULE_MINUTES minutes)."
  fi
}

install_systemd_timer() {
  local user_dir="$HOME/.config/systemd/user"
  mkdir -p "$user_dir"

  cat > "$user_dir/bug-patrol.service" <<EOF
[Unit]
Description=Bug Patrol - Automated Bugsnag error fixer

[Service]
Type=oneshot
Environment="PATH=$PATH"
Environment="HOME=$HOME"
ExecStart=$SCRIPT_DIR/bug-patrol.sh
WorkingDirectory=$SCRIPT_DIR
EOF

  cat > "$user_dir/bug-patrol.timer" <<EOF
[Unit]
Description=Run Bug Patrol every $SCHEDULE_MINUTES minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=$SYSTEMD_INTERVAL

[Install]
WantedBy=timers.target
EOF

  systemctl --user daemon-reload
  systemctl --user enable --now bug-patrol.timer
  echo "Systemd timer installed and started (every $SCHEDULE_MINUTES minutes)."
  echo "  Check status: systemctl --user status bug-patrol.timer"
  echo "  View logs:    journalctl --user -u bug-patrol.service"
}

install_launchd() {
  local plist_dir="$HOME/Library/LaunchAgents"
  local plist_file="$plist_dir/com.bugpatrol.agent.plist"
  mkdir -p "$plist_dir"

  cat > "$plist_file" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.bugpatrol.agent</string>
    <key>ProgramArguments</key>
    <array>
        <string>$SCRIPT_DIR/bug-patrol.sh</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$SCRIPT_DIR</string>
    <key>StartInterval</key>
    <integer>$SCHEDULE_SECONDS</integer>
    <key>StandardOutPath</key>
    <string>$SCRIPT_DIR/logs/launchd.log</string>
    <key>StandardErrorPath</key>
    <string>$SCRIPT_DIR/logs/launchd.log</string>
</dict>
</plist>
EOF

  launchctl unload "$plist_file" 2>/dev/null || true
  launchctl load "$plist_file"
  echo "LaunchAgent installed and loaded (every $SCHEDULE_MINUTES minutes)."
  echo "  Check status: launchctl list | grep bugpatrol"
  echo "  View logs:    cat $SCRIPT_DIR/logs/launchd.log"
}

case "$OS" in
  macos)
    install_launchd
    ;;
  arch)
    install_systemd_timer
    ;;
  linux)
    # Ubuntu and most distros have cron, but check for systemd too
    if command -v crontab &>/dev/null; then
      install_cron
    elif command -v systemctl &>/dev/null; then
      install_systemd_timer
    else
      echo "ERROR: No supported scheduler found (crontab or systemd)."
      exit 1
    fi
    ;;
esac

echo ""
echo "=== Setup Complete ==="
echo ""
echo "Next steps:"
echo "  1. Edit .env with your BUGSNAG_API_TOKEN"
echo "  2. Edit projects.conf with your Bugsnag project IDs and repo paths"
echo "  3. Test it: ./bug-patrol.sh --dry-run"
