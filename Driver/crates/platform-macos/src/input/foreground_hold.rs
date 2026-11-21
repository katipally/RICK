// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! The app a computer turn keeps frontmost, and the user's own app to put back
//! when the turn ends.
//!
//! Restoring the user's app after every foreground action makes the target
//! flicker, leaves it dimmed with no caret between actions, and re-activating it
//! resets an Electron caret. So the first foreground action fronts its target
//! and the target stays in front; only the session end restores. This is the
//! bookkeeping, kept free of WindowServer calls so it can be tested.

use libc::pid_t;

pub type Psn = [u8; 8];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Front {
    pub pid: pid_t,
    pub psn: Psn,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Entry {
    /// Nothing was held: the front app is now the one to restore.
    Fresh,
    /// The target is already held and still in front.
    Held,
    /// The held app was in front and a different target takes over.
    Switch,
}

#[derive(Debug, Default)]
pub struct Hold {
    held: Option<Held>,
}

#[derive(Debug)]
struct Held {
    target: pid_t,
    restore: Option<Front>,
}

impl Hold {
    pub const fn new() -> Self {
        Self { held: None }
    }

    /// Record that `target` is about to be fronted while `front` is in front.
    /// A front app other than the held one means the user switched apps: the
    /// hold is dropped, and their app is the one to restore.
    pub fn enter(&mut self, target: pid_t, front: Option<Front>) -> Entry {
        let previous = self.held.take();
        let ours = |held: &Held| front.is_none_or(|front| front.pid == held.target);
        let (entry, restore) = match previous {
            Some(held) if ours(&held) => {
                let entry = if held.target == target {
                    Entry::Held
                } else {
                    Entry::Switch
                };
                (entry, held.restore)
            }
            previous => (
                Entry::Fresh,
                front
                    .filter(|front| !crate::apps::is_own_pid(front.pid))
                    .or(previous.and_then(|held| held.restore)),
            ),
        };
        self.held = Some(Held { target, restore });
        entry
    }

    /// Whether `target` is held and in front.
    pub fn is_held_for(&self, target: pid_t, front: Option<Front>) -> bool {
        self.held.as_ref().is_some_and(|held| {
            held.target == target && front.is_some_and(|front| front.pid == target)
        })
    }

    /// End the hold. The app to put back, when the held target is still in
    /// front and the user's app is not already, never Rick itself.
    pub fn release(&mut self, front: Option<Front>) -> Option<Psn> {
        let held = self.held.take()?;
        let front = front?;
        let restore = held.restore?;
        (front.pid == held.target
            && restore.pid != front.pid
            && !crate::apps::is_own_pid(restore.pid))
        .then_some(restore.psn)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FINDER: Front = front(100);
    const NOTION: Front = front(200);
    const MAIL: Front = front(300);

    const fn front(pid: pid_t) -> Front {
        Front {
            pid,
            psn: [pid as u8; 8],
        }
    }

    fn own() -> Front {
        front(std::process::id() as pid_t)
    }

    #[test]
    fn first_action_holds_the_target_and_remembers_the_users_app() {
        let mut hold = Hold::default();
        assert_eq!(hold.enter(200, Some(FINDER)), Entry::Fresh);
        assert!(hold.is_held_for(200, Some(NOTION)));
        assert!(!hold.is_held_for(200, Some(FINDER)));
        assert!(!hold.is_held_for(300, Some(NOTION)));
        assert_eq!(hold.release(Some(NOTION)), Some(FINDER.psn));
    }

    #[test]
    fn later_actions_on_the_target_keep_the_original_restore() {
        let mut hold = Hold::default();
        hold.enter(200, Some(FINDER));
        assert_eq!(hold.enter(200, Some(NOTION)), Entry::Held);
        assert_eq!(hold.enter(200, Some(NOTION)), Entry::Held);
        assert_eq!(hold.release(Some(NOTION)), Some(FINDER.psn));
    }

    #[test]
    fn switching_target_keeps_the_original_restore() {
        let mut hold = Hold::default();
        hold.enter(200, Some(FINDER));
        assert_eq!(hold.enter(300, Some(NOTION)), Entry::Switch);
        assert!(hold.is_held_for(300, Some(MAIL)));
        assert!(!hold.is_held_for(200, Some(NOTION)));
        assert_eq!(hold.release(Some(MAIL)), Some(FINDER.psn));
    }

    #[test]
    fn user_takeover_drops_the_hold_and_restores_to_their_app() {
        let mut hold = Hold::default();
        hold.enter(200, Some(FINDER));
        assert_eq!(hold.enter(200, Some(MAIL)), Entry::Fresh);
        assert_eq!(hold.release(Some(NOTION)), Some(MAIL.psn));
    }

    #[test]
    fn takeover_before_the_end_restores_nothing() {
        let mut hold = Hold::default();
        hold.enter(200, Some(FINDER));
        assert_eq!(hold.release(Some(MAIL)), None);
        assert_eq!(hold.release(Some(NOTION)), None, "release is once");
    }

    #[test]
    fn never_restores_to_rick() {
        let mut hold = Hold::default();
        hold.enter(200, Some(own()));
        assert_eq!(hold.release(Some(NOTION)), None);

        hold.enter(200, Some(FINDER));
        assert_eq!(hold.enter(200, Some(own())), Entry::Fresh);
        assert_eq!(
            hold.release(Some(NOTION)),
            Some(FINDER.psn),
            "switching to Rick is not a new app to restore"
        );
    }

    #[test]
    fn target_that_was_already_in_front_needs_no_restore() {
        let mut hold = Hold::default();
        hold.enter(200, Some(NOTION));
        assert_eq!(hold.release(Some(NOTION)), None);
    }

    #[test]
    fn unreadable_front_keeps_the_hold() {
        let mut hold = Hold::default();
        hold.enter(200, Some(FINDER));
        assert_eq!(hold.enter(200, None), Entry::Held);
        assert_eq!(hold.release(None), None);
        assert_eq!(hold.release(Some(NOTION)), None, "release ended the hold");
    }
}
