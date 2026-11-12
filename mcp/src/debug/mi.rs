//! GDB/MI: a parser for GDB's output records and the builder for the commands sent to it.
//!
//! Both work on bytes and do no I/O (docs/rust-style.md, rule 26). The grammar is the GDB manual's
//! "GDB/MI Output Syntax":
//!
//! ```text
//! output = { out-of-band } [ result-record ] "(gdb)" [" "] nl
//! result = [token] "^" class { "," name "=" value } nl     class: done running connected error exit
//! async  = [token] ("*" | "+" | "=") class { "," name "=" value } nl
//! stream = ("~" | "@" | "&") c-string nl                    console, target, log
//! value  = c-string | "{" [ result { "," result } ] "}" | "[" [ (value | result) { "," ... } ] "]"
//! ```
//!
//! The parser takes one line at a time from a [`LineReader`] and never panics: anything it can't
//! read is a [`ParseError`]. [`Command`] is the only way the server makes MI text (rule 17): every
//! free-form argument is written as a quoted c-string, and a control character in one is refused, so
//! no text from the client can start a second command.

use std::fmt;

use crate::limits;

/// The token that pairs a command with its result record. The server's tokens start at 1 and
/// increase per session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct MiToken(u64);

impl MiToken {
    /// The first token a session uses.
    pub const FIRST: Self = Self(1);

    /// A token from its number.
    pub const fn new(n: u64) -> Self {
        Self(n)
    }

    /// The token after this one.
    #[must_use]
    pub const fn next(self) -> Self {
        Self(self.0.wrapping_add(1))
    }

    /// The token's number.
    pub const fn get(self) -> u64 {
        self.0
    }
}

impl fmt::Display for MiToken {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

/// GDB's id for a thread (`thread-id`), not QNX's thread id.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ThreadId(u32);

impl ThreadId {
    /// A thread id from its number.
    pub const fn new(n: u32) -> Self {
        Self(n)
    }

    /// The id's number.
    pub const fn get(self) -> u32 {
        self.0
    }
}

/// A frame's level: 0 is the innermost frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default)]
pub struct FrameLevel(u32);

impl FrameLevel {
    /// The innermost frame.
    pub const INNERMOST: Self = Self(0);

    /// A level from its number.
    pub const fn new(n: u32) -> Self {
        Self(n)
    }

    /// The level's number.
    pub const fn get(self) -> u32 {
        self.0
    }
}

/// A breakpoint's number, as GDB gives it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct BreakpointNumber(u32);

impl BreakpointNumber {
    /// A breakpoint number from its number.
    pub const fn new(n: u32) -> Self {
        Self(n)
    }

    /// The number.
    pub const fn get(self) -> u32 {
        self.0
    }
}

// ------------------------------------------------------------------------------------------ values

/// The `name=value` pairs of a record or a tuple, in order. Names may repeat
/// (`stack=[frame={...},frame={...}]`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Results(Vec<(String, Value)>);

impl Results {
    /// Pairs from a vector.
    pub const fn new(pairs: Vec<(String, Value)>) -> Self {
        Self(pairs)
    }

    /// The first value named `name`.
    pub fn get(&self, name: &str) -> Option<&Value> {
        self.0
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value)
    }

    /// The first value named `name`, if it is a string.
    pub fn str(&self, name: &str) -> Option<&str> {
        self.get(name).and_then(Value::as_str)
    }

    /// The first value named `name`, if it is a tuple.
    pub fn tuple(&self, name: &str) -> Option<&Self> {
        self.get(name).and_then(Value::as_tuple)
    }

    /// The first value named `name`, read as a number.
    pub fn number<T: std::str::FromStr>(&self, name: &str) -> Option<T> {
        self.str(name).and_then(|text| text.parse().ok())
    }

    /// Every pair, in order.
    pub fn iter(&self) -> impl Iterator<Item = (&str, &Value)> {
        self.0.iter().map(|(name, value)| (name.as_str(), value))
    }

    /// Whether there are no pairs.
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

/// An MI value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Value {
    /// A c-string, decoded.
    String(String),
    /// `{name=value,...}`.
    Tuple(Results),
    /// `[value,...]`, or `[]`.
    List(Vec<Self>),
    /// `[name=value,...]`: a list of results, as `stack=[frame={...},...]`.
    ResultList(Results),
}

impl Value {
    /// The string, if this is one.
    pub fn as_str(&self) -> Option<&str> {
        match self {
            Self::String(text) => Some(text),
            _ => None,
        }
    }

    /// The tuple, if this is one.
    pub fn as_tuple(&self) -> Option<&Results> {
        match self {
            Self::Tuple(results) => Some(results),
            _ => None,
        }
    }

    /// The items of a list, whichever kind it is: the values of a list of results are its items.
    pub fn items(&self) -> Vec<&Self> {
        match self {
            Self::List(values) => values.iter().collect(),
            Self::ResultList(results) => results.iter().map(|(_, value)| value).collect(),
            Self::String(_) | Self::Tuple(_) => Vec::new(),
        }
    }
}

// ----------------------------------------------------------------------------------------- records

/// The class of a result record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResultClass {
    /// `^done`.
    Done,
    /// `^running`: the program was resumed.
    Running,
    /// `^connected`.
    Connected,
    /// `^error`, with `msg`.
    Error,
    /// `^exit`: GDB is exiting.
    Exit,
}

/// Which kind of asynchronous record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AsyncKind {
    /// `*`: the program's execution state (`running`, `stopped`).
    Exec,
    /// `+`: progress of a slow operation.
    Status,
    /// `=`: other changes (threads, libraries, breakpoints).
    Notify,
}

/// Which stream a stream record belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamKind {
    /// `~`: GDB's console output.
    Console,
    /// `@`: the program's output.
    Target,
    /// `&`: GDB's own messages.
    Log,
}

/// One line of GDB/MI output.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum Record {
    /// The answer to a command.
    Result {
        /// The command's token, if it had one.
        token: Option<MiToken>,
        /// What happened.
        class: ResultClass,
        /// The values.
        results: Results,
    },
    /// A change GDB reports by itself.
    Async {
        /// The token of the command that caused it, if any.
        token: Option<MiToken>,
        /// Exec, status or notify.
        kind: AsyncKind,
        /// The class, such as `stopped` or `thread-created`.
        class: String,
        /// The values.
        results: Results,
    },
    /// Text on one of the streams.
    Stream {
        /// Console, target or log.
        kind: StreamKind,
        /// The text, decoded.
        text: String,
    },
    /// `(gdb)`: GDB is ready for a command.
    Prompt,
    /// A line that isn't MI at all, kept as it was.
    Unknown(Vec<u8>),
}

/// Why a line couldn't be read as MI.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ParseError {
    /// The line ended in the middle of a record.
    #[error("the record ends early")]
    UnexpectedEnd,
    /// A byte that the grammar doesn't allow where it is.
    #[error("unexpected {found:?} at byte {at}")]
    Unexpected {
        /// The byte found.
        found: char,
        /// Its offset in the line.
        at: usize,
    },
    /// A result class that isn't one of GDB's five.
    #[error("unknown result class {0:?}")]
    UnknownClass(String),
    /// A token that doesn't fit 64 bits.
    #[error("the token is too large")]
    TokenTooLarge,
    /// An escape sequence that GDB doesn't write.
    #[error("unknown escape \\{0} in a string")]
    BadEscape(char),
    /// A stream record with a token, which GDB never writes.
    #[error("a stream record can't have a token")]
    StreamToken,
    /// Values nested deeper than GDB ever nests them.
    #[error("values are nested too deeply")]
    TooDeep,
}

/// The deepest nesting of tuples and lists the parser accepts. GDB's deepest, in `-break-list`
/// and `-stack-list-variables`, is a few levels; the limit keeps garbage from exhausting the stack.
const MAX_DEPTH: usize = 64;

/// Parses one line, without its line ending (a trailing `\r` is ignored).
pub fn parse_line(line: &[u8]) -> Result<Record, ParseError> {
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    if line == b"(gdb)" || line == b"(gdb) " {
        return Ok(Record::Prompt);
    }
    let digits = line.iter().take_while(|b| b.is_ascii_digit()).count();
    let (token_bytes, rest) = line.split_at(digits);
    let Some((&prefix, _)) = rest.split_first() else {
        return Ok(Record::Unknown(line.to_vec()));
    };
    if !b"^*+=~@&".contains(&prefix) {
        return Ok(Record::Unknown(line.to_vec()));
    }
    let token = if token_bytes.is_empty() {
        None
    } else {
        let text = std::str::from_utf8(token_bytes).map_err(|_| ParseError::TokenTooLarge)?;
        Some(MiToken(
            text.parse().map_err(|_| ParseError::TokenTooLarge)?,
        ))
    };
    let mut parser = Parser {
        line,
        at: digits + 1,
        depth: 0,
    };
    let record = match prefix {
        b'~' | b'@' | b'&' => {
            if token.is_some() {
                return Err(ParseError::StreamToken);
            }
            let kind = match prefix {
                b'~' => StreamKind::Console,
                b'@' => StreamKind::Target,
                _ => StreamKind::Log,
            };
            let text = parser.c_string()?;
            Record::Stream { kind, text }
        }
        b'^' => {
            let class = parser.word();
            let class = match class.as_str() {
                "done" => ResultClass::Done,
                "running" => ResultClass::Running,
                "connected" => ResultClass::Connected,
                "error" => ResultClass::Error,
                "exit" => ResultClass::Exit,
                _ => return Err(ParseError::UnknownClass(class)),
            };
            let results = parser.trailing_results()?;
            Record::Result {
                token,
                class,
                results,
            }
        }
        _ => {
            let kind = match prefix {
                b'*' => AsyncKind::Exec,
                b'+' => AsyncKind::Status,
                _ => AsyncKind::Notify,
            };
            let class = parser.word();
            if class.is_empty() {
                return Err(parser.unexpected());
            }
            let results = parser.trailing_results()?;
            Record::Async {
                token,
                kind,
                class,
                results,
            }
        }
    };
    parser.end()?;
    Ok(record)
}

struct Parser<'a> {
    line: &'a [u8],
    at: usize,
    depth: usize,
}

impl Parser<'_> {
    fn peek(&self) -> Option<u8> {
        self.line.get(self.at).copied()
    }

    fn unexpected(&self) -> ParseError {
        match self.peek() {
            Some(found) => ParseError::Unexpected {
                found: char::from(found),
                at: self.at,
            },
            None => ParseError::UnexpectedEnd,
        }
    }

    fn expect(&mut self, byte: u8) -> Result<(), ParseError> {
        if self.peek() == Some(byte) {
            self.at += 1;
            Ok(())
        } else {
            Err(self.unexpected())
        }
    }

    fn end(&self) -> Result<(), ParseError> {
        if self.at == self.line.len() {
            Ok(())
        } else {
            Err(self.unexpected())
        }
    }

    /// A class or a variable name: letters, digits, `-` and `_`.
    fn word(&mut self) -> String {
        let start = self.at;
        while self
            .peek()
            .is_some_and(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            self.at += 1;
        }
        self.line
            .get(start..self.at)
            .map(|bytes| String::from_utf8_lossy(bytes).into_owned())
            .unwrap_or_default()
    }

    /// `{ "," result }` up to the end of the line.
    fn trailing_results(&mut self) -> Result<Results, ParseError> {
        let mut results = Vec::new();
        while self.peek() == Some(b',') {
            self.at += 1;
            results.push(self.result()?);
        }
        Ok(Results(results))
    }

    fn result(&mut self) -> Result<(String, Value), ParseError> {
        let name = self.word();
        if name.is_empty() {
            return Err(self.unexpected());
        }
        self.expect(b'=')?;
        let value = self.value()?;
        Ok((name, value))
    }

    fn value(&mut self) -> Result<Value, ParseError> {
        match self.peek() {
            Some(b'"') => self.c_string().map(Value::String),
            Some(b'{') => {
                self.descend()?;
                self.at += 1;
                let mut results = Vec::new();
                if self.peek() == Some(b'}') {
                    self.at += 1;
                } else {
                    loop {
                        results.push(self.result()?);
                        match self.peek() {
                            Some(b',') => self.at += 1,
                            Some(b'}') => {
                                self.at += 1;
                                break;
                            }
                            _ => return Err(self.unexpected()),
                        }
                    }
                }
                self.depth -= 1;
                Ok(Value::Tuple(Results(results)))
            }
            Some(b'[') => {
                self.descend()?;
                self.at += 1;
                let value = if self.peek() == Some(b']') {
                    self.at += 1;
                    Value::List(Vec::new())
                } else if matches!(self.peek(), Some(b'"' | b'{' | b'[')) {
                    let mut values = Vec::new();
                    loop {
                        values.push(self.value()?);
                        if self.list_continues()? {
                            continue;
                        }
                        break;
                    }
                    Value::List(values)
                } else {
                    let mut results = Vec::new();
                    loop {
                        results.push(self.result()?);
                        if self.list_continues()? {
                            continue;
                        }
                        break;
                    }
                    Value::ResultList(Results(results))
                };
                self.depth -= 1;
                Ok(value)
            }
            _ => Err(self.unexpected()),
        }
    }

    /// After a list item: true for `,`, false for the closing `]`.
    fn list_continues(&mut self) -> Result<bool, ParseError> {
        match self.peek() {
            Some(b',') => {
                self.at += 1;
                Ok(true)
            }
            Some(b']') => {
                self.at += 1;
                Ok(false)
            }
            _ => Err(self.unexpected()),
        }
    }

    fn descend(&mut self) -> Result<(), ParseError> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            Err(ParseError::TooDeep)
        } else {
            Ok(())
        }
    }

    /// A c-string: escapes decode to bytes (GDB writes non-ASCII bytes as octal escapes), and the
    /// bytes become text with U+FFFD for anything that isn't UTF-8.
    fn c_string(&mut self) -> Result<String, ParseError> {
        self.expect(b'"')?;
        let mut bytes = Vec::new();
        loop {
            let Some(byte) = self.peek() else {
                return Err(ParseError::UnexpectedEnd);
            };
            self.at += 1;
            match byte {
                b'"' => break,
                b'\\' => {
                    let Some(escape) = self.peek() else {
                        return Err(ParseError::UnexpectedEnd);
                    };
                    self.at += 1;
                    let decoded = match escape {
                        b'n' => b'\n',
                        b't' => b'\t',
                        b'r' => b'\r',
                        b'"' => b'"',
                        b'\\' => b'\\',
                        b'a' => 0x07,
                        b'b' => 0x08,
                        b'f' => 0x0c,
                        b'v' => 0x0b,
                        b'e' => 0x1b,
                        b'0'..=b'7' => {
                            let mut code = u32::from(escape - b'0');
                            for _ in 0..2 {
                                match self.peek() {
                                    Some(digit @ b'0'..=b'7') => {
                                        code = code * 8 + u32::from(digit - b'0');
                                        self.at += 1;
                                    }
                                    _ => break,
                                }
                            }
                            u8::try_from(code)
                                .map_err(|_| ParseError::BadEscape(char::from(escape)))?
                        }
                        other => return Err(ParseError::BadEscape(char::from(other))),
                    };
                    bytes.push(decoded);
                }
                other => bytes.push(other),
            }
        }
        Ok(String::from_utf8_lossy(&bytes).into_owned())
    }
}

// ------------------------------------------------------------------------------------------- lines

/// A line longer than [`limits::MI_LINE_MAX_BYTES`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("GDB wrote a line longer than {max} bytes")]
pub struct LineTooLong {
    /// The limit.
    pub max: usize,
}

/// Splits GDB's output into lines, however it arrives in reads.
#[derive(Debug, Default)]
pub struct LineReader {
    buffer: Vec<u8>,
}

impl LineReader {
    /// An empty reader.
    pub const fn new() -> Self {
        Self { buffer: Vec::new() }
    }

    /// Adds bytes read from GDB.
    pub fn push(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    /// The next whole line, without its `\n`, or an error once the unfinished line is too long.
    pub fn next_line(&mut self) -> Option<Result<Vec<u8>, LineTooLong>> {
        match self.buffer.iter().position(|&b| b == b'\n') {
            Some(end) if end > limits::MI_LINE_MAX_BYTES => Some(Err(LineTooLong {
                max: limits::MI_LINE_MAX_BYTES,
            })),
            Some(end) => {
                let mut line: Vec<u8> = self.buffer.drain(..=end).collect();
                line.pop();
                Some(Ok(line))
            }
            None if self.buffer.len() > limits::MI_LINE_MAX_BYTES => Some(Err(LineTooLong {
                max: limits::MI_LINE_MAX_BYTES,
            })),
            None => None,
        }
    }

    /// What is left without a line ending, at the end of the output.
    pub fn finish(&mut self) -> Option<Vec<u8>> {
        if self.buffer.is_empty() {
            None
        } else {
            Some(std::mem::take(&mut self.buffer))
        }
    }
}

// ----------------------------------------------------------------------------------------- commands

/// A command that can't be sent.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CommandError {
    /// A control character, such as a newline, in an argument.
    #[error("{what} contains a control character (such as a newline), which GDB/MI can't take")]
    ControlCharacter {
        /// What the argument is, such as "the expression".
        what: &'static str,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Word {
    /// An option or keyword written by the server's own code.
    Flag(&'static str),
    /// A number.
    Number(u64),
    /// Free-form text, written as a c-string.
    Text { what: &'static str, text: String },
}

/// One GDB/MI command: `[token]-operation [--thread N] [--frame N] [words...]`.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub struct Command {
    operation: &'static str,
    thread: Option<ThreadId>,
    frame: Option<FrameLevel>,
    words: Vec<Word>,
}

impl Command {
    /// A command for an operation such as `exec-continue` (without the leading `-`).
    pub const fn new(operation: &'static str) -> Self {
        Self {
            operation,
            thread: None,
            frame: None,
            words: Vec::new(),
        }
    }

    /// Runs it in a thread, without selecting the thread for later commands.
    pub const fn thread(mut self, thread: ThreadId) -> Self {
        self.thread = Some(thread);
        self
    }

    /// Runs it in a frame, without selecting the frame for later commands.
    pub const fn frame(mut self, frame: FrameLevel) -> Self {
        self.frame = Some(frame);
        self
    }

    /// Adds an option or keyword, such as `-t` or `--all-values`.
    pub fn flag(mut self, flag: &'static str) -> Self {
        self.words.push(Word::Flag(flag));
        self
    }

    /// Adds a number.
    pub fn number(mut self, n: impl Into<u64>) -> Self {
        self.words.push(Word::Number(n.into()));
        self
    }

    /// Ends the options: what follows is taken as it is even if it starts with `-`. Only for the
    /// commands that read options with GDB's `mi_getopt` (`-break-insert`, `-break-watch`,
    /// `-data-read-memory-bytes`): on QNX's GDB, `--` was an error for `-data-evaluate-expression`
    /// and `-var-create`, and part of the location for `-exec-until`, none of which reads options.
    pub fn end_options(mut self) -> Self {
        self.words.push(Word::Flag("--"));
        self
    }

    /// Adds free-form text (an expression, a location, a condition), quoted. `what` names it for an
    /// error.
    pub fn text(mut self, what: &'static str, text: impl Into<String>) -> Self {
        self.words.push(Word::Text {
            what,
            text: text.into(),
        });
        self
    }

    /// The operation, such as `exec-continue`.
    pub const fn operation(&self) -> &'static str {
        self.operation
    }

    /// The line to write to GDB, with its newline.
    pub fn line(&self, token: MiToken) -> Result<String, CommandError> {
        let mut line = format!("{token}-{}", self.operation);
        if let Some(thread) = self.thread {
            line.push_str(" --thread ");
            line.push_str(&thread.get().to_string());
        }
        if let Some(frame) = self.frame {
            line.push_str(" --frame ");
            line.push_str(&frame.get().to_string());
        }
        for word in &self.words {
            line.push(' ');
            match word {
                Word::Flag(flag) => line.push_str(flag),
                Word::Number(n) => line.push_str(&n.to_string()),
                Word::Text { what, text } => line.push_str(&quote(what, text)?),
            }
        }
        line.push('\n');
        Ok(line)
    }
}

/// Text as an MI c-string: `"` and `\` escaped, anything else as it is (UTF-8 passes through).
/// Control characters are refused rather than escaped: an expression or a location never needs one.
pub fn quote(what: &'static str, text: &str) -> Result<String, CommandError> {
    if text.chars().any(char::is_control) {
        return Err(CommandError::ControlCharacter { what });
    }
    let mut quoted = String::with_capacity(text.len() + 2);
    quoted.push('"');
    for c in text.chars() {
        if c == '"' || c == '\\' {
            quoted.push('\\');
        }
        quoted.push(c);
    }
    quoted.push('"');
    Ok(quoted)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn s(text: &str) -> Value {
        Value::String(text.to_owned())
    }

    #[test]
    fn result_records() {
        assert_eq!(
            parse_line(b"12^done,value=\"42\""),
            Ok(Record::Result {
                token: Some(MiToken(12)),
                class: ResultClass::Done,
                results: Results(vec![("value".into(), s("42"))]),
            })
        );
        assert_eq!(
            parse_line(b"^running\r"),
            Ok(Record::Result {
                token: None,
                class: ResultClass::Running,
                results: Results::default()
            })
        );
        let Ok(Record::Result {
            class: ResultClass::Error,
            results,
            ..
        }) = parse_line(br#"3^error,msg="No symbol \"x\" in current context.""#)
        else {
            panic!("not an error record");
        };
        assert_eq!(
            results.str("msg"),
            Some("No symbol \"x\" in current context.")
        );
        for class in ["connected", "exit"] {
            assert!(parse_line(format!("^{class}").as_bytes()).is_ok());
        }
        assert_eq!(
            parse_line(b"^bogus"),
            Err(ParseError::UnknownClass("bogus".into()))
        );
    }

    #[test]
    fn a_stop_with_nested_values() {
        let line = br#"*stopped,reason="breakpoint-hit",disp="keep",bkptno="2",frame={addr="0x0000000000401234",func="compute",args=[{name="id",value="1"},{name="step",value="0"}],file="threads.cpp",fullname="/Users/user/qnx-mac/tests/debug/threads.cpp",line="22",arch="aarch64"},thread-id="2",stopped-threads="all",core="1""#;
        let Ok(Record::Async {
            token: None,
            kind: AsyncKind::Exec,
            class,
            results,
        }) = parse_line(line)
        else {
            panic!("not an exec record");
        };
        assert_eq!(class, "stopped");
        assert_eq!(results.str("reason"), Some("breakpoint-hit"));
        let frame = results.tuple("frame").unwrap();
        assert_eq!(frame.number::<u32>("line"), Some(22));
        let args = frame.get("args").unwrap().items();
        assert_eq!(args.len(), 2);
        assert_eq!(args[1].as_tuple().unwrap().str("name"), Some("step"));
        assert_eq!(results.number::<u32>("thread-id"), Some(2));
    }

    #[test]
    fn lists_of_results_keep_repeated_names() {
        let line = br#"^done,stack=[frame={level="0",func="a"},frame={level="1",func="b"}]"#;
        let Ok(Record::Result { results, .. }) = parse_line(line) else {
            panic!()
        };
        let Some(Value::ResultList(frames)) = results.get("stack") else {
            panic!()
        };
        let names: Vec<_> = frames.iter().map(|(name, _)| name).collect();
        assert_eq!(names, ["frame", "frame"]);
        let funcs: Vec<_> = results
            .get("stack")
            .unwrap()
            .items()
            .iter()
            .map(|f| f.as_tuple().unwrap().str("func"))
            .collect();
        assert_eq!(funcs, [Some("a"), Some("b")]);
    }

    #[test]
    fn empty_tuples_and_lists() {
        let Ok(Record::Result { results, .. }) = parse_line(b"^done,a={},b=[],c=[[],{}]") else {
            panic!()
        };
        assert_eq!(results.get("a"), Some(&Value::Tuple(Results::default())));
        assert_eq!(results.get("b"), Some(&Value::List(Vec::new())));
        assert_eq!(
            results.get("c"),
            Some(&Value::List(vec![
                Value::List(Vec::new()),
                Value::Tuple(Results::default())
            ]))
        );
    }

    #[test]
    fn streams_and_escapes() {
        assert_eq!(
            parse_line(br#"~"line\n\ttab \"q\" back\\slash\r""#),
            Ok(Record::Stream {
                kind: StreamKind::Console,
                text: "line\n\ttab \"q\" back\\slash\r".into()
            })
        );
        // GDB writes non-ASCII bytes as octal: "é" is \303\251.
        assert_eq!(
            parse_line(br#"@"caf\303\251 \101\0""#),
            Ok(Record::Stream {
                kind: StreamKind::Target,
                text: "café A\0".into()
            })
        );
        // Bytes that aren't UTF-8 become U+FFFD.
        assert_eq!(
            parse_line(br#"&"\377x""#),
            Ok(Record::Stream {
                kind: StreamKind::Log,
                text: "\u{fffd}x".into()
            })
        );
        assert_eq!(
            parse_line(br#"~"\a\b\f\v\e""#),
            Ok(Record::Stream {
                kind: StreamKind::Console,
                text: "\x07\x08\x0c\x0b\x1b".into()
            })
        );
        assert_eq!(parse_line(br#"~"\q""#), Err(ParseError::BadEscape('q')));
        assert_eq!(parse_line(br#"~"\777""#), Err(ParseError::BadEscape('7')));
        assert_eq!(parse_line(br#"~"open"#), Err(ParseError::UnexpectedEnd));
        assert_eq!(parse_line(br#"5~"x""#), Err(ParseError::StreamToken));
    }

    #[test]
    fn prompts_and_other_lines() {
        assert_eq!(parse_line(b"(gdb) "), Ok(Record::Prompt));
        assert_eq!(parse_line(b"(gdb)"), Ok(Record::Prompt));
        assert_eq!(parse_line(b"(gdb)\r"), Ok(Record::Prompt));
        assert_eq!(parse_line(b"hello"), Ok(Record::Unknown(b"hello".to_vec())));
        assert_eq!(parse_line(b""), Ok(Record::Unknown(Vec::new())));
        assert_eq!(parse_line(b"123"), Ok(Record::Unknown(b"123".to_vec())));
    }

    #[test]
    fn notify_and_status_records() {
        let Ok(Record::Async {
            kind: AsyncKind::Notify,
            class,
            results,
            ..
        }) = parse_line(br#"=thread-group-added,id="i1""#)
        else {
            panic!()
        };
        assert_eq!(
            (class.as_str(), results.str("id")),
            ("thread-group-added", Some("i1"))
        );
        assert!(matches!(
            parse_line(b"+download"),
            Ok(Record::Async {
                kind: AsyncKind::Status,
                ..
            })
        ));
        assert!(matches!(
            parse_line(b"7*running,thread-id=\"all\""),
            Ok(Record::Async {
                token: Some(MiToken(7)),
                ..
            })
        ));
    }

    #[test]
    fn garbage_is_an_error() {
        for line in [
            &b"^done,"[..],
            b"^done,a",
            b"^done,a=",
            b"^done,a=x",
            b"^done,a={b=\"1\"",
            b"^done,a=[\"1\",b=\"2\"]",
            b"^done,a=\"1\"trailing",
            b"*",
            b"99999999999999999999999^done",
        ] {
            assert!(
                parse_line(line).is_err(),
                "{:?} parsed",
                String::from_utf8_lossy(line)
            );
        }
        let deep = format!("^done,a={}{}", "[".repeat(100), "]".repeat(100));
        assert_eq!(parse_line(deep.as_bytes()), Err(ParseError::TooDeep));
    }

    #[test]
    fn lines_split_across_reads() {
        let mut reader = LineReader::new();
        reader.push(b"^do");
        assert_eq!(reader.next_line(), None);
        reader.push(b"ne\r\n(gdb) \n~\"x");
        assert_eq!(reader.next_line(), Some(Ok(b"^done\r".to_vec())));
        assert_eq!(
            parse_line(b"^done\r").map(|r| matches!(r, Record::Result { .. })),
            Ok(true)
        );
        assert_eq!(reader.next_line(), Some(Ok(b"(gdb) ".to_vec())));
        assert_eq!(reader.next_line(), None);
        assert_eq!(reader.finish(), Some(b"~\"x".to_vec()));
    }

    #[test]
    fn a_line_too_long_is_an_error() {
        let mut reader = LineReader::new();
        reader.push(&vec![b'x'; limits::MI_LINE_MAX_BYTES + 1]);
        assert_eq!(
            reader.next_line(),
            Some(Err(LineTooLong {
                max: limits::MI_LINE_MAX_BYTES
            }))
        );
        let mut reader = LineReader::new();
        reader.push(&vec![b'x'; limits::MI_LINE_MAX_BYTES]);
        assert_eq!(reader.next_line(), None);
        reader.push(b"\n");
        assert_eq!(
            reader.next_line().map(|line| line.map(|l| l.len())),
            Some(Ok(limits::MI_LINE_MAX_BYTES))
        );
    }

    #[test]
    fn commands_quote_their_arguments() {
        let command = Command::new("data-evaluate-expression")
            .thread(ThreadId::new(2))
            .frame(FrameLevel::new(1))
            .text("the expression", r#"s == "a\b" && n > 1"#);
        assert_eq!(
            command.line(MiToken::new(9)).unwrap(),
            "9-data-evaluate-expression --thread 2 --frame 1 \"s == \\\"a\\\\b\\\" && n > 1\"\n"
        );
        assert_eq!(
            Command::new("break-insert")
                .flag("-t")
                .flag("-f")
                .text("the location", "main")
                .line(MiToken::FIRST),
            Ok("1-break-insert -t -f \"main\"\n".into())
        );
        assert_eq!(
            Command::new("data-read-memory-bytes")
                .text("the address", "&grand_total")
                .number(16_u32)
                .line(MiToken::new(3)),
            Ok("3-data-read-memory-bytes \"&grand_total\" 16\n".into())
        );
        assert_eq!(quote("x", "café"), Ok("\"café\"".into()));
        assert_eq!(quote("x", "two words"), Ok("\"two words\"".into()));
    }

    #[test]
    fn commands_refuse_control_characters() {
        for text in [
            "1\n-gdb-exit",
            "a\rb",
            "tab\there",
            "nul\0",
            "del\u{7f}",
            "c1\u{85}",
        ] {
            assert_eq!(
                Command::new("data-evaluate-expression")
                    .text("the expression", text)
                    .line(MiToken::FIRST),
                Err(CommandError::ControlCharacter {
                    what: "the expression"
                }),
                "{text:?} was accepted"
            );
        }
    }

    // --------------------------------------------------------------------------------- properties

    /// Writes a value back as MI, the inverse of the parser.
    fn print_value(value: &Value, out: &mut Vec<u8>) {
        match value {
            Value::String(text) => print_string(text, out),
            Value::Tuple(results) => {
                out.push(b'{');
                print_results(results, out);
                out.push(b'}');
            }
            Value::List(values) => {
                out.push(b'[');
                for (i, value) in values.iter().enumerate() {
                    if i > 0 {
                        out.push(b',');
                    }
                    print_value(value, out);
                }
                out.push(b']');
            }
            Value::ResultList(results) => {
                out.push(b'[');
                print_results(results, out);
                out.push(b']');
            }
        }
    }

    fn print_results(results: &Results, out: &mut Vec<u8>) {
        for (i, (name, value)) in results.iter().enumerate() {
            if i > 0 {
                out.push(b',');
            }
            out.extend_from_slice(name.as_bytes());
            out.push(b'=');
            print_value(value, out);
        }
    }

    /// As GDB does: printable ASCII as it is, the usual escapes, and every other byte in octal.
    fn print_string(text: &str, out: &mut Vec<u8>) {
        out.push(b'"');
        for &byte in text.as_bytes() {
            match byte {
                b'"' => out.extend_from_slice(b"\\\""),
                b'\\' => out.extend_from_slice(b"\\\\"),
                b'\n' => out.extend_from_slice(b"\\n"),
                b'\t' => out.extend_from_slice(b"\\t"),
                0x20..=0x7e => out.push(byte),
                _ => out.extend_from_slice(format!("\\{byte:03o}").as_bytes()),
            }
        }
        out.push(b'"');
    }

    fn name() -> impl Strategy<Value = String> {
        "[a-z][a-z0-9_-]{0,8}"
    }

    fn value() -> impl Strategy<Value = Value> {
        let leaf = any::<String>().prop_map(Value::String);
        leaf.prop_recursive(4, 32, 4, |inner| {
            prop_oneof![
                prop::collection::vec((name(), inner.clone()), 0..4)
                    .prop_map(|r| Value::Tuple(Results(r))),
                prop::collection::vec(inner.clone(), 0..4).prop_map(Value::List),
                prop::collection::vec((name(), inner), 1..4)
                    .prop_map(|r| Value::ResultList(Results(r))),
            ]
        })
    }

    fn record() -> impl Strategy<Value = Record> {
        let results = || prop::collection::vec((name(), value()), 0..4).prop_map(Results);
        let token = prop::option::of((0_u64..1_000_000).prop_map(MiToken));
        let class = prop_oneof![
            Just(ResultClass::Done),
            Just(ResultClass::Running),
            Just(ResultClass::Connected),
            Just(ResultClass::Error),
            Just(ResultClass::Exit),
        ];
        let kind = prop_oneof![
            Just(AsyncKind::Exec),
            Just(AsyncKind::Status),
            Just(AsyncKind::Notify)
        ];
        let stream = prop_oneof![
            Just(StreamKind::Console),
            Just(StreamKind::Target),
            Just(StreamKind::Log)
        ];
        prop_oneof![
            (token.clone(), class, results()).prop_map(|(token, class, results)| {
                Record::Result {
                    token,
                    class,
                    results,
                }
            }),
            (token, kind, name(), results()).prop_map(|(token, kind, class, results)| {
                Record::Async {
                    token,
                    kind,
                    class,
                    results,
                }
            }),
            (stream, any::<String>()).prop_map(|(kind, text)| Record::Stream { kind, text }),
            Just(Record::Prompt),
        ]
    }

    fn print_record(record: &Record) -> Vec<u8> {
        let mut out = Vec::new();
        match record {
            Record::Result {
                token,
                class,
                results,
            } => {
                if let Some(token) = token {
                    out.extend_from_slice(token.to_string().as_bytes());
                }
                out.push(b'^');
                out.extend_from_slice(match class {
                    ResultClass::Done => b"done".as_slice(),
                    ResultClass::Running => b"running",
                    ResultClass::Connected => b"connected",
                    ResultClass::Error => b"error",
                    ResultClass::Exit => b"exit",
                });
                for (name, value) in results.iter() {
                    out.push(b',');
                    out.extend_from_slice(name.as_bytes());
                    out.push(b'=');
                    print_value(value, &mut out);
                }
            }
            Record::Async {
                token,
                kind,
                class,
                results,
            } => {
                if let Some(token) = token {
                    out.extend_from_slice(token.to_string().as_bytes());
                }
                out.push(match kind {
                    AsyncKind::Exec => b'*',
                    AsyncKind::Status => b'+',
                    AsyncKind::Notify => b'=',
                });
                out.extend_from_slice(class.as_bytes());
                for (name, value) in results.iter() {
                    out.push(b',');
                    out.extend_from_slice(name.as_bytes());
                    out.push(b'=');
                    print_value(value, &mut out);
                }
            }
            Record::Stream { kind, text } => {
                out.push(match kind {
                    StreamKind::Console => b'~',
                    StreamKind::Target => b'@',
                    StreamKind::Log => b'&',
                });
                print_string(text, &mut out);
            }
            Record::Prompt => out.extend_from_slice(b"(gdb) "),
            Record::Unknown(bytes) => out.extend_from_slice(bytes),
        }
        out
    }

    proptest! {
        #[test]
        fn random_bytes_never_panic(bytes in prop::collection::vec(any::<u8>(), 0..256)) {
            let _parsed = parse_line(&bytes);
            let mut reader = LineReader::new();
            reader.push(&bytes);
            while let Some(Ok(line)) = reader.next_line() {
                let _parsed = parse_line(&line);
            }
        }

        #[test]
        fn mutated_records_never_panic(record in record(), at in any::<prop::sample::Index>(), byte in any::<u8>()) {
            let mut line = print_record(&record);
            if !line.is_empty() {
                let i = at.index(line.len());
                line[i] = byte;
            }
            let _parsed = parse_line(&line);
        }

        #[test]
        fn printed_records_parse_back(record in record()) {
            let line = print_record(&record);
            prop_assert_eq!(parse_line(&line), Ok(record));
        }

        #[test]
        fn quoted_text_parses_back(text in "[^\\p{Cc}]*") {
            let quoted = quote("x", &text).unwrap();
            let line = format!("~{quoted}");
            prop_assert_eq!(parse_line(line.as_bytes()), Ok(Record::Stream { kind: StreamKind::Console, text }));
        }
    }

    #[test]
    fn transcripts_recorded_on_real_qnx_parse() {
        // tests/mi/*.mi: the e2e test's debug sessions, recorded with tests/mi/record-qnx-mac;
        // "< " lines are what GDB, through qnx-mac, wrote.
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/mi");
        let mut files = 0;
        let mut reasons = std::collections::BTreeSet::new();
        let mut target_ids = std::collections::BTreeSet::new();
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().is_none_or(|extension| extension != "mi") {
                continue;
            }
            files += 1;
            let text = std::fs::read_to_string(&path).unwrap();
            for line in text.lines().filter_map(|line| line.strip_prefix("< ")) {
                let record = parse_line(line.as_bytes())
                    .unwrap_or_else(|error| panic!("{}: {error}: {line}", path.display()));
                assert!(
                    !matches!(record, Record::Unknown(_)),
                    "{}: not MI: {line}",
                    path.display()
                );
                if let Record::Async { class, results, .. } = &record
                    && class == "stopped"
                {
                    reasons.insert(results.str("reason").unwrap_or("none").to_owned());
                }
                if let Record::Result { results, .. } = &record
                    && let Some(Value::List(threads)) = results.get("threads")
                {
                    for thread in threads {
                        if let Value::Tuple(thread) = thread {
                            target_ids.extend(thread.str("target-id").map(str::to_owned));
                        }
                    }
                }
            }
        }
        assert!(files >= 6, "{files} transcripts in {}", dir.display());
        for reason in [
            "breakpoint-hit",
            "end-stepping-range",
            "function-finished",
            "exited-normally",
            "signal-received",
        ] {
            assert!(reasons.contains(reason), "no {reason} stop in {reasons:?}");
        }
        assert!(
            target_ids.iter().all(|id| id.starts_with("Thread ")),
            "{target_ids:?}"
        );
        assert!(target_ids.len() >= 3, "{target_ids:?}");
    }
}
