//! Which Profiles serve a request, best first: Salix's AccountPool tries them in this order, a station starts a session
//! on the first.
//!
//! Only Profiles that serve the model qualify (not turned off for it; among the ones they list, when they list any). Of
//! those, one that is turned off, cannot sign in or was refused, ran into its allowance since it was read, or has a
//! window used up that has not refilled (a window of one model counts for that model only) is passed over, unless its
//! owner lets it spend the plan's credits and the plan has some. The rest go in this order:
//! 1. one a provider asked to wait goes after the others, the soonest free first;
//! 2. then one that would spend credits goes after every one that still has its allowance;
//! 3. then a free-tier plan goes after paid plans that still have allowance;
//! 4. one whose short window (a day or less) is nearly full goes last of those, as a session sent there would soon run
//!    into it;
//! 5. one whose long window (over a day) refills within a day, with some left, goes first, as what is left then is lost;
//! 6. then the one that has to spend fastest not to lose any (left × window length ÷ time to refill);
//! 7. then the one running fewer sessions, then the one picked least recently, then as given.
//!
//! A window whose refill is due counts as whole again, however long ago the allowance was read.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

use crate::model::{Profile, Status, Window, same_model};
use crate::runtime::{Runtime, runtimes};

const DAY_MS: i64 = 24 * 60 * 60 * 1000;
/// A short window this full puts its Profile last.
const CROWDED_PERCENT: f64 = 80.0;

/// What the caller knows of a Profile beyond the Profile itself.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Signals {
    /// Sessions running on it.
    #[serde(default)]
    pub load: u32,
    /// When it was last chosen (ms since the epoch; 0: never).
    #[serde(default)]
    pub last_picked: i64,
    /// A turn or request on it ran into its allowance since the allowance was read.
    #[serde(default)]
    pub spent: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Request {
    /// The model asked for; none: each Profile's own default.
    #[serde(default)]
    pub model: Option<String>,
    /// The id the provider is asked for it by, where it differs (a catalog model routed to a provider's own id): what a
    /// window of one model is matched against. None: `model`.
    #[serde(default)]
    pub provider_model: Option<String>,
    /// The runtime it runs in (a station's); none: any.
    #[serde(default)]
    pub runtime: Option<Runtime>,
    /// The model must be one a Profile serves. Otherwise (a binding made before models were chosen) Profiles that serve
    /// it come first, and without any every Profile serves.
    #[serde(default = "yes")]
    pub strict: bool,
    /// When nothing usable serves it, still give the ones that serve it (a station: the failure shows in the session).
    #[serde(default)]
    pub keep_unusable: bool,
    /// Now (ms since the epoch).
    pub now: i64,
    /// By Profile id.
    #[serde(default)]
    pub signals: BTreeMap<String, Signals>,
}

fn yes() -> bool {
    true
}

/// Whether a Profile serves a model (none: its own default).
pub fn serves(profile: &Profile, model: Option<&str>) -> bool {
    serves_model(profile, model, None)
}

/// Whether a Profile serves a request's model: `disabled_models` is matched against the catalog
/// `model` (and `provider_model` if given), while `profile.models` is matched against
/// `provider_model` (falling back to `model` when no separate provider id is given).
pub fn serves_model(profile: &Profile, model: Option<&str>, provider_model: Option<&str>) -> bool {
    let Some(target) = provider_model.or(model) else {
        return true;
    };
    if let Some(catalog) = model {
        if profile.disabled_models.iter().any(|m| same_model(m, catalog)) {
            return false;
        }
    }
    if let Some(pm) = provider_model {
        if profile.disabled_models.iter().any(|m| same_model(m, pm)) {
            return false;
        }
    }
    profile
        .models
        .as_ref()
        .is_none_or(|listed| listed.iter().any(|m| same_model(m, target)))
}

/// Whether a window counts for this model: a window of one model family counts for its models, as `gpt-5` for
/// `gpt-5-codex`.
fn counts_for(window: &Window, model: Option<&str>) -> bool {
    match (&window.model, model) {
        (None, _) => true,
        (Some(w), _) if w.is_empty() => true,
        (Some(_), None) => false,
        (Some(w), Some(m)) => m.to_lowercase().contains(&w.to_lowercase()),
    }
}

/// Whether a Profile can run this model now.
pub fn usable(profile: &Profile, signals: &Signals, model: Option<&str>, now: i64) -> bool {
    if profile.disabled || signals.spent || matches!(profile.status, Status::Login | Status::Failed) {
        return false;
    }
    used_up(profile, model, now).next().is_none() || on_credits(profile)
}

/// Whether a Profile whose windows are used up may go on, paid by its plan's credits: its owner lets it, and the plan
/// last said it has some.
fn on_credits(profile: &Profile) -> bool {
    profile.use_credits
        && profile
            .quota
            .as_ref()
            .and_then(|q| q.credits.as_ref())
            .is_some_and(|c| c.has_credits || c.unlimited)
}

/// Whether serving this model now would spend a Profile's credits rather than its allowance.
fn spends_credits(profile: &Profile, model: Option<&str>, now: i64) -> bool {
    used_up(profile, model, now).next().is_some() && on_credits(profile)
}

/// Whether a Profile is on a free-tier plan.
fn free_plan(profile: &Profile) -> bool {
    profile
        .quota
        .as_ref()
        .and_then(|q| q.plan_type.as_deref())
        .is_some_and(|t| t.trim().eq_ignore_ascii_case("free"))
}

/// The windows used up for this model that have not refilled.
fn used_up<'a>(profile: &'a Profile, model: Option<&'a str>, now: i64) -> impl Iterator<Item = &'a Window> + 'a {
    let windows = profile.quota.as_ref().map(|q| q.windows.as_slice()).unwrap_or(&[]);
    windows
        .iter()
        .filter(move |w| w.used_percent >= 100.0 && w.resets_at.is_none_or(|at| at > now) && counts_for(w, model))
}

/// When a Profile's used-up windows for this model have all refilled (ms since the epoch): none when no window holds it
/// back, or one that does has no known refill.
pub fn refills_at(profile: &Profile, model: Option<&str>, now: i64) -> Option<i64> {
    used_up(profile, model, now).try_fold(None, |latest: Option<i64>, w| {
        w.resets_at.map(|at| Some(latest.map_or(at, |l| l.max(at))))
    })?
}

/// How a Profile's allowance ranks: whether its short windows are nearly full; whether a long window refills within a
/// day with some left; how fast it has to be spent not to lose any (1: evenly over the window; a window of unknown length
/// or refill counts as what it has left, evenly).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Urgency {
    pub crowded: bool,
    pub soon: bool,
    pub pace: f64,
}

/// The long windows (over a day) are what can be lost: the short ones refill again and again inside them, and only keep
/// a Profile from taking more now. One with no long window is weighed by the ones it has. Of several, the slowest
/// counts: the others cannot be spent faster than it lets. Only the windows that count for the model asked weigh (a
/// window of another model does not).
pub fn urgency(profile: &Profile, model: Option<&str>, now: i64) -> Urgency {
    // A window whose refill is due (an allowance read before it) is whole again: what it said of its use is past. Its
    // other words stay true however long ago they were read: when it refills, how long it is.
    let all: Vec<Window> = profile
        .quota
        .as_ref()
        .map(|q| {
            q.windows
                .iter()
                .filter(|w| counts_for(w, model))
                .map(|w| match w.resets_at {
                    Some(at) if at <= now => Window {
                        used_percent: 0.0,
                        resets_at: None,
                        ..w.clone()
                    },
                    _ => w.clone(),
                })
                .collect()
        })
        .unwrap_or_default();
    let used = if all.is_empty() {
        50.0
    } else {
        all.iter().map(|w| w.used_percent).fold(f64::MIN, f64::max)
    };
    let windows: Vec<&Window> = all.iter().filter(|w| w.minutes.is_some_and(|m| m > 0)).collect();
    let length = |w: &Window| w.minutes.unwrap_or(0) * 60_000;
    let long: Vec<&Window> = windows.iter().copied().filter(|w| length(w) > DAY_MS).collect();
    let short: Vec<&Window> = windows.iter().copied().filter(|w| length(w) <= DAY_MS).collect();
    let crowded = !long.is_empty() && short.iter().any(|w| w.used_percent >= CROWDED_PERCENT);
    let weighed: Vec<&Window> = (if long.is_empty() { &short } else { &long })
        .iter()
        .copied()
        .filter(|w| w.resets_at.is_some())
        .collect();
    if weighed.is_empty() {
        return Urgency {
            crowded,
            soon: false,
            pace: (100.0 - used) / 100.0,
        };
    }
    let (mut pace, mut soon) = (f64::MAX, false);
    for w in weighed {
        let left = (100.0 - w.used_percent).max(0.0) / 100.0;
        let len = length(w) as f64;
        let resets = w.resets_at.unwrap_or(now);
        let remaining = len.min(((resets - now).max(1)) as f64);
        let this = left * len / remaining;
        if this < pace {
            pace = this;
            soon = !long.is_empty() && left > 0.0 && resets > now && resets - now <= DAY_MS;
        }
    }
    Urgency { crowded, soon, pace }
}

/// The Profiles that serve a request, best first (their ids). An error when the request is strict and none serves its
/// model.
pub fn rank(profiles: &[Profile], request: &Request) -> Result<Vec<String>, String> {
    let model = request.model.as_deref();
    let none = Signals::default();
    let signals = |p: &Profile| request.signals.get(&p.id).unwrap_or(&none);
    let candidates: Vec<(usize, &Profile)> = profiles
        .iter()
        .enumerate()
        .filter(|(_, p)| request.runtime.is_none_or(|r| runtimes(p).contains(&r)))
        .collect();
    let provider_model = request.provider_model.as_deref();
    let mut serving: Vec<(usize, &Profile)> = candidates
        .iter()
        .copied()
        .filter(|(_, p)| serves_model(p, model, provider_model))
        .collect();
    if serving.is_empty() {
        if request.strict {
            return Err(format!(
                "no profile has {} enabled; enable it on a profile first",
                model.unwrap_or("")
            ));
        }
        serving = candidates;
    }
    let asked = request.provider_model.as_deref().or(model);
    let fit: Vec<(usize, &Profile)> = serving
        .iter()
        .copied()
        .filter(|(_, p)| usable(p, signals(p), asked, request.now))
        .collect();
    let mut pool = if fit.is_empty() && request.keep_unusable {
        serving
    } else {
        fit
    };
    let now = request.now;
    let cooling = |p: &Profile| p.cooldown_until.filter(|&until| until > now);
    pool.sort_by(|(ia, a), (ib, b)| {
        let (ua, ub) = (urgency(a, asked, now), urgency(b, asked, now));
        let (sa, sb) = (signals(a), signals(b));
        (cooling(a).is_some().cmp(&cooling(b).is_some()))
            .then(cooling(a).cmp(&cooling(b)))
            .then(spends_credits(a, asked, now).cmp(&spends_credits(b, asked, now)))
            .then(free_plan(a).cmp(&free_plan(b)))
            .then(ua.crowded.cmp(&ub.crowded))
            .then(ub.soon.cmp(&ua.soon))
            .then(ub.pace.partial_cmp(&ua.pace).unwrap_or(std::cmp::Ordering::Equal))
            .then(sa.load.cmp(&sb.load))
            .then(sa.last_picked.cmp(&sb.last_picked))
            .then(ia.cmp(ib))
    });
    Ok(pool.into_iter().map(|(_, p)| p.id.clone()).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Credential, Quota};

    const NOW: i64 = 1_800_000_000_000;
    const HOUR: i64 = 3_600_000;

    fn profile(id: &str) -> Profile {
        serde_json::from_value(serde_json::json!({"id": id, "source": "claude", "credential": "subscription", "runtime": "claude", "status": "ok"})).unwrap()
    }

    fn quota(windows: Vec<(f64, i64, i64)>) -> Option<Quota> {
        Some(Quota {
            windows: windows
                .into_iter()
                .map(|(used, minutes, resets)| Window {
                    used_percent: used,
                    minutes: Some(minutes),
                    resets_at: Some(resets),
                    ..Default::default()
                })
                .collect(),
            observed_at: Some(NOW),
            ..Default::default()
        })
    }

    fn request(model: Option<&str>) -> Request {
        Request {
            model: model.map(str::to_string),
            strict: true,
            now: NOW,
            ..Default::default()
        }
    }

    #[test]
    fn what_is_lost_soonest_is_spent_first_and_a_nearly_full_short_window_waits() {
        let mut a = profile("a");
        a.quota = quota(vec![(20.0, 300, NOW + HOUR), (40.0, 7 * 24 * 60, NOW + 5 * 24 * HOUR)]);
        let mut b = profile("b");
        // A week that refills within a day, with half of it left.
        b.quota = quota(vec![(10.0, 300, NOW + HOUR), (50.0, 7 * 24 * 60, NOW + 12 * HOUR)]);
        let mut c = profile("c");
        c.quota = quota(vec![(85.0, 300, NOW + HOUR), (10.0, 7 * 24 * 60, NOW + 12 * HOUR)]);
        assert_eq!(rank(&[a, b, c], &request(None)).unwrap(), ["b", "a", "c"]);
    }

    #[test]
    fn a_used_up_window_passes_a_profile_over_until_it_refills_and_a_familys_own_counts_for_its_models() {
        let mut a = profile("a");
        a.quota = quota(vec![(100.0, 300, NOW + HOUR)]);
        let b = profile("b");
        assert_eq!(rank(&[a.clone(), b.clone()], &request(None)).unwrap(), ["b"]);
        a.quota = quota(vec![(100.0, 300, NOW - 1)]);
        assert_eq!(rank(&[a.clone(), b.clone()], &request(None)).unwrap().len(), 2);
        a.quota = quota(vec![(100.0, 300, NOW + HOUR)]);
        a.quota.as_mut().unwrap().windows[0].model = Some("gpt-5".into());
        assert_eq!(rank(&[a.clone()], &request(Some("o3"))).unwrap(), ["a"]);
        assert!(rank(&[a], &request(Some("gpt-5-codex"))).unwrap().is_empty());
    }

    #[test]
    fn a_used_up_plan_whose_owner_lets_it_spend_credits_goes_on_after_the_ones_with_allowance() {
        let mut a = profile("a");
        a.quota = quota(vec![(100.0, 7 * 24 * 60, NOW + 5 * 24 * HOUR)]);
        a.quota.as_mut().unwrap().credits = Some(crate::quota::Credits {
            has_credits: true,
            unlimited: false,
            balance: Some("60470".into()),
        });
        let mut b = profile("b");
        b.quota = quota(vec![(90.0, 7 * 24 * 60, NOW + 5 * 24 * HOUR)]);
        // Credits alone do not spend: the owner has to let them.
        assert_eq!(rank(&[a.clone(), b.clone()], &request(None)).unwrap(), ["b"]);
        a.use_credits = true;
        assert_eq!(rank(&[a.clone(), b.clone()], &request(None)).unwrap(), ["b", "a"]);
        assert!(usable(&a, &Signals::default(), None, NOW));
        // One a provider asked to wait goes after it: the plan's credits serve now.
        let mut c = profile("c");
        c.cooldown_until = Some(NOW + HOUR);
        assert_eq!(
            rank(&[c.clone(), a.clone(), b.clone()], &request(None)).unwrap(),
            ["b", "a", "c"]
        );
        // None left: held back again until the window refills.
        a.quota.as_mut().unwrap().credits.as_mut().unwrap().has_credits = false;
        assert_eq!(rank(&[a, b], &request(None)).unwrap(), ["b"]);
    }

    #[test]
    fn a_profile_held_back_refills_when_its_last_used_up_window_for_the_model_does() {
        let mut a = profile("a");
        assert_eq!(refills_at(&a, None, NOW), None);
        a.quota = quota(vec![
            (100.0, 300, NOW + HOUR),
            (100.0, 10_080, NOW + 3 * HOUR),
            (40.0, 60, NOW + 5 * HOUR),
        ]);
        assert_eq!(refills_at(&a, None, NOW), Some(NOW + 3 * HOUR));
        assert_eq!(refills_at(&a, None, NOW + 2 * HOUR), Some(NOW + 3 * HOUR));
        assert_eq!(refills_at(&a, None, NOW + 4 * HOUR), None);
        a.quota.as_mut().unwrap().windows[1].model = Some("gpt-5".into());
        assert_eq!(refills_at(&a, Some("o3"), NOW), Some(NOW + HOUR));
        a.quota.as_mut().unwrap().windows[0].resets_at = None;
        assert_eq!(refills_at(&a, Some("o3"), NOW), None);
    }

    #[test]
    fn a_profile_asked_to_wait_goes_last_and_load_then_last_pick_decide_the_rest() {
        let mut a = profile("a");
        a.cooldown_until = Some(NOW + HOUR);
        let (b, c) = (profile("b"), profile("c"));
        let mut req = request(None);
        req.signals.insert(
            "b".into(),
            Signals {
                load: 2,
                ..Default::default()
            },
        );
        req.signals.insert(
            "c".into(),
            Signals {
                load: 1,
                last_picked: 5,
                ..Default::default()
            },
        );
        assert_eq!(rank(&[a, b, c], &req).unwrap(), ["c", "b", "a"]);
    }

    #[test]
    fn a_model_needs_a_profile_that_serves_it() {
        let mut a = profile("a");
        a.models = Some(vec!["claude-opus-5-5".into()]);
        let mut b = profile("b");
        b.disabled_models = vec!["anthropic/claude-opus-5-5".into()];
        let c = profile("c");
        assert_eq!(
            rank(&[a.clone(), b.clone(), c], &request(Some("claude-opus-5-5"))).unwrap(),
            ["a", "c"]
        );
        assert!(rank(&[b.clone()], &request(Some("claude-opus-5-5"))).is_err());
        let mut lenient = request(Some("claude-opus-5-5"));
        lenient.strict = false;
        assert_eq!(rank(&[b], &lenient).unwrap(), ["b"]);
    }

    #[test]
    fn nothing_usable_is_nothing_unless_the_caller_keeps_the_unusable() {
        let mut a = profile("a");
        a.status = Status::Login;
        assert!(rank(&[a.clone()], &request(None)).unwrap().is_empty());
        let mut keep = request(None);
        keep.keep_unusable = true;
        assert_eq!(rank(&[a], &keep).unwrap(), ["a"]);
    }

    #[test]
    fn a_runtime_takes_the_profiles_it_can_run() {
        let a = profile("a");
        let mut b = profile("b");
        b.source = "codex".into();
        b.runtime = Some(Runtime::Codex);
        b.credential = Credential::Subscription;
        let mut req = request(None);
        req.runtime = Some(Runtime::Codex);
        assert_eq!(rank(&[a, b], &req).unwrap(), ["b"]);
    }

    #[test]
    fn a_window_of_another_model_does_not_weigh() {
        let mut a = profile("a");
        a.quota = quota(vec![(95.0, 300, NOW + HOUR), (10.0, 7 * 24 * 60, NOW + 5 * 24 * HOUR)]);
        a.quota.as_mut().unwrap().windows[0].model = Some("gpt-5".into());
        assert!(!urgency(&a, Some("o3"), NOW).crowded);
        assert!(urgency(&a, Some("gpt-5-codex"), NOW).crowded);
    }

    #[test]
    fn a_window_whose_refill_is_due_is_whole_again() {
        let mut p = profile("p");
        p.quota = quota(vec![(90.0, 7 * 24 * 60, NOW - HOUR)]);
        p.quota.as_mut().unwrap().observed_at = Some(NOW - 3 * 24 * HOUR);
        let u = urgency(&p, None, NOW);
        assert_eq!((u.crowded, u.soon), (false, false));
        assert_eq!(u.pace, 1.0);
    }

    #[test]
    fn rank_matches_listed_against_provider_model_and_disabled_against_catalog_model() {
        let mut a = profile("a");
        a.models = Some(vec!["gpt-5.2-chat".into()]);
        let mut req = request(Some("gpt-5.2-chat-latest"));
        req.provider_model = Some("gpt-5.2-chat".into());
        assert_eq!(rank(&[a.clone()], &req).unwrap(), ["a"]);

        a.disabled_models = vec!["gpt-5.2-chat-latest".into()];
        assert!(rank(&[a], &req).is_err());
    }

    #[test]
    fn paid_plans_with_allowance_rank_before_free_plans() {
        let mut paid_weekly = profile("paid-weekly");
        paid_weekly.quota = quota(vec![(91.0, 7 * 24 * 60, NOW + 5 * 24 * HOUR)]);
        paid_weekly.quota.as_mut().unwrap().plan_type = Some("self_serve_business_prolite".into());

        let mut paid_crowded = profile("paid-crowded");
        paid_crowded.quota = quota(vec![(85.0, 300, NOW + HOUR), (40.0, 7 * 24 * 60, NOW + 5 * 24 * HOUR)]);
        paid_crowded.quota.as_mut().unwrap().plan_type = Some("pro".into());

        let mut free = profile("free");
        free.quota = Some(Quota {
            plan_type: Some("free".into()),
            observed_at: Some(NOW),
            ..Default::default()
        });

        assert_eq!(
            rank(&[free.clone(), paid_weekly.clone()], &request(None)).unwrap(),
            ["paid-weekly", "free"]
        );
        assert_eq!(
            rank(&[free.clone(), paid_crowded], &request(None)).unwrap(),
            ["paid-crowded", "free"]
        );
        assert_eq!(rank(&[free], &request(None)).unwrap(), ["free"]);
    }
}
