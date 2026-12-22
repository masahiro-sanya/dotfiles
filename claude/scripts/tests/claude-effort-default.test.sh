#!/usr/bin/env bash
# claude/scripts/claude-effort-default.sh の回帰テスト（bats 不要・macOS bash 3.2 互換）
# 使い方: bash claude/scripts/tests/claude-effort-default.test.sh
# 一時ディレクトリの settings.json だけを書き換える。本物の設定には触れない。

set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/claude-effort-default.sh"
TMP_ROOT="$(cd "$(mktemp -d)" && pwd -P)"
trap 'command rm -rf "${TMP_ROOT}"' EXIT
export HOME="${TMP_ROOT}/home"
mkdir -p "${HOME}/.claude"

command -v jq >/dev/null 2>&1 || { echo "jq が無い"; exit 1; }

PASS=0
FAIL=0
F="${TMP_ROOT}/settings.json"
check() { # <説明> <実際> <期待>
    if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "  ok: $1"; else FAIL=$((FAIL + 1)); echo "  NG: $1（期待 $3 / 実際 $2）"; fi
}
run() { bash "${SCRIPT}" "$@" >/dev/null 2>&1; }

echo "claude-effort-default.sh"

echo '{"env":{"A":"1"}}' > "${F}"
run "${F}"
check "modelSettings が無ければ 4 モデルとも high" "$(jq -c '[.modelSettings[].effortLevel]' "${F}")" '["high","high","high","high"]'
check "ほかの設定は残る" "$(jq -r '.env.A' "${F}")" 1

echo '{"modelSettings":{"claude-opus-5-6":{"effortLevel":"low"},"claude-sonnet-5-6":{"other":1},"claude-old":{"effortLevel":"max"}}}' > "${F}"
run "${F}"
check "/effort で選んだ値は変えない" "$(jq -r '.modelSettings["claude-opus-5-6"].effortLevel' "${F}")" low
check "effort が無いモデルにだけ足し、ほかの項目は残す" "$(jq -c '.modelSettings["claude-sonnet-5-6"]' "${F}")" '{"other":1,"effortLevel":"high"}'
check "一覧に無いモデルは触らない" "$(jq -r '.modelSettings["claude-old"].effortLevel' "${F}")" max

before="$(cksum < "${F}")"
run "${F}"
check "2 回目は書き換えない" "$(cksum < "${F}")" "${before}"

echo '{}' > "${F}"
ln -s "${F}" "${HOME}/.claude/settings.json"
run
check "引数を省くと ~/.claude/settings.json を書く" "$(jq -r '.modelSettings["claude-opus-5-6"].effortLevel' "${F}")" high
check "symlink のまま残る" "$([ -L "${HOME}/.claude/settings.json" ] && echo link)" link

printf '{broken' > "${F}"
run "${F}"
check "壊れた JSON でも exit 0" "$?" 0
check "壊れた JSON は書き換えない" "$(cat "${F}")" '{broken'
: > "${F}"
run "${F}"
check "空のファイルは書き換えない" "$(wc -c < "${F}" | tr -d ' ')" 0
run "${TMP_ROOT}/none.json"
check "ファイルが無くても exit 0 で、作らない" "$?$([ -e "${TMP_ROOT}/none.json" ] && echo made)" 0

# git pull で settings.json が書き換わったあと、post-merge が足し直す
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.invalid
export GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.invalid
SRC="$(cd "$(dirname "${SCRIPT}")/../.." && pwd)"
R="${TMP_ROOT}/repo"
mkdir -p "${R}/claude/scripts" "${R}/.githooks"
cp "${SCRIPT}" "${R}/claude/scripts/"
cp "${SRC}/.githooks/post-merge" "${R}/.githooks/"
echo '{"a":1}' > "${R}/claude/settings.json"
git -C "${R}" init -q
git -C "${R}" config core.hooksPath .githooks
git -C "${R}" add -A && git -C "${R}" commit -q -m 1
git -C "${R}" checkout -q -b next
echo '{"a":2}' > "${R}/claude/settings.json"
git -C "${R}" commit -q -am 2
git -C "${R}" checkout -q -
ln -sf "${R}/claude/settings.json" "${HOME}/.claude/settings.json"
git -C "${R}" merge -q --ff-only next >/dev/null 2>&1
check "merge のあと、更新された設定に effort を足し直す" "$(jq -c '[.a, .modelSettings["claude-opus-5-6"].effortLevel]' "${R}/claude/settings.json")" '[2,"high"]'

echo "結果: ${PASS} ok / ${FAIL} NG"
[ "${FAIL}" -eq 0 ]
