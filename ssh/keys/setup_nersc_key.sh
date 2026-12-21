#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 -u <username>"
    exit 1
}

# Parse arguments
USERNAME=""
while getopts "u:" opt; do
    case $opt in
        u) USERNAME="$OPTARG" ;;
        *) usage ;;
    esac
done

if [[ -z "$USERNAME" ]]; then
    echo "Error: username is required"
    usage
fi

# Release directory named in https://docs.nersc.gov/connect/mfa/#sshproxy
NERSC_PORTAL="https://portal.nersc.gov/cfs/mfa"
PORTAL_TIMEOUT=15   # seconds to wait for the release listing
BIN_DIR="$HOME/.ssh/sshproxy"

mkdir -p "$BIN_DIR"

# Detect OS and architecture
OS=$(uname -s)
ARCH=$(uname -m)

# Determine the OS-specific filename pattern and installed binary path
case "$OS" in
    Darwin)
        OS_PATTERN="macos-universal"
        FILE_EXT="pkg"
        SSHPROXY_BIN="/usr/local/bin/sshproxy"
        ;;
    Linux)
        case "$ARCH" in
            x86_64)  OS_PATTERN="linux-x86_64" ;;
            aarch64) OS_PATTERN="linux-aarch64" ;;
            *) echo "Error: unsupported architecture: $ARCH"; exit 1 ;;
        esac
        FILE_EXT="tar.gz"
        SSHPROXY_BIN="$BIN_DIR/sshproxy"
        ;;
    MINGW*|MSYS*|CYGWIN*)
        # Git Bash / MSYS2 / Cygwin. NERSC ships a single MSIX bundle
        # for Windows; installing it exposes an app-execution alias
        # 'sshproxy' under %LOCALAPPDATA%\Microsoft\WindowsApps, which
        # is on PATH — so the binary is resolved by name, not by path.
        OS_PATTERN="windows-universal"
        FILE_EXT="msixbundle"
        SSHPROXY_BIN="sshproxy"
        ;;
    *)
        echo "Error: unsupported OS: $OS"
        exit 1
        ;;
esac

# Is sshproxy already installed? On Windows it lives on PATH; elsewhere
# at a fixed location.
_sshproxy_installed() {
    case "$OS" in
        MINGW*|MSYS*|CYGWIN*) command -v sshproxy &>/dev/null ;;
        *)                    [[ -x "$SSHPROXY_BIN" ]] ;;
    esac
}

# Does macOS accept the signature of the installed binary? Apple can
# revoke a signing certificate after the release; macOS then refuses to
# start the binary and reports it as malware. Always true elsewhere.
_signature_accepted() {
    [[ "$OS" != Darwin ]] || codesign --verify --strict "$SSHPROXY_BIN" &>/dev/null
}

# Print the version of the installed sshproxy, or nothing if it is
# missing or cannot run. The signature is checked first because starting
# a rejected binary opens the macOS malware dialog.
_installed_version() {
    _sshproxy_installed && _signature_accepted || return 0
    "$SSHPROXY_BIN" --version 2>/dev/null \
        | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true
}

# Print the newest version on the portal for this OS, or nothing if the
# portal cannot be read. The versions differ between operating systems.
_latest_version() {
    curl -fsSL --max-time "$PORTAL_TIMEOUT" "$NERSC_PORTAL/" 2>/dev/null \
        | grep -oE "sshproxy-[0-9]+\.[0-9]+\.[0-9]+-${OS_PATTERN}\.${FILE_EXT}" \
        | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' \
        | sort -Vu \
        | tail -1 || true
}

# Is version $1 older than version $2?
_older_than() {
    [[ "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]
}

# Download and install version $1, replacing any installed version. The
# body is a subshell, so the trap removes the download on every exit.
# Each step needs its own '|| exit 1': 'set -e' has no effect in a
# function called from an 'if' condition.
_install_sshproxy() (
    FILENAME="sshproxy-$1-${OS_PATTERN}.${FILE_EXT}"
    STAGING_DIR="$(mktemp -d "$BIN_DIR/install.XXXXXX")" || exit 1
    trap 'rm -rf "$STAGING_DIR"' EXIT
    DOWNLOAD_PATH="$STAGING_DIR/$FILENAME"

    echo "==> Downloading $FILENAME"
    curl -fL -o "$DOWNLOAD_PATH" "$NERSC_PORTAL/$FILENAME" || exit 1

    case "$OS" in
        Darwin)
            echo "==> Installing macOS package (requires sudo)"
            sudo installer -pkg "$DOWNLOAD_PATH" -target / || exit 1
            ;;
        Linux)
            echo "==> Extracting to $BIN_DIR"
            tar -xzf "$DOWNLOAD_PATH" -C "$STAGING_DIR" || exit 1
            # The tarball may nest the binary inside a subdirectory
            EXTRACTED_PATH="$(find "$STAGING_DIR" -name sshproxy -type f | head -1)"
            if [[ -z "$EXTRACTED_PATH" ]]; then
                echo "Error: no sshproxy binary in $FILENAME"
                exit 1
            fi
            chmod +x "$EXTRACTED_PATH" || exit 1
            mv -f "$EXTRACTED_PATH" "$SSHPROXY_BIN" || exit 1
            ;;
        MINGW*|MSYS*|CYGWIN*)
            echo "==> Installing MSIX package (per-user, no admin required)"
            # Native PowerShell needs a Windows-style path, and MSYS
            # does not auto-convert paths embedded in -Command strings.
            WIN_PATH="$(cygpath -w "$DOWNLOAD_PATH")" || exit 1
            powershell.exe -NoProfile -Command "Add-AppxPackage -Path '$WIN_PATH'" || exit 1
            if ! command -v sshproxy &>/dev/null; then
                echo "Error: sshproxy installed but not found on PATH."
                echo "       Make sure %LOCALAPPDATA%\\Microsoft\\WindowsApps is in your"
                echo "       Windows PATH, then open a new terminal and re-run."
                exit 1
            fi
            ;;
    esac
)

# Install sshproxy if it is missing, cannot run or is older than the
# portal's version. A working copy is kept when the update fails.
INSTALLED_VERSION="$(_installed_version)"
LATEST_VERSION="$(_latest_version)"

if [[ -z "$LATEST_VERSION" ]]; then
    if [[ -z "$INSTALLED_VERSION" ]]; then
        echo "Error: no working sshproxy, and no $OS_PATTERN version could be read from $NERSC_PORTAL"
        exit 1
    fi
    echo "==> Could not check $NERSC_PORTAL for updates; using sshproxy $INSTALLED_VERSION"
elif [[ -z "$INSTALLED_VERSION" ]] || _older_than "$INSTALLED_VERSION" "$LATEST_VERSION"; then
    if [[ -n "$INSTALLED_VERSION" ]]; then
        echo "==> Updating sshproxy $INSTALLED_VERSION to $LATEST_VERSION"
    elif ! _sshproxy_installed; then
        echo "==> Installing sshproxy $LATEST_VERSION"
    elif ! _signature_accepted; then
        echo "==> macOS rejects the signature of $SSHPROXY_BIN; replacing it with sshproxy $LATEST_VERSION"
    else
        echo "==> $SSHPROXY_BIN does not run; replacing it with sshproxy $LATEST_VERSION"
    fi

    if _install_sshproxy "$LATEST_VERSION"; then
        if ! _signature_accepted; then
            echo "Error: macOS rejects the signature of sshproxy $LATEST_VERSION, the latest version."
            echo "       Do not override the warning; report it to NERSC: https://help.nersc.gov"
            exit 1
        fi
        echo "==> sshproxy installed at $SSHPROXY_BIN"
    elif [[ -n "$INSTALLED_VERSION" ]]; then
        echo "==> Update failed; using sshproxy $INSTALLED_VERSION"
    else
        echo "Error: could not install sshproxy $LATEST_VERSION"
        exit 1
    fi
fi

"$SSHPROXY_BIN" -u "$USERNAME"
