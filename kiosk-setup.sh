#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: This script must be run as root" >&2
    exit 1
fi

LOGFILE="/var/log/kiosk-setup.log"
exec > >(tee -a "$LOGFILE") 2>&1

on_error() {
    echo "ERROR: setup failed at line ${BASH_LINENO[0]}: ${BASH_COMMAND}" >&2
}
trap on_error ERR

# === Global Variables ===
DEFAULT_USER="${SUDO_USER:-root}"
KIOSK_CONF="/etc/kiosk/kiosk.conf"
EXAMPLE_URL="https://example.com/kiosk"
CHROMIUM_BIN=""
KIOSK_USER=""
KIOSK_URL=""
KIOSK_CONFIG_WRITE=0
AUTOSTART_DIR=""
LXDE_PROFILE=""
AUTOSTART_FILE=""
LIGHTDM_CONF="/etc/lightdm/lightdm.conf"
UDEV_RULES_FILE="/etc/udev/rules.d/99-disable-input.rules"
SERVICE_FILE="/etc/systemd/system/kiosk.service"
USER_SERVICE_FILE="/etc/systemd/user/kiosk.service"
LXDE_SESSION="LXDE"

# === Functions ===

resolve_lxde_session() {
    local candidate
    for candidate in LXDE lxde Lxde openbox-lxde; do
        if [[ -f "/usr/share/xsessions/${candidate}.desktop" ]]; then
            LXDE_SESSION=$candidate
            return 0
        fi
    done

    local f
    for f in /usr/share/xsessions/*.desktop; do
        [[ -f "$f" ]] || continue
        if grep -qi 'lxde' "$f" 2>/dev/null; then
            LXDE_SESSION=$(basename "$f" .desktop)
            return 0
        fi
    done

    echo "WARN: LXDE session not found under /usr/share/xsessions; using LXDE" >&2
    LXDE_SESSION=LXDE
}

print_manual_config_steps() {
    cat <<EOF
Create the config manually:

  sudo install -d /etc/kiosk
  sudo sh -c 'printf "KIOSK_URL=${EXAMPLE_URL}\n" > ${KIOSK_CONF}'
  sudo chmod 644 ${KIOSK_CONF}

Change the URL later:

  sudo update-kiosk-url https://your-host.example/page

Then re-run this setup script.
EOF
}

load_or_prompt_kiosk_config() {
    if [[ -f "$KIOSK_CONF" ]]; then
        # shellcheck source=/dev/null
        source "$KIOSK_CONF"
        if [[ -n "${KIOSK_URL:-}" ]]; then
            echo "Using URL from ${KIOSK_CONF}: ${KIOSK_URL}"
            return 0
        fi
        echo "WARN: ${KIOSK_CONF} exists but KIOSK_URL is not set."
    else
        echo "No config at ${KIOSK_CONF}"
    fi

    echo
    echo "Example (${SCRIPT_DIR}/config/kiosk.conf.example):"
    echo "  KIOSK_URL=${EXAMPLE_URL}"
    echo
    read -r -p "Create config now? [G]enerate / [M]anual steps / [Q]uit [G]: " CONFIG_CHOICE
    CONFIG_CHOICE=${CONFIG_CHOICE:-G}

    case "${CONFIG_CHOICE^^}" in
        G|GENERATE)
            read -r -p "Kiosk URL (default: ${EXAMPLE_URL}): " KIOSK_URL
            KIOSK_URL=${KIOSK_URL:-$EXAMPLE_URL}
            KIOSK_CONFIG_WRITE=1
            echo "Will write ${KIOSK_CONF}"
            ;;
        M|MANUAL)
            print_manual_config_steps
            exit 0
            ;;
        *)
            echo "Aborted. Create ${KIOSK_CONF} and re-run setup."
            exit 0
            ;;
    esac
}

prompt_user_input() {
    read -r -p "Kiosk session username (default: ${DEFAULT_USER}): " KIOSK_USER
    KIOSK_USER=${KIOSK_USER:-$DEFAULT_USER}
    echo "Using username: ${KIOSK_USER}"

    load_or_prompt_kiosk_config
}

validate_inputs() {
    if ! id "$KIOSK_USER" &>/dev/null; then
        echo "ERROR: User ${KIOSK_USER} does not exist. Create the user first." >&2
        exit 1
    fi

    if [[ -z "$KIOSK_URL" ]]; then
        echo "ERROR: KIOSK_URL is not set." >&2
        exit 1
    fi

    if ! [[ "$KIOSK_URL" =~ ^https?:// ]]; then
        echo "ERROR: URL must start with http:// or https://" >&2
        exit 1
    fi

    CHROMIUM_BIN=$(command -v chromium || command -v chromium-browser || true)
    if [[ -z "$CHROMIUM_BIN" || ! -x "$CHROMIUM_BIN" ]]; then
        echo "ERROR: Chromium is not installed or not executable." >&2
        exit 1
    fi
}

write_kiosk_config() {
    if [[ "$KIOSK_CONFIG_WRITE" -eq 0 && -f "$KIOSK_CONF" ]]; then
        echo "Keeping existing ${KIOSK_CONF}"
        return 0
    fi

    install -d /etc/kiosk
    printf 'KIOSK_URL=%s\n' "$KIOSK_URL" > "$KIOSK_CONF"
    chmod 644 "$KIOSK_CONF"
    echo "Wrote ${KIOSK_CONF}"
}

install_kiosk_scripts() {
    install -m 755 "$SCRIPT_DIR/scripts/kiosk-chromium.sh" /usr/local/bin/kiosk-chromium.sh
    install -m 755 "$SCRIPT_DIR/scripts/update-kiosk-url" /usr/local/bin/update-kiosk-url
    echo "Installed /usr/local/bin/kiosk-chromium.sh and update-kiosk-url"
}

add_user_to_autologin_group() {
    groupadd autologin 2>/dev/null || true
    usermod -aG autologin "$KIOSK_USER"
    echo "Added user '${KIOSK_USER}' to autologin group"
}

install_packages() {
    apt update && apt install -y \
    curl \
    chromium \
    lxde-core \
    xinit \
    x11-xserver-utils \
    x11-utils \
    unclutter \
    openssh-server \
    xinput \
    xserver-xorg \
    xscreensaver \
    lightdm
}

enable_lightdm() {
    if systemctl is-enabled gdm3 &>/dev/null; then
        systemctl disable gdm3
        echo "Disabled gdm3 (use lightdm for kiosk)"
    fi
    if systemctl is-enabled gdm &>/dev/null; then
        systemctl disable gdm
        echo "Disabled gdm (use lightdm for kiosk)"
    fi

    systemctl enable lightdm

    if systemctl is-enabled lightdm &>/dev/null; then
        echo "LightDM enabled on boot"
    else
        echo "WARN: Failed to enable LightDM" >&2
    fi
}

enable_ssh() {
    systemctl enable ssh
    systemctl start ssh
    echo "SSH enabled and started"
}

configure_lightdm_autologin() {
    resolve_lxde_session

    [[ -f "$LIGHTDM_CONF" ]] && cp "$LIGHTDM_CONF" "$LIGHTDM_CONF.bak.$(date +%F-%T)"
    [[ ! -f "$LIGHTDM_CONF" ]] && touch "$LIGHTDM_CONF"

    if ! grep -q "^\[Seat:\*\]" "$LIGHTDM_CONF" 2>/dev/null; then
        echo "[Seat:*]" >> "$LIGHTDM_CONF"
    fi

    sed -i '/^autologin-user=/d' "$LIGHTDM_CONF"
    sed -i '/^autologin-user-timeout=/d' "$LIGHTDM_CONF"
    sed -i '/^autologin-group=/d' "$LIGHTDM_CONF"
    sed -i '/^autologin-session=/d' "$LIGHTDM_CONF"
    sed -i "/^\[Seat:\*\]/a autologin-user=$KIOSK_USER\nautologin-user-timeout=0\nautologin-group=autologin\nautologin-session=${LXDE_SESSION}" "$LIGHTDM_CONF"

    cat > "/home/$KIOSK_USER/.dmrc" <<EOF
[Desktop]
Session=${LXDE_SESSION}
EOF
    chown "$KIOSK_USER:$KIOSK_USER" "/home/$KIOSK_USER/.dmrc"

    echo "Configured LightDM autologin for ${KIOSK_USER} (session: ${LXDE_SESSION})"
}

configure_lxde_autostart() {
    AUTOSTART_DIR="/home/$KIOSK_USER/.config/lxsession"
    LXDE_PROFILE=LXDE
    if [[ -d "$AUTOSTART_DIR" ]]; then
        local found
        found=$(ls "$AUTOSTART_DIR" 2>/dev/null | grep LXDE | head -n 1 || true)
        [[ -n "$found" ]] && LXDE_PROFILE=$found
    fi
    AUTOSTART_FILE="${AUTOSTART_DIR}/${LXDE_PROFILE}/autostart"

    mkdir -p "$(dirname "$AUTOSTART_FILE")"

    # Launch Chromium in the LXDE session (reliable DISPLAY/XAUTHORITY).
    # User kiosk.service is for restarts via update-kiosk-url only.
    cat > "$AUTOSTART_FILE" <<EOF
@xset s off
@xset -dpms
@xset s noblank
@unclutter -idle 0 -root
@/usr/local/bin/kiosk-chromium.sh
EOF

    chown -R "$KIOSK_USER:$KIOSK_USER" "/home/$KIOSK_USER/.config"
    echo "LXDE autostart configured (Chromium via kiosk-chromium.sh)"

    local env_file="${AUTOSTART_DIR}/${LXDE_PROFILE}/env"
    cat > "$env_file" <<EOF
GNOME_KEYRING_CONTROL=
EOF
    chown "$KIOSK_USER:$KIOSK_USER" "$env_file"
}

configure_kiosk_keyring() {
    local keyring_dir="/home/$KIOSK_USER/.local/share/keyrings"
    rm -rf "$keyring_dir"
    mkdir -p "$keyring_dir"
    chown -R "$KIOSK_USER:$KIOSK_USER" "/home/$KIOSK_USER/.local"
    echo "Reset kiosk user keyring (avoids unlock prompt on autologin)"
}

sync_kiosk_chromium_profile() {
    local profile="/home/$KIOSK_USER/.local/share/kiosk-chromium"
    local legacy="/home/$KIOSK_USER/.config/chromium"
    local marker="${profile}/.kiosk-hostname"
    local current_host stored_host=""

    mkdir -p "$profile"
    current_host=$(hostname)
    if [[ -f "$marker" ]]; then
        stored_host=$(tr -d '\n' < "$marker")
    fi

    for dir in "$profile" "$legacy"; do
        [[ -d "$dir" ]] || continue
        rm -f "${dir}/SingletonLock" "${dir}/SingletonSocket" "${dir}/SingletonCookie"
    done

    printf '%s\n' "$current_host" > "$marker"
    chown -R "$KIOSK_USER:$KIOSK_USER" "$profile"
    [[ -d "$legacy" ]] && chown -R "$KIOSK_USER:$KIOSK_USER" "$legacy"

    if [[ -n "$stored_host" && "$stored_host" != "$current_host" ]]; then
        echo "Cleared Chromium profile locks after hostname change (${stored_host} -> ${current_host})"
    else
        echo "Synced Chromium kiosk profile (hostname: ${current_host})"
    fi
}

disable_input_devices() {
    cat > "$UDEV_RULES_FILE" <<'EOF'
# Disable keyboard, mouse, and touchpad on connect (kiosk lockdown).
ACTION=="add", SUBSYSTEM=="input", ENV{ID_INPUT_KEY}=="1", RUN+="/bin/sh -c 'chmod 000 /dev/input/event*'"
ACTION=="add", SUBSYSTEM=="input", ENV{ID_INPUT_MOUSE}=="1", RUN+="/bin/sh -c 'chmod 000 /dev/input/event*'"
ACTION=="add", SUBSYSTEM=="input", ENV{ID_INPUT_TOUCHPAD}=="1", RUN+="/bin/sh -c 'chmod 000 /dev/input/event*'"
EOF

    udevadm control --reload-rules

    echo "Installed ${UDEV_RULES_FILE}"
    echo "WARN: Keyboard and mouse are disabled after reboot. Manage the device over SSH."
}

create_kiosk_service() {
    # Remove legacy system-wide unit (cannot reliably access the user X session).
    if [[ -f "$SERVICE_FILE" ]]; then
        systemctl disable --now kiosk.service 2>/dev/null || true
        rm -f "$SERVICE_FILE"
    fi

    install -d /etc/systemd/user
    cat > "$USER_SERVICE_FILE" <<EOF
[Unit]
Description=Chromium Kiosk
Documentation=file://${KIOSK_CONF}
After=graphical-session-pre.target
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=/usr/local/bin/kiosk-chromium.sh
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=kiosk-chromium

[Install]
WantedBy=default.target
EOF

    loginctl enable-linger "$KIOSK_USER"

    # Do not auto-start at user systemd boot (race with X). Autostart launches Chromium;
    # update-kiosk-url uses systemctl --user restart when the session is active.
    rm -f "/home/${KIOSK_USER}/.config/systemd/user/default.target.wants/kiosk.service"
    chown -R "$KIOSK_USER:$KIOSK_USER" "/home/${KIOSK_USER}/.config/systemd" 2>/dev/null || true

    systemctl daemon-reload

    echo "Installed user kiosk.service for ${KIOSK_USER} (started from LXDE autostart)"

    local kiosk_uid
    kiosk_uid=$(id -u "$KIOSK_USER")
    if [[ -S "/run/user/${kiosk_uid}/bus" ]]; then
        if sudo -u "$KIOSK_USER" \
            XDG_RUNTIME_DIR="/run/user/${kiosk_uid}" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${kiosk_uid}/bus" \
            systemctl --user start kiosk.service 2>/dev/null; then
            echo "Started user kiosk.service (for URL restarts)"
        fi
    else
        echo "Chromium will start from LXDE autostart after reboot"
    fi
}

verify_kiosk_install() {
    local missing=0

    for path in "$KIOSK_CONF" /usr/local/bin/kiosk-chromium.sh /usr/local/bin/update-kiosk-url "$USER_SERVICE_FILE" "$UDEV_RULES_FILE"; do
        if [[ ! -e "$path" ]]; then
            echo "ERROR: Missing ${path}" >&2
            missing=1
        fi
    done

    local user_wants="/home/${KIOSK_USER}/.config/systemd/user/default.target.wants/kiosk.service"
    if [[ -L "$user_wants" ]]; then
        echo "ERROR: kiosk.service must not auto-start via default.target (use autostart)" >&2
        missing=1
    fi

    local autostart="/home/${KIOSK_USER}/.config/lxsession/LXDE/autostart"
    if [[ ! -f "$autostart" ]] || ! grep -q 'kiosk-chromium.sh' "$autostart"; then
        echo "ERROR: LXDE autostart missing kiosk-chromium.sh" >&2
        missing=1
    fi

    if [[ -f "$SERVICE_FILE" ]]; then
        echo "ERROR: legacy system kiosk.service still present" >&2
        missing=1
    fi

    if [[ "$missing" -ne 0 ]]; then
        echo "ERROR: Kiosk install incomplete. Check ${LOGFILE}" >&2
        exit 1
    fi

    echo "Verified config, scripts, kiosk.service, and input lockdown rules"
}

print_summary_and_reboot() {
    IP_ADDR=$(hostname -I | awk '{print $1}')

    echo
    echo "Summary:"
    echo "  Kiosk user:     ${KIOSK_USER}"
    echo "  Config:         ${KIOSK_CONF}"
    echo "  URL:            ${KIOSK_URL}"
    echo "  SSH (admin):     ssh <admin-user>@${IP_ADDR}"
    echo "  Change URL:     sudo update-kiosk-url <url>"
    echo "  Service logs:   sudo journalctl -t kiosk-chromium -f"
    echo "  Input lockdown: ${UDEV_RULES_FILE} (active after reboot)"
    echo "  Setup log:      ${LOGFILE}"
    echo "  Reboot:         required (kiosk display and input lockdown)"
    echo

    read -r -p "Reboot now? [y/N]: " REBOOT
    if [[ "$REBOOT" =~ ^[Yy]$ ]]; then
        reboot
    else
        echo "Reboot manually when ready: sudo reboot"
    fi
}

# === Main Execution ===
install_packages
prompt_user_input
validate_inputs
write_kiosk_config
install_kiosk_scripts
add_user_to_autologin_group
enable_lightdm
enable_ssh
configure_lightdm_autologin
configure_lxde_autostart
configure_kiosk_keyring
sync_kiosk_chromium_profile
disable_input_devices
create_kiosk_service
verify_kiosk_install
print_summary_and_reboot
