#!/usr/bin/env bash
# UserPromptSubmit hook: ユーザーの判断軸を依頼の文脈に差し込む。
#
# 差し込む中身はこのリポ（公開）には置かない。マシンのローカルにだけある
#   ~/.claude/private/judgment-axes.md
# を読み、hookSpecificOutput.additionalContext として出すだけ。
# ファイルが無い・読めない・大きすぎる・jq が無い、のどれでも何も出さず exit 0（fail-open。依頼の送信を止めない）。
#
# 該当する依頼かどうかの判定はしない（キーワード判定は取りこぼしが多いため）。使うかは Claude が見分ける。
#
# 全文を出すのは、セッションの 1 回目の依頼と、そのあと JUDGMENT_AXES_REFRESH 回ごとだけ。
# あいだの依頼には 1 行だけ出す（毎回全文を出すと、長いセッションで同じ文面が何十回も文脈に積まれるため。
# 2026-12 の実測: 7 日で 2,398 回、1 セッション最大 144 回）。
# 1 行の中身は ~/.claude/private/judgment-axes-short.md があればそれ、無ければ全文の場所を指す汎用の 1 行。
# 何回目かは <状態ディレクトリ>/<session_id> に数えて持つ。session_id が取れない・数えられないときは
# 毎回全文を出す（数え損ねて全文が一度も出ない、を避ける）。
#
# 環境変数（テスト用）:
#   JUDGMENT_AXES_FILE        差し込む元ファイル（既定: ~/.claude/private/judgment-axes.md）
#   JUDGMENT_AXES_SHORT_FILE  あいだの依頼に出す 1 行（既定: ~/.claude/private/judgment-axes-short.md）
#   JUDGMENT_AXES_MAX         上限バイト数。超えたら出さない（既定: 4096）
#   JUDGMENT_AXES_REFRESH     全文を出し直す間隔（既定: 20。1 なら毎回全文）
#   JUDGMENT_AXES_STATE_DIR   回数を持つディレクトリ（既定: ~/.claude/state/judgment-axes）
#   HOOKS_ERROR_LOG           fail-open の痕跡ログ（既定: ~/.claude/hooks-error.log）

AXES_FILE="${JUDGMENT_AXES_FILE:-${HOME}/.claude/private/judgment-axes.md}"
SHORT_FILE="${JUDGMENT_AXES_SHORT_FILE:-${HOME}/.claude/private/judgment-axes-short.md}"
MAX_BYTES="${JUDGMENT_AXES_MAX:-4096}"
REFRESH="${JUDGMENT_AXES_REFRESH:-20}"
STATE_DIR="${JUDGMENT_AXES_STATE_DIR:-${HOME}/.claude/state/judgment-axes}"
HOOKS_ERROR_LOG="${HOOKS_ERROR_LOG:-${HOME}/.claude/hooks-error.log}"
# 数値でない上限は [ -gt ] がエラーで偽になり、上限なしで出てしまうので既定に戻す
case "${MAX_BYTES}" in
    ''|*[!0-9]*) MAX_BYTES=4096 ;;
esac
# 桁が多すぎる上限も [ -gt ] がエラーで偽になり、上限なしで出てしまうので既定に戻す
[ "${#MAX_BYTES}" -le 9 ] || MAX_BYTES=4096
# 数値でない間隔・0 は剰余の計算が壊れるので既定に戻す（先頭の 0 は 8 進と読まれるので落とす）
case "${REFRESH}" in
    ''|*[!0-9]*) REFRESH=20 ;;
esac
# 桁が多すぎる値は算術展開が溢れるので既定に戻す
[ "${#REFRESH}" -le 6 ] || REFRESH=20
REFRESH="$((10#${REFRESH}))"
[ "${REFRESH}" -gt 0 ] || REFRESH=20

log_error() {
    echo "$(date '+%Y-%m-%dT%H:%M:%S%z') inject-judgment-axes.sh: ${1}" >> "${HOOKS_ERROR_LOG}" 2>/dev/null || true
}

# stdin（hook の入力 JSON）は session_id を取るのに使う。読めなくても続ける
input="$(cat 2>/dev/null || true)"

# ファイルが無いマシン（私用 Mac 等）は正常系なので痕跡を残さない
[ -f "${AXES_FILE}" ] || exit 0

if [ ! -r "${AXES_FILE}" ]; then
    log_error "読めない: ${AXES_FILE}"
    exit 0
fi

size="$(wc -c < "${AXES_FILE}" 2>/dev/null | tr -d ' ')"
case "${size}" in
    ''|*[!0-9]*) log_error "サイズが取れない: ${AXES_FILE}"; exit 0 ;;
esac
[ "${size}" -gt 0 ] || exit 0
if [ "${size}" -gt "${MAX_BYTES}" ]; then
    log_error "上限 ${MAX_BYTES} バイトを超えたので出さない（${size} バイト）: ${AXES_FILE}"
    exit 0
fi

if ! command -v jq >/dev/null 2>&1; then
    log_error "jq が無い"
    exit 0
fi

# --- このセッションで何回目の依頼か数える。数えられなければ mode=full のまま（毎回全文）---
mode="full"
sid="$(printf '%s' "${input}" | jq -r '.session_id // empty' 2>/dev/null)"
case "${sid}" in
    ''|*[!A-Za-z0-9_-]*) sid="" ;;
esac
if [ -n "${sid}" ] && [ "${#sid}" -le 128 ]; then
    state_file="${STATE_DIR}/${sid}"
    prev=0
    if [ -f "${state_file}" ]; then
        prev="$(head -n 1 "${state_file}" 2>/dev/null | tr -d ' \n')"
        case "${prev}" in
            ''|*[!0-9]*) prev=0 ;;
        esac
        # 桁が多すぎる値は算術展開が溢れるので数え直す
        [ "${#prev}" -le 9 ] || prev=0
        prev="$((10#${prev}))"
    fi
    count="$((prev + 1))"
    if mkdir -p "${STATE_DIR}" 2>/dev/null && printf '%s\n' "${count}" 2>/dev/null >| "${state_file}"; then
        if [ "$(( (count - 1) % REFRESH ))" -ne 0 ]; then
            mode="short"
        fi
        # 終わったセッションの分を溜めない。走らせるのはセッションの 1 回目だけ
        if [ "${count}" -eq 1 ]; then
            find "${STATE_DIR}" -type f -mtime +7 -delete 2>/dev/null || true
        fi
    else
        log_error "回数を書けないので全文を出す: ${state_file}"
    fi
fi

if [ "${mode}" = "short" ]; then
    short_size=""
    if [ -f "${SHORT_FILE}" ] && [ -r "${SHORT_FILE}" ]; then
        short_size="$(wc -c < "${SHORT_FILE}" 2>/dev/null | tr -d ' ')"
    fi
    case "${short_size}" in
        ''|*[!0-9]*) short_size=0 ;;
    esac
    if [ "${short_size}" -gt "${MAX_BYTES}" ]; then
        log_error "上限 ${MAX_BYTES} バイトを超えたので汎用の 1 行を出す（${short_size} バイト）: ${SHORT_FILE}"
    fi
    if [ "${short_size}" -gt 0 ] && [ "${short_size}" -le "${MAX_BYTES}" ]; then
        out="$(jq -n --rawfile ctx "${SHORT_FILE}" \
            '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $ctx}}' 2>/dev/null)"
    else
        out="$(jq -n --arg path "${AXES_FILE}" \
            '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: ("判断軸（全文はこのセッションの前の依頼に差し込み済み）: 人に出す文面を作る・進め方ややる／やらないを決める依頼なら、その全文に沿って出す。全文が文脈に見当たらなければ、先に " + $path + " を読む。どちらでもなければ無視する。")}}' 2>/dev/null)"
    fi
else
    out="$(jq -n --rawfile ctx "${AXES_FILE}" \
        '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $ctx}}' 2>/dev/null)"
fi
if [ -z "${out}" ]; then
    log_error "jq で組み立てられない: ${AXES_FILE}"
    # 何も出せなかった回を数えたままにしない（全文が一度も出ないまま、次から 1 行だけになるのを避ける）
    if [ -n "${state_file:-}" ]; then
        rm -f "${state_file}" 2>/dev/null || true
    fi
    exit 0
fi

printf '%s\n' "${out}"
exit 0
