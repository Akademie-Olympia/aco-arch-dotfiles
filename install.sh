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
  bash install.sh                         Standard: ACO desktop + media tools + Firefox
  bash install.sh --minimal               Only the ACO desktop (base)
  bash install.sh --full                  Everything, including Obsidian and Code - OSS
  bash install.sh --with obsidian,code    Standard plus the listed groups
  bash install.sh nvim tmux               Install selected configuration packages
  bash install.sh --yes                   Accept pacman prompts
  bash install.sh --no-activate            Only install packages
  bash install.sh --no-sync                Do not enable the user sync timer
  bash install.sh --dry-run nvim           Print the plan without making changes

Groups: base (desktop, settings, file manager, PDF reader, editor), media (Musik, Video, Bilder),
browser (Firefox), obsidian, code (Code - OSS), full (all of them).
Later: aco install <group>, aco remove <group>, aco groups.
Existing settings are backed up. Personal edits are retained with .pacnew defaults.
No login shell or system services are changed. The optional user sync timer is enabled.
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
        *) groups=(base media browser "${groups[@]}") ;;
    esac
fi
for group in "${groups[@]}"; do
    package=$(group_packages "$group")
    [[ " ${packages[*]} " == *" $package "* ]] || packages+=("$package")
done
server="https://github.com/$repository/releases/download/repo"
if $dry_run; then
    printf 'Repository: %s\nSigning fingerprint: %s\n' "$server" "$fingerprint"
    printf 'Install with a full system upgrade: pacman -Syu --needed %s\n' "${packages[*]}"
    printf 'Activate user configs: %s\nEnable user sync timer: %s\n' "$activate" "$sync"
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
curl --fail --silent --show-error --location --proto '=https' \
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
printf '\nInstalled. Future updates: sudo pacman -Syu\n'
printf 'User defaults sync within about two minutes; manual sync: aco sync\n'
