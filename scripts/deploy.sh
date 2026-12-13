#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="Nodio"
CASK="nodio"
APP_REPO="its-ash/nodio"
TAP_REPO="its-ash/homebrew-tap"
PLIST="VoxType/Info.plist"
APP="$ROOT/build/Nodio.app"
TAP="${TAP:-$ROOT/../homebrew-tap}"
LLM_URL="${LLM_URL:-http://127.0.0.1:9694/v1/chat/completions}"
LLM_MODEL="${LLM_MODEL:-router/text}"
EXPLICIT_VERSION="${VERSION:-}"

die() { echo "deploy: $*" >&2; exit 1; }

for tool in git gh swift make curl python3 hdiutil /usr/libexec/PlistBuddy; do
  command -v "$tool" >/dev/null || die "$tool is not installed"
done
gh auth status >/dev/null 2>&1 || die "gh CLI is not authenticated"
[[ -d "$TAP/.git" && -x "$TAP/scripts/release.sh" ]] || die "homebrew-tap not found at $TAP"

git checkout main

tag_exists() {
  local v="$1"
  git rev-parse -q --verify "refs/tags/v$v" >/dev/null 2>&1 && return 0
  git ls-remote --exit-code --tags origin "refs/tags/v$v" >/dev/null 2>&1 && return 0
  git -C "$TAP" ls-remote --exit-code --tags origin "refs/tags/nodio-v$v" >/dev/null 2>&1 && return 0
  return 1
}

CURRENT="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")"

if [[ -n "$EXPLICIT_VERSION" ]]; then
  [[ "$EXPLICIT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "bad VERSION: $EXPLICIT_VERSION"
  ! tag_exists "$EXPLICIT_VERSION" || die "v$EXPLICIT_VERSION already exists"
  TARGET="$EXPLICIT_VERSION"
else
  TARGET="$CURRENT"
  while tag_exists "$TARGET"; do
    TARGET="$(echo "$TARGET" | awk -F. '{printf "%d.%d.%d", $1, $2, $3 + 1}')"
  done
fi

WORK="$(mktemp -d)"
COMMITTED=0
cp "$PLIST" "$WORK/Info.plist"
cleanup() {
  if [[ "$COMMITTED" -eq 0 ]]; then
    git reset -q 2>/dev/null || true
    cp "$WORK/Info.plist" "$ROOT/$PLIST"
    echo "deploy: stopped; restored $PLIST" >&2
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [[ "$TARGET" != "$CURRENT" ]]; then
  NEXT_BUILD=$((BUILD_NUM + 1))
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TARGET" -c "Set :CFBundleVersion $NEXT_BUILD" "$PLIST"
  echo "==> Bumped version: $CURRENT -> $TARGET (build $NEXT_BUILD)"
else
  echo "==> Version: $TARGET"
fi

echo "==> Running tests"
swift test

echo "==> Building release $APP_NAME"
make --no-print-directory build CONFIG=release

echo "==> Building DMG"
DMG="$ROOT/build/$APP_NAME-$TARGET-macos.dmg"
bash dmg/make.sh "$APP" "$DMG"
[[ -f "$DMG" ]] || die "missing DMG: $DMG"

git add -A

ENDPOINT="${LLM_URL%/}"
[[ "$ENDPOINT" == */chat/completions ]] || ENDPOINT="$ENDPOINT/chat/completions"

MSG="$(git diff --cached | python3 -c '
import json, sys, urllib.request
diff = sys.stdin.read()[:12000]
if not diff.strip():
    sys.exit(0)
payload = {
    "model": sys.argv[2],
    "temperature": 0.2,
    "messages": [
        {"role": "system", "content": "Generate one concise conventional commit message for the git diff. Output ONLY the commit message, no quotes, no markdown, no explanation."},
        {"role": "user", "content": diff},
    ],
}
req = urllib.request.Request(sys.argv[1], data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
with urllib.request.urlopen(req, timeout=30) as resp:
    text = json.loads(resp.read())["choices"][0]["message"]["content"].strip()
for line in text.splitlines():
    line = line.strip().strip("\"\x27`")
    if line and not line.startswith("```"):
        print(line)
        break
' "$ENDPOINT" "$LLM_MODEL" 2>/dev/null || true)"

git diff --cached --quiet || git commit -m "${MSG:-chore: release v$TARGET}"
git tag -a "v$TARGET" -m "$APP_NAME v$TARGET"
COMMITTED=1

git push --atomic origin main "v$TARGET"

NOTES=$'Download the DMG, open it, and drag Nodio to Applications. If macOS blocks it, double-click Fix Nodio.terminal or follow Read Me.txt in the DMG.\n\nRequires macOS 13.3+ (Ventura).\nGrant Accessibility and Microphone permissions on first launch. The Whisper model (~574 MB) downloads once on first launch.'

gh release create "nodio-v$TARGET" "$DMG" \
  -R "$TAP_REPO" \
  --title "$APP_NAME $TARGET" \
  --notes "$NOTES"

gh release create "v$TARGET" "$DMG" \
  -R "$APP_REPO" \
  --title "$APP_NAME $TARGET" \
  --notes "$NOTES" \
  --latest

(
  cd "$TAP"
  git pull --ff-only -q
  scripts/release.sh "$CASK" "$TARGET" "$DMG"
  git add "Casks/$CASK.rb"
  git diff --cached --quiet || git commit -m "$CASK $TARGET"
  git push origin main
)

rm -f "$DMG"
echo "==> Deployed $APP_NAME v$TARGET"
