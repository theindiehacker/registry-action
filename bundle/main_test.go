package main

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const host = "registry.example.io"

type fixture struct {
	t      *testing.T
	config config
}

// newFixture は、files (リポジトリの根から) と、fetched (TF_DATA_DIR の modules から) を置く
func newFixture(t *testing.T, files, fetched map[string]string, calls ...call) *fixture {
	t.Helper()
	root := t.TempDir()
	c := config{workspace: filepath.Join(root, "repo"), module: filepath.Join(root, "repo/app"), data: filepath.Join(root, "data"), host: host}
	for dir, contents := range map[string]map[string]string{c.workspace: files, filepath.Join(c.data, "modules"): fetched} {
		for name, content := range contents {
			writeFile(t, filepath.Join(dir, name), content)
		}
	}
	for i := range calls {
		if !isLocal(calls[i].Source) {
			calls[i].Dir = filepath.Join(c.data, "modules", calls[i].Dir)
		}
	}
	manifest, err := json.Marshal(map[string]any{"Modules": append([]call{{Dir: "."}}, calls...)})
	if err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(c.data, "modules/modules.json"), string(manifest))
	return &fixture{t: t, config: c}
}

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func (f *fixture) run() {
	f.t.Helper()
	if err := run(f.config, io.Discard); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) fails(want string) {
	f.t.Helper()
	err := run(f.config, io.Discard)
	if err == nil || !strings.Contains(err.Error(), want) {
		f.t.Fatalf("%q で失敗するはずが: %v", want, err)
	}
}

func (f *fixture) equal(name, want string) {
	f.t.Helper()
	got, err := os.ReadFile(filepath.Join(f.config.module, name))
	if err != nil {
		f.t.Fatal(err)
	}
	if string(got) != want {
		f.t.Errorf("%s\n--- got\n%s\n--- want\n%s", name, got, want)
	}
}

func (f *fixture) exists(name string, want bool) {
	f.t.Helper()
	if _, err := os.Stat(filepath.Join(f.config.module, name)); (err == nil) != want {
		f.t.Errorf("%s があるか: %v (期待は %v)", name, err == nil, want)
	}
}

func TestRewriteCalls(t *testing.T) {
	f := newFixture(t,
		map[string]string{
			"app/main.tf": `# アプリ
module "api" {
  count   = 2
  source  = "registry.example.io/modules/api/google" # API
  version = "~> 2.0"

  name = "a"
}

module "old" {
  for_each = toset(["x"])
  source   = "registry.example.io/modules/api/google"
  version  = "1.0.0"
}

module "db" {
  source  = "registry.example.io/modules/postgres/google//modules/database"
  version = "3.0.0"
}

module "child" {
  source = "./child"
}
`,
			"app/child/main.tf": `module "db" {
  source  = "registry.example.io/modules/postgres/google"
  version = "3.0.0"
}
`,
			"app/examples/basic/main.tf": `module "app" { source = "registry.example.io/acme/app/google" }`,
		},
		map[string]string{
			"api/main.tf":                      "module \"vpc\" {\n  source  = \"terraform-google-modules/network/google\"\n  version = \"~> 9.0\"\n}\n",
			"api/examples/basic/main.tf":       "x",
			"api/tests/a.tftest.hcl":           "x",
			"api.vpc/main.tf":                  "",
			"old/main.tf":                      "",
			"db/main.tf":                       "",
			"db/modules/database/main.tf":      "module \"shared\" {\n  source = \"../shared\"\n}\n",
			"db/modules/database/tests/a.tf":   "x",
			"db/modules/shared/main.tf":        "",
			"db/modules/shared/data/tests/a":   "x",
			"child.db/main.tf":                 "",
			"child.db/modules/database/x.tf":   "",
			"child.db/modules/shared/main.tf":  "",
			"child.db/modules/shared/.git/abc": "x",
		},
		call{Key: "api", Source: "registry.example.io/modules/api/google", Version: "2.1.0", Dir: "api"},
		call{Key: "api.vpc", Source: "registry.terraform.io/terraform-google-modules/network/google", Version: "9.3.0", Dir: "api.vpc"},
		call{Key: "old", Source: "registry.example.io/modules/api/google", Version: "1.0.0", Dir: "old"},
		call{Key: "db", Source: "registry.example.io/modules/postgres/google//modules/database", Version: "3.0.0", Dir: "db/modules/database"},
		call{Key: "db.shared", Source: "../shared", Dir: ""},
		call{Key: "child", Source: "./child", Dir: "child"},
		call{Key: "child.db", Source: "registry.example.io/modules/postgres/google", Version: "3.0.0", Dir: "child.db"},
	)
	fixManifest(t, f, "db.shared", filepath.Join(f.config.data, "modules/db/modules/shared"))
	f.run()

	f.equal("main.tf", `# アプリ
module "api" {
  count  = 2
  source = "./vendor/registry.example.io/modules/api/google/2.1.0" # API

  name = "a"
}

module "old" {
  for_each = toset(["x"])
  source   = "./vendor/registry.example.io/modules/api/google/1.0.0"
}

module "db" {
  source = "./vendor/registry.example.io/modules/postgres/google/3.0.0/modules/database"
}

module "child" {
  source = "./child"
}
`)
	f.equal("child/main.tf", "module \"db\" {\n  source = \"../vendor/registry.example.io/modules/postgres/google/3.0.0\"\n}\n")
	f.equal("vendor/registry.example.io/modules/api/google/2.1.0/main.tf",
		"module \"vpc\" {\n  source = \"../../../../../registry.terraform.io/terraform-google-modules/network/google/9.3.0\"\n}\n")
	f.equal("vendor/registry.example.io/modules/postgres/google/3.0.0/modules/database/main.tf", "module \"shared\" {\n  source = \"../shared\"\n}\n")
	f.exists("examples/basic/main.tf", true)
	f.exists("vendor/registry.example.io/modules/api/google/2.1.0/examples", false)
	f.exists("vendor/registry.example.io/modules/api/google/2.1.0/tests", false)
	f.exists("vendor/registry.example.io/modules/postgres/google/3.0.0/modules/database/tests", false)
	f.exists("vendor/registry.example.io/modules/postgres/google/3.0.0/modules/shared/data/tests/a", true)
}

// fixManifest は、modules.json の Dir を絶対パスにする
func fixManifest(t *testing.T, f *fixture, key, dir string) {
	t.Helper()
	path := filepath.Join(f.config.data, "modules/modules.json")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var manifest struct{ Modules []call }
	if err := json.Unmarshal(raw, &manifest); err != nil {
		t.Fatal(err)
	}
	for i := range manifest.Modules {
		if manifest.Modules[i].Key == key {
			manifest.Modules[i].Dir = dir
		}
	}
	raw, _ = json.Marshal(manifest)
	writeFile(t, path, string(raw))
}

func TestLocalOutside(t *testing.T) {
	f := newFixture(t, map[string]string{
		"app/main.tf":           "module \"a\" {\n  source = \"../modules/a\"\n}\n",
		"app/inner/main.tf":     "",
		"modules/a/main.tf":     "module \"b\" {\n  source = \"../b\"\n}\nmodule \"c\" {\n  source = \"./c\"\n}\nmodule \"inner\" {\n  source = \"../../app/inner\"\n}\n",
		"modules/a/c/main.tf":   "",
		"modules/a/tests/x.tf":  "x",
		"modules/b/main.tf":     "",
		"modules/unused/x.tf":   "",
		"modules/b/README.md":   "b",
		"modules/a/.git/config": "x",
	}, nil,
		call{Key: "a", Source: "../modules/a", Dir: "../modules/a"},
		call{Key: "a.b", Source: "../b", Dir: "../modules/b"},
		call{Key: "a.c", Source: "./c", Dir: "../modules/a/c"},
		call{Key: "a.inner", Source: "../../app/inner", Dir: "inner"},
	)
	f.run()
	f.equal("main.tf", "module \"a\" {\n  source = \"./vendor/local/modules/a\"\n}\n")
	f.equal("vendor/local/modules/a/main.tf", "module \"b\" {\n  source = \"../b\"\n}\nmodule \"c\" {\n  source = \"./c\"\n}\nmodule \"inner\" {\n  source = \"../../../../inner\"\n}\n")
	f.equal("vendor/local/modules/b/README.md", "b")
	f.exists("vendor/local/modules/a/tests", false)
	f.exists("vendor/local/modules/a/.git", false)
	f.exists("vendor/local/modules/unused", false)
}

func TestIgnoreChanges(t *testing.T) {
	outer := func(body string) string {
		return "resource \"google_cloud_run_v2_service\" \"x\" {\n  template {\n    containers {\n      image = var.container.image\n    }\n  }\n\n" + body + "}\n"
	}
	ssm := func(ignore string) string {
		return "resource \"aws_ssm_parameter\" \"image\" {\n  insecure_value = var.container.image\n" + ignore + "}\n"
	}
	cases := []struct{ name, in, want, err string }{
		{name: "ほかの項目は残す",
			in:   outer("  lifecycle {\n    ignore_changes = [\n      # 自動\n      client,\n      template[0].containers[0].image,\n      annotations[\"a\"],\n    ]\n    precondition {\n      condition     = true\n      error_message = \"x\"\n    }\n  }\n"),
			want: outer("  lifecycle {\n    ignore_changes = [client, annotations[\"a\"]]\n    precondition {\n      condition     = true\n      error_message = \"x\"\n    }\n  }\n")},
		{name: "空になったら属性を消す",
			in:   outer("  lifecycle {\n    prevent_destroy = true\n    ignore_changes  = [template[0].containers[0].image]\n  }\n"),
			want: outer("  lifecycle {\n    prevent_destroy = true\n  }\n")},
		{name: "lifecycle も空なら消し、値の式でイメージを見分ける",
			in: ssm("\n  lifecycle {\n    ignore_changes = [insecure_value] # CI\n  }\n"), want: ssm("\n")},
		{name: "イメージが無ければ変えない",
			in:   "resource \"aws_ecs_service\" \"x\" {\n  lifecycle {\n    ignore_changes = [desired_count, tags]\n  }\n}\n",
			want: "resource \"aws_ecs_service\" \"x\" {\n  lifecycle {\n    ignore_changes = [desired_count, tags]\n  }\n}\n"},
		{name: "イメージを中に持つだけの tags は変えない",
			in:   "resource \"a_b\" \"x\" {\n  tags = { version = var.image }\n  lifecycle {\n    ignore_changes = [tags]\n  }\n}\n",
			want: "resource \"a_b\" \"x\" {\n  tags = { version = var.image }\n  lifecycle {\n    ignore_changes = [tags]\n  }\n}\n"},
		{name: "VM のディスクのイメージは変えない",
			in:   "resource \"google_compute_instance\" \"x\" {\n  lifecycle {\n    ignore_changes = [boot_disk[0].initialize_params[0].image]\n  }\n}\n",
			want: "resource \"google_compute_instance\" \"x\" {\n  lifecycle {\n    ignore_changes = [boot_disk[0].initialize_params[0].image]\n  }\n}\n"},
		{name: "直書きは断る",
			in: strings.Replace(outer("  lifecycle {\n    ignore_changes = [template[0].containers[0].image]\n  }\n"), "var.container.image", `"example/job"`, 1), err: "直書き"},
		{name: "サイドカーの直書きは見ない",
			in:   strings.Replace(outer("  lifecycle {\n    ignore_changes = [client, template[0].containers[0].image]\n  }\n"), "    }\n  }\n", "    }\n    containers {\n      image = \"proxy:1\"\n    }\n  }\n", 1),
			want: strings.Replace(outer("  lifecycle {\n    ignore_changes = [client]\n  }\n"), "    }\n  }\n", "    }\n    containers {\n      image = \"proxy:1\"\n    }\n  }\n", 1)},
		{name: "dynamic で足すサイドカーの直書きは見ない",
			in:   strings.Replace(outer("  lifecycle {\n    ignore_changes  = [template[0].containers[0].image]\n    prevent_destroy = true\n  }\n"), "    }\n  }\n", "    }\n    dynamic \"containers\" {\n      for_each = var.proxy\n      content {\n        image = \"proxy:1\"\n      }\n    }\n  }\n", 1),
			want: strings.Replace(outer("  lifecycle {\n    prevent_destroy = true\n  }\n"), "    }\n  }\n", "    }\n    dynamic \"containers\" {\n      for_each = var.proxy\n      content {\n        image = \"proxy:1\"\n      }\n    }\n  }\n", 1)},
		{name: "all は断る", in: outer("  lifecycle {\n    ignore_changes = all\n  }\n"), err: "all"},
		{name: "イメージを含むブロックごとの無視は断る", in: outer("  lifecycle {\n    ignore_changes = [template]\n  }\n"), err: "一緒に"},
		{name: "container_definitions は断る",
			in: "resource \"aws_ecs_task_definition\" \"x\" {\n  container_definitions = jsonencode([{ image = var.image }])\n  lifecycle {\n    ignore_changes = [container_definitions]\n  }\n}\n", err: "一緒に"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			// ルートのモジュールの ignore_changes は変えない
			f := newFixture(t,
				map[string]string{"app/main.tf": "module \"a\" {\n  source = \"../a\"\n}\n" + c.in, "a/main.tf": c.in}, nil,
				call{Key: "a", Source: "../a", Dir: "../a"})
			if c.err != "" {
				f.fails(c.err)
				return
			}
			f.run()
			f.equal("vendor/local/a/main.tf", c.want)
			f.equal("main.tf", "module \"a\" {\n  source = \"./vendor/local/a\"\n}\n"+c.in)
		})
	}
}

func TestRemainingSources(t *testing.T) {
	registry := "module \"x\" {\n  source = \"registry.example.io/modules/x/google\"\n}\n"
	fail := map[string]map[string]string{
		"呼ばれていないディレクトリ":          {"app/unused/main.tf": registry},
		"ルートの tests":             {"app/tests/x/main.tf": registry},
		"tftest の run":           {"app/tests/x.tftest.hcl": "run \"a\" {\n  module {\n    source = \"registry.example.io/modules/x/google\"\n  }\n}\n"},
		"ほかの private な registry": {"app/unused/main.tf": strings.Replace(registry, host, "app.terraform.io", 1)},
		"深いところの examples":        {"app/unused/examples/main.tf": registry},
		".tf.json":               {"app/unused/main.tf.json": `{"module":{"x":{"source":"registry.example.io/modules/x/google"}}}`},
	}
	for name, files := range fail {
		t.Run(name, func(t *testing.T) {
			files["app/main.tf"] = ""
			newFixture(t, files, nil).fails("registry の source")
		})
	}
	t.Run("公開の registry と、ルートの examples は通す", func(t *testing.T) {
		newFixture(t, map[string]string{
			"app/main.tf":            "# registry.example.io/modules/x/google\n",
			"app/blueprints/main.tf": "module \"x\" {\n  source = \"terraform-google-modules/network/google\"\n}\n",
			"app/examples/a/main.tf": registry,
		}, nil).run()
	})
}

func TestRefuse(t *testing.T) {
	t.Run("vendor が既にある", func(t *testing.T) {
		newFixture(t, map[string]string{"app/main.tf": "", "app/vendor/x": ""}, nil).fails("vendor/")
	})
	t.Run(".tf.json の module", func(t *testing.T) {
		newFixture(t, map[string]string{"app/main.tf.json": `{"module":{}}`}, nil).fails(".tf.json")
	})
	t.Run("リポジトリの外を指す source", func(t *testing.T) {
		f := newFixture(t, map[string]string{"app/main.tf": ""}, nil, call{Key: "a", Source: "../../out", Dir: "../../out"})
		writeFile(t, filepath.Join(filepath.Dir(f.config.workspace), "out/main.tf"), "")
		f.fails("リポジトリの外")
	})
	t.Run("シンボリックリンク", func(t *testing.T) {
		f := newFixture(t, map[string]string{"app/main.tf": "", "a/main.tf": ""}, nil, call{Key: "a", Source: "../a", Dir: "../a"})
		if err := os.Symlink("/etc/hostname", filepath.Join(f.config.workspace, "a/link")); err != nil {
			t.Fatal(err)
		}
		f.fails("シンボリックリンク")
	})
	t.Run("写さない test の中のシンボリックリンクは断らない", func(t *testing.T) {
		f := newFixture(t, map[string]string{"app/main.tf": "", "a/main.tf": "", "a/test/x": ""}, nil, call{Key: "a", Source: "../a", Dir: "../a"})
		if err := os.Symlink("x", filepath.Join(f.config.workspace, "a/test/link")); err != nil {
			t.Fatal(err)
		}
		f.run()
	})
}

func TestPackagePath(t *testing.T) {
	a := packagePath("git::https://github.com/o/r.git//modules/x?ref=v1", "")
	if b := packagePath("git::https://github.com/o/r.git?ref=v1", ""); a != b {
		t.Errorf("サブディレクトリの違いで分かれた: %s, %s", a, b)
	}
	if b := packagePath("git::https://github.com/o/r.git//modules/x?ref=v2", ""); a == b {
		t.Errorf("違う ref が同じ場所になった: %s", a)
	}
}
