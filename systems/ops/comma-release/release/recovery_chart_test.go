package release

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

const recoveryCommaImage = "busybox:1.36"

func TestRecoveryChartRPC(t *testing.T) {
	chart := filepath.Join("testdata", "recovery-chart")
	script, err := os.ReadFile(filepath.Join(chart, "comma"))
	if err != nil {
		t.Fatal(err)
	}
	checkRecoveryRPC(t, script)
	t.Run("render", func(t *testing.T) {
		helm := os.Getenv("COMMA_HELM_BIN")
		if helm == "" {
			var err error
			helm, err = exec.LookPath("helm")
			if err != nil {
				t.Skip("Helm is required to render the recovery chart")
			}
		}
		out, err := exec.CommandContext(t.Context(), helm, "template", "comma", chart, "--show-only", "templates/rpc.yaml").Output()
		if err != nil {
			t.Fatal(err)
		}
		_, block, ok := strings.Cut(string(out), "\n  comma: |\n")
		if !ok {
			t.Fatal("rendered ConfigMap has no comma script")
		}
		var rendered strings.Builder
		for line := range strings.Lines(block) {
			body, ok := strings.CutPrefix(line, "    ")
			if !ok && strings.TrimSpace(line) != "" {
				break
			}
			rendered.WriteString(body)
		}
		checkRecoveryRPC(t, []byte(rendered.String()))
	})
}

func checkRecoveryRPC(t *testing.T, script []byte) {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "comma")
	if err := os.WriteFile(bin, script, 0755); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		args []string
		want string
	}{
		{[]string{"rpc", "Comma.Release.cmft_generation_protocol_probe_rpc()"}, `COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":true,"bridge_for_teams":true,"deployed_subsystems":["comma_product","bridge_for_teams"],"protocol_version":1}`},
		{[]string{"rpc", `Comma.Release.activate_cmft_generation_protocol_rpc(["comma-0"])`}, `COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true,"protocol_version":1}`},
		{[]string{"rpc", `Comma.Release.activate_cmft_generation_protocol_rpc(["comma-0", "comma-1"])`}, `COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true,"protocol_version":1}`},
		{[]string{"rpc", "Comma.Release.deactivate_cmft_generation_protocol_rpc()"}, `COMMA_CMFT_PROTOCOL_DEACTIVATE:{"activated":false}`},
		{[]string{"rpc", "Comma.Release.unknown()"}, ""},
		{[]string{"rpc", "Comma.Release.activate_cmft_generation_protocol_rpc([])"}, ""},
		{[]string{"rpc", "Comma.Release.cmft_generation_protocol_probe_rpc()", "extra"}, ""},
		{[]string{"eval", "Comma.Release.deactivate_cmft_generation_protocol_rpc()"}, ""},
	} {
		out, err := exec.CommandContext(t.Context(), bin, tc.args...).Output()
		if tc.want == "" {
			if _, ok := err.(*exec.ExitError); !ok || len(out) != 0 {
				t.Errorf("%v did not reject invalid arguments: %q, %v", tc.args, out, err)
			}
		} else if err != nil || string(out) != tc.want+"\n" {
			t.Errorf("%v returned %q, %v, want %q", tc.args, out, err, tc.want)
		}
	}
}
