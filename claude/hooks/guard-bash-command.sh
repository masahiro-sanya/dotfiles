#!/usr/bin/env bash
# Claude Code PreToolUse hook (Bash)
# CLAUDE.md の散文ルールの機械化:
#   - grep/find をコマンド位置で検知してブロックし rg/fd へ誘導
#   - git の --no-verify をブロック（「テストを無効化・スキップしない」）
#   - main/master への直接 git commit をブロック（「feature branchで作業」）
#   - 監査ログ（guard-hits / hooks-error / traces）の削除・上書きをブロック
#   - --dangerously-skip-permissions の実行をブロック（社内の AI 利用ガイドライン）
#   - gh pr edit/create・gh issue edit に空・存在しない --body-file を渡すのをブロック（本文の全消し防止）
# exit 2 + stderr で Claude にブロック理由が差し戻される

set -u

# fail-open（入力異常で exit 0）する経路の痕跡を残す。ログ失敗で hook 自体は壊さない。
# テスト用に HOOKS_ERROR_LOG で差し替え可。
HOOKS_ERROR_LOG="${HOOKS_ERROR_LOG:-${HOME}/.claude/hooks-error.log}"
log_fail() {
    echo "$(date '+%Y-%m-%dT%H:%M:%S%z') guard-bash-command.sh: $1" >> "${HOOKS_ERROR_LOG}" 2>/dev/null || true
}

# jq が入力パースに失敗したときの診断文字列。生データ（コマンド全文＝機密の恐れ）は残さず、
# 入力バイト数と jq のパースエラー位置（何バイト目で切れたか）だけを残して真因を次回捕捉する。
diag_input() {
    _bytes="$(printf '%s' "$1" | /usr/bin/wc -c | /usr/bin/tr -d ' ')"
    _jqerr="$(printf '%s' "$1" | /usr/bin/jq -r '.' 2>&1 1>/dev/null | /usr/bin/tr '\t\n' '  ' | /usr/bin/cut -c1-160)"
    printf 'bytes=%s jqerr=[%s]' "${_bytes}" "${_jqerr}"
}

# ブロック（exit 2）発火を1行TSVで記録する。誤爆・死物を後から追うためのテレメトリ。
# ベストエフォート: 記録に失敗してもブロック自体は壊さない。テスト用に GUARD_HITS_LOG で差し替え可
GUARD_HITS_LOG="${GUARD_HITS_LOG:-${HOME}/.claude/guard-hits.log}"
log_block() {
    detail="$(printf '%s' "$2" | /usr/bin/tr '\t\n' '  ' | /usr/bin/cut -c1-200)"
    printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" 'guard-bash-command' "$1" "${detail}" \
        >> "${GUARD_HITS_LOG}" 2>/dev/null || true
}

input="$(cat)"
cmd="$(printf '%s' "${input}" | /usr/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
jq_status=$?
if [ "${jq_status}" -ne 0 ]; then
    log_fail "jq parse failed (exit ${jq_status}) $(diag_input "${input}")"
    exit 0
fi
# command キー不在は Bash 以外のペイロード等の正常 skip（ログしない）
[ -z "${cmd}" ] && exit 0

# コマンド位置（行頭・パイプ・; & の直後・$( や ` の直後）のみ検知する。
# 境界: `git grep` や引数・文字列中の grep/find は許容（コマンド位置に来ないため）。
# 検知漏れ許容: xargs/env/time 経由の間接実行までは追わない。
cmd_pos='(^|[|;&(]|\$\(|`)[[:space:]]*(command[[:space:]]+)?(sudo[[:space:]]+)?'

# クォート内（コミットメッセージ・rg のパターン等のデータ）を除去した形。
# grep/find・--no-verify・git commit の判定はこちらを使い、データとしての言及で誤爆させない。
# 実測: `rg -n -e 'a|grep b' f` のようにクォート内の | をパイプと誤認して grep 判定が誤爆していた。
# 併せて `||`（論理 OR）を `;` に正規化する。下の grep_pos はパイプ受け側を許可するために
# アンカーから | を外しており、正規化しないと `false || grep -rn x src/` が素通りするため。
# `||` の後ろは前段の出力を受けない独立コマンド＝コードベース検索そのものなので検知対象。
# 既知の穴: コマンド語自体をクォートした形（`"grep" -rn x .`）は語ごと消えて検知できない。
# クォートを剥がして中身を残す形にすると `rg -n 'a|grep b'` の誤爆が戻るため、そのまま許容する
# （このガードは自分の手癖を直すためのもので、回避を試みる相手を想定した境界ではない）。
cmd_stripped="$(printf '%s' "${cmd}" | /usr/bin/perl -0777 -pe "s/\"[^\"]*\"//gs; s/'[^']*'//gs; s/\|\|/;/gs" 2>/dev/null || printf '%s' "${cmd}")"

# リモートシェル（adb shell / docker exec / ssh 等）の内側には rg/fd が無いが、
# そのための専用の除外は置かない。実測: guard-hits.log にある該当 5 件はいずれも
# 内側のコマンドがクォート内（= cmd_stripped で消える）か、コマンド位置に来ない
# （`docker compose exec -T app grep ...` の grep は区切り直後ではない）ため、
# 下の 2 つの判定だけで既に素通りする。
# 「行に ssh/docker exec 等を含むならスキップ」という形の除外は、
# `ssh host true && grep -rn secret .` でガード全体を迂回できてしまうので採らない。

# grep はパイプの受け側を検知しない（cmd_pos から | を外した grep_pos を使う）。
# `git show | grep` や `rg ... | grep` は既に別コマンドが出した出力の絞り込みで、
# rg に替えても速度も gitignore 考慮も効かない＝ルールの狙い（コードベース検索は rg）の外側。
# 実測: grep 差し戻し 342 件のうち 156 件がこの形で、往復コストだけ払っていた。
# 検知漏れ許容: `true | grep -rn pattern src/` のような前置きパイプ経由の検索は素通りする。
grep_pos='(^|[;&(]|\$\(|`)[[:space:]]*(command[[:space:]]+)?(sudo[[:space:]]+)?'

# さらに「コードベース検索の形をしている grep」だけに絞る。
# ルールの狙いは速度と gitignore 考慮なので、どちらも効かない使い方は対象外:
#   - 単一ファイルの grep（grep -n pattern path/to/one.md）
#   - 引数を取らない grep（grep --version、パイプ後の再絞り込み）
# 実測: 発火 260 件のうち狙いに合致したのは 40 件（15%）で、残り 85% は
# ブロック→書き直しの往復コストだけ払っていた（guard-hits.log 2026-07-08〜08-26）。
# 検知する形（次の区切りまでの範囲に現れたとき）:
#   -r/-R を含む短オプション（-rn, -rln, -nr 等）/ --recursive
#   --include / --exclude-dir（複数ファイル走査が前提）
#   グロブ * / 末尾が / のディレクトリ指定
# オプション判定と探索対象判定は前置きの形が違うので 2 本に分ける。
# オプション側は「区切り直後 or 空白直後の - 」に限定する。単に [[:space:]]- とすると
# grep 直後の空白を消費済みで -rn を拾えず、逆に空白を要求しないと --version の
# "-version" が -(ve)(r)(sion) として再帰オプションに誤マッチする（両方とも実測で確認）。
grep_opt='[[:space:]]+([^|;&]*[[:space:]])?(-[[:alnum:]]*[rR][[:alnum:]]*([[:space:]]|$)|--recursive|--include|--exclude-dir)'
grep_target='[[:space:]][^|;&]*(\*|[^[:space:]]/([[:space:]]|$))'
if printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${grep_pos}(grep|egrep|fgrep)${grep_opt}" \
    || printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${grep_pos}(grep|egrep|fgrep)${grep_target}"; then
    log_block "grep-blocked" "${cmd}"
    echo "コードベース検索に grep は使わない（CLAUDE.md）。rg（ripgrep）で書き直してください。例: rg -n 'pattern' path/" >&2
    exit 2
fi

# find は stdin を読まないため、パイプの受け側でもファイルシステム検索のまま＝ cmd_pos のまま検知する。
#
# ただし fd に置き換えられない形は素通しする（実測 186 件中 76 件がこれに該当）:
#   - -exec / -mtime / -newer / -size / -delete / -prune / -depth
#     ＝ fd に等価形が無い、または意味が変わるもの
#   - find / や find ~ の全体探索
#     ＝ コードベース検索ではなく、fd は隠しファイル・ignore の既定が違って等価にならない
#   - -o / -or（条件の OR）＝ fd に等価形が無い
#   - 探索の起点が隠しディレクトリ配下（~/.claude/plugins 等）
#     ＝ fd は既定で隠しファイルを見ないので、素直に置き換えると結果が変わる
#     （2026-09-15〜22 に `find ~/.claude/plugins -iname ...` と `-iname A -o -iname B` で 20 回超の連続ブロック）
# 残る「特定ディレクトリ配下の -name/-iname 検索」だけが fd の素直な置き換え対象。
find_skip='([^|;&]*(-exec|-mtime|-newer|-size|-delete|-prune|-depth([[:space:]]|$)|[[:space:]]-o(r)?([[:space:]]|$)))'
find_root='[[:space:]]+(/|~|\$HOME)([[:space:]]|$)'
find_hidden='[[:space:]]+[^[:space:]]*/\.[A-Za-z0-9_]'
if printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${cmd_pos}find([[:space:]]|$)" \
    && ! printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${cmd_pos}find[[:space:]]${find_skip}" \
    && ! printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${cmd_pos}find${find_root}" \
    && ! printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${cmd_pos}find${find_hidden}"; then
    log_block "find-blocked" "${cmd}"
    echo "ディレクトリ配下のファイル検索に find は使わない（CLAUDE.md）。fd で書き直す: find <dir> -name/-iname 'X' → fd 'X' <dir>（小文字パターンは既定で大文字小文字無視）。gitignore/隠しファイルも含めるなら fd -H -I 'X' <dir>。拡張子検索は fd -e go。-exec/-mtime/-o 等、/ 直下の全体探索、隠しディレクトリ起点はブロックしていない" >&2
    exit 2
fi

# -f を持たない rm / mv をブロック（prezto safe-ops の -i エイリアス由来の「無言失敗」を止める）。
#
# この環境のエイリアス（~/.zprezto/modules/utility/init.zsh:71-76、実測で確認）:
#   rm='rm -i' / mv='mv -i' / cp='cp -i' / ln='ln -i'
# 2026-09-03 に scratchpad で実測した挙動:
#   -f 無しの rm  → `rm -i <path>` に展開。確認に答えられず削除されないまま exit 0（無言失敗）
#   -f 付きの rm  → `rm -i -f <path>`。-f が -i を上書きして削除される（man rm「-f overrides -i」）
#   -f 無しの mv  → `mv -i a b`。b が既存だと移動されないまま exit 0（rm と同じ無言失敗）
#   -f 付きの mv  → 上書きされる
#   cp / ln は -i 付きで衝突すると exit 1 で落ちるため無言失敗にならない → ここでは対象にしない
#     （cp は -f を足しても -i が勝つので、上書きしたいときは `command cp` を使う）
# したがって止めるべきは「-f を持たない rm / mv」だけ。
#
# 実測: bare-rm-blocked は全期間 271 件、うち 265 件（97%）が既に -f 付きで、
# ブロック→書き直しの往復コストだけ払っていた（~/.claude/guard-hits.log 全期間、2026-09-03 集計）。
# 残り 6 件はいずれも本当に -f 無しで、絞ったあとも従来どおり止まる。
# この 271 件は rm の実測で、mv の分は含まない。mv は「移動先が既存のときだけ無言失敗」
# なので、ただのリネームまで -f を要求することになる（＝新規に出る誤ブロック）。
# それでも対象に残すのは、フックの時点で移動先の存在を判定できず、危険なのは
# 「上書きのつもりが起きていない」側だから。回避は `mv -f` の 3 文字で済む。
# grep を 85% の無駄を根拠に絞ったのと同じ判断で、安全側の網（無言失敗の検知）は落としていない。
#
# grep/find と違い、判定は cmd_stripped ではなく生の cmd で行う（クォート内の言及でも発火する）。
# これは意図的な据え置き。cmd_stripped に替えて救えるのは実測 1.3% だけで、緩める根拠が無い。
#
# 正規の回避形である `command rm` / `sudo rm`（どちらもエイリアスを迂回する）は許可したいので、
# cmd_pos の command/sudo プレフィックス付きアンカーは使わず、区切り直後の rm / mv だけを見る。
# `command rm` / `git mv` は rm/mv が区切り直後に来ないため一致しない。
#
# 判定に perl を使うのは、ERE に否定先読みが無く「-f を含まない出現」を grep -E で書けないため
# （1 行に安全な形と危険な形が混在するので、出現ごとに見分ける必要がある）。
# /m を付けるのは -0777（全体を 1 スカラで読む）と組み合わせるため。付けないと ^ が
# 文字列先頭にしか当たらず、`cd /x\nrm foo` のように 2 行目以降にある rm を取りこぼす
# （grep は行単位だったので従来は拾えていた＝退行）。
# 引数側を [^|;&\n]* にするのも同じ理由で、改行をまたぐと次の行の -f（`grep -f pat` 等）を
# 自分の -f と誤読して、-f 無しの rm を素通りさせてしまう。
# -f の検出に --force も含める（`rm --force` は -[A-Za-z]*f に一致せず誤ブロックになる）。
unsafe_del="$(printf '%s' "${cmd}" | /usr/bin/perl -0777 -ne '
    while (/(?:^|[|;&(`\n]|\$\()[ \t]*(rm|mv)([ \t]+[^|;&\n]*|[ \t]*$)/gm) {
        my ($name, $args) = ($1, $2);
        next if $args =~ /(?:^|[ \t])(?:-[A-Za-z]*f|--force)/;
        print $name;
        last;
    }
' 2>/dev/null)"
if [ -n "${unsafe_del}" ]; then
    log_block "bare-${unsafe_del}-blocked" "${cmd}"
    if [ "${unsafe_del}" = "rm" ]; then
        echo "-f の無い素の rm は使わない。この環境の rm は -i エイリアスで、非対話実行だと削除されないまま exit 0 になる（無言失敗）。-f を付けるか command rm -f で実行し、削除後に ls で裏取りしてください。" >&2
    else
        echo "-f の無い素の mv は使わない。この環境の mv は -i エイリアスで、移動先が既存だと移動されないまま exit 0 になる（無言失敗）。-f を付けるか command mv で実行し、移動後に ls で裏取りしてください。" >&2
    fi
    exit 2
fi

# 監査ログの改変防止（社内の AI 利用ガイドライン「検知の回避をしない・監査ログを正当な理由なく
# 削除しない」の機械化）。対象: ~/.claude/guard-hits.log（guard 発火テレメトリ）・
# ~/.claude/hooks-error.log（fail-open 痕跡）・~/.claude/logs/traces/（trace ログ）。
# 破壊系コマンド（rm/mv/shred/unlink/truncate/tee/dd）が同一パイプライン区切り内で
# 監査ログパスに触れる、または上書きリダイレクト（> / >|。追記 >> は対象外）が監査ログを
# 指すときブロックする。読み取り（cat/rg/tail 等）・バックアップコピー（cp）・追記は許可。
# クォートで包んだパスでも改変はできてしまうため、quote-strip 前の生コマンドで判定する。
# 検知漏れ許容: sed -i / perl -i 等の in-place 編集や間接実行までは追わない。
audit_paths='\.claude/(guard-hits\.log|hooks-error\.log|logs/traces)'
if printf '%s\n' "${cmd}" | /usr/bin/grep -qE "${cmd_pos}(rm|mv|shred|unlink|truncate|tee|dd)[[:space:]][^|;&]*${audit_paths}" \
    || printf '%s\n' "${cmd}" | /usr/bin/grep -qE "(^|[^>])>[|]?[[:space:]]*[^[:space:]>]*${audit_paths}"; then
    log_block "audit-log-tamper-blocked" "${cmd}"
    echo "監査ログ（~/.claude/guard-hits.log・hooks-error.log・logs/traces/）の削除・移動・上書きはしない（社内の AI 利用ガイドライン: 監査ログを正当な理由なく削除しない）。読み取りと追記（>>）は可能。整理が必要ならユーザーが手動で行ってください。" >&2
    exit 2
fi

# 以降の --no-verify / git commit 検知も cmd_stripped（上で算出）で行う。
# コミットメッセージ本文に書いただけで誤爆しないようにするため。

# 権限確認の一括スキップ禁止（社内の AI 利用ガイドラインの機械化）。
# クォート内の言及（ドキュメント・メッセージ）は cmd_stripped で除去済みのため誤爆しない。
if printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -q -- '--dangerously-skip-permissions'; then
    log_block "dangerously-skip-blocked" "${cmd_stripped}"
    echo "--dangerously-skip-permissions は実行しない・提案しない（社内の AI 利用ガイドライン: 権限確認の一括スキップ禁止）。権限が要る操作は通常の許可フローで進めてください。" >&2
    exit 2
fi

if printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${cmd_pos}git[[:space:]][^|;&]*[[:space:]]--no-verify"; then
    log_block "no-verify-blocked" "${cmd_stripped}"
    echo "--no-verify は禁止（CLAUDE.md「テストを無効化・スキップしない」）。フックが失敗するなら原因を修正してください。" >&2
    exit 2
fi

# main/master への直接 commit をブロック（「feature branchで作業、mainには直接コミットしない」）
# 例外: リポ root に .claude-allow-main マーカーがあるリポ（main 直運用のメモ系リポ等）は許可。
# detached HEAD（branch --show-current が空）はリベース等の正当な操作なので許可。
#
# 判定するのは「その commit が実際に走るディレクトリ」のブランチ。PWD だけで見ると、
# main のチェックアウトから `cd <worktree> && git commit` を誤って止め、
# 逆に feature 側から `cd <main のリポ> && git commit` を通してしまう。
#   - cd は出てきた順に追い、( ) の中・`|` の左・`&` で裏に回した cd は、抜けたら元へ戻す
#   - 読めない cd（変数・cd -・存在しない先）は PWD に戻して判定する
#   - 読めない git -C は判定しない（別リポを指すのが普通で、PWD で止めると誤爆する）
# 検知漏れ許容: 変数の中身・pushd・heredoc 本文の中の cd までは区別しない。
commit_dirs=""
case "${cmd}" in
*commit*)
    commit_dirs="$(printf '%s' "${cmd}" | GUARD_CWD="${PWD}" /usr/bin/perl -0777 -ne '
        my $base = $ENV{GUARD_CWD};
        my @q;
        # 引用符の中身は番号付きの印に置き換え、cd / -C の引数に使われたときだけ戻す
        s/"([^"]*)"|\x27([^\x27]*)\x27/push @q, defined $1 ? $1 : $2; "\x01$#q\x02"/gse;
        s/\|\|/;/g;
        s/\\\n/ /g;
        my $resolve = sub {
            my ($path, $cwd) = @_;
            $path =~ s/^~(?=\/|\z)/$ENV{HOME}/;
            $path =~ s/\x01(\d+)\x02/$q[$1]/g;
            $path =~ s/^\$(?:HOME\b|\{HOME\})/$ENV{HOME}/;
            return undef if $path eq "" || $path eq "-" || $path =~ /[\$`\\\n]/;
            $path = "$cwd/$path" unless $path =~ /^\//;
            return -d $path ? $path : undef;
        };
        my $cwd = $base;
        # $list は「;」か改行からの、$part は「&&」「|」からの開始時点の場所。
        # 「&」と「|」の左側は別プロセスで走るので、そこでの cd は後ろに効かせない
        my ($list, $part) = ($base, $base);
        my @stack;
        my $arg = qr/[^\s|;&()<>]+/;
        while (/(\()|(\))|(?:^|(?<=[|;&(`]))\s*(?:command\s+)?(?:sudo\s+)?(?:(cd)(?=[\s;&|()<>]|\z)([^\n;&|()]*)|git(?:\s+-C\s+($arg))?\s+(commit)(?=[\s;&|)]|\z))|([;\n]|&&|(?<!>)\||(?<![<>|])&(?!>))/gm) {
            if (defined $1) { push @stack, [$cwd, $list, $part]; $list = $part = $cwd; }
            elsif (defined $2) { ($cwd, $list, $part) = @{pop @stack} if @stack; }
            elsif (defined $7) {
                if ($7 eq "&") { $cwd = $part = $list; }
                elsif ($7 eq "|") { $cwd = $part; }
                elsif ($7 eq "&&") { $part = $cwd; }
                else { $list = $part = $cwd; }
            }
            elsif (defined $3) {
                # 引数の無い cd だけを HOME とみなす。`cd $(...)` は "$" が残り、読めない cd になる
                my $rest = $4;
                $rest =~ s/(?:(?<=\s)\d+)?[<>].*//s;
                $rest =~ s/(?<=\s)#.*//s;
                $rest =~ s/^\s+(?:-[LPe]+(?:\s+|\z))*(?:--(?:\s+|\z))?//;
                my ($word) = $rest =~ /(\S+)/;
                my $to = defined $word ? $resolve->($word, $cwd) : $ENV{HOME};
                $cwd = defined $to ? $to : $base;
            }
            else {
                my $dir = defined $5 ? $resolve->($5, $cwd) : $cwd;
                print "$dir\n" if defined $dir;
            }
        }
    ' 2>/dev/null)"
    commit_dirs_status=$?
    if [ "${commit_dirs_status}" -ne 0 ]; then
        log_fail "commit dir scan failed (exit ${commit_dirs_status}); fallback to PWD"
        if printf '%s\n' "${cmd_stripped}" | /usr/bin/grep -qE "${cmd_pos}git[[:space:]]+commit([[:space:]]|$)"; then
            commit_dirs="${PWD}"
        fi
    fi
    ;;
esac
while IFS= read -r commit_dir; do
    [ -z "${commit_dir}" ] && continue
    branch="$(git -C "${commit_dir}" branch --show-current 2>/dev/null || true)"
    if [ "${branch}" = "main" ] || [ "${branch}" = "master" ]; then
        repo_root="$(git -C "${commit_dir}" rev-parse --show-toplevel 2>/dev/null || true)"
        if [ -n "${repo_root}" ] && [ ! -f "${repo_root}/.claude-allow-main" ]; then
            log_block "main-commit-blocked" "branch=${branch} ${cmd_stripped}"
            echo "main には直接コミットしない（CLAUDE.md）。feature branch を切ってから commit してください（例: git checkout -b feat/xxx）。判定した場所: ${commit_dir}。このリポで main 直コミットを許可する場合はユーザー承認の上 repo root に .claude-allow-main を置く。" >&2
            exit 2
        fi
    fi
done <<COMMIT_DIRS
${commit_dirs}
COMMIT_DIRS

# gh pr edit / gh pr create / gh issue edit の --body-file（-F）に、
# 存在しない・空白だけ（0 バイトを含む）のファイルを渡すのをブロック。
# gh は空ファイルでもそのまま通し、edit なら本文を全部消し、create なら本文の無い PR を作る。
# 存在しないファイルは gh がエラーで止まるが、本文ファイルの書き込み失敗に気づかないまま
# 同じやり方で再試行を重ねる元になるので、ここで理由を返して止める。
# 実測: 2026-09-04、失敗したコマンドのリダイレクトが先に作った 0 バイトのファイルを
# 別の文で渡して PR 本文を全消しした（復旧は GraphQL の userContentEdits から）。
# 素通しする形:
#   - `-`（stdin）、変数・コマンド置換・プロセス置換・グロブを含むパス（フック時点で中身を決められない）
#   - 引用符の中に書かれた gh コマンド（--title / --body の文言・コミットメッセージ・bash -c の中身）
#   - 引用符の途中で切れたパス・バックスラッシュを含むパス・`~user`（正しく取り出せない）
#   - 同じコマンド内でそのパスに別の言及があるもの（`... >| f && gh pr edit -F f` のように
#     フック時点の中身が古い。`test -s f && ...` の確認付きもここに入る）
#   - 存在しない相対パスで、コマンド内に cd があるもの（cd 先を追わないので解決先が違いうる）
#   - 通常ファイル以外（/dev/stdin 等）
# 相対パスはペイロードの cwd（無ければ PWD）から解決する。`cd x && gh ...` の cd は追わない。
hook_cwd="$(printf '%s' "${input}" | /usr/bin/jq -r '.cwd // empty' 2>/dev/null)"
[ -z "${hook_cwd}" ] && hook_cwd="${PWD}"
body_files="$(printf '%s' "${cmd}" | /usr/bin/perl -0777 -ne '
    # --body-file / -F の直後以外の引用符の中身（--title・--body の文言、コミットメッセージ）を伏せる。
    # 伏せないと `--title "fix --body-file guard"` の guard を本文ファイルと取り違えて止める。
    (my $s = $_) =~ s/((?:--body-file(?:=|[ \t]+)|-F[ \t]+))?("[^"]*"|\x27[^\x27]*\x27)/defined $1 ? "$1$2" : "Q"/ge;
    # 先にリスト文脈で全部拾う（while (//g) の中で $_ に別の //g をかけると pos が戻って無限ループする）
    # パスは ; & | ( ) < > の手前で切る（`-F f; echo` や `$(gh ... -F f)` の記号をパスに含めない）
    my @raws = $s =~ /(?:^|[|;&(`\n]|\$\()[ \t]*(?:command[ \t]+)?gh[ \t]+(?:-R[ \t]+\S+[ \t]+)?(?:pr[ \t]+(?:edit|create)|issue[ \t]+edit)\b[^|;&\n]*?(?:--body-file(?:=|[ \t]+)|-F[ \t]+)([^\s;&|()<>]+)/gm;
    for my $raw (@raws) {
        # 引用符で始まって閉じていない（空白入りのパスが途中で切れた）ものは取り出せていない
        next if $raw =~ /^["\x27]/ && $raw !~ /^(["\x27]).*\1$/;
        (my $p = $raw) =~ s/^["\x27]|["\x27]$//g;
        next if $p eq "" || $p eq "-" || $p =~ /[\$`\\*?\[]/ || $p =~ /^~[^\/]/;
        # 部分一致で数えると短い名前（f 等）が --body-file 自身に当たるので、語の境界で数える
        my $n = () = /(?:^|[\s=>"\x27])\Q$p\E(?=$|[\s"\x27;&|)])/g;
        next if $n > 1;
        print "$p\n";
    }
' 2>/dev/null)"
if [ -n "${body_files}" ]; then
    has_cd=0
    printf '%s\n' "${cmd}" | /usr/bin/grep -qE '(^|[|;&(]|\$\(|`)[[:space:]]*(builtin[[:space:]]+)?(cd|pushd)([[:space:]]|$)' && has_cd=1
    while IFS= read -r bf; do
        is_rel=0
        case "${bf}" in
            \~ | \~/*) bf="${HOME}${bf#\~}" ;;
            /*) ;;
            *) bf="${hook_cwd}/${bf}"; is_rel=1 ;;
        esac
        if [ ! -e "${bf}" ]; then
            [ "${is_rel}" -eq 1 ] && [ "${has_cd}" -eq 1 ] && continue
            log_block "gh-missing-body-file-blocked" "${cmd}"
            echo "--body-file に渡すファイルがありません（${bf}）。本文ファイルの書き込みが失敗している可能性があります。同じやり方で再試行せず、ファイルを書けたか（test -s）確かめてから渡してください。" >&2
            exit 2
        fi
        if [ -f "${bf}" ] && ! /usr/bin/grep -q '[^[:space:]]' "${bf}" 2>/dev/null; then
            log_block "gh-empty-body-file-blocked" "${cmd}"
            echo "--body-file に渡すファイルが空です（${bf}）。gh は空でもそのまま通し、edit は本文を全部消し、create は本文の無い PR を作ります。本文を取り直し、test -s で中身があることを確かめてから渡してください（取得と投入は 1 本の && で繋ぐ）。" >&2
            exit 2
        fi
    done <<EOF
${body_files}
EOF
fi

exit 0
