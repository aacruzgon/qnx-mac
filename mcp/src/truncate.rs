//! Cutting long output to a limit, saying how much was left out (docs/rust-style.md, rule 27).
//!
//! Program output keeps its first quarter and its last three quarters, since the end of a run
//! (the crash, the summary) usually matters most and the start says what ran. Both cuts fall at
//! line ends where a line end is near enough, and always at character boundaries, and a marker
//! line shows where the gap is.

use std::collections::VecDeque;

/// Text cut to a limit.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub struct Cut {
    /// The text kept, with a marker line where the gap is.
    pub text: String,
    /// The bytes of the original left out.
    pub omitted_bytes: usize,
}

/// Cuts `text` to at most `max` bytes, the marker line included (when `max` can hold it): the first
/// quarter and the last three quarters of what is left. Text within the limit is returned as it is.
pub fn head_and_tail(text: &str, max: usize) -> Cut {
    if text.len() <= max {
        return Cut {
            text: text.to_owned(),
            omitted_bytes: 0,
        };
    }
    let budget = max.saturating_sub(marker_room(text.len()));
    let head_budget = budget / 4;
    let head_end = head_end(text, head_budget);
    let tail_start = tail_start(text, budget - head_budget).max(head_end);
    join(
        text.get(..head_end).unwrap_or_default(),
        tail_start - head_end,
        text.get(tail_start..).unwrap_or_default(),
    )
}

/// Where a head of at most `budget` bytes ends: after the last line end in its second half, if
/// there is one, else at a character boundary.
fn head_end(text: &str, budget: usize) -> usize {
    let end = floor_char_boundary(text, budget);
    match text.get(..end).and_then(|head| head.rfind('\n')) {
        Some(newline) if newline + 1 >= end / 2 => newline + 1,
        _ => end,
    }
}

/// Where a tail of at most `budget` bytes starts: after the first line end in its first half, if
/// there is one, else at a character boundary.
fn tail_start(text: &str, budget: usize) -> usize {
    let start = ceil_char_boundary(text, text.len().saturating_sub(budget));
    match text.get(start..).and_then(|tail| tail.find('\n')) {
        Some(offset) if offset < budget / 2 => start + offset + 1,
        _ => start,
    }
}

/// The most the marker line takes for at most `omitted` bytes left out, with the line end that may
/// close the head before it.
fn marker_room(omitted: usize) -> usize {
    MARKER_START.len() + omitted.to_string().len() + MARKER_END.len() + 1
}

const MARKER_START: &str = "[… ";
const MARKER_END: &str = " bytes left out by qnx-mac's MCP server …]\n";

fn join(head: &str, omitted_bytes: usize, tail: &str) -> Cut {
    let mut text = String::with_capacity(head.len() + tail.len() + 64);
    text.push_str(head);
    if !head.is_empty() && !head.ends_with('\n') {
        text.push('\n');
    }
    text.push_str(MARKER_START);
    text.push_str(&omitted_bytes.to_string());
    text.push_str(MARKER_END);
    text.push_str(tail);
    Cut {
        text,
        omitted_bytes,
    }
}

/// The largest character boundary at or before `at`.
fn floor_char_boundary(text: &str, at: usize) -> usize {
    let mut at = at.min(text.len());
    while !text.is_char_boundary(at) {
        at -= 1;
    }
    at
}

/// The smallest character boundary at or after `at`.
fn ceil_char_boundary(text: &str, at: usize) -> usize {
    let mut at = at.min(text.len());
    while !text.is_char_boundary(at) {
        at += 1;
    }
    at
}

/// The start and the end of a stream too long to keep whole, collected as it is read, so that a
/// command printing gigabytes costs a bounded amount of memory.
#[derive(Debug, Clone)]
pub struct HeadTail {
    head: Vec<u8>,
    tail: VecDeque<u8>,
    max: usize,
    total: usize,
}

impl HeadTail {
    /// Keeps up to `max` bytes at the start and `max` at the end, for a result of `max` bytes.
    pub fn new(max: usize) -> Self {
        Self {
            head: Vec::new(),
            tail: VecDeque::new(),
            max,
            total: 0,
        }
    }

    /// Adds bytes read.
    pub fn push(&mut self, bytes: &[u8]) {
        self.total = self.total.saturating_add(bytes.len());
        let room = self.max.saturating_sub(self.head.len());
        let (to_head, to_tail) = bytes.split_at(room.min(bytes.len()));
        self.head.extend_from_slice(to_head);
        self.tail.extend(to_tail);
        let excess = self.tail.len().saturating_sub(self.max);
        self.tail.drain(..excess);
    }

    /// The text cut to `max` bytes as [`head_and_tail`] cuts it, counting what was never kept as
    /// left out too.
    pub fn finish(self) -> Cut {
        let tail: Vec<u8> = self.tail.into_iter().collect();
        let dropped = self.total.saturating_sub(self.head.len() + tail.len());
        if dropped == 0 {
            let mut whole = self.head;
            whole.extend_from_slice(&tail);
            return head_and_tail(&String::from_utf8_lossy(&whole), self.max);
        }
        // The middle is gone: the head's first quarter and the tail's last three quarters. Invalid
        // UTF-8 grows as it is replaced, so the budget is measured on the text as replaced.
        let head = String::from_utf8_lossy(&self.head);
        let tail = String::from_utf8_lossy(&tail);
        let most_omitted = head
            .len()
            .saturating_add(dropped)
            .saturating_add(tail.len());
        let budget = self.max.saturating_sub(marker_room(most_omitted));
        let head_budget = budget / 4;
        let head_end = head_end(&head, head_budget);
        let tail_start = tail_start(&tail, budget - head_budget);
        let omitted = (head.len() - head_end) + dropped + tail_start;
        join(
            head.get(..head_end).unwrap_or_default(),
            omitted,
            tail.get(tail_start..).unwrap_or_default(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        /// The limit holds with the marker in it, also for invalid UTF-8, which grows as it is
        /// replaced (the audit saw 1,078 bytes for a limit of 1,024).
        #[test]
        fn a_cut_stays_within_its_limit(
            bytes in proptest::collection::vec(any::<u8>(), 0..6000),
            max in 128_usize..2048,
            chunk in 1_usize..700,
        ) {
            let text = String::from_utf8_lossy(&bytes);
            let cut = head_and_tail(&text, max);
            prop_assert!(cut.text.len() <= max, "{} > {max}", cut.text.len());
            let mut streamed = HeadTail::new(max);
            for piece in bytes.chunks(chunk) {
                streamed.push(piece);
            }
            let cut = streamed.finish();
            prop_assert!(cut.text.len() <= max, "{} > {max}", cut.text.len());
        }
    }

    #[test]
    fn invalid_utf8_cut_twice_stays_within_the_limit() {
        // qnx-mac's own cut of 1,024 bytes, invalid UTF-8 that the server's read triples.
        let mut streamed = HeadTail::new(1024);
        streamed.push(&[0xff; 1024]);
        streamed.push(&[b'x'; 4096]);
        let cut = streamed.finish();
        assert!(cut.text.len() <= 1024, "{}", cut.text.len());
        assert!(
            head_and_tail(&String::from_utf8_lossy(&[0xfe; 1024]), 1024)
                .text
                .len()
                <= 1024
        );
    }

    #[test]
    fn short_text_is_kept() {
        assert_eq!(
            head_and_tail("hello\n", 100),
            Cut {
                text: "hello\n".into(),
                omitted_bytes: 0
            }
        );
        assert_eq!(head_and_tail("", 0).omitted_bytes, 0);
    }

    #[test]
    fn cuts_fall_at_line_ends() {
        let text = (0..100).fold(String::new(), |mut text, i| {
            use std::fmt::Write as _;
            writeln!(text, "line {i:03}").unwrap();
            text
        });
        let cut = head_and_tail(&text, 200);
        let lines: Vec<&str> = cut.text.lines().collect();
        assert_eq!(lines.first(), Some(&"line 000"));
        assert_eq!(lines.last(), Some(&"line 099"));
        assert!(
            lines
                .iter()
                .all(|line| line.starts_with("line ") || line.starts_with("[… ")),
            "{lines:?}"
        );
        let kept: usize = lines
            .iter()
            .filter(|line| line.starts_with("line "))
            .map(|line| line.len() + 1)
            .sum();
        assert_eq!(kept + cut.omitted_bytes, text.len());
        assert!(kept <= 200);
        // The head is about a quarter.
        let head = lines
            .iter()
            .take_while(|line| line.starts_with("line "))
            .count();
        assert!((4..=6).contains(&head), "{head} head lines");
    }

    #[test]
    fn text_without_line_ends_is_cut_at_characters() {
        let text = "é".repeat(1000);
        let cut = head_and_tail(&text, 101);
        assert!(cut.text.contains("bytes left out"));
        let kept = cut.text.replace(
            &format!(
                "\n[… {} bytes left out by qnx-mac's MCP server …]\n",
                cut.omitted_bytes
            ),
            "",
        );
        assert_eq!(kept.len() + cut.omitted_bytes, text.len());
        assert!(kept.chars().all(|c| c == 'é'));
    }

    #[test]
    fn a_stream_keeps_its_ends_and_counts_the_middle() {
        // A limit whose head, after the marker's room, still holds a whole line.
        let mut stream = HeadTail::new(120);
        let line = "0123456789\n";
        for _ in 0..10_000 {
            stream.push(line.as_bytes());
        }
        let cut = stream.finish();
        let kept: usize = cut.text.lines().filter(|l| *l == "0123456789").count() * line.len();
        assert_eq!(
            kept + cut.omitted_bytes,
            10_000 * line.len(),
            "{:?}",
            cut.text
        );
        assert!(kept <= 120, "{kept}");
        assert!(
            cut.text.starts_with(line) && cut.text.ends_with(line),
            "{}",
            cut.text
        );
        let mut small = HeadTail::new(100);
        small.push(b"short\n");
        assert_eq!(
            small.finish(),
            Cut {
                text: "short\n".into(),
                omitted_bytes: 0
            }
        );
    }

    proptest! {
        #[test]
        fn omitted_bytes_are_exact(text in "(\\PC{0,40}\n?){0,60}", max in 0_usize..400) {
            let cut = head_and_tail(&text, max);
            if text.len() <= max {
                prop_assert_eq!(cut.text, text);
            } else {
                let marker = format!("[… {} bytes left out by qnx-mac's MCP server …]\n", cut.omitted_bytes);
                let at = cut.text.find(&marker).unwrap();
                let head = cut.text.get(..at).unwrap();
                let tail = cut.text.get(at + marker.len()..).unwrap();
                // A line end is added before the marker when the head doesn't end with one.
                let head = if head.len() + tail.len() + cut.omitted_bytes == text.len() {
                    head
                } else {
                    head.strip_suffix('\n').unwrap()
                };
                prop_assert!(text.starts_with(head));
                prop_assert!(text.ends_with(tail));
                prop_assert_eq!(head.len() + tail.len() + cut.omitted_bytes, text.len());
                prop_assert!(head.len() + tail.len() <= max);
            }
        }
    }
}
