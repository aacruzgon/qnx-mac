//! Cutting long output to a limit, saying how much was left out (docs/rust-style.md, rule 27).
//!
//! Program output keeps its first quarter and its last three quarters, since the end of a run
//! (the crash, the summary) usually matters most and the start says what ran. Both cuts fall at
//! line ends where a line end is near enough, and always at character boundaries, and a marker
//! line shows where the gap is.

/// Text cut to a limit.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub struct Cut {
    /// The text kept, with a marker line where the gap is.
    pub text: String,
    /// The bytes of the original left out.
    pub omitted_bytes: usize,
}

/// Cuts `text` to about `max` bytes (the marker line comes on top): the first quarter and the last
/// three quarters. Text within the limit is returned as it is.
pub fn head_and_tail(text: &str, max: usize) -> Cut {
    if text.len() <= max {
        return Cut {
            text: text.to_owned(),
            omitted_bytes: 0,
        };
    }
    let head_budget = max / 4;
    let tail_budget = max - head_budget;

    // The head ends after the last line end within its budget, if there is one in its second half.
    let mut head_end = floor_char_boundary(text, head_budget);
    if let Some(newline) = text.get(..head_end).and_then(|head| head.rfind('\n'))
        && newline + 1 >= head_end / 2
    {
        head_end = newline + 1;
    }

    // The tail starts after the first line end within its budget, if there is one in its first half.
    let mut tail_start = ceil_char_boundary(text, text.len() - tail_budget);
    if let Some(offset) = text.get(tail_start..).and_then(|tail| tail.find('\n'))
        && offset < tail_budget / 2
    {
        tail_start += offset + 1;
    }
    let tail_start = tail_start.max(head_end);

    let omitted_bytes = tail_start - head_end;
    let head = text.get(..head_end).unwrap_or_default();
    let tail = text.get(tail_start..).unwrap_or_default();
    let mut kept = String::with_capacity(head.len() + tail.len() + 64);
    kept.push_str(head);
    if !head.is_empty() && !head.ends_with('\n') {
        kept.push('\n');
    }
    kept.push_str("[… ");
    kept.push_str(&omitted_bytes.to_string());
    kept.push_str(" bytes left out by qnx-mac's MCP server …]\n");
    kept.push_str(tail);
    Cut {
        text: kept,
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

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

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
