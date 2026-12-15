//! A provider that stopped talking. Pattern: provider-silence (docs/patterns.md#provider-silence).
//!
//! Silence alone proves nothing: a persistent-effort think or a long build is silent for an hour and
//! is the work. So a quiet turn is first NOTICED (the owner sees "no output for N min", one
//! error-journal entry is written) and ended only on strong evidence: much longer silence, and for
//! the last `quiet` of it a process tree with no child process and no CPU use. A Codex turn waiting
//! on a build, or on `agent-build`, has that child, so it is never ended however long it waits.
//!
//! `Watch::step` is pure: the caller reads the clock, the output files and the process table and
//! hands the facts in, so every decision here is a unit test.

use serde_json::Value;
use std::time::Duration;

/// CPU a quiet tree may use over its whole quiet window (idle keepalives; measured on a parked
/// Claude CLI: ~0.1 s per 30 min).
const CPU_EPSILON: f64 = 2.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Tuning {
    /// Silence that is shown to the owner.
    pub notice: Duration,
    /// Silence at which a turn may be ended, given the evidence below.
    pub end: Duration,
    /// How long the tree must have been idle (no child, no CPU) before it may be ended.
    pub quiet: Duration,
    /// How often the files are looked at, and the process table sampled.
    pub poll: Duration,
}

impl Tuning {
    pub fn current() -> Self {
        let ms = Duration::from_millis;
        let notice = ms(crate::config::turn_silence_notice_ms());
        Self {
            notice,
            end: ms(crate::config::turn_silence_end_ms()),
            quiet: ms(crate::config::turn_silence_quiet_ms()),
            poll: (notice / 30).clamp(ms(50), Duration::from_secs(30)),
        }
    }
}

/// One look at a provider's process tree.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Tree {
    /// Descendants of the provider's process.
    pub children: usize,
    /// CPU seconds used so far by the process and its descendants.
    pub cpu_seconds: f64,
}

/// What a look decided.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Step {
    Nothing,
    /// Show (or refresh) "no output for N min". `first`: the first notice of this silence.
    Notice {
        silent: Duration,
        first: bool,
    },
    /// Output resumed after a notice: take it down.
    Cleared,
    /// Strong evidence of a hung provider.
    End {
        silent: Duration,
    },
}

pub struct Watch {
    tuning: Tuning,
    /// Whether this harness may be ended at all (see `ends_on_evidence`).
    may_end: bool,
    /// The silence at the last notice shown; `None`: no notice is up.
    noticed: Option<Duration>,
    /// When the tree was first seen idle in the current streak, and its CPU then.
    quiet: Option<(Duration, f64)>,
    /// When the process table was last sampled.
    sampled: Option<Duration>,
    /// When output was last heard, on the watch's own clock (`at`), which stops while the machine
    /// sleeps. `silent` is wall time, so a laptop asleep for 3 h would otherwise supply the whole
    /// end silence, and a turn that woke into a long think would need only the quiet window.
    heard: Duration,
}

impl Watch {
    pub fn new(tuning: Tuning, may_end: bool) -> Self {
        Self { tuning, may_end, noticed: None, quiet: None, sampled: None, heard: Duration::ZERO }
    }

    /// Whether the process table should be sampled now (`at`: time since the watch began).
    pub fn wants_sample(&mut self, silent: Duration, at: Duration) -> bool {
        let due = silent >= self.tuning.notice && self.sampled.is_none_or(|last| at.saturating_sub(last) >= self.tuning.poll);
        if due {
            self.sampled = Some(at);
        }
        due
    }

    /// `tree`: `None` = not sampled this time; `Some(None)` = sampled and unreadable or the process
    /// is gone (which restarts the quiet streak, never counts as evidence).
    pub fn step(&mut self, silent: Duration, at: Duration, tree: Option<Option<Tree>>) -> Step {
        self.heard = self.heard.max(at.saturating_sub(silent));
        if silent < self.tuning.notice {
            self.quiet = None;
            return match self.noticed.take() {
                Some(_) => Step::Cleared,
                None => Step::Nothing,
            };
        }
        match tree {
            None => {}
            Some(Some(t)) if t.children == 0 => match self.quiet {
                Some((_, cpu)) if t.cpu_seconds - cpu <= CPU_EPSILON => {}
                _ => self.quiet = Some((at, t.cpu_seconds)),
            },
            Some(_) => self.quiet = None,
        }
        let idle = self.quiet.is_some_and(|(since, _)| at.saturating_sub(since) >= self.tuning.quiet);
        if self.may_end && at.saturating_sub(self.heard) >= self.tuning.end && idle {
            return Step::End { silent };
        }
        match self.noticed {
            None => {
                self.noticed = Some(silent);
                Step::Notice { silent, first: true }
            }
            // Refreshed each further `notice` of silence, so the shown minutes stay near the truth.
            Some(shown) if silent >= shown + self.tuning.notice => {
                self.noticed = Some(silent);
                Step::Notice { silent, first: false }
            }
            Some(_) => Step::Nothing,
        }
    }
}

/// The attempt's `lastActivity` while a notice is up: the bridge's own words for "alive, provider
/// output silent for N seconds", which the client already renders (`turn-diagnostics.ts`).
pub fn notice_activity(silent: Duration) -> Value {
    let seconds = silent.as_secs();
    serde_json::json!({
        "source": "agent_cli_heartbeat",
        "providerEventType": "silence",
        "heartbeat": { "phase": "running", "unifiedEventSilentSeconds": seconds, "rawStdoutSilentSeconds": seconds },
    })
}

/// `ps` rows `pid ppid cputime` of the whole machine, reduced to `root`'s tree. `None`: `root` is
/// not in the table.
pub fn tree_of(table: &str, root: u32) -> Option<Tree> {
    let rows: Vec<(u32, u32, f64)> = table
        .lines()
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            Some((fields.next()?.parse().ok()?, fields.next()?.parse().ok()?, parse_cpu_time(fields.next()?)?))
        })
        .collect();
    let own = rows.iter().find(|(pid, ..)| *pid == root)?;
    let (mut cpu, mut children) = (own.2, 0);
    let mut frontier = vec![root];
    while let Some(parent) = frontier.pop() {
        for (pid, _, time) in rows.iter().filter(|(pid, ppid, _)| *ppid == parent && *pid != root) {
            children += 1;
            cpu += time;
            frontier.push(*pid);
        }
    }
    Some(Tree { children, cpu_seconds: cpu })
}

/// `[dd-][hh:]mm:ss[.cc]` (Linux and macOS `ps` cputime).
pub fn parse_cpu_time(text: &str) -> Option<f64> {
    let (days, clock) = match text.split_once('-') {
        Some((days, clock)) => (days.parse::<f64>().ok()?, clock),
        None => (0.0, text),
    };
    let seconds = clock.split(':').try_fold(0.0, |total, part| Some(total * 60.0 + part.parse::<f64>().ok()?))?;
    Some(days * 86_400.0 + seconds)
}

/// The process table, once. Async and bounded: never a synchronous spawn on the event loop.
pub async fn sample(root: u32) -> Option<Tree> {
    let ps = tokio::process::Command::new("ps")
        .args(["-axo", "pid=,ppid=,cputime="])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .output();
    let output = tokio::time::timeout(Duration::from_secs(10), ps).await.ok()?.ok()?;
    tree_of(&String::from_utf8_lossy(&output.stdout), root)
}

#[cfg(test)]
mod tests {
    use super::*;

    const MIN: Duration = Duration::from_secs(60);
    fn tuning() -> Tuning {
        Tuning { notice: 15 * MIN, end: 180 * MIN, quiet: 30 * MIN, poll: 30 * MIN / 60 }
    }
    const IDLE: Tree = Tree { children: 0, cpu_seconds: 3.0 };

    #[test]
    fn long_silence_alone_is_noticed_never_ended() {
        let mut watch = Watch::new(tuning(), true);
        assert_eq!(watch.step(10 * MIN, 10 * MIN, None), Step::Nothing);
        assert_eq!(watch.step(16 * MIN, 16 * MIN, None), Step::Notice { silent: 16 * MIN, first: true });
        // Ten hours of silence, but no look at the process table: no evidence, no end.
        assert!(matches!(watch.step(600 * MIN, 600 * MIN, None), Step::Notice { first: false, .. }));
    }

    #[test]
    fn a_child_process_means_it_is_working_however_long_it_waits() {
        let mut watch = Watch::new(tuning(), true);
        let building = Tree { children: 2, cpu_seconds: 3.0 };
        for minute in (16..600).step_by(5) {
            let step = watch.step(minute * MIN, minute * MIN, Some(Some(building)));
            assert!(!matches!(step, Step::End { .. }), "a build under the provider is not a hang (minute {minute})");
        }
    }

    #[test]
    fn an_idle_tree_for_the_quiet_window_after_the_end_silence_is_a_hang() {
        let mut watch = Watch::new(tuning(), true);
        let mut ended = None;
        for minute in (16..400).step_by(5) {
            if let Step::End { silent } = watch.step(minute * MIN, minute * MIN, Some(Some(IDLE))) {
                ended = Some((minute, silent));
                break;
            }
        }
        // Silent from minute 0, idle since the first look at 16: the end silence (180) is the binding limit.
        assert_eq!(ended.map(|(minute, _)| minute), Some(181));
    }

    #[test]
    fn time_the_machine_slept_or_no_backend_watched_never_ends_a_turn() {
        // Output at minute 10, then 8 h asleep: wall silence jumps while the watch's clock does not.
        // (An adopting backend is the same case: the file is old, its own clock starts at zero.)
        let mut watch = Watch::new(tuning(), true);
        watch.step(Duration::ZERO, 10 * MIN, None);
        for minute in (11..189).step_by(1) {
            let step = watch.step((480 + minute - 10) * MIN, minute * MIN, Some(Some(IDLE)));
            assert!(!matches!(step, Step::End { .. }), "ended {minute} watched minutes in");
        }
        assert!(matches!(watch.step(660 * MIN, 190 * MIN, Some(Some(IDLE))), Step::End { .. }), "3 watched hours are enough");
    }

    #[test]
    fn cpu_use_or_a_new_child_restarts_the_quiet_window() {
        let mut watch = Watch::new(tuning(), true);
        watch.step(200 * MIN, 200 * MIN, Some(Some(IDLE)));
        // 20 minutes later it burned 30 s of CPU: the streak starts over, so 30 quiet minutes later
        // is not yet enough, and 30 more is.
        let busy = Tree { children: 0, cpu_seconds: 33.0 };
        assert!(matches!(watch.step(220 * MIN, 220 * MIN, Some(Some(busy))), Step::Notice { .. } | Step::Nothing));
        assert!(!matches!(watch.step(249 * MIN, 249 * MIN, Some(Some(busy))), Step::End { .. }));
        assert!(matches!(watch.step(250 * MIN, 250 * MIN, Some(Some(busy))), Step::End { .. }));
        // An unreadable table is no evidence either.
        let mut watch = Watch::new(tuning(), true);
        watch.step(200 * MIN, 200 * MIN, Some(Some(IDLE)));
        watch.step(215 * MIN, 215 * MIN, Some(None));
        assert!(!matches!(watch.step(235 * MIN, 235 * MIN, Some(Some(IDLE))), Step::End { .. }));
    }

    #[test]
    fn a_harness_that_may_not_end_is_only_ever_noticed() {
        let mut watch = Watch::new(tuning(), false);
        for minute in (16..900).step_by(5) {
            assert!(!matches!(watch.step(minute * MIN, minute * MIN, Some(Some(IDLE))), Step::End { .. }));
        }
    }

    #[test]
    fn output_after_a_notice_takes_it_down() {
        let mut watch = Watch::new(tuning(), true);
        watch.step(20 * MIN, 20 * MIN, None);
        assert_eq!(watch.step(Duration::from_secs(2), 21 * MIN, None), Step::Cleared);
        assert_eq!(watch.step(Duration::from_secs(5), 22 * MIN, None), Step::Nothing);
    }

    #[test]
    fn the_process_table_reduces_to_one_tree() {
        let table = "  1     0   0:05.00\n 10     1   0:01.50\n 11    10   0:00.25\n 12    11 1:00:00\n 20     1   9:00.00\n";
        assert_eq!(tree_of(table, 10), Some(Tree { children: 2, cpu_seconds: 1.5 + 0.25 + 3600.0 }));
        assert_eq!(tree_of(table, 12), Some(Tree { children: 0, cpu_seconds: 3600.0 }));
        assert_eq!(tree_of(table, 99), None, "a process that is gone is no evidence");
        assert_eq!(parse_cpu_time("2-01:00:00.5"), Some(2.0 * 86_400.0 + 3600.0 + 0.5));
        assert_eq!(parse_cpu_time("junk"), None);
    }
}
