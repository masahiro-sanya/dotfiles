---
name: outbound-rules
description: 発信ガード（guard-outbound-comms.sh）か外向きコマンドのガード（bash-guard.sh）に止められたとき、承認なしで通せる発信（bot 宛ての GitHub コメント・許可した Slack の一斉呼び出し・自分宛ての Slack DM）の条件を確かめるとき、文面の下書きを自分宛ての DM に送るとき。送る前・やり直す前に読む。
---

# outbound-rules: 発信と外向きコマンドの細目

承認が要る発信と、承認なしで通せる発信の大枠は `~/.claude/CLAUDE.md` にある。
ここはその条件の細目と、ガードに止められたときの扱い。
大枠と食い違うときは CLAUDE.md が優先する。

## 承認なしで通せる発信（3 つ）

### 宛先が bot だけの GitHub コメント

- 対象は `gh pr comment` / `gh issue comment` で、本文が `/review` 等のスラッシュコマンドか `@claude` / `@gemini` 等の bot メンションだけのもの
- 人へのメンションが 1 つでも混ざれば承認が要る
- 例外にしないもの: `gh pr review`（PR 作者宛のレビュー提出）、`gh api` 経由のレビュー返信、`--body-file` やコマンド置換で本文が読めないもの

### 許可した「チャンネル × 呼びかけ先」への Slack の一斉呼び出し

- 障害通知のように宛先と用途が決まっている発信のための例外。判定は `guard-outbound-comms.sh` がする
- 許可リストの実値は `~/.claude/outbound-allowlist.env` に置く。雛形は dotfiles の `claude/outbound-allowlist.env.sample`
- dotfiles は公開リポなので、社内のチャンネル ID・ユーザーグループ ID をコミットしない
- ファイルが無ければ全部ブロックされる
- 許可チャンネルでも、個人宛（`<@U…>`）・素の `@名前`・DM は通らない。許可した呼びかけ先に個人宛が 1 つでも混ざれば全体がブロックされる
- 通した回も `~/.claude/guard-hits.log` に `slack-mention-allowlisted` として残る

### 自分宛ての Slack DM

- 送信・下書き・予約とも承認なしで通る（他人に届かないため）
- 自分のユーザー ID と自分宛て DM の ID は、`~/.claude/outbound-allowlist.env` の `OUTBOUND_SLACK_SELF_DM` に置く
- 本文に人へのメンションがあれば止まる
- 通した回は `slack-self-dm-allowlisted` として残る

## 文面の下書き

「文面の下書きを用意して」と言われたら、下書きは自分宛ての Slack DM（`OUTBOUND_SLACK_SELF_DM`）に送る。

- 送り先や手段を決めているスキルの手順（@メンション付きの催促文など）は、スキルのほうに従う
- ターミナルに出すだけで済ませない
- Slack の下書き機能（`slack_send_message_draft`）ではなく、通常のメッセージで送る
- 本文に半角の `@` で始まる語を入れない（宛先の人名だけでなく、bot 名・コード中の注釈やパッケージ名もガードが止める）
- 返信には送った DM のリンクだけ示し、本文を繰り返さない
- 送ったあと読み直して届いたことを確かめる
- `OUTBOUND_SLACK_SELF_DM` が無いマシンやガードに止められたときは、`outbound-ok` を作らずターミナルに本文を出す
- 下書きを実際に相手へ送る段では、本文と宛先を提示して承認を得る

## 発信ガードに止められたとき（guard-outbound-comms.sh）

- Claude Code では確認画面が出る。その前に、本文と宛先をユーザーに提示して承認を得る（確認画面だけで済ませない）
- 確認画面で通すかはユーザーが決める。`outbound-ok` は効かないので作らない。効くのは CLAUDE.md に書いた /morning 手順 10 の起動だけ
- 無人実行（`claude -p`・定時実行）では確認画面を出せず、拒否される。やり直さず、送れなかった本文と宛先を報告に書く
- Codex は確認画面を出せないので exit 2 で止まる。**ユーザーの承認を得たときだけ** `touch ~/.claude/outbound-ok`（10分有効・1回の送信で消費）を実行してから同じ操作をやり直す。承認なしにこのマーカーを作らない（作れば無確認で送れてしまうので、ガードではなくルールが本体）
- 発火と通過は `~/.claude/guard-hits.log` に残る（確認画面に回した分は `-asked`）

## 外向き・導入系のコマンドを止められたとき（bash-guard.sh）

- 止める対象: 非信頼 org への `git push` / `gh api` 変更系、`gh gist`、パッケージインストール（自分たちのリポの `npm ci` は除く）、認証情報・エンコード・一時ファイルを絡めた外部送信、ローカル HTTP サーバー起動、sandbox 無効化中や WebFetch 直後の外向きコマンド
- Claude Code では確認画面が出て、通すかはユーザーが決める。`bash-guard-ok` は効かないので作らない
- 確認画面に切り替えていない呼び出し元（`CLAUDE_GUARD_DECISION=ask` を付けずに呼ぶもの）では exit 2 で止まる。**ユーザーの承認を得たときだけ** `touch ~/.claude/bash-guard-ok`（10分有効・1回で消費）を実行してやり直す
- 対人送信の `outbound-ok` とは別マーカーで、互いに解除しない
- GitHub の owner 単位で恒久的に信頼するなら `~/.claude/hooks/gh-trusted-orgs.txt`（公開リポに入る。会社固有の owner は `~/.claude/private/gh-trusted-orgs.txt`）に 1 行足す。`~/.claude/hooks/allowlist.txt` はコマンドパターン単位の恒久許可。どちらもユーザーに提示して判断を仰ぎ、自分で足さない
- ガード自身の説明文を書くだけでも語の並びで発火する。その場合は本文をファイルへ書いてから流す
