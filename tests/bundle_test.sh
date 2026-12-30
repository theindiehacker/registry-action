#!/usr/bin/env bash
# upload.yml の bundle: true の step を抜き出し、偽の registry と本物の Terraform (docker) で動かして確かめる。
# 書き換えの細かい場合分けは bundle/main_test.go が、本物の registry のモジュールは test.yml の bundle-real が確かめる。
# 要るもの: go・docker・python3・jq・yq (jq の書き方が通るもの)・curl。使い方: bash tests/bundle_test.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
workflow="$root/.github/workflows/upload.yml"
work=$(mktemp -d)
port=${BUNDLE_TEST_PORT:-5101}
failures=0
server=""

cleanup() {
  if [ -n "$server" ]; then kill "$server" 2> /dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

image=$(yq -r '.jobs.upload.env.TERRAFORM_IMAGE' "$workflow")
real_docker=$(command -v docker)

run_step() {
  local id=$1
  shift
  : > "$work/output"
  yq -r ".jobs.upload.steps[] | select(.id == \"$id\") | .run" "$workflow" > "$work/$id.sh"
  env PATH="$work/bin:$PATH" GITHUB_OUTPUT="$work/output" RUNNER_TEMP="$work/tmp" TERRAFORM_IMAGE="$image" "$@" \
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

write() {
  mkdir -p "$(dirname "$1")"
  cat > "$1"
}

mkdir -p "$work/tmp" "$work/bin"
(cd "$root/bundle" && go build -o "$work/tmp/bundle" .)

# 偽の registry は http なので、terraform get のコンテナにだけ、registry の場所を CLI 設定で教える
write "$work/config/terraformrc" <<E2
host "registry.example.io" {
  services = { "modules.v1" = "http://127.0.0.1:$port/v1/modules/" }
}
E2
write "$work/bin/docker" <<E2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$work/docker.log"
if [[ " \$* " == *" get "* ]]; then
  shift
  exec "$real_docker" run --network host -v "$work/config:$work/config:ro" -e TF_CLI_CONFIG_FILE="$work/config/terraformrc" "\$@"
fi
exec "$real_docker" "\$@"
E2
chmod +x "$work/bin/docker"
chmod 755 "$work"

# ---- 偽の registry の中身 ($work/registry/<name>/<版>) ----

for version in 1.0.0 2.0.0; do
  write "$work/registry/api/$version/main.tf" <<'E2'
variable "container" {
  type = object({ image = string })
}

resource "terraform_data" "service" {
  input            = var.container.image
  triggers_replace = "x"

  lifecycle {
    ignore_changes = [triggers_replace, input]
  }
}

module "label" {
  source  = "registry.example.io/modules/label/google//modules/short"
  version = "~> 1.0"
}

output "version" {
  value = trimspace(file("${path.module}/VERSION"))
}
E2
  echo "$version" > "$work/registry/api/$version/VERSION"
  write "$work/registry/api/$version/examples/basic/main.tf" <<< 'module "api" { source = "registry.example.io/modules/api/google" }'
  write "$work/registry/api/$version/tests/a.tftest.hcl" <<< 'run "a" {}'
done
write "$work/registry/label/1.3.0/main.tf" <<< ''
write "$work/registry/label/1.3.0/modules/short/main.tf" <<< 'module "common" { source = "../common" }'
write "$work/registry/label/1.3.0/modules/common/main.tf" <<< 'output "label" { value = "x" }'

cat > "$work/server.py" <<'PY'
import http.server, io, json, pathlib, sys, urllib.parse, zipfile

root = pathlib.Path(sys.argv[2])
token = "header.payload.signature"

class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, status, body=b"", **headers):
        self.send_response(status)
        for key, value in headers.items():
            self.send_header(key.replace("_", "-"), value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        parts = url.path.strip("/").split("/")
        auth = self.headers.get("Authorization")
        if url.path == "/token":
            ok = auth == "bearer request-token" and urllib.parse.parse_qs(url.query)["audience"] == ["https://registry.example.io/v2"]
            return self.reply(200, json.dumps({"value": token}).encode()) if ok else self.reply(401)
        if parts[0] == "zip":
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w") as zf:
                for file in sorted((root / parts[1] / parts[2]).rglob("*")):
                    zf.write(file, file.relative_to(root / parts[1] / parts[2]))
            return self.reply(200, data.getvalue(), Content_Type="application/zip")
        if auth != f"Bearer {token}":
            return self.reply(401)
        name = parts[3]
        if parts[-1] == "versions":
            versions = [{"version": p.name} for p in (root / name).iterdir()]
            return self.reply(200, json.dumps({"modules": [{"versions": versions}]}).encode(), Content_Type="application/json")
        return self.reply(204, X_Terraform_Get=f"/zip/{name}/{parts[5]}?archive=zip")

    def log_message(self, *args):
        pass

http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY
python3 "$work/server.py" "$port" "$work/registry" &
server=$!
for _ in $(seq 1 30); do
  curl -s -o /dev/null "http://127.0.0.1:$port/token" && break
  sleep 0.2
done

# ---- 呼び出し元のリポジトリ ----

src="$work/src"
app="$src/infrastructure/app"
write "$app/main.tf" <<'E2'
module "api" {
  source  = "registry.example.io/modules/api/google"
  version = "2.0.0"
  count   = 2

  container = { image = var.image }
}

module "old" {
  source   = "registry.example.io/modules/api/google"
  version  = "~> 1.0"
  for_each = toset(["a"])

  container = { image = var.image }
}

module "shared" {
  source = "../shared"
}

variable "image" {
  type = string
}

output "versions" {
  value = [module.api[0].version, module.old["a"].version]
}
E2
write "$src/infrastructure/shared/main.tf" <<'E2'
module "label" {
  source  = "registry.example.io/modules/label/google//modules/short"
  version = "1.3.0"
}
E2
write "$app/examples/basic/main.tf" <<'E2'
module "app" {
  source  = "registry.example.io/acme/app/google"
  version = "1.0.0"
}
E2
write "$app/VERSION" <<< '0.0.0'

bundle_env=(HOST=registry.example.io GITHUB_WORKSPACE="$src"
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$port/token?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token)

copy_src() {
  rm -rf "$work/copy"
  cp -r "$src" "$work/copy"
}

# bundle・package・verify を、workflow と同じ順に動かす
run_all() {
  (cd "$work/copy" && run_step bundle "${bundle_env[@]}" GITHUB_WORKSPACE="$work/copy" MODULE_PATH="$1") &&
    (cd "$work/copy" && run_step package GITHUB_WORKSPACE="$work/copy" MODULE_PATH="$1" VERSION_FILE=VERSION VERSION=1.2.3) &&
    run_step verify HOST=registry.example.io ARCHIVE="$work/tmp/module.zip"
}

copy_src
if log=$(run_all infrastructure/app 2>&1); then
  pass "まとめた zip だけで、terraform init と validate が通る"
  out="$work/out"
  python3 -m zipfile -e "$work/tmp/module.zip" "$out"
  if [ -f "$out/examples/basic/main.tf" ] && [ "$(cat "$out/VERSION")" = "1.2.3" ] && [ -z "$(find "$out/vendor" -name examples -o -name tests)" ]; then
    pass "ルートの examples は残し、写したものの examples と tests は消す。version_file も効く"
  else
    fail "zip の中身が違う: $(cd "$out" && find . -type f)"
  fi
  if ! grep -rn 'registry.example.io/[^"]*"$' "$out" --include=main.tf | grep -v '/examples/' | grep -v '"\.' > /dev/null && ! grep -rq 'version *= *"' "$out/vendor" "$out/main.tf"; then
    pass "registry の source と version が残らない"
  else
    fail "registry の source か version が残っている"
  fi
  if [ "$(grep -rh ignore_changes "$out/vendor" | sort -u | xargs)" = "ignore_changes = [triggers_replace]" ]; then
    pass "写したモジュールの ignore_changes から、イメージの行だけを外す"
  else
    fail "ignore_changes が違う: $(grep -rh ignore_changes "$out/vendor")"
  fi
  # shellcheck disable=SC2016 # HCL の式
  versions=$(docker run --rm --user "$(id -u):$(id -g)" -v "$out:$out" -w "$out" -e HOME=/tmp --entrypoint sh "$image" -c \
    'terraform init -input=false > /dev/null && terraform apply -auto-approve -input=false -var image=a:1 > /dev/null &&
     terraform apply -auto-approve -input=false -var image=a:2 > /dev/null && terraform output -json versions && terraform state pull')
  if [ "$(jq -sc '.[0]' <<< "$versions")" = '["2.0.0","1.0.0"]' ]; then
    pass "同じモジュールの違う版が、別々に入る"
  else
    fail "版が違う: $versions"
  fi
  if [ "$(jq -sc '[.[1].resources[].instances[].attributes.input.value] | unique' <<< "$versions")" = '["a:2"]' ]; then
    pass "イメージを変えて apply すると、写したモジュールのイメージが変わる"
  else
    fail "イメージが変わらない: $versions"
  fi
else
  fail "まとめられない: $log"
fi
if grep -qF '::add-mask::header.payload.signature' <<< "$log" && ! grep -qE 'request-token|header\.payload' "$work/docker.log"; then
  pass "ID トークンをログで隠し、docker の引数に載せない"
else
  fail "ID トークンが漏れる"
fi

copy_src
write "$work/copy/infrastructure/app/unused/main.tf" <<< 'module "x" { source = "registry.example.io/modules/api/google" }'
if log=$(run_all infrastructure/app 2>&1); then
  fail "registry の source が残っているのに通った"
elif grep -q '::error::unused/main.tf.*registry の source が残っています' <<< "$log"; then
  pass "registry の source が残っていたら失敗する"
else
  fail "失敗の理由が違う: $log"
fi

copy_src
if log=$(cd "$work/copy" && run_step bundle "${bundle_env[@]}" GITHUB_WORKSPACE="$work/copy" MODULE_PATH=infrastructure/app ACTIONS_ID_TOKEN_REQUEST_TOKEN= 2>&1); then
  fail "ID トークンが無いのに通った"
elif grep -q 'id-token: write' <<< "$log"; then
  pass "ID トークンを取れなければ、id-token: write を案内して失敗する"
else
  fail "ID トークンを取れないときの案内が違う: $log"
fi

# zip だけでは動かないものは、verify で止まる
for bad in 'module "x" { source = "registry.example.io/modules/api/google" }' 'output "x" { value = var.missing }'; do
  rm -rf "$work/broken"
  write "$work/broken/main.tf" <<< "$bad"
  (cd "$work/broken" && python3 -m zipfile -c "$work/broken.zip" main.tf)
  if run_step verify HOST=registry.example.io ARCHIVE="$work/broken.zip" > /dev/null 2>&1; then
    fail "verify: 通らないはずの zip が通った: $bad"
  else
    pass "verify: 通らない zip は断る: $bad"
  fi
done

conditions=$(yq -r '[.jobs.upload.steps[] | select(.if != null) | .if] | unique | join(",")' "$workflow")
unconditional=$(yq -r '[.jobs.upload.steps[] | select(.if == null) | (.id // .name)] | join(",")' "$workflow")
if [ "$conditions" = "inputs.bundle" ] && [ "$unconditional" = "check,Checkout,package,upload,結果" ]; then
  pass "bundle: false なら、今までの step だけが動く"
else
  fail "bundle: false で動く step が違う: $conditions / $unconditional"
fi

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures 件失敗" >&2
  exit 1
fi
echo "すべて通った"
