package config

import "testing"

func TestNormalizeControlURL(t *testing.T) {
	tests := []struct {
		in   string
		want string
		good bool
	}{
		{" https://headscale.example.net/ ", "https://headscale.example.net", true},
		{"http://localhost:8080", "http://localhost:8080", true},
		{"http://127.0.0.1:8080", "http://127.0.0.1:8080", true},
		{"http://[::1]:8080", "http://[::1]:8080", true},
		{"", "", false},
		{"headscale.example.net", "", false},
		{"http://headscale.example.net", "", false},
		{"https://user:pass@headscale.example.net", "", false},
		{"https://headscale.example.net/admin", "", false},
		{"https://headscale.example.net?token=bad", "", false},
		{"https://headscale.example.net/#frag", "", false},
		{"ftp://headscale.example.net", "", false},
	}
	for _, tt := range tests {
		t.Run(tt.in, func(t *testing.T) {
			got, err := NormalizeControlURL(tt.in)
			if (err == nil) != tt.good {
				t.Fatalf("error=%v, good=%v", err, tt.good)
			}
			if tt.good && got != tt.want {
				t.Fatalf("got %q; want %q", got, tt.want)
			}
		})
	}
}
