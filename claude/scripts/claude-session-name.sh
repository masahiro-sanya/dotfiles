#!/bin/bash
# claude-session-name: 新しく開く Claude セッションに付ける、使われていない名前 <prefix>-<N> を 1 つ出す
# （.zshrc の claude 関数と herdr-open-session.sh の両方から呼ぶ。番号の選び方をここ 1 か所にそろえる）
#
# 使い方: claude-session-name.sh [--strict] [--prefix <名前>] <ディレクトリ>
#   --strict を付けると、herdr の agents 欄を読めないとき（herdr・jq が無い・失敗・形が違う・打ち切り）に
#   名前を出さず exit 1 で止める（herdr-open-session.sh 用。/rename した名前はそこにしか出ないため）
#   --prefix を省くと、主チェックアウトの名前（worktree でもリポ名）を使う
#   git リポの外なら、ディレクトリの名前を使う
#
# 次のどれかに当たる番号は使わず、空いている最小の番号を選ぶ。
#   1. ~/.claude/sessions/<pid>.json のうち、pid の claude が生きているものの name
#      （--resume で再開したセッションは、名前がプロセスの引数に出ずここにしか無い）
#   2. herdr の agents 欄の名前（/rename した名前は 1 に反映されず、こちらに出る）
#   3. 実行中プロセスの引数の `-n <名前>` / `--name <名前>`
#   4. 引き継ぎファイル handoff-<名前>.md が残っている番号（閉じたセッションの引き継ぎを上書きしないため）
#   5. 回した依頼のファイル ~/.claude/session-requests/<名前>.md が残っている番号
#
# 設計方針:
# - 読めない出どころ（herdr が動いていない・jq が無い等）は飛ばし、残りで判定を続ける
#   （1 つ読めないだけで名前を出せなくなると、claude をただ開くこともできなくなるため）。--strict のときだけ herdr を読めなければ止める
# - herdr agent list は HERDR_TIMEOUT_SEC 秒で打ち切る（固まった herdr で claude の起動まで止めない）
# - 名前を出すだけで予約はしない。同時に開いた 2 つが同じ番号を取り合うことは防げない
#   （herdr-open-session.sh は依頼ファイルを noclobber で書いて取り合いを止める）
# - macOS 標準 bash 3.2 互換で書く

set -u

# 呼び出し元の PATH を優先する（テストの偽コマンドを先に引くため）。足りない環境のために後ろへ足す
export PATH="${PATH}:/opt/homebrew/bin:/usr/local/bin"

MAX_N=999
# herdr agent list の打ち切り秒数（herdr が固まっても claude の起動を止めないため）
HERDR_TIMEOUT_SEC="${CLAUDE_SESSION_NAME_HERDR_TIMEOUT:-5}"

usage() {
    echo "usage: $(basename "$0") [--strict] [--prefix <name>] <dir>" >&2
    exit 2
}

# shellcheck source=lib-timeout.sh
. "$(dirname "$0")/lib-timeout.sh" || {
    echo "claude-session-name: lib-timeout.sh を読めない（$(dirname "$0")）" >&2
    exit 1
}

_strict=0
_prefix=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --strict) _strict=1; shift ;;
        --prefix) [ "$#" -ge 2 ] || usage; _prefix="$2"; shift 2 ;;
        *) break ;;
    esac
done
[ "$#" -eq 1 ] || usage
_dir="$1"

# 引き継ぎファイルの置き場は、主チェックアウトのパスから決まる（worktree でも同じ memory を使う）
_main=""
_top="$(git -C "${_dir}" rev-parse --show-toplevel 2>/dev/null)" \
    && _common="$(git -C "${_top}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && _main="$(dirname "${_common}")"
[ -n "${_main}" ] || _main="$(cd "${_dir}" 2>/dev/null && pwd -P)" || _main="${_dir}"
[ -n "${_prefix}" ] || _prefix="$(basename "${_main}")"
_mem="${HOME}/.claude/projects/$(printf '%s' "${_main}" | sed 's/[^A-Za-z0-9]/-/g')/memory"
_req_dir="${HOME}/.claude/session-requests"

# 使用中の名前を 1 行 1 つで出す
# （$( ) の中に case を直に書くと bash 3.2 が読めないので関数にする）
used_names() {
    local _f _pid _nm
    # 1. 生きている claude のセッションファイル
    if command -v jq >/dev/null 2>&1; then
        for _f in "${HOME}"/.claude/sessions/*.json; do
            [ -f "${_f}" ] || continue
            read -r _pid _nm <<EOF
$(jq -r '"\(.pid // "")\t\(.name // "")"' "${_f}" 2>/dev/null)
EOF
            case "${_pid}" in ''|*[!0-9]*) continue ;; esac
            [ -n "${_nm}" ] || continue
            kill -0 "${_pid}" 2>/dev/null || continue
            # pid が使い回されて別のプロセスになっていたら数えない
            # （npm で入れた claude は comm が node になる。数えすぎても番号が 1 つ飛ぶだけなので node も数える）
            case "$(ps -o comm= -p "${_pid}" 2>/dev/null)" in
                *claude*|node|*/node) printf '%s\n' "${_nm}" ;;
            esac
        done
    fi
    # 2. herdr の agents 欄（読めたかどうかは呼び出し側で先に確かめてある）
    [ -n "${_titles}" ] && printf '%s\n' "${_titles}"
    # 3. プロセスの引数
    ps -axo command= 2>/dev/null | awk '{
        for (i = 1; i <= NF; i++) {
            if (($i == "-n" || $i == "--name") && i < NF) print $(i + 1)
            else if (substr($i, 1, 7) == "--name=") print substr($i, 8)
        }
    }'
}

# herdr の agents 欄の名前を 1 行 1 つで出す。読めなければ 1 を返す
herdr_titles() {
    local _out
    command -v herdr >/dev/null 2>&1 || return 1
    command -v jq >/dev/null 2>&1 || return 1
    _out="$(run_with_timeout "${HERDR_TIMEOUT_SEC}" herdr agent list 2>/dev/null)" || return 1
    printf '%s' "${_out}" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 || return 1
    printf '%s' "${_out}" | jq -r '.result.agents[] | .terminal_title_stripped // empty'
}

if ! _titles="$(herdr_titles)"; then
    if [ "${_strict}" -eq 1 ]; then
        echo "claude-session-name: herdr agent list を読めない（--strict なので名前を出さない）" >&2
        exit 1
    fi
    _titles=""
fi
_used="$(used_names)"

_n=1
while [ "${_n}" -le "${MAX_N}" ]; do
    _name="${_prefix}-${_n}"
    if ! printf '%s\n' "${_used}" | grep -qxF -- "${_name}" \
        && [ ! -e "${_mem}/handoff-${_name}.md" ] \
        && [ ! -e "${_req_dir}/${_name}.md" ]; then
        printf '%s\n' "${_name}"
        exit 0
    fi
    _n=$((_n + 1))
done
echo "claude-session-name: 空いている名前が見つからない: ${_prefix}-1〜${MAX_N}" >&2
exit 1
