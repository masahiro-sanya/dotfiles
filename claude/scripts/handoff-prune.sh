#!/usr/bin/env bash
# handoff スキルが残した引き継ぎメモ（<リポの memory>/handoff-<セッション名>.md）を古い順に片付ける。
#
# 引き継ぎは「次のセッションが読むまで」のメモで、読まれたあとも上書きされるまで残る。
# 索引（MEMORY.md）は毎セッションの文脈に入るので、放っておくと終わった作業の行が溜まり続ける
# （2026-12 の実測: 14 リポに 60 件、うち 33 件が 30 日以上更新なし）。
#
# やること（全リポの memory を対象）:
#   1. 最後の更新から KEEP_DAYS 日たった handoff-*.md を archive/ へ移し、MEMORY.md の該当行を消す
#      （索引から消えるので文脈に入らなくなる。中身は archive/ で読める）
#   2. archive/ の handoff-*.md のうち、最後の更新から ARCHIVE_DAYS 日たったものを削除する
#      （数えるのは archive へ移した日ではなく最後の更新。すでに ARCHIVE_DAYS 日たっているものは、移した回のうちに削除される）
# 動いているセッションの引き継ぎは /handoff のたびに上書きされて日付が新しくなるので、対象にならない。
#
# 使い方: handoff-prune.sh [--dry-run]
#
# 環境変数:
#   HANDOFF_KEEP_DAYS      archive へ移すまでの日数（既定: 5）
#   HANDOFF_ARCHIVE_DAYS   削除するまでの日数（既定: 30。KEEP_DAYS より小さければ KEEP_DAYS に合わせる）
#   CLAUDE_PROJECTS_DIR    memory の親（既定: ~/.claude/projects。テスト用）

set -u

PROJECTS_DIR="${CLAUDE_PROJECTS_DIR:-${HOME}/.claude/projects}"
KEEP_DAYS="${HANDOFF_KEEP_DAYS:-5}"
ARCHIVE_DAYS="${HANDOFF_ARCHIVE_DAYS:-30}"
DRY_RUN=0

for arg in "$@"; do
    case "${arg}" in
        --dry-run) DRY_RUN=1 ;;
        *) echo "handoff-prune.sh: 知らない引数: ${arg}" >&2; exit 64 ;;
    esac
done

# 数値でない・0 の日数は「全部消す」に化けるので既定に戻す（先頭の 0 は 8 進と読まれるので落とす）
case "${KEEP_DAYS}" in
    ''|*[!0-9]*) KEEP_DAYS=5 ;;
esac
case "${ARCHIVE_DAYS}" in
    ''|*[!0-9]*) ARCHIVE_DAYS=30 ;;
esac
[ "${#KEEP_DAYS}" -le 4 ] || KEEP_DAYS=5
[ "${#ARCHIVE_DAYS}" -le 4 ] || ARCHIVE_DAYS=30
KEEP_DAYS="$((10#${KEEP_DAYS}))"
ARCHIVE_DAYS="$((10#${ARCHIVE_DAYS}))"
[ "${KEEP_DAYS}" -gt 0 ] || KEEP_DAYS=5
[ "${ARCHIVE_DAYS}" -ge "${KEEP_DAYS}" ] || ARCHIVE_DAYS="${KEEP_DAYS}"

[ -d "${PROJECTS_DIR}" ] || { echo "引き継ぎの片付け: 対象なし（${PROJECTS_DIR} が無い）"; exit 0; }

# 同時に 1 本だけ動かす（朝の開き直しでは複数のセッションがほぼ同時に /handoff を流す。
# 2 本が同じ索引を読んで書き戻すと、片方が消した行をもう片方が書き戻す）。
# 守れるのは handoff-prune 同士だけ。セッションが索引を書くのと重なる分は守れない
# （読んでから書き戻すまでの一瞬に書かれた行は消える）
LOCK_DIR="${PROJECTS_DIR}/.handoff-prune.lock"
tmp=""
if [ "${DRY_RUN}" -eq 0 ]; then
    if ! mkdir "${LOCK_DIR}" 2>/dev/null && [ -d "${LOCK_DIR}" ]; then
        # 10 分より古い印は、途中で落ちた回の残りとみなして取り直す
        # 取り直しは、印を自分だけの名前へ移してから行う（rmdir → mkdir だと、同時に古いと見た
        # 2 本目が、1 本目の取り直した新しい印を rmdir して 2 本とも動く）。
        # 移したものが古くなければ、他の回が取り直した直後の印を掴んだので、置き直して引く
        steal="${LOCK_DIR}.steal.$$"
        if [ -n "$(find "${LOCK_DIR}" -maxdepth 0 -mmin +10 2>/dev/null)" ] \
            && command mv -f "${LOCK_DIR}" "${steal}" 2>/dev/null; then
            if [ -n "$(find "${steal}" -maxdepth 0 -mmin +10 2>/dev/null)" ] \
                && rmdir "${steal}" 2>/dev/null && mkdir "${LOCK_DIR}" 2>/dev/null; then
                :
            else
                rmdir "${steal}" 2>/dev/null
                mkdir "${LOCK_DIR}" 2>/dev/null
                echo "引き継ぎの片付け: 別の handoff-prune が動いているので何もしない"
                exit 0
            fi
        else
            echo "引き継ぎの片付け: 別の handoff-prune が動いているので何もしない"
            exit 0
        fi
    fi
    # 途中で止められても、印と書きかけの索引を残さない
    trap 'if [ -n "${tmp}" ]; then command rm -f "${tmp}"; fi; rmdir "${LOCK_DIR}" 2>/dev/null' EXIT
    trap 'exit 1' HUP INT TERM
fi

archived=0
deleted=0
failed=0

# find の -mtime +N は「N+1 日以上前」なので 1 引く
keep_arg="+$((KEEP_DAYS - 1))"
archive_arg="+$((ARCHIVE_DAYS - 1))"

for dir in "${PROJECTS_DIR}"/*/memory; do
    [ -d "${dir}" ] || continue

    # 1. 古い引き継ぎを archive/ へ移し、索引の行を消す
    while IFS= read -r file; do
        [ -n "${file}" ] || continue
        base="$(basename "${file}")"
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "archive へ移す（dry-run）: ${file}"
            archived="$((archived + 1))"
            # 削除の日数も過ぎているものは、同じ回のうちに archive から削除される
            if [ -n "$(find "${file}" -type f -mtime "${archive_arg}" 2>/dev/null)" ]; then
                echo "削除する（dry-run・archive へ移した直後）: ${file}"
                deleted="$((deleted + 1))"
            fi
            continue
        fi
        if ! mkdir -p "${dir}/archive"; then
            echo "移せなかった（archive を作れない）: ${file}" >&2
            failed="$((failed + 1))"
            continue
        fi
        # 索引を先に書き換えてから移す。逆順だと、移したあと索引で失敗したときに
        # 次の回はファイルが見つからず、索引の行が残り続ける。
        # この順なら、途中で失敗してもファイルが元の場所に残り、次の回にやり直せる
        index="${dir}/MEMORY.md"
        if [ -f "${index}" ]; then
            tmp="${index}.prune.$$"
            # 索引の行は「](handoff-<名前>.md)」か「](./handoff-<名前>.md)」を含む。それ以外の行はそのまま残す
            if awk -v pat="](${base})" -v pat2="](./${base})" 'index($0, pat) == 0 && index($0, pat2) == 0' "${index}" >| "${tmp}" && command mv -f "${tmp}" "${index}"; then
                tmp=""
            else
                command rm -f "${tmp}"
                tmp=""
                echo "索引の行を消せなかったので移さない: ${index}（${base}）" >&2
                failed="$((failed + 1))"
                continue
            fi
        fi
        if ! command mv -f "${file}" "${dir}/archive/${base}"; then
            echo "移せなかった: ${file}" >&2
            failed="$((failed + 1))"
            continue
        fi
        echo "archive へ移した: ${file}"
        archived="$((archived + 1))"
    done <<EOF
$(find "${dir}" -maxdepth 1 -type f -name 'handoff-*.md' -mtime "${keep_arg}" 2>/dev/null)
EOF

    # 2. archive/ の古い引き継ぎを削除する
    [ -d "${dir}/archive" ] || continue
    while IFS= read -r file; do
        [ -n "${file}" ] || continue
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "削除する（dry-run）: ${file}"
            deleted="$((deleted + 1))"
            continue
        fi
        if command rm -f "${file}" && [ ! -e "${file}" ]; then
            echo "削除した: ${file}"
            deleted="$((deleted + 1))"
        else
            echo "削除できなかった: ${file}" >&2
            failed="$((failed + 1))"
        fi
    done <<EOF
$(find "${dir}/archive" -maxdepth 1 -type f -name 'handoff-*.md' -mtime "${archive_arg}" 2>/dev/null)
EOF
done

echo "引き継ぎの片付け: archive へ ${archived} 件・削除 ${deleted} 件・失敗 ${failed} 件（${KEEP_DAYS} 日で archive、${ARCHIVE_DAYS} 日で削除）"
[ "${failed}" -eq 0 ] || exit 1
exit 0
