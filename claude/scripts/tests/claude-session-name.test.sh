#!/usr/bin/env bash
# claude/scripts/claude-session-name.sh の回帰テスト（bats 不要・macOS bash 3.2 互換）
# 使い方: bash claude/scripts/tests/claude-session-name.test.sh
# HOME を一時ディレクトリにし、偽の herdr / ps を PATH の先頭に置いて走らせる。
# 本物のセッション・herdr・本物の $HOME には触れない。

set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/claude-session-name.sh"
TMP_ROOT="$(cd "$(mktemp -d)" && pwd -P)"
trap 'command rm -rf "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  NG: $1"; }

export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.invalid
export GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.invalid

command -v jq >/dev/null 2>&1 || { echo "jq が無い"; exit 1; }

# --- 偽コマンド ---
# herdr: ${FAKE_DIR}/herdr.json を agent list の出力にする。${FAKE_DIR}/herdr.fail があれば失敗する
# ps: `-o comm= -p <pid>` は ${FAKE_DIR}/comm-<pid> の中身（無ければ zsh）、`-axo command=` は ${FAKE_DIR}/ps.txt
FAKE_BIN="${TMP_ROOT}/bin"
FAKE_DIR="${TMP_ROOT}/fake"
export FAKE_DIR
mkdir -p "${FAKE_BIN}" "${FAKE_DIR}"
cat > "${FAKE_BIN}/herdr" <<'FAKE'
#!/bin/bash
[ -e "${FAKE_DIR}/herdr.fail" ] && exit 1
[ -e "${FAKE_DIR}/herdr.hang" ] && sleep 30
if [ "$1 $2" = "agent list" ]; then
    if [ -f "${FAKE_DIR}/herdr.json" ]; then cat "${FAKE_DIR}/herdr.json"; else echo '{"result":{"agents":[]}}'; fi
    exit 0
fi
exit 1
FAKE
cat > "${FAKE_BIN}/ps" <<'FAKE'
#!/bin/bash
case "$*" in
    "-o comm= -p "*)
        if [ -f "${FAKE_DIR}/comm-$4" ]; then cat "${FAKE_DIR}/comm-$4"; else echo zsh; fi ;;
    "-axo command=")
        [ -f "${FAKE_DIR}/ps.txt" ] && cat "${FAKE_DIR}/ps.txt" ;;
esac
exit 0
FAKE
chmod +x "${FAKE_BIN}/herdr" "${FAKE_BIN}/ps"
export PATH="${FAKE_BIN}:${PATH}"

export HOME="${TMP_ROOT}/home"
REPO="${TMP_ROOT}/src/myrepo"
mkdir -p "${REPO}"
git -C "${REPO}" init -q
git -C "${REPO}" commit -q --allow-empty -m init
WT="${TMP_ROOT}/src/worktrees/myrepo-wt1"
git -C "${REPO}" worktree add -q "${WT}" -b wt-branch
MEM="${HOME}/.claude/projects/$(printf '%s' "${REPO}" | sed 's/[^A-Za-z0-9]/-/g')/memory"
SESS="${HOME}/.claude/sessions"
REQ="${HOME}/.claude/session-requests"

# 生きている pid（このテスト自身）と、終わった pid
LIVE_PID=$$
sleep 0 &
DEAD_PID=$!
wait "${DEAD_PID}"

reset() {
    command rm -rf "${HOME}" "${FAKE_DIR}"
    mkdir -p "${MEM}" "${SESS}" "${REQ}" "${FAKE_DIR}"
}
session() { # <pid> <name>
    printf '{"pid":%s,"name":"%s","kind":"interactive"}\n' "$1" "$2" > "${SESS}/$1.json"
}
check() { # <説明> <期待> <引数...>
    local desc="$1" want="$2" got
    shift 2
    got="$(bash "${SCRIPT}" "$@" 2>/dev/null)"
    if [ "${got}" = "${want}" ]; then pass "${desc}"; else fail "${desc}（期待 ${want} / 実際 ${got:-空}）"; fi
}

echo "claude-session-name.sh"

reset
check "何も使われていなければ 1" myrepo-1 "${REPO}"

reset
session "${LIVE_PID}" myrepo-1
echo claude > "${FAKE_DIR}/comm-${LIVE_PID}"
check "--resume で再開したセッション（名前がセッションファイルにだけある）を避ける" myrepo-2 "${REPO}"

reset
session "${DEAD_PID}" myrepo-1
echo claude > "${FAKE_DIR}/comm-${DEAD_PID}"
check "終わったセッションのファイルは数えない" myrepo-1 "${REPO}"

reset
session "${LIVE_PID}" myrepo-1
check "pid が claude 以外に使い回されていたら数えない" myrepo-1 "${REPO}"

reset
echo '{"result":{"agents":[{"terminal_title_stripped":"myrepo-1"},{"terminal_title_stripped":"myrepo-2"}]}}' > "${FAKE_DIR}/herdr.json"
check "/rename した名前（herdr の欄にだけある）を避ける" myrepo-3 "${REPO}"

reset
printf '%s\n' "claude -n myrepo-1 --model opus" "claude --name=myrepo-2" "claude --name myrepo-3" > "${FAKE_DIR}/ps.txt"
check "プロセスの引数の -n / --name / --name= を避ける" myrepo-4 "${REPO}"

reset
printf '%s\n' "claude -n myrepo-10" > "${FAKE_DIR}/ps.txt"
check "myrepo-10 を myrepo-1 と取り違えない" myrepo-1 "${REPO}"

reset
: > "${MEM}/handoff-myrepo-1.md"
check "引き継ぎファイルが残るだけの番号は使い直す" myrepo-1 "${REPO}"

# 閉じた -4 を開き直すと -6 になっていた形（-2 だけが動いていて、-1・-3・-4・-5 の引き継ぎが残る）
reset
for n in 1 3 4 5; do : > "${MEM}/handoff-myrepo-${n}.md"; done
session "${LIVE_PID}" myrepo-2
echo claude > "${FAKE_DIR}/comm-${LIVE_PID}"
check "引き継ぎが並んでいても、動いていない最小の番号を使う" myrepo-1 "${REPO}"
printf '%s\n' "claude -n myrepo-1" > "${FAKE_DIR}/ps.txt"
check "動いている番号は飛ばして次の番号を使う" myrepo-3 "${REPO}"

reset
: > "${REQ}/myrepo-1.md"
check "回した依頼のファイルが残る番号を避ける" myrepo-2 "${REPO}"

reset
: > "${REQ}/myrepo-1.md"
check "worktree でも主チェックアウトの名前を使う" myrepo-2 "${WT}"
: > "${REQ}/myrepo-wt1-1.md"
check "--prefix を渡すと、その名前で空きを探す" myrepo-wt1-2 --prefix myrepo-wt1 "${WT}"

reset
: > "${REQ}/myrepo-1.md"
touch "${FAKE_DIR}/herdr.fail"
check "herdr を読めなくても残りの出どころで決める" myrepo-2 "${REPO}"

check_fail() { # <説明> <引数...>  名前を出さず 0 以外で終わること
    local desc="$1" got rc
    shift
    got="$(bash "${SCRIPT}" "$@" 2>/dev/null)"
    rc=$?
    if [ "${rc}" -ne 0 ] && [ -z "${got}" ]; then pass "${desc}"; else fail "${desc}（rc=${rc} / 出力 ${got:-空}）"; fi
}

reset
touch "${FAKE_DIR}/herdr.fail"
check_fail "--strict は herdr を読めなければ名前を出さない" --strict "${REPO}"

reset
echo '{}' > "${FAKE_DIR}/herdr.json"
check_fail "--strict は herdr の出力の形が違えば名前を出さない" --strict "${REPO}"

reset
echo '{"result":{"agents":[{"terminal_title_stripped":"myrepo-1"}]}}' > "${FAKE_DIR}/herdr.json"
check "--strict でも herdr を読めれば決める" myrepo-2 --strict "${REPO}"

reset
touch "${FAKE_DIR}/herdr.hang"
export CLAUDE_SESSION_NAME_HERDR_TIMEOUT=1
check "herdr が固まっても打ち切って決める" myrepo-1 "${REPO}"
check_fail "--strict は herdr が固まったら名前を出さない" --strict "${REPO}"
unset CLAUDE_SESSION_NAME_HERDR_TIMEOUT

reset
session "${LIVE_PID}" myrepo-1
echo node > "${FAKE_DIR}/comm-${LIVE_PID}"
check "npm で入れた claude（comm が node）のセッションも避ける" myrepo-2 "${REPO}"

reset
OUT="${TMP_ROOT}/plain"
mkdir -p "${OUT}"
check "git リポの外ならディレクトリ名を使う" plain-1 "${OUT}"

if bash "${SCRIPT}" >/dev/null 2>&1; then fail "引数なしは失敗する"; else pass "引数なしは失敗する"; fi

echo "結果: ${PASS} ok / ${FAIL} NG"
[ "${FAIL}" -eq 0 ]
