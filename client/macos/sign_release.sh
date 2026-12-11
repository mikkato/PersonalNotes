#!/bin/bash
# macOS-порт: переподпись release-сборки стабильным самоподписанным сертификатом
# "PersonalNotes Dev" (вместо ad-hoc "-"). Ad-hoc подпись меняется на каждой
# сборке → keychain ACL считает приложение новым чужаком и при каждом
# обращении к flutter_secure_storage требует пароль ("flutter security").
# Один раз стабильная подпись = диалог не появляется.
# Xcode не даёт указать произвольную личность без development team, поэтому
# собираем как обычно (CODE_SIGN_IDENTITY="-") и дописываем здесь.
set -euo pipefail
ID="PersonalNotes Dev"
APP="$(cd "$(dirname "$0")/../build/macos/Build/Products/Release" && pwd)/personalnotes.app"
[ -d "$APP" ] || { echo "нет сборки: $APP (сначала flutter build macos --release)"; exit 1; }
for f in "$APP/Contents/Frameworks/"*.framework; do
  codesign --force -s "$ID" "$f" >/dev/null 2>&1 || true
done
codesign --force -s "$ID" \
  --entitlements "$(dirname "$0")/Runner/Release.entitlements" \
  "$APP"
codesign --verify --deep "$APP" && echo "SIGN-OK: $APP"
