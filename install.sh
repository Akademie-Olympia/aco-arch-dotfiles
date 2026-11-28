#!/usr/bin/env bash
# Install signed Arch dotfiles packages; never clone development sources into a home.
set -euo pipefail
umask 022
repository=Akademie-Olympia/aco-arch-dotfiles
fingerprint=11FB2A9AB0F5B8AC4F4BA79C27CD0D52E7E008F2
yes=false
activate=true
sync=true
dry_run=false
services=true
server_override=""
fingerprint_override=""
packages=()
groups=()
selection=standard
# Install groups: name -> packages. Keep identical to group_packages in /usr/bin/aco (checked by the tests).
group_packages() {
    case $1 in
        base) echo aco-arch-dotfiles ;;
        media) echo aco-arch-dotfiles-media-tools ;;
        browser) echo firefox ;;
        obsidian) echo aco-arch-dotfiles-aco-obsidian ;;
        code) echo aco-arch-dotfiles-aco-code ;;
        full) echo aco-arch-dotfiles-full ;;
        *) return 1 ;;
    esac
}
usage() {
    cat <<'HELP'
ACO Arch Dotfiles installer (run as your normal user, not root)
  bash install.sh                         Standard: ACO desktop + Firefox
  bash install.sh --minimal               ACO desktop with all native ACO apps
  bash install.sh --full                  Everything, including Obsidian and Code - OSS
  bash install.sh --with obsidian,code    Standard plus the listed groups
  bash install.sh nvim tmux               Install selected configuration packages
  bash install.sh --yes                   Accept pacman prompts
  bash install.sh --no-activate            Only install packages
  bash install.sh --no-sync                Do not enable the user sync timer
  bash install.sh --no-services            Do not enable the login screen and desktop services
  bash install.sh --dry-run nvim           Print the plan without making changes
  bash install.sh --repo-server URL --fingerprint FPR
                                          Use a mirror or test repository (https:// or file://)
                                          signed by the key with that full fingerprint

Groups: base (desktop and all native ACO apps), media (standalone Musik, Video, Bilder),
browser (Firefox), obsidian, code (Code - OSS), full (all of them).
Later: aco install <group>, aco remove <group>, aco groups.
Existing settings are backed up. Personal edits are retained with .pacnew defaults.
A desktop installation (base, standard, full) also switches on the ACO login screen and
graphical boot, Bluetooth, power profiles and NetworkManager, but never replaces a login
screen or network service that is already in use. The login shell is not changed.
HELP
}
add_groups() { # comma-separated group names
    local group
    IFS=, read -ra listed <<<"$1"
    [[ ${#listed[@]} -gt 0 ]] || { echo 'Missing group names after --with' >&2; exit 2; }
    for group in "${listed[@]}"; do
        group_packages "$group" >/dev/null || { echo "Unknown group: $group" >&2; exit 2; }
        groups+=("$group")
    done
}
while [[ $# -gt 0 ]]; do
    argument=$1
    shift
    case "$argument" in
        -h|--help) usage; exit 0 ;;
        -y|--yes) yes=true ;;
        --no-activate) activate=false ;;
        --no-sync) sync=false ;;
        --no-services) services=false ;;
        --repo-server=*) server_override=${argument#--repo-server=} ;;
        --repo-server) [[ $# -gt 0 ]] || { echo 'Missing URL after --repo-server' >&2; exit 2; }
            server_override=$1; shift ;;
        --fingerprint=*) fingerprint_override=${argument#--fingerprint=} ;;
        --fingerprint) [[ $# -gt 0 ]] || { echo 'Missing fingerprint after --fingerprint' >&2; exit 2; }
            fingerprint_override=$1; shift ;;
        --dry-run) dry_run=true ;;
        --minimal) selection=minimal ;;
        --full) selection=full ;;
        --with=*) add_groups "${argument#--with=}" ;;
        --with) [[ $# -gt 0 ]] || { echo 'Missing group names after --with' >&2; exit 2; }
            add_groups "$1"; shift ;;
        aco-arch-dotfiles|aco-arch-dotfiles-*) packages+=("$argument") ;;
        [a-z0-9]*) packages+=("aco-arch-dotfiles-$argument") ;;
        *) echo "Unknown option: $argument" >&2; exit 2 ;;
    esac
done
for package in "${packages[@]}"; do
    [[ $package =~ ^aco-arch-dotfiles(-[a-z0-9][a-z0-9.-]*)?$ ]] || { echo "Invalid package: $package" >&2; exit 2; }
done
if [[ ${#packages[@]} -eq 0 ]]; then
    case $selection in
        minimal) groups=(base "${groups[@]}") ;;
        full) groups=(full "${groups[@]}") ;;
        *) groups=(base browser "${groups[@]}") ;;
    esac
fi
for group in "${groups[@]}"; do
    package=$(group_packages "$group")
    [[ " ${packages[*]} " == *" $package "* ]] || packages+=("$package")
done
server="https://github.com/$repository/releases/download/repo"
if [[ -n $server_override || -n $fingerprint_override ]]; then
    # A mirror or test repository: still signed, verified against the key the caller names.
    [[ -n $server_override && -n $fingerprint_override ]] \
        || { echo 'Use --repo-server and --fingerprint together.' >&2; exit 2; }
    [[ $server_override =~ ^(https|file)://[^[:space:]\'\"]+$ ]] \
        || { echo 'The repository server must be an https:// or file:// URL.' >&2; exit 2; }
    fingerprint_override=${fingerprint_override^^}
    [[ $fingerprint_override =~ ^[0-9A-F]{40}$ ]] \
        || { echo 'Use the full 40-character key fingerprint.' >&2; exit 2; }
    server=${server_override%/}
    fingerprint=$fingerprint_override
fi
# The desktop metapackages get the system services a desktop needs.
desktop=false
for package in "${packages[@]}"; do
    [[ $package == aco-arch-dotfiles || $package == aco-arch-dotfiles-full ]] && desktop=true
done
$desktop || services=false
if $dry_run; then
    printf 'Repository: %s\nSigning fingerprint: %s\n' "$server" "$fingerprint"
    printf 'Install with a full system upgrade: pacman -Syu --needed %s\n' "${packages[*]}"
    printf 'Activate user configs: %s\nEnable user sync timer: %s\n' "$activate" "$sync"
    printf 'Desktop services (login screen, Bluetooth, power profiles, network): %s\n' "$services"
    exit 0
fi
[[ $EUID -ne 0 ]] || { echo 'Run as your normal user with sudo available, not as root.' >&2; exit 1; }
for command in pacman pacman-key sudo curl gpg grep awk cmp tee install mktemp mkdir; do
    command -v "$command" >/dev/null || { echo "Required command missing: $command" >&2; exit 1; }
done
if ! $yes && [[ ! -t 1 ]]; then
    # Piping the script is supported; interactive package prompts use /dev/tty.
    [[ -r /dev/tty ]] || { echo 'No terminal available; use --yes for unattended installation.' >&2; exit 1; }
fi
pacman_conf=/etc/pacman.conf
repo_conf=/etc/pacman.d/arch-dotfiles.conf
include="Include = $repo_conf"
if grep -Eq '^[[:space:]]*\[arch-dotfiles\]' "$pacman_conf"; then
    echo "An inline [arch-dotfiles] section already exists in $pacman_conf." >&2
    echo "Review it and replace it with '$include' before using this installer." >&2
    exit 1
fi
temporary="$(mktemp -d)"
cleanup() {
    # Only this installer-created directory is removed.
    rm -rf -- "$temporary"
}
trap cleanup EXIT
mkdir -m700 "$temporary/gnupg"
curl --fail --silent --show-error --location --proto '=https,file' \
    "$server/arch-dotfiles-key.asc" -o "$temporary/key.asc"
actual="$(gpg --batch --homedir "$temporary/gnupg" --show-keys --with-colons "$temporary/key.asc" 2>/dev/null | awk -F: '$1=="fpr" { print $10; exit }')"
[[ $actual == "$fingerprint" ]] || { echo 'Repository signing-key fingerprint mismatch; aborting.' >&2; exit 1; }
cat > "$temporary/repository.conf" <<EOF
[arch-dotfiles]
SigLevel = Required DatabaseRequired
Server = $server
EOF
migrate_repo_conf=false
if [[ -f $repo_conf ]] && ! cmp -s "$temporary/repository.conf" "$repo_conf"; then
    # Known pre-organisation location: same repository name, old release URL. Replace it (with a backup).
    if grep -Eq '^Server[[:space:]]*=[[:space:]]*https://github\.com/MichaelWeissDEV/dotfiles/releases/download/repo/?[[:space:]]*$' "$repo_conf" \
        && [[ $(grep -Evc '^[[:space:]]*(#|$)' "$repo_conf") -eq 3 ]]; then
        migrate_repo_conf=true
    else
        echo "$repo_conf contains different settings; review it manually. Nothing was changed." >&2
        exit 1
    fi
fi
sudo -v
if $migrate_repo_conf; then
    sudo cp -a -- "$repo_conf" "$repo_conf.bak-before-aco"
    echo "Old repository settings backed up to $repo_conf.bak-before-aco"
fi
sudo pacman-key --add "$temporary/key.asc"
sudo pacman-key --lsign-key "$fingerprint"
sudo install -m644 "$temporary/repository.conf" "$repo_conf"
if ! grep -Eq '^[[:space:]]*Include[[:space:]]*=[[:space:]]*/etc/pacman.d/arch-dotfiles.conf[[:space:]]*$' "$pacman_conf"; then
    printf '\n%s\n' "$include" | sudo tee -a "$pacman_conf" >/dev/null
fi
if $yes; then
    sudo pacman -Syu --needed --noconfirm "${packages[@]}"
else
    sudo pacman -Syu --needed "${packages[@]}" </dev/tty
fi
if $activate && compgen -G '/usr/share/arch-dotfiles/modules.d/*' >/dev/null; then
    aco-arch-dotfiles-config activate
    if $sync; then
        if ! systemctl --user enable --now aco-arch-dotfiles-sync.timer; then
            echo 'Packages installed. Enable user sync later: systemctl --user enable --now aco-arch-dotfiles-sync.timer' >&2
        fi
    fi
fi
unit_exists() { systemctl cat "$1" >/dev/null 2>&1; }
unit_enabled() { systemctl is-enabled --quiet "$1" 2>/dev/null; }
# Services a desktop needs. Existing choices (another login screen or network
# service) always win; nothing is started now, everything takes effect at boot.
enable_desktop_services() {
    local unit other="" manager
    echo 'Desktop services:'
    for unit in bluetooth.service power-profiles-daemon.service; do
        if unit_exists "$unit"; then
            sudo systemctl enable --quiet "$unit" && echo "  $unit enabled"
        fi
    done
    if unit_exists NetworkManager.service; then
        for unit in systemd-networkd.service iwd.service connman.service dhcpcd.service netctl.service; do
            unit_enabled "$unit" && { other=$unit; break; }
        done
        if [[ -n $other ]]; then
            echo "  NetworkManager left off: $other already manages the network"
        else
            sudo systemctl enable --quiet NetworkManager.service && echo '  NetworkManager.service enabled'
        fi
    fi
    if command -v aco-login >/dev/null; then
        manager=$(readlink -f /etc/systemd/system/display-manager.service 2>/dev/null || true)
        manager=${manager##*/}
        if [[ -n $manager && $manager != sddm.service ]]; then
            echo "  login screen left as is: $manager is in use (switch with: sudo aco-login enable)"
        else
            if sudo aco-login theme "$USER" >/dev/null \
                && { [[ $manager == sddm.service ]] || sudo aco-login enable >/dev/null; } \
                && sudo systemctl set-default --quiet graphical.target; then
                echo '  ACO login screen (SDDM) enabled, graphical boot'
            else
                echo '  login screen could not be set up; later: sudo aco-login enable' >&2
            fi
        fi
    fi
}
if $services; then
    enable_desktop_services
fi
printf '\nInstalled. Future updates: sudo pacman -Syu\n'
printf 'User defaults sync within about two minutes; manual sync: aco sync\n'
if $services; then
    printf 'Restart to log in to the ACO desktop: sudo reboot\n'
fi
