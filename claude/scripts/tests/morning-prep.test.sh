#!/usr/bin/env bash
# claude/scripts/morning-prep.sh の回帰テスト（bats 不要・macOS bash 3.2 互換）
# 使い方: bash claude/scripts/tests/morning-prep.test.sh
# HOME を一時ディレクトリにし、偽の claude / osascript を PATH の先頭に置いて走らせる。
# 本物の claude・ネットワーク・本物の $HOME には触れない。

set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/morning-prep.sh"
TMP_ROOT="$(mktemp -d)"
trap 'command rm -rf "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  NG: $1"; }

# グローバルの git 設定に依存しない
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.invalid
export GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.invalid
export GIT_TERMINAL_PROMPT=0

# --- 偽コマンド ---
FAKE_BIN="${TMP_ROOT}/bin"
mkdir -p "${FAKE_BIN}"
# claude: update / plugin marketplace update は成功。plugin update <名前> は
# ${FAKE_DIR}/<名前>.out を出力し、${FAKE_DIR}/<名前>.rc の終了コード（無ければ 0）で終わる
cat > "${FAKE_BIN}/claude" <<'FAKE'
#!/bin/bash
case "$1" in
    --version) echo "0.0.0-fake" ;;
    update) echo "up to date" ;;
    plugin)
        case "$2" in
            marketplace) exit 0 ;;
            update)
                f="${FAKE_DIR}/$3"
                [ -f "${f}.out" ] && cat "${f}.out"
                rc=0
                [ -f "${f}.rc" ] && rc="$(cat "${f}.rc")"
                exit "${rc}"
                ;;
        esac
        ;;
esac
exit 0
FAKE
# osascript: 通知の本文を ${NOTIFY_FILE} に残すだけ（本物の通知を出さない）
cat > "${FAKE_BIN}/osascript" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >> "${NOTIFY_FILE}"
exit 0
FAKE
chmod +x "${FAKE_BIN}/claude" "${FAKE_BIN}/osascript"

# --- シナリオごとの環境 ---
CASE_N=0
new_case() {
    CASE_N=$((CASE_N + 1))
    CASE_DIR="${TMP_ROOT}/case${CASE_N}"
    export HOME="${CASE_DIR}/home"
    export FAKE_DIR="${CASE_DIR}/fake"
    export NOTIFY_FILE="${CASE_DIR}/notify.txt"
    export MORNING_PREP_PATH_PREFIX="${FAKE_BIN}"
    export MORNING_PREP_REPOS_FILE="${CASE_DIR}/repos.txt"
    export MORNING_PREP_MARKETPLACES_FILE="${CASE_DIR}/marketplaces.txt"
    LOG="${HOME}/.claude/morning-prep.log"
    mkdir -p "${HOME}/.claude/plugins" "${FAKE_DIR}"
    : > "${NOTIFY_FILE}"
}

run_prep() {
    "${BASH}" "${SCRIPT}" > "${CASE_DIR}/stdout.txt" 2>&1
}

log_has() { grep -qF -- "$1" "${LOG}"; }
log_lacks() { ! grep -qF -- "$1" "${LOG}"; }
notify_has() { grep -qF -- "$1" "${NOTIFY_FILE}"; }
# problems: の行に文字列が載っていないこと
problems_lack() { ! grep -F "problems:" "${LOG}" | grep -qF -- "$1"; }

check() {
    # check <説明> <コマンド...>
    local desc="$1"
    shift
    if "$@"; then pass "${desc}"; else fail "${desc}"; fi
}

# installed_plugins.json を作る: write_plugins <plugin@market>...
write_plugins() {
    local entries="" p
    for p in "$@"; do
        [ -n "${entries}" ] && entries="${entries},"
        entries="${entries}\"${p}\":[{\"scope\":\"user\"}]"
    done
    printf '{"plugins":{%s}}\n' "${entries}" > "${HOME}/.claude/plugins/installed_plugins.json"
}

# pull 用リポ: setup_repo <ディレクトリ>
# <dir>/clone を作り、上流（<dir>/bare.git）をそのあと 1 コミット先へ進める（push は使わず fetch で進める）
setup_repo() {
    local d="$1"
    mkdir -p "${d}"
    git init -q -b main "${d}/seed"
    echo one > "${d}/seed/tracked.txt"
    git -C "${d}/seed" add tracked.txt
    git -C "${d}/seed" commit -q -m init
    git clone -q --bare "${d}/seed" "${d}/bare.git"
    git clone -q "${d}/bare.git" "${d}/clone"
    echo two > "${d}/seed/new-from-upstream.txt"
    git -C "${d}/seed" add new-from-upstream.txt
    git -C "${d}/seed" commit -q -m upstream
    git -C "${d}/bare.git" fetch -q "${d}/seed" main:main
}

echo "== morning-prep.sh: pull =="

# 1. 未追跡ファイルだけ → pull が走る
new_case
setup_repo "${CASE_DIR}/r"
echo untracked > "${CASE_DIR}/r/clone/memo.txt"
echo "${CASE_DIR}/r/clone" > "${MORNING_PREP_REPOS_FILE}"
run_prep
check "未追跡のみ: SKIP にならない" log_lacks "pull: SKIP"
check "未追跡のみ: pull OK" log_has "clone pull: OK"
check "未追跡のみ: 上流の変更が取り込まれる" test -f "${CASE_DIR}/r/clone/new-from-upstream.txt"
check "未追跡のみ: 問題として記録されない" log_lacks "problems:"

# 2. 追跡ファイルに未コミットの変更 → SKIP・問題として記録
new_case
setup_repo "${CASE_DIR}/r"
echo changed > "${CASE_DIR}/r/clone/tracked.txt"
echo "${CASE_DIR}/r/clone" > "${MORNING_PREP_REPOS_FILE}"
run_prep
check "追跡の変更あり: SKIP" log_has "clone pull: SKIP (working tree が dirty)"
check "追跡の変更あり: pull しない" test ! -f "${CASE_DIR}/r/clone/new-from-upstream.txt"
check "追跡の変更あり: 問題として記録" log_has "problems: clone が未コミット変更ありで pull 停止中"
check "追跡の変更あり: 通知される" notify_has "pull 停止中"

# 2b. stage 済みの変更も dirty
new_case
setup_repo "${CASE_DIR}/r"
echo staged > "${CASE_DIR}/r/clone/tracked.txt"
git -C "${CASE_DIR}/r/clone" add tracked.txt
echo "${CASE_DIR}/r/clone" > "${MORNING_PREP_REPOS_FILE}"
run_prep
check "stage 済み: SKIP" log_has "clone pull: SKIP (working tree が dirty)"

echo "== morning-prep.sh: plugin update =="

# 3. not found → 配布元に無い（FAILED にも問題にもならない）。エスケープ有り・無しの両形
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@demo-market" "plugin-b@demo-market" "plugin-c@demo-market"
printf '%s\n' '{"command":"update","outcome":"failed","message":"Plugin \"plugin-a\" not found"}' \
    '✘ Failed to update plugin "plugin-a@demo-market": Plugin "plugin-a" not found' > "${FAKE_DIR}/plugin-a@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-a@demo-market.rc"
echo 'updated' > "${FAKE_DIR}/plugin-b@demo-market.out"
printf '%s\n' '✘ Failed to update plugin "plugin-c@demo-market": Plugin "plugin-c" not found' > "${FAKE_DIR}/plugin-c@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-c@demo-market.rc"
run_prep
check "not found: SKIP (配布元に無い) をログに書く" log_has "plugin update plugin-a@demo-market: SKIP (配布元に無い)"
check "not found: エスケープ無しの形も同じ扱い" log_has "plugin update plugin-c@demo-market: SKIP (配布元に無い)"
check "not found: FAILED を記録しない" log_lacks "FAILED"
check "not found: 締めに配布元に無い一覧と uninstall の案内" log_has "配布元に無い: plugin-a plugin-c（claude plugin uninstall で外せる）"
check "not found: 他は OK 件数に数える" log_has "plugin update demo-market: OK 1 件、配布元に無い:"
check "not found: 問題として記録しない" log_lacks "problems:"
check "not found: 通知しない" test ! -s "${NOTIFY_FILE}"

# 4. 別の理由の失敗 → 今までどおり FAILED・問題
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@demo-market" "plugin-b@demo-market"
echo 'network unreachable' > "${FAKE_DIR}/plugin-a@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-a@demo-market.rc"
echo 'updated' > "${FAKE_DIR}/plugin-b@demo-market.out"
run_prep
check "別の失敗: FAILED を記録" log_has "plugin update plugin-a@demo-market: FAILED 失敗(rc=1)"
check "別の失敗: 配布元に無い扱いにしない" log_lacks "配布元に無い"
check "別の失敗: 問題として記録" log_has "problems: plugin update demo-market 未更新: plugin-a(失敗(rc=1))"

# 4b. 失敗と not found が混ざる → 失敗だけが問題
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@demo-market" "plugin-b@demo-market"
echo 'network unreachable' > "${FAKE_DIR}/plugin-a@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-a@demo-market.rc"
echo 'Plugin "plugin-b" not found' > "${FAKE_DIR}/plugin-b@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-b@demo-market.rc"
run_prep
check "混在: 失敗は問題に載る" log_has "problems: plugin update demo-market 未更新: plugin-a(失敗(rc=1))"
check "混在: 消えた分は問題に載らない" problems_lack "plugin-b"
check "混在: 消えた分はログに残る" log_has "配布元に無い: plugin-b"

# 5. not found しか無い → 「対象 0 件」にならない
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@demo-market"
echo 'Plugin "plugin-a" not found' > "${FAKE_DIR}/plugin-a@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-a@demo-market.rc"
run_prep
check "消えた分のみ: 対象 0 件にならない" log_lacks "対象 0 件"
check "消えた分のみ: 配布元に無いをログに残す" log_has "配布元に無い: plugin-a"
check "消えた分のみ: 問題として記録しない" log_lacks "problems:"

# 5b. 対象が本当に 0 件なら従来どおり問題
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@other-market"
run_prep
check "本当に 0 件: 問題として記録" log_has "problems: plugin update demo-market の対象が 0 件"

# 5c. 打ち切り（rc=137）は、出力に not found があっても消えた扱いにしない
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@demo-market"
echo 'Plugin "plugin-a" not found' > "${FAKE_DIR}/plugin-a@demo-market.out"
echo 137 > "${FAKE_DIR}/plugin-a@demo-market.rc"
run_prep
check "打ち切り: 配布元に無い扱いにしない" log_lacks "SKIP (配布元に無い)"
check "打ち切り: 問題として記録" log_has "problems: plugin update demo-market 未更新: plugin-a(打ち切り"

# 5d. 別のプラグインが見つからないという文言は、消えた扱いにしない
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@demo-market"
echo 'Plugin "some-dependency" not found' > "${FAKE_DIR}/plugin-a@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-a@demo-market.rc"
run_prep
check "別名の not found: 配布元に無い扱いにしない" log_lacks "配布元に無い"
check "別名の not found: 問題として記録" log_has "problems: plugin update demo-market 未更新: plugin-a(失敗(rc=1))"

# 5e. <名前>@<マーケットプレイス> の形で出ても同じ扱い
new_case
echo demo-market > "${MORNING_PREP_MARKETPLACES_FILE}"
write_plugins "plugin-a@demo-market"
echo 'Plugin "plugin-a@demo-market" not found' > "${FAKE_DIR}/plugin-a@demo-market.out"
echo 1 > "${FAKE_DIR}/plugin-a@demo-market.rc"
run_prep
check "完全名の not found: 配布元に無い扱い" log_has "plugin update plugin-a@demo-market: SKIP (配布元に無い)"
check "完全名の not found: 問題として記録しない" log_lacks "problems:"

echo ""
echo "PASS: ${PASS}  FAIL: ${FAIL}"
[ "${FAIL}" -eq 0 ]
