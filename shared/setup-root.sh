#!/bin/bash
set -euo pipefail

# --- Packages ---
# apt-utils is only here to keep debconf quiet during the build; without it every
# apt-get install logs "delaying package configuration".
apt-get update && apt-get install -y \
    apt-utils \
    curl ca-certificates gnupg bash iproute2 libcap2-bin \
    openssh-server tmux sudo \
    vim neovim

# --- git from the git-core PPA ---
# Ubuntu ships 2.43 and Debian has no git in backports at any suite, so the PPA
# is the only apt source that tracks upstream. It is Ubuntu-only by construction:
# fail loudly rather than silently falling back to an old distro git.
. /etc/os-release
[ "$ID" = "ubuntu" ] || { echo "git-core PPA requires an Ubuntu base image (got '$ID')" >&2; exit 1; }
curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xF911AB184317630C59970973E363C90F8F1B6217" \
    | gpg --dearmor -o /etc/apt/trusted.gpg.d/git-core.gpg
echo "deb https://ppa.launchpadcontent.net/git-core/ppa/ubuntu $VERSION_CODENAME main" \
    > /etc/apt/sources.list.d/git-core.list
apt-get update && apt-get install -y git

# Install Node.js only if not already present (e.g., node:* base images)
if ! command -v node &>/dev/null; then
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y nodejs
fi

apt-get clean && rm -rf /var/lib/apt/lists/*

# Clear MOTD
: > /etc/motd

# --- sshd (key-only authentication) ---
mkdir -p /run/sshd
sed -i 's/#PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/#PermitEmptyPasswords no/PermitEmptyPasswords no/' /etc/ssh/sshd_config
echo "AuthorizedKeysFile none" >> /etc/ssh/sshd_config
echo "AuthorizedKeysCommand /etc/ssh/authorized_keys_command.sh %u" >> /etc/ssh/sshd_config
echo "AuthorizedKeysCommandUser root" >> /etc/ssh/sshd_config
# Host keys live in a persistent volume, not the image — init.sh generates them
# on first start. Naming any HostKey drops sshd's built-in defaults.
echo "HostKey /etc/ssh/keys/ssh_host_ed25519_key" >> /etc/ssh/sshd_config
echo "HostKey /etc/ssh/keys/ssh_host_rsa_key" >> /etc/ssh/sshd_config
echo "claude ALL=(root) NOPASSWD: /usr/sbin/sshd" >> /etc/sudoers.d/claude-sshd
chmod 440 /etc/sudoers.d/claude-sshd

# --- AuthorizedKeysCommand script (reads fresh from host mount on every login) ---
cat > /etc/ssh/authorized_keys_command.sh << 'SCRIPT'
#!/bin/bash
cat /host-ssh-keys/authorized_keys 2>/dev/null
SCRIPT
chmod 755 /etc/ssh/authorized_keys_command.sh

# --- User creation (handles UID 1000 conflicts) ---
existing_user=$(getent passwd 1000 | cut -d: -f1 || true)
if [ -n "$existing_user" ] && [ "$existing_user" != "claude" ]; then
    usermod -l claude -d /home/claude -m "$existing_user"
    groupmod -n claude "$(id -gn 1000)"
elif [ -z "$existing_user" ]; then
    useradd -m -u 1000 -s /bin/bash claude
fi
# Ubuntu's stock uid-1000 user is in sudo/adm, and the rename carries that over —
# drop every supplementary group so the only grant is the explicit sshd one above.
usermod -G "" claude
passwd -l claude
