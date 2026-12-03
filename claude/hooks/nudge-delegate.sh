#!/usr/bin/env bash
# Claude Code PreToolUse hook (Slack/Notion の読み取り MCP と Edit|Write|MultiEdit|NotebookEdit)
# main セッションが 1 依頼（prompt_id）の中で読み取り・編集をやりすぎたとき、
# 委譲を促すために 1 依頼につき 1 回だけ止める（exit 2）。出し直せば通る。
# ガードではなく速度を落とす目安。サブエージェント（agent_id 付き）は対象外。

set -u

HOOKS_ERROR_LOG="${HOOKS_ERROR_LOG:-${HOME}/.claude/hooks-error.log}"
log_fail() {
    echo "$(date '+%Y-%m-%dT%H:%M:%S%z') nudge-delegate.sh: $1" >> "${HOOKS_ERROR_LOG}" 2>/dev/null || true
}

GUARD_HITS_LOG="${GUARD_HITS_LOG:-${HOME}/.claude/guard-hits.log}"
log_block() {
    detail="$(printf '%s' "$2" | /usr/bin/tr '\t\n' '  ' | /usr/bin/cut -c1-200)"
    printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" 'nudge-delegate' "$1" "${detail}" \
        >> "${GUARD_HITS_LOG}" 2>/dev/null || true
}

input="$(cat)"

# 生の入力は残さない（診断はバイト数と jq のエラー位置だけ）
jq_get() {
    printf '%s' "${input}" | /usr/bin/jq -r "$1" 2>/dev/null
}
jq_fail() {
    _bytes="$(printf '%s' "${input}" | /usr/bin/wc -c | /usr/bin/tr -d ' ')"
    _jqerr="$(printf '%s' "${input}" | /usr/bin/jq -r '.' 2>&1 1>/dev/null | /usr/bin/tr '\t\n' '  ' | /usr/bin/cut -c1-160)"
    log_fail "jq parse failed (exit $1) bytes=${_bytes} jqerr=[${_jqerr}]"
    exit 0
}

agent_id="$(jq_get '.agent_id // empty')" || jq_fail $?
[ -n "${agent_id}" ] && exit 0
prompt_id="$(jq_get '.prompt_id // empty')" || jq_fail $?
session_id="$(jq_get '.session_id // empty')" || jq_fail $?
[ -z "${prompt_id}" ] && exit 0
[ -z "${session_id}" ] && exit 0
tool_name="$(jq_get '.tool_name // empty')" || jq_fail $?
[ -z "${tool_name}" ] && exit 0

kind=""
key=""
case "${tool_name}" in
    mcp__*slack*__slack_read*|mcp__*slack*__slack_search*|mcp__*slack*__slack_get*|mcp__*slack*__slack_list*)
        kind="read"; key="${tool_name}" ;;
    mcp__*notion*__notion-fetch*|mcp__*notion*__notion-search*|mcp__*notion*__notion-query*|mcp__*notion*__notion-get*|mcp__*notion*__notion-list*|mcp__*notion*__notion-view*|mcp__*notion*__notion-download*|mcp__*notion*__notion-connector-search*|mcp__*notion*__notion-memory-search*)
        kind="read"; key="${tool_name}" ;;
    Edit|Write|MultiEdit|NotebookEdit)
        if [ "${tool_name}" = "NotebookEdit" ]; then
            file_path="$(jq_get '.tool_input.notebook_path // empty')" || jq_fail $?
        else
            file_path="$(jq_get '.tool_input.file_path // empty')" || jq_fail $?
        fi
        [ -z "${file_path}" ] && exit 0
        scratch="$(jq_get '.scratchpad_dir // empty')" || jq_fail $?
        case "${file_path}" in
            *.md|*/.claude/projects/*|*/.claude/pending-cmd/*|*/.claude/plans/*|/tmp/*|/private/tmp/*) exit 0 ;;
        esac
        if [ -n "${scratch}" ]; then
            case "${file_path}" in
                "${scratch}"*) exit 0 ;;
            esac
        fi
        kind="edit"; key="${file_path}" ;;
    *) exit 0 ;;
esac

# --- 状態ファイル ---
state_dir="${DELEGATE_NUDGE_STATE_DIR:-${HOME}/.claude/state/delegate-nudge}"
safe_session="$(printf '%s' "${session_id}" | /usr/bin/tr -c 'A-Za-z0-9_-' '_')"
safe_prompt="$(printf '%s' "${prompt_id}" | /usr/bin/tr -d '\t\n')"
safe_key="$(printf '%s' "${key}" | /usr/bin/tr '\t\n' '  ')"
state_file="${state_dir}/${safe_session}"

if ! mkdir -p "${state_dir}" 2>/dev/null; then
    log_fail "mkdir failed: state dir"
    exit 0
fi
# 7 日より古い状態ファイルを消す（ベストエフォート）
/usr/bin/find "${state_dir}" -type f -mtime +7 -delete 2>/dev/null || true

# 並列のツール呼び出し（1 メッセージで複数の read / edit）で hook も並列に走る。
# 読んで数えて書く間を mkdir のロックで 1 本ずつにする（無いと同じ依頼で何回も止める）。
# 取れなければ止めずに通す（fail-open）。timeout で殺されて残ったロックは 10 秒で古いとみなす。
lock_dir="${state_file}.lock"
_got_lock=0
_try=0
while [ "${_try}" -lt 40 ]; do
    if mkdir "${lock_dir}" 2>/dev/null; then
        _got_lock=1
        break
    fi
    _try=$((_try + 1))
    if [ "${_try}" -eq 1 ]; then
        # BSD（macOS）の stat -f %m、無ければ GNU の stat -c %Y。GNU の stat -f は別の意味で
        # ゴミを出すので、1 つずつ試して数字だけ受け取る（算術エラーで落ちない）
        _lock_mtime="$(/usr/bin/stat -f %m "${lock_dir}" 2>/dev/null)" || _lock_mtime=''
        case "${_lock_mtime}" in ''|*[!0-9]*)
            _lock_mtime="$(stat -c %Y "${lock_dir}" 2>/dev/null)" || _lock_mtime=''
            case "${_lock_mtime}" in ''|*[!0-9]*) _lock_mtime='' ;; esac
            ;;
        esac
        if [ -n "${_lock_mtime}" ] && [ $(( $(date +%s) - _lock_mtime )) -gt 10 ]; then
            rmdir "${lock_dir}" 2>/dev/null || true
            continue
        fi
    fi
    /bin/sleep 0.05
done
if [ "${_got_lock}" -ne 1 ]; then
    log_fail "lock busy: skipped"
    exit 0
fi
trap 'rmdir "${lock_dir}" 2>/dev/null || true' EXIT

# 依頼が変わっていたらリセット
if [ -s "${state_file}" ]; then
    last_prompt="$(/usr/bin/tail -n 1 "${state_file}" 2>/dev/null | /usr/bin/cut -f1)"
    if [ "${last_prompt}" != "${safe_prompt}" ]; then
        if ! : > "${state_file}" 2>/dev/null; then
            log_fail "state reset failed"
            exit 0
        fi
    fi
fi

record() {
    printf '%s\t%s\t%s\n' "${safe_prompt}" "$1" "$2" >> "${state_file}" 2>/dev/null
}

if ! record "${kind}" "${safe_key}"; then
    log_fail "state write failed"
    exit 0
fi

already_nudged() {
    /usr/bin/awk -F '\t' -v k="$1" '$2 == "nudged" && $3 == k { f = 1 } END { exit f ? 0 : 1 }' "${state_file}" 2>/dev/null
}

if [ "${kind}" = "read" ]; then
    reads="$(/usr/bin/awk -F '\t' '$2 == "read" { n++ } END { print n + 0 }' "${state_file}" 2>/dev/null)"
    # 今回の分を記録済みなので、3 回読んだあとの 4 回目 = 記録数 4
    if [ "${reads:-0}" -ge 4 ] && ! already_nudged read; then
        record nudged read || { log_fail "state write failed (nudged)"; exit 0; }
        log_block "delegate-read-nudged" "${tool_name}"
        echo "委譲の目安（CLAUDE.md「作業の委譲先」）: この依頼の中で main が Slack・Notion を 3 回読みました。続けて読むなら、残りは investigator（Sonnet）にまとめて投げてください。読んだ中身は main の文脈に残り、以降の毎ターンで読み直されます。直後に書き込む・あと 1 回で終わるなど自分で読む理由があれば、同じ呼び出しを出し直せば通ります（この依頼の中では以後止めません）。" >&2
        exit 2
    fi
    exit 0
fi

# edit
calls="$(/usr/bin/awk -F '\t' '$2 == "edit" { n++ } END { print n + 0 }' "${state_file}" 2>/dev/null)"
distinct="$(/usr/bin/awk -F '\t' '$2 == "edit" && !seen[$3]++ { n++ } END { print n + 0 }' "${state_file}" 2>/dev/null)"
if { [ "${calls:-0}" -ge 6 ] || [ "${distinct:-0}" -ge 3 ]; } && ! already_nudged edit; then
    record nudged edit || { log_fail "state write failed (nudged)"; exit 0; }
    log_block "delegate-edit-nudged" "${file_path}"
    echo "委譲の目安（CLAUDE.md「作業の委譲先」）: この依頼の中で main がコードを 3 ファイル以上（または 6 回以上）編集しようとしています。仕様が閉じた実装は impl-runner（Sonnet）に回してください。人との相談をはさみながら直す・あと 1 回で終わるなど自分で書く理由があれば、同じ呼び出しを出し直せば通ります（この依頼の中では以後止めません）。" >&2
    exit 2
fi

exit 0
