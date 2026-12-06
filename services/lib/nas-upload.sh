#!/bin/bash
# ==============================================================================
# nas-upload runtime library
# ==============================================================================
# Shared by the nightly-backup scripts. Deploy scripts install it on the
# target (VM or LXC) as /usr/local/lib/homelab/nas-upload.sh - see
# install_nas_upload_vm (vm-service.sh) and install_nas_upload_lxc
# (common.sh). Not sourced by the deploy scripts themselves.
#
# Why: writing archives and logs through a CIFS mount breaks after a NAS
# dropout (writes fail, or hang in the kernel where timeout can't kill them),
# and an agent tailing logs on the mount re-reads them all after a remount.
# Backups are built locally and uploaded with smbclient, a userspace client:
# a stalled NAS fails or times out the upload and nothing else is affected.
#
# Caller provides log() and error() and sets up the connection either with
# nas_use_mount <path> (VMs: taken from that share's mount entry) or by
# loading the connection settings the deploy installs (LXCs).
#
# Functions (directories are paths inside the share, '/'-separated):
#   nas_use_mount <local path>       select the CIFS share holding <path>
#   nas_rel <local path>             print <path> relative to that share
#   nas <timeout> <commands>         run smbclient commands
#   nas_size <dir> <name>            print a remote file's size (empty if none)
#   nas_upload <file> <dir>          upload, verify size; 0 on success
#   nas_prune <dir> <regex> <keep>   keep only the newest <keep> matches
#   nas_put_log <file> <dir>         best-effort copy of a run's log
# ==============================================================================

NAS_TIMEOUT="${NAS_TIMEOUT:-60}"
NAS_UPLOAD_TIMEOUT="${NAS_UPLOAD_TIMEOUT:-1800}"

# nas_use_mount <local path> - finds the fstab CIFS entry whose mount point
# contains <path> and sets the connection variables from it.
# Reads fstab, not the live mount, so it works while the mount is broken.
nas_use_mount() {
    local entry
    entry=$(awk -v p="$1" '
        $3 == "cifs" && (p == $2 || index(p, $2 "/") == 1) && length($2) > best {
            best = length($2); e = $1 " " $2 " " $4
        }
        END { if (e) print e }' /etc/fstab)
    if [[ -z "$entry" ]]; then
        error "No CIFS entry in /etc/fstab holds $1"
        return 1
    fi

    local source opts
    read -r source NAS_MOUNT opts <<< "$entry"
    source="${source#//}"
    NAS_HOST="${source%%/*}"
    NAS_SHARE="${source#*/}"
    NAS_CREDENTIALS=$(tr ',' '\n' <<< "$opts" | sed -n 's/^credentials=//p')
    if [[ -z "$NAS_CREDENTIALS" ]]; then
        error "fstab entry for $NAS_MOUNT has no credentials= option"
        return 1
    fi
}

nas_rel() {
    local rel="${1#"$NAS_MOUNT"}"
    echo "${rel#/}"
}

# nas <timeout> <commands> - smbclient exits 0 even when a command fails, so
# callers verify the result instead of trusting the exit code.
nas() {
    timeout "$1" smbclient "//${NAS_HOST}/${NAS_SHARE}" -A "$NAS_CREDENTIALS" -m SMB3 -c "$2" 2>&1
}

nas_size() {
    nas "$NAS_TIMEOUT" "cd \"$1\"; ls \"$2\"" \
        | awk -v n="$2" '$1 == n { for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+$/) { print $i; exit } }'
}

# nas_upload <local file> <dir> - uploads under a temporary name, renames it
# into place and checks the remote size, so an interrupted upload never looks
# like a complete backup. Creates <dir> if missing. Returns 1 on failure and
# leaves the local file alone.
nas_upload() {
    local file="$1" dir="$2" name output local_size remote_size
    name=$(basename "$file")
    local_size=$(stat -c %s "$file")

    nas "$NAS_TIMEOUT" "mkdir \"$dir\"" > /dev/null
    output=$(nas "$NAS_UPLOAD_TIMEOUT" "cd \"$dir\"; put \"$file\" \"${name}.partial\"; rename \"${name}.partial\" \"$name\"")
    remote_size=$(nas_size "$dir" "$name")

    if [[ "$remote_size" != "$local_size" ]]; then
        error "Upload of $name failed: NAS has '${remote_size:-nothing}' bytes, expected $local_size"
        echo "$output" | grep -E "NT_STATUS|Connection|timed out" | head -5
        nas "$NAS_TIMEOUT" "cd \"$dir\"; del \"${name}.partial\"" > /dev/null
        return 1
    fi
    log "Uploaded and verified $name ($local_size bytes)"
}

# nas_prune <dir> <name regex> <keep> - names carry a sortable timestamp, so
# this is count-based: a run of failed nights never prunes the last good copies
nas_prune() {
    local old del_cmds
    # Regex passed via the environment: awk -v would eat its backslashes
    old=$(nas "$NAS_TIMEOUT" "cd \"$1\"; ls" \
        | NAS_RE="^$2\$" awk '$1 ~ ENVIRON["NAS_RE"] { print $1 }' \
        | sort -r | tail -n +$(($3 + 1)))
    [[ -z "$old" ]] && return 0
    del_cmds=$(printf 'del "%s"; ' $old)
    nas "$NAS_TIMEOUT" "cd \"$1\"; $del_cmds" > /dev/null
    for f in $old; do
        log "Deleted from NAS: $f"
    done
}

# nas_put_log <local log> <dir> - copies a run's log next to the archives.
# Best effort: the local copy is the one the monitoring agent reads.
nas_put_log() {
    nas "$NAS_TIMEOUT" "mkdir \"$2\"; cd \"$2\"; put \"$1\" \"$(basename "$1")\"" > /dev/null
}
