//! Debug sessions: GDB/MI through `qnx-mac debug --interpreter mi2`, one child per session.
//!
//! [`mi`] reads and writes GDB/MI, [`model`] reads what GDB reports into the types the tools
//! return, and [`machine`] is a session's state machine. All three are free of I/O.

pub mod machine;
pub mod mi;
pub mod model;
