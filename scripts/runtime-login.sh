#!/bin/zsh
# Manage only the signed CLI scheduler. The GUI and HTTP gateway have separate lifetimes.
set -eu
label=com.toolula.pelorus.runtime
domain="gui/$(id -u)"
folder="$HOME/Library/LaunchAgents"
plist="$folder/$label.plist"
cli="${ORKYN_APP:-${PELORUS_APP:-/Applications/Orkyn.app}}/Contents/MacOS/toolula"

make_plist() {
    local file="$1"
    /usr/bin/plutil -create xml1 "$file"
    /usr/bin/plutil -insert Label -string "$label" "$file"
    /usr/bin/plutil -insert ProgramArguments -array "$file"
    /usr/bin/plutil -insert ProgramArguments.0 -string "$cli" "$file"
    /usr/bin/plutil -insert ProgramArguments.1 -string runtime "$file"
    /usr/bin/plutil -insert ProgramArguments.2 -string watch "$file"
    /usr/bin/plutil -insert KeepAlive -bool true "$file"
    /usr/bin/plutil -insert ThrottleInterval -integer 15 "$file"
    /usr/bin/plutil -insert ProcessType -string Background "$file"
    /usr/bin/plutil -lint "$file" >/dev/null
}

case "${1:-status}" in
    preview)
        tmp=$(mktemp -d)
        trap 'rm -f "$tmp/job.plist"; rmdir "$tmp"' EXIT
        make_plist "$tmp/job.plist"
        cat "$tmp/job.plist"
        ;;
    enable)
        [[ -x "$cli" && "$cli" = /* ]] || { echo "Install Orkyn.app or set ORKYN_APP to its absolute path." >&2; exit 1; }
        /usr/bin/codesign --verify --strict "$cli"
        mkdir -p "$folder"
        tmp=$(mktemp -d "$folder/.pelorus.XXXXXXXX")
        trap 'rm -f "$tmp/job.plist"; rmdir "$tmp"' EXIT
        make_plist "$tmp/job.plist"
        if launchctl print "$domain/$label" >/dev/null 2>&1; then
            launchctl bootout "$domain/$label"
        fi
        mv "$tmp/job.plist" "$plist"
        launchctl bootstrap "$domain" "$plist"
        echo "Orkyn scheduler enabled for this login and future logins."
        ;;
    disable)
        if launchctl print "$domain/$label" >/dev/null 2>&1; then
            launchctl bootout "$domain/$label"
        fi
        rm -f "$plist"
        echo "Orkyn scheduler disabled."
        ;;
    status)
        if launchctl print "$domain/$label" >/dev/null 2>&1; then
            echo "Loaded"
        elif [[ -e "$plist" ]]; then
            echo "Installed but not loaded"
        else
            echo "Disabled"
        fi
        ;;
    *) echo "Usage: $0 [status|preview|enable|disable]" >&2; exit 1 ;;
esac
