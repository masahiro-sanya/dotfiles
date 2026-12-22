---
name: review-push
description: ローカルレビューを指摘ゼロまで収束させてから commit / push する個人ワークフロー。code-review --fix を反復し、通過した HEAD を記録して push する。レビューゲート付きリポ（.claude-review-gate）では push 前に必須。Use when user says "/review-push", "レビューしてpush", "レビュー通してプッシュ", "レビュー通ったらpush", "review push".
---

# review-push: ローカルレビュー収束 → commit → push

push する前にローカルでレビューを回し、指摘がゼロになった状態だけを外に出すための個人ワークフロー。`.claude-review-gate` があるリポでは PreToolUse hook（`guard-review-push.sh`）がこのスキルの通過記録なしの push をブロックする。

## 手順

### 1. 対象差分の確認

```bash
git status --short
git log --oneline @{upstream}..HEAD 2>/dev/null || git log --oneline origin/HEAD..HEAD
```

未コミットの変更 + 未 push のコミットがレビュー対象。差分ゼロなら「push するものがない」で終了。
feature branch であることを確認する（main 直コミット禁止）。

### 2. レビュー収束ループ（最大 3 回）

1. Skill ツールで `code-review` を `--fix` 付きで実行し、指摘の修正まで適用させる
   - **effort を必ず明示する。1 回目は `medium`、2 回目以降は `low`。** `code-review` は effort 無指定だと `codeReviewLastEffort`（前回打ったレベル）を再利用するので、一度でも `xhigh` / `max` を打つと以後の全実行がそこに貼り付く。この 2 つはレビュー用サブエージェントを撒く指示（finder の fan-out）が入るうえ、サブエージェント側はモデル指定を持たずセッションのモデル（Opus）を継承するため、収束ループ 3 回分がそのまま週次上限を削る。明示は「前回値の引き継ぎを断つ」のが主目的
   - **レベルは引数の先頭トークンで渡す**（`medium --fix` / `low --fix` のように、レビュー対象の指定より前に置く）。`--effort medium` のようなフラグ形式は解釈されず、レビュー対象の文字列に混ざるだけでレベルは前回のまま＝上の貼り付きが起きる
   - 1 回目の `medium` は Opus / Sonnet 5.5 以降の既定と同じ段階。2 回目以降は 1 回目で洗った観点の残りを潰すだけなので `low` で足りる。同じ段階名でも中身の量はモデルごとに違うので、モデルが変わったら前のモデルでの実測を当てはめない
   - レビュー観点にはこのスキルと同じディレクトリの `checklist.md`（汎用レビューチェックリスト）を必ず含める。差分に該当する観点だけ適用し、プロジェクト固有の規約・チェックリストがあればそちらを優先して併用する。差分が再試行・時間の窓・上限・人が付ける印・外部 API 失敗に触れるときは、このスキルと同じディレクトリの `review-scenarios.md`（`~/.claude/skills/review-push/review-scenarios.md`）を読み、その 5 シナリオをプロンプトに書いて渡す（code-review のサブエージェントはこのファイルを自分では読まない）
2. 修正が入ったら、**ビルド/テストの実行は `verify-runner` サブエージェントに委譲する**（`Task`）。verify-runner はプロジェクト標準のコマンド（Makefile / package.json / go.mod 等から判断）を回し、**通ったか／落ちたテスト名・`file:line`・原因ポインタだけ**を返す（ノイズの多い実行ログを main の文脈に持ち込まない）。テストの無効化・スキップは禁止。緑でなければ落ちた箇所を次のループの修正対象にする
3. 指摘ゼロになったらループを抜ける。**最後の差分で verify-runner がまだ緑になっていなければ、抜ける前に 1 回通す**（1 回目から指摘ゼロだと、2 を一度も通らないため）。緑を確かめた差分のままなら流し直さない。検証コマンドが無いリポでは、その旨を報告に書く
4. 3 回で収束しない場合は**停止してユーザーに報告**する（発散。残った指摘の一覧と、どう振動しているかを添える）

### 3. commit

修正を意味のある単位で commit する。レビューと無関係な既存の未コミット変更（実行時設定など）は混ぜない。

### 4. 通過記録

```bash
git rev-parse HEAD >| "$(git rev-parse --absolute-git-dir)/claude-reviewed-sha"
```

**この記録は「いまの HEAD がレビュー通過済み」の証明。** 記録後に何かコミットしたら hook に止められるので手順 2 からやり直す。

### 5. push

```bash
git push
```

## CI の AI レビューに回すとき

- ローカルで緑にしてから回す
- 複数の PR で同時に走らせない（`CLAUDE_TOKEN` が 429 で落ちる）。**1 本ずつ投げて、結果を見てから次へ行く**
- ローカルで「レビュー済み」と言うときは、記憶で差分を眺めるのでなく、`docs/rules/*.md` 等の規約を開き直して実際にやり直す

## リポでゲートを有効化するには

リポジトリの root に空ファイルを置くだけ（グローバル gitignore 済みなのでコミットには入らない）:

```bash
touch .claude-review-gate
```

## 注意事項

- **手順 5 で `bash-guard.sh` に止められることがある**（信頼 org 外への push は exit 2）。`~/.claude/hooks/gh-trusted-orgs.txt` に対象 owner が無いのが原因なので、レビューをやり直さず、ブロック文が出す 1 行（`echo '<owner>' >> ~/.claude/hooks/gh-trusted-orgs.txt`）をユーザーに提示して判断を仰ぐ。会社固有の owner なら、書き先を `~/.claude/private/gh-trusted-orgs.txt` に替えて提示する（前者は公開リポに入る）。自分で追記しない・`bash-guard-ok` マーカーを勝手に作らない
- ゲートが検査するのは **Claude Code が実行する git push だけ**。ユーザーが自分のターミナルから push する分には関与しない
- 緊急バイパスは**ユーザーが明示的に承認した場合のみ** `CLAUDE_REVIEW_BYPASS=1 git push`。Claude の判断で勝手に使わない
- ゲートなしのリポでもこのスキル自体は実行できる（記録は残るが push は自由）
