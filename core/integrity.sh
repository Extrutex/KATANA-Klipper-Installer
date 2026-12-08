#!/bin/bash
# core/integrity.sh
# --- KATANA INTEGRITY PRIMITIVES ---
#
# One implementation of "is this download what we expected" for every place
# that installs a release archive:
#
#   modules/ui/install_ui.sh       Mainsail, Fluidd, HORIZON (menu + headless)
#   modules/system/uninstaller.sh  HORIZON removal (managed-bundle check)
#   modules/system/update_api.sh   web-type components (fluxraker-update/1)
#
# The update-api is executed as its own process under `set -euo pipefail` and
# sources this file directly; the menu loader loads it like every other core
# module. Definitions only: loading it has no side effects, so both contexts
# can source it safely.
#
# Rules shared by all callers:
#   - a checksum is 64 lower-case hex digits; anything else is "no checksum",
#     and no checksum means no installation (never a warning and carry on)
#   - the archive is verified BEFORE it is extracted
#   - archives with absolute paths, '..', symlinks or special files are refused
#     (zip slip), and the extracted tree is re-checked for the same

# Prints the SHA-256 of <file> as lower-case hex. Returns 1 when no hashing
# tool is available or the file cannot be read.
katana_sha256_of() {
    local out
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(sha256sum "$1" 2>/dev/null)" || return 1
    elif command -v shasum >/dev/null 2>&1; then
        out="$(shasum -a 256 "$1" 2>/dev/null)" || return 1
    else
        return 1
    fi
    printf '%s\n' "${out%% *}" | tr 'A-F' 'a-f'
}

# True when <value> is a well-formed SHA-256 (64 lower-case hex digits).
katana_sha256_valid() {
    [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]]
}

# Reads the expected checksum from a `sha256sum`-style file (first field of
# the first line, "<hex>  <name>" or a bare "<hex>"). Prints it lower-cased.
# Returns 1 when the file holds no well-formed checksum.
katana_sha256_from_sumfile() {
    local first
    first="$(head -n 1 "$1" 2>/dev/null)" || return 1
    first="${first%$'\r'}"
    first="${first%% *}"
    first="$(printf '%s' "$first" | tr 'A-F' 'a-f')"
    katana_sha256_valid "$first" || return 1
    printf '%s\n' "$first"
}

# Verifies <file> against <expected>. Returns 0 only on an exact match of a
# well-formed checksum. Sets KATANA_SHA256_ACTUAL to the computed value (empty
# when it could not be computed) so callers can name both sides in an error.
katana_sha256_verify() {
    local file="$1" expected="${2:-}"
    KATANA_SHA256_ACTUAL=""
    KATANA_SHA256_ACTUAL="$(katana_sha256_of "$file")" || { KATANA_SHA256_ACTUAL=""; return 1; }
    katana_sha256_valid "$expected" || return 1
    [[ "$expected" == "$KATANA_SHA256_ACTUAL" ]]
}

# Rejects archives with absolute paths, '..', symbolic links or special
# files (regular files and directories only).
katana_zip_safe() {
    local entry
    while IFS= read -r entry; do
        case "$entry" in
            /*|..|../*|*/../*|*/..) return 1 ;;
        esac
    done < <(unzip -Z1 "$1" 2>/dev/null)
    # Long format: the first character of the mode is the type (- file, d directory).
    while IFS= read -r entry; do
        case "$entry" in
            -*|d*) ;;
            [a-z][r-][w-][x-]*) return 1 ;;
        esac
    done < <(unzip -Z "$1" 2>/dev/null)
    return 0
}

# After extraction: regular files and directories only.
katana_tree_plain() {
    [[ -z "$(find "$1" \( ! -type f ! -type d \) -print 2>/dev/null | head -n 1)" ]]
}

# Detects a managed web bundle (marker file or index.html + .version), the
# same rule HORIZON's own installer uses. Only such a directory is ever
# replaced or removed - by the update-api and by the web UI installer and
# uninstaller alike. A symlink or a developer checkout never qualifies.
katana_web_bundle_managed() {
    [[ -d "$1" && ! -L "$1" && ! -e "$1/.git" && ! -L "$1/.git" ]] || return 1
    [[ -f "$1/.horizon-install" ]] && return 0
    [[ -f "$1/index.html" && -f "$1/.version" ]]
}
