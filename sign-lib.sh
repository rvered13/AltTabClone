#!/usr/bin/env bash
# sign-lib.sh - stable local code-signing identity (sourced by build.sh / package.sh)
#
# A self-signed code-signing certificate kept in a dedicated keychain gives the
# app a STABLE "designated requirement" (identifier + certificate leaf hash).
# macOS TCC (Accessibility / Screen Recording) keys its grants on that
# requirement, NOT on the cdhash, so once the user grants permission, every
# future rebuild/update signed with the same cert KEEPS the grant.  No more
# re-granting on each update (the core pain of plain ad-hoc signing).
#
# Everything here is non-interactive. Any failure falls back to ad-hoc signing,
# so a build never breaks, it just loses grant-persistence for that build.
# The reason for a fallback is printed to stderr (one line).
#
# The cert is untrusted (self-signed); that is irrelevant:
#   - codesign signs & the seal verifies fine,
#   - TCC persistence depends only on the stable requirement,
#   - Gatekeeper on other Macs behaves exactly as for ad-hoc (right-click Open).
#
# Target: macOS /bin/bash 3.2 (no mapfile, no associative arrays).

SIGN_KC="$HOME/Library/Keychains/alttab-codesign.keychain-db"
SIGN_PW="alttab-local"
SIGN_ID="AltTabClone Local Signer"

_SIGN_ERR=""

_sign_have_id() {
    security find-identity -p codesigning "$SIGN_KC" 2>/dev/null | grep -q "$SIGN_ID"
}

# Candidate openssl binaries, de-duplicated, existing executables only.
_sign_openssls() {
    local p seen=" "
    for p in /usr/bin/openssl /opt/homebrew/bin/openssl /usr/local/bin/openssl "$(command -v openssl 2>/dev/null || true)"; do
        [ -n "$p" ] || continue
        [ -x "$p" ] || continue
        case "$seen" in *" $p "*) continue ;; esac
        seen="$seen$p "
        printf '%s\n' "$p"
    done
}

# Create the keychain + self-signed cert once; reuse forever (stable leaf hash).
# Prints nothing on stdout. Returns 0 when the identity is present afterwards.
ensure_signing_identity() {
    _SIGN_ERR=""
    if [ -e "$SIGN_KC" ] && _sign_have_id; then
        return 0
    fi

    local d ssl v ok=0
    d="$(mktemp -d)" || { _SIGN_ERR="mktemp failed"; return 1; }

    # A keychain file without our identity is this tool's own leftover from a
    # failed attempt: reuse it if it unlocks, otherwise delete and recreate.
    if [ -e "$SIGN_KC" ]; then
        if ! security unlock-keychain -p "$SIGN_PW" "$SIGN_KC" >/dev/null 2>&1; then
            security delete-keychain "$SIGN_KC" >/dev/null 2>&1 || true
            [ -e "$SIGN_KC" ] && rm -f "$SIGN_KC"
        fi
    fi
    if [ ! -e "$SIGN_KC" ]; then
        if ! security create-keychain -p "$SIGN_PW" "$SIGN_KC" >/dev/null 2>&1; then
            _SIGN_ERR="security create-keychain failed"
            rm -rf "$d"; return 1
        fi
    fi
    security set-keychain-settings "$SIGN_KC" >/dev/null 2>&1 || true   # no auto-lock timeout
    if ! security unlock-keychain -p "$SIGN_PW" "$SIGN_KC" >/dev/null 2>&1; then
        _SIGN_ERR="cannot unlock $SIGN_KC"
        rm -rf "$d"; return 1
    fi

    _SIGN_ERR="no openssl could produce an importable PKCS12"
    while IFS= read -r ssl; do
        [ -n "$ssl" ] || continue
        rm -f "$d/k.pem" "$d/c.pem" "$d/id.p12"
        # RSA 2048, 10 years, codeSigning EKU (critical), digitalSignature (critical), CA:false
        "$ssl" req -x509 -newkey rsa:2048 -nodes -keyout "$d/k.pem" -out "$d/c.pem" -days 3650 \
            -subj "/CN=$SIGN_ID" \
            -addext "basicConstraints=critical,CA:false" \
            -addext "keyUsage=critical,digitalSignature" \
            -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1 || continue
        # Apple's Security framework needs legacy PKCS12 algorithms (3DES + SHA1 MAC).
        # (a) explicit legacy algorithms, (b) same with -legacy (OpenSSL 3+), (c) plain.
        for v in 1 2 3; do
            rm -f "$d/id.p12"
            case "$v" in
                1) "$ssl" pkcs12 -export -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" \
                       -passout pass:"$SIGN_PW" -name "$SIGN_ID" \
                       -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 >/dev/null 2>&1 ;;
                2) "$ssl" pkcs12 -export -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" \
                       -passout pass:"$SIGN_PW" -name "$SIGN_ID" \
                       -legacy -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 >/dev/null 2>&1 ;;
                3) "$ssl" pkcs12 -export -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" \
                       -passout pass:"$SIGN_PW" -name "$SIGN_ID" >/dev/null 2>&1 ;;
            esac || continue
            if security import "$d/id.p12" -k "$SIGN_KC" -P "$SIGN_PW" -T /usr/bin/codesign -A >/dev/null 2>&1; then
                ok=1
                break
            fi
        done
        [ "$ok" -eq 1 ] && break
    done < <(_sign_openssls)

    rm -rf "$d"
    if [ "$ok" -ne 1 ]; then
        return 1
    fi
    # Pre-authorise codesign to use the key without a GUI prompt.
    security set-key-partition-list -S apple-tool:,apple:,unsigned: -s -k "$SIGN_PW" "$SIGN_KC" >/dev/null 2>&1 || true
    if _sign_have_id; then
        return 0
    fi
    _SIGN_ERR="identity not listed after import"
    return 1
}

# Add $SIGN_KC to the user keychain search list (never removes existing ones).
_sign_add_to_search_list() {
    local line k found=0
    local -a kcs=()
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"     # leading whitespace
        line="${line%"${line##*[![:space:]]}"}"     # trailing whitespace
        line="${line#\"}"; line="${line%\"}"        # surrounding quotes
        [ -n "$line" ] && kcs+=("$line")
    done < <(security list-keychains -d user 2>/dev/null)
    for k in ${kcs[@]+"${kcs[@]}"}; do
        [ "$k" = "$SIGN_KC" ] && found=1
    done
    if [ "$found" -eq 0 ]; then
        security list-keychains -d user -s ${kcs[@]+"${kcs[@]}"} "$SIGN_KC" >/dev/null 2>&1 || true
    fi
}

# True when the app's designated requirement is certificate based, not cdhash.
_sign_dr_is_stable() {
    local dr
    dr="$(codesign -d -r- "$1" 2>&1)" || true
    case "$dr" in *cdhash*) return 1 ;; esac
    case "$dr" in *"certificate leaf"*) return 0 ;; esac
    return 1
}

# codesign_stable <app-path> <entitlements-path>
# Signs with the stable identity when possible, else ad-hoc.  Echoes exactly
# "stable" or "adhoc" on stdout; everything else goes to stderr.
codesign_stable() {
    local app="$1" ent="$2" why=""
    xattr -cr "$app" >/dev/null 2>&1 || true
    if ensure_signing_identity; then
        security unlock-keychain -p "$SIGN_PW" "$SIGN_KC" >/dev/null 2>&1 || true
        _sign_add_to_search_list
        # No --deep when signing: the bundle holds a single binary. --deep is for verification only.
        # Runtime hardening first; retry without it if codesign rejects it.
        if codesign --force --options runtime --sign "$SIGN_ID" \
                    --keychain "$SIGN_KC" --entitlements "$ent" "$app" >/dev/null 2>&1 \
           || codesign --force --sign "$SIGN_ID" \
                    --keychain "$SIGN_KC" --entitlements "$ent" "$app" >/dev/null 2>&1; then
            if _sign_dr_is_stable "$app"; then
                echo "stable"
                return 0
            fi
            why="signed, but the designated requirement is cdhash based, not certificate based"
        else
            why="codesign with the stable identity failed"
        fi
    else
        why="stable identity unavailable: $_SIGN_ERR"
    fi
    echo "sign-lib: falling back to ad-hoc signing ($why)" >&2
    codesign --force --sign - --entitlements "$ent" "$app" >&2 || return 1
    echo "adhoc"
}
