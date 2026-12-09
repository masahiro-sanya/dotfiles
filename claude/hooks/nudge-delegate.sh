#!/usr/bin/env bash
# Claude Code PreToolUse / PostToolUse hook
#  - Slack/Notion の読み取り MCP: PostToolUse で読んだ字数を記録し、PreToolUse で
#    1 依頼（prompt_id）の合計が境目（既定 2 万字、止めたあとはそこから 4 万字ごと）以上なら止める
#  - Edit|Write|MultiEdit|NotebookEdit: 3 ファイル目か 6 回目で止める
#  - Read: 大きいファイル（既定 3 万バイト以上）を範囲指定なしで読むとき、ファイルごとに 1 回止める
# main セッションが読み取り・編集をやりすぎたとき、委譲を促すために止める（exit 2）。
# 出し直せば通る。ガードではなく速度を落とす目安。サブエージェント（agent_id 付き）は対象外。
# PostToolUse では記録だけして必ず exit 0。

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
event="$(jq_get '.hook_event_name // empty')" || jq_fail $?
post=0
[ "${event}" = "PostToolUse" ] && post=1

# 環境変数の数値を検査（数字のみ・0 でない・9 桁以内）。だめなら既定値
num_or_default() {
    _v="$1"
    case "${_v}" in
        ''|*[!0-9]*) printf '%s' "$2"; return ;;
    esac
    if [ "${#_v}" -le 9 ] && [ "${_v}" -gt 0 ]; then
        # 先頭の 0 を落とす（"08" をそのまま $(( )) に入れると 8 進数として読まれて落ちる）
        printf '%s' "$((10#${_v}))"
    else
        printf '%s' "$2"
    fi
}

kind=""
key=""
case "${tool_name}" in
    mcp__*slack*__slack_read*|mcp__*slack*__slack_search*|mcp__*slack*__slack_get*|mcp__*slack*__slack_list*)
        kind="read"; key="${tool_name}" ;;
    mcp__*notion*__notion-fetch*|mcp__*notion*__notion-search*|mcp__*notion*__notion-query*|mcp__*notion*__notion-get*|mcp__*notion*__notion-list*|mcp__*notion*__notion-view*|mcp__*notion*__notion-download*|mcp__*notion*__notion-connector-search*|mcp__*notion*__notion-memory-search*)
        kind="read"; key="${tool_name}" ;;
    Read)
        [ "${post}" -eq 1 ] && exit 0
        file_path="$(jq_get '.tool_input.file_path // empty')" || jq_fail $?
        [ -z "${file_path}" ] && exit 0
        _ranged="$(jq_get '[.tool_input.offset, .tool_input.limit, .tool_input.pages] | map(select(. != null and . != "")) | length')" || jq_fail $?
        [ "${_ranged:-0}" != "0" ] && exit 0
        [ -f "${file_path}" ] || exit 0
        case "${file_path}" in
            */memory/*|*/skills/*|*/CLAUDE.md|*/MEMORY.md|*/.claude/plans/*|*/.claude/pending-cmd/*) exit 0 ;;
        esac
        _ext="$(printf '%s' "${file_path##*.}" | /usr/bin/tr 'A-Z' 'a-z')"
        case "${_ext}" in
            png|jpg|jpeg|gif|webp|pdf|ipynb|svg) exit 0 ;;
        esac
        big_limit="$(num_or_default "${LARGE_READ_NUDGE_BYTES:-}" 30000)"
        file_bytes="$(/usr/bin/wc -c < "${file_path}" 2>/dev/null | /usr/bin/tr -d ' ')"
        case "${file_bytes}" in ''|*[!0-9]*) exit 0 ;; esac
        [ "${file_bytes}" -lt "${big_limit}" ] && exit 0
        kind="bigread"; key="${file_path}" ;;
    Edit|Write|MultiEdit|NotebookEdit)
        [ "${post}" -eq 1 ] && exit 0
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

if [ "${post}" -eq 1 ]; then
    [ "${kind}" = "read" ] || exit 0
    size="$(jq_get '.tool_response
        | def n: if type == "object" and ((.text | type) == "string") then (.text | length) else (tostring | length) end;
          if . == null then 0
          elif type == "string" then length
          elif type == "array" then (map(n) | add // 0)
          elif type == "object" then (if ((.content | type) == "array") then (.content | map(n) | add // 0) else (tostring | length) end)
          else (tostring | length) end')" || size=0
    case "${size}" in ''|*[!0-9]*) size=0 ;; esac
    kind="size"; key="${size}"
fi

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

already_nudged() {
    /usr/bin/awk -F '\t' -v k="$1" '$2 == "nudged" && $3 == k { f = 1 } END { exit f ? 0 : 1 }' "${state_file}" 2>/dev/null
}

if [ "${kind}" = "size" ]; then
    record size "${key}" || log_fail "state write failed (size)"
    exit 0
fi

if [ "${kind}" = "bigread" ]; then
    # awk -v はバックスラッシュを解釈するので、パスは ENVIRON で渡す（\ を含むパスで出し直しが通らなくなる）
    if NUDGE_KEY="${safe_key}" /usr/bin/awk -F '\t' '$2 == "bigread" && $3 == ENVIRON["NUDGE_KEY"] { f = 1 } END { exit f ? 0 : 1 }' "${state_file}" 2>/dev/null; then
        exit 0
    fi
    record bigread "${safe_key}" || { log_fail "state write failed (bigread)"; exit 0; }
    log_block "large-read-nudged" "${file_path}"
    echo "読む量の目安: ${file_path} は約 $((file_bytes / 1000)) KB あり、全文が main の文脈に残って以降の毎ターンで読み直されます。offset / limit で範囲を絞るか、rg で該当行を探してから読んでください。調べものなら investigator / Explore に回せます。全文が要るなら、同じ呼び出しを出し直せば通ります（この依頼の中では、このファイルは以後止めません）。" >&2
    exit 2
fi

if [ "${kind}" = "read" ]; then
    first="$(num_or_default "${DELEGATE_NUDGE_READ_CHARS:-}" 20000)"
    step="$(num_or_default "${DELEGATE_NUDGE_READ_STEP:-}" 40000)"
    chars="$(/usr/bin/awk -F '\t' '$2 == "size" { n += $3 } END { printf "%d", n + 0 }' "${state_file}" 2>/dev/null)"
    case "${chars}" in ''|*[!0-9]*) chars=0 ;; esac
    # 次の境目は「前回止めた時点の合計 + step」。first + 回数 * step にすると、1 回の大きな読み取りや
    # 並列の読み取りで合計が境目をいくつも飛び越えたとき、出し直しが続けて止まる
    last_stop="$(/usr/bin/awk -F '\t' '$2 == "nudged" && $3 == "read" { m = $4 + 0; f = 1 } END { if (f) printf "%d", m }' "${state_file}" 2>/dev/null)"
    case "${last_stop}" in
        '') threshold="${first}" ;;
        *[!0-9]*) exit 0 ;;
        *) threshold=$((last_stop + step)) ;;
    esac
    if [ "${chars}" -ge "${threshold}" ]; then
        record nudged "read	${chars}" || { log_fail "state write failed (nudged)"; exit 0; }
        log_block "delegate-read-nudged" "${tool_name}"
        echo "委譲の目安（CLAUDE.md「作業の委譲先」）: この依頼の中で main が Slack・Notion から約 $(( (chars + 500) / 1000 )) 千字を読みました。続けて読むなら、残りは investigator（Sonnet）にまとめて投げてください。読んだ中身は main の文脈に残り、以降の毎ターンで読み直されます。直後に書き込む・あと 1 回で終わるなど自分で読む理由があれば、同じ呼び出しを出し直せば通ります（次に止めるのは、さらに約 $(( (step + 500) / 1000 )) 千字読んだあとです）。" >&2
        exit 2
    fi
    exit 0
fi

# edit
if ! record "${kind}" "${safe_key}"; then
    log_fail "state write failed"
    exit 0
fi
calls="$(/usr/bin/awk -F '\t' '$2 == "edit" { n++ } END { print n + 0 }' "${state_file}" 2>/dev/null)"
distinct="$(/usr/bin/awk -F '\t' '$2 == "edit" && !seen[$3]++ { n++ } END { print n + 0 }' "${state_file}" 2>/dev/null)"
if { [ "${calls:-0}" -ge 6 ] || [ "${distinct:-0}" -ge 3 ]; } && ! already_nudged edit; then
    record nudged edit || { log_fail "state write failed (nudged)"; exit 0; }
    log_block "delegate-edit-nudged" "${file_path}"
    echo "委譲の目安（CLAUDE.md「作業の委譲先」）: この依頼の中で main がコードを 3 ファイル以上（または 6 回以上）編集しようとしています。仕様が閉じた実装は impl-runner（Sonnet）に回してください。人との相談をはさみながら直す・あと 1 回で終わるなど自分で書く理由があれば、同じ呼び出しを出し直せば通ります（この依頼の中では以後止めません）。" >&2
    exit 2
fi

exit 0
