use std::env::consts::{ARCH, OS};
use std::ffi::{c_int, c_long, c_uint, c_void};
use std::io;
use std::ptr;
use std::thread;

// QNX's kernel calls, which live in QNX's C library. Rust can't read C
// headers, so each function is declared here by hand, with Rust types of
// the same size as the C ones.
unsafe extern "C" {
    fn ChannelCreate(flags: c_uint) -> c_int;
    fn ConnectAttach(nd: u32, pid: i32, chid: c_int, index: c_uint, flags: c_int) -> c_int;
    fn MsgSend(
        coid: c_int,
        smsg: *const c_void,
        sbytes: usize,
        rmsg: *mut c_void,
        rbytes: usize,
    ) -> c_long;
    fn MsgReceive(chid: c_int, msg: *mut c_void, bytes: usize, info: *mut c_void) -> i64;
    fn MsgReply(rcvid: i64, status: c_long, msg: *const c_void, bytes: usize) -> c_int;
}

/// ConnectAttach's index for a connection ID that isn't a file descriptor's number.
const SIDE_CHANNEL: c_uint = 0x4000_0000;

/// The largest message the server takes, in bytes.
const MAX_MESSAGE: usize = 32;

/// Starts a server thread with a channel of its own, and returns a connection to it.
fn start_server() -> io::Result<c_int> {
    let chid = unsafe { ChannelCreate(0) };
    if chid == -1 {
        return Err(io::Error::last_os_error());
    }
    thread::Builder::new()
        .name("server".into())
        .spawn(move || serve(chid))?;

    // Node 0 is this machine, process 0 is this process.
    let coid = unsafe { ConnectAttach(0, 0, chid, SIDE_CHANNEL, 0) };
    if coid == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(coid)
}

/// The server: receives each message and replies with it in capital letters.
fn serve(chid: c_int) {
    let mut message = [0u8; MAX_MESSAGE];
    loop {
        message.fill(0);
        let buf = message.as_mut_ptr().cast();
        // Blocks until a client sends. The kernel copies the message into `message`.
        let rcvid = unsafe { MsgReceive(chid, buf, MAX_MESSAGE, ptr::null_mut()) };
        if rcvid == -1 {
            eprintln!("server: MsgReceive failed: {}", io::Error::last_os_error());
            return;
        }
        let len = message.iter().take_while(|&&b| b != 0).count();
        let reply = shout(&message[..len]);
        let status = reply.len() as c_long;
        // Unblocks the client. The kernel copies `reply` into the client's buffer,
        // and the client's MsgSend returns `status`.
        unsafe { MsgReply(rcvid, status, reply.as_ptr().cast(), reply.len()) };
    }
}

/// What the server replies: the message in capital letters.
fn shout(message: &[u8]) -> Vec<u8> {
    message.to_ascii_uppercase()
}

/// The client: sends `text` to the server and waits for the reply.
fn send(coid: c_int, text: &str) -> io::Result<String> {
    assert!(text.len() <= MAX_MESSAGE, "message too long: {text:?}");
    let mut reply = [0u8; MAX_MESSAGE];
    let smsg = text.as_ptr().cast();
    let rmsg = reply.as_mut_ptr().cast();
    // Blocks until the server replies.
    let status = unsafe { MsgSend(coid, smsg, text.len(), rmsg, MAX_MESSAGE) };
    if status == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(String::from_utf8_lossy(&reply[..status as usize]).into_owned())
}

fn main() -> io::Result<()> {
    println!("Hello from {OS} on {ARCH}, process {}", std::process::id());
    let coid = start_server()?;
    let mut words: Vec<String> = std::env::args().skip(1).collect();
    if words.is_empty() {
        words = vec!["hello".into(), "qnx".into()];
    }
    for word in &words {
        let reply = send(coid, word)?;
        println!("sent {word:?}, got {reply:?}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shout_capitalizes() {
        assert_eq!(shout(b"qnx 8.0"), b"QNX 8.0");
    }

    #[test]
    fn the_server_replies() {
        let coid = start_server().unwrap();
        assert_eq!(send(coid, "message passing").unwrap(), "MESSAGE PASSING");
    }
}
