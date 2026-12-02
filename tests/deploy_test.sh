#!/usr/bin/env bash
# deploy.yml (Cloud Run へのデプロイの reusable workflow) の step を抜き出し、偽の trivy・gcloud・curl で確かめる。
# Google Cloud の認証 (WIF) と、本物の Trivy・Cloud Run は確かめない (本物のクラウドが要るため)。
# 要るもの: jq・yq (jq の書き方が通るもの)・tar・sha256sum。使い方: bash tests/deploy_test.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
workflow="$root/.github/workflows/deploy.yml"
work=$(mktemp -d)
: "${work:?}"
failures=0

cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT

# deploy.yml の id の step の run を取り出す
step_script() {
  local script
  script=$(yq -r ".jobs.deploy.steps[] | select(.id == \"$1\") | .run" "$workflow")
  if [ -z "$script" ] || [ "$script" = "null" ]; then
    echo "deploy.yml に id: $1 の step がありません" >&2
    return 1
  fi
  printf '%s\n' "$script"
}

# deploy.yml の job の設定: run の step は bash (-eo pipefail) で動く
if [ "$(yq -r '.jobs.deploy.defaults.run.shell' "$workflow")" != "bash" ]; then
  echo "defaults.run.shell が bash でない" >&2
  failures=$((failures + 1))
fi

# deploy.yml の id の step の項目 (with・env など) を取り出す
step_field() {
  yq -r ".jobs.deploy.steps[] | select(.id == \"$1\") | .$2" "$workflow"
}

# step を GitHub Actions の bash と同じオプションで動かす。出力は $work/output に書かれる。PATH の先頭に $work/bin (偽のコマンド) を置く
run_step() {
  local id=$1
  shift
  : > "$work/output"
  : > "$work/summary"
  : > "$work/path"
  step_script "$id" > "$work/$id.sh"
  env GITHUB_OUTPUT="$work/output" GITHUB_ENV="$work/env" GITHUB_PATH="$work/path" GITHUB_STEP_SUMMARY="$work/summary" \
    RUNNER_TEMP="$work" PATH="$work/bin:$PATH" "$@" \
    bash --noprofile --norc -eo pipefail "$work/$id.sh"
}

output() {
  grep -E "^$1=" "$work/output" | tail -1 | cut -d= -f2-
}

pass() { echo "ok - $1"; }
fail() {
  echo "not ok - $1" >&2
  failures=$((failures + 1))
}

# コマンドが成功するか・失敗するかを確かめる (出力は $work/log)
expect_ok() {
  local name=$1
  shift
  if "$@" > "$work/log" 2>&1; then
    pass "$name"
  else
    fail "$name"
    cat "$work/log" >&2
  fi
}
expect_fail() {
  local name=$1
  shift
  if "$@" > "$work/log" 2>&1; then fail "$name (失敗するはずが成功した)"; else pass "$name"; fi
}

mkdir -p "$work/bin"
digest=$(printf 'a%.0s' {1..64})
image="asia-northeast1-docker.pkg.dev/my-artifacts/repo-123456/api@sha256:$digest"

# ---- 入力の検査 (check) ----

check_env=(WORKLOAD_IDENTITY_PROVIDER=projects/123/locations/global/workloadIdentityPools/github/providers/github
  SERVICE_ACCOUNT=deploy@my-project.iam.gserviceaccount.com ENVIRONMENT=production PROJECT=my-project REGION=asia-northeast1
  IMAGE="$image" SERVICE=api JOB= IGNORE_FILE=.trivyignore.yaml)

expect_ok "check: 正しい入力 (service) を受け付ける" run_step check "${check_env[@]}"
expect_ok "check: 正しい入力 (job) を受け付ける" run_step check "${check_env[@]}" SERVICE= JOB=migrate
expect_ok "check: / を含むイメージ名を受け付ける" run_step check "${check_env[@]}" \
  IMAGE="asia-northeast1-docker.pkg.dev/my-artifacts/repo-123456/team/web@sha256:$digest"
expect_ok "check: ignore_file が空なら受け付ける" run_step check "${check_env[@]}" IGNORE_FILE=
expect_ok "check: リポジトリの中の ignore_file を受け付ける" run_step check "${check_env[@]}" IGNORE_FILE=config/trivy.yaml

expect_fail "check: タグのイメージは失敗する" run_step check "${check_env[@]}" \
  IMAGE=asia-northeast1-docker.pkg.dev/my-artifacts/repo-123456/api:v1.0.0
expect_fail "check: digest の無いイメージは失敗する" run_step check "${check_env[@]}" \
  IMAGE=asia-northeast1-docker.pkg.dev/my-artifacts/repo-123456/api
expect_fail "check: 63 桁の digest は失敗する" run_step check "${check_env[@]}" \
  IMAGE="asia-northeast1-docker.pkg.dev/my-artifacts/repo-123456/api@sha256:${digest:1}"
expect_fail "check: 大文字の digest は失敗する" run_step check "${check_env[@]}" \
  IMAGE="asia-northeast1-docker.pkg.dev/my-artifacts/repo-123456/api@sha256:${digest^^}"
expect_fail "check: Artifact Registry でないイメージは失敗する" run_step check "${check_env[@]}" \
  IMAGE="docker.io/library/nginx@sha256:$digest"
expect_fail "check: service と job の両方は失敗する" run_step check "${check_env[@]}" SERVICE=api JOB=migrate
expect_fail "check: service も job も無いと失敗する" run_step check "${check_env[@]}" SERVICE= JOB=
expect_fail "check: Cloud Run の名前の形でない service は失敗する" run_step check "${check_env[@]}" SERVICE=API_1
expect_fail "check: 絶対パスの ignore_file は失敗する" run_step check "${check_env[@]}" IGNORE_FILE=/etc/trivy.yaml
expect_fail "check: - で始まる ignore_file は失敗する" run_step check "${check_env[@]}" IGNORE_FILE=--config.yaml
expect_fail "check: .yaml・.yml 以外の ignore_file は失敗する (.trivyignore)" run_step check "${check_env[@]}" IGNORE_FILE=.trivyignore
expect_fail "check: .txt の ignore_file は失敗する" run_step check "${check_env[@]}" IGNORE_FILE=ignore.txt
expect_ok "check: .yml の ignore_file を受け付ける" run_step check "${check_env[@]}" IGNORE_FILE=trivy.yml
expect_fail "check: .. を含む ignore_file は失敗する" run_step check "${check_env[@]}" IGNORE_FILE=../trivy.yaml
expect_fail "check: environment が空だと失敗する" run_step check "${check_env[@]}" ENVIRONMENT=
expect_fail "check: SA のメールでない service_account は失敗する" run_step check "${check_env[@]}" SERVICE_ACCOUNT=deploy
expect_fail "check: WIF のプロバイダーでない値は失敗する" run_step check "${check_env[@]}" WORKLOAD_IDENTITY_PROVIDER=github

# ---- 検査から外す設定 (ignore) ----

ws="$work/ws"
mkdir -p "$ws"
run_ignore() { (cd "$ws" && run_step ignore IGNORE_FILE=.trivyignore.yaml); }

rm -f "$ws/.trivyignore.yaml"
if run_ignore > "$work/log" 2>&1 && [ -z "$(output file)" ]; then
  pass "ignore: ファイルが無ければ外さない (file が空)"
else
  fail "ignore: ファイルが無いときの動きが違う"
fi

cat > "$ws/.trivyignore.yaml" << 'YAML'
vulnerabilities:
  - id: CVE-2024-0001
    statement: ベースイメージの修正待ち
    expired_at: 2026-12-31
    paths:
      - "usr/lib/libfoo.so"
misconfigurations:
  - id: AVD-DS-0002
    statement: 検証用のイメージ
    expired_at: 2026-12-31
secrets:
  - id: aws-access-key-id
    statement: テスト用の鍵
    expired_at: 2026-06-30
licenses:
  - id: GPL-3.0-only
    statement: 配布しない
    expired_at: 2026-06-30
YAML
if run_ignore > "$work/log" 2>&1 && [ "$(output file)" = ".trivyignore.yaml" ]; then
  pass "ignore: すべての項目に statement と expired_at があれば通る"
else
  fail "ignore: 正しい設定を断った"
  cat "$work/log" >&2
fi

printf 'vulnerabilities: []\n' > "$ws/.trivyignore.yaml"
expect_ok "ignore: 項目が空の設定は通る" run_ignore

# 空のファイル・コメントだけのファイルは、何も外さない設定として通る (mikefarah 版の yq は null の keys で失敗しやすい)
: > "$ws/.trivyignore.yaml"
expect_ok "ignore: 空のファイルは通る" run_ignore
printf '# 今は外すものが無い\n' > "$ws/.trivyignore.yaml"
expect_ok "ignore: コメントだけのファイルは通る" run_ignore

# 引用符で囲んだ期限は、Trivy が RFC 3339 として読めず断るので、ここでも断る
for quoted in '"2026-12-31"' "'2026-12-31'"; do
  printf 'vulnerabilities:\n  - id: X-1\n    statement: 理由\n    expired_at: %s\n' "$quoted" > "$ws/.trivyignore.yaml"
  expect_fail "ignore: 引用符で囲んだ期限 ($quoted) は失敗する" run_ignore
  if grep -q "引用符" "$work/log"; then pass "ignore: 引用符の案内を出す"; else fail "ignore: 引用符の案内が無い"; fi
done

for section in vulnerabilities misconfigurations secrets licenses; do
  printf '%s:\n  - id: X-1\n    statement: 理由\n' "$section" > "$ws/.trivyignore.yaml"
  expect_fail "ignore: $section に expired_at が無いと失敗する" run_ignore
  if grep -q "::error.*$section: X-1" "$work/log"; then pass "ignore: $section の項目を ::error:: に出す"; else fail "ignore: ::error:: に $section: X-1 が無い"; fi
  printf '%s:\n  - id: X-1\n    expired_at: 2026-12-31\n' "$section" > "$ws/.trivyignore.yaml"
  expect_fail "ignore: $section に statement が無いと失敗する" run_ignore
  printf '%s:\n  - id: X-1\n    statement: ""\n    expired_at: 2026-12-31\n' "$section" > "$ws/.trivyignore.yaml"
  expect_fail "ignore: $section の statement が空だと失敗する" run_ignore
done

# 1 つでも足りなければ、ほかが正しくても失敗する
cat > "$ws/.trivyignore.yaml" << 'YAML'
vulnerabilities:
  - id: CVE-2024-0001
    statement: 理由
    expired_at: 2026-12-31
  - id: CVE-2024-0002
    statement: 理由
YAML
expect_fail "ignore: 1 つでも足りなければ失敗する" run_ignore

printf 'vulnerabilities: []\n' > "$work/outside.yaml"
rm -f "$ws/.trivyignore.yaml"
ln -s "$work/outside.yaml" "$ws/.trivyignore.yaml"
expect_fail "ignore: シンボリックリンクは失敗する" run_ignore
rm -f "$ws/.trivyignore.yaml"

# 期限は YYYY-MM-DD だけ
for bad in '"2026-1-31"' '"2026/12/31"' 'tomorrow' '"2026-12-31T00:00:00Z"' '"20261231"'; do
  printf 'vulnerabilities:\n  - id: X-1\n    statement: 理由\n    expired_at: %s\n' "$bad" > "$ws/.trivyignore.yaml"
  expect_fail "ignore: 期限が YYYY-MM-DD でない ($bad) と失敗する" run_ignore
done
# 先頭は 4 つのキーだけの map
printf 'unknown:\n  - id: X-1\n    statement: 理由\n    expired_at: 2026-12-31\n' > "$ws/.trivyignore.yaml"
expect_fail "ignore: 知らないキーは失敗する" run_ignore
printf -- '- CVE-2024-0001\n- CVE-2024-0002\n' > "$ws/.trivyignore.yaml"
expect_fail "ignore: 先頭が一覧 (1 行 1 ID) だと失敗する" run_ignore
printf 'vulnerabilities:\n  - id: X-1\n    statement: 理由\n    expired_at: 2026-12-31\nextra: 1\n' > "$ws/.trivyignore.yaml"
expect_fail "ignore: 正しいキーに知らないキーが混ざると失敗する" run_ignore
rm -f "$ws/.trivyignore.yaml"

# ---- Trivy を入れる (trivy) ----

mkdir -p "$work/pkg"
printf '#!/bin/sh\necho fake trivy\n' > "$work/pkg/trivy"
chmod +x "$work/pkg/trivy"
tar -czf "$work/fake.tar.gz" -C "$work/pkg" trivy
fake_sha=$(sha256sum "$work/fake.tar.gz" | cut -d' ' -f1)
# 偽の curl: 取りに行く URL を記録し、-o の先に偽の tar.gz を置く
cat > "$work/bin/curl" << FAKE
#!/usr/bin/env bash
out=""
url=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out=\$2; shift 2 ;;
    -*) shift ;;
    *) url=\$1; shift ;;
  esac
done
echo "\$url" > "$work/curl-url"
cp "$work/fake.tar.gz" "\$out"
FAKE
chmod +x "$work/bin/curl"

trivy_version=$(step_field trivy env.TRIVY_VERSION)
trivy_sha=$(step_field trivy env.TRIVY_SHA256)
if [[ "$trivy_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$trivy_sha" =~ ^[0-9a-f]{64}$ ]]; then
  pass "trivy: 版と SHA-256 を固定している"
else
  fail "trivy: 版 ($trivy_version) か SHA-256 ($trivy_sha) の形が違う"
fi

expect_fail "trivy: SHA-256 が合わないと失敗する (固定の SHA-256 と偽のファイル)" run_step trivy TRIVY_VERSION="$trivy_version" TRIVY_SHA256="$trivy_sha"
if grep -q 'SHA-256' "$work/log"; then pass "trivy: SHA-256 の不一致を ::error:: に出す"; else fail "trivy: 不一致の ::error:: が無い"; fi
expect_ok "trivy: SHA-256 が合えば入れる" run_step trivy TRIVY_VERSION="$trivy_version" TRIVY_SHA256="$fake_sha"
if [ -x "$work/trivy-bin/trivy" ] && grep -qxF "$work/trivy-bin" "$work/path"; then pass "trivy: 展開して GITHUB_PATH に足した"; else fail "trivy: 展開か PATH が違う"; fi
if grep -qx "https://github.com/aquasecurity/trivy/releases/download/v$trivy_version/trivy_${trivy_version}_Linux-64bit.tar.gz" "$work/curl-url"; then
  pass "trivy: 固定した版のリリースから取る"
else
  fail "trivy: ダウンロード先が違う: $(cat "$work/curl-url")"
fi
rm -f "$work/bin/curl"

# ---- 検査 (scan) ----

# 偽の trivy: 引数を 1 行ずつ記録し、環境変数 FAKE_TRIVY_EXIT で終了コードを変える
cat > "$work/bin/trivy" << FAKE
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$work/trivy-args"
pwd > "$work/trivy-cwd"
# 認証情報の渡し方を記録する: DOCKER_CONFIG の場所・設定の中身・ディレクトリとファイルのモード・TRIVY_USERNAME/PASSWORD の有無・ACCESS_TOKEN の有無
printf '%s' "\${DOCKER_CONFIG-}" > "$work/trivy-docker-config"
cat "\${DOCKER_CONFIG:-/nonexistent}/config.json" > "$work/trivy-docker-config-content" 2> /dev/null || true
stat -c '%a' "\${DOCKER_CONFIG:-/nonexistent}" > "$work/trivy-docker-config-dirmode" 2> /dev/null || true
stat -c '%a' "\${DOCKER_CONFIG:-/nonexistent}/config.json" > "$work/trivy-docker-config-filemode" 2> /dev/null || true
env | grep -E '^(TRIVY_USERNAME|TRIVY_PASSWORD|ACCESS_TOKEN)=' > "$work/trivy-env-creds" || true
# 渡された --config の中身 (空であること) を記録する
while [ \$# -gt 0 ]; do
  if [ "\$1" = "--config" ]; then cat "\$2" > "$work/trivy-config-content"; fi
  shift
done
exit "\${FAKE_TRIVY_EXIT:-0}"
FAKE
chmod +x "$work/bin/trivy"
token="ya29.secret-access-token"
# トークンと、その base64 (認証情報そのもの) が、どのコマンドの引数にも出ないことを確かめるため、jq・base64・tr・chmod・mktemp・rm を、引数を記録する包みにする
token_b64=$(printf '%s' "oauth2accesstoken:$token" | base64 | tr -d '\n')
for cmd in jq base64 tr chmod mktemp rm; do
  real=$(command -v "$cmd")
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >> "%s/argv-log"\nexec "%s" "$@"\n' "$work" "$real" > "$work/bin/$cmd"
  chmod +x "$work/bin/$cmd"
done
scan_env=(IMAGE="$image" IGNORE_FILE= ACCESS_TOKEN="$token")

expect_ok "scan: trivy が 0 を返せば通る" run_step scan "${scan_env[@]}" FAKE_TRIVY_EXIT=0
expect_fail "scan: trivy が 1 を返すと失敗する" run_step scan "${scan_env[@]}" FAKE_TRIVY_EXIT=1

: > "$work/argv-log"
run_step scan "${scan_env[@]}" > /dev/null
args=$(tr '\n' ' ' < "$work/trivy-args")
for want in "image" "--scanners vuln" "--severity CRITICAL,HIGH" "--ignore-unfixed" "--exit-code 1" "--db-repository mirror.gcr.io/aquasec/trivy-db" "--java-db-repository mirror.gcr.io/aquasec/trivy-java-db" "$image"; do
  if [[ "$args" == *"$want"* ]]; then pass "scan: 引数に $want がある"; else fail "scan: 引数に $want が無い: $args"; fi
done
# 設定が無くても、Trivy の既定 (作業ディレクトリの .trivyignore・trivy.yaml) に任せず、workflow が作る空のファイルを明示する
ignorefile=$(grep -xF -A1 -- '--ignorefile' "$work/trivy-args" | tail -1)
config=$(grep -xF -A1 -- '--config' "$work/trivy-args" | tail -1)
if [[ "$ignorefile" == /* ]] && [ "$ignorefile" != "/" ]; then pass "scan: 設定が無くても --ignorefile に絶対パスを明示する"; else fail "scan: --ignorefile が絶対パスでない: $ignorefile"; fi
if [[ "$config" == /* ]] && [ ! -s "$work/trivy-config-content" ]; then pass "scan: --config に空の設定の絶対パスを明示する"; else fail "scan: --config が絶対パスでないか、空でない: $config"; fi
if [ "$ignorefile" != "$PWD/.trivyignore" ] && [[ "$ignorefile" == "$work"/* ]]; then pass "scan: 設定が無ければ、workflow が作る空のファイルを --ignorefile にする"; else fail "scan: --ignorefile が workflow の外: $ignorefile"; fi
if [ "$(cat "$work/trivy-cwd")" != "$PWD" ] && [[ "$(cat "$work/trivy-cwd")" == "$work"/* ]]; then pass "scan: checkout でなく、空の作業ディレクトリで動かす"; else fail "scan: 作業ディレクトリが checkout: $(cat "$work/trivy-cwd")"; fi
if grep -q "$token" "$work/trivy-args"; then fail "scan: パスワード (アクセストークン) を引数に渡した"; else pass "scan: パスワードを引数に渡さない"; fi
if [ "$(step_field scan env.ACCESS_TOKEN)" = '${{ steps.auth.outputs.access_token }}' ] &&
  [ "$(step_field scan env.TRIVY_USERNAME)" = "null" ] && [ "$(step_field scan env.TRIVY_PASSWORD)" = "null" ]; then
  pass "scan: アクセストークンを ACCESS_TOKEN で受け取り、TRIVY_USERNAME・TRIVY_PASSWORD は設定しない"
else
  fail "scan: env が違う (ACCESS_TOKEN が無いか、TRIVY_USERNAME・TRIVY_PASSWORD がある)"
fi
# Trivy が繋ぐほかの置き場 (脆弱性の DB・Java DB) に、認証情報を送らない: イメージの置き場のホストだけの docker の設定を渡す
image_host="${image%%/*}"
docker_config=$(cat "$work/trivy-docker-config")
if [ "$(jq -r '.auths | keys | join(",")' "$work/trivy-docker-config-content")" = "$image_host" ] &&
  [ "$(jq -r '.auths | length' "$work/trivy-docker-config-content")" = "1" ] &&
  [ "$(jq -r --arg h "$image_host" '.auths[$h].auth' "$work/trivy-docker-config-content" | base64 -d)" = "oauth2accesstoken:$token" ]; then
  pass "scan: DOCKER_CONFIG の auths は、イメージの置き場のホスト ($image_host) だけ"
else
  fail "scan: DOCKER_CONFIG の auths が違う: $(cat "$work/trivy-docker-config-content")"
fi
if [ -n "$docker_config" ] && [[ "$docker_config" == "$work"/* ]]; then pass "scan: DOCKER_CONFIG は RUNNER_TEMP の下 (checkout の外)"; else fail "scan: DOCKER_CONFIG の場所が違う: $docker_config"; fi
if [ "$(cat "$work/trivy-docker-config-dirmode")" = "700" ] && [ "$(cat "$work/trivy-docker-config-filemode")" = "600" ]; then pass "scan: 設定のディレクトリは 0700・ファイルは 0600"; else fail "scan: モードが違う: $(cat "$work/trivy-docker-config-dirmode") $(cat "$work/trivy-docker-config-filemode")"; fi
if [ ! -s "$work/trivy-env-creds" ]; then pass "scan: Trivy の環境に TRIVY_USERNAME・TRIVY_PASSWORD・ACCESS_TOKEN が無い"; else fail "scan: Trivy の環境に認証情報がある: $(cut -d= -f1 "$work/trivy-env-creds" | tr '\n' ' ')"; fi
if [ -s "$work/argv-log" ] && ! grep -qF -e "$token" -e "$token_b64" "$work/argv-log"; then pass "scan: トークンも、その base64 も、どのコマンドの引数にも出ない"; else fail "scan: 引数にトークンか base64 が出た (または記録が空)"; fi
if [ -n "$docker_config" ] && [ ! -e "$docker_config" ]; then pass "scan: 一時の docker の設定は、step の後に消える"; else fail "scan: 一時の docker の設定が残っている: $docker_config"; fi
run_step scan "${scan_env[@]}" FAKE_TRIVY_EXIT=1 > /dev/null 2>&1 || true
docker_config=$(cat "$work/trivy-docker-config")
if [ -n "$docker_config" ] && [ ! -e "$docker_config" ]; then pass "scan: trivy が失敗しても、一時の docker の設定は消える"; else fail "scan: 失敗時に一時の docker の設定が残っている: $docker_config"; fi
if [ "$(step_field scan env.IGNORE_FILE)" = '${{ steps.ignore.outputs.file }}' ]; then
  pass "scan: 確かめた設定のファイルだけを使う"
else
  fail "scan: IGNORE_FILE が ignore の出力でない"
fi

run_step scan "${scan_env[@]}" IGNORE_FILE=.trivyignore.yaml > /dev/null
if grep -qxF -- '--ignorefile' "$work/trivy-args" && grep -qxF "$PWD/.trivyignore.yaml" "$work/trivy-args"; then
  pass "scan: 設定があれば、その絶対パスを --ignorefile で渡す"
else
  fail "scan: --ignorefile が無い: $(tr '\n' ' ' < "$work/trivy-args")"
fi

# deploy が scan より後ろにあり、if で飛ばさない (scan が失敗したら、後ろの step は動かない)
step_ids=$(yq -r '.jobs.deploy.steps[].id' "$workflow" | grep -v '^null$' | tr '\n' ' ')
if [[ "$step_ids" == *"scan deploy "* ]] &&
  [ "$(step_field deploy if)" = "null" ]; then
  pass "deploy: scan の後ろにあり、if で飛ばさない"
else
  fail "deploy: scan より前にあるか、if が付いている"
fi

# ---- デプロイ (deploy) ----

cat > "$work/bin/gcloud" << FAKE
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$work/gcloud-args"
echo "\$CLOUDSDK_AUTH_ACCESS_TOKEN" > "$work/gcloud-token"
FAKE
chmod +x "$work/bin/gcloud"
deploy_env=(CLOUDSDK_AUTH_ACCESS_TOKEN="$token" IMAGE="$image" PROJECT=my-project REGION=asia-northeast1 SERVICE=api JOB=)

run_step deploy "${deploy_env[@]}" > /dev/null
if [ "$(tr '\n' ' ' < "$work/gcloud-args")" = "run deploy api --image $image --project my-project --region asia-northeast1 --quiet " ]; then
  pass "deploy: サービスは gcloud run deploy --image <digest>"
else
  fail "deploy: サービスの引数が違う: $(tr '\n' ' ' < "$work/gcloud-args")"
fi
if [ "$(cat "$work/gcloud-token")" = "$token" ]; then pass "deploy: アクセストークンを CLOUDSDK_AUTH_ACCESS_TOKEN で渡す"; else fail "deploy: トークンが渡っていない"; fi

run_step deploy "${deploy_env[@]}" SERVICE= JOB=migrate > /dev/null
if [ "$(tr '\n' ' ' < "$work/gcloud-args")" = "run jobs update migrate --image $image --project my-project --region asia-northeast1 --quiet " ]; then
  pass "deploy: Job は gcloud run jobs update --image <digest>"
else
  fail "deploy: Job の引数が違う: $(tr '\n' ' ' < "$work/gcloud-args")"
fi
if grep -q "$token" "$work/gcloud-args"; then fail "deploy: トークンを引数に渡した"; else pass "deploy: トークンを引数に渡さない"; fi
if [ "$(step_field deploy env.CLOUDSDK_AUTH_ACCESS_TOKEN)" = '${{ steps.auth.outputs.access_token }}' ]; then
  pass "deploy: トークンは認証の step の出力"
else
  fail "deploy: CLOUDSDK_AUTH_ACCESS_TOKEN が認証の出力でない"
fi

# ---- 結果 (summary) ----

run_step summary IMAGE="$image" ENVIRONMENT=production TARGET=api KIND=サービス SCAN=success DEPLOY=success > /dev/null
if grep -qF "$image" "$work/summary" && grep -q 'success' "$work/summary"; then pass "summary: step summary にイメージと結果を書く"; else fail "summary: step summary が空か足りない"; fi

# ---- ジョブの設定 ----

if [ "$(yq -r '.jobs.deploy.environment' "$workflow")" = '${{ inputs.environment }}' ]; then
  pass "job: environment は inputs.environment"
else
  fail "job: environment が inputs.environment でない"
fi
if [ "$(yq -r '.permissions | length' "$workflow")" = "0" ] &&
  [ "$(yq -r '.jobs.deploy.permissions | keys | sort | join(",")' "$workflow")" = "contents,id-token" ] &&
  [ "$(yq -r '.jobs.deploy.permissions.contents' "$workflow")" = "read" ] &&
  [ "$(yq -r '.jobs.deploy.permissions["id-token"]' "$workflow")" = "write" ]; then
  pass "job: 権限は workflow が {}、ジョブが contents: read・id-token: write だけ"
else
  fail "job: 権限が違う"
fi
if [ "$(yq -r '.jobs.deploy.steps[] | select(.name == "Checkout") | .with["persist-credentials"]' "$workflow")" = "false" ]; then
  pass "checkout: persist-credentials は false"
else
  fail "checkout: persist-credentials が false でない"
fi
if [ "$(step_field auth with.create_credentials_file)" = "false" ] && [ "$(step_field auth with.token_format)" = "access_token" ]; then
  pass "auth: アクセストークンを出し、認証情報のファイルは置かない"
else
  fail "auth: token_format か create_credentials_file が違う"
fi
unpinned=$(yq -r '.jobs.deploy.steps[] | select(.uses != null) | .uses' "$workflow" | grep -Ev '@[0-9a-f]{40}$' || true)
if [ -z "$unpinned" ]; then pass "uses: action は SHA で固定している"; else fail "uses: SHA で固定していない action: $unpinned"; fi
if [ "$(yq -r '.on.workflow_call.inputs.ignore_file.default' "$workflow")" = ".trivyignore.yaml" ]; then
  pass "inputs: ignore_file の既定は .trivyignore.yaml"
else
  fail "inputs: ignore_file の既定が違う"
fi

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures 件失敗" >&2
  exit 1
fi
echo "すべて成功"
