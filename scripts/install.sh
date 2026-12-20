#!/bin/zsh
# 把 build/Orkyn.app 安装到 /Applications 并重新注册
set -e
cd "$(dirname "$0")/.."
[[ -x "build/Orkyn.app/Contents/MacOS/Orkyn" ]] || { echo "Run ./build_app.sh first"; exit 1; }
osascript -e 'quit app "Orkyn"' 2>/dev/null || true
for old in "Pelorus" "Toolula Core" "Leonix" "Toolula AI"; do osascript -e "quit app \"$old\"" 2>/dev/null || true; done   # 改名前的旧版
for i in {1..20}; do pgrep -f "/Applications/(Orkyn|Pelorus|Toolula Core|Leonix|Toolula AI).app/Contents/MacOS/(Orkyn|ToolulaAI)" >/dev/null || break; sleep 0.5; done
rm -rf "/Applications/Orkyn.app"
# 改名前的旧版 (Leonix.app / Toolula AI.app) 放进废纸篓; 数据都在 ~/Toolula, 不受影响
for old in "Pelorus" "Leonix" "Toolula AI"; do [[ -d "/Applications/$old.app" ]] && /usr/bin/trash "/Applications/$old.app"; done; true
ditto "build/Orkyn.app" "/Applications/Orkyn.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Orkyn.app"
# Keep the existing login preference and point an installed scheduler to the new bundle.
if [[ -f "$HOME/Library/LaunchAgents/com.toolula.pelorus.runtime.plist" ]]; then
  ORKYN_APP=/Applications/Orkyn.app ./scripts/runtime-login.sh enable
fi
echo "installed /Applications/Orkyn.app"
