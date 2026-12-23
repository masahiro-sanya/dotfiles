#!/usr/bin/env bash
# Claude Code PreToolUse hook (Bash / 対人送信系 MCP ツール)
# 「特定の人に呼びかける操作」をブロックし、本文と宛先をユーザーに提示して
# 承認を得てから送らせる。
#
# ブロックする:
#   - GitHub のコメント・レビュー返信（gh pr/issue comment、gh pr review、gh api、GraphQL）
#   - GitHub のレビュー依頼（--add-reviewer / --reviewer / -r）と、自分以外へのアサイン
#   - Slack の送信のうち、本文にメンションを含むもの と DM 宛のもの
#   - Notion のコメント
#   - メール送信
#   - herdr で他ペイン（＝他セッション・他エージェント）へ入力を送り込むもの
#     （herdr agent prompt / send-keys / start、herdr pane send-text / send-keys / run）
# 通す:
#   - 読み取り系すべて（gh pr view / diff、slack_read_*、notion-fetch 等）
#   - herdr の読み取り・表示系（agent list / get / read / wait / explain、pane list / read、
#     workspace・tab の list / get 等）
#   - gh pr create / gh issue create（レビュー依頼フラグを伴わないもの）。ラベルの付け外し
#   - 自分（@me）だけを担当者にするアサイン（他人に通知が飛ばないため）
#   - メンションなしの Slack チャンネル投稿・リアクション・canvas
#   - gh pr/issue comment のうち、本文が bot 宛だけのもの（/review 等のスラッシュコマンド、
#     @claude / @gemini 等の bot メンション）。人に届く呼びかけではないため。
#     人へのメンションが 1 つでも混ざれば従来どおりブロックする。
#     gh pr review（PR 作者宛のレビュー提出）と gh api 経由のレビュー返信は人宛なので例外にしない。
#   - Slack の一斉呼び出しのうち、許可チャンネル × 許可メンション形の組に収まるもの
#     （下の OUTBOUND_SLACK_MENTION_ALLOW_* を参照。既定は空＝全部ブロック）。
#
# 人の確認の挟み方（呼び出し元に合わせて 2 通り）:
#   CLAUDE_GUARD_DECISION=ask（claude/settings.json の hook コマンドが付ける）:
#     permissionDecision:"ask" を返し、Claude Code の確認画面でユーザーが決める。
#     auto モードでも hook の ask は確認画面になる（2026-12-23 に Bash・MCP・Read で実測。
#     「ask は素通りする」は古い版の挙動だった）。
#     このモードで承認マーカーが効くのは、開き直しスクリプト（herdr-restart-sessions.sh）の
#     起動だけ。/morning 手順 10 を確認なしで通すためで、ほかの送信はマーカーでは通らない。
#   未指定（既定）:
#     exit 2 + stderr で止め、承認マーカーがあれば通す。ask を受け付けない呼び出し元（Codex）と、
#     設定の付け忘れを止める側に倒すための既定。
#       touch ~/.claude/outbound-ok   # 承認マーカー（10分有効・1回で消費）。ユーザーの承認を得たときだけ
#       その直後に同じ操作をやり直す

set -u

# fail-open（入力異常で exit 0）する経路の痕跡を残す。ログ失敗で hook 自体は壊さない。
# テスト用に HOOKS_ERROR_LOG で差し替え可。
HOOKS_ERROR_LOG="${HOOKS_ERROR_LOG:-${HOME}/.claude/hooks-error.log}"
log_fail() {
    echo "$(date '+%Y-%m-%dT%H:%M:%S%z') guard-outbound-comms.sh: $1" >> "${HOOKS_ERROR_LOG}" 2>/dev/null || true
}

# jq が入力パースに失敗したときの診断文字列。生データ（コマンド全文＝機密の恐れ）は残さず、
# 入力バイト数と jq のパースエラー位置だけを残す。
diag_input() {
    _bytes="$(printf '%s' "$1" | /usr/bin/wc -c | /usr/bin/tr -d ' ')"
    _jqerr="$(printf '%s' "$1" | /usr/bin/jq -r '.' 2>&1 1>/dev/null | /usr/bin/tr '\t\n' '  ' | /usr/bin/cut -c1-160)"
    printf 'bytes=%s jqerr=[%s]' "${_bytes}" "${_jqerr}"
}

# ブロック／承認バイパスを1行TSVで記録する。誤爆・死物・バイパス乱用を後から追うための
# テレメトリ。ベストエフォート: 記録に失敗してもブロック自体は壊さない。
GUARD_HITS_LOG="${GUARD_HITS_LOG:-${HOME}/.claude/guard-hits.log}"
log_hit() {
    detail="$(printf '%s' "$2" | /usr/bin/tr '\t\n' '  ' | /usr/bin/cut -c1-200)"
    printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" 'guard-outbound-comms' "$1" "${detail}" \
        >> "${GUARD_HITS_LOG}" 2>/dev/null || true
}

# 承認マーカー: ユーザーの承認後に `touch ~/.claude/outbound-ok` で作る。
# 10分以内に作られたものだけ有効で、1回使うと消える（1承認1送信）。
OUTBOUND_OK_MARKER="${OUTBOUND_OK_MARKER:-${HOME}/.claude/outbound-ok}"
OUTBOUND_OK_TTL="${OUTBOUND_OK_TTL:-600}"
GUARD_DECISION="${CLAUDE_GUARD_DECISION:-block}"
consume_marker() {
    [ -f "${OUTBOUND_OK_MARKER}" ] || return 1
    _now="$(date +%s 2>/dev/null || echo 0)"
    # mtime の取り方が BSD(macOS) と GNU(Linux) で違う。GNU stat は -f を
    # --file-system と解釈して %m にマウントポイント（"/" 等）を返し、exit 0 で
    # 成功してしまうので、`||` のフォールバックだけでは拾えない。
    # 数字が返ったかで判定し、駄目ならもう一方を試す。
    _mt="$(/usr/bin/stat -f %m "${OUTBOUND_OK_MARKER}" 2>/dev/null || true)"
    case "${_mt}" in
        ''|*[!0-9]*) _mt="$(/usr/bin/stat -c %Y "${OUTBOUND_OK_MARKER}" 2>/dev/null || echo 0)" ;;
    esac
    /bin/rm -f "${OUTBOUND_OK_MARKER}" 2>/dev/null || true
    case "${_now}${_mt}" in *[!0-9]*|'') return 1 ;; esac
    [ "${_now}" -ge "${_mt}" ] || return 1
    [ $((_now - _mt)) -lt "${OUTBOUND_OK_TTL}" ] || return 1
    return 0
}

# ヒアドキュメント本文を落とす（stdin → stdout）。
# コミットメッセージや PR 本文はコマンドではないのに、tool_input.command には
# 丸ごと入ってくる。判定の grep は行単位に効くので、本文中の "gh pr create" 等の
# 行が実コマンドとして誤検知される（実際に自リポのコミットをブロックした）。
#
# 行ごとに外部コマンドを起動しない（1,000 行を超えるコマンドで hook の制限時間に届くため）。
# 開始行に << が 2 つ以上あるときは、最後の区切り語を取る。
#
# シェルに食わせる本文（`bash <<'EOF'`、`cat <<EOF | sh`）も落とすので、その中の発信は見ない（既知の抜け）。
# 開始行がシェルかどうかを正規表現で見分ける版は、PR の題名にある bash / sh を読み違える誤検知が
# 直すたびに別の形で出たので入れていない。塞ぐなら、開始行を正規表現で近似せず語に分けて読む。
#
# 終端が見つからないまま入力が尽きたら、捨てた行を出し直す。区切り語を読み違えたとき
# （`<<'EOF-1'` を EOF と読む等）に、後ろのコマンドごと検査から外れるのを防ぐ。
_HD_START_RE="^.*(^|[^<])<<-?[[:space:]]*['\"]?([A-Za-z_][A-Za-z0-9_]*)"
strip_heredocs() {
    _delim=''
    # 捨てた行は配列にためる（文字列の連結でためると、行数の 2 乗で遅くなり 4,000 行で制限時間を超える）
    _held=()
    _held_n=0
    while IFS= read -r _line || [ -n "${_line}" ]; do
        if [ -n "${_delim}" ]; then
            # 終端行（<<- 用に先頭タブ/空白を許容）まで本文として捨てる
            _body="${_line#"${_line%%[![:space:]]*}"}"
            if [ "${_body}" = "${_delim}" ]; then
                _delim=''
                _held=()
                _held_n=0
            else
                _held[${_held_n}]="${_line}"
                _held_n=$((_held_n + 1))
            fi
            continue
        fi
        printf '%s\n' "${_line}"
        # <<EOF / <<'EOF' / <<-"EOF" の開始を拾う（herestring <<< は対象外）
        case "${_line}" in
            *'<<'*) ;;
            *) continue ;;
        esac
        if [[ "${_line}" =~ ${_HD_START_RE} ]]; then
            _delim="${BASH_REMATCH[2]}"
        fi
    done
    if [ -n "${_delim}" ] && [ "${_held_n}" -gt 0 ]; then
        printf '%s\n' "${_held[@]}"
    fi
}

# ---- GitHub コメントの bot 宛判定 ----
# レビュー bot を呼ぶだけのコメント（/review、@claude 等）は人への呼びかけではないので通す。
# 許可するハンドルはここだけで定義する。テスト用に env で差し替え可。
OUTBOUND_BOT_HANDLES="${OUTBOUND_BOT_HANDLES:-claude|claude-bot|gemini|gemini-code-assist|codex|copilot|github-actions|coderabbitai|cursor|devin-ai-integration}"

# コマンド文字列から --body / -b の値を取り出す。中身を読めないとき（--body-file、
# コマンド置換、フラグ自体が無い＝エディタ起動）は return 1 で「判定不能」を返し、
# 呼び出し側はブロックに倒す。
gh_comment_body() {
    _c="$1"
    # ファイル渡し（--body-file / -F）は中身が見えない
    printf '%s\n' "${_c}" | /usr/bin/grep -qE '(--body-file|(^|[[:space:]])-F([[:space:]]|=))' && return 1
    # 本文が 2 つ以上（&& で複数コメントを連結など）だと先頭しか見えず、後続を見逃す
    [ "$(printf '%s\n' "${_c}" | /usr/bin/grep -oE '(^|[[:space:]])(--body|-b)([[:space:]]|=)' | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = "1" ] || return 1
    # 引用は 'x' → "x" → 素のトークン の順に試す。負の文字クラスは改行も食うので複数行本文も取れる。
    # 末尾に空白/行末を要求するのが肝: これが無いと "@claude "'cc @alice' のような
    # クォート連結やエスケープ引用符で本文の前半だけを抜き出してしまい、後半の人宛
    # メンションを見落とす（＝バイパスされる）。読み切れない形は下の return 1 に落とす
    _re_sq="(--body|-b)[[:space:]]*=?[[:space:]]*'([^']*)'([[:space:]]|$)"
    _re_dq="(--body|-b)[[:space:]]*=?[[:space:]]*\"([^\"]*)\"([[:space:]]|$)"
    _re_bare="(--body|-b)[[:space:]]*=?[[:space:]]*([^[:space:]'\"]+)([[:space:]]|$)"
    if [[ "${_c}" =~ ${_re_sq} ]]; then
        _body="${BASH_REMATCH[2]}"
    elif [[ "${_c}" =~ ${_re_dq} ]]; then
        _body="${BASH_REMATCH[2]}"
    elif [[ "${_c}" =~ ${_re_bare} ]]; then
        _body="${BASH_REMATCH[2]}"
    else
        return 1
    fi
    # 展開結果が実行時にしか決まらないものは中身を判定できない。
    # $( ${ だけでなく素の $VAR も対象（展開後に人宛メンションが混ざりうる）
    case "${_body}" in *'$'*|*'`'*) return 1 ;; esac
    printf '%s' "${_body}"
    return 0
}

# 本文が bot 宛だけなら return 0。人へのメンションが混ざる／合図が無いときは return 1。
gh_body_is_bot_only() {
    _b="$1"
    [ -n "${_b}" ] || return 1
    # 本文中の @ハンドルを全部拾う。直前がメールアドレスの一部（英数.+-）なら誤爆させない
    _mentions="$(printf '%s\n' "${_b}" \
        | /usr/bin/grep -oE '(^|[^A-Za-z0-9_.+-])@[A-Za-z0-9][A-Za-z0-9-]*' \
        | /usr/bin/sed 's/.*@//')"
    # 1 つでも許可リスト外があれば人宛として扱う
    for _m in ${_mentions}; do
        printf '%s' "${_m}" | /usr/bin/grep -qiE "^(${OUTBOUND_BOT_HANDLES})$" || return 1
    done
    [ -n "${_mentions}" ] && return 0
    # メンションが無い場合は、先頭行がスラッシュコマンド（/review 等）のときだけ bot 宛とみなす。
    # 素の本文（"LGTM" 等）は人が読むコメントなので通さない
    printf '%s\n' "${_b}" | /usr/bin/sed -n '/[^[:space:]]/{p;q;}' \
        | /usr/bin/grep -qE '^[[:space:]]*/[A-Za-z][A-Za-z0-9_-]*([[:space:]]|$)' && return 0
    return 1
}

# アサインの宛先が全部自分（@me）なら return 0。他人が混ざる／値を読み取れないときは return 1。
# --assignee a,b のカンマ区切り・--assignee=x・-a x・-ax・-fa x（真偽フラグと束ねた形）を拾う。
gh_assignees_are_self_only() {
    local _raw _vals _v _found
    _raw="$(printf '%s\n' "${1}" \
        | /usr/bin/grep -oE "(--add-assignee|--assignee)(=|[[:space:]]+)(\"[^\"]*\"|'[^']*'|[^[:space:]|;&]+)|(^|[[:space:]])-[dfwe]*a(=|[[:space:]]*)(\"[^\"]*\"|'[^']*'|[^[:space:]|;&]+)" \
        | /usr/bin/sed -E "s/^[[:space:]]*(--add-assignee|--assignee|-[dfwe]*a)(=|[[:space:]]*)//")"
    # 引用符は値全体を 1 組でくるむ形だけ受ける。"@me,"" alice" のような連結は
    # 空白の手前までしか読めず後半の宛先を見落とすので、判定不能＝止める
    if printf '%s\n' "${_raw}" | /usr/bin/grep -vE "^(\"[^\"]*\"|'[^']*'|[^\"']*)\$" | /usr/bin/grep -q .; then
        return 1
    fi
    _vals="$(printf '%s\n' "${_raw}" | /usr/bin/sed -E "s/[\"']//g" | /usr/bin/tr ',' '\n')"
    # 下の for は glob 展開がかかる。* や ? が @me という名前のファイルに化けないよう先に止める
    case "${_vals}" in *'*'*|*'?'*|*'['*) return 1 ;; esac
    _found=0
    for _v in ${_vals}; do
        [ "${_v}" = "@me" ] || return 1
        _found=1
    done
    [ "${_found}" = 1 ]
}

# ---- 判定: コマンド文字列 ----
# コマンド全文に正規表現をかける小さなヘルパー。判定ルールは全部これ経由で書く。
# コマンド文字列の正規化のしかた（行継続の畳み込み等）を変えるとき、11 か所に散った
# printf|grep を全部直して回る必要をなくすため。1 か所直し忘れたルールは静かに
# 発火しなくなり、通過したコマンドと見分けがつかない。
cmd_matches() {
    printf '%s\n' "${_cmd}" | /usr/bin/grep -qE "$1"
}

# 対人送信なら "分類<TAB>理由" を stdout に出して return 0、非該当は return 1。
# $2 は再帰の深さ。`bash -c '…'` の中身を見に行くときだけ増える（外から渡さない）。
classify_command() {
    local _cmd _depth _inner _hit _cmd_head _wrap _path _cmd_pos _gh_opts _body _gog_flag _gog _gmail _rs_end _restart_hit
    _restart_hit=''
    _depth="${2:-0}"
    _cmd="$(printf '%s\n' "$1" | strip_heredocs)"
    [ -z "${_cmd}" ] && return 1

    # 行継続（\ + 改行）を畳んで 1 行にする。判定の grep は行単位に効くので、畳まないと
    # `herdr \` + 改行 + `  agent prompt …` のように割るだけで判定を跨げてしまう。
    _cmd="$(printf '%s\n' "${_cmd}" | /usr/bin/awk '{ if (sub(/\\$/, "")) printf "%s ", $0; else print }')"
    [ -z "${_cmd}" ] && return 1

    # コマンド位置の gh / gog / herdr だけを見る（echo やコミットメッセージ中の文字列で誤爆させない）。
    # 「コマンド位置」を 3 つの部品で表す。どれか 1 つでも取りこぼすと、実体の手前に
    # 何か挟むだけでガード全体を迂回できる。
    #   _cmd_head: 直前の区切り。パイプ・セミコロン・& のほか、シェルのキーワード
    #              （do / then / else / if / while …）と `{` も区切りとして扱う。
    #              これが無いと `for p in a b; do herdr agent prompt $p x; done` が丸ごと素通りする
    #   _wrap:     変数代入とラッパー語。ラッパーは自分のオプションを取る（`sudo -u me` /
    #              `timeout 30` / `env -i`）ので、続く非区切りトークンも吸収する。
    #              語を 1 つ足すだけの吸収だと、フラグ 1 個で穴が再び開く
    #   _path:     パス付き実行（/opt/homebrew/bin/gh）
    _cmd_head='((^|[|;&({]|\$\(|`)|(^|[[:space:]])(do|then|else|elif|if|while|until|!)[[:space:]])[[:space:]]*'
    _wrap='([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|command|env|exec|nohup|sudo|doas|time|timeout|builtin|nice|ionice|stdbuf|setsid|xargs)([[:space:]]+[^[:space:]|;&]+)*[[:space:]]+'
    _path='([^[:space:]|;&]*/)?'
    _cmd_pos="${_cmd_head}(${_wrap})*${_path}"
    _gh_opts='([[:space:]]+(-R|--repo)[[:space:]]+[^[:space:]]+)?'

    # `bash -lc '…'` のようにシェルでくるまれた形は、中身がクォートの内側にあるため
    # 上の区切りに載らない。クォートを区切りへ昇格させる手もあるが、それをやると
    # 送信を伴わない `git commit -m "gh pr review …"` まで巻き込むうえ、本文が読めなくなって
    # 「bot 宛だけなら通す」例外まで死ぬ（どちらも実際に誤爆した）。
    # 代わりに -c の後ろを取り出し、同じ判定を再帰でかける。内側でも本文の読み取りが
    # そのまま効くので、bot 宛の例外は生きたまま迂回だけを塞げる。
    # シェルのオプションは値を取るもの（-o pipefail）があるため非区切りトークンで受ける。
    if [ "${_depth}" -lt 3 ] && cmd_matches \
        "${_cmd_head}(${_wrap})*${_path}(ba|z|da|k)?sh([[:space:]]+[^[:space:]|;&]+)*[[:space:]]+-[A-Za-z]*c([[:space:]]|$)"; then
        _inner="$(printf '%s\n' "${_cmd}" | /usr/bin/sed -E 's/^.*[[:space:]]-[A-Za-z]*c[[:space:]]+//')"
        _inner="$(printf '%s\n' "${_inner}" | /usr/bin/sed -E 's/^["'"'"']//; s/["'"'"'][[:space:]]*$//')"
        if [ -n "${_inner}" ] && [ "${_inner}" != "${_cmd}" ] \
            && _hit="$(classify_command "${_inner}" "$((_depth + 1))")"; then
            # 開き直しだけは返さずに持っておく（理由は下の開き直しの判定を参照）
            if [ "${_hit%%	*}" = "herdr-restart-sessions" ]; then
                _restart_hit="${_hit}"
            else
                printf '%s\n' "${_hit}"
                return 0
            fi
        fi
    fi

    # gh pr comment / gh issue comment（＝人が読むコメント）
    # 本文が bot 宛だけ（/review 等のスラッシュコマンド、@claude/@gemini 等の bot メンション）なら
    # 人への呼びかけではないので通す。本文を読めないときは判定不能＝ブロックに倒す
    if cmd_matches "${_cmd_pos}gh${_gh_opts}[[:space:]]+(pr|issue)[[:space:]]+comment([[:space:]]|$)"; then
        # 通すときも return せず後続の判定を続ける（&& で他の対人操作を連結されうるため）
        if ! { _body="$(gh_comment_body "${_cmd}")" && gh_body_is_bot_only "${_body}"; }; then
            printf 'gh-pr-issue-write\tレビューコメント・返信です。勝手に返信しないこと。本文をユーザーに提示して承認を得てください。\n'
            return 0
        fi
    fi

    # gh pr review は PR 作者宛のレビュー提出なので bot 宛の例外を作らない
    # gh pr create / gh issue create は自分の成果物の提出で、レビュー依頼フラグが
    # 付かない限り特定の人への呼びかけではないため通す（下の --add-reviewer 判定で拾う）
    if cmd_matches "${_cmd_pos}gh${_gh_opts}[[:space:]]+pr[[:space:]]+review([[:space:]]|$)"; then
        printf 'gh-pr-issue-write\tレビュー提出です。勝手に返信しないこと。本文をユーザーに提示して承認を得てください。\n'
        return 0
    fi

    # gh pr edit --add-reviewer など、他の人を巻き込むフラグ。
    # gh 本体とフラグが同じ行にあることを 1 つの正規表現で要求する（別々の grep を
    # 全体にかけると、離れた行の断片同士が組み合わさって誤爆する）
    # レビュー依頼は値に関係なく止める。-r は gh pr create の短縮形（-ralice のように値を続けて書く形も拾う）。
    # -fr alice のように真偽フラグ（-d / -f / -w / -e）と束ねた形も拾う。
    # -r を見るのは create だけ。gh pr merge -r（--rebase）や gh pr list の短縮形を巻き込まないため
    if cmd_matches \
        "${_cmd_pos}gh${_gh_opts}[[:space:]]+(pr|issue)[[:space:]]+([^|;&]*(--add-reviewer|--reviewer)([[:space:]]|=|$)|([^|;&]*[[:space:]])?create([[:space:]][^|;&]*)?[[:space:]]-[dfwe]*r)"; then
        printf 'gh-request-review\tレビュー依頼は相手に通知が飛びます。誰に依頼するかユーザーに確認してください。\n'
        return 0
    fi

    # アサインは、宛先が全部自分（@me）なら通す。自分を担当者にしても他人に通知は飛ばない。
    # 他人が 1 人でも混ざるか、値を読み取れないときは止める。-a は gh pr/issue create の短縮形なので
    # create のときだけ見る（gh pr list -a は絞り込みの読み取り）。-fa のような束ね書きも拾う
    if cmd_matches \
        "${_cmd_pos}gh${_gh_opts}[[:space:]]+(pr|issue)[[:space:]]+([^|;&]*(--add-assignee|--assignee)([[:space:]]|=|$)|([^|;&]*[[:space:]])?create([[:space:]][^|;&]*)?[[:space:]]-[dfwe]*a)"; then
        if ! gh_assignees_are_self_only "${_cmd}"; then
            printf 'gh-request-review\tアサインは相手に通知が飛びます。自分（@me）以外を担当者にするなら、誰にするかユーザーに確認してください。\n'
            return 0
        fi
    fi

    # gh api でのコメント/レビュー投稿（fix-pr-reviews の replies エンドポイント等）
    if cmd_matches "${_cmd_pos}gh([[:space:]]+[^[:space:]]+)*[[:space:]]+api([[:space:]]|$)"; then
        if cmd_matches '(^|[[:space:]])graphql([[:space:]]|$)'; then
            # GraphQL は query 本文に comments/reviews が普通に出る（読み取りクエリ）ため、
            # エンドポイント名ではなく mutation 名だけで判定する
            if cmd_matches '(addComment|addPullRequestReview|submitPullRequestReview|addDiscussionComment|minimizeComment|requestReviews)'; then
                printf 'gh-api-comment\tGraphQL でコメント／レビューを投稿しようとしています。本文をユーザーに提示して承認を得てください。\n'
                return 0
            fi
        elif cmd_matches '(comments|reviews|replies|/issues/)' \
            && cmd_matches '(-X[[:space:]]*(POST|PATCH|PUT|DELETE)|-{1,2}method[[:space:]]+(POST|PATCH|PUT|DELETE)|(^|[[:space:]])(-f|-F|--field|--raw-field|--input)([[:space:]]|=))'; then
            printf 'gh-api-comment\tgh api でコメント／レビューを投稿しようとしています。本文をユーザーに提示して承認を得てください。\n'
            return 0
        fi
    fi

    # herdr で他ペインへ入力を送り込むもの。相手は別セッションの Claude や Codex で、
    # 送った文字列はそのまま相手の文脈に入って作業を動かす（＝人に呼びかけるのと同じ扱い）。
    # 読み取り（list / get / read / wait / explain）と表示操作（focus / rename）は通す。
    # agent start も対象に含める。既存ペインでエージェントを起こす＝pane run と同じ
    # ペイン書き込み権限で、相手が作業中のものを潰しうるため。
    #
    # herdr とサブコマンドの間は [^|;&]* で受ける。`herdr --session foo agent prompt` のように
    # グローバルオプションが挟まる形を取りこぼさないため。パイプ・セミコロンは跨がないので、
    # `herdr agent list | rg prompt` のような別コマンドまでは巻き込まない。
    # 判定が緩む側（読み取りコマンドを巻き込む）に振れてもブロック＝安全側に倒れる。
    if cmd_matches \
        "${_cmd_pos}herdr[^|;&]*[[:space:]](agent[[:space:]]+(prompt|send-keys|start)|pane[[:space:]]+(send-text|send-keys|run))([[:space:]]|$)"; then
        printf 'herdr-agent-send\t他のセッション／エージェントのペインへ入力を送り込もうとしています。宛先ペインと本文をユーザーに提示して承認を得てください。\n'
        return 0
    fi
    # 中で herdr の送信を束ねて叩くスクリプト（morning の開き直し）。中の herdr はこのガードの
    # 外で走るので、起動そのものを送信として扱う。直接実行のほか、bash / sh / zsh / source に
    # パスを渡す形も見る。構文確認はリダイレクトで渡す（`bash -n < <path>`）。
    # 名前の後ろはクォート・区切りも終端として扱う（`"~/…/herdr-restart-sessions.sh" wA:p1` の形）。
    # シェルの引数は値を取るオプション（`-o pipefail`）もあるので、`<` `>` を含まない語なら何個でも読み飛ばす
    _rs_end='([[:space:]"'"'"';&|)`]|$)'
    if cmd_matches "${_cmd_pos}herdr-restart-sessions(\.sh)?${_rs_end}" \
        || cmd_matches "${_cmd_pos}(bash|sh|zsh|dash|ksh|source|\.)([[:space:]]+[^[:space:]|;&<>]+)*[[:space:]]+${_path}herdr-restart-sessions(\.sh)?${_rs_end}"; then
        # ここでは返さず、ほかの発信が無いことを最後まで見てから返す。この分類だけは確認画面モードでも
        # 承認マーカーで通るので、先に返すと `<開き直し>; <メール送信>` がマーカー 1 つで無確認になる
        _restart_hit="$(printf 'herdr-restart-sessions\t他のセッションのペインを開き直そうとしています（/handoff・/exit・claude の起動を送り込む）。宛先ペインをユーザーに提示して承認を得てください。\n')"
    fi

    # メール送信（gogcli）。gmail には mail / email の別名、トップレベルに `gog send`
    # （gmail send の別名）、下書きの送信（drafts send / post）がある。どれか 1 つでも
    # 漏らすと settings の ask（auto モードでは素通り）しか残らないので、別名まで並べる。
    # Google Workspace CLI（gws）の gmail 送信（API 直叩きの send と +send 等のヘルパー）も同じ扱い。
    # gog とサブコマンドの間、サブコマンド同士の間にはフラグ（値つき可）しか挟まない形だけを見る。
    # 任意のトークンを許すと `gog gmail search mail send` のような検索語や、
    # `gog calendar list && echo mail send` のような別コマンドの引数まで止まる。
    _gog_flag='([[:space:]]+-[^[:space:]|;&]+([[:space:]]+[^-[:space:]|;&][^[:space:]|;&]*)?)*[[:space:]]+'
    _gog="${_cmd_pos}(gog|gogcli(\.sh)?)${_gog_flag}"
    _gmail="${_gog}(gmail|mail|email)${_gog_flag}"
    if cmd_matches "${_gog}send([[:space:]]|$)" \
        || cmd_matches "${_gmail}(send|reply|reply-all|replyall|forward|fwd|autoreply)([[:space:]]|$)" \
        || cmd_matches "${_gmail}(drafts|draft)${_gog_flag}(send|post)([[:space:]]|$)" \
        || cmd_matches "${_cmd_pos}gws[[:space:]]+gmail([[:space:]]+[^[:space:]|;&]+)*[[:space:]]+\+?(send|reply|reply-all|forward)([[:space:]]|$)"; then
        printf 'mail-send\tメール送信です。宛先と本文をユーザーに確認してください。\n'
        return 0
    fi

    # Google Chat への投稿（スペース・DM とも宛先が人）。gws は spaces messages create と +send
    if cmd_matches "${_gog}chat${_gog_flag}(messages|dm)${_gog_flag}(send|create|post)([[:space:]]|$)" \
        || cmd_matches "${_cmd_pos}gws[[:space:]]+chat([[:space:]]+[^[:space:]|;&]+)*[[:space:]]+(messages[[:space:]]+create|\+send)([[:space:]]|$)"; then
        printf 'chat-send\tGoogle Chat への投稿です。宛先と本文をユーザーに確認してください。\n'
        return 0
    fi

    if [ -n "${_restart_hit}" ]; then
        printf '%s\n' "${_restart_hit}"
        return 0
    fi
    return 1
}

# ---- Slack メンションの許可リスト ----
# 障害通知のように「このチャンネルで、この呼びかけ先を叩く」ことが決まっている用途だけを
# 例外にする。既定は両方とも空で、そのときは従来どおりメンションを全部ブロックする。
#   CHANNELS: 許可するチャンネル ID を空白区切り（例 "C0123ABCD C0456EFGH"）
#   MENTIONS: 許可する呼びかけ先を空白区切り（here / channel / everyone / subteam^S0123ABCD）
# 個人宛（<@U…>）と素の @名前 は許可リストに載せられない（載せても無視する）。
# 人を名指しする発信は承認マーカー経由に残すため。
#
# 実値は追跡しないローカルファイルに置く。チャンネル ID とユーザーグループ ID は
# 社内の情報で、dotfiles は公開リポなので設定ファイルに直接書けない。
# 置き場: ~/.claude/outbound-allowlist.env（雛形は claude/outbound-allowlist.env.sample）
# ファイルが無ければ空のまま＝全部ブロックなので、未配置のマシンでは安全側に倒れる。
OUTBOUND_ALLOWLIST_FILE="${OUTBOUND_ALLOWLIST_FILE:-${HOME}/.claude/outbound-allowlist.env}"

# ファイルから KEY の値を 1 つ取り出す。source しないのは、ガード自身が任意コードを
# 実行する経路を持たないようにするため（設定ファイルが乗っ取られてもガードは動く）。
read_allowlist_key() {
    [ -r "${OUTBOUND_ALLOWLIST_FILE}" ] || return 0
    /usr/bin/sed -n -E "s/^[[:space:]]*$1=[\"']?([^\"']*)[\"']?[[:space:]]*\$/\1/p" \
        "${OUTBOUND_ALLOWLIST_FILE}" 2>/dev/null | /usr/bin/tail -1
}

# 環境変数が入っていればそちらを優先する（テストが値を差し替えられるように）。
# 読むのは Slack のメンション判定に入ったときだけ。このフックは全 Bash 呼び出しで
# 走るので、関係ない呼び出しでファイルを開かないようにしている。
OUTBOUND_SLACK_MENTION_ALLOW_CHANNELS="${OUTBOUND_SLACK_MENTION_ALLOW_CHANNELS:-}"
OUTBOUND_SLACK_MENTION_ALLOW_MENTIONS="${OUTBOUND_SLACK_MENTION_ALLOW_MENTIONS:-}"
load_mention_allowlist() {
    [ -n "${OUTBOUND_SLACK_MENTION_ALLOW_CHANNELS}" ] \
        || OUTBOUND_SLACK_MENTION_ALLOW_CHANNELS="$(read_allowlist_key OUTBOUND_SLACK_MENTION_ALLOW_CHANNELS)"
    [ -n "${OUTBOUND_SLACK_MENTION_ALLOW_MENTIONS}" ] \
        || OUTBOUND_SLACK_MENTION_ALLOW_MENTIONS="$(read_allowlist_key OUTBOUND_SLACK_MENTION_ALLOW_MENTIONS)"
}

# 本文中の呼びかけを比較用トークンに正規化して 1 行ずつ返す。
# <@U…> は user、素の @名前 は plain に潰す（どちらも許可リストに載らない＝必ずブロック）。
# 正規化できない形（caret のない <!subteam>、閉じていない <@U… 等）は unknown に落とす。
# これも許可リストに載らないので、判定不能はブロックへ倒れる。
#
# 3 段構えにしているのは、タグの直後に空白なしで続く素の @名前（<!here>@masahiro）を
# 取りこぼさないため。1 パスの grep -oE だとタグを食った直後は行頭でも空白の後でもなく、
# 素の @名前 が 1 つも拾われないまま「検知した分は全部許可リスト内」と誤判定して通ってしまう。
#
# タグとみなすのは <@ か <! で始まり、間に < も > も挟まずに > で閉じたものだけ。
# 「閾値 < 5 のとき @masahiro へ」のような本文の不等号までタグ扱いして消すと、
# その間に挟まれた個人宛が丸ごと検知から消える（ガード全体が無効化される）。
slack_mention_tokens() {
    # 1) 構造化タグをタグ丸ごと（表示名 |@oncall まで）取り出して正規化する
    printf '%s\n' "$1" \
        | /usr/bin/grep -oE '<[@!][^>]*>' \
        | /usr/bin/sed -E \
            -e 's/^<@[A-Z0-9]+(\|[^>]*)?>$/user/' \
            -e 's/^<!subteam\^([A-Za-z0-9]+)(\|[^>]*)?>$/subteam^\1/' \
            -e 's/^<!(here|channel|everyone)(\|[^>]*)?>$/\1/' \
            -e 's/^<[@!].*>$/unknown/'
    # 2) 閉じ括弧のない書きかけのタグ（<!here 障害です）も呼びかけとみなす。
    #    正規化できない＝許可リストと突き合わせられないので unknown に落としてブロックへ倒す
    printf '%s\n' "$1" \
        | /usr/bin/sed -E 's/<[@!][^<>]*>//g' \
        | /usr/bin/grep -oE '<[@!]' \
        | /usr/bin/sed -E 's/^.*$/unknown/'
    # 3) タグを空白へ潰した残りから素の @名前 を拾う。@ の直前が英数と ._- のときは
    #    メールアドレスのローカル部とみなして拾わない（a@example.com を誤爆させない）。
    #    @ の後ろは英数に限らない。「@田中さん」のような日本語の呼びかけも対象にするため、
    #    空白と記号だけを除く（_ は Slack の表示名に使われるので拾う側に残す）
    printf '%s\n' "$1" \
        | /usr/bin/sed -E 's/<[@!][^<>]*>/ /g' \
        | /usr/bin/grep -oE '(^|[^A-Za-z0-9._-])@([^[:space:][:punct:]]|_)' \
        | /usr/bin/sed -E 's/^.*@.*$/plain/'
}

# 許可リストに収まるなら return 0。$1=channel_id $2=slack_mention_tokens の出力
# 本文ではなくトークンを受け取るのは、呼び出し側の検知とここの判定を同じ 1 回の
# 正規化結果で行い、「検知はしたがトークン化できず素通り」という食い違いを作らないため。
slack_mention_allowed() {
    _sma_ch="$1"
    _sma_toks="$2"
    load_mention_allowlist
    [ -n "${OUTBOUND_SLACK_MENTION_ALLOW_CHANNELS}" ] || return 1
    [ -n "${OUTBOUND_SLACK_MENTION_ALLOW_MENTIONS}" ] || return 1
    [ -n "${_sma_toks}" ] || return 1

    _sma_chan_ok=1
    # glob は止める。形の検査だけでは、C* や h* がカレントディレクトリの C0XXXX・here 等の
    # ファイル名に展開されたときに許可側へ倒れるのを防げない
    case "$-" in *f*) _sma_glob_was_off=1 ;; *) _sma_glob_was_off=0; set -f ;; esac
    _sma_ret=0
    for _sma_c in ${OUTBOUND_SLACK_MENTION_ALLOW_CHANNELS}; do
        # チャンネル ID の形をしていない項目は無視する（設定ミスで許可側に倒れないように）
        printf '%s' "${_sma_c}" | /usr/bin/grep -qE '^C[A-Z0-9]{4,}$' || continue
        [ "${_sma_c}" = "${_sma_ch}" ] && _sma_chan_ok=0
    done
    [ "${_sma_chan_ok}" = 0 ] || _sma_ret=1

    # 1 つでも許可リスト外があれば全体をブロックする（@here と個人宛の混在を通さない）
    if [ "${_sma_ret}" = 0 ]; then
        for _sma_t in ${_sma_toks}; do
            _sma_tok_ok=1
            for _sma_a in ${OUTBOUND_SLACK_MENTION_ALLOW_MENTIONS}; do
                # 許可リストに user / plain / unknown 等を書かれても効かせない
                printf '%s' "${_sma_a}" \
                    | /usr/bin/grep -qE '^(here|channel|everyone|subteam\^[A-Za-z0-9]+)$' || continue
                [ "${_sma_t}" = "${_sma_a}" ] && _sma_tok_ok=0
            done
            [ "${_sma_tok_ok}" = 0 ] || { _sma_ret=1; break; }
        done
    fi
    [ "${_sma_glob_was_off}" = 1 ] || set +f
    [ "${_sma_ret}" = 0 ] || return 1

    # 緩めた分がどこで使われたかを追えるように、通した回も記録する
    log_hit 'slack-mention-allowlisted' "channel=${_sma_ch}"
    return 0
}

# ---- 自分宛ての DM ----
# 自分のユーザー ID（U…）と、自分宛ての DM チャンネル ID（D…）を空白区切りで置く。
# 自分宛ての DM は他人に届かないので、送信・下書き・予約を承認なしで通す。
# 他人の ID を書くとその人への DM が素通りするので、雛形にも自分の分だけと書く。
# 実値はメンションの許可リストと同じローカルファイルに置く（公開リポに社内 ID を載せない）。
OUTBOUND_SLACK_SELF_DM="${OUTBOUND_SLACK_SELF_DM:-}"

# 自分宛ての DM なら return 0。$1=channel_id
slack_self_dm() {
    [ -n "${OUTBOUND_SLACK_SELF_DM}" ] \
        || OUTBOUND_SLACK_SELF_DM="$(read_allowlist_key OUTBOUND_SLACK_SELF_DM)"
    [ -n "${OUTBOUND_SLACK_SELF_DM}" ] || return 1
    # 未クォート展開で空白区切りにするが、glob は止める。止めないと D* のような項目が
    # カレントディレクトリの D0OTHER1 等のファイル名に展開され、形の検査も通って
    # 他人宛ての DM が素通りする
    _ssd_ok=1
    case "$-" in *f*) _ssd_glob_was_off=1 ;; *) _ssd_glob_was_off=0; set -f ;; esac
    for _ssd in ${OUTBOUND_SLACK_SELF_DM}; do
        # DM の宛先の形をしていない項目は無視する（* や C… の書き間違いで、
        # チャンネル投稿まで素通りさせないため）
        printf '%s' "${_ssd}" | /usr/bin/grep -qE '^[UWD][A-Z0-9]{4,}$' || continue
        [ "${_ssd}" = "$1" ] && _ssd_ok=0
    done
    [ "${_ssd_glob_was_off}" = 1 ] || set +f
    return "${_ssd_ok}"
}

# ---- 判定: MCP ツール ----
# plugin 名を含むプレフィックスは環境で変わりうるので mcp__.*<service>.*__ で受ける。
# $1=ツール名 $2=hook への入力 JSON 全体
classify_mcp() {
    _tool="$1"
    _in="$2"

    if printf '%s\n' "${_tool}" | /usr/bin/grep -qE '^mcp__.*slack.*__slack_(send_message|send_message_draft|schedule_message)$'; then
        # DM 判定: channel_id にユーザー ID（U/W 始まり）や DM チャンネル ID（D 始まり）を
        # 渡すと本人への直接送信になる。チャンネル ID（C 始まり）は対象外。
        _chan="$(printf '%s' "${_in}" | /usr/bin/jq -r '.tool_input.channel_id // empty' 2>/dev/null)"
        # メンション判定: 本文キー名（message）に依存すると、キーが変わったとき
        # メンション付きが素通りする＝送信側に倒れる。tool_input 内の全文字列を対象にする。
        _text="$(printf '%s' "${_in}" | /usr/bin/jq -r '[.tool_input | .. | strings] | join(" ")' 2>/dev/null)"
        # <@U…>（ユーザー）/ <!here|channel|everyone|subteam…>（一斉呼び出し）/
        # 素の @xxx（API 経由で通知にならない場合でも、人への呼びかけとして扱う）を
        # トークン化し、1 つでも拾えたらメンションありとみなす。検知と許可判定で
        # 別の正規表現を持たないこと自体が、片方だけ取りこぼす事故を防いでいる。
        _toks="$(slack_mention_tokens "${_text}")"
        if printf '%s\n' "${_chan}" | /usr/bin/grep -qE '^[UWD][A-Z0-9]{4,}$'; then
            # 自分宛ての DM でも、本文で人を呼んでいれば止める（呼ばれた人に通知が飛びうる）
            if [ -z "${_toks}" ] && slack_self_dm "${_chan}"; then
                log_hit 'slack-self-dm-allowlisted' "tool=${_tool} channel=${_chan}"
                return 1
            fi
            printf 'slack-dm\tSlack の DM は相手に直接届きます。宛先と本文をユーザーに提示して承認を得てください。\n'
            return 0
        fi
        if [ -n "${_toks}" ]; then
            # 許可チャンネル × 許可メンション形の組に収まるものだけ素通しにする
            slack_mention_allowed "${_chan}" "${_toks}" && return 1
            printf 'slack-mention\tSlack で人にメンションしています。宛先と本文をユーザーに提示して承認を得てください。\n'
            return 0
        fi
        return 1
    fi

    if printf '%s\n' "${_tool}" | /usr/bin/grep -qE '^mcp__.*notion.*__notion-create-comment$'; then
        printf 'notion-comment\tNotion のコメントは他の人に通知が飛びます。投稿先と本文をユーザーに確認してください。\n'
        return 0
    fi
    return 1
}

# 分類結果（"分類<TAB>理由"）を受けて、人の確認を挟む（承認済みなら通す）
# $1="分類<TAB>理由" $2=ログ用の対象要約
decide() {
    _kind="${1%%	*}"
    _reason="${1#*	}"
    if [ "${GUARD_DECISION}" = "ask" ]; then
        # マーカーが効くのは開き直しスクリプトの起動だけ（/morning 手順 10 の例外）
        if [ "${_kind}" = "herdr-restart-sessions" ] && consume_marker; then
            log_hit "${_kind}-approved" "$2"
            exit 0
        fi
        if /usr/bin/jq -cn --arg r "対人送信ガード: ${_reason}" \
            '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}' 2>/dev/null; then
            log_hit "${_kind}-asked" "$2"
            exit 0
        fi
        # 確認画面を出せないときは止める側に倒す
        log_hit "${_kind}-blocked" "$2"
        echo "対人送信ガード: ${_reason}" >&2
        exit 2
    fi
    if consume_marker; then
        log_hit "${_kind}-approved" "$2"
        exit 0
    fi
    log_hit "${_kind}-blocked" "$2"
    echo "対人送信ガード: ${_reason} 承認を得たら \`touch ~/.claude/outbound-ok\`（10分有効・1回で消費）を実行してから同じ操作をやり直してください。ユーザーの承認なしにこのマーカーを作らないこと。" >&2
    exit 2
}

input="$(cat)"
tool="$(printf '%s' "${input}" | /usr/bin/jq -r '.tool_name // empty' 2>/dev/null)"
jq_status=$?
if [ "${jq_status}" -ne 0 ]; then
    log_fail "jq parse failed (exit ${jq_status}) $(diag_input "${input}")"
    exit 0
fi

case "${tool}" in
    mcp__*)
        if hit="$(classify_mcp "${tool}" "${input}")"; then
            # 宛先も残す。残さないと、止めた・通した DM が誰宛てだったかを後から追えない
            _mcp_ch="$(printf '%s' "${input}" | /usr/bin/jq -r '.tool_input.channel_id // empty' 2>/dev/null)"
            decide "${hit}" "tool=${tool}${_mcp_ch:+ channel=${_mcp_ch}}"
        fi
        exit 0
        ;;
esac

cmd="$(printf '%s' "${input}" | /usr/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
# command キー不在は Bash 以外のペイロード等の正常 skip（ログしない）
[ -z "${cmd}" ] && exit 0

if hit="$(classify_command "${cmd}")"; then
    decide "${hit}" "cmd-head=$(printf '%s' "${cmd}" | /usr/bin/cut -c1-60)"
fi

exit 0
