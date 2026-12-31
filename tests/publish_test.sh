#!/usr/bin/env bash
# publish.yml (イメージの publish の reusable workflow) の step を抜き出し、ローカルの registry (registry:2) で動かして確かめる。
# Google Cloud の認証 (ID トークン → STS) と置き場の確かめは、偽の HTTP サーバーで確かめる。AWS の認証 (OIDC で IAM ロールを借りる) は確かめない (本物のクラウドが要るため)。
# docker login は、ローカルの registry と、偽の aws コマンドで確かめる。
# Trivy は偽のコマンドで、引数と、ビルドしたイメージを runner の Docker から読めるかを確かめる。
# 要るもの: docker・jq・yq (python の yq でも mikefarah の yq v4 でも通る書き方)・curl・python3。使い方: bash tests/publish_test.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
workflow="$root/.github/workflows/publish.yml"
deploy_workflow="$root/.github/workflows/deploy.yml"
work=$(mktemp -d)
: "${work:?}"
port=${REGISTRY_PORT:-5000}
registry="localhost:$port"
container="publish-test-registry-$$"
failures=0

cleanup() {
  docker rm -f "$container" > /dev/null 2>&1 || true
  docker image ls -q "$registry/test/apps/sample" | xargs -r docker image rm -f > /dev/null 2>&1 || true
  docker buildx rm "publish-test-builder-$$" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

# publish.yml の id の step の run を取り出す
step_script() {
  local script
  script=$(yq -r ".jobs.publish.steps[] | select(.id == \"$1\") | .run" "$workflow")
  if [ -z "$script" ] || [ "$script" = "null" ]; then
    echo "publish.yml に id: $1 の step がありません" >&2
    return 1
  fi
  printf '%s\n' "$script"
}

# publish.yml の id の step の if を取り出す
step_if() {
  yq -r ".jobs.publish.steps[] | select(.id == \"$1\") | .if" "$workflow"
}

# step を GitHub Actions の bash と同じオプションで動かす。出力は $work/output に書かれる
run_step() {
  local id=$1
  shift
  : > "$work/output"
  step_script "$id" > "$work/$id.sh"
  env GITHUB_OUTPUT="$work/output" GITHUB_ENV="$work/env" GITHUB_STEP_SUMMARY="$work/summary" RUNNER_TEMP="$work" "$@" \
    bash --noprofile --norc -eo pipefail "$work/$id.sh"
}

# publish.yml の id の step の項目 (with・env など) を取り出す
step_field() {
  yq -r ".jobs.publish.steps[] | select(.id == \"$1\") | .$2" "$workflow"
}

output() {
  grep -E "^$1=" "$work/output" | tail -1 | cut -d= -f2-
}

pass() { echo "ok - $1"; }
fail() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

# ---- 入力の検査 (check) ----

wif=projects/123/locations/global/workloadIdentityPools/github/providers/github
check_env=(IMAGE=sample VERSION=v1.0.0 REPOSITORY=asia-northeast1-docker.pkg.dev/my-project REPOSITORY_ID=424242 CONTEXT=. FILE=
  CLOUD=google WORKLOAD_IDENTITY_PROVIDER="$wif" AWS_ROLE_ARN= ANNOTATIONS= IGNORE_FILE=.trivyignore.yaml)
ecr=123456789012.dkr.ecr.ap-northeast-1.amazonaws.com
aws_env=(IMAGE=sample VERSION=v1.0.0 REPOSITORY="$ecr/apps" REPOSITORY_ID=424242 CONTEXT=. FILE=
  CLOUD=aws WORKLOAD_IDENTITY_PROVIDER= AWS_ROLE_ARN=arn:aws:iam::123456789012:role/image-publish)

# 今の呼び出し元 (cloud を書かない) を変えない
if [ "$(yq -r '.on.workflow_call.inputs.cloud.default' "$workflow")" = "google" ] &&
  [ "$(yq -r '.on.workflow_call.inputs.workload_identity_provider.required' "$workflow")" = "false" ] &&
  [ "$(yq -r '.on.workflow_call.inputs.service_account' "$workflow")" = "null" ] &&
  [ "$(yq -r '.on.workflow_call.inputs.aws_role_arn.required' "$workflow")" = "false" ] &&
  [ "$(step_field check env.CLOUD)" = '${{ inputs.cloud }}' ]; then
  pass "inputs: cloud の既定は google で、クラウドごとの入力は check で確かめる。service_account の入力は無い"
else
  fail "inputs: cloud の既定か、クラウドごとの入力の required が違う"
fi

if run_step check "${check_env[@]}" CONTEXT=services/api FILE=services/api/Dockerfile.prod > /dev/null; then
  pass "check: リポジトリの中の相対パスの context・file を受け付ける"
else
  fail "check: リポジトリの中の context・file を断った"
fi

if run_step check "${check_env[@]}" > /dev/null; then
  if [ "$(output host)" = "asia-northeast1-docker.pkg.dev" ] &&
    [ "$(output image)" = "asia-northeast1-docker.pkg.dev/my-project/repo-424242/sample" ] &&
    [ "$(output path)" = "my-project/repo-424242/sample" ] &&
    [ "$(output location)" = "asia-northeast1" ] && [ "$(output project)" = "my-project" ] && [ "$(output store)" = "repo-424242" ]; then
    pass "check: 正しい入力から、ホスト・イメージ (repo-<リポジトリの番号> の置き場)・パス・置き場の場所を出す"
  else
    fail "check: 出力が違う: $(cat "$work/output")"
  fi
else
  fail "check: 正しい入力を断った"
fi

if run_step check "${check_env[@]}" IMAGE=Sample > /dev/null 2>&1; then
  fail "check: 大文字のイメージ名を受け付けた"
else
  pass "check: 大文字のイメージ名を断る"
fi

for bad in \
  "IMAGE=../sample" \
  "IMAGE=sample:v1" \
  "IMAGE=" \
  "VERSION=latest" \
  "VERSION=" \
  "VERSION=-v1" \
  "VERSION=v1/2" \
  "REPOSITORY=docker.io/library" \
  "REPOSITORY=https://asia-northeast1-docker.pkg.dev/my-project/apps" \
  "REPOSITORY=asia-northeast1-docker.pkg.dev" \
  "REPOSITORY=asia-northeast1-docker.pkg.dev/my-project/" \
  "REPOSITORY=asia-northeast1-docker.pkg.dev/my-project/apps" \
  "REPOSITORY=asia-northeast1-docker.pkg.dev/my-project/apps/sample" \
  "REPOSITORY_ID=" \
  "REPOSITORY_ID=abc" \
  "WORKLOAD_IDENTITY_PROVIDER=my-provider" \
  "CONTEXT=/home/runner" \
  "CONTEXT=.." \
  "CONTEXT=app/../.." \
  "CONTEXT=~" \
  "FILE=/etc/Dockerfile" \
  "FILE=../Dockerfile" \
  "CLOUD=" \
  "CLOUD=azure" \
  "WORKLOAD_IDENTITY_PROVIDER=" \
  "REPOSITORY=$ecr/apps" \
  "IGNORE_FILE=/etc/trivy.yaml" \
  "IGNORE_FILE=../trivy.yaml" \
  "IGNORE_FILE=--config.yaml" \
  "IGNORE_FILE=.trivyignore" \
  "IGNORE_FILE=ignore.txt"; do
  if run_step check "${check_env[@]}" "$bad" > /dev/null 2>&1; then
    fail "check: $bad を受け付けた"
  else
    pass "check: $bad を断る"
  fi
done

for good in "IGNORE_FILE=" "IGNORE_FILE=config/trivy.yml"; do
  if run_step check "${check_env[@]}" "$good" > /dev/null; then
    pass "check: $good を受け付ける"
  else
    fail "check: $good を断った"
  fi
done

if [ "$(yq -r '.on.workflow_call.inputs.ignore_file.default' "$workflow")" = ".trivyignore.yaml" ] &&
  [ "$(step_field check env.IGNORE_FILE)" = '${{ inputs.ignore_file }}' ]; then
  pass "inputs: ignore_file の既定は .trivyignore.yaml で、check で確かめる"
else
  fail "inputs: ignore_file の既定か、check の env が違う"
fi

# v5 の形 (リポジトリまで書く) は、置き場の形を案内して失敗する
if run_step check "${check_env[@]}" REPOSITORY=asia-northeast1-docker.pkg.dev/my-project/apps > "$work/v5.log" 2>&1; then
  fail "check: v5 の形の repository を受け付けた"
elif grep -q "IMAGE_REGISTRY" "$work/v5.log" && grep -q "repo-<リポジトリの番号>" "$work/v5.log"; then
  pass "check: v5 の形の repository は、置き場の形 (IMAGE_REGISTRY) を案内して失敗する"
else
  fail "check: v5 の形のときの案内が無い: $(cat "$work/v5.log")"
fi

# ---- annotation の入力の検査 (check) ----

good_annotations=$'com.easysaas.engine.type=inframanager\n\ncom.easysaas.engine.version=1.5.7\nempty='
if run_step check "${check_env[@]}" ANNOTATIONS="$good_annotations" > /dev/null; then
  pass "check: 1 行に 1 つの key=value の annotation (空の行・空の値を含む) を受け付ける"
else
  fail "check: 正しい annotation を断った"
fi

for bad in \
  "no-equals" \
  "=value" \
  "-key=value" \
  "key.=value" \
  "manifest:key=value" \
  "key with space=value" \
  "key=a,b" \
  'key=a"b' \
  $'key=a\tb' \
  " key=value" \
  $'com.example.ok=1\nbad line'; do
  if run_step check "${check_env[@]}" ANNOTATIONS="$bad" > /dev/null 2>&1; then
    fail "check: annotation ${bad@Q} を受け付けた"
  else
    pass "check: annotation ${bad@Q} を断る"
  fi
done

# ---- AWS (ECR) の入力の検査 (check) ----

if run_step check "${aws_env[@]}" > /dev/null; then
  if [ "$(output host)" = "$ecr" ] &&
    [ "$(output image)" = "$ecr/apps/sample" ] &&
    [ "$(output path)" = "apps/sample" ] &&
    [ "$(output region)" = "ap-northeast-1" ]; then
    pass "check (aws): ECR のリポジトリから、ホスト・イメージ・パス・リージョンを出す"
  else
    fail "check (aws): 出力が違う: $(cat "$work/output")"
  fi
else
  fail "check (aws): 正しい入力を断った"
fi

if run_step check "${aws_env[@]}" REPOSITORY="$ecr/team/apps" IMAGE=api/worker > /dev/null &&
  [ "$(output image)" = "$ecr/team/apps/api/worker" ] && [ "$(output path)" = "team/apps/api/worker" ]; then
  pass "check (aws): 何段かの接頭辞と、/ を含むイメージ名を受け付ける"
else
  fail "check (aws): 何段かの接頭辞か、/ を含むイメージ名を断った: $(cat "$work/output")"
fi

if run_step check "${aws_env[@]}" REPOSITORY="$ecr" > /dev/null &&
  [ "$(output image)" = "$ecr/sample" ] && [ "$(output path)" = "sample" ]; then
  pass "check (aws): 接頭辞の無いレジストリ (ホストだけ) を受け付ける"
else
  fail "check (aws): ホストだけのレジストリを断った: $(cat "$work/output")"
fi

for bad in \
  "AWS_ROLE_ARN=" \
  "AWS_ROLE_ARN=image-publish" \
  "AWS_ROLE_ARN=arn:aws:iam::12345:role/image-publish" \
  "AWS_ROLE_ARN=arn:aws:iam::123456789012:user/image-publish" \
  "REPOSITORY=asia-northeast1-docker.pkg.dev/my-project/apps" \
  "REPOSITORY=https://$ecr/apps" \
  "REPOSITORY=$ecr/Apps" \
  "REPOSITORY=$ecr/apps/" \
  "REPOSITORY=12345678901.dkr.ecr.ap-northeast-1.amazonaws.com/apps" \
  "REPOSITORY=123456789012.dkr.ecr.ap-northeast-1.example.com/apps" \
  "REPOSITORY=public.ecr.aws/apps" \
  "CONTEXT=.." \
  "VERSION=latest"; do
  if run_step check "${aws_env[@]}" "$bad" > /dev/null 2>&1; then
    fail "check (aws): $bad を受け付けた"
  else
    pass "check (aws): $bad を断る"
  fi
done

# ---- クラウドの認証 (auth・store・aws-auth) ----

# WIF のトークンは 5 分で切れるので、auth の出力をそのまま使うのは、すぐ後の store の 1 回目だけ
if [ "$(step_field store env.TOKEN)" = '${{ steps.auth.outputs.access_token }}' ] && [ "$(step_field login env.TOKEN)" = "null" ] &&
  [ "$(step_field build env.CLOUD)" = '${{ inputs.cloud }}' ] && [ "$(step_field build env.HOST)" = '${{ steps.check.outputs.host }}' ] &&
  [ "$(yq -r '.jobs.publish.env.WORKLOAD_IDENTITY_PROVIDER' "$workflow")" = '${{ inputs.workload_identity_provider }}' ] &&
  [ "$(yq -r '.jobs.publish.env.STS_URL' "$workflow")" = "https://sts.googleapis.com/v1/token" ]; then
  pass "auth: auth の出力を使うのは store だけで、ほかの step は取り直せる"
else
  fail "auth: TOKEN の渡し方が違う: $(step_field store env.TOKEN) / $(step_field login env.TOKEN) / $(step_field build env)"
fi
if [ "$(yq -r '.jobs.publish.defaults.run.shell' "$workflow")" = "bash" ]; then
  pass "shell: run の step は bash (-eo pipefail) で動く"
else
  fail "shell: defaults.run.shell が bash でない"
fi

if [ "$(step_if auth)" = "inputs.cloud == 'google'" ] && [ "$(step_if store)" = "inputs.cloud == 'google'" ] &&
  [ "$(step_if aws-auth)" = "inputs.cloud == 'aws'" ]; then
  pass "auth: Google Cloud の認証・置き場の確かめと AWS の認証は、選んだクラウドのほうだけ動く"
else
  fail "auth: if が違う: $(step_if auth) / $(step_if store) / $(step_if aws-auth)"
fi

if [ "$(yq -r '.jobs.publish.steps[] | select(.uses != null) | .uses' "$workflow" | grep -c 'google-github-actions/auth')" = "0" ]; then
  pass "auth: google-github-actions/auth を使わない (SA を借りず、認証情報のファイルも置かない)"
else
  fail "auth: google-github-actions/auth を使っている"
fi

# 偽の GitHub (ID トークン)・STS・Artifact Registry の HTTP サーバー。受けた要求は $work/http.log に 1 行ずつ残す
fake_port=$((port + 2))
fake="http://127.0.0.1:$fake_port"
id_token="aaa.bbb.ccc"
access_token="ya29.federated-token"
cat > "$work/fake_google.py" <<'PY'
import http.server, json, sys, urllib.parse
LOG = sys.argv[2]
FLAKY = [0]
SEEN = {}
TOKENS = [0]  # STS が出したトークンの数
USED = {}
class H(http.server.BaseHTTPRequestHandler):
    def send(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def log(self, **kw):
        with open(LOG, "a") as f:
            f.write(json.dumps(dict(method=self.command, path=self.path, auth=self.headers.get("Authorization"), **kw)) + "\n")
    # 同じパスの 1・2 回目は code、3 回目からは then を返す。
    # 本物のトークンは 5 分で切れるので、前に読んだあとに STS で取り直していなければ 401 を返す
    def later(self, code, then):
        if USED.get(self.path) == TOKENS[0]:
            return 401
        USED[self.path] = TOKENS[0]
        SEEN[self.path] = SEEN.get(self.path, 0) + 1
        return code if SEEN[self.path] < 3 else then
    def do_HEAD(self):
        self.log()
        name = self.path.split("/")[2]
        code = 403 if name == "denied" else self.later(403, {"later-new": 404, "later-exists": 200}[name])
        self.send_response(code)
        if code == 200:
            self.send_header("Docker-Content-Digest", "sha256:" + "a" * 64)
        self.end_headers()
    def do_GET(self):
        self.log()
        if self.path.startswith("/id-token"):
            if self.headers.get("Authorization") != "bearer request-token":
                return self.send(401, {})
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            if query.get("audience") != ["https://iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/github/providers/github"]:
                return self.send(400, {})
            return self.send(500 if "fail=1" in self.path else 200, {"value": "bad" if "bad=1" in self.path else "aaa.bbb.ccc"})
        if self.path.startswith("/v1/projects/my-project/locations/asia-northeast1/repositories/"):
            name = self.path.rsplit("/", 1)[1]
            code = {"repo-424242": 200, "repo-404": 404, "repo-403": 403, "repo-500": 500}.get(name, 404)
            if name.startswith("repo-later-"):
                code = self.later(int(name[-3:]), 200)
            if self.headers.get("Authorization") != "Bearer ya29.federated-token":
                code = 401
            return self.send(code, {"name": name})
        self.send(404, {})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.log(body=body)
        if self.path == "/sts-flaky":
            FLAKY[0] += 1
            if FLAKY[0] < 3:
                return self.send(503, {"error": "unavailable", "error_description": "try later"})
        if self.path == "/sts-down":
            return self.send(503, {"error": "unavailable", "error_description": "try later"})
        if self.path == "/sts-denied":
            return self.send(403, {"error": "permission_denied", "error_description": "The caller does not have permission"})
        if body.get("subjectToken") != "aaa.bbb.ccc":
            return self.send(400, {"error": "invalid_grant", "error_description": "Invalid subject token"})
        TOKENS[0] += 1
        self.send(200, {"access_token": "ya29.federated-token", "token_type": "Bearer", "expires_in": 3599})
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$work/fake_google.py" "$fake_port" "$work/http.log" &
fake_google=$!
trap 'kill "$fake_google" 2> /dev/null || true; cleanup' EXIT
for _ in $(seq 1 30); do
  curl -sS "$fake/" > /dev/null 2>&1 && break
  sleep 0.2
done
auth_env=(WORKLOAD_IDENTITY_PROVIDER="$wif" STS_URL="$fake/sts" ACTIONS_ID_TOKEN_REQUEST_URL="$fake/id-token?api=1"
  ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token STS_RETRY_DELAY=0)

: > "$work/http.log"
if run_step auth "${auth_env[@]}" > "$work/auth.log" 2>&1 && [ "$(output access_token)" = "$access_token" ]; then
  pass "auth (google): ID トークンを STS で替えて、アクセストークンを出す"
else
  fail "auth (google): アクセストークンを出せない: $(cat "$work/auth.log")"
fi
sts=$(jq -c 'select(.method == "POST")' "$work/http.log")
if [ "$(jq -r '.body.grantType' <<< "$sts")" = "urn:ietf:params:oauth:grant-type:token-exchange" ] &&
  [ "$(jq -r '.body.requestedTokenType' <<< "$sts")" = "urn:ietf:params:oauth:token-type:access_token" ] &&
  [ "$(jq -r '.body.subjectTokenType' <<< "$sts")" = "urn:ietf:params:oauth:token-type:jwt" ] &&
  [ "$(jq -r '.body.scope' <<< "$sts")" = "https://www.googleapis.com/auth/cloud-platform" ] &&
  [ "$(jq -r '.body.audience' <<< "$sts")" = "//iam.googleapis.com/$wif" ] &&
  [ "$(jq -r '.body.subjectToken' <<< "$sts")" = "$id_token" ] &&
  [ "$(jq -r '.path' <<< "$sts")" = "/sts" ]; then
  pass "auth (google): STS に、token-exchange・access_token・jwt・cloud-platform の scope・WIF の audience・ID トークンを送る"
else
  fail "auth (google): STS への要求が違う: $sts"
fi
if jq -e 'select(.method == "GET" and .auth == "bearer request-token")' "$work/http.log" > /dev/null; then
  pass "auth (google): ID トークンを、audience https://iam.googleapis.com/<プロバイダー> で、リクエストのトークンを付けて取る"
else
  fail "auth (google): ID トークンの要求が違う: $(cat "$work/http.log")"
fi
for token in request-token "$id_token" "$access_token"; do
  if grep -qxF "::add-mask::$token" "$work/auth.log"; then
    pass "auth (google): $token を add-mask する"
  else
    fail "auth (google): $token を add-mask していない: $(cat "$work/auth.log")"
  fi
done
# mask してから使う (mask より前にトークンを出さない)
if [ "$(grep -n -m1 -F 'add-mask::request-token' "$work/auth.log" | cut -d: -f1)" = "1" ]; then
  pass "auth (google): リクエストのトークンは、使う前に mask する"
else
  fail "auth (google): add-mask の順が違う: $(cat "$work/auth.log")"
fi
if ! grep -F -e "$id_token" -e "$access_token" "$work/auth.log" | grep -vq 'add-mask'; then
  pass "auth (google): トークンを、mask する行のほかに出さない"
else
  fail "auth (google): トークンをログに出した: $(cat "$work/auth.log")"
fi

if run_step auth "${auth_env[@]}" ACTIONS_ID_TOKEN_REQUEST_URL= > /dev/null 2>&1; then
  fail "auth (google): id-token: write が無い (リクエストの URL が無い) のに成功した"
else
  pass "auth (google): id-token: write が無ければ失敗する"
fi
if run_step auth "${auth_env[@]}" ACTIONS_ID_TOKEN_REQUEST_URL="$fake/id-token?fail=1" > /dev/null 2>&1; then
  fail "auth (google): ID トークンを取れないのに成功した"
else
  pass "auth (google): ID トークンを取れなければ失敗する"
fi
if run_step auth "${auth_env[@]}" ACTIONS_ID_TOKEN_REQUEST_URL="$fake/id-token?bad=1" > /dev/null 2>&1; then
  fail "auth (google): JWT の形でない ID トークンで成功した"
else
  pass "auth (google): JWT の形でない ID トークンは断る"
fi
if run_step auth "${auth_env[@]}" STS_URL="http://127.0.0.1:1/sts" > /dev/null 2>&1; then
  fail "auth (google): STS に繋がらないのに成功した"
else
  pass "auth (google): STS に繋がらなければ失敗する"
fi
# STS が一時的に失敗したとき (503) は、3 回まで試す。403 などは試さない
: > "$work/http.log"
if run_step auth "${auth_env[@]}" STS_URL="$fake/sts-flaky" > "$work/auth-flaky.log" 2>&1 && [ "$(output access_token)" = "$access_token" ] &&
  [ "$(jq -c 'select(.method == "POST")' "$work/http.log" | wc -l)" = "3" ]; then
  pass "auth (google): STS が 503 を 2 回返しても、3 回目で成功する"
else
  fail "auth (google): STS の 503 のやり直しが違う: $(cat "$work/auth-flaky.log")"
fi
: > "$work/http.log"
if run_step auth "${auth_env[@]}" STS_URL="$fake/sts-down" > "$work/auth-down.log" 2>&1; then
  fail "auth (google): STS が 503 を返し続けたのに成功した"
elif grep -q "HTTP 503" "$work/auth-down.log" && [ "$(jq -c 'select(.method == "POST")' "$work/http.log" | wc -l)" = "3" ]; then
  pass "auth (google): STS が 503 を返し続けたら、3 回で諦めて失敗する"
else
  fail "auth (google): STS が 503 を返し続けたときの動きが違う: $(cat "$work/auth-down.log")"
fi
: > "$work/http.log"
run_step auth "${auth_env[@]}" STS_URL="$fake/sts-denied" > /dev/null 2>&1 || true
if [ "$(jq -c 'select(.method == "POST")' "$work/http.log" | wc -l)" = "1" ]; then
  pass "auth (google): STS が 403 を返したときは、やり直さない"
else
  fail "auth (google): 403 をやり直した"
fi

# STS が断ったとき: error を出し、トークンは出さない
if run_step auth "${auth_env[@]}" STS_URL="$fake/sts-denied" > "$work/sts-fail.log" 2>&1; then
  fail "auth (google): STS が断ったのに成功した"
elif grep -q "permission_denied: The caller does not have permission" "$work/sts-fail.log" && grep -q "HTTP 403" "$work/sts-fail.log" &&
  ! grep -F -e "$access_token" "$work/sts-fail.log" | grep -vq 'add-mask' && [ -z "$(output access_token)" ]; then
  pass "auth (google): STS が断ったら、応答の error を出して失敗する (トークンは出さない)"
else
  fail "auth (google): STS が断ったときの出力が違う: $(cat "$work/sts-fail.log")"
fi

store_env=("${auth_env[@]}" TOKEN="$access_token" AR_API="$fake" PROJECT=my-project LOCATION=asia-northeast1 GITHUB_REPOSITORY=theindiehacker/example
  GITHUB_REF_PROTECTED=true GITHUB_EVENT_NAME=push STORE_RETRY_DELAY=0)
# 置き場 $1 を読んだ回数
store_reads() { jq -c --arg store "$1" 'select(.path | endswith("/repositories/" + $store))' "$work/http.log" | wc -l | tr -d ' '; }
if run_step store "${store_env[@]}" STORE=repo-424242 > /dev/null 2>&1; then
  pass "store: 置き場があれば (200) 続ける"
else
  fail "store: 置き場があるのに失敗した"
fi
if jq -e 'select(.path == "/v1/projects/my-project/locations/asia-northeast1/repositories/repo-424242" and .auth == "Bearer ya29.federated-token")' "$work/http.log" > /dev/null; then
  pass "store: Artifact Registry の API で、repo-<番号> を、アクセストークン付きで読む"
else
  fail "store: 要求が違う: $(tail -3 "$work/http.log")"
fi
# 作ったばかりの置き場は、権限が行き渡るまで読めない (404・403)
for code in 404 403; do
  if run_step store "${store_env[@]}" STORE=repo-later-$code > "$work/store.log" 2>&1 && [ "$(store_reads repo-later-$code)" = "3" ]; then
    pass "store: $code が 2 回続いても、読めるまで待って続ける"
  else
    fail "store: $code のあとに読めるようになっても、続けない: $(cat "$work/store.log")"
  fi
  : > "$work/http.log"
  if run_step store "${store_env[@]}" STORE=repo-$code > "$work/store.log" 2>&1; then
    fail "store: 置き場が $code なのに成功した"
  elif grep -q "HTTP $code" "$work/store.log" && grep -q "数分おいて" "$work/store.log" && grep -q "管理者" "$work/store.log" &&
    grep -q "theindiehacker/example" "$work/store.log" && [ "$(store_reads repo-$code)" = "41" ]; then
    pass "store: $code が続けば、10 分 (15 秒おきに 40 回) 待って、番号と、やり直し方を案内して失敗する"
  else
    fail "store: $code が続いたときの動きが違う ($(store_reads repo-$code) 回): $(cat "$work/store.log")"
  fi
done
if [[ "$(step_script store)" == *'${STORE_RETRY_DELAY:-15}'* ]] && [[ "$(step_script exists)" == *'${STORE_RETRY_DELAY:-15}'* ]] &&
  [ "$(yq -r '.jobs.publish["timeout-minutes"]' "$workflow")" -ge 50 ]; then
  pass "store・exists: 15 秒おきに確かめ、2 つとも最長まで待っても、ビルドの時間 (30 分) が残る"
else
  fail "store・exists: 待つ間隔か、ジョブの timeout-minutes が違う"
fi
# 待っても権限が付かない呼び方では、待たない
for bad in GITHUB_REF_PROTECTED=false GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_NAME=schedule; do
  : > "$work/http.log"
  if run_step store "${store_env[@]}" STORE=repo-403 "$bad" > "$work/store.log" 2>&1; then
    fail "store: $bad で 403 なのに成功した"
  elif grep -q "保護した main か保護したタグ" "$work/store.log" && ! grep -q "数分おいて" "$work/store.log" && [ "$(store_reads repo-403)" = "1" ]; then
    pass "store: $bad なら、待たずに、呼び方を案内して失敗する"
  else
    fail "store: $bad のときの動きが違う ($(store_reads repo-403) 回): $(cat "$work/store.log")"
  fi
done
for event in workflow_dispatch release; do
  if run_step store "${store_env[@]}" STORE=repo-later-$event-403 GITHUB_EVENT_NAME=$event > /dev/null 2>&1; then
    pass "store: $event でも待つ"
  else
    fail "store: $event で待たない"
  fi
done
if run_step store "${store_env[@]}" STORE=repo-500 > "$work/store.log" 2>&1; then
  fail "store: 500 なのに成功した"
elif grep -q "確かめられません (HTTP 500)" "$work/store.log"; then
  pass "store: ほかの応答 (500) は、確かめられないとして失敗する"
else
  fail "store: 500 のときの案内が違う: $(cat "$work/store.log")"
fi
if run_step store "${store_env[@]}" STORE=repo-424242 AR_API=http://127.0.0.1:1 > /dev/null 2>&1; then
  fail "store: 繋がらないのに成功した"
else
  pass "store: Artifact Registry に繋がらなければ失敗する"
fi

# 置き場の確かめは、ビルドと同じタグの確かめより前に動く
order=$(yq -r '.jobs.publish.steps[].id' "$workflow" | tr '\n' ' ')
if [[ "$order" == *"auth store aws-auth login exists"* ]] && [[ "$order" == *"exists checkout"* ]]; then
  pass "store: 認証の後、タグの確かめ・ビルドより前に動く"
else
  fail "store: step の順が違う: $order"
fi

if [[ "$(step_field aws-auth uses)" =~ ^aws-actions/configure-aws-credentials@[0-9a-f]{40}$ ]] &&
  [ "$(step_field aws-auth 'with["role-to-assume"]')" = '${{ inputs.aws_role_arn }}' ] &&
  [ "$(step_field aws-auth 'with["aws-region"]')" = '${{ steps.check.outputs.region }}' ] &&
  [ "$(step_field aws-auth 'with["audience"]')" = "sts.amazonaws.com" ] &&
  [ "$(step_field aws-auth 'with["output-credentials"]')" = "true" ] &&
  [ "$(step_field aws-auth 'with["output-env-credentials"]')" = "false" ]; then
  pass "aws-auth: IAM ロールを OIDC (audience sts.amazonaws.com) で借り、認証情報を後の step の環境変数に残さない"
else
  fail "aws-auth: uses か with が違う: $(step_field aws-auth uses) $(step_field aws-auth with)"
fi

# ---- registry へのログイン (login) ----

docker run -d --rm --name "$container" -p "$port:5000" registry:2 > /dev/null
for _ in $(seq 1 30); do
  curl -fsS "http://$registry/v2/" > /dev/null 2>&1 && break
  sleep 1
done

# 偽の aws コマンド。借りた認証情報で ecr get-login-password --region ap-northeast-1 を呼んだときだけ、パスワードを返す
mkdir -p "$work/bin"
cat > "$work/bin/aws" <<'AWS'
#!/usr/bin/env bash
if [ "$*" = "ecr get-login-password --region ap-northeast-1" ] && [ "$AWS_ACCESS_KEY_ID" = "AKIAEXAMPLE" ] &&
  [ "$AWS_SECRET_ACCESS_KEY" = "secret" ] && [ "$AWS_SESSION_TOKEN" = "session" ]; then
  echo "ecr-password"
  exit 0
fi
echo "unexpected: $*" >&2
exit 254
AWS
chmod +x "$work/bin/aws"
docker_auth() {
  jq -r --arg host "$registry" '.auths[$host].auth // empty' "$work/docker-config/config.json" | base64 -d
}
aws_login_env=(CLOUD=aws HOST="$registry" REGION=ap-northeast-1 PATH="$work/bin:$PATH"
  AWS_ACCESS_KEY_ID=AKIAEXAMPLE AWS_SECRET_ACCESS_KEY=secret AWS_SESSION_TOKEN=session)

: > "$work/env"
if run_step login "${auth_env[@]}" CLOUD=google HOST="$registry" REGION= > /dev/null 2>&1 &&
  [ "$(output authorization)" = "Bearer $access_token" ] &&
  [ "$(docker_auth)" = "oauth2accesstoken:$access_token" ] &&
  grep -qxF "DOCKER_CONFIG=$work/docker-config" "$work/env"; then
  pass "login (google): 取り直したアクセストークンで、RUNNER_TEMP の中の DOCKER_CONFIG にログインし、Bearer を出す"
else
  fail "login (google): 出力かログインが違う: $(cat "$work/output")"
fi

rm -rf "$work/docker-config"
if run_step login "${aws_login_env[@]}" > /dev/null 2>&1 &&
  [ "$(output authorization)" = "Basic $(printf 'AWS:ecr-password' | base64 -w0)" ] &&
  [ "$(docker_auth)" = "AWS:ecr-password" ]; then
  pass "login (aws): 借りた IAM ロールで ECR のパスワードを取ってログインし、Basic を出す"
else
  fail "login (aws): 出力かログインが違う: $(cat "$work/output")"
fi

run_step login "${aws_login_env[@]}" > "$work/mask.log" 2>&1 || true
if grep -qxF "::add-mask::ecr-password" "$work/mask.log"; then
  pass "login (aws): ECR のパスワードをログに出さない (add-mask)"
else
  fail "login (aws): ECR のパスワードを add-mask していない"
fi

if run_step login "${aws_login_env[@]}" AWS_SESSION_TOKEN= > /dev/null 2>&1; then
  fail "login (aws): ECR のパスワードを取れないのに成功した"
else
  pass "login (aws): ECR のパスワードを取れなければ失敗する"
fi

if [ "$(step_field login env.AWS_ACCESS_KEY_ID)" = '${{ steps.aws-auth.outputs.aws-access-key-id }}' ] &&
  [ "$(step_field login env.AWS_SECRET_ACCESS_KEY)" = '${{ steps.aws-auth.outputs.aws-secret-access-key }}' ] &&
  [ "$(step_field login env.AWS_SESSION_TOKEN)" = '${{ steps.aws-auth.outputs.aws-session-token }}' ] &&
  [ "$(step_field exists env.AUTHORIZATION)" = '${{ steps.login.outputs.authorization }}' ] &&
  [ "$(step_field exists env.CLOUD)" = '${{ inputs.cloud }}' ]; then
  pass "login・exists: 借りた認証情報は login にだけ渡し、exists は login の Authorization で確かめる"
else
  fail "login・exists: env が違う: $(step_field login env) / $(step_field exists env)"
fi

# ---- 同じタグがあればスキップする (exists)・step の順と if ----

mkdir -p "$work/src/app"
cat > "$work/src/app/Dockerfile" <<'EOF'
FROM busybox:1.37 AS base
RUN echo base > /stage
FROM base AS api
RUN echo api > /stage
FROM base AS worker
RUN echo worker > /stage
EOF

image_path="test/apps/sample"
exists_env=(REGISTRY_URL="http://$registry" IMAGE_PATH="$image_path" VERSION=v1.0.0 AUTHORIZATION="Bearer dummy")
load_env=(IMAGE="$registry/$image_path" VERSION=v1.0.0 CONTEXT="$work/src" FILE="$work/src/app/Dockerfile" TARGET=api
  GITHUB_WORKSPACE="$work/src" GITHUB_REPOSITORY=theindiehacker/example GITHUB_SHA=0123456789abcdef GITHUB_SERVER_URL=https://github.com)

if run_step exists "${exists_env[@]}" > /dev/null && [ "$(output exists)" = "false" ]; then
  pass "exists: タグが無ければ exists=false"
else
  fail "exists: タグが無いのに exists=false にならない: $(cat "$work/output")"
fi

# 置き場の権限が行き渡る途中では、store が通ったあとも 403 が返ることがある
fake_exists_env=("${auth_env[@]}" REGISTRY_URL="$fake" VERSION=v1.0.0 AUTHORIZATION="Bearer dummy" CLOUD=google STORE_RETRY_DELAY=0)
heads() { jq -c 'select(.method == "HEAD")' "$work/http.log" | wc -l | tr -d ' '; }
: > "$work/http.log"
if run_step exists "${fake_exists_env[@]}" IMAGE_PATH=later-new/sample > /dev/null 2>&1 && [ "$(output exists)" = "false" ] &&
  [ "$(jq -r 'select(.method == "HEAD") | .auth' "$work/http.log" | tr '\n' ',')" = "Bearer dummy,Bearer $access_token,Bearer $access_token," ]; then
  pass "exists: 403 が 2 回続いても、取り直したトークンで確かめ直し、タグが無ければ exists=false"
else
  fail "exists: 403 のあとに 404 になっても、exists=false にならない: $(cat "$work/output")"
fi
if run_step exists "${fake_exists_env[@]}" IMAGE_PATH=later-exists/sample > /dev/null 2>&1 && [ "$(output exists)" = "true" ] &&
  [ "$(output digest)" = "sha256:$(printf 'a%.0s' $(seq 1 64))" ]; then
  pass "exists: 403 のあとにタグが見つかれば、その digest を出す"
else
  fail "exists: 403 のあとにタグが見つかっても、digest を出さない: $(cat "$work/output")"
fi
for case in "google 41" "aws 1"; do
  read -r cloud reads <<< "$case"
  : > "$work/http.log"
  if run_step exists "${fake_exists_env[@]}" IMAGE_PATH=denied/sample CLOUD="$cloud" > "$work/exists.log" 2>&1; then
    fail "exists ($cloud): 403 が続いたのに成功した"
  elif grep -q "HTTP 403" "$work/exists.log" && [ "$(heads)" = "$reads" ]; then
    pass "exists ($cloud): 403 が続けば、$reads 回確かめて失敗する"
  else
    fail "exists ($cloud): 403 が続いたときの動きが違う ($(heads) 回): $(cat "$work/exists.log")"
  fi
done

# scan が失敗したら、後ろの build (push) は動かない
for id in checkout ignore trivy load scan build; do
  if [ "$(step_if "$id")" = "steps.exists.outputs.exists == 'false'" ]; then
    pass "$id: タグが無いときだけ動き、if で失敗を越えない"
  else
    fail "$id: if が違う: $(step_if "$id")"
  fi
done
if [[ "$order" == *"exists checkout ignore trivy buildx load scan build "* ]]; then
  pass "順: checkout の後、検査から外す設定・Trivy・ビルド・検査・push の順に動く"
else
  fail "順が違う: $order"
fi

# ---- 検査から外す設定 (ignore)・Trivy を入れる (trivy) ----

# deploy.yml と同じ step にする (中身は tests/deploy_test.sh が確かめる)
deploy_step_field() {
  yq -r ".jobs.deploy.steps[] | select(.id == \"$1\") | .$2" "$deploy_workflow"
}
for id in ignore trivy; do
  if [ "$(step_field "$id" run)" = "$(deploy_step_field "$id" run)" ] && [ "$(step_field "$id" env)" = "$(deploy_step_field "$id" env)" ]; then
    pass "$id: run と env が deploy.yml と同じ"
  else
    fail "$id: run か env が deploy.yml と違う"
  fi
done

# ---- ビルドして Docker に置く (load) ----

layers_pattern='^\["sha256:[0-9a-f]{64}"(,"sha256:[0-9a-f]{64}")*\]$'
registry_status() {
  curl -sS -o /dev/null -w '%{http_code}' -H "Accept: application/vnd.oci.image.index.v1+json" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    -H "Accept: application/vnd.docker.distribution.manifest.v2+json" "http://$registry/v2/$image_path/manifests/$1"
}

layers=""
if run_step load "${load_env[@]}"; then
  layers=$(output layers)
  if [ "$(output ref)" = "$registry/$image_path:v1.0.0" ] && [[ "$layers" =~ $layers_pattern ]] &&
    [ "$(docker image inspect --format '{{json .RootFS.Layers}}' "$registry/$image_path:v1.0.0" | jq -c .)" = "$layers" ]; then
    pass "load: target を指定してビルドし、runner の Docker に置いて、ref とレイヤーを出す"
  else
    fail "load: 出力が違う: $(cat "$work/output")"
  fi
else
  fail "load: ビルドに失敗した"
fi
if [ "$(registry_status v1.0.0)" = "404" ]; then
  pass "load: registry には push しない"
else
  fail "load: registry に push した"
fi

# ---- 検査 (scan) ----

# 偽の trivy: 引数・作業ディレクトリ・DOCKER_CONFIG とその中身・--config の中身・最後の引数のイメージを Docker から読めるかを記録し、FAKE_TRIVY_EXIT で終わる
cat > "$work/bin/trivy" << FAKE
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$work/trivy-args"
pwd > "$work/trivy-cwd"
printf '%s' "\${DOCKER_CONFIG-}" > "$work/trivy-docker-config"
ls -A "\${DOCKER_CONFIG:-/nonexistent}" > "$work/trivy-docker-config-files" 2> /dev/null || echo missing > "$work/trivy-docker-config-files"
ref=""
while [ \$# -gt 0 ]; do
  if [ "\$1" = "--config" ]; then cat "\$2" > "$work/trivy-config-content"; fi
  ref=\$1
  shift
done
if docker image inspect "\$ref" > /dev/null 2>&1; then echo yes; else echo no; fi > "$work/trivy-image-found"
exit "\${FAKE_TRIVY_EXIT:-0}"
FAKE
chmod +x "$work/bin/trivy"
scan_env=(REF="$registry/$image_path:v1.0.0" IGNORE_FILE= PATH="$work/bin:$PATH")

if run_step scan "${scan_env[@]}" > "$work/scan.log" 2>&1; then
  pass "scan: trivy が 0 を返せば通る"
else
  fail "scan: trivy が 0 を返したのに失敗した: $(cat "$work/scan.log")"
fi
args=$(tr '\n' ' ' < "$work/trivy-args")
deploy_scan=$(deploy_step_field scan run)
for want in "--scanners vuln" "--severity CRITICAL,HIGH" "--ignore-unfixed" "--exit-code 1" "--db-repository mirror.gcr.io/aquasec/trivy-db" "--java-db-repository mirror.gcr.io/aquasec/trivy-java-db"; do
  if [[ "$args" == *"$want"* ]] && [[ "$deploy_scan" == *"$want"* ]]; then
    pass "scan: deploy.yml と同じく、引数に $want がある"
  else
    fail "scan: 引数に $want が無いか、deploy.yml と違う: $args"
  fi
done
if [[ "$args" == *" image --image-src docker "* ]] && [ "$(tail -1 "$work/trivy-args")" = "$registry/$image_path:v1.0.0" ] &&
  [ "$(cat "$work/trivy-image-found")" = "yes" ]; then
  pass "scan: load が置いたイメージを、runner の Docker から読む (--image-src docker)"
else
  fail "scan: 読むイメージが違う: $args (Docker にある: $(cat "$work/trivy-image-found"))"
fi
config=$(grep -xF -A1 -- '--config' "$work/trivy-args" | tail -1)
ignorefile=$(grep -xF -A1 -- '--ignorefile' "$work/trivy-args" | tail -1)
if [[ "$config" == "$work"/* ]] && [ ! -s "$work/trivy-config-content" ] && [[ "$ignorefile" == "$work"/* ]]; then
  pass "scan: 設定が無ければ、workflow が作る空の --config・--ignorefile を絶対パスで渡す"
else
  fail "scan: --config か --ignorefile が違う: $config / $ignorefile"
fi
if [ "$(cat "$work/trivy-cwd")" != "$PWD" ] && [[ "$(cat "$work/trivy-cwd")" == "$work"/* ]]; then
  pass "scan: checkout でなく、空の作業ディレクトリで動かす"
else
  fail "scan: 作業ディレクトリが違う: $(cat "$work/trivy-cwd")"
fi
docker_config=$(cat "$work/trivy-docker-config")
if [[ "$docker_config" == "$work"/* ]] && [ ! -s "$work/trivy-docker-config-files" ]; then
  pass "scan: registry の認証情報を渡さない (DOCKER_CONFIG は空のディレクトリ)"
else
  fail "scan: DOCKER_CONFIG が違う: $docker_config ($(cat "$work/trivy-docker-config-files"))"
fi
if [ -n "$docker_config" ] && [ ! -e "$docker_config" ]; then
  pass "scan: 一時のディレクトリは、step の後に消える"
else
  fail "scan: 一時のディレクトリが残っている: $docker_config"
fi
run_step scan "${scan_env[@]}" IGNORE_FILE=.trivyignore.yaml > /dev/null
if grep -qxF "$PWD/.trivyignore.yaml" "$work/trivy-args"; then
  pass "scan: 設定があれば、その絶対パスを --ignorefile で渡す"
else
  fail "scan: --ignorefile が違う: $(tr '\n' ' ' < "$work/trivy-args")"
fi
if run_step scan "${scan_env[@]}" FAKE_TRIVY_EXIT=1 > /dev/null 2>&1; then
  fail "scan: trivy が 1 を返したのに通った"
else
  pass "scan: trivy が 1 を返すと失敗する"
fi
if [ "$(step_field scan env.REF)" = '${{ steps.load.outputs.ref }}' ] && [ "$(step_field scan env.IGNORE_FILE)" = '${{ steps.ignore.outputs.file }}' ] &&
  [ "$(step_field build env.LAYERS)" = '${{ steps.load.outputs.layers }}' ]; then
  pass "scan・build: load の出力と、確かめた設定のファイルだけを使う"
else
  fail "scan・build: env が違う: $(step_field scan env) / $(step_field build env)"
fi

# ---- push (build) ----

built=""
if run_step build IMAGE="$registry/$image_path" LAYERS="$layers"; then
  built=$(output digest)
  if [[ "$built" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    pass "build: load と同じ引数で push し、レイヤーが検査したものと同じなら digest を出す"
  else
    fail "build: digest が違う: $built"
  fi
else
  fail "build: push に失敗した"
fi

if [ -n "$built" ]; then
  docker image rm -f "$registry/$image_path:v1.0.0" > /dev/null 2>&1 || true
  if docker pull -q "$registry/$image_path@$built" > /dev/null &&
    [ "$(docker run --rm "$registry/$image_path@$built" cat /stage)" = "api" ]; then
    pass "build: 出力の digest で pull でき、指定した target の中身になる"
  else
    fail "build: 出力の digest で pull できないか、target が違う"
  fi
  source_label=$(docker image inspect "$registry/$image_path@$built" --format '{{index .Config.Labels "org.opencontainers.image.source"}}')
  if [ "$source_label" = "https://github.com/theindiehacker/example" ]; then
    pass "build: イメージに、ビルドしたリポジトリのラベルを付ける"
  else
    fail "build: org.opencontainers.image.source が違う: $source_label"
  fi
fi

# ビルドと検査に 5 分より長くかかると、login のトークンは切れているので、push の前に取り直す
docker_config() { printf '{"auths":{"%s":{"auth":"%s"}}}' "$registry" "$(printf 'oauth2accesstoken:expired' | base64)" > "$work/docker-config/config.json"; }
relogin_env=("${auth_env[@]}" HOST="$registry" DOCKER_CONFIG="$work/docker-config" IMAGE="$registry/$image_path" LAYERS="$layers")
mkdir -p "$work/docker-config"
run_step load "${load_env[@]}" VERSION=v1.0.5 > /dev/null 2>&1 || true
docker_config
if run_step build "${relogin_env[@]}" CLOUD=google > "$work/relogin.log" 2>&1 && [ "$(docker_auth)" = "oauth2accesstoken:$access_token" ]; then
  pass "build (google): push の前に、トークンを取り直してログインする"
else
  fail "build (google): push の前にトークンを取り直さない: $(tail -5 "$work/relogin.log")"
fi
docker_config
if run_step build "${relogin_env[@]}" CLOUD=aws > "$work/relogin.log" 2>&1 && [ "$(docker_auth)" = "oauth2accesstoken:expired" ]; then
  pass "build (aws): login の認証のまま push する"
else
  fail "build (aws): login の認証を変えたか、push に失敗した: $(tail -5 "$work/relogin.log")"
fi

zero_layers="[\"sha256:$(printf '0%.0s' $(seq 64))\"]"
if run_step load "${load_env[@]}" VERSION=v1.0.4 > /dev/null 2>&1 &&
  ! run_step build IMAGE="$registry/$image_path" LAYERS="$zero_layers" > "$work/mismatch.log" 2>&1 &&
  grep -q "検査したものと違います" "$work/mismatch.log"; then
  pass "build: push したイメージのレイヤーが、検査したものと違えば失敗する"
else
  fail "build: レイヤーが違うのに失敗しないか、案内が無い: $(cat "$work/mismatch.log")"
fi

# load で作り、build で push する。build_extra は両方に渡す (docker-container のビルダーなど)
build_extra=()
publish_image() {
  run_step load "${load_env[@]}" "${build_extra[@]}" "$@" || return 1
  run_step build IMAGE="$registry/$image_path" LAYERS="$(output layers)" "${build_extra[@]}"
}

# ---- annotation (buildx・load・build) ----

if [ "$(step_if buildx)" = "steps.exists.outputs.exists == 'false' && inputs.annotations != ''" ] &&
  [[ "$(step_field buildx uses)" =~ ^docker/setup-buildx-action@[0-9a-f]{40}$ ]] &&
  [ "$(step_field buildx with.driver)" = "docker-container" ] &&
  [ "$(step_field load env.ANNOTATIONS)" = '${{ inputs.annotations }}' ]; then
  pass "buildx: annotation を渡したときだけ、docker-container のビルダーを用意する"
else
  fail "buildx: if・uses・with か、load の env が違う: $(step_if buildx) / $(step_field buildx uses) / $(step_field buildx with)"
fi

# workflow の setup-buildx-action と同じ docker-container のビルダー。ローカルの registry に push するため、ホストのネットワークを使う
builder="publish-test-builder-$$"
docker buildx create --name "$builder" --driver docker-container --driver-opt network=host > /dev/null
mkdir -p "$work/src/blueprint"
echo 'terraform {}' > "$work/src/blueprint/main.tf"
printf 'FROM scratch\nCOPY *.tf /\n' > "$work/src/blueprint/Dockerfile"
manifest() {
  curl -fsS -H "Accept: application/vnd.oci.image.index.v1+json" -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    -H "Accept: application/vnd.docker.distribution.manifest.v2+json" "http://$registry/v2/$image_path/manifests/$1"
}
build_extra=(BUILDX_BUILDER="$builder")
if publish_image VERSION=v1.0.2 CONTEXT="$work/src/blueprint" FILE= TARGET= ANNOTATIONS="$good_annotations" > /dev/null 2>&1; then
  annotated=$(output digest)
  body=$(manifest v1.0.2)
  if [ "$(jq -r '.mediaType' <<< "$body")" = "application/vnd.oci.image.manifest.v1+json" ] &&
    [ "$(jq -c '.annotations' <<< "$body")" = '{"com.easysaas.engine.type":"inframanager","com.easysaas.engine.version":"1.5.7","empty":""}' ] &&
    [ "$(manifest "$annotated" | jq -c '.annotations')" = "$(jq -c '.annotations' <<< "$body")" ]; then
    pass "build: annotation を manifest に付け、provenance の無い 1 枚の manifest で push し、その digest を出す"
  else
    fail "build: manifest か annotation が違う: $body (digest: $annotated)"
  fi
else
  fail "build: annotation を付けたビルドか push に失敗した"
fi
build_extra=()
docker buildx rm "$builder" > /dev/null 2>&1 || true

if publish_image VERSION=v1.0.3 CONTEXT="$work/src/blueprint" FILE= TARGET= ANNOTATIONS= > /dev/null 2>&1 &&
  [ "$(manifest v1.0.3 | jq -r '.annotations["com.easysaas.engine.type"] // empty')" = "" ]; then
  pass "build: annotation を渡さなければ、今までどおり annotation を付けない"
else
  fail "build: annotation を渡さないビルドが違う"
fi

# リポジトリの中のシンボリックリンクで、外 (RUNNER_TEMP など) を指すものは断る
mkdir -p "$work/outside"
cp "$work/src/app/Dockerfile" "$work/outside/Dockerfile"
ln -s "$work/outside" "$work/src/escape"
for bad in "CONTEXT=$work/src/escape" "FILE=$work/src/escape/Dockerfile"; do
  if run_step load "${load_env[@]}" VERSION=v9.9.9 "$bad" > /dev/null 2>&1; then
    fail "load: リポジトリの外を指すシンボリックリンク ($bad) でビルドした"
  else
    pass "load: リポジトリの外を指すシンボリックリンク (${bad%%=*}) は断る"
  fi
done
rm "$work/src/escape"
mkdir -p "$work/src/linked"
ln -s "$work/outside/Dockerfile" "$work/src/linked/Dockerfile"
if run_step load "${load_env[@]}" VERSION=v9.9.9 CONTEXT="$work/src/linked" FILE= > /dev/null 2>&1; then
  fail "load: file を省略し、<context>/Dockerfile が外を指すシンボリックリンクなのにビルドした"
else
  pass "load: file を省略しても、<context>/Dockerfile が外を指すシンボリックリンクなら断る"
fi
rm -r "$work/src/linked"
if publish_image VERSION=v1.0.1 CONTEXT="$work/src/app" FILE= TARGET=worker > /dev/null 2>&1; then
  pass "load・build: file を省略すると <context>/Dockerfile でビルドする"
else
  fail "load・build: file を省略すると、<context>/Dockerfile でビルドできない"
fi

if run_step exists "${exists_env[@]}" > /dev/null && [ "$(output exists)" = "true" ] && [ "$(output digest)" = "$built" ]; then
  pass "exists: 同じタグがあれば exists=true で、push したときと同じ digest を出す"
else
  fail "exists: 同じタグがあるのに、exists=true と同じ digest にならない: $(cat "$work/output") (push: $built)"
fi

if run_step exists REGISTRY_URL="http://$registry" IMAGE_PATH="$image_path" VERSION=v2.0.0 AUTHORIZATION="Bearer dummy" > /dev/null && [ "$(output exists)" = "false" ]; then
  pass "exists: ほかのタグは exists=false"
else
  fail "exists: ほかのタグなのに exists=false にならない"
fi

# registry を読めないときは、無いとみなしてビルドせず、失敗する
if run_step exists REGISTRY_URL="http://localhost:1" IMAGE_PATH="$image_path" VERSION=v1.0.0 AUTHORIZATION="Bearer dummy" > /dev/null 2>&1; then
  fail "exists: registry に繋がらないのに成功した: $(cat "$work/output")"
else
  pass "exists: registry に繋がらなければ失敗する"
fi
# login の Authorization を、そのまま送る。401 (認証の失敗など) は、無いとみなさずに失敗する
python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    # ECR のように、リポジトリが無ければ NAME_UNKNOWN、タグが無ければ MANIFEST_UNKNOWN を返す
    def not_found(self, body):
        code = "NAME_UNKNOWN" if "/missing/" in self.path else "MANIFEST_UNKNOWN"
        self.send_response(404)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        if body:
            self.wfile.write(("{\"errors\":[{\"code\":\"%s\"}]}" % code).encode())
    def do_GET(self):
        self.not_found(True)
    def do_HEAD(self):
        if "/missing/" in self.path or "/notag/" in self.path:
            return self.not_found(False)
        if self.headers.get("Authorization") == "Basic QVdTOmVjci1wYXNzd29yZA==":
            self.send_response(200)
            self.send_header("Docker-Content-Digest", "sha256:" + "a" * 64)
        else:
            self.send_response(401)
        self.end_headers()
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
' "$((port + 1))" &
denied_server=$!
sleep 1
if run_step exists REGISTRY_URL="http://127.0.0.1:$((port + 1))" IMAGE_PATH="$image_path" VERSION=v1.0.0 \
  AUTHORIZATION="Basic $(printf 'AWS:ecr-password' | base64 -w0)" > /dev/null &&
  [ "$(output exists)" = "true" ] && [ "$(output digest)" = "sha256:$(printf 'a%.0s' $(seq 64))" ]; then
  pass "exists: login の Authorization (ECR の Basic) を、そのまま送る"
else
  fail "exists: Authorization を送っていない: $(cat "$work/output")"
fi
if run_step exists REGISTRY_URL="http://127.0.0.1:$((port + 1))" IMAGE_PATH="$image_path" VERSION=v1.0.0 AUTHORIZATION="Bearer dummy" > /dev/null 2>&1; then
  fail "exists: 401 なのに成功した: $(cat "$work/output")"
else
  pass "exists: 401 なら失敗する"
fi

# ECR は、イメージごとのリポジトリを Terraform で作る (push のロールは作れない)。無ければ、ビルドする前に、作り方を案内して失敗する
fake_url="http://127.0.0.1:$((port + 1))"
if run_step exists REGISTRY_URL="$fake_url" IMAGE_PATH=apps/notag VERSION=v1.0.0 AUTHORIZATION="Bearer dummy" CLOUD=aws > /dev/null &&
  [ "$(output exists)" = "false" ]; then
  pass "exists (aws): ECR のリポジトリがあり、タグが無ければ exists=false"
else
  fail "exists (aws): リポジトリがあるのに exists=false にならない: $(cat "$work/output")"
fi
if run_step exists REGISTRY_URL="$fake_url" IMAGE_PATH=apps/missing VERSION=v1.0.0 AUTHORIZATION="Bearer dummy" CLOUD=aws > "$work/missing.log" 2>&1; then
  fail "exists (aws): ECR のリポジトリが無いのに成功した: $(cat "$work/output")"
elif grep -q "app_images" "$work/missing.log"; then
  pass "exists (aws): ECR のリポジトリが無ければ、app_images に足すよう案内して失敗する"
else
  fail "exists (aws): ECR のリポジトリが無いときの案内が無い: $(cat "$work/missing.log")"
fi
if run_step exists REGISTRY_URL="$fake_url" IMAGE_PATH=apps/missing VERSION=v1.0.0 AUTHORIZATION="Bearer dummy" CLOUD=google > /dev/null &&
  [ "$(output exists)" = "false" ]; then
  pass "exists (google): イメージがまだ無くても exists=false (Artifact Registry は push で作る)"
else
  fail "exists (google): イメージがまだ無いのに exists=false にならない: $(cat "$work/output")"
fi
kill "$denied_server"

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures 件失敗" >&2
  exit 1
fi
echo "すべて通った"
