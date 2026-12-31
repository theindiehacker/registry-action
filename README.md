# 🔑 Private Terraform Registry credentials helper

GitHub Actions から、トークンを指定せずに、Private な Terraform Module Registry のモジュールを `terraform init` で取得するための Action です。

Action は Terraform の [credentials helper](https://developer.hashicorp.com/terraform/internals/credentials-helpers) を入れます。Terraform がモジュールを取得するときに、helper が GitHub Actions の ID トークン (OIDC) をその場で取って渡します。トークンの発行・保管や、`TF_TOKEN_<host>` の設定は要りません。

- registry のホスト名を `host` に書きます (必須)。
- PC では、この helper ではなく `terraform login <host>` を使います ([PC から helper を消す](#-pc-から-helper-を消す))。
- モジュールを registry に上げる reusable workflow もあります ([モジュールの upload](#-モジュールの-upload))。
- Docker イメージを Trivy で検査し、通ったときだけ、会社の Artifact Registry (Google Cloud) か ECR (AWS) に push する reusable workflow もあります ([Docker イメージの publish](#-docker-イメージの-publish))。
- イメージを検査して Cloud Run にデプロイする reusable workflow もあります ([Cloud Run へのデプロイ](#-cloud-run-へのデプロイ))。
- registry の Python のパッケージを uv で取得・公開するための Action もあります ([Python のパッケージ (uv)](#-python-のパッケージ-uv))。

## 📖 使い方

```yaml
jobs:
  terraform:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write  # ID トークンの取得に要る
    steps:
      - uses: actions/checkout@v7

      - uses: theindiehacker/registry-action@<版または SHA>
        with:
          host: registry.example.io  # 必須

      - run: terraform init  # env は要らない
```

```hcl
module "rdb" {
  source  = "registry.example.io/<namespace>/<name>/<system>"
  version = "1.0.0"
}
```

### 入力と出力

| 入力 | 既定 | 説明 |
|---|---|---|
| `host` | (必須) | registry のホスト名。スキーム・ポート・パスは書きません。helper は、このホストにだけ ID トークン (audience は `https://<host>/v2`) を渡します |

- 版はタグか、コミットの SHA で固定してください。
- Action は、固定したコミットのソースから helper をビルドします (20〜40 秒)。
  - ビルドのために `actions/setup-go` で Go を入れるため、後の step の Go の版が変わります。job で Go を使うときは、自分の `setup-go` をこの Action の後に置いてください。
- helper は、job の後の step からも使えます。ただし、`id-token: write` の job では、どの step も元から ID トークンを取れるため、取れる範囲は広がりません。

## 🔧 helper の動き

Terraform は `terraform-credentials-registry --host=<host> get <ホスト>` を実行します。

- `<host>` のときだけ、GitHub Actions の ID トークン (audience は `https://<host>/v2`) を返します。ほかのホスト (`registry.terraform.io` など) には `{}` を返し、トークンを渡しません。
- トークンは保管しません (`terraform login` には対応していません)。
- GitHub Actions の外では動きません。

## ✅ 前提と注意

- **組織**: registry が受け付ける GitHub 組織のリポジトリのワークフローであること。ほかの組織では 401 になります。
- **イベント**: 受け付けるのは `push`・`pull_request`・`workflow_dispatch`・`schedule`・`merge_group`・`release`・`repository_dispatch` です。`pull_request_target`・`issue_comment`・`workflow_run` などは、外部の PR のコードが base のリポジトリの権限で動くことがあるため、registry が拒否します。
- **401 になったとき**: Terraform は helper のエラーを表示せずに、トークンなしで続けます。`TF_LOG=WARN terraform init` で、`Failed to get credentials` の行に helper のエラーが出ます。
- **トークンの有効期限**: ID トークンは `terraform init` のプロセスの中で使い回され、数分で切れます。1 回の `init` がそれより長くかかると、途中から 401 になります (やり直すと最初から取り直します)。ふつうは数分もかかりません。
- **`TF_TOKEN_<host>`**: 設定されていると、helper より優先されます。
- **`credentials_helper` は 1 つだけ**: CLI 設定に書けるのは 1 つです。ほかの helper とは併用できず、1 つの job で使える `host` も 1 つです。
- **`TF_CLI_CONFIG_FILE`**: 設定されていると、Terraform は `~/.terraform.d/*.tfrc` を読みません。Action はそのファイルに追記するので、`TF_CLI_CONFIG_FILE` は Action より前に設定してください。

## 🧩 モジュールの upload

`.github/workflows/upload.yml` は、指定したディレクトリだけを zip にして、registry の API (`POST /v1/modules/<namespace>/<name>/<system>/<版>`) に上げる reusable workflow です。認証は GitHub Actions の ID トークンで、鍵は要りません。

```yaml
# 呼び出し元のリポジトリの .github/workflows/upload.yml
name: "🧩 モジュールの upload"

on:
  workflow_dispatch:
    inputs:
      namespace:
        description: "namespace"
        required: true
        type: string
      name:
        description: "name"
        required: true
        type: string
      system:
        description: "system (google・aws など)"
        required: true
        type: string
      path:
        description: "モジュールのディレクトリ (リポジトリの根から)"
        required: true
        type: string
      version:
        description: "版 (X.Y.Z)"
        required: true
        type: string

permissions: {}

jobs:
  upload:
    permissions:
      contents: read
      id-token: write  # registry に送る ID トークン
    uses: theindiehacker/registry-action/.github/workflows/upload.yml@<版または SHA>
    with:
      host: registry.example.io  # 必須
      namespace: ${{ inputs.namespace }}
      name: ${{ inputs.name }}
      system: ${{ inputs.system }}
      path: ${{ inputs.path }}
      version: ${{ inputs.version }}
```

Actions の画面で、保護したデフォルトブランチを選んで実行します。上げた版は、すぐに `terraform init` で取得できます。

```hcl
module "network" {
  source  = "registry.example.io/<namespace>/<name>/<system>"
  version = "1.2.3"
}
```

### 入力と出力

| 入力 | 既定 | 説明 |
|---|---|---|
| `host` | (必須) | registry のホスト名。スキーム・ポート・パスは書きません |
| `namespace` | (必須) | 英小文字・数字・`-` `_` (先頭と末尾は英小文字か数字、64 文字まで) |
| `name` | (必須) | `namespace` と同じ形 |
| `system` | (必須) | 英小文字・数字 (`google`・`aws` など) |
| `path` | `.` | モジュールのディレクトリ (リポジトリの根からの相対パス) |
| `version` | (必須) | 版 (`1.2.3`)。先頭の `v` は外すので、タグの名前 (`v1.2.3`) も渡せます |
| `version_file` | (無し) | 上げる版 (`1.2.3`) を書き込むファイル (`path` からの相対パス)。下の「モジュールに版を持たせる」 |
| `bundle` | `false` | `true` なら、呼んでいるモジュールを `vendor/` に写してから zip にする。下の「[使うモジュールごと 1 つにまとめる](#使うモジュールごと-1-つにまとめる)」 |

| 出力 | 説明 |
|---|---|
| `source` | `module` ブロックの `source` (`<host>/<namespace>/<name>/<system>`) |
| `version` | 上げた版 (`X.Y.Z`) |

- **上げられるワークフロー**: registry が受け付ける GitHub 組織のリポジトリの、`push`・`workflow_dispatch`・`release` だけです。ref は、**保護した**デフォルトブランチか、ルールセットで**保護した**タグだけです (ID トークンの `ref_protected`)。保護していないと 403 になります。組織のどのリポジトリからでも、どのモジュールの版も上げられます。
- **同じ版は上書きしない**: 同じ版が既にあれば (削除した版も)、registry が 409 を返し、workflow は失敗します。中身が同じでも上書きしません。中身を変えるときは、次の版で上げてください。
  - 応答が届かずに失敗したときは、やり直す前に `versions` で上がったかを確かめてください (上がっていれば、やり直すと 409 になります)。
- **zip の中身**: `path` のディレクトリの中身を、zip の直下に入れます (直下に `.tf` が要ります)。`.git`・`.terraform` のディレクトリは入れません。シンボリックリンクがあれば失敗します。zip は 4 MB までです。同じ中身からは、同じ zip を作ります。
- **README と inputs/outputs**: registry が、zip の `README.md` と直下の `.tf` の `variable`・`output` を読み取ります。
- **版の固定**: この workflow は、タグか SHA で指定できます (イメージの publish と違い、registry は `job_workflow_ref` を見ません)。
- **モジュールに版を持たせる**: モジュールが自分の版を使う (同じ版のイメージを動かすなど) ときは、`version_file: VERSION` と書き、モジュールでは `trimspace(file("${path.module}/VERSION"))` で読みます。zip の中のそのファイルだけを上げる版に書き換えるので、リリースのたびに版をコミットする必要はありません。ファイルは先に置いておきます (中身は `0.0.0` など何でもよい)。無いと失敗します。
- **タグから上げる**: `release` や、タグの `push` から呼ぶときは、`version: ${{ github.ref_name }}` と書けます。1 つのリポジトリに複数のモジュールがあるときは、モジュールごとに job (か matrix) を並べます。

### 使うモジュールごと 1 つにまとめる

`bundle: true` と書くと、呼んでいるモジュールを `vendor/` に写し、`source` を相対パスに書き換えてから上げます。受け取った人は、呼んでいるモジュールの registry につながずに `terraform init` できます。

```diff
 module "database" {
-  source  = "registry.example.io/modules/postgres/google//modules/database"
-  version = "3.0.0"
+  source = "./vendor/registry.example.io/modules/postgres/google/3.0.0/modules/database"
 }
```

- **写すもの**: `terraform get` で取れるモジュールすべて (入れ子のもの・公開の registry と git のものも) と、`path` の外を指すローカルの `source` (`../modules/…` など)。`path` の中のモジュールは、その場に残します。写すものの `examples` と `tests` (`test` も) は入れず、ルートの `examples/` は残します。リポジトリのファイルは変えません。
- **コンテナのイメージ**: 写したモジュールの `ignore_changes` から、コンテナのイメージの行を外します。受け取った人が版を上げて apply すると、イメージも変わります。`path` の中のモジュールの `ignore_changes` は変えません。
  - 呼ぶ側で、イメージを必ず渡してください。省いて仮のイメージが既定になるモジュールだと、apply のたびに仮のイメージへ戻ります。
  - イメージが直書きのもの・`ignore_changes = all`・イメージを含むブロックごとの無視は、失敗します。
- **上げる前の確かめ**: zip だけを別の場所に展開し、資格情報が無く、registry のホスト名も引けない状態で `terraform init` と `validate` を通します。Terraform は、この workflow が決めた版を使います。
- **失敗するとき**: ルートの `examples/` のほかに registry の `source` が残っている (呼んでいないディレクトリと `tests/` も見る。公開の registry だけは、呼んでいないディレクトリなら許す)、`vendor/` が既にある、呼んでいるモジュールに `.tf.json` の `module` がある、写すものにシンボリックリンクがある。
- **`version_file`**: 書き換えるのは `path` の中の 1 つだけです。`path` の外から写したモジュールの版のファイルは、そのまま入ります。

## 🐳 Docker イメージの publish

`.github/workflows/publish.yml` は、Docker イメージをビルドして [Trivy](https://trivy.dev/) で検査し、**通ったときだけ**、会社の Artifact Registry (Google Cloud) か ECR (AWS) に push する reusable workflow です。`cloud` で選びます (既定は `google`)。認証は GitHub の OIDC で、鍵は要りません。

### Google Cloud (Artifact Registry)

[registry](https://github.com/theindiehacker/registry.theindiehacker.io) が作る、リポジトリごとの置き場 `repo-<リポジトリの番号>` (Artifact Registry の Docker リポジトリ) に push します。SA は要りません。GitHub の ID トークンを、WIF のトークン (STS) に替えて、置き場に直接 push します。

置き場は、Control でアプリを作ると、自動でできます。Control を使わないリポジトリの分は、registry の管理画面の「イメージ」で、先に作っておきます。作ったばかりの置き場は、権限が行き渡るまで読めないので、最長 10 分待ちます。それでも読めなければ、ビルドする前に、直し方を案内して失敗します。

```yaml
# 呼び出し元のリポジトリの .github/workflows/publish.yml
name: "🐳 イメージの publish"

on:
  workflow_dispatch:
    inputs:
      version:
        description: "版 (vX.Y.Z)"
        required: true
        type: string

permissions: {}

jobs:
  publish:
    # 複数のイメージは matrix で並べる
    strategy:
      matrix:
        include:
          - image: api
            target: api
          - image: worker
            target: worker
    permissions:
      contents: read
      id-token: write  # WIF に要る
    uses: theindiehacker/registry-action/.github/workflows/publish.yml@v7.0.0  # SHA では借りられない (下の注意)
    with:
      image: ${{ matrix.image }}
      version: ${{ inputs.version }}
      context: .
      file: docker/Dockerfile
      target: ${{ matrix.target }}
      repository: ${{ vars.IMAGE_REGISTRY }}  # <リージョン>-docker.pkg.dev/<プロジェクト>
      workload_identity_provider: ${{ vars.REGISTRY_WIF_PROVIDER_NAME }}
```

### AWS (ECR)

`cloud: aws` にすると、GitHub の OIDC で push の IAM ロールを借りて、ECR に push します。上の例の `with` を次に替えます (呼び出し元のジョブの `permissions` は同じです)。

```yaml
    with:
      image: ${{ matrix.image }}
      version: ${{ inputs.version }}
      context: .
      file: docker/Dockerfile
      target: ${{ matrix.target }}
      cloud: aws
      repository: ${{ vars.IMAGE_REPOSITORY_PREFIX }}  # <アカウント>.dkr.ecr.<リージョン>.amazonaws.com/dist
      aws_role_arn: ${{ vars.IMAGE_ROLE_ARN }}  # arn:aws:iam::<アカウント>:role/registry-image
```

- **設定の値**: `repository` と `aws_role_arn` は、[registry](https://github.com/theindiehacker/registry.theindiehacker.io) の AWS の bootstrap ([`infrastructure/aws/bootstrap`](https://github.com/theindiehacker/registry.theindiehacker.io/tree/main/infrastructure/aws/bootstrap)) の出力 `image_publish` (`REPOSITORY_PREFIX`・`ROLE_ARN`) です。組織の Actions の変数に入れておきます。リージョンは `repository` のホストから読みます。
- **ECR のリポジトリは先に作る**: イメージは `<repository>/<image>` (`dist/api` など) で、ECR のリポジトリの名前と同じです。リポジトリは bootstrap が変数 `app_images` に書いた名前ごとに作ります (タグは付け替えられません)。push のロールはリポジトリを作れないため、新しいイメージは、`app_images` に足して bootstrap を apply してから publish します。無いときは、ビルドする前に、そう案内して失敗します。
- **push できるジョブ**: IAM ロールを借りられるのは、組織のリポジトリの、デフォルトブランチかタグから、この workflow を `@refs/heads/main` か `@refs/tags/*` で使ったジョブだけです (ID トークンの `repository_owner_id`・`sub`・`job_workflow_ref`、audience は `sts.amazonaws.com`)。ほかのブランチ・pull request・Environment を使うジョブや、SHA で指定したときは、認証で断られます。
- **認証情報**: 借りた認証情報は、ECR にログインする step にだけ渡し、ビルドの環境変数には残しません。

### 入力と出力

| 入力 | 既定 | 説明 |
|---|---|---|
| `image` | (必須) | イメージの名前 (`api` など)。小文字・数字と `.` `_` `-` `/` だけ |
| `version` | (必須) | タグ (`v1.2.3` など)。`latest` は使えません |
| `context` | `.` | ビルドのコンテキスト |
| `file` | `<context>/Dockerfile` | Dockerfile のパス (リポジトリの根から) |
| `target` | 最後のステージ | Dockerfile の target |
| `cloud` | `google` | push 先のクラウド (`google` か `aws`) |
| `repository` | (必須) | push 先。`google` は `<リージョン>-docker.pkg.dev/<プロジェクト>` (イメージは `<repository>/repo-<リポジトリの番号>/<image>`)、`aws` は `<アカウント>.dkr.ecr.<リージョン>.amazonaws.com[/<接頭辞>]` |
| `workload_identity_provider` | (`google` で必須) | WIF のプロバイダー |
| `aws_role_arn` | (`aws` で必須) | push の IAM ロールの ARN |
| `annotations` | なし | manifest に付ける OCI の annotation。1 行に 1 つ `key=value` (下の「annotation」) |
| `ignore_file` | `.trivyignore.yaml` | 検査から外すものを書いた Trivy の YAML (リポジトリの中の相対パス)。下の「検査」 |

| 出力 | 説明 |
|---|---|
| `digest` | イメージの digest (`sha256:…`) |
| `image` | digest で指定したイメージ (`google` は `<repository>/repo-<リポジトリの番号>/<image>@sha256:…`、`aws` は `<repository>/<image>@sha256:…`)。そのまま `docker pull` できます |
| `pushed` | push したら `true`、同じタグが既にあってスキップしたら `false` |

- **設定の値 (Google Cloud)**: `repository`・`workload_identity_provider` は、registry の bootstrap の出力 `image_publish` (`IMAGE_REGISTRY`・`WIF_PROVIDER_NAME`) です。組織の Actions の変数 (Variables) に、`IMAGE_REGISTRY`・`REGISTRY_WIF_PROVIDER_NAME` の名前で入れておくと、どのリポジトリからも `vars` で使えます。`WIF_PROVIDER_NAME` の名前にしないのは、デプロイ用のプロバイダー (アプリごとに違う) を同じ名前でリポジトリの変数に入れると、そちらが使われ、push できなくなるためです。
- **タグか main で指定する**: registry が WIF のトークン・IAM ロールを貸すのは、この workflow を `@refs/heads/main` か `@refs/tags/*` で使ったジョブ (ID トークンの `job_workflow_ref`) だけです。SHA で指定すると `job_workflow_ref` が `@<SHA>` になり、認証で断られます。`v` で始まるタグを作れるのは、このリポジトリの管理者だけで、タグは動かせず、消せません ([リリース](#リリース))。
- **やり直せる**: 同じタグが既にあれば、ビルドせずに、そのイメージの digest を出して成功します。matrix の一部が失敗したときは、同じ版でもう一度実行します。中身を変えるときは、次の版で publish します (タグは付け替えられません)。
- **検査**: ビルドしたイメージを、push する前に runner の Docker に置いて、Trivy で検査します。条件は deploy.yml と同じです。CRITICAL と HIGH のうち、修正版があるもの (`--ignore-unfixed`) が 1 つでもあれば、push せずに失敗します。push しないので、直してから同じ版でやり直せます。検査から外すときは、deploy.yml と同じ `.trivyignore.yaml` (`ignore_file`) に、理由と期限を付けて書きます (書き方は [Cloud Run へのデプロイ](#-cloud-run-へのデプロイ)の「検査から外す」)。同じタグが既にあってスキップしたときは、検査しません。
- **検査したものを push する**: push は、検査したものと同じ引数で、ビルドのキャッシュから作り直して行います。push したイメージのレイヤー (diff_id) が、検査したものと違うとき (`ADD` の URL の中身が変わって、キャッシュが外れたときなど) は、失敗します。このときは、そのタグを使わず、次の版で publish します。
- **matrix の出力**: matrix のジョブの出力は 1 つにまとまるため、イメージごとの digest は、各ジョブの Summary (`docker pull <イメージ>@sha256:…`) で見ます。
- **push できるジョブ (Google Cloud)**: push の権限は、ジョブを呼んだリポジトリの置き場にだけ付きます。付くのは、そのリポジトリの保護した main か保護したタグから、`push`・`workflow_dispatch`・`release` で、この workflow をタグか main で (SHA ではなく) 呼んだジョブだけです。ほかのブランチ・pull request・ほかのイベントや、自分の workflow で直接 push するジョブは、置き場に書けません。ほかのリポジトリの置き場にも書けません (イメージ名がぶつかる心配はありません)。AWS は、上の「push できるジョブ」のとおりです。
- **置き場の確かめ**: ビルドの前に、Artifact Registry の API で `repo-<リポジトリの番号>` を読みます。読めない (404・403) ときは、権限が行き渡るのを、15 秒おきに最長 10 分待ちます。同じタグがあるかを見るときの 403 も、同じだけ待ちます。待っても読めなければ、数分おいてやり直し、それでも同じなら管理者に置き場を見てもらうよう案内して、失敗します。保護した main か保護したタグでないときと、`push`・`workflow_dispatch`・`release` のほかのイベントでは、待たずに失敗します。SHA で呼ぶと、WIF のトークンは得られても、置き場に書く権限が付かず、403 になります。
- **トークン**: ID トークンと WIF のトークンは、ログに出しません (mask)。認証情報のファイルを、ビルドのコンテキスト (checkout) に置きません (WIF のトークンは、step の出力で、置き場の確かめと、同じタグの確かめの step にだけ渡します。`docker login` の設定は、checkout の外に置きます)。WIF のトークンは 5 分で切れるため、置き場を確かめ直すたびと、ログイン・push の前に取り直します。STS が一時的に失敗したとき (繋がらない・429・5xx) は、3 回まで試します。
- **v6 から v7 へ**: push の前に Trivy で検査するようになり、修正版のある CRITICAL・HIGH があると、v6 で push できたイメージも失敗します。直せない・影響しない脆弱性は、`.trivyignore.yaml` に理由と期限を付けて書きます。それ以外の入力と出力は v6 と同じです。
- **v5 から v6 へ**: `service_account` の入力はなくなりました。`repository` は、リポジトリまで書く形 (`<リージョン>-docker.pkg.dev/<プロジェクト>/<リポジトリ>`) から、`image_publish` の `IMAGE_REGISTRY` (`<リージョン>-docker.pkg.dev/<プロジェクト>`) に変わり、v5 の形のままだと、置き場の形を案内して失敗します。イメージの置き場も、`dist` から `repo-<リポジトリの番号>` に変わります (出力 `image` の形も同じく変わるので、`docker pull` の先を使っている側も直します)。`dist` に push し続けるときは、v5 のままにします。
- **annotation**: `annotations` を渡すと、`docker-container` のビルダーで、manifest に annotation を付け、provenance を付けずに 1 枚の manifest で push します ([App Lifecycle Manager の雛形](https://docs.cloud.google.com/app-lifecycle-manager/create-upload-blueprint)と同じ形)。key は英数字と `.` `_` `-` だけ、値に `,` `"` と制御文字は使えません。渡さなければ、今までと同じです
  ```yaml
      with:
        image: blueprint-project
        context: infrastructure/blueprints/project
        file: infrastructure/blueprints/project/Dockerfile.Blueprint
        annotations: |
          com.easysaas.engine.type=inframanager
          com.easysaas.engine.version=1.5.7
  ```
- **イメージ**: ラベル `org.opencontainers.image.source` (リポジトリ)・`revision` (コミット)・`version` を付けます。プラットフォームは runner (`linux/amd64`) です。

## 🚚 Cloud Run へのデプロイ

`.github/workflows/deploy.yml` は、publish.yml が出した digest 指定のイメージを [Trivy](https://trivy.dev/) で検査し、**通ったときだけ**、その digest のまま Cloud Run (サービスか Job) にデプロイする reusable workflow です。認証は GitHub の OIDC で、WIF でデプロイ用の SA を借ります (鍵は要りません)。

```yaml
# 呼び出し元のリポジトリの .github/workflows/deploy.yml
name: "🚚 デプロイ"

on:
  workflow_dispatch:

permissions: {}

jobs:
  publish:
    permissions:
      contents: read
      id-token: write
    uses: theindiehacker/registry-action/.github/workflows/publish.yml@v7.0.0
    with:
      image: api
      version: ${{ github.sha }}
      repository: ${{ vars.IMAGE_REGISTRY }}  # <リージョン>-docker.pkg.dev/<プロジェクト>
      workload_identity_provider: ${{ vars.REGISTRY_WIF_PROVIDER_NAME }}

  deploy:
    needs: publish
    # 同じ環境・サービスのデプロイを重ねない (後の実行は、前の実行が終わるまで待つ)
    concurrency:
      group: deploy-production-api
      cancel-in-progress: false
    permissions:
      contents: read
      id-token: write  # WIF に要る
    # SHA ではなくリリースタグで呼ぶ (下の「タグで呼ぶ」)
    uses: theindiehacker/registry-action/.github/workflows/deploy.yml@v7.0.0
    with:
      workload_identity_provider: ${{ vars.WIF_PROVIDER_NAME }}
      service_account: ${{ vars.DEPLOY_SERVICE_ACCOUNT_EMAIL }}
      environment: production
      project: my-project
      region: asia-northeast1
      image: ${{ needs.publish.outputs.image }}  # <リージョン>-docker.pkg.dev/<プロジェクト>/repo-<リポジトリの番号>/<イメージ>@sha256:…
      service: api  # Job なら job: migrate
```

- **置き場の読み手**: Trivy が置き場からイメージを読み、Cloud Run がデプロイでイメージを引くので、次の 2 つを、registry の管理画面の「イメージ」→「SA を登録する」で、その置き場の読み手として登録しておきます。無いと、初回の実行が Trivy の認証で失敗します。
  - デプロイ用の SA (`service_account`)
  - アプリのプロジェクトの Cloud Run のサービスエージェント (`service-<プロジェクト番号>@serverless-robot-prod.iam.gserviceaccount.com`)
- **タグで呼ぶ**: デプロイ用の SA を借りられるのは、この workflow をリリースタグ (`@refs/tags/v…`) で使い、GitHub の Environment を通したジョブだけです (ID トークンの `job_workflow_ref` と `environment`)。SHA で指定すると `job_workflow_ref` が `@<SHA>` になり、借りられません。`main` を指定しても借りられません。Environment は、`development` 以外は `main` からだけ借りられます。`v` で始まるタグを作れるのは、このリポジトリの管理者だけです ([リリース](#リリース))。
- **digest だけ**: `image` は `@sha256:<64 桁>` の digest だけを受け付けます。タグは付け替えられるので、検査したものと別のものがデプロイされるのを防ぐためです。
- **止める重大度**: CRITICAL と HIGH のうち、修正版があるもの (`--ignore-unfixed`) が 1 つでもあれば、ジョブは失敗し、デプロイの step は動きません。検査は脆弱性だけです (`--scanners vuln`)。脆弱性の DB は `mirror.gcr.io/aquasec/trivy-db` から取ります。
- **Trivy**: 版と SHA-256 を workflow に固定し、ダウンロードを確かめてから入れます。Artifact Registry へは、認証で得たアクセストークンを、イメージの置き場のホストだけを書いた一時の docker の設定 (`DOCKER_CONFIG`。`$RUNNER_TEMP` の下で、検査の後に消す) で渡します。脆弱性の DB や Java DB の置き場には、トークンを送りません (引数・ログにも出しません)。Java DB は `mirror.gcr.io/aquasec/trivy-java-db` に固定します。
- **検査から外す**: 直せない・影響しない脆弱性は、呼び出し元のリポジトリの `.trivyignore.yaml` (`ignore_file`) に書きます。ファイルが無ければ何も外しません。どの項目 (`vulnerabilities`・`misconfigurations`・`secrets`・`licenses`) にも、`statement` (理由) と `expired_at` (期限。`YYYY-MM-DD`) が要り、足りなければ検査の前に失敗します。期限を過ぎた項目は、Trivy が外しません。`ignore_file` は、拡張子が `.yaml` か `.yml` で、先頭のキーが `vulnerabilities`・`misconfigurations`・`secrets`・`licenses` だけの YAML にします (Trivy は拡張子で形を決めるため、それ以外は断ります)。`expired_at` は `YYYY-MM-DD` だけで、引用符で囲まずに書きます (`"2026-12-31"` は、Trivy が RFC 3339 として読めないため断ります)。空のファイルは、何も外さない設定として通ります。Trivy は、呼び出し元のリポジトリの `.trivyignore`・`trivy.yaml` を読みません (空の作業ディレクトリで、空の設定を明示して動かします)。publish.yml も、同じファイルを同じ確かめで読みます。
  ```yaml
  # .trivyignore.yaml
  vulnerabilities:
    - id: CVE-2026-12345
      statement: ベースイメージの修正待ち。この経路は外から届かない
      expired_at: 2026-12-31
      paths:
        - "usr/lib/x86_64-linux-gnu/libfoo.so.1"  # 省くと、すべての場所
  ```

### 入力

| 入力 | 既定 | 説明 |
|---|---|---|
| `workload_identity_provider` | (必須) | WIF のプロバイダー |
| `service_account` | (必須) | デプロイ用の SA のメール |
| `environment` | (必須) | GitHub の Environment の名前 (SA を借りる条件) |
| `project` | (必須) | Cloud Run のプロジェクト |
| `region` | (必須) | Cloud Run のリージョン |
| `image` | (必須) | `<リージョン>-docker.pkg.dev/<プロジェクト>/<リポジトリ>/<イメージ>@sha256:<64 桁>`。publish.yml の出力 `image` |
| `service` | | Cloud Run のサービス。`job` とどちらか 1 つだけ |
| `job` | | Cloud Run の Job。`service` とどちらか 1 つだけ |
| `ignore_file` | `.trivyignore.yaml` | 検査から外すものを書いた Trivy の YAML (リポジトリの中の相対パス) |

### SHA の固定から外す

deploy.yml と publish.yml は、タグで呼ぶ必要があるので (registry の WIF が `job_workflow_ref` を見るため。SHA では借りられません)、アプリのリポジトリの SHA の固定の検査・自動化から、この 2 つの呼び出しだけを外します。SHA で固定したままにするのは、`upload.yml` と、Action (`theindiehacker/registry-action`・`theindiehacker/registry-action/uv`) です。設定の書き方は各ツールの docs のとおりです (版によって変わりうるため、使う版で確かめてください)。

```yaml
# ghalint.yaml
excludes:
  - policy_name: action_ref_should_be_full_length_commit_sha
    action_name: theindiehacker/registry-action/.github/workflows/deploy.yml
  - policy_name: action_ref_should_be_full_length_commit_sha
    action_name: theindiehacker/registry-action/.github/workflows/publish.yml
```

```yaml
# zizmor.yml
rules:
  unpinned-uses:
    config:
      policies:
        "theindiehacker/registry-action/.github/workflows/deploy.yml": ref-pin
        "theindiehacker/registry-action/.github/workflows/publish.yml": ref-pin
        "*": hash-pin
```

```json5
// renovate.json5 (コメントを書くため JSON5)。helpers:pinGitHubActionDigests を使っていても、デプロイと publish の workflow の呼び出しだけは SHA にしない (タグの更新だけを提案する)
{
  packageRules: [
    {
      matchManagers: ["github-actions"],
      matchPackageNames: ["theindiehacker/registry-action"],
      // Renovate は、reusable workflow でも依存の名前をリポジトリ (theindiehacker/registry-action) で数えるため、
      // package の名前だけでは、upload.yml・Action の呼び出しも SHA の固定から外れる。
      // publish.yml と deploy.yml の呼び出しだけを、専用のファイル (この例は deploy.yml) に分け、そのファイルだけに絞る
      matchFileNames: [".github/workflows/deploy.yml"],
      pinDigests: false,
    },
  ],
}
```

- **専用のファイルに分ける**: 上の設定は、`.github/workflows/deploy.yml` (上の例は、publish.yml と deploy.yml の呼び出しを 1 つのファイルに置いています) にある `theindiehacker/registry-action` の呼び出しすべてを外します。`upload.yml` と Action の呼び出しは、別のファイルに置き、SHA で固定したままにします。

## 🐍 Python のパッケージ (uv)

registry の Python のパッケージを、CI から `uv add`・`uv sync`・`uv publish` できるようにします。Action (`uv/`) が ID トークン (audience は `https://<host>/v2`) を取り、uv が読む環境変数に入れます。シークレットは要りません。

```toml
# pyproject.toml
[[tool.uv.index]]
name = "internal"
url = "https://registry.example.io/python/simple/"
publish-url = "https://registry.example.io/python/legacy/"
explicit = true
```

```yaml
jobs:
  publish:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write  # ID トークンの取得に要る
    steps:
      - uses: actions/checkout@v7
      - uses: astral-sh/setup-uv@<版または SHA>
      - run: uv build

      - uses: theindiehacker/registry-action/uv@<版または SHA>
        with:
          host: registry.example.io  # 必須

      - run: uv publish --index internal
```

### 入力と出力

| 入力 | 既定 | 説明 |
|---|---|---|
| `host` | (必須) | registry のホスト名。スキーム・ポート・パスは書きません |
| `index` | `internal` | `pyproject.toml` の `[[tool.uv.index]]` の `name` |

- 後の step に、`UV_INDEX_<NAME>_USERNAME`・`UV_INDEX_<NAME>_PASSWORD` (`<NAME>` は `index` を大文字にし、英数字のほかを `_` にしたもの。`internal` なら `UV_INDEX_INTERNAL_*`) と、`UV_PUBLISH_USERNAME`・`UV_PUBLISH_PASSWORD` を渡します。ユーザー名は `__token__`、パスワードは ID トークンです (ログではマスクされます)。
- **トークンの有効期限**: ID トークンは数分で切れます。Action は、`uv add`・`uv sync`・`uv publish` の直前に置いてください。長い job で後からもう一度使うときは、Action をもう一度呼びます。
- **上げられるワークフロー**: モジュールの upload と同じく、registry が、保護したブランチ・タグの `push`・`workflow_dispatch`・`release` だけに絞ります。取得は、組織のどのワークフローからでもできます。
- job の後の step からも環境変数を読めます。ただし、`id-token: write` の job では、どの step も元から ID トークンを取れるため、取れる範囲は広がりません。
- uv は入れません。`astral-sh/setup-uv` などで入れてください。

## 💻 PC から helper を消す

PC では `terraform login <host>` を使います。helper を入れた PC では、Terraform が login のトークンを helper に渡そうとして失敗するため、先に helper と `registry.tfrc` を消してください。

```bash
# macOS・Linux
rm -f ~/.terraform.d/plugins/terraform-credentials-registry ~/.terraform.d/registry.tfrc
```

```powershell
# Windows
Remove-Item -ErrorAction SilentlyContinue "$env:APPDATA\terraform.d\plugins\terraform-credentials-registry.exe", "$env:APPDATA\terraform.d\registry.tfrc"
```

`TF_CLI_CONFIG_FILE` や `~/.terraformrc` (Windows は `%APPDATA%\terraform.rc`) に `credentials_helper "registry"` を書いたときは、その行も消してください。そのあと `terraform login <host>` を実行します。

v4 までの helper は、名前が `terraform-credentials-fastship`・`fastship.tfrc`・`credentials_helper "fastship"` でした。v4 までを入れた PC やセルフホストのランナーでは、古い名前のファイルと行も消してください (残っていると、`credentials_helper` が 2 つになり、Terraform が CLI 設定を読めません)。GitHub がホストするランナーは job ごとに新しいので、何もいりません。

## 🛠️ 開発

```bash
go test ./...

# モジュールの upload の reusable workflow (python3・jq・yq・curl が要る。偽の registry で動かす)
bash tests/upload_test.sh

# モジュールをまとめる bundle (go・docker・python3・jq・yq・curl が要る。偽の registry と本物の Terraform で動かす)
go -C bundle test ./...
bash tests/bundle_test.sh

# uv の認証の Action (python3・jq・yq・curl が要る。偽の ID トークンの発行元で動かす)
bash tests/uv_test.sh

# イメージの publish の reusable workflow (docker・jq・yq・python3・curl が要る。ローカルの registry:2 と偽の aws・trivy コマンドで動かす)
bash tests/publish_test.sh

# Cloud Run へのデプロイの reusable workflow (jq・yq・tar・sha256sum が要る。偽の trivy・gcloud・curl で動かす)
bash tests/deploy_test.sh
```

### リリース

管理者が、main のコミットに `vX.Y.Z` のタグを付けます。タグが付くと、📦 リリース (`release.yml`) が動きます。

```sh
gh api repos/theindiehacker/registry-action/git/refs -f ref=refs/tags/vX.Y.Z \
  -f sha="$(gh api repos/theindiehacker/registry-action/commits/main --jq .sha)"
```

- タグのコミットから、helper のバイナリ・`SHA256SUMS`・build provenance を付けた Release を作ります。workflow はタグを作りません (`gh release create --verify-tag`)。
- `vX.Y.Z` の形でないタグと、main に無いコミットのタグからは、Release を作らずに失敗します。
- **タグを作れるのは管理者だけ**: `v` で始まるタグは、このリポジトリのルールセット「🔒 リリースタグの作成は管理者だけ」で、管理者 (リポジトリの admin) だけが作れます (組織の App・ワークフローの `GITHUB_TOKEN` も作れません)。deploy.yml は、`v` で始まるタグで呼んだジョブにだけデプロイ用の SA が貸されるので、タグを作れると、検査を飛ばす deploy.yml を通せてしまうためです。組織のルールセット「🔒 リリースタグの変更禁止」で、タグは動かすことも消すこともできません。付け間違えたタグも消せないので、付ける前にコミットを確かめてください。
- 一度出した版は作り直しません。Release が既にある版は失敗します。中身を直すときは、次の版を出してください。
- 利用者は SHA で固定するので、Release の画面に出るタグのコミット SHA を案内します。
