#!/usr/bin/env bash
# terminal/herdr/equalize-panes.sh の回帰テスト（bats 不要・macOS bash 3.2 互換）
# 使い方: bash terminal/herdr/tests/equalize-panes.test.sh
# 比率の計算は --plan で、送る要求は偽の nc を PATH の先頭に置いて確かめる。
# 本物の herdr には触れない。

set -u

SCRIPT="$(cd "$(dirname "${0}")/.." && pwd)/equalize-panes.sh"
TMP_ROOT="$(mktemp -d)"
trap 'command rm -rf "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok: ${1}"; }
fail() { FAIL=$((FAIL + 1)); echo "  NG: ${1}"; }

# 期待と実際を比べる。比率は 1000 倍して丸め、道順と並べて 1 行にする
check_plan() { # <名前> <レイアウトの root> <期待>
  local got
  got=$(printf '{"id":"t","result":{"type":"layout_export","layout":{"tab_id":"w1:t1","root":%s}}}' "${2}" \
    | /bin/bash "${SCRIPT}" --plan \
    | jq -c '[.params.path, (.params.ratio * 1000 | round)]' | tr '\n' ' ')
  if [ "${got}" = "${3}" ]; then pass "${1}"; else fail "${1}: 期待 [${3}] 実際 [${got}]"; fi
}

P='{"type":"pane","pane_id":"p"}'
split() { # <向き> <first> <second>
  printf '{"type":"split","direction":"%s","ratio":0.9,"first":%s,"second":%s}' "${1}" "${2}" "${3}"
}

echo "--- 比率の計算"
check_plan "ペイン 1 つ: 何も送らない" "${P}" ""
check_plan "左右 2 つ: 半分ずつ" "$(split right "${P}" "${P}")" "[[],500] "
check_plan "上下 2 つ: 半分ずつ" "$(split down "${P}" "${P}")" "[[],500] "
check_plan "左右 3 つ（右へ足した形）: 1/3 と 1/2" \
  "$(split right "${P}" "$(split right "${P}" "${P}")")" "[[],333] [[true],500] "
check_plan "左右 3 つ（左を割った形）: 2/3 と 1/2" \
  "$(split right "$(split right "${P}" "${P}")" "${P}")" "[[],667] [[false],500] "
check_plan "左右 4 つ: 1/4・1/3・1/2" \
  "$(split right "${P}" "$(split right "${P}" "$(split right "${P}" "${P}")")")" \
  "[[],250] [[true],333] [[true,true],500] "
check_plan "2x2: 全部半分" \
  "$(split right "$(split down "${P}" "${P}")" "$(split down "${P}" "${P}")")" \
  "[[],500] [[false],500] [[true],500] "
check_plan "左 1 つ | 右が上下 2 段で下段が左右 2 つ: 横は 1:2" \
  "$(split right "${P}" "$(split down "${P}" "$(split right "${P}" "${P}")")")" \
  "[[],333] [[true],500] [[true,true],500] "
check_plan "上 1 つ / 下が左右 2 つで右が上下 2 つ: 縦は 1:2" \
  "$(split down "${P}" "$(split right "${P}" "$(split down "${P}" "${P}")")")" \
  "[[],333] [[true],500] [[true,true],500] "

got=$(printf '{"id":"t","result":{"type":"layout_export","layout":{"tab_id":"w9:t3","root":%s}}}' "$(split right "${P}" "${P}")" \
  | /bin/bash "${SCRIPT}" --plan | jq -r '.method + " " + .params.tab_id')
if [ "${got}" = "layout.set_split_ratio w9:t3" ]; then pass "要求は応答の tab_id 宛て"; else fail "要求の宛先: ${got}"; fi

if printf '{"id":"t","error":{"code":"not_found"}}' | /bin/bash "${SCRIPT}" --plan >/dev/null 2>&1; then
  fail "エラー応答: 失敗で終わらない"
else
  pass "エラー応答: 失敗で終わる"
fi

echo "--- 送る要求（偽の nc）"
FAKE_BIN="${TMP_ROOT}/bin"
mkdir -p "${FAKE_BIN}"
# nc: 受けた要求を ${FAKE_LOG} に残す。layout.export には ${FAKE_LAYOUT} を返し、
# それ以外には ${FAKE_SET_RESPONSE}（無ければ成功の応答）を返す。
# ${FAKE_FAIL_MATCH} があれば、その文字列を含む要求にだけエラー応答を返す
cat > "${FAKE_BIN}/nc" <<'FAKE'
#!/bin/bash
IFS= read -r req
printf '%s\n' "${req}" >> "${FAKE_LOG}"
ok='{"id":"x","result":{"type":"ok"}}'
ng='{"id":"x","error":{"code":"invalid"}}'
case "${req}" in
  *layout.export*) cat "${FAKE_LAYOUT}" ;;
  *)
    if [ -n "${FAKE_FAIL_MATCH:-}" ]; then
      case "${req}" in
        *"${FAKE_FAIL_MATCH}"*) printf '%s\n' "${ng}"; exit 0 ;;
      esac
    fi
    printf '%s\n' "${FAKE_SET_RESPONSE:-${ok}}"
    ;;
esac
FAKE
chmod +x "${FAKE_BIN}/nc"

export FAKE_LOG="${TMP_ROOT}/requests.log"
export FAKE_LAYOUT="${TMP_ROOT}/layout.json"
run_script() { # 引数はそのままスクリプトへ
  : >| "${FAKE_LOG}"
  PATH="${FAKE_BIN}:${PATH}" HERDR_SOCKET_PATH="${TMP_ROOT}/none.sock" /bin/bash "${SCRIPT}" "$@"
}
sent() { jq -c '[.method, (.params.tab_id // "-"), (.params.path // "-")]' "${FAKE_LOG}" | tr '\n' ' '; }

printf '{"id":"t","result":{"type":"layout_export","layout":{"tab_id":"w1:t1","root":%s}}}\n' \
  "$(split right "${P}" "$(split right "${P}" "${P}")")" >| "${FAKE_LAYOUT}"

unset HERDR_ACTIVE_TAB_ID
run_script; rc=$?
want='["layout.export","-","-"] ["layout.set_split_ratio","w1:t1",[]] ["layout.set_split_ratio","w1:t1",[true]] '
if [ "${rc}" -eq 0 ] && [ "$(sent)" = "${want}" ]; then pass "引数なし: 既定のタブを取り、分割の数だけ送る"; else fail "引数なし: rc=${rc} $(sent)"; fi

HERDR_ACTIVE_TAB_ID="w5:t2" run_script; rc=$?
if [ "${rc}" -eq 0 ] && [ "$(jq -r 'select(.method == "layout.export") | .params.tab_id' "${FAKE_LOG}")" = "w5:t2" ]; then
  pass "キーから呼ばれたとき: HERDR_ACTIVE_TAB_ID のタブを取る"
else
  fail "HERDR_ACTIVE_TAB_ID: rc=${rc} $(sent)"
fi

HERDR_ACTIVE_TAB_ID="w5:t2" run_script "w7:t9"; rc=$?
if [ "${rc}" -eq 0 ] && [ "$(jq -r 'select(.method == "layout.export") | .params.tab_id' "${FAKE_LOG}")" = "w7:t9" ]; then
  pass "引数あり: 引数のタブが優先"
else
  fail "引数あり: rc=${rc} $(sent)"
fi

printf '{"id":"t","result":{"type":"layout_export","layout":{"tab_id":"w1:t1","root":%s}}}\n' "${P}" >| "${FAKE_LAYOUT}"
run_script; rc=$?
if [ "${rc}" -eq 0 ] && [ "$(sent)" = '["layout.export","-","-"] ' ]; then pass "ペイン 1 つ: 取るだけで何も書かない"; else fail "ペイン 1 つ: rc=${rc} $(sent)"; fi

printf '{"id":"t","error":{"code":"not_found"}}\n' >| "${FAKE_LAYOUT}"
run_script 2>/dev/null; rc=$?
if [ "${rc}" -ne 0 ] && [ "$(sent)" = '["layout.export","-","-"] ' ]; then pass "タブが無い: 失敗で終わり、何も書かない"; else fail "タブが無い: rc=${rc} $(sent)"; fi

printf '{"id":"t","result":{"type":"layout_export","layout":{"tab_id":"w1:t1","root":%s}}}\n' \
  "$(split right "${P}" "${P}")" >| "${FAKE_LAYOUT}"
FAKE_SET_RESPONSE='{"id":"x","error":{"code":"invalid"}}' run_script 2>/dev/null; rc=$?
if [ "${rc}" -ne 0 ]; then pass "比率を書けない: 失敗で終わる"; else fail "比率を書けない: rc=${rc}"; fi

# 分割が複数あり、途中の 1 本だけ書けない場合、残りも送ったうえで失敗で終わること
printf '{"id":"t","result":{"type":"layout_export","layout":{"tab_id":"w1:t1","root":%s}}}\n' \
  "$(split right "${P}" "$(split right "${P}" "$(split right "${P}" "${P}")")")" >| "${FAKE_LAYOUT}"
want='["layout.export","-","-"] ["layout.set_split_ratio","w1:t1",[]] ["layout.set_split_ratio","w1:t1",[true]] ["layout.set_split_ratio","w1:t1",[true,true]] '
FAKE_FAIL_MATCH='"path":[true],' run_script 2>/dev/null; rc=$?
if [ "${rc}" -ne 0 ] && [ "$(sent)" = "${want}" ]; then pass "途中の 1 本だけ書けない: 残りも送り、失敗で終わる"; else fail "途中の 1 本だけ書けない: rc=${rc} $(sent)"; fi

# 失敗のあとにもう一度呼ぶ場合、全部の分割を送り直して成功で終わること
run_script; rc=$?
if [ "${rc}" -eq 0 ] && [ "$(sent)" = "${want}" ]; then pass "失敗のあとの再実行: 全部送り直して成功で終わる"; else fail "失敗のあとの再実行: rc=${rc} $(sent)"; fi

: >| "${FAKE_LAYOUT}"
run_script 2>/dev/null; rc=$?
if [ "${rc}" -ne 0 ]; then pass "応答が空: 失敗で終わる"; else fail "応答が空: rc=${rc}"; fi

echo ""
echo "PASS: ${PASS}  FAIL: ${FAIL}"
[ "${FAIL}" -eq 0 ]
