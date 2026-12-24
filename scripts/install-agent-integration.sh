#!/usr/bin/env bash
# Makes the `cliprelay` CLI available to AI coding agents on this Mac:
#   1. symlinks the CLI onto PATH,
#   2. installs the `cliprelay` skill into every agent harness found,
#   3. adds a short always-on rule to each harness's global instructions file.
# Idempotent: re-running updates the managed blocks in place.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${CLIPRELAY_APP:-/Applications/ClipRelay.app}"
TOOL="$APP/Contents/Helpers/cliprelay"
SKILL_SRC="$ROOT_DIR/agent-skills/cliprelay"
BEGIN="<!-- cliprelay:begin (managed by cliprelay/scripts/install-agent-integration.sh) -->"
END="<!-- cliprelay:end -->"

[[ -x "$TOOL" ]] || { echo "Missing $TOOL. Install a ClipRelay build that includes the CLI first." >&2; exit 1; }

# 1. CLI on PATH
link_dir=""
for d in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin"; do
  [[ "$d" == "$HOME"/* ]] && mkdir -p "$d"
  if [[ -w "$d" ]]; then link_dir="$d"; break; fi
done
[[ -n "$link_dir" ]] || { echo "No writable bin directory found" >&2; exit 1; }
ln -sfn "$TOOL" "$link_dir/cliprelay"
echo "CLI:   $link_dir/cliprelay -> $TOOL"

# 2. Skill (one canonical copy, symlinked into each harness's skills dir)
canonical="$HOME/.agents/skills/cliprelay"
mkdir -p "$(dirname "$canonical")"
rm -rf "$canonical"
cp -R "$SKILL_SRC" "$canonical"
echo "Skill: $canonical"
for dir in "$HOME/.claude/skills" "$HOME/.codex/skills" "$HOME/.config/opencode/skills" "$HOME/.pi/agent/skills"; do
  [[ -d "$(dirname "$dir")" ]] || continue
  mkdir -p "$dir"
  ln -sfn "$canonical" "$dir/cliprelay"
  echo "Skill: $dir/cliprelay"
done

# 3. Always-on rule in global instruction files (only for harnesses that are installed)
rule="$BEGIN
## Sending files to my phone
To send any file, folder, screenshot, or text to my Android phone, use the \`cliprelay\` CLI. Never email, upload, or use other channels for this.
- \`cliprelay send <path>...\` sends files/folders (folders are zipped). They arrive in Downloads/ClipRelay on the phone.
- \`cliprelay text \"<text>\"\` puts text on the phone clipboard.
- \`cliprelay status\` shows whether the phone is connected.
It blocks until delivered. Exit 0 means delivered, 2 means the phone is not connected (ask me to open ClipRelay on the phone), 1 means the transfer failed (usually not on the same Wi-Fi). See \`cliprelay --help\` or the \`cliprelay\` skill.
$END"

upsert_rule() {
  local file="$1"
  mkdir -p "$(dirname "$file")"
  touch "$file"
  python3 - "$file" "$BEGIN" "$END" "$rule" <<'PY'
import sys, re
path, begin, end, rule = sys.argv[1:5]
text = open(path).read()
pattern = re.compile(re.escape(begin) + r".*?" + re.escape(end), re.S)
if pattern.search(text):
    text = pattern.sub(lambda _: rule, text)
else:
    text = (text.rstrip("\n") + "\n\n" if text.strip() else "") + rule + "\n"
open(path, "w").write(text)
PY
  echo "Rule:  $file"
}

[[ -d "$HOME/.claude" ]]          && upsert_rule "$HOME/.claude/CLAUDE.md"
[[ -d "$HOME/.codex" ]]           && upsert_rule "$HOME/.codex/AGENTS.md"
[[ -d "$HOME/.pi/agent" ]]        && upsert_rule "$HOME/.pi/agent/AGENTS.md"
[[ -d "$HOME/.config/opencode" ]] && upsert_rule "$HOME/.config/opencode/AGENTS.md"
[[ -d "$HOME/.gemini" ]]          && upsert_rule "$HOME/.gemini/GEMINI.md"

echo "Done. New agent sessions will pick this up; \`cliprelay status\` to check the phone."
