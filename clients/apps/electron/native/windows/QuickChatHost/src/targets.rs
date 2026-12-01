//! Where Quick Chat's sends go when the account has several workspaces (macOS's QuickChatTargets). Each Quick Chat
//! starts at the one the app works in (Main's `target`); a click on the target or Tab chooses the next, for its sends
//! only: the app's own workspace stays as it is. With one workspace nothing is shown or chosen. While the team
//! workspace the app worked in is gone (`lost`), the target names it and nothing is sent until the person chooses
//! another: the words stay as they are.

use serde::Deserialize;

/// A workspace a send can go to, by the name Main gives it.
#[derive(Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Target {
    pub id: String,
    pub label: String,
}

/// The team workspace the app worked in, gone: the target's name for it, and what Return says.
#[derive(Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Lost {
    pub label: String,
    pub message: String,
}

#[derive(Default, Debug)]
pub struct Targets {
    lost: Option<Lost>,
    items: Vec<Target>,
    /// The one the app works in; none while none can take a send.
    fallback: Option<String>,
    /// The one this Quick Chat sends to.
    selected: Option<String>,
}

impl Targets {
    /// Whether Quick Chat shows its target: the account has several workspaces.
    pub fn shown(&self) -> bool {
        self.items.len() > 1 || self.lost.is_some()
    }

    /// Return sends nothing: the app's workspace is gone and no other is chosen. What to say instead.
    pub fn blocked(&self) -> Option<&str> {
        match (&self.lost, &self.selected) {
            (Some(lost), None) => Some(lost.message.as_str()),
            _ => None,
        }
    }

    pub fn selected(&self) -> Option<&str> {
        self.selected.as_deref()
    }

    /// The selected one's name, while shown.
    pub fn label(&self) -> Option<&str> {
        if !self.shown() {
            return None;
        }
        let Some(selected) = self.selected.as_deref() else {
            return self.lost.as_ref().map(|lost| lost.label.as_str());
        };
        self.items.iter().find(|item| item.id == selected).map(|item| item.label.as_str())
    }

    /// Main's list changed. A choice the list still has stays; any other falls back to Main's target.
    pub fn update(&mut self, items: Vec<Target>, target: Option<String>, lost: Option<Lost>) {
        self.lost = lost;
        self.fallback = target.filter(|id| items.iter().any(|item| &item.id == id));
        self.items = items;
        let kept = self.selected.as_ref().is_some_and(|id| self.items.iter().any(|item| &item.id == id));
        if !kept {
            self.selected = self.fallback.clone();
        }
    }

    /// A new Quick Chat starts at the one the app works in.
    pub fn reset(&mut self) {
        self.selected = self.fallback.clone();
    }

    /// A click on the target or Tab: the next workspace, round to the first.
    pub fn next(&mut self) {
        if !self.shown() || self.items.is_empty() {
            return;
        }
        let index = self
            .selected
            .as_ref()
            .and_then(|id| self.items.iter().position(|item| &item.id == id))
            .map_or(0, |index| index + 1);
        self.selected = Some(self.items[index % self.items.len()].id.clone());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn items() -> Vec<Target> {
        vec![
            Target { id: "own".into(), label: "Personal".into() },
            Target { id: "team".into(), label: "Acme".into() },
        ]
    }

    #[test]
    fn tab_chooses_the_next_for_this_quick_chat_only() {
        let mut targets = Targets::default();
        targets.update(items(), Some("own".into()), None);
        assert_eq!(targets.label(), Some("Personal"));
        targets.next();
        assert_eq!(targets.selected(), Some("team"));
        targets.next();
        assert_eq!(targets.selected(), Some("own"));
        targets.next();
        targets.reset();
        assert_eq!(targets.selected(), Some("own"));
    }

    #[test]
    fn one_workspace_shows_nothing_and_a_gone_choice_falls_back() {
        let mut targets = Targets::default();
        targets.update(items()[..1].to_vec(), Some("own".into()), None);
        assert!(!targets.shown());
        assert_eq!(targets.label(), None);
        targets.update(items(), Some("own".into()), None);
        targets.next();
        targets.update(items()[..1].to_vec(), None, None);
        assert_eq!(targets.selected(), None);
    }

    #[test]
    fn a_gone_workspace_blocks_sending_until_another_is_chosen() {
        let mut targets = Targets::default();
        let lost = Lost { label: "Acme · Unavailable".into(), message: "Choose another".into() };
        targets.update(items()[..1].to_vec(), None, Some(lost));
        targets.reset();
        assert_eq!(targets.blocked(), Some("Choose another"));
        assert_eq!(targets.label(), Some("Acme · Unavailable"));
        targets.next();
        assert_eq!(targets.blocked(), None);
        assert_eq!(targets.selected(), Some("own"));
        targets.reset();
        assert!(targets.blocked().is_some());
    }
}
