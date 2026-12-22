#!/bin/bash
# claude-effort-default: Claude Code の settings.json で、effort が未設定のモデルだけ high にする（setup.sh から呼ぶ）
#
# 使い方: claude-effort-default.sh [settings.json のパス]   （省くと ~/.claude/settings.json）
#
# 新しいモデルは effort を指定しないと medium で動く。トップレベルの effortLevel は無視され、
# modelSettings.<モデル ID>.effortLevel だけが効く（https://code.claude.com/docs/en/model-config）。
# modelSettings は Claude Code が書く実行時フィールドで、コミット時に git/strip-claude-runtime.sh が落とす。
# だからリポの settings.json には置けず、マシンごとにここで足す。
#
# - 値が入っているモデルは触らない（/effort で選んだ値を残す）
# - symlink を実体ファイルに置き換えないよう、中身だけを書き換える
# - jq が無い・ファイルが無い・JSON として読めないときは、何も書かずに理由を出して exit 0（setup.sh を止めない）
# - 新しいモデルが出たら MODELS に足す
# - macOS 標準 bash 3.2 互換で書く

set -u

MODELS="claude-opus-5-6 claude-sonnet-5-6 claude-haiku-5-5 claude-fable-5-2"
LEVEL="high"

_file="${1:-${HOME}/.claude/settings.json}"

skip() {
    echo "claude-effort-default: $*（effort は変えていない）" >&2
    exit 0
}

command -v jq >/dev/null 2>&1 || skip "jq が無い"
[ -f "${_file}" ] || skip "ファイルが無い: ${_file}"

_new="$(jq --arg models "${MODELS}" --arg level "${LEVEL}" '
    reduce ($models | split(" ")[]) as $m (.;
        if .modelSettings[$m].effortLevel == null then .modelSettings[$m].effortLevel = $level else . end)
' "${_file}" 2>/dev/null)" && [ -n "${_new}" ] || skip "JSON として読めない: ${_file}"

if printf '%s' "${_new}" | jq -e --slurpfile old "${_file}" '. == $old[0]' >/dev/null 2>&1; then
    echo "effort は設定済み"
    exit 0
fi
printf '%s\n' "${_new}" >| "${_file}" || { echo "claude-effort-default: 書き込めない: ${_file}" >&2; exit 1; }
echo "effort が未設定のモデルを ${LEVEL} にした"
