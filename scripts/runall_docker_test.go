package scripts_test

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestRunallDockerRestartsChildren(t *testing.T) {
	root := filepath.Join("..", "teamgramd", "bin", "runall-docker_test.sh")
	script, err := filepath.Abs(root)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(script); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("bash", script)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("runall-docker_test: %v\n%s", err, out)
	}
}
