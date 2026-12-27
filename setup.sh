#!/bin/bash
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "$0")" && pwd)"
# バックアップはリポ外に置く（.npmrc 等の認証情報が Git 追跡下に紛れ込むのと、
# basename 衝突で settings.json 同士が上書きし合うのを避けるため。元のパス構造を保持する）
BACKUP_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/backups/$(date +%Y%m%d_%H%M%S)"

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[OK]${NC} $1"; }
warn()  { echo -e "${YELLOW}[SKIP]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; }

# Backup existing file/dir（$HOME からの相対パス構造を保持し、同名 basename の衝突を防ぐ）
backup_existing() {
    local dest="$1"

    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        return
    fi

    local rel="${dest#"$HOME"/}"
    local backup_target="$BACKUP_DIR/$rel"
    mkdir -p "$(dirname "$backup_target")"
    mv "$dest" "$backup_target"
    warn "Backed up: $dest -> $backup_target"
}

backup_and_link() {
    local src="$1"
    local dest="$2"

    if [ ! -e "$src" ]; then
        error "Source not found: $src"
        return
    fi

    # If destination is already a symlink to the right place, skip
    if [ -L "$dest" ] && [ "$(readlink "$dest")" = "$src" ]; then
        warn "Already linked: $dest"
        return
    fi

    backup_existing "$dest"

    # Create parent directory if needed
    mkdir -p "$(dirname "$dest")"

    ln -s "$src" "$dest"
    info "Linked: $dest -> $src"
}

echo "=== dotfiles setup ==="
echo "Dotfiles dir: $DOTFILES_DIR"
echo ""

# --- Shell ---
echo "--- Shell ---"
backup_and_link "$DOTFILES_DIR/shell/.zshrc"      "$HOME/.zshrc"
backup_and_link "$DOTFILES_DIR/shell/.zprofile"   "$HOME/.zprofile"
backup_and_link "$DOTFILES_DIR/shell/.zshenv"     "$HOME/.zshenv"
backup_and_link "$DOTFILES_DIR/shell/.zpreztorc"  "$HOME/.zpreztorc"
backup_and_link "$DOTFILES_DIR/shell/.npmrc"      "$HOME/.npmrc"

# --- Git ---
echo "--- Git ---"
backup_and_link "$DOTFILES_DIR/git/.gitconfig"        "$HOME/.gitconfig"
backup_and_link "$DOTFILES_DIR/git/.gitignore_global"  "$HOME/.gitignore_global"

# Set git user.email if not already configured (per-machine: ~/.gitconfig.local)
# NOTE: --global で書くと symlink 先の repo ファイルを汚すので必ず --file で書く
if [ -z "$(git config --includes --global user.email)" ]; then
    printf "Git user.email is not set. Enter your email: "
    read -r GIT_EMAIL
    git config --file "$HOME/.gitconfig.local" user.email "$GIT_EMAIL"
    info "Set git user.email to $GIT_EMAIL (in ~/.gitconfig.local)"
fi

# Register the clean filter that strips Claude Code runtime fields from
# claude/settings.json on `git add` (see .gitattributes / git/strip-claude-runtime.sh).
# Repo-local: the filter only applies to this dotfiles repo. smudge re-adds the stripped marketplace entries from a local snapshot (no-op without one).
git -C "$DOTFILES_DIR" config filter.strip-claude-runtime.clean  "bash $DOTFILES_DIR/git/strip-claude-runtime.sh"
git -C "$DOTFILES_DIR" config filter.strip-claude-runtime.smudge "bash $DOTFILES_DIR/git/strip-claude-runtime.sh --smudge"
info "Registered git clean filter 'strip-claude-runtime' for this repo"

# --- WezTerm ---
echo "--- WezTerm ---"
backup_and_link "$DOTFILES_DIR/terminal/wezterm/wezterm.lua"  "$HOME/.config/wezterm/wezterm.lua"
backup_and_link "$DOTFILES_DIR/terminal/wezterm/keybinds.lua" "$HOME/.config/wezterm/keybinds.lua"

# --- herdr ---
# ~/.config/herdr/ には socket / ログ / session.json も同居するため、
# karabiner のようなディレクトリ symlink にはせず config.toml と equalize-panes.sh だけを張る。
# 注意: `herdr config reset-keys` は config.toml を書き直すので、symlink が
# 実体ファイルに置き換わることがある。使ったあとは ls -l で張り直しを確かめる。
echo "--- herdr ---"
backup_and_link "$DOTFILES_DIR/terminal/herdr/config.toml" "$HOME/.config/herdr/config.toml"
backup_and_link "$DOTFILES_DIR/terminal/herdr/equalize-panes.sh" "$HOME/.config/herdr/equalize-panes.sh"

# --- Neovim ---
echo "--- Neovim ---"
backup_and_link "$DOTFILES_DIR/nvim" "$HOME/.config/nvim"

# --- Karabiner-Elements ---
# 設定保存時に rename されるためファイル単体ではなくディレクトリごと symlink する
echo "--- Karabiner-Elements ---"
backup_and_link "$DOTFILES_DIR/karabiner" "$HOME/.config/karabiner"

# --- VS Code ---
echo "--- VS Code ---"
VSCODE_USER="$HOME/Library/Application Support/Code/User"
if [ -d "$VSCODE_USER" ]; then
    backup_and_link "$DOTFILES_DIR/editor/vscode/settings.json" "$VSCODE_USER/settings.json"
    [ -f "$DOTFILES_DIR/editor/vscode/keybindings.json" ] && \
        backup_and_link "$DOTFILES_DIR/editor/vscode/keybindings.json" "$VSCODE_USER/keybindings.json"
else
    warn "VS Code not installed, skipping"
fi

# --- Cursor ---
echo "--- Cursor ---"
CURSOR_USER="$HOME/Library/Application Support/Cursor/User"
if [ -d "$CURSOR_USER" ]; then
    backup_and_link "$DOTFILES_DIR/editor/cursor/settings.json" "$CURSOR_USER/settings.json"
else
    warn "Cursor not installed, skipping"
fi

# --- Claude Code ---
echo "--- Claude Code ---"
backup_and_link "$DOTFILES_DIR/claude/settings.json"    "$HOME/.claude/settings.json"
backup_and_link "$DOTFILES_DIR/claude/CLAUDE.md"         "$HOME/.claude/CLAUDE.md"
backup_and_link "$DOTFILES_DIR/claude/keybindings.json"  "$HOME/.claude/keybindings.json"
backup_and_link "$DOTFILES_DIR/claude/statusline.sh"     "$HOME/.claude/statusline.sh"
# claude.json is auto-generated by Claude Code; not managed in dotfiles
# effort が未設定のモデルだけ high にする（modelSettings はコミットできないので、マシンごとにここで足す）
# 失敗しても、後ろの hooks・skills のリンクは止めない
bash "$DOTFILES_DIR/claude/scripts/claude-effort-default.sh" "$HOME/.claude/settings.json" \
    || error "effort の既定を足せなかった: $HOME/.claude/settings.json"

# Claude Code hooks (スクリプトと、ガードが参照する許可リスト等の .txt 設定も1本ずつ link)
echo "--- Claude Code Hooks ---"
mkdir -p "$HOME/.claude/hooks"
for hook in "$DOTFILES_DIR/claude/hooks/"*.sh "$DOTFILES_DIR/claude/hooks/"*.txt; do
    [ -f "$hook" ] && backup_and_link "$hook" "$HOME/.claude/hooks/$(basename "$hook")"
done

# Claude Code skills (link each skill dir; plugin-provided skills are managed by the marketplace, not here)
echo "--- Claude Code Skills ---"
mkdir -p "$HOME/.claude/skills"
for skill in "$DOTFILES_DIR/claude/skills/"*/; do
    [ -d "$skill" ] && backup_and_link "${skill%/}" "$HOME/.claude/skills/$(basename "${skill%/}")"
done

# Claude Code agents (link each agent md; plugin-provided agents are managed by the marketplace, not here)
echo "--- Claude Code Agents ---"
mkdir -p "$HOME/.claude/agents"
for agent in "$DOTFILES_DIR/claude/agents/"*.md; do
    [ -f "$agent" ] && backup_and_link "$agent" "$HOME/.claude/agents/$(basename "$agent")"
done

# Claude Code failure catalogs (スタック別の失敗パターンカタログ。agents/CLAUDE.md から参照される)
echo "--- Claude Code Failure Catalogs ---"
mkdir -p "$HOME/.claude/failure-catalog"
for catalog in "$DOTFILES_DIR/claude/failure-catalog/"*.md; do
    [ -f "$catalog" ] && backup_and_link "$catalog" "$HOME/.claude/failure-catalog/$(basename "$catalog")"
done

# Claude Code rules (~/.claude/rules/*.md は CLAUDE.md と同列に、全セッション・全サブエージェントの文脈に毎回入る。
# 置くのは常に効かせたい規約だけ。場面が決まっているものはスキルへ置く。レビューの型は review-push スキルへ移した)
echo "--- Claude Code Rules ---"
mkdir -p "$HOME/.claude/rules"
for rule in "$DOTFILES_DIR/claude/rules/"*.md; do
    [ -f "$rule" ] && backup_and_link "$rule" "$HOME/.claude/rules/$(basename "$rule")"
done
# リポから消した rule のリンク切れを残さない（残ると読めないパスが毎回の起動で引かれる）
for link in "$HOME/.claude/rules/"*.md; do
    if [ -L "$link" ] && [ ! -e "$link" ]; then
        # 消すのはこのリポを指していたリンクだけ（手で置いた別の場所へのリンクは触らない）
        case "$(readlink "$link")" in
            "$DOTFILES_DIR/claude/rules/"*)
                rm -f "$link"
                echo "  removed stale link: $link"
                ;;
        esac
    fi
done

# Claude Code scripts (CLAUDE.md や .zshrc から `~/.claude/scripts/...` として参照される補助スクリプト)
# launchd の plist は $DOTFILES_DIR の絶対パスを直接叩くのでここに依存しないが、
# 手で叩く trace-summary.sh は CLAUDE.md が ~/.claude/scripts/ を指しているため配る。
echo "--- Claude Code Scripts ---"
mkdir -p "$HOME/.claude/scripts"
for script in "$DOTFILES_DIR/claude/scripts/"*.sh "$DOTFILES_DIR/claude/scripts/"*.py; do
    [ -f "$script" ] && backup_and_link "$script" "$HOME/.claude/scripts/$(basename "$script")"
done

# awake は手で打つコマンドなので、PATH の通った ~/.local/bin にも置く（見張りは launchd/ のジョブ）
backup_and_link "$DOTFILES_DIR/claude/scripts/awake.sh" "$HOME/.local/bin/awake"

# --- Codex CLI (hooks: WezTerm タブに Codex の稼働状態を出す) ---
# Codex は Claude と同じ wezterm-status.sh を WEZTERM_STATUS_AGENT=codex で呼ぶ。
# 反映には Codex 側で `/hooks` から trust し直す必要がある（Codex はハッシュ trust）。
echo "--- Codex ---"
backup_and_link "$DOTFILES_DIR/codex/hooks.json" "$HOME/.codex/hooks.json"
# Codex は CLAUDE.md を読まないため、両エージェント共通の運用ルールは AGENTS.md で渡す
# 会社固有の節は ~/.claude/private/AGENTS.codex.md（git 管理外）にあり、Codex は import できないので
# あれば連結した実ファイルを生成する。無ければ従来どおり symlink
CODEX_PRIVATE_AGENTS="${CLAUDE_PRIVATE_DIR:-$HOME/.claude/private}/AGENTS.codex.md"
if [ -f "$CODEX_PRIVATE_AGENTS" ]; then
    codex_agents_tmp="$(mktemp)"
    {
        echo "<!-- setup.sh が生成。編集は codex/AGENTS.md（と ~/.claude/private/AGENTS.codex.md）へ -->"
        cat "$DOTFILES_DIR/codex/AGENTS.md"
        echo
        cat "$CODEX_PRIVATE_AGENTS"
    } > "$codex_agents_tmp"
    # symlink のまま書くとリポ側を上書きするので、symlink / 内容違いのときだけ退避してから置く
    if [ -L "$HOME/.codex/AGENTS.md" ] || ! cmp -s "$codex_agents_tmp" "$HOME/.codex/AGENTS.md"; then
        backup_existing "$HOME/.codex/AGENTS.md"
        mkdir -p "$HOME/.codex"
        cp "$codex_agents_tmp" "$HOME/.codex/AGENTS.md"
        info "Generated: $HOME/.codex/AGENTS.md (codex/AGENTS.md + private)"
    else
        warn "Already up to date: $HOME/.codex/AGENTS.md"
    fi
    rm -f "$codex_agents_tmp"
else
    backup_and_link "$DOTFILES_DIR/codex/AGENTS.md" "$HOME/.codex/AGENTS.md"
fi

# --- mise ---
echo "--- mise ---"
backup_and_link "$DOTFILES_DIR/mise/config.toml" "$HOME/.config/mise/config.toml"

# --- node (~/.local/bin/node) ---
# launchd のジョブやプラグインの hook は PATH が狭く、バージョン管理ツール（nodenv・nvm 等）が
# 入れた node を見つけられないことがある。そういう呼び出し元も探す ~/.local/bin にリンクを置く。
# 既にあるファイルと生きているリンクには触らず、切れたリンクだけ張り直す。
# リンク先は、この setup.sh を流したシェルの PATH で見つかった node。版ごとのパスを返す
# ツールでは版を消すとリンクが切れるので、そのときは setup.sh を流し直す。
echo "--- node ---"
NODE_LINK="$HOME/.local/bin/node"
NODE_SRC="$(command -v node 2>/dev/null || true)"
if [ -x "$NODE_LINK" ]; then
    warn "Already present: $NODE_LINK"
elif [ -e "$NODE_LINK" ]; then
    warn "Not a usable node (left as is): $NODE_LINK"
elif [ -z "$NODE_SRC" ] || [ "${NODE_SRC#/}" = "$NODE_SRC" ] || [ "$NODE_SRC" = "$NODE_LINK" ]; then
    warn "node not found in PATH: $NODE_LINK は作らない"
else
    mkdir -p "$HOME/.local/bin"
    ln -sfn "$NODE_SRC" "$NODE_LINK"
    info "Linked: $NODE_LINK -> $NODE_SRC"
fi

# --- launchd (launchd/*.plist.template) ---
# plist はマシンごとに異なる絶対パス（$HOME / dotfiles の置き場）を含むため symlink できない。
# リポにはプレースホルダ入りのテンプレートだけを置き、ここで実パスを埋めて生成する。
# 内容が変わったときだけ bootout → bootstrap で読み直させる。
echo "--- launchd ---"
mkdir -p "$HOME/Library/LaunchAgents"
LAUNCHD_FAILED=0
# 対象は launchd/ のテンプレート全部（ジョブを足したときにここを直し忘れないよう、ラベルを並べない）
for LAUNCHD_TEMPLATE in "$DOTFILES_DIR"/launchd/*.plist.template; do
    LAUNCHD_LABEL="$(basename "$LAUNCHD_TEMPLATE" .plist.template)"
    LAUNCHD_PLIST="$HOME/Library/LaunchAgents/${LAUNCHD_LABEL}.plist"

    if [ ! -f "$LAUNCHD_TEMPLATE" ]; then
        error "Source not found: $LAUNCHD_TEMPLATE"
        LAUNCHD_FAILED=1
        continue
    fi

    LAUNCHD_RENDERED="${LAUNCHD_PLIST}.new"
    if ! sed -e "s|__DOTFILES_DIR__|${DOTFILES_DIR}|g" \
             -e "s|__HOME__|${HOME}|g" \
             "$LAUNCHD_TEMPLATE" > "$LAUNCHD_RENDERED"; then
        command rm -f "$LAUNCHD_RENDERED"
        error "Failed to render: $LAUNCHD_TEMPLATE"
        LAUNCHD_FAILED=1
        continue
    fi

    # 旧版は plist を symlink していた。symlink のままなら内容が同じでも作り直す
    if [ -f "$LAUNCHD_PLIST" ] && [ ! -L "$LAUNCHD_PLIST" ] && cmp -s "$LAUNCHD_RENDERED" "$LAUNCHD_PLIST"; then
        command rm -f "$LAUNCHD_RENDERED"
        warn "Already up to date: $LAUNCHD_PLIST"
    else
        backup_existing "$LAUNCHD_PLIST"
        mv "$LAUNCHD_RENDERED" "$LAUNCHD_PLIST"
        info "Generated: $LAUNCHD_PLIST"
        # 古い定義が居座らないよう、ロード済みなら一度外す
        launchctl bootout "gui/$(id -u)/${LAUNCHD_LABEL}" 2>/dev/null || true
    fi

    if launchctl print "gui/$(id -u)/${LAUNCHD_LABEL}" >/dev/null 2>&1; then
        warn "launchd already loaded: ${LAUNCHD_LABEL}"
    elif launchctl bootstrap "gui/$(id -u)" "$LAUNCHD_PLIST"; then
        info "launchd loaded: ${LAUNCHD_LABEL}"
    else
        # 上で bootout した直後にここへ来ると、ジョブは止まったまま誰にも気づかれない。
        # 黙って完走させず、最後に exit 1 して setup.sh の失敗として見せる
        error "launchctl bootstrap failed: ${LAUNCHD_PLIST}"
        error "  再試行: launchctl bootstrap gui/$(id -u) ${LAUNCHD_PLIST}"
        LAUNCHD_FAILED=1
    fi
done

# --- Git hooks (dotfiles リポ自身の pre-commit) ---
echo "--- Git hooks ---"
if git -C "$DOTFILES_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    git -C "$DOTFILES_DIR" config core.hooksPath .githooks
    info "git core.hooksPath -> .githooks"
else
    warn "dotfiles is not a git repo, skipping hooksPath"
fi

if [ "$LAUNCHD_FAILED" -ne 0 ]; then
    echo ""
    error "launchd ジョブを読み込めませんでした。上の launchctl エラーを見て解消してください"
    exit 1
fi

# --- git 管理外でマシンごとに手で置くファイルの有無（無いと黙って無効になるもの） ---
# 一覧は「$HOME からの相対パス|無いと何が効かなくなるか」。コードが読みに行くものだけを載せる。
# 中身は読まない・表示しない。欠けていても setup.sh は失敗させない（表示だけ）
check_local_only_files() {
    local entry rel desc
    local tilde='~'
    local missing=0
    local list='.claude/private/AGENTS.codex.md|Codex に会社固有の節が入らない（setup.sh が読む）
.claude/private/judgment-axes.md|判断の軸を差し込む hook が何も出さない
.claude/private/gh-trusted-orgs.txt|会社固有の org が信頼扱いにならず、gh / git push のガードが止まる
.claude/private/webfetch-allowed-domains.txt|会社固有の WebFetch 許可ドメインが効かず、毎回確認になる
.claude/private/morning-prep-repos.txt|morning-prep が登録リポを pull しない
.claude/private/morning-prep-marketplaces.txt|morning-prep がプラグインを更新しない
.claude/private/strip-marketplaces.txt|settings.json から会社プラグインの設定を除去する filter が空振りする
.claude/outbound-allowlist.env|対人送信ガードの許可リストが空になり、Slack の呼びかけが全部ブロックされる
.claude/settings.local.json|機械固有の許可ルール・deny（秘密ファイルの Read deny 等）が無い'
    echo "--- このマシンに手で置くファイル（git 管理外） ---"
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        rel="${entry%%|*}"
        desc="${entry#*|}"
        if [ -e "$HOME/$rel" ]; then
            info "${tilde}/$rel あり"
        else
            warn "${tilde}/$rel が無い: $desc"
            missing=$((missing + 1))
        fi
    done <<< "$list"
    if [ "$missing" -gt 0 ]; then
        echo "  （${missing} 件が未配置。必要なものは旧マシンからコピーするか、雛形から作る）"
    fi
    return 0
}
check_local_only_files

echo ""
echo "=== Setup complete ==="
echo ""
echo "Next steps:"
echo "  1. Install Homebrew:  /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
echo "  2. Install packages:  brew bundle --file=$DOTFILES_DIR/Brewfile"
echo "  3. Install anyenv:    anyenv install --init && anyenv install nodenv && anyenv install pyenv && anyenv install rbenv"
echo "  4. Install Node:      nodenv install 20.19.5 && nodenv global 20.19.5"
echo "  5. Install Python:    pyenv install 3.11.0 && pyenv global 3.11.0"
echo "  6. Install Ruby:      rbenv install 3.4.6 && rbenv global 3.4.6"
echo "  7. Install mise tools: mise install"
echo "  8. Auth GitHub:       gh auth login"
echo "  9. Install gh-stack:  gh extension install github/gh-stack  # スタックPR運用（gh stack link）で使用"
echo " 10. Auth GCP:          gcloud auth login && gcloud auth application-default login"
echo " 11. Claude Code settings.local.json は手動で設定（許可ルール・プラグイン等）"
echo " 12. 対人送信ガードの許可リスト（任意。設定しなければ Slack メンションは全部ブロック）:"
echo "     cp claude/outbound-allowlist.env.sample ~/.claude/outbound-allowlist.env  # 実値を書く"
echo " 13. gog は brew で入れない。Developer ID 署名版を ~/.local/bin/gog に置く（Brewfile の gogcli のコメント参照）"
echo " 14. awake（画面を消したまま眠らせない）の sudo 登録: awake setup"
