# logkeeper — Claude Codeの会話をGitHubに自動保存する

*[English version](README.md)*

プロジェクトに2つのフォルダを置いて `git add` するだけで、Claude Codeのセッションが
**プライベート**なGitHubリポジトリに二層で保存されます。

- `transcripts/<repo>/<date>-<session>.md` — **平文**。ユーザーとClaudeのテキストのみ。
  ツール実行結果(ファイルの中身やコマンド出力。シークレットが紛れ込みがちな部分)は
  取り除かれます。チーム内で閲覧・共有しても比較的安全です。
- `raw/<repo>/<session>.jsonl.age` — **完全なjsonlをage暗号化**したもの。秘密鍵を持つ
  人だけが復号できます。`~/.claude/projects/` に戻せば `claude --resume` で
  セッションを完全復元できます。
- `index.json` — ビューア用のセッションメタデータ。

トリガーはClaude Codeのフック(`Stop` = 各応答の完了時、`SessionEnd` = セッション終了時)。
Codespaceがセッション途中で死んでも、直前の完了した応答までは保存済みです。

なぜ二層構造なのか、どんな失敗が設計を形づくったのか、といった背景は
[開発記録](https://www.markmatsu.com/ja/articles/claude-logkeeper-development-notes)
を参照してください。

## 必要なもの

- `git`、`jq`、`curl` — たいていの開発環境にプリインストールされています
- [`age`](https://github.com/FiloSottile/age) — 小さくモダンなファイル暗号化ツール。
  インストール方法:

  | OS | コマンド |
  |---|---|
  | macOS | `brew install age` |
  | Windows | `winget install FiloSottile.age`(または `scoop install age` / `choco install age.portable`) |
  | Debian/Ubuntu | `sudo apt install age` |

  他のプラットフォームやビルド済みバイナリは
  [ageのREADME](https://github.com/FiloSottile/age#installation) を参照してください。
- `gh`(GitHub CLI) — 任意ですが推奨。privateリポジトリの正確な判定と、clone/pushの
  フォールバックに使います
- **Codespaces**を使う場合、上記は気にしなくて構いません。`setup.sh` がすべて
  インストールし、Claude Code自体もdevcontainerのfeatureが入れてくれます。

## セットアップ

どちらの経路も本質は同じです。このリポジトリの `.claude/` と `.devcontainer/` を
自分のプロジェクトにコピーし、logkeeperにプライベートなログ保存先リポジトリと
age鍵を教えるだけです。

> ### ⚠️ すでに `.devcontainer/devcontainer.json` がある場合は、上書きせずマージ
>
> すでにCodespacesでClaude Codeを使っているなら、自分のスタックに合わせた
> `devcontainer.json` を持っているはずです。**このリポジトリのファイルで上書きすると、
> 開発環境が壊れます。** このリポジトリの `devcontainer.json` は、まだ持っていない人の
> ための動作例であって、そのまま置き換えるためのものではありません。
>
> 既存のファイルに足すのは**2つだけ**です。Claude Codeと`gh`をインストールする
> featureと、`setup.sh` の呼び出しです。
>
> **変更前**(よくあるNext.jsプロジェクトの例):
>
> ```jsonc
> {
>   "name": "example-app Next.js",
>   "image": "mcr.microsoft.com/devcontainers/javascript-node:1-22-bookworm",
>   "forwardPorts": [3000],
>   "postCreateCommand": "npm install",
>   "customizations": {
>     "vscode": {
>       "extensions": ["dbaeumer.vscode-eslint", "esbenp.prettier-vscode"]
>     }
>   }
> }
> ```
>
> **変更後**(追加した2箇所を明示):
>
> ```jsonc
> {
>   "name": "example-app Next.js",
>   "image": "mcr.microsoft.com/devcontainers/javascript-node:1-22-bookworm",
>   "forwardPorts": [3000],
>
>   // 追加: Claude CodeのCLIとVS Code拡張、そして gh をインストール
>   "features": {
>     "ghcr.io/anthropics/devcontainer-features/claude-code:1": {},
>     "ghcr.io/devcontainers/features/github-cli:1": {}
>   },
>
>   // 変更: 既存のコマンドを残したまま setup.sh を追記
>   "postCreateCommand": "npm install && bash .devcontainer/setup.sh",
>
>   "customizations": {
>     "vscode": {
>       "extensions": ["dbaeumer.vscode-eslint", "esbenp.prettier-vscode"]
>     }
>   }
> }
> ```
>
> 差分はこれだけです。
>
> ```diff
> + "features": {
> +   "ghcr.io/anthropics/devcontainer-features/claude-code:1": {},
> +   "ghcr.io/devcontainers/features/github-cli:1": {}
> + },
> - "postCreateCommand": "npm install",
> + "postCreateCommand": "npm install && bash .devcontainer/setup.sh",
> ```
>
> **`image` は自分のものを保ってください。** このリポジトリの `base:ubuntu` に
> 変えないこと。あなたのイメージは、あなたのスタックのために選ばれています。なお、
> イメージにすでにNode.jsが含まれている場合(上記の `javascript-node` など)、
> `node` featureは**不要**です。Claude Codeのfeatureは、Node.jsが存在していれば
> 動きます。イメージにNode.jsが無い場合は、featuresに
> `"ghcr.io/devcontainers/features/node:1": {}` を追加してください。
>
> `.devcontainer/setup.sh` は新規ファイルで、既存のものと衝突しないので、そのまま
> コピーして構いません。
>
> **devcontainerの変更は、新しいコンテナでしか反映されません。** コミットしたあと、
> コマンドパレットから `Codespaces: Rebuild Container` を実行するか、Codespaceを削除して
> 新規作成してください。単なる停止・再起動では、新しいfeatureは適用されません。
> (リビルドせずに*今の*Codespaceで動かし始めたいなら、依存関係を手で入れるだけで
> 済みます: `sudo apt-get install -y age jq && chmod +x .claude/hooks/logkeeper.sh`)

同様に、すでに `.claude/settings.json` がある場合は、ファイルを置き換えるのではなく
`hooks` ブロックをマージしてください(後述の「既存の settings.json にマージする」参照)。
`.claude/settings.local.json` は別のファイルなので、衝突しません。

### ファイルの入手

このリポジトリから `.claude/` と `.devcontainer/` の2つのフォルダを入手します。
このリポジトリ上部の緑の **Code** ボタン → **Download ZIP** でダウンロードし、
解凍して、この2つのフォルダを自分のプロジェクトにコピーしてください。(ドット始まりの
不可視フォルダなので、macOSのFinderでは `Cmd+Shift+.` で表示できます。)

これだけです。すでにどちらかのフォルダがある場合は、上記のマージの注意を参照して
ください。実行時に必要なのはこの2つのフォルダだけで、リポジトリの他の中身は不要です。

### GitHub Codespacesで使う場合(推奨)

1. **2つのフォルダをプロジェクトにコピーする**(上記参照)。ファイルに関する作業は
   これだけです。`chmod` も、手作業のインストールも不要です。Codespaceの作成時に
   `setup.sh` がフックに実行権限を付け、`age`、`jq`、そしてClaude CodeのCLIと拡張機能を
   インストールします。

2. **3つのCodespacesシークレットを設定する**(Settings → Codespaces → Secrets)。
   自分のプロジェクトリポジトリにスコープします。これがゼロ編集の経路で、設定ファイルを
   一切触る必要がありません。

   | シークレット | 値 |
   |---|---|
   | `LOGKEEPER_REPO` | `owner/claude-logs` — 自分で作った**プライベート**リポジトリ(`gh repo create claude-logs --private`) |
   | `LOGKEEPER_PUBKEY` | 自分の `age1...` 公開鍵(「鍵の生成」参照。複数の鍵はスペースか改行で区切る) |
   | `LOGKEEPER_GH_TOKEN` | ログリポジトリにContents書き込み権限を持つfine-grained PAT(後述の手順参照) |

   > **見落としやすい点 — 各シークレットに「作業リポジトリ」へのアクセスを許可する。**
   > シークレットを作った直後は「Repository access」が空で(シークレット一覧に
   > **「0 repositories」**と表示される)、リポジトリへのアクセスが空のシークレットは
   > **どのCodespaceにも注入されません**。そのため、シークレットを作ったのに
   > logkeeperが `LOGKEEPER_REPO env var is not set` と報告することになります。
   > 3つのシークレットそれぞれを編集し、**Codespaceを起動するリポジトリ**
   > (自分のプロジェクト。例 `you/my-app`)へのアクセスを許可してください。
   >
   > PAT自身のrepository accessと混同しないでください。似た名前の設定が2つあります。
   >
   > | 設定 | 場所 | 選ぶもの |
   > |---|---|---|
   > | **Codespacesシークレット** → Repository access | Settings → Codespaces → Secrets | **作業**リポジトリ(どのCodespaceがこの値を受け取るか) |
   > | **fine-grained PAT** → Repository access | Developer settings → Tokens | **ログ**リポジトリ(このトークンが書き込める先) |
   >
   > よくある間違いは、*シークレット*のほうでログリポジトリを選んでしまうことです。
   > ログリポジトリからCodespaceを起動することは決してないので、値はどこにも注入されず、
   > `echo $LOGKEEPER_GH_TOKEN` は空のまま返ってきます。
   >
   > シークレットはコンテナ起動時にしか注入されないので、変更後はCodespaceを停止して
   > 再起動してください。`echo $LOGKEEPER_REPO` で確認できます。

3. **コミットしてpush:**
   `git add .claude .devcontainer && git commit -m "add logkeeper" && git push`

4. **新しいCodespaceを作成する。** 作成時にすべてが組み上がります。`claude` を起動すれば
   セッションの保存が始まります。

Codespacesでの作業はこれで終わりです。ファイルに関する手順は本当にコピーするだけです。
なお初回ビルドには**数分**かかります(「ベースイメージの選択」参照)。

### ローカルマシンで使う場合

1. **2つのフォルダをプロジェクトにコピーする**(上記「ファイルの入手」参照)。
   (`.devcontainer/` はCodespacesでしか使いませんが、残しておいても害はありません。)

2. **必要なものをインストールする** — `age`、`jq`、`git`(「必要なもの」参照)。

3. **フックに実行権限を付ける。** Codespacesでは自動でやってくれますが、ローカルでは
   この一手間が必要です。

   ```bash
   chmod +x .claude/hooks/logkeeper.sh
   ```

4. **設定する。** どちらの方法でも構いません。
   - 環境変数(こちらが優先される): シェルのプロファイルに
     `export LOGKEEPER_REPO="owner/claude-logs"` と `export LOGKEEPER_PUBKEY="age1..."`
   - ファイルを編集する: `.claude/logkeeper.conf` にリポジトリ、
     `.claude/logkeeper.pub` に公開鍵を記載
   (ローカルでは `LOGKEEPER_GH_TOKEN` は不要です。通常のgit認証情報でログリポジトリに
   pushできます。)

5. **コミット:** `git add .claude && git commit -m "add logkeeper"`

`.claude/settings.json` はコミットされるので、pullしたチームメンバー全員にフックが
適用されます。各自は自分の鍵とシークレットを足すだけで済みます。

### `LOGKEEPER_GH_TOKEN`(fine-grained PAT)の作り方

Codespacesのデフォルトトークンは、起動元のリポジトリにしかアクセスできません。そのため、
別の `claude-logs` リポジトリにpushするには自分のトークンが必要です。classicトークンより
fine-grainedが望ましいのは、1つのリポジトリ・1つの権限だけに絞れるからです。1分程度で
終わります。

1. github.comで右上の**プロフィール画像** → **Settings**。
2. 左サイドバーを**一番下までスクロール** → **Developer settings**。
3. **Personal access tokens** → **Fine-grained tokens** → **Generate new token**。
4. **Token name**: 何でも構いません。例 `logkeeper`。
5. **Expiration**: 期限を選びます(fine-grainedトークンは無期限にできません。90日が
   無難なデフォルト。再生成のリマインダーをカレンダーに入れておきましょう)。
6. **Resource owner**: 自分のアカウント(`claude-logs` を所有しているアカウント)。
7. **Repository access**: **Only select repositories** を選び、`claude-logs` を選択します。
   (「All repositories」は使わないでください。)
8. **Permissions** → **Repository permissions** を展開 → **Contents** を
   **Read and write** に設定。必要なのはこれだけです。(「Metadata: Read-only」は自動で
   付くので、そのままにしてください。)
9. **Generate token** をクリックし、**その場でトークンをコピー**します。GitHubは一度しか
   表示しません。失くしたら作り直せば済みます。
10. Codespacesシークレット `LOGKEEPER_GH_TOKEN` として登録します(手順2参照)。

> **`LOGKEEPER_GH_TOKEN` の代わりに:** PATを作りたくない場合は、
> `.devcontainer/devcontainer.json` の `customizations` ブロックのコメントを外して、
> ログリポジトリ名をリテラルで書く方法もあります。ただし注意点が2つ。このブロックは
> **環境変数を読めません**(GitHubがコンテナ起動前にサーバー側で読むため、リテラルの
> `owner/name` が必要)。そして**新規に作成したCodespaceにしか効きません**。作成時に
> GitHubがワンクリックの承認画面を出します。上記のPAT経路のほうがシンプルで、真の
> ゼロ編集経路です。

### 鍵の生成(信頼できるローカルマシンで)

```bash
age-keygen -o ~/.config/age/logkeeper.txt
```

`age1...` の行が公開鍵です(共有・コミットして構いません。`LOGKEEPER_PUBKEY` または
`.claude/logkeeper.pub` に入れるのはこちら)。`AGE-SECRET-KEY-...` の行が秘密鍵です。
ローカルとパスワードマネージャーにのみ保管し、GitHubにもCodespacesシークレットにも
決して置かないでください。失うと、raw層は永久に復号できなくなります。チームでの
使い方は後述の「チームでlogkeeperを使う」を参照してください。

### 既存の `settings.json` にマージする

プロジェクトにすでに `.claude/settings.json` がある場合、上書きしないでください。
このリポジトリの `settings.json` から `hooks` ブロックを自分のファイルにコピーします
(`Stop` と `SessionEnd` の配列をマージ)。他のファイル(`hooks/logkeeper.sh`、
`logkeeper.conf`、`logkeeper.pub`)はそのままコピーで構いません。

## チームでlogkeeperを使う

ageは**複数の受信者に対して同時に暗号化**でき、logkeeperはそれをそのまま使っています。
`.claude/logkeeper.pub`(または `LOGKEEPER_PUBKEY` 環境変数)に列挙されたすべての鍵が
受信者になり、各メンバーは**自分の**秘密鍵で復号します。配布すべき共有の秘密は
存在しません。

**メンバーのオンボーディング**

1. 新しいメンバーが自分のローカルで鍵ペアを生成:
   `age-keygen -o ~/.config/age/logkeeper.txt`
2. `age1...` の公開鍵だけを渡してもらいます(機密ではないので、チャットでもPRでも
   構いません)。
3. `.claude/logkeeper.pub` に1行追加してコミットします。以降に保存されるログはすべて
   そのメンバーが復号できます。
4. プライベートなログリポジトリへのread権限を付与します。

`.claude/settings.json` とフックスクリプトはプロジェクトリポジトリにコミットされて
いるので、メンバー側に追加のセットアップは不要です。pullすれば、そのメンバーの
セッションも自動的に記録され始めます。

**メンバーのオフボーディング**

`logkeeper.pub` からその行を削除し、ログリポジトリへのアクセスを取り消します。
それ**以降**に保存されたログは、そのメンバーには復号できなくなります。ただし正直な
限界として、削除**以前**のログは、暗号文のコピーを持っていれば古い鍵で復号できます。
それが問題になる場合(例えば円満でない退職)は、新しいログリポジトリを作り直すか、
`raw/` ツリーを新しい受信者リストで再暗号化してください。

```bash
for f in raw/**/*.jsonl.age; do
  age -d -i ~/.config/age/logkeeper.txt "$f" \
    | age -R .claude/logkeeper.pub -o "$f.new" && mv "$f.new" "$f"
done
```

**代替案: 既存のSSH鍵を使い回す**

ageは `ssh-ed25519` / `ssh-rsa` の公開鍵も受信者として受け付けます。そしてGitHub
ユーザーのSSH公開鍵は `https://github.com/USERNAME.keys` で公開されています。
つまりチームはage鍵の生成を完全に省略できます。各メンバーのGitHub SSH公開鍵を
`logkeeper.pub` に入れ、各自 `age -d -i ~/.ssh/id_ed25519` で復号する。新しく管理する
鍵はゼロです。ただしその場合、バックアップの安全性は各メンバーがSSH鍵をどれだけ
きちんと守っているかに依存します。

## 鍵が設定されていないときの挙動

logkeeperは静かに失敗するのではなく、潔く劣化します。平文のトランスクリプトはそのまま
保存され、暗号化jsonlの代わりに `raw/<repo>/<session>.ENCRYPTION-ERROR.txt` が
書き出されます。中にはエラーの内容と直し方が書かれています。Codespacesのターミナルに
出力されたエラーは見逃しやすいですが、ログリポジトリの中に置かれたエラーメモは
見逃しません。有効な鍵が設定されれば、次の保存でそのエラーメモは本物の `.jsonl.age` に
置き換わります。

保存が完全に拒否されるのは、次の場合だけです。依存コマンドが足りない、保存先リポジトリが
設定されていない、または保存先リポジトリが**public**である(安全弁)。

## raw層からセッションを復元する

```bash
age -d -i ~/.config/age/logkeeper.txt raw/<repo>/<session>.jsonl.age \
  > ~/.claude/projects/<encoded-project-path>/<session>.jsonl
claude --resume   # 復元したセッションがピッカーに現れます
```

`<encoded-project-path>` は、プロジェクトの絶対パスの英数字以外の文字をすべて `-` に
置き換えたものです。

## ベースイメージの選択

`.devcontainer/devcontainer.json` は軽量なベースイメージを使っています。

```jsonc
"image": "mcr.microsoft.com/devcontainers/base:ubuntu",
```

この軽量イメージでも、**初回**のCodespaceビルドには**2〜3分**程度かかります。3つの
feature(Node.js、Claude CodeのCLIと拡張機能、GitHub CLI)に加えて `age` と `jq` を
インストールするので、瞬時ではありません。universalイメージ(初回ビルドに10分ほど
かかることがある)よりは明らかに速く、その後はキャッシュされるので停止・再起動は
高速です。ビルドのコストを再び払うのは、新規作成かリビルドのときだけです。初回ビルドが
遅く感じても、それは想定内です。数分待ってください。

logkeeperに必要なものはすべて、featureと `setup.sh` がインストールします(Node.js、
Claude CodeのCLIと拡張機能、`age`、`jq`、`gh`)。

GitHubのフル装備の「universal」イメージ(Python、Ruby、Go、Javaなど多数の言語と
ランタイムがプリインストールされた、Codespacesのデフォルト環境と同じもの)が良ければ、
その1行を差し替えてください。

```jsonc
"image": "mcr.microsoft.com/devcontainers/universal:2",
```

トレードオフは、初回ビルドが大幅に遅くなることです。universalイメージは数GBあるので、
最初のpullと展開に数分かかります。その後はキャッシュされるので、コストを払うのは
初回作成(またはリビルド)のときだけです。この経路を選び、かつCodespaceを頻繁に作るなら、
[prebuilds](https://docs.github.com/en/codespaces/prebuilding-your-codespaces) を
有効にして作成をほぼ瞬時にすることを検討してください。

どちらの場合も、`node` featureはリストに残してください。Claude Codeのfeatureは
Node.jsを必要とし、`base:ubuntu` にはNode.jsが含まれていません。

## 任意: 自分でインストール用zipを作る

logkeeperを頻繁にプロジェクトへ導入する場合や、設定済みのコピーをチームメンバーに
渡したい場合は、2つのフォルダをzipにまとめておくと便利です。このリポジトリはzipを
同梱していません(コミットされたバイナリはソースと同期がずれていくため)。ただし、
自分で作るのは一瞬です。

```bash
git clone --depth 1 https://github.com/markmatsu/claude-logkeeper
cd claude-logkeeper
zip -r ../logkeeper-install.zip .claude .devcontainer
```

このアーカイブは `.claude/` と `.devcontainer/` をトップレベルに持つので、プロジェクトの
ルートで展開すれば、既存のファイルに触れることなく、ちょうど正しい場所に配置されます。

```bash
cd /path/to/your-project
unzip /path/to/logkeeper-install.zip
```

知っておくべきことが2つあります。

- **ダブルクリックではなく、ターミナルで `unzip` を使ってください。** macOSのアーカイブ
  ユーティリティは、複数項目を含むアーカイブを必ずzip名のフォルダ
  (`logkeeper-install/`)で包みます。そして `.claude` と `.devcontainer` は不可視の
  ドットフォルダなので、何も起きていないように見えます。すでにダブルクリックして
  しまった場合は:
  `mv logkeeper-install/.claude logkeeper-install/.devcontainer . && rmdir logkeeper-install`
- **チーム向けに `logkeeper.conf` / `logkeeper.pub` を事前に埋めておく場合、中身が何かを
  忘れないでください。** 公開鍵とリポジトリ名は共有して構いません。秘密鍵は決して
  共有してはいけません。

## 既知の限界

- **失敗は事実上、静かに起きます。** これが最も鋭い切っ先なので、最初に知っておいて
  ください。logkeeperはエラーをstderrに書きますが、フックのstderrはClaude Codeの
  トランスクリプト表示(`Ctrl+O`)か `claude --debug` の下でしか表に出ません。そして
  VS Code拡張が動くブラウザ上のCodespaceでは、そこを見ないまま終わるのが普通です。
  logkeeperが動作しなくなったとき(トークンの期限切れ、リポジトリ名の変更、シークレットが
  repository accessを失った、など)、**あなたが気づく症状は、単にログリポジトリに新しい
  ファイルが増えないことだけです。** 何もポップアップしません。

  Claude Codeの `systemMessage` というJSON経路を使ってエラーを表示する道は、意図的に
  選びませんでした。それにはフックがstdoutにJSONを書く必要があり、Claude Codeはそれを
  パースします。このフックは `git`、`age`、`jq`、`curl` を呼び出すので、そのどれかが
  stdoutに予期せぬ一行を吐いた瞬間、JSONが壊れてセッションが壊れます。stdoutを空に
  保つほうが安全な設計であり、その代償が「静かな失敗」です。

  診断するには、フックを手で実行してエラーを直接読んでください。

  ```bash
  cd /path/to/your-project
  ENC=$(pwd | sed 's/[^a-zA-Z0-9]/-/g')
  LATEST=$(ls -t ~/.claude/projects/${ENC}/*.jsonl | head -1)
  echo "{\"transcript_path\":\"${LATEST}\",\"session_id\":\"manual-test\"}" \
    | bash .claude/hooks/logkeeper.sh
  ```

  何が起きたかが正確に表示されます。良い習慣は、ときどきログリポジトリを覗くことです。
  最新のトランスクリプトが直近のセッションより古ければ、何かが壊れています。
- jsonlのフォーマットは内部仕様で、バージョン管理されていません。抽出フィルタは前方
  互換性のために未知のエントリ型を無視しますが、破壊的な変更があれば更新が必要です。
- 平文のトランスクリプトはツール実行結果を除外しますが、**あなたがプロンプトに貼り付けた
  内容や、Claudeが返答の中で引用したコードは含まれます**。ログリポジトリの共有範囲に
  注意してください。
- `Stop` フックは応答のたびにcloneとpushを行います。ログリポジトリが大きくなると遅く
  なります。気になる場合は settings.json から `Stop` を外し、`SessionEnd` のみで保存して
  ください(その代わり、コンテナが突然死んだときに最後のセッションを失います)。
- 同じプロジェクトで並行してセッションを走らせても安全です。各フックはそれぞれの
  `transcript_path` を受け取るので、セッションが混ざることはありません。
- Codespacesの「universal」イメージは現在、署名鍵が期限切れのサードパーティaptリポジトリ
  (yarn)を同梱しており、そのせいで `apt-get update` が非ゼロの終了コードを返します。
  `setup.sh` はこれを許容します(これで中断することはありません)。作成時にyarnの
  `NO_PUBKEY` GPG警告が出ても無害で、`age`/`jq` はきちんとインストールされます。
  軽量な `base:ubuntu` イメージなら、この騒がしい警告自体が出ません。

## ステータスとサポートについて

これは自分用に作ったツールを、役に立つ人がいるかもしれないと思って公開したものです。
積極的なメンテナンスの予定はなく、issueへの迅速な返信もお約束できません。

ただ、このツールはClaudeと相談しながら設計したもので、全体をAIが一度に把握できる程度の
小ささです。**問題に遭遇したり機能を追加したくなった場合、私の返事を待つより、
[DESIGN.md](DESIGN.md) をAIアシスタントに渡すほうが、速く良い答えが得られるはずです。**
このファイルには完全な仕様、各設計判断の理由、そして開発中に踏んだ失敗が書かれています。
AIがこのツールを安全に改変するために必要なものは、すべてそこにあります。

バグ報告は歓迎しますし、PRはもっと歓迎します。

## 免責事項

logkeeperは独立したコミュニティプロジェクトです。Anthropicとの提携・推奨・後援の関係は
ありません。「Claude」および「Claude Code」はAnthropic, PBCの商標であり、本ツールが何と
連携するかを説明する目的でのみ使用しています。

## ライセンス

MIT。[LICENSE](LICENSE) を参照してください。
