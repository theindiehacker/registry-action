package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/hashicorp/hcl/v2"
	"github.com/hashicorp/hcl/v2/hclsyntax"
	"github.com/hashicorp/hcl/v2/hclwrite"
	"github.com/zclconf/go-cty/cty"
)

func isConfig(path string) bool {
	return strings.HasSuffix(path, ".tf") || strings.HasSuffix(path, ".tf.json") || strings.HasSuffix(path, ".tftest.hcl")
}

// rewriteModule は、1 つのモジュールの .tf を書き換え、ignore_changes から外した行を返す
func rewriteModule(m *module) ([]string, error) {
	entries, err := os.ReadDir(m.dst)
	if err != nil {
		return nil, err
	}
	var removed []string
	var problems []error
	for _, entry := range entries {
		path := filepath.Join(m.dst, entry.Name())
		if entry.IsDir() {
			continue
		}
		switch {
		case strings.HasSuffix(path, ".tf.json"):
			err = checkJSON(path, m.copied)
		case strings.HasSuffix(path, ".tf"):
			var r []string
			r, err = rewriteFile(path, m)
			removed = append(removed, r...)
		default:
			continue
		}
		if err != nil {
			problems = append(problems, fmt.Errorf("%s: %w", entry.Name(), err))
		}
	}
	return removed, errors.Join(problems...)
}

func checkJSON(path string, copied bool) error {
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var root map[string]any
	if err := json.Unmarshal(raw, &root); err != nil {
		return err
	}
	if _, ok := root["module"]; ok {
		return errors.New(".tf.json の module は書き換えられません。.tf に書いてください")
	}
	if copied && strings.Contains(string(raw), `"ignore_changes"`) {
		return errors.New(".tf.json の ignore_changes は書き換えられません。.tf に書いてください")
	}
	return nil
}

func rewriteFile(path string, m *module) ([]string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	parsed, diags := hclsyntax.ParseConfig(raw, filepath.Base(path), hcl.InitialPos)
	if diags.HasErrors() {
		return nil, diags
	}
	written, diags := hclwrite.ParseConfig(raw, filepath.Base(path), hcl.InitialPos)
	if diags.HasErrors() {
		return nil, diags
	}

	changed := false
	var removed []string
	var problems []error
	blocks := written.Body().Blocks()
	for i, block := range parsed.Body.(*hclsyntax.Body).Blocks {
		switch {
		case block.Type == "module" && len(block.Labels) == 1:
			changed = rewriteCall(block, blocks[i], m) || changed
		case block.Type == "resource" && len(block.Labels) == 2 && m.copied:
			r, err := removeIgnoredImage(raw, block, blocks[i])
			if err != nil {
				problems = append(problems, fmt.Errorf("%s: %w", strings.Join(block.Labels, "."), err))
			}
			removed = append(removed, r...)
		}
	}
	if len(problems) > 0 {
		return nil, errors.Join(problems...)
	}
	if !changed && len(removed) == 0 {
		return nil, nil
	}
	return removed, os.WriteFile(path, written.Bytes(), 0o644)
}

func rewriteCall(block *hclsyntax.Block, out *hclwrite.Block, m *module) bool {
	target, ok := m.calls[block.Labels[0]]
	if !ok {
		return false
	}
	changed := false
	source := filepath.ToSlash(mustRel(m.dst, target))
	if !isLocal(source) {
		source = "./" + source
	}
	if attr := block.Body.Attributes["source"]; attr != nil {
		old, ok := literal(attr.Expr)
		if !ok || !isLocal(old) || filepath.Join(m.dst, old) != target {
			out.Body().SetAttributeValue("source", cty.StringVal(source))
			changed = true
		}
	}
	return out.Body().RemoveAttribute("version") != nil || changed
}

// removeIgnoredImage は、resource の ignore_changes から、コンテナのイメージを外す
func removeIgnoredImage(raw []byte, block *hclsyntax.Block, out *hclwrite.Block) ([]string, error) {
	// VM のディスクのイメージは、変えると VM を作り直すため外さない
	if strings.HasPrefix(block.Labels[0], "google_compute_") {
		return nil, nil
	}
	var removed []string
	for i, inner := range block.Body.Blocks {
		if inner.Type != "lifecycle" {
			continue
		}
		attr := inner.Body.Attributes["ignore_changes"]
		if attr == nil {
			continue
		}
		list, ok := attr.Expr.(*hclsyntax.TupleConsExpr)
		if !ok {
			if hasImage(block.Body) {
				return nil, errors.New("ignore_changes = all のままだと、クライアントが版を上げてもイメージが変わりません。無視する項目を 1 つずつ書いてください")
			}
			continue
		}
		var kept []hclwrite.Tokens
		for _, item := range list.Exprs {
			text := string(item.Range().SliceBytes(raw))
			drop, err := isImage(block.Body, item)
			if err != nil {
				return nil, fmt.Errorf("ignore_changes の %s: %w", text, err)
			}
			if drop {
				removed = append(removed, strings.Join(block.Labels, ".")+" の "+text)
				continue
			}
			kept = append(kept, hclwrite.Tokens{{Type: hclsyntax.TokenIdent, Bytes: []byte(text)}})
		}
		if len(kept) == len(list.Exprs) {
			continue
		}
		lifecycle := out.Body().Blocks()[i]
		if len(kept) > 0 {
			lifecycle.Body().SetAttributeRaw("ignore_changes", hclwrite.TokensForTuple(kept))
			continue
		}
		lifecycle.Body().RemoveAttribute("ignore_changes")
		if len(inner.Body.Attributes) == 1 && len(inner.Body.Blocks) == 0 {
			out.Body().RemoveBlock(lifecycle)
		}
	}
	return removed, nil
}

func isImageName(name string) bool { return name == "image" || name == "image_uri" }

// isImage は、ignore_changes の 1 つの項目が、コンテナのイメージを指すかを答える
func isImage(resource *hclsyntax.Body, item hclsyntax.Expression) (bool, error) {
	traversal, diags := hcl.RelTraversalForExpr(item)
	if diags.HasErrors() {
		text, ok := literal(item)
		if !ok {
			return false, errors.New("読めない書き方です")
		}
		// 古い書き方の "template[0].image" も、Terraform は読む
		traversal, diags = hclsyntax.ParseTraversalAbs([]byte(text), "", hcl.InitialPos)
		if diags.HasErrors() {
			return false, diags
		}
	}
	last := ""
	for _, step := range traversal {
		switch step := step.(type) {
		case hcl.TraverseRoot:
			last = step.Name
		case hcl.TraverseAttr:
			last = step.Name
		}
	}

	values, bodies := resolve([]*hclsyntax.Body{resource}, traversal)
	named := isImageName(last)
	if !named {
		if slices.ContainsFunc(bodies, hasImage) || slices.ContainsFunc(values, containsImage) {
			return false, errors.New("イメージのほかの項目も一緒に無視しています。無視する項目を 1 つずつ書いてください")
		}
		if !slices.ContainsFunc(values, refersImage) {
			return false, nil
		}
	}
	variable := func(value hclsyntax.Expression) bool { return len(value.Variables()) > 0 }
	if len(values) > 0 && !slices.ContainsFunc(values, variable) {
		return false, errors.New("イメージが直書きです。外すと、apply のたびにこのイメージへ戻ります。イメージを入力の変数で受け取ってください")
	}
	return true, nil
}

// resolve は、項目の指す属性の値か、ブロックの中身を返す。
// dynamic より後ろは何番目かが決まらないため、同じ名前のブロックをすべて返す
func resolve(bodies []*hclsyntax.Body, traversal hcl.Traversal) ([]hclsyntax.Expression, []*hclsyntax.Body) {
	for i, step := range traversal {
		var name string
		switch step := step.(type) {
		case hcl.TraverseRoot:
			name = step.Name
		case hcl.TraverseAttr:
			name = step.Name
		default:
			continue
		}
		var values []hclsyntax.Expression
		var next []*hclsyntax.Body
		for _, body := range bodies {
			if attr := body.Attributes[name]; attr != nil {
				values = append(values, attr.Expr)
			}
			found, fixed := nested(body, name)
			if i+1 < len(traversal) {
				if index, ok := traversal[i+1].(hcl.TraverseIndex); ok && index.Key.Type() == cty.Number {
					if n, _ := index.Key.AsBigFloat().Int64(); n >= 0 && int(n) < fixed {
						found = found[n : n+1]
					}
				}
			}
			next = append(next, found...)
		}
		if len(values) > 0 {
			return values, nil
		}
		bodies = next
	}
	return nil, bodies
}

// nested は、同じ名前のブロックを順に返す。fixed は、何番目かが決まるもの (dynamic より前) の数
func nested(body *hclsyntax.Body, name string) (found []*hclsyntax.Body, fixed int) {
	dynamic := false
	for _, block := range body.Blocks {
		if block.Type == name {
			found = append(found, block.Body)
			if !dynamic {
				fixed++
			}
		}
		if block.Type != "dynamic" || len(block.Labels) != 1 || block.Labels[0] != name {
			continue
		}
		dynamic = true
		for _, content := range block.Body.Blocks {
			if content.Type == "content" {
				found = append(found, content.Body)
			}
		}
	}
	return found, fixed
}

func hasImage(body *hclsyntax.Body) bool {
	for name, attr := range body.Attributes {
		if isImageName(name) || refersImage(attr.Expr) || containsImage(attr.Expr) {
			return true
		}
	}
	return slices.ContainsFunc(body.Blocks, func(b *hclsyntax.Block) bool { return hasImage(b.Body) })
}

// refersImage は、var.container.image のように、イメージを指す参照があるかを答える
func refersImage(expr hclsyntax.Expression) bool {
	switch expr.(type) {
	case *hclsyntax.ObjectConsExpr, *hclsyntax.TupleConsExpr:
		return false
	}
	return slices.ContainsFunc(expr.Variables(), func(t hcl.Traversal) bool {
		attr, ok := t[len(t)-1].(hcl.TraverseAttr)
		return ok && isImageName(attr.Name)
	})
}

// containsImage は、値がイメージとほかの項目をまとめたもの (container_definitions など) かを答える
func containsImage(expr hclsyntax.Expression) bool {
	found := false
	hclsyntax.VisitAll(expr, func(node hclsyntax.Node) hcl.Diagnostics {
		if object, ok := node.(*hclsyntax.ObjectConsExpr); ok {
			for _, item := range object.Items {
				if key, ok := literal(item.KeyExpr); ok && isImageName(key) {
					found = true
				}
			}
		}
		return nil
	})
	return found
}

func literal(expr hcl.Expression) (string, bool) {
	value, diags := expr.Value(nil)
	if diags.HasErrors() || !value.IsKnown() || value.IsNull() || value.Type() != cty.String {
		return "", false
	}
	return value.AsString(), true
}

// remainingSources は、残っていてはいけない source を返す。called なら、ローカルのもののほかはすべて。
// 呼ばれていない .tf は、archive_file で固めるデータなどのことがあるため、公開のものは許す
func remainingSources(path, host string, called bool) []string {
	raw, err := os.ReadFile(path)
	if err != nil {
		return []string{err.Error()}
	}
	mentioned := strings.Contains(strings.ToLower(string(raw)), host)
	if strings.HasSuffix(path, ".json") {
		// 呼ばれているモジュールの .tf.json に module が無いことは、checkJSON が確かめている
		if !called && mentioned {
			return []string{"registry の source が残っていないかを確かめられません (.tf.json)"}
		}
		return nil
	}
	file, diags := hclsyntax.ParseConfig(raw, filepath.Base(path), hcl.InitialPos)
	if diags.HasErrors() {
		if called || mentioned {
			return []string{diags.Error()}
		}
		return nil
	}

	var problems []string
	blocks := file.Body.(*hclsyntax.Body).Blocks
	for _, block := range blocks {
		if block.Type == "run" {
			blocks = append(blocks, block.Body.Blocks...)
		}
	}
	for _, block := range blocks {
		if block.Type != "module" {
			continue
		}
		attr := block.Body.Attributes["source"]
		if attr == nil {
			continue
		}
		source, ok := literal(attr.Expr)
		line := attr.SrcRange.Start.Line
		switch {
		case !ok:
			problems = append(problems, fmt.Sprintf("%d 行目: source が文字列でないため、確かめられません", line))
		case isLocal(source):
		case called || isPrivateRegistry(source, host):
			problems = append(problems, fmt.Sprintf("%d 行目: registry の source が残っています: %s", line, source))
		}
	}
	return problems
}

func isPrivateRegistry(source, host string) bool {
	source = strings.ToLower(source)
	if strings.Contains(source, host) {
		return true
	}
	// <ホスト>/<namespace>/<name>/<system>
	parts := strings.Split(withoutSubdir(source), "/")
	if len(parts) != 4 || strings.Contains(source, "::") || strings.Contains(source, "://") {
		return false
	}
	return strings.Contains(parts[0], ".") && !slices.Contains([]string{"registry.terraform.io", "github.com", "bitbucket.org"}, parts[0])
}
