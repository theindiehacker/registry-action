// bundle は、terraform get で取ったモジュールを vendor/ に写し、source を相対パスに書き換える。
// 使い方 (upload.yml が呼ぶ): bundle -workspace <checkout> -module <モジュールのディレクトリ> -data <TF_DATA_DIR> -host <registry のホスト>
package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

const vendorDir = "vendor"

type config struct {
	workspace, module, data, host string
}

func main() {
	var c config
	flag.StringVar(&c.workspace, "workspace", "", "checkout のディレクトリ")
	flag.StringVar(&c.module, "module", "", "モジュールのディレクトリ")
	flag.StringVar(&c.data, "data", "", "terraform get の TF_DATA_DIR")
	flag.StringVar(&c.host, "host", "", "registry のホスト名")
	flag.Parse()
	if err := run(c, os.Stdout); err != nil {
		for line := range strings.SplitSeq(err.Error(), "\n") {
			fmt.Printf("::error::%s\n", line)
		}
		os.Exit(1)
	}
}

// call は、modules.json に載る 1 つの呼び出し
type call struct {
	Key     string
	Source  string
	Version string
	Dir     string
}

// pkg は、まとめて写すディレクトリ。src の外を指す source は、この中には無い
type pkg struct {
	src, dst string
}

type module struct {
	src, dst string
	copied   bool
	pkg      *pkg
	// calls は、呼び出しの名前から、呼び先のディレクトリ (写したあと)
	calls map[string]string
}

type bundler struct {
	config
	packages map[string]*pkg    // 写すもの。キーは dst
	modules  map[string]*module // 呼ばれているモジュール。キーは dst
}

func run(c config, out io.Writer) error {
	for _, p := range []*string{&c.workspace, &c.module, &c.data} {
		abs, err := filepath.Abs(*p)
		if err != nil {
			return err
		}
		if *p, err = filepath.EvalSymlinks(abs); err != nil {
			return err
		}
	}
	if !within(c.workspace, c.module) {
		return fmt.Errorf("%s は、リポジトリの外を指しています", c.module)
	}
	if _, err := os.Lstat(filepath.Join(c.module, vendorDir)); !errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("%s/ が既にあります。bundle: true のときは、この名前を使えません", vendorDir)
	}

	b := &bundler{config: c, packages: map[string]*pkg{}, modules: map[string]*module{}}
	if err := b.load(); err != nil {
		return err
	}
	unused := b.unusedDirs()
	for _, dst := range sortedKeys(b.packages) {
		p := b.packages[dst]
		if err := b.copyTree(p.src, p.dst, unused); err != nil {
			return err
		}
		fmt.Fprintf(out, "写した: %s\n", b.rel(p.dst))
	}

	var problems []error
	for _, dst := range sortedKeys(b.modules) {
		removed, err := rewriteModule(b.modules[dst])
		if err != nil {
			problems = append(problems, fmt.Errorf("%s: %w", b.rel(dst), err))
		}
		for _, r := range removed {
			fmt.Fprintf(out, "ignore_changes から外した: %s: %s\n", b.rel(dst), r)
		}
	}
	if len(problems) > 0 {
		return errors.Join(problems...)
	}
	return b.checkRemaining()
}

func (b *bundler) load() error {
	raw, err := os.ReadFile(filepath.Join(b.data, "modules", "modules.json"))
	if err != nil {
		return err
	}
	var manifest struct{ Modules []call }
	if err := json.Unmarshal(raw, &manifest); err != nil {
		return fmt.Errorf("modules.json を読めません: %w", err)
	}
	// 呼ぶ側を先に見る
	slices.SortFunc(manifest.Modules, func(x, y call) int {
		if d := depth(x.Key) - depth(y.Key); d != 0 {
			return d
		}
		return strings.Compare(x.Key, y.Key)
	})
	byKey := map[string]*module{}
	for _, c := range manifest.Modules {
		if c.Key == "" {
			byKey[""] = b.module(b.config.module, b.config.module, nil)
			continue
		}
		parentKey, name := "", c.Key
		if i := strings.LastIndex(c.Key, "."); i >= 0 {
			parentKey, name = c.Key[:i], c.Key[i+1:]
		}
		parent, ok := byKey[parentKey]
		if !ok {
			return fmt.Errorf("modules.json に %s の呼び出し元がありません", c.Key)
		}
		m, err := b.place(parent, c)
		if err != nil {
			return fmt.Errorf("module.%s: %w", c.Key, err)
		}
		byKey[c.Key] = m
		if old, ok := parent.calls[name]; ok && old != m.dst {
			return fmt.Errorf("module.%s: 同じ呼び出しが、違うモジュールを指しています", c.Key)
		}
		parent.calls[name] = m.dst
	}
	if byKey[""] == nil {
		return errors.New("modules.json にルートのモジュールがありません")
	}
	return nil
}

// place は、呼び先を写す場所を決める
func (b *bundler) place(parent *module, c call) (*module, error) {
	dir := c.Dir
	if !filepath.IsAbs(dir) {
		dir = filepath.Join(b.config.module, dir)
	}
	dir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return nil, err
	}

	if isLocal(c.Source) {
		if parent.pkg != nil && within(parent.pkg.src, dir) {
			return b.module(dir, rebase(parent.pkg, dir), parent.pkg), nil
		}
		if within(b.data, parent.src) {
			return nil, fmt.Errorf("source (%s) が、取ったモジュールの外を指しています", c.Source)
		}
		if within(b.config.module, dir) {
			return b.module(dir, dir, nil), nil
		}
		if !within(b.workspace, dir) {
			return nil, fmt.Errorf("source (%s) が、リポジトリの外を指しています", c.Source)
		}
		// 写したものどうしの相対パスが変わらないよう、リポジトリの中と同じ並びにする
		p := b.pkg(dir, filepath.Join("local", mustRel(b.workspace, dir)))
		return b.module(dir, p.dst, p), nil
	}

	root := filepath.Join(b.data, "modules", c.Key)
	if !within(root, dir) {
		return nil, fmt.Errorf("取ったモジュールの場所が違います: %s", dir)
	}
	p := b.pkg(root, packagePath(c.Source, c.Version))
	return b.module(dir, rebase(&pkg{src: root, dst: p.dst}, dir), &pkg{src: root, dst: p.dst}), nil
}

func (b *bundler) pkg(src, name string) *pkg {
	dst := filepath.Join(b.config.module, vendorDir, name)
	if b.packages[dst] == nil {
		b.packages[dst] = &pkg{src: src, dst: dst}
	}
	return b.packages[dst]
}

func (b *bundler) module(src, dst string, p *pkg) *module {
	m := b.modules[dst]
	if m == nil {
		m = &module{src: src, dst: dst, copied: src != dst, calls: map[string]string{}}
		b.modules[dst] = m
	}
	// 同じモジュールを 2 回呼ぶと、terraform は呼び出しごとに別の場所へ取るため、src と pkg は呼び出しごとに持つ
	return &module{src: src, dst: dst, copied: m.copied, pkg: p, calls: m.calls}
}

var unsafeName = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

// packagePath は、同じモジュールの違う版が重ならない、vendor/ の中の場所
func packagePath(source, version string) string {
	source = withoutSubdir(source)
	if version != "" {
		return filepath.Join(filepath.FromSlash(source), version)
	}
	base, _, _ := strings.Cut(source, "?")
	name := strings.TrimSuffix(unsafeName.ReplaceAllString(path.Base(base), "-"), ".git")
	return filepath.Join("remote", fmt.Sprintf("%s-%x", name, sha256.Sum256([]byte(source)))[:len(name)+1+8])
}

// withoutSubdir は、source から、サブディレクトリの指定 (//modules/database) を外す。?ref= は残す
func withoutSubdir(source string) string {
	start := 0
	if i := strings.Index(source, "://"); i >= 0 {
		start = i + len("://")
	}
	base, query, hasQuery := strings.Cut(source[start:], "?")
	base, _, _ = strings.Cut(base, "//")
	if hasQuery {
		base += "?" + query
	}
	return source[:start] + base
}

func (b *bundler) copyTree(src, dst string, unused map[string]bool) error {
	return filepath.WalkDir(src, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		target := filepath.Join(dst, mustRel(src, path))
		if d.IsDir() && (d.Name() == ".git" || d.Name() == ".terraform" || unused[target] || path == filepath.Join(b.config.module, vendorDir)) {
			return filepath.SkipDir
		}
		switch {
		case d.IsDir():
			return os.MkdirAll(target, 0o755)
		case d.Name() == ".git":
			return nil
		case !d.Type().IsRegular():
			// たどると、checkout の外のファイルが入りうる
			return fmt.Errorf("写すモジュールの中に、シンボリックリンクなど、ふつうのファイルでないものがあります: %s", b.rel(target))
		}
		content, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		return os.WriteFile(target, content, 0o644)
	})
}

// unusedDirs は、写さないディレクトリ (examples と tests) を返す。公開のモジュールには、tests を test と書くものが多い。
// archive_file などで使うデータを落とさないよう、パッケージと、呼ばれているモジュールの直下だけを見る
func (b *bundler) unusedDirs() map[string]bool {
	dirs := sortedKeys(b.packages)
	for dst, m := range b.modules {
		if m.copied {
			dirs = append(dirs, dst)
		}
	}
	unused := map[string]bool{}
	for _, dir := range dirs {
		for _, name := range []string{"examples", "tests", "test"} {
			target := filepath.Join(dir, name)
			used := func(dst string) bool { return within(target, dst) }
			if !slices.ContainsFunc(sortedKeys(b.modules), used) && !slices.ContainsFunc(sortedKeys(b.packages), used) {
				unused[target] = true
			}
		}
	}
	return unused
}

// checkRemaining は、クライアントが取れない source が残っていないかを確かめる
func (b *bundler) checkRemaining() error {
	var problems []error
	err := filepath.WalkDir(b.config.module, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if d.Name() == ".git" || d.Name() == ".terraform" || path == filepath.Join(b.config.module, "examples") {
				return filepath.SkipDir
			}
			return nil
		}
		if !isConfig(path) || !d.Type().IsRegular() {
			return nil
		}
		_, called := b.modules[filepath.Dir(path)]
		for _, problem := range remainingSources(path, b.host, called && !strings.HasSuffix(path, ".tftest.hcl")) {
			problems = append(problems, fmt.Errorf("%s: %s", b.rel(path), problem))
		}
		return nil
	})
	return errors.Join(append(problems, err)...)
}

func (b *bundler) rel(path string) string { return mustRel(b.config.module, path) }

func isLocal(source string) bool {
	return strings.HasPrefix(source, "./") || strings.HasPrefix(source, "../") || source == "." || source == ".."
}

func depth(key string) int {
	if key == "" {
		return 0
	}
	return strings.Count(key, ".") + 1
}

func within(root, path string) bool {
	rel, err := filepath.Rel(root, path)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, "../")
}

func rebase(p *pkg, path string) string { return filepath.Join(p.dst, mustRel(p.src, path)) }

func mustRel(base, path string) string {
	rel, err := filepath.Rel(base, path)
	if err != nil {
		panic(err)
	}
	return rel
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	return keys
}
