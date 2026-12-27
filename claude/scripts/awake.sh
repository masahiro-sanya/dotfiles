#!/bin/bash
# awake: 画面を消したまま Mac を眠らせない。Claude が止まったら自動でスリープに戻す
#
# 使い方:
#   awake          スリープを止めて画面を消す（動作中にもう一度打つと、時間を最初から数え直す）
#   awake off      今すぐ戻す
#   awake status   今の状態を出す
#   awake setup    初回だけ。スリープの無効化と復帰の 2 コマンドを、パスワードなしの sudo に登録する
#   awake tick     見張り。launchd（com.masahrosanya.awake-watch）が 15 分ごとに呼ぶ。手では打たない
#
# 戻す条件（どれか 1 つ）: Claude が 2 回続けて止まっている / 4 時間たった / 電源が抜けた / Mac が再起動した
#
# - 蓋を閉じたときのスリープは caffeinate では止まらないので、pmset disablesleep を使う
# - Claude Code は作業中だけ caffeinate を子に持つ。これを「作業中」の印にする
# - 見張りは常駐させず、状態ファイルを見て判断する。強制終了や再起動のあとも、次の見張りが戻す
# - 状態ファイルが無ければ何もしない（手で disablesleep を 1 にした人の設定は触らない）
# - 状態ファイルの場所は $HOME から固定で決める（launchd にはシェルの XDG_* が渡らない）
# - macOS 標準 bash 3.2 互換で書く

set -u

LABEL="com.masahrosanya.awake-watch"
STATE_DIR="${HOME}/.local/state/awake"
STATE="${STATE_DIR}/state"      # 中身は「開始時刻(epoch 秒) 止まっていた回数」
LOG="${STATE_DIR}/awake.log"
SUDOERS="/etc/sudoers.d/awake"
MAX_SECONDS=14400
IDLE_LIMIT=2

log() { mkdir -p "${STATE_DIR}" && printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >> "${LOG}"; }
die() { echo "awake: $*" >&2; exit 1; }

# sudo に渡すコマンドは sudoers の登録と一字一句同じにする。-k は、直前の sudo の認証を使い回さないため
set_sleep_disabled() { sudo -k -n /usr/bin/pmset -a disablesleep "$1" 2>/dev/null; }
# 0 = 無効 / 1 = 通常 / 2 = 読めない。「読めない」を「通常」と同じに扱うと、無効のまま状態ファイルを消してしまう
sleep_disabled() {
    local out
    out="$(ioreg -r -c IOPMrootDomain -d 1 2>/dev/null)" || return 2
    case "${out}" in
        *'"SleepDisabled" = Yes'*) return 0 ;;
        *'"SleepDisabled" = No'*) return 1 ;;
    esac
    return 2
}
display_on() { pmset -g assertions | grep -q 'Prevent sleep while display is on'; }
on_ac() { pmset -g batt | grep -q "'AC Power'"; }
boot_time() { sysctl -n kern.boottime | sed 's/^{ sec = \([0-9]*\).*/\1/'; }

claude_working() {
    ps -axo pid=,ppid=,comm= | awk '
        { pid = $1; ppid = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); sub(/.*\//, ""); name[pid] = $0
          if ($0 == "caffeinate") parent[pid] = ppid }
        END { for (p in parent) if (name[parent[p]] == "claude") found = 1; exit !found }'
}

# 状態を started / idle に読む。壊れていたら started=0 になり、見張りが戻す側に倒す
read_state() {
    started=""; idle=""
    read -r started idle < "${STATE}" || true
    case "${started}" in ''|*[!0-9]*) started=0 ;; esac
    case "${idle}" in ''|*[!0-9]*) idle=0 ;; esac
}

# スリープに戻す。戻せたことを確かめてから状態ファイルを消す（失敗したら残し、次の見張りがやり直す）
# 「通常」と読めたときだけ戻せたとみなす（読めないときは状態ファイルを残す）
restore() {
    local rc=0
    set_sleep_disabled 0
    sleep_disabled || rc=$?
    if [ "${rc}" -ne 1 ]; then
        log "失敗: スリープに戻せない（$1）"
        return 1
    fi
    rm -f "${STATE}"
    # ログを書けなくても、戻せたことは変わらない
    log "終了: $1" || true
    return 0
}

notify_restore_failed() {
    osascript -e 'display notification "スリープに戻せません。sudo pmset -a disablesleep 0 を流してください" with title "awake"' >/dev/null 2>&1
}

cmd_on() {
    on_ac || die "電源につないでから使ってください"
    launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1 \
        || die "見張りが登録されていません。dotfiles の setup.sh を流してください"
    # 先に「戻す」側を試す。戻せない状態で始めない
    set_sleep_disabled 0 || die "sudo の登録がありません。awake setup を流してください"

    # 途中で落ちても見張りが戻せるよう、状態ファイルを先に書く
    mkdir -p "${STATE_DIR}"
    printf '%s 0\n' "$(date +%s)" >| "${STATE}" || die "状態ファイルを書けません: ${STATE}"
    set_sleep_disabled 1
    # 画面を消す前に少し待つ（Enter を離した入力で画面が点き直すのを避ける。見張りと重なった場合もここで気づく）
    sleep 2
    if ! sleep_disabled || [ ! -f "${STATE}" ]; then
        restore "開始に失敗"
        die "スリープを止められませんでした。もう一度試してください"
    fi
    log "開始"
    echo "スリープを止めました。Claude が止まって 15〜30 分、または 4 時間で戻ります（すぐ戻すなら awake off）"
    pmset displaysleepnow
}

cmd_off() {
    if [ ! -f "${STATE}" ]; then
        echo "awake は動いていません"
        return 0
    fi
    restore "手動" || die "スリープに戻せませんでした。sudo pmset -a disablesleep 0 を流してください"
    echo "スリープに戻しました"
}

cmd_status() {
    if [ -f "${STATE}" ]; then
        read_state
        echo "awake: 動作中（$(( ($(date +%s) - started) / 60 )) 分経過・止まっていた回数 ${idle}/${IDLE_LIMIT}）"
    else
        echo "awake: 停止中"
    fi
    local rc=0
    sleep_disabled || rc=$?
    case "${rc}" in
        0) echo "スリープ: 無効" ;;
        1) echo "スリープ: 通常" ;;
        *) echo "スリープ: 不明（ioreg で読めません）" ;;
    esac
    if claude_working; then echo "Claude: 作業中"; else echo "Claude: 止まっている"; fi
    if on_ac; then echo "電源: 接続中"; else echo "電源: 電池"; fi
}

cmd_tick() {
    [ -f "${STATE}" ] || return 0
    read_state
    local rc=0
    sleep_disabled || rc=$?
    # 読めないとき（2）は消さずに先へ進む
    if [ "${rc}" -eq 1 ]; then
        rm -f "${STATE}"
        log "終了: 外から戻されていた"
        return 0
    fi

    local reason="" boot
    boot="$(boot_time)"
    case "${boot}" in ''|*[!0-9]*) boot=0 ;; esac
    if [ "${started}" -eq 0 ]; then
        reason="状態ファイルが壊れている"
    elif [ "${boot}" -gt "${started}" ]; then
        # 起動した直後は人が使っているので、戻すだけで眠らせない
        if ! restore "再起動"; then
            notify_restore_failed
            return 1
        fi
        return 0
    elif ! on_ac; then
        reason="電源が抜けた"
    elif [ $(( $(date +%s) - started )) -ge "${MAX_SECONDS}" ]; then
        reason="4 時間たった"
    elif claude_working; then
        idle=0
    else
        idle=$((idle + 1))
        [ "${idle}" -ge "${IDLE_LIMIT}" ] && reason="Claude が止まっている"
    fi

    if [ -z "${reason}" ]; then
        printf '%s %s\n' "${started}" "${idle}" >| "${STATE}"
        return 0
    fi
    if ! restore "${reason}"; then
        notify_restore_failed
        return 1
    fi
    # 画面が点いていれば人が使っている。消えているときだけ眠らせる
    display_on || pmset sleepnow
}

# パスワードは macOS の認証画面で聞く（Claude Code の ! には端末が無く、sudo が聞けないことがある）
cmd_setup() {
    local tmp user
    user="$(id -un)"
    case "${user}" in ''|*[!A-Za-z0-9._-]*) die "ユーザー名を sudoers に書けません: ${user}" ;; esac
    tmp="$(mktemp)" || die "一時ファイルを作れません"
    printf '%s ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n' "${user}" >| "${tmp}"
    echo "${SUDOERS} に登録する内容:"
    cat "${tmp}"
    if ! /usr/sbin/visudo -cf "${tmp}" >/dev/null; then
        rm -f "${tmp}"
        die "sudoers の書式が正しくありません。何も登録していません"
    fi
    osascript -e "do shell script \"/usr/bin/install -o root -g wheel -m 0440 '${tmp}' '${SUDOERS}'\" with administrator privileges" >/dev/null
    rm -f "${tmp}"
    # 動作中に流しても止めないよう、今の値をそのまま書いて確かめる
    local rc=0
    sleep_disabled || rc=$?
    case "${rc}" in
        0) set_sleep_disabled 1 ;;
        1) set_sleep_disabled 0 ;;
        *) die "スリープの状態を読めないため、登録を確かめられません" ;;
    esac || die "登録できませんでした"
    echo "登録しました"
}

case "${1:-on}" in
    on) cmd_on ;;
    off) cmd_off ;;
    status) cmd_status ;;
    tick) cmd_tick ;;
    setup) cmd_setup ;;
    *) die "使い方: awake [off|status|setup]" ;;
esac
