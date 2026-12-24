#!/usr/bin/env bash
# Share /mnt/data/media over SMB from the servarr VM, for Nextcloud's external
# storage (docs/10) and for laptops and TVs on the LAN. Run in the VM:
#
#   cd ~/servarr && sudo bash setup-samba.sh
#
# Asks for the SMB password the first time only. Safe to re-run.
# Change the password later: sudo smbpasswd media

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
[[ $EUID -eq 0 ]] || die "run with sudo"
SMB_USER="${SUDO_USER:-}"
[[ -n "$SMB_USER" && "$SMB_USER" != root ]] || die "run through sudo from the login user, not as root"
SHARE=/mnt/data/media
[[ -d "$SHARE" ]] || die "${SHARE} is missing, deploy the stack first: scripts/deploy-guest.sh servarr"

log "Installing Samba"
apt-get update -q
apt-get install -y -q samba

# The whole file is ours. Debian's default also shares every home directory,
# and this user's home holds the stack's .env with all its secrets.
cat > /etc/samba/smb.conf <<EOF
# Written by setup-samba.sh; local changes are overwritten.
[global]
   server role = standalone server
   server string = media library
   map to guest = never
   disable netbios = yes
   load printers = no
   disable spoolss = yes

[media]
   path = ${SHARE}
   valid users = ${SMB_USER}
   read only = no
   # everything written here belongs to the user the *arrs run as
   force user = ${SMB_USER}
   force group = ${SMB_USER}
   create mask = 0664
   directory mask = 0775
EOF
testparm -s >/dev/null 2>&1 || die "Samba rejects /etc/samba/smb.conf, see: testparm -s"

if pdbedit -L 2>/dev/null | grep -q "^${SMB_USER}:"; then
    log "SMB password of '${SMB_USER}' is already set (change it: sudo smbpasswd ${SMB_USER})"
else
    log "Choose the SMB password for '${SMB_USER}' (Nextcloud and your devices use it)"
    smbpasswd -a "$SMB_USER"
fi
systemctl enable smbd
systemctl restart smbd
log "Done. Share: smb://$(hostname -I | awk '{print $1}')/media (user: ${SMB_USER})"
