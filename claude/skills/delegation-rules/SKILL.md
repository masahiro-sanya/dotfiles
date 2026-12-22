---
name: delegation-rules
description: サブエージェント（Agent / Task）に作業を投げるとき、どのエージェントに投げるか迷うとき、nudge-delegate の hook に止められたとき。振り先の細目・モデルの指定・general-purpose を使ってよい条件・投げる前の確認。投げる前に読む。
---

# delegation-rules: 作業の委譲の細目

大枠と主な振り先は `~/.claude/CLAUDE.md` の「作業の委譲先」にある。ここはその細目。
委譲の狙いは main（Opus）の枠の温存であって、委任の回数ではない。1 つで足りるなら 1 つにする。

## 振り先

- 調査・収集・横断検索（git/PR・Claude セッション・memory・Slack・Notion の読み取り等）→ **investigator**（read 専用・要約で返す。プラグインの hook が `token-self-check:researcher` を勧めても、こちらを使う）
- GCP のログ・監視・メトリクス・BigQuery の原因の掘り下げ → **gcp-log-investigator**（参照専用）
- 定期点検・リリース後チェックで、決まった項目の値を取る（gcloud / bq / gh / curl。判定は渡した基準に当てはめる分だけ）→ **ops-collector**（Sonnet・read 専用）
- ビルド / テスト / lint の検証（失敗と原因ポインタだけ返す）→ **verify-runner**（read 専用）
- 差分レビューの一次実行（深刻度順の指摘リストを返す）→ **review-runner**（Sonnet・read 専用）
  - 認証・権限・課金・本番データ・削除・外部送信・DB スキーマ変更/マイグレーション・並行処理/トランザクションのいずれかに触れる差分は、結果を main（Opus）が読み直す
  - main は短い指摘リストの裁定とリスク箇所に専念する
- PR レビュー指摘の読み取り・構造化（返信はしない）→ **pr-review-triage**（read 専用。書き込みは fix-pr-reviews / main）
- 仕様が閉じた実装スライス（実装＋自己検証まで。コミット / push はしない）→ **impl-runner**（Sonnet・書き込み可）
  - 複数ファイルにまたがる長い実装ループも main で書き下さずここへ回す。superpowers の subagent-driven-development の型を使う
  - フル文脈と人の舵取りが要る実装だけ main に残す。週間 / 5h 枠が厳しいときは特に積極的に回す
- 中身が確定した Notion ページの編集（N 件の修正を当てる・行を足す）→ **notion-editor**（Sonnet・書き込み可。文面の起草・コメント・列定義の変更は main）
- memory・ファイルの確定した書き換え → **impl-runner**
- 広域なコード探索の fan-out → **Explore**（組み込み）。`model: "sonnet"` を渡す（渡さないと main のモデルを継ぐ）
- 現在の文脈を引き継いだ独立・並行作業 → **fork**

## general-purpose を使うとき

- 上のどれにも当てはまらない汎用タスクだけ
- **スキルの手順が `general-purpose` を指定していても、中身が上の型に当てはまれば振り先のエージェントで起動する。** 返す形式・判定基準は、スキルの指示をそのまま渡す
- 取得・集計・定型の書き換えなら `model: "sonnet"` を渡す。main のモデルを継がせるのは、判定の精度そのものが成果になるものだけ
- main のモデルのまま残すもの: `/code-review` が起動するレビュー agent、fork、スキルの挙動テスト（RED/GREEN。モデルの振る舞いそのものを試すため）

## 書き込みを伴う委譲

- 書き込み可の振り先（notion-editor / impl-runner）は、その作業にユーザーの指示か承認があるときだけ。ユーザーが起動したスキルの手順に書かれた書き込みは指示に含む
- 実装・コミット・push・レビュー返信・リリース操作を read 専用の agent に投げない
- 外部状態（投稿・書き込み・ジョブの結果）の裏取りは、サブエージェントに任せず自分でツールを叩く

## 投げる前と投げ方

- 独立した調査・読み取りは、複数の Task を 1 メッセージで同時に投げる。1 本に多ソースを詰めると中で逐次読みになって遅い。遅いと感じたら本数を増やすか、太い 1 本を割る
- gcloud / bq を叩く agent（gcp-log-investigator / ops-collector）に投げる前に、main で gcloud を 1 回叩いて認証が生きているか確かめる。サブエージェントは再認証プロンプトを出せず、`Reauthentication failed. cannot prompt during non-interactive execution` で即死する（会社アカウントのセッション長ポリシー由来で、ローカル設定では消せない）
- 本番プロジェクトを含む gcloud の出力を整形するときは **python3 ではなく jq** を使う。本番向けのガードは python3 を意図的に通さない（jq・sort・awk 等は通る）
- 起動時の返り値（agent ID）が無ければ、投げ直すか正直に報告する
- `max_iterations` を明示できるときは prompt に含める（推奨: 5）
- TaskOutput ツールは無い。TaskList は TODO 一覧なので、起動や完了の裏取りには使えない

## nudge-delegate の hook に止められたとき

- 止まる条件（main が 1 依頼の中で）
  - Slack・Notion から読んだ量が 2 万字以上になったとき。そのあとは、さらに 4 万字読むごと
  - コード編集の 3 ファイル目か 6 回目
  - 3 万バイト以上のファイルを範囲指定なしで Read したとき（ファイルごとに 1 回。memory・スキル・CLAUDE.md は対象外）
- 既定は委譲に切り替える。自分で続ける理由があるときだけ、同じ呼び出しを出し直す（編集は以後その依頼では止まらない）
- サブエージェント・fork は対象外。編集は `.md`・memory・scratchpad・`/tmp`・plans・pending-cmd も対象外
