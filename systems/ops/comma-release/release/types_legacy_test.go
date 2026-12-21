package release

import (
	"context"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestPlanRejectsPendingLegacyMigrationInsteadOfEnteringExclusiveMode(t *testing.T) {
	plan := testPlan(t, ModeOnline)
	plan.RequiredMode = Mode("blocked_legacy")
	plan.PendingIDs = []string{"salix-legacy"}
	plan.PendingSteps = []MigrationStepV2{testMigrationStep("salix-legacy", "legacy")}

	err := plan.Validate()
	if err == nil || !strings.Contains(err.Error(), "automatic zero-replica cutover is forbidden") {
		t.Fatalf("expected explicit legacy-migration rejection, got %v", err)
	}
}

func TestPlanAllowsOnlineExpandStepThatFailsClosedForOldRuntime(t *testing.T) {
	plan := testPlan(t, ModeOnline)
	step := testMigrationStep("salix-online-fail-closed", "expand")
	step.Compatibility["oldRuntimeRead"] = false
	step.Compatibility["oldRuntimeWrite"] = false
	plan.PendingIDs = []string{step.ID}
	plan.PendingSteps = []MigrationStepV2{step}

	if err := plan.Validate(); err != nil {
		t.Fatalf("online expand step should permit bounded mixed-version failure: %v", err)
	}
}

func TestPlanRejectsIncompatibleLocalSeedStep(t *testing.T) {
	plan := testPlan(t, ModeOnline)
	step := testMigrationStep("comma-incompatible-local-seed", "local_seed")
	step.Compatibility["oldRuntimeWrite"] = false
	plan.PendingIDs = []string{step.ID}
	plan.PendingSteps = []MigrationStepV2{step}

	err := plan.Validate()
	if err == nil || !strings.Contains(err.Error(), "local_seed") {
		t.Fatalf("incompatible local seed step must fail validation, got %v", err)
	}
}

func TestBlockedLegacyPlanCannotReachMigrationOrWorkloadMutation(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		plan := testPlan(t, ModeOnline)
		plan.RequiredMode = Mode("blocked_legacy")
		plan.PendingIDs = []string{"salix-legacy"}
		plan.PendingSteps = []MigrationStepV2{testMigrationStep("salix-legacy", "legacy")}

		store := &memoryStore{}
		platform := &fakePlatform{plan: plan}
		engine := Engine{Store: store, Platform: platform, Now: time.Now}

		_, err := engine.Prepare(context.Background(), "staging", "legacy", "image", []byte("bundle"))
		if err == nil || !strings.Contains(err.Error(), "automatic zero-replica cutover is forbidden") {
			t.Fatalf("expected plan-stage legacy rejection, got %v", err)
		}
		if platform.quiesced || platform.applied || platform.verified || len(platform.jobs) != 0 {
			t.Fatalf("blocked legacy plan mutated the serving path: platform=%#v", platform)
		}
		if !store.exists || store.record.State.Phase != PhasePrepared {
			t.Fatalf("expected only a failed prepared release claim, got %#v", store.record.State)
		}
	})
}

func TestPlanAcceptsOwnerClassifiedBackupRequirement(t *testing.T) {
	for _, backup := range []bool{false, true} {
		plan := testPlan(t, ModeOnline)
		step := testMigrationStep("salix-retired-projection", "expand")
		step.Safety.Destructive = true
		step.Safety.BackupRequired = backup
		plan.PendingIDs = []string{step.ID}
		plan.PendingSteps = []MigrationStepV2{step}
		if err := plan.Validate(); err != nil {
			t.Fatalf("explicit backup requirement %t rejected: %v", backup, err)
		}
		if plan.PendingSteps[0].Safety.BackupRequired != backup {
			t.Fatal("plan changed the owner's backup requirement")
		}
	}
}
