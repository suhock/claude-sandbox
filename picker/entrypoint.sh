#!/bin/sh
# Generate sshd host keys into the persistent volume on first start. Keys baked
# into the image would rotate on every rebuild, breaking known_hosts for every
# client that has ever connected to the picker.
mkdir -p /etc/ssh/keys
[ -f /etc/ssh/keys/ssh_host_ed25519_key ] || ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/keys/ssh_host_ed25519_key
[ -f /etc/ssh/keys/ssh_host_rsa_key ] || ssh-keygen -q -t rsa -b 3072 -N "" -f /etc/ssh/keys/ssh_host_rsa_key
chmod 600 /etc/ssh/keys/ssh_host_ed25519_key /etc/ssh/keys/ssh_host_rsa_key

# Add picker's public key to shared authorized_keys so it can SSH into sandboxes,
# dropping keys left by earlier picker images. authorized_keys is a bind-mounted
# file, so it must be rewritten through the same inode: `sed -i` (and anything
# else that renames a temp file over it) fails silently and the appends pile up.
if [ -f /host-ssh-keys/authorized_keys ]; then
    PICKER_KEY=$(cat /home/claude/.ssh/id_ed25519.pub)
    OTHER_KEYS=$(grep -v 'claude-sandbox-picker' /host-ssh-keys/authorized_keys | tr -d '\r')
    {
        [ -n "$OTHER_KEYS" ] && printf '%s\n' "$OTHER_KEYS"
        echo "$PICKER_KEY"
    } > /host-ssh-keys/authorized_keys
fi

# Persist environment for SSH login sessions (sshd strips the parent env)
{
    echo "HOST_HOSTNAME='${HOST_HOSTNAME}'"
    # Tell picker.sh to reach sandboxes via the Docker host, not localhost.
    # Only set inside this container; on a host shell the default (localhost) applies.
    echo "PICKER_SSH_HOST='host.docker.internal'"
} > /home/claude/.sandbox_env

exec /usr/sbin/sshd -D -e
