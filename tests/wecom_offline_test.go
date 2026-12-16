package wecom_test

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"strings"
	"testing"
	"unicode"

	"github.com/yuchanns/moelua"
)

func luaToGo(s *moelua.State, v moelua.Value, nullMarker moelua.Value) (any, error) {
	if s.RawEqual(v, nullMarker) || v.IsNil() {
		return nil, nil
	}
	if v.IsBool() {
		return v.IsTrue(), nil
	}
	if v.IsInt() {
		return v.Int(), nil
	}
	if v.IsFloat() {
		return v.Float(), nil
	}
	if v.IsString() {
		str, _ := s.ToString(v)
		return str, nil
	}
	if tbl := s.TableOf(v); tbl != nil {
		mt := s.GetMetatable(v)
		isArray := mt != nil && mt.GetString("__is_array").IsTrue()
		n := tbl.Len()
		if !isArray && n > 0 {
			isArray = true
			count := int64(0)
			if err := tbl.ForEach(func(k, _ moelua.Value) error {
				if !k.IsInt() || k.Int() < 1 || k.Int() > n {
					isArray = false
				}
				count++
				return nil
			}); err != nil {
				return nil, err
			}
			if count != n {
				isArray = false
			}
		}
		if isArray {
			arr := make([]any, 0, n)
			for i := int64(1); i <= n; i++ {
				item, err := luaToGo(s, tbl.GetInt(i), nullMarker)
				if err != nil {
					return nil, err
				}
				arr = append(arr, item)
			}
			return arr, nil
		}
		obj := make(map[string]any)
		if err := tbl.ForEach(func(k, val moelua.Value) error {
			if !k.IsString() {
				return fmt.Errorf("json object key must be string, got %s", k.TypeName())
			}
			keyStr, _ := s.ToString(k)
			gv, err := luaToGo(s, val, nullMarker)
			if err != nil {
				return err
			}
			obj[keyStr] = gv
			return nil
		}); err != nil {
			return nil, err
		}
		return obj, nil
	}
	return nil, fmt.Errorf("unsupported lua type for json: %s", v.TypeName())
}

func goToLua(s *moelua.State, v any, nullMarker moelua.Value, arrayMT *moelua.Table) (moelua.Value, error) {
	switch x := v.(type) {
	case nil:
		return nullMarker, nil
	case bool:
		return moelua.Bool(x), nil
	case json.Number:
		if i, err := x.Int64(); err == nil {
			return moelua.Int(i), nil
		}
		f, err := x.Float64()
		if err != nil {
			return moelua.Nil(), err
		}
		return moelua.Float(f), nil
	case float64:
		if float64(int64(x)) == x {
			return moelua.Int(int64(x)), nil
		}
		return moelua.Float(x), nil
	case string:
		return s.TryString(x)
	case []any:
		tbl := s.NewTable(len(x), 0)
		if err := tbl.SetMetatable(arrayMT); err != nil {
			return moelua.Nil(), err
		}
		for i, item := range x {
			lv, err := goToLua(s, item, nullMarker, arrayMT)
			if err != nil {
				return moelua.Nil(), err
			}
			if err := tbl.SetInt(int64(i+1), lv); err != nil {
				return moelua.Nil(), err
			}
		}
		return tbl.Value(), nil
	case map[string]any:
		tbl := s.NewTable(0, len(x))
		for k, val := range x {
			lv, err := goToLua(s, val, nullMarker, arrayMT)
			if err != nil {
				return moelua.Nil(), err
			}
			if err := tbl.SetString(k, lv); err != nil {
				return moelua.Nil(), err
			}
		}
		return tbl.Value(), nil
	default:
		return moelua.Nil(), fmt.Errorf("unsupported go value %T", v)
	}
}

func argString(s *moelua.State, args []moelua.Value, idx int) (string, error) {
	if idx >= len(args) || !args[idx].IsString() {
		return "", fmt.Errorf("arg %d must be string", idx+1)
	}
	str, _ := s.ToString(args[idx])
	return str, nil
}

func TestOfflineLuaSuite(t *testing.T) {
	var out bytes.Buffer
	s := moelua.New(
		moelua.WithLibs(moelua.LibSafe|moelua.LibPackageSafe),
		moelua.WithFS(os.DirFS("..")),
		moelua.WithOutput(&out),
		moelua.WithErrorOutput(&out),
		moelua.WithPreload("test_host", func(s *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
			nullTbl := s.NewTable(0, 0)
			nullVal := nullTbl.Value()
			arrayMT := s.NewTable(0, 1)
			if err := arrayMT.SetString("__is_array", moelua.Bool(true)); err != nil {
				return nil, err
			}
			mod := s.NewTable(0, 16)
			if err := mod.SetString("json_null", nullVal); err != nil {
				return nil, err
			}
			if err := mod.SetString("array_mt", arrayMT.Value()); err != nil {
				return nil, err
			}
			setFn := func(name string, fn moelua.GoFunc1) error {
				return mod.SetString(name, s.NewFunc1(name, fn))
			}
			if err := setFn("json_encode", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				if len(args) < 1 {
					return moelua.Nil(), fmt.Errorf("json_encode requires 1 arg")
				}
				gv, err := luaToGo(s, args[0], nullVal)
				if err != nil {
					return moelua.Nil(), err
				}
				raw, err := json.Marshal(gv)
				if err != nil {
					return moelua.Nil(), err
				}
				return s.TryString(string(raw))
			}); err != nil {
				return nil, err
			}
			if err := setFn("json_decode", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				raw, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				dec := json.NewDecoder(strings.NewReader(raw))
				dec.UseNumber()
				var gv any
				if err := dec.Decode(&gv); err != nil {
					return moelua.Nil(), err
				}
				return goToLua(s, gv, nullVal, arrayMT)
			}); err != nil {
				return nil, err
			}
			if err := setFn("json_is_array", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				if len(args) < 1 {
					return moelua.Bool(false), nil
				}
				v := args[0]
				tbl := s.TableOf(v)
				if tbl == nil || s.RawEqual(v, nullVal) {
					return moelua.Bool(false), nil
				}
				mt := s.GetMetatable(v)
				if mt != nil && mt.GetString("__is_array").IsTrue() {
					return moelua.Bool(true), nil
				}
				n := tbl.Len()
				if n == 0 {
					return moelua.Bool(false), nil
				}
				count := int64(0)
				ok := true
				_ = tbl.ForEach(func(k, _ moelua.Value) error {
					if !k.IsInt() || k.Int() < 1 || k.Int() > n {
						ok = false
					}
					count++
					return nil
				})
				return moelua.Bool(ok && count == n), nil
			}); err != nil {
				return nil, err
			}
			if err := setFn("json_array", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				var tbl *moelua.Table
				if len(args) >= 1 && s.TableOf(args[0]) != nil {
					tbl = s.TableOf(args[0])
				} else {
					tbl = s.NewTable(0, 0)
				}
				if err := tbl.SetMetatable(arrayMT); err != nil {
					return moelua.Nil(), err
				}
				return tbl.Value(), nil
			}); err != nil {
				return nil, err
			}
			if err := setFn("url_quote", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				raw, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				return s.TryString(strings.ReplaceAll(url.QueryEscape(raw), "+", "%20"))
			}); err != nil {
				return nil, err
			}
			if err := setFn("url_unquote", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				raw, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				decoded, err := url.PathUnescape(raw)
				if err != nil {
					return moelua.Nil(), err
				}
				return s.TryString(decoded)
			}); err != nil {
				return nil, err
			}
			if err := setFn("query_encode", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				if len(args) < 1 || s.TableOf(args[0]) == nil {
					return moelua.Nil(), fmt.Errorf("query_encode requires table")
				}
				q := url.Values{}
				if err := s.TableOf(args[0]).ForEach(func(k, v moelua.Value) error {
					if k.IsString() && v.IsString() {
						ks, _ := s.ToString(k)
						vs, _ := s.ToString(v)
						q.Add(ks, vs)
					}
					return nil
				}); err != nil {
					return moelua.Nil(), err
				}
				return s.TryString(q.Encode())
			}); err != nil {
				return nil, err
			}
			if err := setFn("sha256", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				raw, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				sum := sha256.Sum256([]byte(raw))
				return s.TryString(string(sum[:]))
			}); err != nil {
				return nil, err
			}
			if err := setFn("hex_encode", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				raw, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				return s.TryString(hex.EncodeToString([]byte(raw)))
			}); err != nil {
				return nil, err
			}
			if err := setFn("text_replace", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				src, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				oldStr, err := argString(s, args, 1)
				if err != nil {
					return moelua.Nil(), err
				}
				newStr, err := argString(s, args, 2)
				if err != nil {
					return moelua.Nil(), err
				}
				if oldStr == "" {
					return args[0], nil
				}
				return s.TryString(strings.ReplaceAll(src, oldStr, newStr))
			}); err != nil {
				return nil, err
			}
			if err := setFn("text_trim", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				raw, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				return s.TryString(strings.TrimFunc(raw, unicode.IsSpace))
			}); err != nil {
				return nil, err
			}
			if err := setFn("text_is_blank", func(s *moelua.State, args []moelua.Value) (moelua.Value, error) {
				raw, err := argString(s, args, 0)
				if err != nil {
					return moelua.Nil(), err
				}
				return moelua.Bool(strings.TrimFunc(raw, unicode.IsSpace) == ""), nil
			}); err != nil {
				return nil, err
			}
			return []moelua.Value{mod.Value()}, nil
		}),
	)
	defer s.Close()

	if _, err := s.DoFile("offline_test.lua"); err != nil {
		if out.Len() > 0 {
			t.Log(out.String())
		}
		t.Fatalf("offline Lua suite failed: %v", err)
	}
	if out.Len() > 0 {
		t.Log(out.String())
	}
}
