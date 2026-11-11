//! Debug sessions: GDB/MI through `qnx-mac debug --interpreter mi2`, one child per session.
//!
//! [`mi`] reads and writes GDB/MI, [`model`] reads what GDB reports into the types the tools
//! return, and [`machine`] is a session's state machine; all three are free of I/O. [`actor`] is
//! the task that owns a session's child and drives its machine, and [`manager`] keeps the
//! sessions of the server.

pub mod actor;
pub mod machine;
pub mod manager;
pub mod mi;
pub mod model;
