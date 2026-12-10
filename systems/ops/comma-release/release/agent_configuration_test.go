package release

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Exercise the real command runner: stderr becomes the classified error,
// while a lost response must not cause the release runner to skip a page.
func TestAgentHandoffRetriesPageAcrossProcessFailure(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HANDOFF_TEST_DIR", dir)
	script := filepath.Join(dir, "kubectl")
	err := os.WriteFile(script, []byte(`#!/bin/sh
set -eu
echo "$*" >> "$HANDOFF_TEST_DIR/calls"
if [ ! -f "$HANDOFF_TEST_DIR/first" ]; then
  touch "$HANDOFF_TEST_DIR/first"
  echo 'COMMA_AGENT_TRANSFER_RESULT:{"processed":20,"next_cursor":"cGFnZTI="}'
elif [ ! -f "$HANDOFF_TEST_DIR/retried" ]; then
  touch "$HANDOFF_TEST_DIR/retried"
  echo 'error: EOF' >&2
  exit 1
else
  echo 'COMMA_AGENT_TRANSFER_RESULT:{"processed":1,"next_cursor":null}'
fi
`), 0700)
	if err != nil {
		t.Fatal(err)
	}
	p := KubectlPlatform{Kubectl: ExecRunner{Name: script}, Poll: time.Nanosecond}
	if err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded}); err != nil {
		t.Fatal(err)
	}
	body, err := os.ReadFile(filepath.Join(dir, "calls"))
	if err != nil {
		t.Fatal(err)
	}
	calls := strings.Split(strings.TrimSpace(string(body)), "\n")
	if len(calls) != 3 || calls[1] != calls[2] || !strings.Contains(calls[1], `("cGFnZTI=")`) {
		t.Fatalf("failed page was not replayed exactly: %q", calls)
	}
}

func TestAgentHandoffRetryClassificationAndBound(t *testing.T) {
	for _, tc := range []struct {
		message string
		want    int
	}{
		{":agent_configuration_state_unavailable", 12},
		{`Error from server (NotFound): pods "comma-0" not found`, 12},
		{"connection refused", 12},
		{"connection reset by peer", 12},
		{"unexpected EOF", 12},
		{"kubectl failed: exit status 1: error: EOF\n", 12},
		{`unable to upgrade connection: container not found ("comma")`, 12},
		{":nodedown", 12},
		{":agent_configuration_rollout_pending", 1},
		{":invalid_agent_configuration_state", 1},
		{":drain_agent_configuration_outbox", 1},
		{"Error from server (Forbidden)", 1},
		{"invalid cursor", 1},
	} {
		t.Run(tc.message, func(t *testing.T) {
			calls := 0
			p := KubectlPlatform{Poll: time.Nanosecond}
			p.Kubectl = runnerFunc(func(context.Context, []byte, ...string) ([]byte, error) {
				calls++
				return nil, errors.New(tc.message)
			})
			err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded})
			if err == nil || calls != tc.want || !strings.Contains(err.Error(), tc.message) {
				t.Fatalf("calls=%d want=%d error=%v", calls, tc.want, err)
			}
		})
	}
}

func TestAgentHandoffCancellationStopsRetryWait(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	calls := 0
	p := KubectlPlatform{Poll: time.Hour}
	p.Kubectl = runnerFunc(func(context.Context, []byte, ...string) ([]byte, error) {
		calls++
		cancel()
		return nil, errors.New("connection refused")
	})
	err := p.FinishAgentConfiguration(ctx, State{Phase: PhaseSucceeded})
	if !errors.Is(err, context.Canceled) || calls != 1 {
		t.Fatalf("cancellation did not stop retry: calls=%d error=%v", calls, err)
	}
}

func TestAgentHandoffDoesNotRetryInvalidResponse(t *testing.T) {
	for _, response := range []string{"no result", "COMMA_AGENT_TRANSFER_RESULT:{"} {
		calls := 0
		p := KubectlPlatform{Poll: time.Nanosecond}
		p.Kubectl = runnerFunc(func(context.Context, []byte, ...string) ([]byte, error) {
			calls++
			return []byte(response), nil
		})
		if err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded}); err == nil || calls != 1 {
			t.Fatalf("invalid response accepted or retried: calls=%d error=%v", calls, err)
		}
	}
}

func TestAgentHandoffRetriesPendingBackfillWhenNoOwnerPodReady(t *testing.T) {
	for _, msg := range []string{":comma_product_backfill_pending", ":bft_backfill_pending"} {
		t.Run(msg, func(t *testing.T) {
			execCalls := 0
			p := KubectlPlatform{Poll: time.Nanosecond}
			p.Kubectl = runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
				joined := strings.Join(args, " ")
				if strings.Contains(joined, "get pods -o json") {
					return []byte(`{"items":[{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
				}
				execCalls++
				return nil, errors.New(msg)
			})
			err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded})
			if err == nil || execCalls != 12 || !strings.Contains(err.Error(), msg) {
				t.Fatalf("execCalls=%d want=12 error=%v", execCalls, err)
			}
		})
	}
}

func TestAgentHandoffDrivesDisconnectedSplitOwnerPodsEndToEnd(t *testing.T) {
	commaDone := false
	commaPages := 0
	bftDone := false
	bftPages := 0
	var execLog []string

	podsJSON := []byte(`{"items":[
		{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
		{"metadata":{"name":"comma-product-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
		{"metadata":{"name":"comma-bft-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}
	]}`)

	p := KubectlPlatform{
		Poll: time.Nanosecond,
		Kubectl: runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			if strings.Contains(joined, "get pods -o json") {
				return podsJSON, nil
			}
			execLog = append(execLog, joined)
			switch {
			case strings.Contains(joined, "exec pod/comma-0"):
				if !commaDone {
					return nil, errors.New("Configuration/Compute handoff paused: {:group_ownership_markers, :comma_product_backfill_pending}")
				}
				if !bftDone {
					return nil, errors.New("Configuration/Compute handoff paused: {:group_ownership_markers, :bft_backfill_pending}")
				}
				return []byte(`COMMA_AGENT_TRANSFER_RESULT:{"processed":0,"next_cursor":null}`), nil

			case strings.Contains(joined, "exec pod/comma-product-0") && strings.Contains(joined, "(:comma_product)"):
				commaPages++
				if commaPages == 1 {
					return []byte(`COMMA_GROUP_MARKERS_LOCAL_RESULT:{"owner":true,"processed":1,"pending_claim":0,"done":false}`), nil
				}
				commaDone = true
				return []byte(`COMMA_GROUP_MARKERS_LOCAL_RESULT:{"owner":true,"processed":1,"pending_claim":0,"done":true}`), nil

			case strings.Contains(joined, "exec pod/comma-product-0") && strings.Contains(joined, "(:bridge_for_teams)"):
				return []byte(`COMMA_GROUP_MARKERS_LOCAL_RESULT:{"owner":false,"processed":0,"pending_claim":0,"done":false}`), nil

			case strings.Contains(joined, "exec pod/comma-bft-0") && strings.Contains(joined, "(:bridge_for_teams)"):
				bftPages++
				if bftPages == 1 {
					return []byte(`COMMA_GROUP_MARKERS_LOCAL_RESULT:{"owner":true,"processed":1,"pending_claim":1,"done":false}`), nil
				}
				bftDone = true
				return []byte(`COMMA_GROUP_MARKERS_LOCAL_RESULT:{"owner":true,"processed":1,"pending_claim":0,"done":true}`), nil

			default:
				return []byte(`COMMA_GROUP_MARKERS_LOCAL_RESULT:{"owner":false,"processed":0,"pending_claim":0,"done":false}`), nil
			}
		}),
	}

	if err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded}); err != nil {
		t.Fatalf("expected split owner pod backfill to complete, got error: %v (log=%v)", err, execLog)
	}
	if !commaDone || !bftDone || commaPages != 2 || bftPages != 2 {
		t.Fatalf("expected 2 pages on each owner pod: comma=(%v,%d) bft=(%v,%d)", commaDone, commaPages, bftDone, bftPages)
	}
}

func TestAgentHandoffSurfacesOwnerPodFailureDiagnostics(t *testing.T) {
	podsJSON := []byte(`{"items":[
		{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
		{"metadata":{"name":"comma-product-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}
	]}`)

	ownerCalls := 0
	p := KubectlPlatform{
		Poll: time.Nanosecond,
		Kubectl: runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			if strings.Contains(joined, "get pods -o json") {
				return podsJSON, nil
			}
			if strings.Contains(joined, "exec pod/comma-0") {
				return nil, errors.New("Configuration/Compute handoff paused: {:group_ownership_markers, :comma_product_backfill_pending}")
			}
			if strings.Contains(joined, "exec pod/comma-product-0") {
				ownerCalls++
				return []byte("DBConnection.ConnectionError: database read failed"), errors.New("exit status 1")
			}
			return nil, errors.New("unexpected pod call: " + joined)
		}),
	}

	err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded})
	if err == nil {
		t.Fatal("expected error when owner pod repeatedly fails")
	}
	if ownerCalls != 12 {
		t.Fatalf("ownerCalls=%d want=12 error=%v", ownerCalls, err)
	}
	for _, want := range []string{":comma_product_backfill_pending", "pod/comma-product-0", "database read failed"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("error %q missing diagnostic %q", err.Error(), want)
		}
	}
}

func TestAgentHandoffVerifiesAllCommaPodsBeforeActivatingCmftProtocol(t *testing.T) {
	t.Run("activates only after every serving comma pod passes protocol probe", func(t *testing.T) {
		var probed []string
		activated := false
		p := KubectlPlatform{Poll: time.Nanosecond}
		p.Kubectl = runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "transfer_agent_configuration_page"):
				return []byte(`COMMA_AGENT_TRANSFER_RESULT:{"processed":0,"next_cursor":null,"cmft_protocol_activation_required":true}`), nil
			case strings.Contains(joined, "get pods -o json"):
				return []byte(`{"items":[
					{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
					{"metadata":{"name":"comma-1"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
					{"metadata":{"name":"comma-product-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
					{"metadata":{"name":"completed-job"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Succeeded"}}
				]}`), nil
			case strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				for _, a := range args {
					if strings.HasPrefix(a, "pod/") {
						probed = append(probed, strings.TrimPrefix(a, "pod/"))
					}
				}
				return []byte(`COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":true,"bridge_for_teams":true,"deployed_subsystems":["comma_product","bridge_for_teams","salix"],"protocol_version":1}`), nil
			case strings.Contains(joined, "activate_cmft_generation_protocol_rpc"):
				activated = true
				return []byte(`COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true,"protocol_version":1}`), nil
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		if err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded}); err != nil {
			t.Fatalf("expected activation to succeed: %v", err)
		}
		if !activated {
			t.Fatal("expected activate_cmft_generation_protocol_rpc to be called")
		}
		if strings.Join(probed, ",") != "comma-0,comma-1,comma-product-0" {
			t.Fatalf("expected all 3 serving pods probed, got %v", probed)
		}
	})

	t.Run("refuses activation when any serving comma pod is legacy", func(t *testing.T) {
		activated := false
		p := KubectlPlatform{Poll: time.Nanosecond}
		p.Kubectl = runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "transfer_agent_configuration_page"):
				return []byte(`COMMA_AGENT_TRANSFER_RESULT:{"processed":0,"next_cursor":null,"cmft_protocol_activation_required":true}`), nil
			case strings.Contains(joined, "get pods -o json"):
				return []byte(`{"items":[
					{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
					{"metadata":{"name":"comma-1"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}
				]}`), nil
			case strings.Contains(joined, "pod/comma-0") && strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte(`COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":true,"bridge_for_teams":true,"deployed_subsystems":["comma_product","bridge_for_teams","salix"],"protocol_version":1}`), nil
			case strings.Contains(joined, "pod/comma-1") && strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte("UndefinedFunctionError"), errors.New("exit status 1")
			case strings.Contains(joined, "activate_cmft_generation_protocol_rpc"):
				activated = true
				return []byte(`COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true}`), nil
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded})
		if err == nil || !strings.Contains(err.Error(), "comma-1") {
			t.Fatalf("expected legacy pod refusal mentioning comma-1, got %v", err)
		}
		if activated {
			t.Fatal("must never activate CMFT protocol while a legacy pod is serving")
		}
	})

	t.Run("refuses activation when a serving comma pod is not ready", func(t *testing.T) {
		activated := false
		p := KubectlPlatform{Poll: time.Nanosecond}
		p.Kubectl = runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "transfer_agent_configuration_page"):
				return []byte(`COMMA_AGENT_TRANSFER_RESULT:{"processed":0,"next_cursor":null,"cmft_protocol_activation_required":true}`), nil
			case strings.Contains(joined, "get pods -o json"):
				return []byte(`{"items":[
					{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
					{"metadata":{"name":"comma-1"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"False"}]}}
				]}`), nil
			case strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte(`COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":true,"bridge_for_teams":true,"deployed_subsystems":["comma_product","bridge_for_teams","salix"],"protocol_version":1}`), nil
			case strings.Contains(joined, "activate_cmft_generation_protocol_rpc"):
				activated = true
				return []byte(`COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true}`), nil
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded})
		if err == nil || !strings.Contains(err.Error(), "not Ready") {
			t.Fatalf("expected not-ready refusal, got %v", err)
		}
		if activated {
			t.Fatal("must never activate CMFT protocol while a pod is unready")
		}
	})
}

func TestAgentHandoffRequiresDeclaredProductRolesForCmftProtocol(t *testing.T) {
	t.Run("refuses lone salix pod with both product roles false", func(t *testing.T) {
		activated := false
		p := KubectlPlatform{Poll: time.Nanosecond}
		p.Kubectl = runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "transfer_agent_configuration_page"):
				return []byte(`COMMA_AGENT_TRANSFER_RESULT:{"processed":0,"next_cursor":null,"cmft_protocol_activation_required":true}`), nil
			case strings.Contains(joined, "get pods -o json"):
				return []byte(`{"items":[{"metadata":{"name":"salix-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
			case strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte(`COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":false,"bridge_for_teams":false,"deployed_subsystems":["comma_product","bridge_for_teams","salix"],"protocol_version":1}`), nil
			case strings.Contains(joined, "activate_cmft_generation_protocol_rpc"):
				activated = true
				return []byte(`COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true}`), nil
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded})
		if err == nil || !strings.Contains(err.Error(), "comma_product") {
			t.Fatalf("expected missing declared role error, got %v", err)
		}
		if activated {
			t.Fatal("must not activate when declared product roles are absent")
		}
	})

	t.Run("activates split deployment once both comma_product and bridge_for_teams pods pass", func(t *testing.T) {
		activated := false
		p := KubectlPlatform{Poll: time.Nanosecond}
		p.Kubectl = runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "transfer_agent_configuration_page"):
				return []byte(`COMMA_AGENT_TRANSFER_RESULT:{"processed":0,"next_cursor":null,"cmft_protocol_activation_required":true}`), nil
			case strings.Contains(joined, "get pods -o json"):
				return []byte(`{"items":[
					{"metadata":{"name":"comma-product-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}},
					{"metadata":{"name":"bft-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}
				]}`), nil
			case strings.Contains(joined, "pod/comma-product-0") && strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte(`COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":true,"bridge_for_teams":false,"deployed_subsystems":["comma_product","bridge_for_teams","salix"],"protocol_version":1}`), nil
			case strings.Contains(joined, "pod/bft-0") && strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte(`COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":false,"bridge_for_teams":true,"deployed_subsystems":["comma_product","bridge_for_teams","salix"],"protocol_version":1}`), nil
			case strings.Contains(joined, "activate_cmft_generation_protocol_rpc"):
				activated = true
				return []byte(`COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true,"protocol_version":1}`), nil
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		if err := p.FinishAgentConfiguration(context.Background(), State{Phase: PhaseSucceeded}); err != nil {
			t.Fatalf("expected split deploy activation to succeed: %v", err)
		}
		if !activated {
			t.Fatal("expected activation RPC to run")
		}
	})
}

func TestRestoreCmftGenerationProtocolDeactivationAndReconciliation(t *testing.T) {
	t.Run("serving rollback fails closed when deactivate RPC fails", func(t *testing.T) {
		rolledBack := false
		p := KubectlPlatform{
			Spec: EnvironmentSpec{Namespace: "comma"},
			Kubectl: runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
				joined := strings.Join(args, " ")
				switch {
				case strings.Contains(joined, "get pods -o json"):
					return []byte(`{"items":[{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
				case strings.Contains(joined, "deactivate_cmft_generation_protocol_rpc"):
					return []byte("CMFT generation protocol deactivation refused: :salix_store_unavailable"), errors.New("exit status 1")
				default:
					return nil, errors.New("unexpected kubectl call: " + joined)
				}
			}),
			Helm: testHelm(runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
				if len(args) > 0 && args[0] == "rollback" {
					rolledBack = true
				}
				return []byte("ok"), nil
			})),
		}
		err := p.Restore(context.Background(), State{
			ReleaseID: "r21-deact-fail",
			Helm:      HelmFacts{SnapshotRevision: 5},
		})
		if err == nil || !strings.Contains(err.Error(), "deactivation") {
			t.Fatalf("expected deactivation error, got %v", err)
		}
		if rolledBack {
			t.Fatal("must not roll back to serving snapshot when deactivation fails")
		}
	})

	t.Run("serving rollback to healthy v1 snapshot re-activates protocol", func(t *testing.T) {
		deactivated := false
		reactivated := false
		kubectl := runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "deactivate_cmft_generation_protocol_rpc"):
				deactivated = true
				return []byte(`COMMA_CMFT_PROTOCOL_DEACTIVATE:{"activated":false}`), nil
			case strings.Contains(joined, "rollout status"):
				return []byte("successfully rolled out"), nil
			case strings.Contains(joined, "get deployment/comma-alert-router -o name"):
				return []byte(`Error from server (NotFound): deployments.apps "comma-alert-router" not found`), errors.New(`Error from server (NotFound): deployments.apps "comma-alert-router" not found`)
			case strings.Contains(joined, "get pods -o json"):
				return []byte(`{"items":[{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
			case strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte(`COMMA_CMFT_PROTOCOL_PROBE:{"supported":true,"comma_product":true,"bridge_for_teams":true,"deployed_subsystems":["comma_product","bridge_for_teams","salix"],"protocol_version":1}`), nil
			case strings.Contains(joined, "activate_cmft_generation_protocol_rpc"):
				reactivated = true
				return []byte(`COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true,"protocol_version":1}`), nil
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		helmRunner := runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			if len(args) > 0 && args[0] == "status" {
				return []byte(`{"version":5,"info":{"status":"deployed"}}`), nil
			}
			return []byte("ok"), nil
		})
		p := KubectlPlatform{
			Spec:    EnvironmentSpec{Namespace: "comma"},
			Kubectl: kubectl,
			Helm:    testHelm(helmRunner),
		}
		if err := p.Restore(context.Background(), State{
			ReleaseID: "r21-restore-v1",
			Helm:      HelmFacts{SnapshotRevision: 5},
		}); err != nil {
			t.Fatalf("expected v1 restore to succeed: %v", err)
		}
		if !deactivated || !reactivated {
			t.Fatalf("expected deactivate=%t and reactivate=%t", deactivated, reactivated)
		}
	})

	t.Run("serving rollback to legacy pre-v1 snapshot keeps protocol closed", func(t *testing.T) {
		deactivated := false
		reactivated := false
		kubectl := runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "deactivate_cmft_generation_protocol_rpc"):
				deactivated = true
				return []byte(`COMMA_CMFT_PROTOCOL_DEACTIVATE:{"activated":false}`), nil
			case strings.Contains(joined, "rollout status"):
				return []byte("successfully rolled out"), nil
			case strings.Contains(joined, "get deployment/comma-alert-router -o name"):
				return []byte(`Error from server (NotFound): deployments.apps "comma-alert-router" not found`), errors.New(`Error from server (NotFound): deployments.apps "comma-alert-router" not found`)
			case strings.Contains(joined, "get pods -o json"):
				return []byte(`{"items":[{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
			case strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte("** (UndefinedFunctionError) function Comma.Release.cmft_generation_protocol_probe_rpc/0 is undefined or private"), errors.New("exit status 1")
			case strings.Contains(joined, "activate_cmft_generation_protocol_rpc"):
				reactivated = true
				return []byte(`COMMA_CMFT_PROTOCOL_ACTIVATE:{"activated":true}`), nil
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		helmRunner := runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			if len(args) > 0 && args[0] == "status" {
				return []byte(`{"version":4,"info":{"status":"deployed"}}`), nil
			}
			return []byte("ok"), nil
		})
		p := KubectlPlatform{
			Spec:    EnvironmentSpec{Namespace: "comma"},
			Kubectl: kubectl,
			Helm:    testHelm(helmRunner),
		}
		if err := p.Restore(context.Background(), State{
			ReleaseID: "r21-restore-legacy",
			Helm:      HelmFacts{SnapshotRevision: 4},
		}); err != nil {
			t.Fatalf("expected legacy restore to succeed with gate closed: %v", err)
		}
		if !deactivated {
			t.Fatal("expected deactivate RPC before rollback")
		}
		if reactivated {
			t.Fatal("must NOT re-activate protocol when restored snapshot is legacy pre-v1")
		}
	})
}

func TestDeactivateCmftProtocolAcrossMultiPodSplitDeployments(t *testing.T) {
	t.Run("uses Ready bft-0 pod when comma-0 is absent and succeeds on confirmation", func(t *testing.T) {
		var execPods []string
		p := KubectlPlatform{
			Spec: EnvironmentSpec{Namespace: "comma"},
			Kubectl: runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
				joined := strings.Join(args, " ")
				switch {
				case strings.Contains(joined, "get pods -o json"):
					return []byte(`{"items":[{"metadata":{"name":"bft-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
				case strings.Contains(joined, "deactivate_cmft_generation_protocol_rpc"):
					for _, a := range args {
						if strings.HasPrefix(a, "pod/") {
							execPods = append(execPods, strings.TrimPrefix(a, "pod/"))
						}
					}
					return []byte(`COMMA_CMFT_PROTOCOL_DEACTIVATE:{"activated":false}`), nil
				default:
					return nil, errors.New("unexpected kubectl call: " + joined)
				}
			}),
		}
		if err := p.deactivateCmftGenerationProtocol(context.Background()); err != nil {
			t.Fatalf("expected deactivation via bft-0 to succeed, got %v", err)
		}
		if strings.Join(execPods, ",") != "bft-0" {
			t.Fatalf("expected exec on bft-0, got %v", execPods)
		}
	})

	t.Run("fails closed when comma-0 is absent and Ready bft-0 fails deactivation", func(t *testing.T) {
		p := KubectlPlatform{
			Spec: EnvironmentSpec{Namespace: "comma"},
			Kubectl: runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
				joined := strings.Join(args, " ")
				switch {
				case strings.Contains(joined, "get pods -o json"):
					return []byte(`{"items":[{"metadata":{"name":"bft-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
				case strings.Contains(joined, "pod/bft-0") && strings.Contains(joined, "deactivate_cmft_generation_protocol_rpc"):
					return []byte("CMFT generation protocol deactivation refused: :salix_store_unavailable"), errors.New("exit status 1")
				default:
					return nil, errors.New("unexpected kubectl call: " + joined)
				}
			}),
		}
		err := p.deactivateCmftGenerationProtocol(context.Background())
		if err == nil || !strings.Contains(err.Error(), "bft-0") {
			t.Fatalf("expected deactivation failure mentioning bft-0, got %v", err)
		}
	})

	t.Run("deactivates via Running non-Ready comma pod during online Restore", func(t *testing.T) {
		var deactivatedOn string
		var helmRolledBack bool
		kubectl := runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			joined := strings.Join(args, " ")
			switch {
			case strings.Contains(joined, "get pods -o json"):
				if !helmRolledBack {
					return []byte(`{"items":[{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"False"}]}}]}`), nil
				}
				return []byte(`{"items":[{"metadata":{"name":"comma-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}]}`), nil
			case strings.Contains(joined, "deactivate_cmft_generation_protocol_rpc"):
				for _, a := range args {
					if strings.HasPrefix(a, "pod/") {
						deactivatedOn = strings.TrimPrefix(a, "pod/")
					}
				}
				return []byte(`COMMA_CMFT_PROTOCOL_DEACTIVATE:{"activated":false}`), nil
			case strings.Contains(joined, "rollout status"):
				return []byte("successfully rolled out"), nil
			case strings.Contains(joined, "get deployment/comma-alert-router -o name"):
				return []byte(`Error from server (NotFound): deployments.apps "comma-alert-router" not found`), errors.New(`Error from server (NotFound): deployments.apps "comma-alert-router" not found`)
			case strings.Contains(joined, "cmft_generation_protocol_probe_rpc"):
				return []byte("** (UndefinedFunctionError) function Comma.Release.cmft_generation_protocol_probe_rpc/0 is undefined or private"), errors.New("exit status 1")
			default:
				return nil, errors.New("unexpected kubectl call: " + joined)
			}
		})
		helmRunner := runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
			if len(args) > 0 && args[0] == "rollback" {
				helmRolledBack = true
			}
			if len(args) > 0 && args[0] == "status" {
				return []byte(`{"version":4,"info":{"status":"deployed"}}`), nil
			}
			return []byte("ok"), nil
		})
		p := KubectlPlatform{
			Spec:    EnvironmentSpec{Namespace: "comma"},
			Kubectl: kubectl,
			Helm:    testHelm(helmRunner),
		}
		if err := p.Restore(context.Background(), State{
			ReleaseID: "r23-restore-unready-running",
			Helm:      HelmFacts{SnapshotRevision: 4},
		}); err != nil {
			t.Fatalf("expected Restore via Running non-Ready pod to succeed, got %v", err)
		}
		if deactivatedOn != "comma-0" {
			t.Fatalf("expected deactivate RPC on Running non-Ready comma-0, got %q", deactivatedOn)
		}
		if !helmRolledBack {
			t.Fatal("expected Restore to proceed to helm rollback after deactivating protocol")
		}
	})

	t.Run("fails closed when serving comma pods exist but none are Running", func(t *testing.T) {
		p := KubectlPlatform{
			Spec: EnvironmentSpec{Namespace: "comma"},
			Kubectl: runnerFunc(func(_ context.Context, _ []byte, args ...string) ([]byte, error) {
				joined := strings.Join(args, " ")
				if strings.Contains(joined, "get pods -o json") {
					return []byte(`{"items":[{"metadata":{"name":"bft-0"},"spec":{"containers":[{"name":"comma"}]},"status":{"phase":"Pending","conditions":[{"type":"Ready","status":"False"}]}}]}`), nil
				}
				return nil, errors.New("unexpected kubectl call: " + joined)
			}),
		}
		err := p.deactivateCmftGenerationProtocol(context.Background())
		if err == nil || !strings.Contains(err.Error(), "none are Running") {
			t.Fatalf("expected non-Running deactivation failure, got %v", err)
		}
	})
}
