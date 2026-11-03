//! Persistent named wake-up timers. The agent schedules and cancels them
//! with tools; the run loop wakes at the earliest deadline. Storage is
//! `state/timers.json` (the Channels pattern: agent-owned single writer,
//! best-effort persistence), so timers survive restarts. Firing semantics:
//! a repeating timer keeps the phase set at creation (missed intervals are
//! skipped, not replayed), a one-shot is removed; whatever came due while
//! the service was down fires once, late, at the next start.

use crate::tg::timestamp;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Hard cap for delays and repeat intervals (~10 years): keeps `time +
/// repeat` arithmetic far from any overflow.
pub const MAX_SECS: u64 = 315_360_000;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Timer {
    pub name: String,
    /// Unix seconds (UTC) of the next firing.
    pub time: i64,
    /// Seconds between firings; 0 = one-shot.
    pub repeat_after: u64,
}

pub fn now() -> i64 {
    chrono::Utc::now().timestamp()
}

pub struct Timers {
    path: PathBuf,
    timers: Vec<Timer>,
}

impl Timers {
    pub fn load(state_dir: &Path) -> Self {
        Self {
            path: state_dir.join("timers.json"),
            timers: std::fs::read_to_string(state_dir.join("timers.json"))
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default(),
        }
    }

    fn save(&self) {
        if let Ok(line) = serde_json::to_string(&self.timers)
            && let Err(e) = std::fs::write(&self.path, line)
        {
            tracing::warn!(error = %e, "could not persist timers");
        }
    }

    pub fn is_empty(&self) -> bool {
        self.timers.is_empty()
    }

    pub fn len(&self) -> usize {
        self.timers.len()
    }

    /// Schedule (or reschedule, by the same name) a timer firing `delay_secs`
    /// after `now`.
    pub fn set(&mut self, now: i64, name: &str, delay_secs: u64, repeat_after: u64) -> (Timer, bool) {
        let timer = Timer { name: name.to_string(), time: now + delay_secs as i64, repeat_after };
        let replaced = match self.timers.iter_mut().find(|t| t.name == timer.name) {
            Some(slot) => {
                *slot = timer.clone();
                true
            }
            None => {
                self.timers.push(timer.clone());
                false
            }
        };
        self.save();
        (timer, replaced)
    }

    pub fn cancel(&mut self, name: &str) -> bool {
        let before = self.timers.len();
        self.timers.retain(|t| t.name != name);
        let canceled = before != self.timers.len();
        if canceled {
            self.save();
        }
        canceled
    }

    /// Timers whose time has passed, in firing order. Repeating timers are
    /// advanced by whole intervals past `now` (the phase set at creation is
    /// kept), fired one-shots are dropped; the store persists when anything
    /// fired.
    pub fn collect_due(&mut self, now: i64) -> Vec<Timer> {
        let mut fired: Vec<Timer> = self.timers.iter().filter(|t| t.time <= now).cloned().collect();
        if fired.is_empty() {
            return fired;
        }
        fired.sort_unstable_by_key(|t| t.time);
        for t in &mut self.timers {
            while t.repeat_after > 0 && t.time <= now {
                t.time += t.repeat_after as i64;
            }
        }
        self.timers.retain(|t| t.repeat_after > 0 || t.time > now);
        self.save();
        fired
    }

    /// Duration until the earliest deadline, clamped at zero.
    pub fn until_next(&self, now: i64) -> Option<Duration> {
        self.timers
            .iter()
            .map(|t| t.time - now)
            .min()
            .map(|delta| Duration::from_secs(delta.max(0) as u64))
    }

    /// All active timers sorted by fire time, one `* name — …` line each.
    pub fn list(&self, now: i64) -> String {
        let mut timers = self.timers.clone();
        timers.sort_unstable_by_key(|t| t.time);
        timers.iter().map(|t| format!("* {}", describe(t, now))).collect::<Vec<_>>().join("\n")
    }

    /// Wake text for the fired timers plus the remaining active list.
    pub fn wake_notification(&self, fired: &[Timer], now: i64) -> String {
        let mut out = format!(
            "[timers] {} timer(s) due at {}:\n{}",
            fired.len(),
            timestamp(now),
            fired_lines(fired),
        );
        if !self.timers.is_empty() {
            out.push_str(&format!("\nActive timers now:\n{}", self.list(now)));
        }
        out
    }

    /// Session-start enumeration; timers that came due during the downtime
    /// lead the message. Empty when there is nothing to report.
    pub fn startup_notification(&self, fired: &[Timer], now: i64) -> String {
        if fired.is_empty() && self.timers.is_empty() {
            return String::new();
        }
        let mut out = format!("[timers] Session start at {}.", timestamp(now));
        if !fired.is_empty() {
            out.push_str(&format!(
                " {} timer(s) came due while offline:\n{}",
                fired.len(),
                fired_lines(fired),
            ));
        }
        if !self.timers.is_empty() {
            out.push_str(&format!("\nActive timers:\n{}", self.list(now)));
        }
        out
    }
}

/// One line per fired timer, each naming its fate. Trailing newline per
/// entry, in the `describe_*` style of the agent formatter.
fn fired_lines(fired: &[Timer]) -> String {
    fired
        .iter()
        .map(|t| {
            let tail = if t.repeat_after == 0 {
                "one-shot — removed".to_string()
            } else {
                format!("repeats every {}", human(t.repeat_after))
            };
            format!("* {} (was due {}, {})\n", t.name, timestamp(t.time), tail)
        })
        .collect()
}

/// One timer as the model sees it in listings and confirmations.
pub fn describe(t: &Timer, now: i64) -> String {
    let repeat = if t.repeat_after == 0 {
        "one-shot".to_string()
    } else {
        format!("repeats every {}", human(t.repeat_after))
    };
    format!(
        "{} — fires at {} (in {}), {}",
        t.name,
        timestamp(t.time),
        human((t.time - now).max(0) as u64),
        repeat,
    )
}

/// Compact duration rendering: "1d2h", "1h30m", "45s".
pub fn human(secs: u64) -> String {
    let units = [
        (secs / 86_400, "d"),
        (secs % 86_400 / 3_600, "h"),
        (secs % 3_600 / 60, "m"),
        (secs % 60, "s"),
    ];
    let out: String = units
        .iter()
        .filter(|(n, _)| *n > 0)
        .map(|(n, label)| format!("{n}{label}"))
        .collect();
    if out.is_empty() { "0s".into() } else { out }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("rp-timers-{tag}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn set_upserts_and_persists() {
        let dir = scratch("set");
        let mut timers = Timers::load(&dir);
        let (a, replaced) = timers.set(1000, "nap", 60, 0);
        assert!(!replaced);
        assert_eq!((a.time, a.repeat_after), (1060, 0));
        let (b, replaced) = timers.set(1010, "nap", 300, 60);
        assert!(replaced);
        assert_eq!((b.time, b.repeat_after), (1310, 60));
        assert_eq!(timers.until_next(1010), Some(Duration::from_secs(300)));
        drop(timers);
        let timers = Timers::load(&dir);
        assert_eq!(timers.until_next(1010), Some(Duration::from_secs(300)));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn collect_due_removes_advances_and_does_not_refire() {
        let dir = scratch("due");
        let mut timers = Timers::load(&dir);
        timers.set(1000, "once", 10, 0);
        timers.set(1000, "loop", 10, 30);
        let fired = timers.collect_due(1075);
        assert_eq!(fired.len(), 2);
        // "once" is gone; "loop" skipped missed intervals (1010 → 1100).
        assert_eq!(timers.until_next(1075), Some(Duration::from_secs(25)));
        assert!(timers.collect_due(1075).is_empty());
        assert_eq!(timers.until_next(1075), Some(Duration::from_secs(25)));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn repeaters_keep_phase_over_long_gaps() {
        let dir = scratch("phase");
        let mut timers = Timers::load(&dir);
        timers.set(1000, "daily", 60, 86_400);
        let now = 1060 + 3 * 86_400 + 10;
        // Fires once no matter how many intervals were missed, realigned to
        // the original phase (next at 1060 + 4*86400).
        assert_eq!(timers.collect_due(now).len(), 1);
        assert_eq!(timers.until_next(now), Some(Duration::from_secs(86_400 - 10)));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn empty_store_waits_forever() {
        let dir = scratch("empty");
        let mut timers = Timers::load(&dir);
        assert_eq!(timers.until_next(1000), None);
        assert!(timers.collect_due(1000).is_empty());
        assert!(!timers.cancel("ghost"));
        assert_eq!(timers.startup_notification(&[], 1000), "");
        assert_eq!(
            timers.startup_notification(
                &[Timer { name: "s".into(), time: 900, repeat_after: 0 }],
                1000,
            ),
            "[timers] Session start at 1970-01-01 00:16:40 UTC. 1 timer(s) came due while \
             offline:\n* s (was due 1970-01-01 00:15:00 UTC, one-shot — removed)\n",
        );
    }

    #[test]
    fn human_is_compact() {
        assert_eq!(human(0), "0s");
        assert_eq!(human(45), "45s");
        assert_eq!(human(60), "1m");
        assert_eq!(human(5400), "1h30m");
        assert_eq!(human(90_061), "1d1h1m1s");
    }

    #[test]
    fn notifications_describe_state() {
        let dir = scratch("notify");
        let mut timers = Timers::load(&dir);
        timers.set(1000, "pulse", 60, 30);
        timers.set(1000, "daily", 600, 86_400);
        let fired = timers.collect_due(1070);
        let wake = timers.wake_notification(&fired, 1070);
        assert!(wake.starts_with("[timers] 1 timer(s) due at "), "{wake}");
        assert!(wake.contains("* pulse (was due"), "{wake}");
        assert!(wake.contains("repeats every 30s"), "{wake}");
        assert!(wake.contains("Active timers now:"), "{wake}");
        assert!(wake.contains("* daily —"), "{wake}");
        // Startup with nothing overdue lists only the actives.
        let startup = timers.startup_notification(&[], 1070);
        assert!(startup.starts_with("[timers] Session start at "), "{startup}");
        assert!(startup.contains("Active timers:\n* pulse —"), "{startup}");
        assert!(!startup.contains("offline"), "{startup}");
        std::fs::remove_dir_all(&dir).ok();
    }
}
