package accountproxy

import (
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// Salix keeps only the classes its SubscriptionLog lists and records any other
// as unclassified, so a class the worker adds must be added there too.
func TestHostKnowsEveryFailureClass(t *testing.T) {
	src, err := os.ReadFile("../apps/salix_agent/lib/salix_agent/subscription_log.ex")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`@failure_classes ~w\(([^)]*)\)`).FindSubmatch(src)
	if m == nil {
		t.Fatal("subscription_log.ex has no @failure_classes")
	}
	host := strings.Fields(string(m[1]))
	worker := append([]string{"stream_missing_terminal", "empty_incomplete_response", "unclassified"}, structuredFailureClasses...)
	slices.Sort(host)
	slices.Sort(worker)
	if !slices.Equal(host, worker) {
		t.Fatalf("salix_agent lists %v, the worker returns %v", host, worker)
	}
}
