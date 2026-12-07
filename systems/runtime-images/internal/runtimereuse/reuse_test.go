package runtimereuse

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/AFK-surf/comma/systems/runtime-images/internal/runtimeinputs"
)

func TestCopyReusesOnlyUnchangedApprovedInputs(t *testing.T) {
	approvedDir := t.TempDir()
	outputDir := t.TempDir()
	inputs := runtimeinputs.Manifest{SchemaVersion: 1}
	manifest := approvedManifest{SchemaVersion: 4}
	for index, class := range []string{"station", "meeting", "shell"} {
		inputDigest := digest(strings.Repeat(string(rune('a'+index)), 3))
		body := []byte(class + "-approved-archive")
		archiveSHA := sha256.Sum256(body)
		image := approvedImage{
			Class:         class,
			InputDigest:   inputDigest,
			ArchiveSize:   int64(len(body)),
			ArchiveSHA256: hex.EncodeToString(archiveSHA[:]),
		}
		inputs.Images = append(inputs.Images, runtimeinputs.Image{Class: class, InputDigest: inputDigest})
		manifest.Images = append(manifest.Images, image)
		if err := os.WriteFile(filepath.Join(approvedDir, class+".erofs.zst"), body, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	inputs.Images[1].InputDigest = digest("changed-meeting-input")
	writeManifest(t, approvedDir, manifest)

	reused, err := Copy(inputs, approvedDir, outputDir)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(reused, ",") != "station,shell" {
		t.Fatalf("reused = %v", reused)
	}
	for _, class := range reused {
		if _, err := os.Stat(filepath.Join(outputDir, class+".erofs.zst")); err != nil {
			t.Fatalf("reused archive %s: %v", class, err)
		}
	}
	if _, err := os.Stat(filepath.Join(outputDir, "meeting.erofs.zst")); !os.IsNotExist(err) {
		t.Fatalf("changed meeting archive should not be reused: %v", err)
	}
}

func TestCopyTreatsChangedApprovedBytesAsACacheMiss(t *testing.T) {
	approvedDir := t.TempDir()
	outputDir := t.TempDir()
	inputDigest := digest("input")
	writeManifest(t, approvedDir, approvedManifest{
		SchemaVersion: 4,
		Images: []approvedImage{{
			Class: "shell", InputDigest: inputDigest, ArchiveSize: 4,
			ArchiveSHA256: strings.Repeat("0", 64),
		}},
	})
	if err := os.WriteFile(filepath.Join(approvedDir, "shell.erofs.zst"), []byte("evil"), 0o644); err != nil {
		t.Fatal(err)
	}
	reused, err := Copy(runtimeinputs.Manifest{
		SchemaVersion: 1,
		Images:        []runtimeinputs.Image{{Class: "shell", InputDigest: inputDigest}},
	}, approvedDir, outputDir)
	if err != nil || len(reused) != 0 {
		t.Fatalf("reused = %v, error = %v", reused, err)
	}
}

func TestCopySkipsLegacyBundleWithoutInputIdentity(t *testing.T) {
	for _, version := range []string{"2", "3"} {
		approvedDir := t.TempDir()
		outputDir := t.TempDir()
		if err := os.WriteFile(filepath.Join(approvedDir, "manifest.json"), []byte(`{"schemaVersion":`+version+`}`), 0o644); err != nil {
			t.Fatal(err)
		}
		reused, err := Copy(runtimeinputs.Manifest{SchemaVersion: 1}, approvedDir, outputDir)
		if err != nil || len(reused) != 0 {
			t.Fatalf("schemaVersion %s: reused = %v, error = %v", version, reused, err)
		}
	}
}

func TestCopyDownloadsOnlyUnchangedInputsAndRejectsCorruptBytes(t *testing.T) {
	approvedDir, outputDir, transportDir := t.TempDir(), t.TempDir(), t.TempDir()
	t.Setenv("PATH", transportDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("RUNTIME_TEST_TRANSPORT", transportDir)
	curl := `#!/bin/sh
while [ "$1" != "--output" ]; do
  [ "$#" -gt 0 ] || exit 1
  shift
done
archive=${4##*/}
touch "$RUNTIME_TEST_TRANSPORT/$archive.requested"
cp "$RUNTIME_TEST_TRANSPORT/$archive" "$2"
`
	if err := os.WriteFile(filepath.Join(transportDir, "curl"), []byte(curl), 0o755); err != nil {
		t.Fatal(err)
	}

	inputs := runtimeinputs.Manifest{SchemaVersion: 1}
	manifest := approvedManifest{SchemaVersion: 4}
	for _, class := range []string{"shell", "station", "changed", "missing"} {
		body := class + "-approved"
		image := approvedImage{Class: class, InputDigest: digest(class), ArchiveSize: int64(len(body)),
			ArchiveSHA256: strings.TrimPrefix(digest(body), "sha256:")}
		manifest.Images = append(manifest.Images, image)
		inputs.Images = append(inputs.Images, runtimeinputs.Image{Class: class, InputDigest: image.InputDigest})
		if class == "station" {
			body = strings.Repeat("x", len(body))
		}
		if class != "missing" {
			if err := os.WriteFile(filepath.Join(transportDir, image.ArchiveSHA256+".erofs.zst"), []byte(body), 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	inputs.Images[2].InputDigest = digest("new inputs")
	writeManifest(t, approvedDir, manifest)

	reused, err := CopyWithDownload(inputs, approvedDir, outputDir, "https://example.test/runtime-bundles/sha256")
	if err != nil || strings.Join(reused, ",") != "shell" {
		t.Fatalf("reused = %v, error = %v", reused, err)
	}
	body, err := os.ReadFile(filepath.Join(outputDir, "shell.erofs.zst"))
	if err != nil || string(body) != "shell-approved" {
		t.Fatalf("restored shell archive = %q, error = %v", body, err)
	}
	entries, err := os.ReadDir(outputDir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("output entries = %v, error = %v", entries, err)
	}
	request := filepath.Join(transportDir, manifest.Images[2].ArchiveSHA256+".erofs.zst.requested")
	if _, err := os.Stat(request); !os.IsNotExist(err) {
		t.Fatalf("changed runtime should not be downloaded: %v", err)
	}
}

func writeManifest(t *testing.T, dir string, manifest approvedManifest) {
	t.Helper()
	data, err := json.Marshal(manifest)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "manifest.json"), data, 0o644); err != nil {
		t.Fatal(err)
	}
}

func digest(value string) string {
	sum := sha256.Sum256([]byte(value))
	return "sha256:" + hex.EncodeToString(sum[:])
}
