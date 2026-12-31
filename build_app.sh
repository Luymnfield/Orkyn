#!/bin/zsh
# 编译并打包成 "Orkyn.app"
#   ./build_app.sh             正式版 -> build/Orkyn.app
#   ./build_app.sh --selftest  自测版 (带 --snapshot 等自测开关) -> build/selftest/Orkyn.app
#   ./build_app.sh --beta      测试版 (单独的数据、钥匙串和偏好设置, 不自动更新) -> build/beta/Orkyn Beta.app
set -e
cd "$(dirname "$0")"
APP_VERSION=1.9
BUILD_NUMBER=13
SELFTEST=0
[[ "$1" == "--selftest" ]] && SELFTEST=1
BETA=0
[[ "$1" == "--beta" ]] && BETA=1
if (( SELFTEST )); then
  swift build -c release --scratch-path .build-selftest -Xswiftc -DTOOLULA_SELFTEST
  BIN=.build-selftest/release/ToolulaAI
  APP="build/selftest/Orkyn.app"
else
  swift build -c release
  BIN=.build/release/ToolulaAI
  APP="build/Orkyn.app"
  (( BETA )) && APP="build/beta/Orkyn Beta.app"
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Orkyn"
cp "$(dirname "$BIN")/toolula" "$APP/Contents/MacOS/toolula"
cp NOTICE LICENSE "$APP/Contents/Resources/"
SCRATCH=.build; (( SELFTEST )) && SCRATCH=.build-selftest
SPARKLE_DIRS=("$SCRATCH"/artifacts/*/Sparkle(N/))
(( ${#SPARKLE_DIRS} == 1 )) || { echo "Expected one Sparkle artifact in $SCRATCH"; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_DIRS[1]/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp "$SPARKLE_DIRS[1]/LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/pelorus_icon.png "$APP/Contents/Resources/pelorus_icon.png"
LR_PLUGIN_DIR="${LR_PLUGIN_DIR:-../AIPhotoEdit.lrplugin}"
if [[ -d "$LR_PLUGIN_DIR" ]]; then
  cp "$LR_PLUGIN_DIR"/ai_edit.py "$APP/Contents/Resources/ai_edit.py"
  mkdir -p "$APP/Contents/Resources/AIPhotoEdit.lrplugin" && cp "$LR_PLUGIN_DIR"/*.lua "$LR_PLUGIN_DIR"/ai_edit.py "$LR_PLUGIN_DIR"/desktop_process.py "$APP/Contents/Resources/AIPhotoEdit.lrplugin/"
fi
cp Resources/toolula_comfy_launch.py "$APP/Contents/Resources/toolula_comfy_launch.py"
cp Resources/mermaid.min.js Resources/Mermaid-LICENSE.txt "$APP/Contents/Resources/"
# 翻译检查: 有没翻译的界面文字时给警告 (不中断编译)
MISSING=$(/usr/bin/python3 scripts/check_translations.py 2>&1 >/dev/null | grep -o '缺少翻译 [0-9]*' | grep -o '[0-9]*')
if [[ -n "$MISSING" && "$MISSING" != "0" ]]; then
  echo "⚠️  有 $MISSING 条界面文字缺少英文/德文翻译，运行 scripts/check_translations.py 查看"
fi
/usr/bin/python3 Localization/make_strings.py "$APP/Contents/Resources"
for f in "$APP"/Contents/Resources/*.lproj/Localizable.strings; do plutil -lint "$f" >/dev/null || { echo "bad strings: $f"; exit 1; }; done
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Orkyn</string>
  <key>CFBundleDisplayName</key><string>Orkyn</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>zh-Hant</string><string>en</string><string>ja</string><string>ko</string><string>de</string><string>fr</string><string>es</string><string>pt-BR</string><string>pt</string><string>ru</string></array>
  <key>CFBundleIdentifier</key><string>com.toolula.ai-photo-edit</string>
  <key>CFBundleExecutable</key><string>Orkyn</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>SUFeedURL</key><string>https://github.com/Luymnfield/Orkyn/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>r2isO/KwSSznuRhicFgu+nPbq2FSvJASGpHh0suHldg=</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>SUAutomaticallyUpdate</key><true/>
  <key>SUEnableSystemProfiling</key><false/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>
  <key>SURequireFeedBundleIdentifier</key><true/>
  <key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
  <key>SUAllowsKeyRotationBeforeExtraction</key><false/>
  <key>SUAllowsPackageUpdates</key><false/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>说话输入：把你说的话变成文字发给助手。</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>说话输入：在本机把语音识别成文字。</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>com.toolula.ai</string>
    <key>CFBundleURLSchemes</key><array><string>toolula</string></array>
  </dict></array>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>照片</string>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array>
      <string>public.image</string><string>public.camera-raw-image</string><string>public.folder</string>
    </array>
  </dict>
  <dict>
    <key>CFBundleTypeName</key><string>Orkyn 对话</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>LSItemContentTypes</key><array><string>com.toolula.chat</string></array>
  </dict></array>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>com.toolula.chat</string>
    <key>UTTypeDescription</key><string>Orkyn 对话</string>
    <key>UTTypeConformsTo</key><array><string>public.plain-text</string><string>public.utf8-plain-text</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>toolulachat</string></array></dict>
  </dict><dict>
    <key>UTTypeIdentifier</key><string>com.toolula.workspace-tab</string>
    <key>UTTypeDescription</key><string>Orkyn 标签页</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  </dict></array>
  <key>NSServices</key><array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>用 Orkyn 总结</string></dict>
      <key>NSMessage</key><string>summarizeFiles</string>
      <key>NSPortName</key><string>Orkyn</string>
      <key>NSSendFileTypes</key><array><string>public.item</string></array>
      <key>NSRequiredContext</key><dict/>
      <key>NSIconName</key><string>NSActionTemplate</string>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>用 Orkyn 修图</string></dict>
      <key>NSMessage</key><string>editPhotos</string>
      <key>NSPortName</key><string>Orkyn</string>
      <key>NSSendFileTypes</key><array><string>public.image</string></array>
      <key>NSRequiredContext</key><dict/>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>用 Orkyn 做成视频</string></dict>
      <key>NSMessage</key><string>videoFromImage</string>
      <key>NSPortName</key><string>Orkyn</string>
      <key>NSSendFileTypes</key><array><string>public.image</string></array>
      <key>NSRequiredContext</key><dict/>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>问 Orkyn</string></dict>
      <key>NSMessage</key><string>askAboutText</string>
      <key>NSPortName</key><string>Orkyn</string>
      <key>NSSendTypes</key><array><string>public.utf8-plain-text</string><string>NSStringPboardType</string></array>
      <key>NSRequiredContext</key><dict/>
    </dict>
  </array>
</dict></plist>
PLIST
# 麦克风、语音识别权限说明在各语言里的写法
while IFS='|' read -r L M S; do
  [[ -z "$L" ]] && continue
  mkdir -p "$APP/Contents/Resources/$L.lproj"
  printf '"NSMicrophoneUsageDescription" = "%s";\n"NSSpeechRecognitionUsageDescription" = "%s";\n' "$M" "$S" > "$APP/Contents/Resources/$L.lproj/InfoPlist.strings"
done <<'USAGE'
en|Voice input: turns what you say into text for the assistant.|Voice input: recognizes your speech as text on this Mac.
de|Spracheingabe: wandelt Gesagtes in Text für den Assistenten um.|Spracheingabe: erkennt Sprache auf diesem Mac als Text.
zh-Hant|語音輸入：把你說的話變成文字傳給助手。|語音輸入：在本機把語音辨識成文字。
ja|音声入力：話した内容をテキストにしてアシスタントに送ります。|音声入力：この Mac 上で音声をテキストに変換します。
ko|음성 입력: 말한 내용을 텍스트로 바꿔 어시스턴트에게 보냅니다.|음성 입력: 이 Mac에서 음성을 텍스트로 인식합니다.
fr|Saisie vocale : transforme ce que vous dites en texte pour l'assistant.|Saisie vocale : reconnaît votre voix en texte sur ce Mac.
es|Dictado: convierte lo que dices en texto para el asistente.|Dictado: reconoce tu voz como texto en este Mac.
pt-BR|Entrada por voz: transforma o que você diz em texto para o assistente.|Entrada por voz: reconhece sua fala como texto neste Mac.
pt|Entrada por voz: transforma o que você diz em texto para o assistente.|Entrada por voz: reconhece sua fala como texto neste Mac.
ru|Голосовой ввод: превращает сказанное в текст для ассистента.|Голосовой ввод: распознаёт речь в текст на этом Mac.
USAGE
# 服务菜单 (访达右键) 在各语言里的名字
while IFS='|' read -r L S1 S2 S3 S4; do
  [[ -z "$L" ]] && continue
  mkdir -p "$APP/Contents/Resources/$L.lproj"
  printf '"用 Orkyn 总结" = "%s";\n"用 Orkyn 修图" = "%s";\n"用 Orkyn 做成视频" = "%s";\n"问 Orkyn" = "%s";\n' "$S1" "$S2" "$S3" "$S4" > "$APP/Contents/Resources/$L.lproj/ServicesMenu.strings"
done <<'SERVICES'
en|Summarize with Orkyn|Edit with Orkyn|Make a Video with Orkyn|Ask Orkyn
de|Mit Orkyn zusammenfassen|Mit Orkyn bearbeiten|Mit Orkyn als Video|Orkyn fragen
zh-Hant|用 Orkyn 摘要|用 Orkyn 修圖|用 Orkyn 製作影片|問 Orkyn
ja|Orkynで要約|Orkynで編集|Orkynでビデオを作成|Orkynに質問
ko|Orkyn로 요약|Orkyn로 편집|Orkyn로 비디오 만들기|Orkyn에게 묻기
fr|Résumer avec Orkyn|Modifier avec Orkyn|Créer une vidéo avec Orkyn|Demander à Orkyn
es|Resumir con Orkyn|Editar con Orkyn|Crear un video con Orkyn|Preguntar a Orkyn
pt-BR|Resumir com o Orkyn|Editar com o Orkyn|Criar vídeo com o Orkyn|Perguntar ao Orkyn
pt|Resumir com o Orkyn|Editar com o Orkyn|Criar vídeo com o Orkyn|Perguntar ao Orkyn
ru|Кратко с Orkyn|Изменить в Orkyn|Создать видео в Orkyn|Спросить Orkyn
SERVICES
# 快捷指令动作的元数据 (AppIntents): swift build 已经导出了编译器的常量信息 (.swiftconstvalues), 用它生成 Metadata.appintents
INT=.build/intents; mkdir -p $INT
CV=$(find $SCRATCH -name 'ToolulaAI*.swiftconstvalues' -newer Sources/ToolulaAI/Intents.swift 2>/dev/null | head -1)
[[ -z "$CV" ]] && CV=$(find $SCRATCH -name 'ToolulaAI*.swiftconstvalues' 2>/dev/null | head -1)
if [[ -n "$CV" ]]; then
  ls "$PWD"/Sources/ToolulaAI/*.swift > $INT/src.txt
  echo "$PWD/$CV" > $INT/cv.txt
  xcrun appintentsmetadataprocessor --output "$APP/Contents/Resources" --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
    --module-name ToolulaAI --sdk-root "$(xcrun --show-sdk-path)" --xcode-version "$(xcodebuild -version | tail -1 | awk '{print $3}')" --platform-family macOS \
    --deployment-target 14.0 --target-triple arm64-apple-macos14.0 --source-file-list $INT/src.txt --swift-const-vals-list $INT/cv.txt \
    --binary-file "$APP/Contents/MacOS/Orkyn" --no-app-shortcuts-localization --force > $INT/processor.log 2>&1 \
    && echo "快捷指令动作: $(ls "$APP/Contents/Resources/Metadata.appintents" | tr '\n' ' ')" \
    || { echo "⚠️  快捷指令元数据生成失败，见 $INT/processor.log"; tail -3 $INT/processor.log; }
else
  echo "⚠️  没找到编译器导出的常量信息，快捷指令动作不可用"
fi
if (( BETA )); then
  # 自己的名字和标识; 链接、文件类型、右键服务和自动更新都留给正式版
  P="$APP/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string com.toolula.orkyn.beta "$P"
  plutil -replace CFBundleName -string "Orkyn Beta" "$P"
  plutil -replace CFBundleDisplayName -string "Orkyn Beta" "$P"
  plutil -replace OrkynBeta -bool true "$P"
  for K in SUFeedURL SUEnableAutomaticChecks SUAutomaticallyUpdate CFBundleURLTypes CFBundleDocumentTypes UTExportedTypeDeclarations.0 NSServices; do plutil -remove $K "$P"; done
  # 只去掉对话文件类型; 标签页的拖放类型要留着, 没声明就拖不动
fi
SIGN_ID="-"
if security find-certificate -c "Toolula Local Signing" >/dev/null 2>&1; then SIGN_ID="Toolula Local Signing"; fi
codesign --force -s "$SIGN_ID" "$APP/Contents/MacOS/toolula"
if (( SELFTEST || BETA )); then
  # 自测版和测试版不带小组件 (避免和正式版的小组件重复注册)
  codesign --force -s "$SIGN_ID" "$APP"
  echo "signed with: $SIGN_ID"
  echo "built: $APP"
  exit 0
fi
# 桌面小组件 (WidgetKit 扩展): 单独编译, 放进 PlugIns, 必须开沙盒
WX="$APP/Contents/PlugIns/ToolulaWidget.appex"
mkdir -p "$WX/Contents/MacOS" "$WX/Contents/Resources" .build/widget
xcrun swiftc -sdk "$(xcrun --show-sdk-path)" -target arm64-apple-macos14.0 -O -application-extension -parse-as-library \
  -module-name ToolulaWidget Widget/ToolulaWidget.swift -Xlinker -e -Xlinker _NSExtensionMain -o .build/widget/ToolulaWidget
cp .build/widget/ToolulaWidget "$WX/Contents/MacOS/ToolulaWidget"
sips -Z 128 Resources/toolula_ai_icon.png --out "$WX/Contents/Resources/logo.png" >/dev/null
/usr/bin/python3 Localization/make_strings.py "$WX/Contents/Resources" >/dev/null
cat > "$WX/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Orkyn</string>
  <key>CFBundleDisplayName</key><string>Orkyn</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>zh-Hant</string><string>en</string><string>ja</string><string>ko</string><string>de</string><string>fr</string><string>es</string><string>pt-BR</string><string>pt</string><string>ru</string></array>
  <key>CFBundleIdentifier</key><string>com.toolula.ai-photo-edit.widget</string>
  <key>CFBundleExecutable</key><string>ToolulaWidget</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSExtension</key><dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
  </dict>
</dict></plist>
PLIST
cat > .build/widget/widget.entitlements <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>
ENT
# 有本地签名证书就用它：签名要求固定不变，更新后不用重新授权「辅助功能」等权限 (SIGN_ID 在上面检测)
codesign --force -s "$SIGN_ID" --entitlements .build/widget/widget.entitlements "$WX"
codesign --force -s "$SIGN_ID" "$APP"
echo "signed with: $SIGN_ID"
echo "built: $APP"
