#!/bin/bash
# herdr のタブのペインを均等な大きさに揃える。
# herdr 0.9.5 には均等化のキーも CLI も無いので、分割の木を layout.export で取り、
# 分割ごとの比率を layout.set_split_ratio で書き直す（どちらも socket API）。
#
# 使い方:
#   equalize-panes.sh [tab_id]   対象のタブ。省略すると、キーを押した画面で開いているタブ
#                                （herdr がコマンドに渡す HERDR_ACTIVE_TAB_ID）。それも無ければ
#                                herdr が既定で選ぶタブ
#   equalize-panes.sh --plan     layout.export の応答を標準入力で受け、送る要求だけを出す（テスト用）
#
# 均等の決め方: 同じ向きに並ぶペインを同じ幅（高さ）にする。向きの違う分割を挟むところは、
# その中でいちばん多く並ぶ数で数える。例: 左 1 つ | 右が上下 2 段で下段が左右 2 つ、なら
# 横は 1:2 に分け、3 列が同じ幅になる。
#
# 失敗したときは理由を標準エラーに出し、終了コード 1 で終わる。キーから呼ぶと裏で流れるので、
# 失敗しても画面には何も出ない。押しても揃わないときは、端末でこのスクリプトを直接流して理由を見る。
#
# macOS 標準の bash 3.2 で動く書き方にする。
set -u

SOCK="${HERDR_SOCKET_PATH:-${HOME}/.config/herdr/herdr.sock}"

# 分割 1 つにつき要求を 1 行出す。path は根からの道順で、false が first 側、true が second 側。
# ratio は first 側の取り分。
JQ_PLAN='
def axis: if . == "right" then "h" else "v" end;
def span(a):
  if .type != "split" then 1
  elif (.direction | axis) == a then (.first | span(a)) + (.second | span(a))
  else [(.first | span(a)), (.second | span(a))] | max
  end;
def splits(p):
  if .type == "split" then
    (.direction | axis) as $a
    | (.first | span($a)) as $f
    | (.second | span($a)) as $s
    | {path: p, ratio: ($f / ($f + $s))},
      (.first | splits(p + [false])),
      (.second | splits(p + [true]))
  else empty
  end;
.result.layout as $l
| if ($l | type) != "object" or ($l.root | type) != "object" then
    error("layout.export の応答にレイアウトが無い")
  else
    $l.root | splits([])
    | {id: "equalize-panes", method: "layout.set_split_ratio",
       params: {tab_id: $l.tab_id, path: .path, ratio: .ratio}}
  end
'

plan() {
  jq -c "${JQ_PLAN}"
}

call() {
  printf '%s\n' "${1}" | nc -U -w 2 "${SOCK}"
}

if [ "${1:-}" = "--plan" ]; then
  plan
  exit $?
fi

for cmd in jq nc; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    printf 'equalize-panes: %s が見つからない\n' "${cmd}" >&2
    exit 1
  fi
done

# API が既定で選ぶタブは、キーを押した画面のタブと違うことがある（別のタブを API で作って
# 前面にした直後など）。キーから呼ばれたときは herdr が渡す HERDR_ACTIVE_TAB_ID を使う
TAB="${1:-${HERDR_ACTIVE_TAB_ID:-}}"

if [ -n "${TAB}" ]; then
  export_req=$(jq -cn --arg t "${TAB}" '{id: "equalize-panes", method: "layout.export", params: {tab_id: $t}}')
else
  export_req='{"id":"equalize-panes","method":"layout.export","params":{}}'
fi

layout=$(call "${export_req}")
if [ -z "${layout}" ]; then
  printf 'equalize-panes: herdr から応答が無い（socket: %s）\n' "${SOCK}" >&2
  exit 1
fi

requests=$(printf '%s' "${layout}" | plan)
if [ $? -ne 0 ]; then
  printf 'equalize-panes: レイアウトを読めない: %s\n' "${layout}" >&2
  exit 1
fi

# ペインが 1 つだけなら分割が無く、やることは無い
if [ -z "${requests}" ]; then
  exit 0
fi

failed=0
while IFS= read -r req; do
  res=$(call "${req}")
  if ! printf '%s' "${res}" | jq -e '.result' >/dev/null 2>&1; then
    printf 'equalize-panes: 比率を書けなかった: %s → %s\n' "${req}" "${res}" >&2
    failed=1
  fi
done <<EOF
${requests}
EOF

exit "${failed}"
