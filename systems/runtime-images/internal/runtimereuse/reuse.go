package runtimereuse

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/AFK-surf/comma/systems/runtime-images/internal/runtimeinputs"
)

type approvedManifest struct {
	SchemaVersion int             `json:"schemaVersion"`
	Images        []approvedImage `json:"images"`
}

type approvedImage struct {
	Class         string `json:"class"`
	InputDigest   string `json:"inputDigest"`
	ArchiveSize   int64  `json:"archiveSize"`
	ArchiveSHA256 string `json:"archiveSha256"`
}

func Copy(inputs runtimeinputs.Manifest, approvedDir, outputDir string) ([]string, error) {
	return CopyWithDownload(inputs, approvedDir, outputDir, "")
}

func CopyWithDownload(inputs runtimeinputs.Manifest, approvedDir, outputDir, archiveBaseURL string) ([]string, error) {
	if approvedDir == "" {
		return nil, nil
	}
	data, err := os.ReadFile(filepath.Join(approvedDir, "manifest.json"))
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read approved runtime manifest: %w", err)
	}
	var approved approvedManifest
	if err := json.Unmarshal(data, &approved); err != nil {
		return nil, nil
	}
	// Bundles prior to schemaVersion 4 (pre-EROFS) are deliberately rebuilt.
	if approved.SchemaVersion != 4 {
		return nil, nil
	}
	if len(approved.Images) != len(inputs.Images) {
		return nil, nil
	}
	indexed := make(map[string]approvedImage, len(approved.Images))
	for _, image := range approved.Images {
		if _, exists := indexed[image.Class]; exists {
			return nil, nil
		}
		indexed[image.Class] = image
	}

	var downloads sync.WaitGroup
	defer downloads.Wait()
	reused := make([]bool, len(inputs.Images))
	for i, current := range inputs.Images {
		prior, ok := indexed[current.Class]
		if !ok {
			continue
		}
		if prior.InputDigest != current.InputDigest {
			continue
		}
		source := filepath.Join(approvedDir, current.Class+".erofs.zst")
		target := filepath.Join(outputDir, current.Class+".erofs.zst")
		if archiveBaseURL != "" {
			if _, err := os.Stat(source); os.IsNotExist(err) {
				downloads.Go(func() {
					if err := downloadArchive(archiveBaseURL, prior, target); err != nil {
						fmt.Fprintf(os.Stderr, "Could not reuse approved %s runtime archive: %v; rebuilding.\n", current.Class, err)
						return
					}
					reused[i] = true
				})
				continue
			}
		}
		if err := verifyArchive(source, prior.ArchiveSHA256, prior.ArchiveSize); err != nil {
			continue
		}
		if err := copyFile(source, target); err != nil {
			return nil, fmt.Errorf("copy approved %s runtime archive: %w", current.Class, err)
		}
		reused[i] = true
	}
	downloads.Wait()
	var classes []string
	for i, accepted := range reused {
		if accepted {
			classes = append(classes, inputs.Images[i].Class)
		}
	}
	return classes, nil
}

func downloadArchive(baseURL string, prior approvedImage, target string) error {
	if err := validateArchiveIdentity(prior.ArchiveSHA256, prior.ArchiveSize); err != nil {
		return err
	}
	temp, err := os.CreateTemp(filepath.Dir(target), ".runtime-archive-*")
	if err != nil {
		return err
	}
	defer os.Remove(temp.Name())
	if err := temp.Close(); err != nil {
		return err
	}
	url := strings.TrimRight(baseURL, "/") + "/" + prior.ArchiveSHA256 + ".erofs.zst"
	cmd := exec.Command("curl", "--disable", "--proto", "=https", "--proto-redir", "=https",
		"--fail", "--silent", "--show-error", "--location",
		"--connect-timeout", "10", "--max-time", "300",
		"--max-filesize", strconv.FormatInt(prior.ArchiveSize, 10),
		"--output", temp.Name(), "--", url)
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return err
	}
	if err := verifyArchive(temp.Name(), prior.ArchiveSHA256, prior.ArchiveSize); err != nil {
		return err
	}
	if err := os.Chmod(temp.Name(), 0o644); err != nil {
		return err
	}
	return os.Link(temp.Name(), target)
}

func validateArchiveIdentity(wantSHA string, wantSize int64) error {
	if len(wantSHA) != 64 || wantSize <= 0 {
		return fmt.Errorf("invalid archive cache identity")
	}
	if _, err := hex.DecodeString(wantSHA); err != nil {
		return fmt.Errorf("invalid archive cache SHA-256")
	}
	return nil
}

func verifyArchive(path, wantSHA string, wantSize int64) error {
	if err := validateArchiveIdentity(wantSHA, wantSize); err != nil {
		return err
	}
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	hash := sha256.New()
	size, copyErr := io.Copy(hash, file)
	closeErr := file.Close()
	if copyErr != nil {
		return copyErr
	}
	if closeErr != nil {
		return closeErr
	}
	gotSHA := hex.EncodeToString(hash.Sum(nil))
	if gotSHA != wantSHA || size != wantSize {
		return fmt.Errorf("bytes differ from approved descriptor")
	}
	return nil
}

func copyFile(source, target string) error {
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()
	output, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(output, input)
	closeErr := output.Close()
	if copyErr != nil {
		return copyErr
	}
	return closeErr
}
