package protocol

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The whole-message golden fixtures (#5429) sit beside manifest.json: beam_to_frontend.json holds every hand-decoded BEAM message as the BEAM's encoder wrote it, and frontend_to_beam.json every frontend message as the BEAM's decoder reads it. The Go frontend decodes and encodes these messages by hand and is checked against them where a decoder or encoder is ported. This test holds the files to the shape every reader relies on, so a Go test that compares a decoder with them needs no Elixir.

type goldenMessage struct {
	Name      string                     `json:"name"`
	Direction string                     `json:"direction"`
	Message   string                     `json:"message"`
	Action    string                     `json:"action"`
	Opcode    int                        `json:"opcode"`
	Payload   string                     `json:"payload"`
	Expected  map[string]json.RawMessage `json:"expected"`
}

func TestGoldenMessageFixturesAreWholeCommands(t *testing.T) {
	for _, file := range []string{"beam_to_frontend.json", "frontend_to_beam.json"} {
		path := filepath.Join("..", "..", "..", "test", "fixtures", "protocol_golden", file)
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("read %s: %v", path, err)
		}

		var fixtures []goldenMessage
		if err := json.Unmarshal(raw, &fixtures); err != nil {
			t.Fatalf("parse %s: %v", path, err)
		}
		if len(fixtures) == 0 {
			t.Fatalf("%s is empty", path)
		}

		for _, fixture := range fixtures {
			payload, err := base64.StdEncoding.DecodeString(fixture.Payload)
			if err != nil {
				t.Fatalf("%s: decode payload base64: %v", fixture.Name, err)
			}
			if len(payload) == 0 || int(payload[0]) != fixture.Opcode {
				t.Fatalf("%s: payload does not start with opcode %#x", fixture.Name, fixture.Opcode)
			}
			if fixture.Expected == nil {
				t.Fatalf("%s: expected values are not an object", fixture.Name)
			}
		}
	}
}
