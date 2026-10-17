package execengine

import "testing"

func TestShellQuote(t *testing.T) {
	cases := map[string]string{
		"plain": "plain",
		"a b":   `'a b'`,
		"it's":  `'it'\''s'`,
		"a$b":   `'a$b'`,
		"":      "''",
	}
	for in, want := range cases {
		if got := shellQuote(in); got != want {
			t.Fatalf("shellQuote(%q)=%q want %q", in, got, want)
		}
	}
}

func TestWindowsQuote(t *testing.T) {
	// MSVCRT 规则：仅含空格/制表或为空才加引号；内部 " 翻倍；尾部 \ 翻倍
	cases := map[string]string{
		"plain":        "plain",
		"a b":          `"a b"`,
		"":             `""`,
		`he said "hi"`: `"he said ""hi"""`,
		`path\`:        `"path\\"`,
	}
	for in, want := range cases {
		if got := windowsQuote(in); got != want {
			t.Fatalf("windowsQuote(%q)=%q want %q", in, got, want)
		}
	}
}
