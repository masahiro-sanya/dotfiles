#!/usr/bin/env bash
# claude/scripts/awake.sh の回帰テスト（bats 不要・macOS bash 3.2 互換）
# 使い方: bash claude/scripts/tests/awake.test.sh
# pmset・sudo などは偽物に差し替える。本物の電源設定・画面・sudoers には触れない。

set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/awake.sh"
DOTFILES_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
TEMPLATE="${DOTFILES_DIR}/launchd/com.masahrosanya.awake-watch.plist.template"
TMP_ROOT="$(cd "$(mktemp -d)" && pwd -P)"
trap 'command rm -rf "${TMP_ROOT}"' EXIT
export HOME="${TMP_ROOT}/home"
export FAKE="${TMP_ROOT}/fake"
STATE="${HOME}/.local/state/awake/state"
mkdir -p "${HOME}" "${FAKE}" "${TMP_ROOT}/bin"
export PATH="${TMP_ROOT}/bin:${PATH}"

stub() { { echo '#!/bin/bash'; cat; } > "${TMP_ROOT}/bin/$1"; chmod +x "${TMP_ROOT}/bin/$1"; }
stub sudo <<'S'
[ -e "${FAKE}/sudo_ng" ] && exit 1
[ "$*" = "-k -n /usr/bin/pmset -a disablesleep 0" ] && { rm -f "${FAKE}/disabled"; exit 0; }
[ "$*" = "-k -n /usr/bin/pmset -a disablesleep 1" ] && { touch "${FAKE}/disabled"; exit 0; }
echo "想定外の sudo: $*" >> "${FAKE}/calls"; exit 1
S
stub ioreg <<'S'
[ -e "${FAKE}/ioreg_ng" ] && exit 1
if [ -e "${FAKE}/disabled" ]; then echo '      "SleepDisabled" = Yes'; else echo '      "SleepDisabled" = No'; fi
S
stub pmset <<'S'
case "$*" in
    "-g batt") if [ -e "${FAKE}/battery" ]; then echo "Now drawing from 'Battery Power'"; else echo "Now drawing from 'AC Power'"; fi ;;
    "-g assertions") [ -e "${FAKE}/display_off" ] || echo '  pid 1(powerd): named: "Powerd - Prevent sleep while display is on"' ;;
    *) echo "$*" >> "${FAKE}/calls" ;;
esac
exit 0
S
stub ps <<'S'
echo "  10     1 /Users/x y/.local/bin/claude"
echo "  20     1 zsh"
if [ -e "${FAKE}/working" ]; then echo "  11    10 caffeinate"; else echo "  21    20 caffeinate"; fi
S
stub launchctl <<'S'
[ ! -e "${FAKE}/no_watch" ]
S
stub sysctl <<'S'
echo "{ sec = $(cat "${FAKE}/boot"), usec = 0 } Sat Dec 26 00:00:00 2026"
S
stub sleep <<'S'
[ -e "${FAKE}/race" ] && rm -f "${FAKE}/disabled" "${HOME}/.local/state/awake/state"
exit 0
S
stub osascript <<'S'
echo "notify" >> "${FAKE}/calls"
S

PASS=0
FAIL=0
check() { # <説明> <実際> <期待>
    if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "  ok: $1"; else FAIL=$((FAIL + 1)); echo "  NG: $1（期待 $3 / 実際 $2）"; fi
}
NOW="$(date +%s)"
reset() { command rm -rf "${FAKE}" "${HOME}/.local"; mkdir -p "${FAKE}"; echo $((NOW - 100000)) > "${FAKE}/boot"; }
active() { mkdir -p "$(dirname "${STATE}")"; echo "$1 $2" > "${STATE}"; touch "${FAKE}/disabled"; } # <開始時刻> <止まっていた回数>
run() { bash "${SCRIPT}" "$@" >/dev/null 2>&1; }
sleep_state() { if [ -e "${FAKE}/disabled" ]; then echo off; else echo normal; fi; }
has_state() { if [ -e "${STATE}" ]; then echo yes; else echo no; fi; }
calls() { cat "${FAKE}/calls" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
summary() { echo "$(sleep_state) $(has_state) $(calls)" | sed 's/ $//'; }

echo "awake.sh: 開始と終了"
reset; run; check "スリープを止め、状態を残し、画面を消す" "$? $(summary)" "0 off yes displaysleepnow"
run off; check "off で戻る。眠らせはしない" "$? $(summary)" "0 normal no displaysleepnow"
reset; run off; check "動いていないときの off は何もしない" "$? $(summary)" "0 normal no"
reset; touch "${FAKE}/battery"; run; check "電池では始めない" "$? $(summary)" "1 normal no"
reset; touch "${FAKE}/no_watch"; run; check "見張りが無ければ始めない" "$? $(summary)" "1 normal no"
reset; touch "${FAKE}/sudo_ng"; run; check "sudo の登録が無ければ始めない" "$? $(summary)" "1 normal no"
reset; touch "${FAKE}/race"; run; check "開始の途中で戻されたら、失敗にして画面を消さない" "$? $(summary)" "1 normal no"
reset; active $((NOW - 20000)) 1; run; check "もう一度打つと数え直す" "$(( $(cut -d' ' -f1 "${STATE}") >= NOW )) $(cut -d' ' -f2 "${STATE}")" "1 0"
reset; run bogus; check "知らない引数では始めない" "$? $(summary)" "1 normal no"

echo "awake.sh: 見張り"
reset; touch "${FAKE}/disabled" "${FAKE}/display_off"; run tick; check "状態が無ければ、手で止めたスリープに触らない" "$? $(summary)" "0 off no"
reset; active $((NOW - 60)) 1; touch "${FAKE}/working" "${FAKE}/display_off"; run tick
check "作業中なら続け、回数を 0 に戻す" "$(summary) $(cut -d' ' -f2 "${STATE}")" "off yes 0"
reset; active $((NOW - 60)) 0; touch "${FAKE}/display_off"; run tick
check "止まっていても 1 回目は続ける（claude 以外の caffeinate は数えない）" "$(summary) $(cut -d' ' -f2 "${STATE}")" "off yes 1"
run tick; check "2 回続いたら戻して眠らせる" "$(summary)" "normal no sleepnow"
reset; active $((NOW - 60)) 1; run tick; check "画面が点いていれば、戻すだけで眠らせない" "$(summary)" "normal no"
reset; active $((NOW - 14401)) 0; touch "${FAKE}/working" "${FAKE}/display_off"; run tick; check "4 時間たったら作業中でも戻す" "$(summary)" "normal no sleepnow"
reset; active $((NOW - 60)) 0; touch "${FAKE}/working" "${FAKE}/battery" "${FAKE}/display_off"; run tick; check "電源が抜けたら作業中でも戻す" "$(summary)" "normal no sleepnow"
reset; active $((NOW - 60)) 0; echo "${NOW}" > "${FAKE}/boot"; touch "${FAKE}/working" "${FAKE}/display_off"; run tick; check "再起動のあとは戻すだけで眠らせない" "$(summary)" "normal no"
reset; active $((NOW - 60)) 0; command rm -f "${FAKE}/disabled"; touch "${FAKE}/display_off"; run tick; check "外から戻されていたら、状態を消すだけ" "$(summary)" "normal no"
reset; active broken x; touch "${FAKE}/working"; run tick; check "状態が壊れていたら戻す" "$(summary)" "normal no"
reset; active $((NOW - 60)) 1; touch "${FAKE}/sudo_ng" "${FAKE}/display_off"; run tick
check "戻せなければ、状態を残して知らせ、眠らせない" "$(summary)" "off yes notify"
command rm -f "${FAKE}/sudo_ng"; run tick; check "次の見張りがやり直す" "$(summary)" "normal no notify sleepnow"
reset; active $((NOW - 60)) 0; touch "${FAKE}/working" "${FAKE}/ioreg_ng"; run tick; check "スリープの状態を読めなければ、状態を消さずに続ける" "$(summary)" "off yes"
reset; active $((NOW - 60)) 1; touch "${FAKE}/ioreg_ng" "${FAKE}/display_off"; run tick
check "読めないまま戻す番になったら、状態を残して知らせ、眠らせない" "$? $(has_state) $(calls)" "1 yes notify"
reset; active $((NOW - 60)) 0; echo "${NOW}" > "${FAKE}/boot"; touch "${FAKE}/sudo_ng"; run tick; check "再起動のあと戻せなければ、状態を残して知らせる" "$? $(summary)" "1 off yes notify"
reset; active broken x; touch "${FAKE}/working" "${FAKE}/display_off"; run tick; check "状態が壊れていたら、戻して眠らせる" "$(summary)" "normal no sleepnow"
reset; active $((NOW - 60)) 1; touch "${FAKE}/display_off"; mkdir "${HOME}/.local/state/awake/awake.log"; run tick
check "ログを書けなくても、戻せたら成功として眠らせる" "$? $(summary)" "0 normal no sleepnow"
reset; active $((NOW - 60)) 0; touch "${FAKE}/ioreg_ng"; run off; check "読めないときの off は、状態を残して失敗にする" "$? $(summary)" "1 normal yes"

echo "launchd の見張りのコマンド（plist のひな形から取り出して流す）"
# <dotfiles の場所>。setup.sh と同じ置き換えをする
watch() {
    local cmd
    cmd="$(sed -n '/<string>-c<\/string>/,$p' "${TEMPLATE}" | grep -m1 '<string>s=' \
        | sed -e 's|^[[:space:]]*<string>||' -e 's|</string>$||' -e "s|__DOTFILES_DIR__|$1|g" -e "s|__HOME__|${HOME}|g")"
    [ -n "${cmd}" ] || return 99
    bash -c "${cmd}" >/dev/null 2>&1
}
reset; active $((NOW - 60)) 1; touch "${FAKE}/display_off"; watch "${DOTFILES_DIR}"
check "awake.sh があれば tick を呼ぶ" "$? $(summary)" "0 normal no sleepnow"
reset; active $((NOW - 60)) 0; touch "${FAKE}/working"; watch "${TMP_ROOT}/none"
check "awake.sh が消えていたら、その場で戻して状態を消す" "$? $(summary)" "0 normal no"
reset; active $((NOW - 60)) 0; touch "${FAKE}/sudo_ng"; watch "${TMP_ROOT}/none"
check "awake.sh が消えていて戻せなければ、状態を残す" "$(summary)" "off yes"
reset; touch "${FAKE}/disabled"; watch "${TMP_ROOT}/none"
check "awake.sh が消えていても、動いていなければ何もしない" "$? $(summary)" "0 off no"

echo ""
echo "PASS=${PASS} FAIL=${FAIL}"
[ "${FAIL}" -eq 0 ]
