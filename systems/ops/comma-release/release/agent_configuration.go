package release

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"
)

// FinishAgentConfiguration runs after durable core success. The runtime's
// markers admit Agent mutations and Group Compute authority. Failure never rolls back
// the already successful core. AgentConfigurationAuthority.tla maps this call
// to Admit, followed by bounded Freeze/Claim/Acknowledge pages.
func (p KubectlPlatform) FinishAgentConfiguration(ctx context.Context, state State) error {
	if state.Phase != PhaseSucceeded {
		return errors.New("Agent configuration handoff requires successful core rollout")
	}
	budget := 10 * time.Minute
	if p.Spec.Environment == "production" || p.Spec.Environment == "prod" {
		budget = 5 * time.Minute
	}
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	cursor := "nil"
	for {
		output, err := p.agentConfigurationPage(ctx, cursor)
		if err != nil {
			return fmt.Errorf("Agent handoff paused; core remains online; retry finish-agent-configuration: %w", err)
		}
		var result struct {
			NextCursor                     *string `json:"next_cursor"`
			CmftProtocolActivationRequired bool    `json:"cmft_protocol_activation_required"`
		}
		found := false
		for _, line := range strings.Split(string(output), "\n") {
			if body, ok := strings.CutPrefix(line, "COMMA_AGENT_TRANSFER_RESULT:"); ok {
				if err := json.Unmarshal([]byte(body), &result); err != nil {
					return fmt.Errorf("Agent handoff response: %w", err)
				}
				found = true
			}
		}
		if !found {
			return errors.New("Agent handoff returned no page result; retry finish-agent-configuration")
		}
		if result.NextCursor == nil {
			if result.CmftProtocolActivationRequired {
				if err := p.verifyAndActivateCmftGenerationProtocol(ctx); err != nil {
					return fmt.Errorf("Agent handoff paused; core remains online; retry finish-agent-configuration: %w", err)
				}
			}
			return nil
		}
		// Native release cursors are base64 JSON, never arbitrary Elixir source.
		cursor = fmt.Sprintf("%q", *result.NextCursor)
	}
}

// agentConfigurationPage retries the same idempotent page after a transient
// failure. It never advances the cursor without a successful page response.
func (p KubectlPlatform) agentConfigurationPage(ctx context.Context, cursor string) ([]byte, error) {
	const attempts = 12
	delay := p.Poll
	if delay <= 0 {
		delay = 10 * time.Second
	}
	var lastOwnerPodErr error
	for attempt := 1; ; attempt++ {
		if err := ctx.Err(); err != nil {
			if lastOwnerPodErr != nil {
				return nil, fmt.Errorf("%w (last owner pod error: %v)", err, lastOwnerPodErr)
			}
			return nil, err
		}
		output, err := p.Kubectl.Run(ctx, nil,
			"-n", p.Spec.Namespace, "exec", "pod/comma-0", "-c", "comma", "--",
			"bin/comma", "rpc", "Comma.Release.transfer_agent_configuration_page("+cursor+")")
		if err == nil {
			return output, nil
		}
		if pendingSubsystem := pendingGroupMarkersSubsystem(err); pendingSubsystem != "" {
			drove, driveErr := p.driveGroupOwnershipOwnerPods(ctx, pendingSubsystem)
			if driveErr != nil {
				lastOwnerPodErr = driveErr
				fmt.Fprintf(os.Stderr, "Agent handoff owner pod backfill (%s) failed: %v\n", pendingSubsystem, driveErr)
			}
			if driveErr == nil && drove {
				// An owner pod advanced/completed its marker; retry comma-0 immediately without sleeping.
				if attempt < attempts {
					continue
				}
			}
		}
		if attempt == attempts || !retryableAgentHandoff(err) {
			if lastOwnerPodErr != nil {
				return output, fmt.Errorf("%w (last owner pod error: %v)", err, lastOwnerPodErr)
			}
			return output, err
		}
		fmt.Fprintf(os.Stderr, "Agent handoff temporarily unavailable. Retry the same page (%d/%d).\n", attempt+1, attempts)
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			if lastOwnerPodErr != nil {
				return nil, fmt.Errorf("%w (last handoff error: %v; last owner pod error: %v)", ctx.Err(), err, lastOwnerPodErr)
			}
			return nil, fmt.Errorf("%w (last handoff error: %v)", ctx.Err(), err)
		case <-timer.C:
		}
	}
}

func retryableAgentHandoff(err error) bool {
	// The release-owned atom distinguishes an unreadable marker from an
	// incomplete handoff. Do not retry domain obligations or invalid state.
	message := err.Error()
	for _, transient := range []string{
		":agent_configuration_state_unavailable",
		":group_compute_state_unavailable",
		`Error from server (NotFound): pods "comma-0" not found`,
		"connection refused",
		"connection reset by peer",
		"unexpected EOF",
		"error: EOF",
		`unable to upgrade connection: container not found ("comma")`,
		":nodedown",
		":comma_product_backfill_pending",
		":bft_backfill_pending",
	} {
		if strings.Contains(message, transient) {
			return true
		}
	}
	return false
}

func pendingGroupMarkersSubsystem(err error) string {
	if err == nil {
		return ""
	}
	msg := err.Error()
	switch {
	case strings.Contains(msg, ":comma_product_backfill_pending"):
		return ":comma_product"
	case strings.Contains(msg, ":bft_backfill_pending"):
		return ":bridge_for_teams"
	default:
		return ""
	}
}

// driveGroupOwnershipOwnerPods discovers other Ready pods running the "comma"
// container in the target namespace (for disconnected split deployments where
// comma-0 cannot reach the owner pod over BEAM clustering) and drains the
// pending subsystem's resumable marker backfill pages directly on the owner pod.
func (p KubectlPlatform) driveGroupOwnershipOwnerPods(ctx context.Context, subsystemAtom string) (bool, error) {
	raw, err := p.Kubectl.Run(ctx, nil, "-n", p.Spec.Namespace, "get", "pods", "-o", "json")
	if err != nil {
		return false, err
	}
	var podList struct {
		Items []struct {
			Metadata struct {
				Name string `json:"name"`
			} `json:"metadata"`
			Spec struct {
				Containers []struct {
					Name string `json:"name"`
				} `json:"containers"`
			} `json:"spec"`
			Status struct {
				Phase      string `json:"phase"`
				Conditions []struct {
					Type   string `json:"type"`
					Status string `json:"status"`
				} `json:"conditions"`
			} `json:"status"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &podList); err != nil {
		return false, err
	}
	droveAny := false
	var lastErr error
	for _, pod := range podList.Items {
		name := pod.Metadata.Name
		if name == "" || name == "comma-0" || pod.Status.Phase != "Running" {
			continue
		}
		hasComma := false
		for _, c := range pod.Spec.Containers {
			if c.Name == "comma" {
				hasComma = true
				break
			}
		}
		ready := false
		for _, cond := range pod.Status.Conditions {
			if cond.Type == "Ready" && cond.Status == "True" {
				ready = true
				break
			}
		}
		if !hasComma || !ready {
			continue
		}
		for {
			if err := ctx.Err(); err != nil {
				return droveAny, err
			}
			out, runErr := p.Kubectl.Run(ctx, nil,
				"-n", p.Spec.Namespace, "exec", "pod/"+name, "-c", "comma", "--",
				"bin/comma", "rpc", "Comma.Release.backfill_group_ownership_markers_local_page_rpc("+subsystemAtom+")")
			if runErr != nil {
				trimmed := strings.TrimSpace(string(out))
				if trimmed != "" {
					lastErr = fmt.Errorf("pod/%s (%s): %w: %s", name, subsystemAtom, runErr, trimmed)
				} else {
					lastErr = fmt.Errorf("pod/%s (%s): %w", name, subsystemAtom, runErr)
				}
				break
			}
			var res struct {
				Owner bool `json:"owner"`
				Done  bool `json:"done"`
			}
			parsed := false
			var parseErr error
			for _, line := range strings.Split(string(out), "\n") {
				if body, ok := strings.CutPrefix(line, "COMMA_GROUP_MARKERS_LOCAL_RESULT:"); ok {
					if err := json.Unmarshal([]byte(body), &res); err != nil {
						parseErr = err
					} else {
						parsed = true
					}
				}
			}
			if !parsed {
				if parseErr != nil {
					lastErr = fmt.Errorf("pod/%s (%s): parse local backfill result: %w", name, subsystemAtom, parseErr)
				} else {
					lastErr = fmt.Errorf("pod/%s (%s): missing COMMA_GROUP_MARKERS_LOCAL_RESULT in output: %s", name, subsystemAtom, strings.TrimSpace(string(out)))
				}
				break
			}
			if !res.Owner {
				break
			}
			droveAny = true
			if res.Done {
				return true, nil
			}
		}
	}
	return droveAny, lastErr
}

type cmftPodProbeSummary struct {
	verified          []string
	legacyPod         string
	sawCommaProduct   bool
	sawBridgeForTeams bool
	declaredRoles     map[string]bool
}

func (p KubectlPlatform) listServingCommaPods(ctx context.Context) ([]string, error) {
	raw, err := p.Kubectl.Run(ctx, nil, "-n", p.Spec.Namespace, "get", "pods", "-o", "json")
	if err != nil {
		return nil, fmt.Errorf("list pods for CMFT protocol verification: %w", err)
	}
	var podList struct {
		Items []struct {
			Metadata struct {
				Name              string  `json:"name"`
				DeletionTimestamp *string `json:"deletionTimestamp"`
			} `json:"metadata"`
			Spec struct {
				Containers []struct {
					Name string `json:"name"`
				} `json:"containers"`
			} `json:"spec"`
			Status struct {
				Phase      string `json:"phase"`
				Conditions []struct {
					Type   string `json:"type"`
					Status string `json:"status"`
				} `json:"conditions"`
			} `json:"status"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &podList); err != nil {
		return nil, fmt.Errorf("parse pods for CMFT protocol verification: %w", err)
	}
	var names []string
	for _, pod := range podList.Items {
		if pod.Metadata.Name == "" || pod.Metadata.DeletionTimestamp != nil {
			continue
		}
		if pod.Status.Phase == "Succeeded" || pod.Status.Phase == "Failed" {
			continue
		}
		hasComma := false
		for _, c := range pod.Spec.Containers {
			if c.Name == "comma" {
				hasComma = true
				break
			}
		}
		if !hasComma {
			continue
		}
		ready := false
		for _, cond := range pod.Status.Conditions {
			if cond.Type == "Ready" && cond.Status == "True" {
				ready = true
				break
			}
		}
		if pod.Status.Phase != "Running" || !ready {
			return nil, fmt.Errorf("pod/%s is not Ready (phase=%s); cannot activate CMFT generation protocol", pod.Metadata.Name, pod.Status.Phase)
		}
		names = append(names, pod.Metadata.Name)
	}
	return names, nil
}

func isLegacyProtocolProbeFailure(out []byte, runErr error) bool {
	msg := string(out)
	if runErr != nil {
		msg += " " + runErr.Error()
	}
	return strings.Contains(msg, "UndefinedFunctionError") ||
		strings.Contains(msg, "is undefined or private")
}

func (p KubectlPlatform) probeServingCmftPods(ctx context.Context, allowLegacy bool) (cmftPodProbeSummary, error) {
	pods, err := p.listServingCommaPods(ctx)
	if err != nil {
		return cmftPodProbeSummary{}, err
	}
	summary := cmftPodProbeSummary{declaredRoles: map[string]bool{}}
	for _, name := range pods {
		out, runErr := p.Kubectl.Run(ctx, nil,
			"-n", p.Spec.Namespace, "exec", "pod/"+name, "-c", "comma", "--",
			"bin/comma", "rpc", "Comma.Release.cmft_generation_protocol_probe_rpc()")
		if runErr != nil {
			if allowLegacy && isLegacyProtocolProbeFailure(out, runErr) {
				summary.legacyPod = name
				return summary, nil
			}
			return summary, fmt.Errorf("pod/%s failed CMFT protocol probe (legacy writer still serving?): %w: %s",
				name, runErr, strings.TrimSpace(string(out)))
		}
		var probe struct {
			Supported          bool     `json:"supported"`
			CommaProduct       bool     `json:"comma_product"`
			BridgeForTeams     bool     `json:"bridge_for_teams"`
			DeployedSubsystems []string `json:"deployed_subsystems"`
		}
		parsed := false
		for _, line := range strings.Split(string(out), "\n") {
			if body, ok := strings.CutPrefix(line, "COMMA_CMFT_PROTOCOL_PROBE:"); ok {
				if err := json.Unmarshal([]byte(body), &probe); err != nil {
					return summary, fmt.Errorf("pod/%s parse CMFT protocol probe: %w", name, err)
				}
				parsed = true
			}
		}
		if !parsed || !probe.Supported {
			if allowLegacy && parsed && !probe.Supported {
				summary.legacyPod = name
				return summary, nil
			}
			return summary, fmt.Errorf("pod/%s does not support CMFT generation protocol v1", name)
		}
		if probe.CommaProduct {
			summary.sawCommaProduct = true
		}
		if probe.BridgeForTeams {
			summary.sawBridgeForTeams = true
		}
		for _, sub := range probe.DeployedSubsystems {
			if sub != "" {
				summary.declaredRoles[sub] = true
			}
		}
		summary.verified = append(summary.verified, name)
	}
	if len(summary.verified) == 0 {
		return summary, errors.New("no serving comma pods found to verify CMFT generation protocol")
	}
	if len(summary.declaredRoles) > 0 {
		if summary.declaredRoles["comma_product"] && !summary.sawCommaProduct {
			return summary, errors.New("declared comma_product role is absent among Ready comma pods; cannot activate CMFT generation protocol")
		}
		if summary.declaredRoles["bridge_for_teams"] && !summary.sawBridgeForTeams {
			return summary, errors.New("declared bridge_for_teams role is absent among Ready comma pods; cannot activate CMFT generation protocol")
		}
	} else if !summary.sawCommaProduct && !summary.sawBridgeForTeams {
		return summary, errors.New("no serving comma_product or bridge_for_teams role found among Ready comma pods; cannot activate CMFT generation protocol")
	}
	return summary, nil
}

func (p KubectlPlatform) activateCmftGenerationProtocolOn(ctx context.Context, targetPod string, verified []string, ignoreBackfillIncomplete bool) error {
	var quoted []string
	for _, w := range verified {
		quoted = append(quoted, fmt.Sprintf("%q", w))
	}
	activateExpr := fmt.Sprintf("Comma.Release.activate_cmft_generation_protocol_rpc([%s])", strings.Join(quoted, ", "))
	out, runErr := p.Kubectl.Run(ctx, nil,
		"-n", p.Spec.Namespace, "exec", "pod/"+targetPod, "-c", "comma", "--",
		"bin/comma", "rpc", activateExpr)
	if runErr != nil {
		if ignoreBackfillIncomplete && strings.Contains(string(out), "bft_backfill_incomplete") {
			return nil
		}
		return fmt.Errorf("activate CMFT generation protocol on pod/%s: %w: %s", targetPod, runErr, strings.TrimSpace(string(out)))
	}
	var act struct {
		Activated          bool `json:"activated"`
		SkippedNotDeployed bool `json:"skipped_not_deployed"`
	}
	parsed := false
	for _, line := range strings.Split(string(out), "\n") {
		if body, ok := strings.CutPrefix(line, "COMMA_CMFT_PROTOCOL_ACTIVATE:"); ok {
			if err := json.Unmarshal([]byte(body), &act); err != nil {
				return fmt.Errorf("parse CMFT protocol activate response: %w", err)
			}
			parsed = true
		}
	}
	if !parsed || (!act.Activated && !act.SkippedNotDeployed) {
		return fmt.Errorf("CMFT generation protocol activation did not succeed: %s", strings.TrimSpace(string(out)))
	}
	return nil
}

func preferredCmftRpcPod(verified []string) string {
	for _, name := range verified {
		if name == "comma-0" {
			return name
		}
	}
	if len(verified) > 0 {
		return verified[0]
	}
	return "comma-0"
}

// verifyAndActivateCmftGenerationProtocol verifies that EVERY non-terminating,
// non-terminal pod running the "comma" container in the target namespace is
// Running+Ready, covers all declared product roles, and exports the v1
// generation-stamped CMFT protocol before opening `cmft_generation_protocol_v1`.
func (p KubectlPlatform) verifyAndActivateCmftGenerationProtocol(ctx context.Context) error {
	summary, err := p.probeServingCmftPods(ctx, false)
	if err != nil {
		return err
	}
	return p.activateCmftGenerationProtocolOn(ctx, preferredCmftRpcPod(summary.verified), summary.verified, false)
}

// reconcileCmftProtocolAfterRestore re-probes serving pods after a non-maintenance
// Helm rollback succeeds. If the restored snapshot still supports protocol v1 on
// every serving pod and covers all declared roles, it re-activates the gate so
// healthy v1 snapshots do not remain stuck in `:cmft_rollout_pending`. If any
// restored pod is pre-v1 (legacy), the gate stays closed.
func (p KubectlPlatform) reconcileCmftProtocolAfterRestore(ctx context.Context) error {
	if p.Kubectl == nil {
		return nil
	}
	summary, err := p.probeServingCmftPods(ctx, true)
	if err != nil {
		return err
	}
	if summary.legacyPod != "" {
		return nil
	}
	if len(summary.declaredRoles) > 0 && !summary.declaredRoles["bridge_for_teams"] {
		return nil
	}
	return p.activateCmftGenerationProtocolOn(ctx, preferredCmftRpcPod(summary.verified), summary.verified, true)
}

// deactivateCmftGenerationProtocol closes `cmft_generation_protocol_v1` prior
// to a Helm rollback so rolled-back legacy Comma writers cannot serve traffic
// with an open generation gate. Enumerates ALL non-terminating serving comma
// pods (never relying solely on pod/comma-0) and requires confirmed
// `{"activated":false}` proof unless zero serving comma pods exist or EVERY
// Ready comma pod is pre-v1 (UndefinedFunctionError).
func (p KubectlPlatform) deactivateCmftGenerationProtocol(ctx context.Context) error {
	if p.Kubectl == nil {
		return nil
	}
	raw, err := p.Kubectl.Run(ctx, nil, "-n", p.Spec.Namespace, "get", "pods", "-o", "json")
	if err != nil {
		return fmt.Errorf("list pods for CMFT protocol deactivation: %w", err)
	}
	var podList struct {
		Items []struct {
			Metadata struct {
				Name              string  `json:"name"`
				DeletionTimestamp *string `json:"deletionTimestamp"`
			} `json:"metadata"`
			Spec struct {
				Containers []struct {
					Name string `json:"name"`
				} `json:"containers"`
			} `json:"spec"`
			Status struct {
				Phase      string `json:"phase"`
				Conditions []struct {
					Type   string `json:"type"`
					Status string `json:"status"`
				} `json:"conditions"`
			} `json:"status"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &podList); err != nil {
		return fmt.Errorf("parse pods for CMFT protocol deactivation: %w", err)
	}
	var readyPods []string
	var unreadyRunningPods []string
	var totalServing int
	for _, pod := range podList.Items {
		if pod.Metadata.Name == "" || pod.Metadata.DeletionTimestamp != nil {
			continue
		}
		if pod.Status.Phase == "Succeeded" || pod.Status.Phase == "Failed" {
			continue
		}
		hasComma := false
		for _, c := range pod.Spec.Containers {
			if c.Name == "comma" {
				hasComma = true
				break
			}
		}
		if !hasComma {
			continue
		}
		totalServing++
		if pod.Status.Phase != "Running" {
			continue
		}
		ready := false
		for _, cond := range pod.Status.Conditions {
			if cond.Type == "Ready" && cond.Status == "True" {
				ready = true
				break
			}
		}
		if ready {
			if pod.Metadata.Name == "comma-0" {
				readyPods = append([]string{"comma-0"}, readyPods...)
			} else {
				readyPods = append(readyPods, pod.Metadata.Name)
			}
		} else {
			if pod.Metadata.Name == "comma-0" {
				unreadyRunningPods = append([]string{"comma-0"}, unreadyRunningPods...)
			} else {
				unreadyRunningPods = append(unreadyRunningPods, pod.Metadata.Name)
			}
		}
	}
	if totalServing == 0 {
		// No serving comma pods exist at all (e.g. already scaled to maintenance).
		return nil
	}
	candidates := append(readyPods, unreadyRunningPods...)
	if len(candidates) == 0 {
		return fmt.Errorf("found %d serving comma pod(s) but none are Running to confirm CMFT protocol deactivation", totalServing)
	}
	legacyCount := 0
	var lastErr error
	for _, podName := range candidates {
		out, runErr := p.Kubectl.Run(ctx, nil,
			"-n", p.Spec.Namespace, "exec", "pod/"+podName, "-c", "comma", "--",
			"bin/comma", "rpc", "Comma.Release.deactivate_cmft_generation_protocol_rpc()")
		if runErr != nil {
			if isLegacyProtocolProbeFailure(out, runErr) {
				legacyCount++
				continue
			}
			lastErr = fmt.Errorf("deactivate CMFT generation protocol on pod/%s: %w: %s", podName, runErr, strings.TrimSpace(string(out)))
			continue
		}
		var res struct {
			Activated *bool `json:"activated"`
		}
		confirmed := false
		for _, line := range strings.Split(string(out), "\n") {
			if body, ok := strings.CutPrefix(line, "COMMA_CMFT_PROTOCOL_DEACTIVATE:"); ok {
				if err := json.Unmarshal([]byte(body), &res); err != nil {
					lastErr = fmt.Errorf("pod/%s parse CMFT protocol deactivate response: %w", podName, err)
					break
				}
				if res.Activated != nil && !*res.Activated {
					confirmed = true
					break
				}
			}
		}
		if confirmed {
			return nil
		}
		if lastErr == nil {
			lastErr = fmt.Errorf("pod/%s did not confirm activated=false: %s", podName, strings.TrimSpace(string(out)))
		}
	}
	if legacyCount == len(candidates) {
		return nil
	}
	if lastErr != nil {
		return lastErr
	}
	return errors.New("CMFT generation protocol deactivation could not be confirmed on any Running comma pod")
}
