#!/usr/bin/env bash
# sync-macos.sh — авто-синк main → macos-port + релиз DMG (pre-release).
# Триггер: хук pre-push на refs/heads/main (или ручной запуск).
# Правила:
#  - macOS-релиз ВСЕГДА --prerelease (Latest принадлежит Android-APK);
#  - сборка в отдельном detached worktree — рабочее дерево основной ветки
#    не трогается и не переключается между ветками;
#  - конфликт слияния = стоп: merge откатывается (--abort), состояние в
#    worktree не остаётся, лог в ~/pn-macos-sync.log, релиз не создаётся.
set -euo pipefail
BASE="${PN_REPO:-$HOME/workspace/PersonalNotes}"
WT="${PN_MACOS_WT:-$HOME/workspace/.pn-macos-wt}"
LOCK="${TMPDIR:-/tmp}/pn-macos-sync.lock"
LOG="${PN_MACOS_LOG:-$HOME/pn-macos-sync.log}"
exec >>"$LOG" 2>&1
echo "===== sync-macos $(date -u +%FT%TZ) ====="

# одна копия за раз
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "SKIP: другой sync-macos уже работает ($LOCK)"; exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

cd "$BASE"
git fetch origin --quiet

# detached worktree на актуальном origin/macos-port (без блокировки ветки)
if [ ! -d "$WT/.git" ] && [ ! -f "$WT/.git" ]; then
  git worktree add --detach "$WT" origin/macos-port
fi
git -C "$WT" checkout --detach --force origin/macos-port
git -C "$WT" clean -fdq

LAST_MAC=$(git -C "$WT" tag --list 'v*-macos' --sort=-v:refname | head -1)
if ! git -C "$WT" merge -m "merge main $(git rev-parse --short origin/main) (auto-sync)" origin/main; then
  git -C "$WT" merge --abort || true
  echo "FAIL: конфликт слияния main→macos-port — нужен ручной разбор"
  exit 1
fi

if ! git -C "$WT" diff --quiet "${LAST_MAC:-origin/main}" HEAD -- client/lib client/pubspec.yaml; then
  CHANGED=1
else
  CHANGED=0
fi
VER=$(grep '^version:' "$WT/client/pubspec.yaml" | sed 's/^version: *\([0-9.]*\).*/\1/')
TAG="v${VER}-macos"
if [ "$CHANGED" = "0" ] || gh release view "$TAG" -R mikkato/PersonalNotes >/dev/null 2>&1; then
  echo "SKIP: client/lib без изменений с $LAST_MAC или $TAG уже опубликован"
  git -C "$WT" push origin HEAD:macos-port --quiet || true
  exit 0
fi

echo "BUILD: $TAG (main с $LAST_MAC)"
# изменения main с прошлого macOS-релиза → в notes
{
  echo "Автоматический macOS-порт ${VER} (из main; синк $(date -u +%FT%TZ))."
  echo
  echo "## Изменения против ${LAST_MAC:-прошлого macOS-релиза}"
  git -C "$WT" log --no-merges --pretty='- %s' "${LAST_MAC}..HEAD" -- client/lib | head -30
  echo
  echo "## Установка"
  echo "1. Открыть DMG, перетащить \`personalnotes.app\` в Applications (поверх версии — данные на месте)."
  echo "2. Подпись самоподписанная (\`PersonalNotes Dev\`): правая кнопка → «Открыть», либо"
  echo "   \`xattr -dr com.apple.quarantine /Applications/personalnotes.app\`."
} > "/tmp/rel-${TAG}.md"

cd "$WT/client"
flutter pub get >/dev/null
flutter build macos --release 2>&1 | tail -1
APP="build/macos/Build/Products/Release/personalnotes.app"
codesign --force --deep --sign "PersonalNotes Dev" "$APP"
DMG="$WT/personalnotes-${VER}-macos.dmg"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "PersonalNotes ${VER}" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"
codesign --force --sign "PersonalNotes Dev" "$DMG"
SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)
SIZE=$(stat -f %z "$DMG")
printf '\n## Файл\n`%s` (arm64, macOS 11+), %s байт\nSHA-256: `%s`\n' "$(basename "$DMG")" "$SIZE" "$SHA" >> "/tmp/rel-${TAG}.md"

git -C "$WT" push origin HEAD:macos-port
gh release create "$TAG" -R mikkato/PersonalNotes \
  --title "PersonalNotes ${VER} (macOS)" --prerelease --notes-file "/tmp/rel-${TAG}.md"
gh release upload "$TAG" "$DMG" -R mikkato/PersonalNotes --clobber
# контроль: Latest обязан остаться за Android
curl -s https://api.github.com/repos/mikkato/PersonalNotes/releases/latest \
  | python3 -c "import json,sys; d=json.load(sys.stdin); print('LATEST:',d['tag_name'])"
echo "DONE: $TAG sha=$SHA size=$SIZE"
