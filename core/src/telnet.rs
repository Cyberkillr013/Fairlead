//! Telnet (RFC 854 and the options that servers use). Nothing here is encrypted, and
//! nothing in the protocol proves who the server is. The app has to say so.

use std::io::Read;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use zeroize::Zeroizing;

use crate::wire::{Endpoint, Wire, explain};

const IAC: u8 = 255;
const DONT: u8 = 254;
const DO: u8 = 253;
const WONT: u8 = 252;
const WILL: u8 = 251;
const SB: u8 = 250;
const INTERRUPT: u8 = 244;
/// Ends what a server throws away after Control-C.
const DATA_MARK: u8 = 242;
const SE: u8 = 240;

const BINARY: u8 = 0;
const ECHO: u8 = 1;
const SUPPRESS_GO_AHEAD: u8 = 3;
const TERMINAL_TYPE: u8 = 24;
const WINDOW_SIZE: u8 = 31;

/// A server has no reason to send more in one option.
const MAX_OPTION: usize = 512;
const MAX_LINE: usize = 4096;

/// What the server waits for at the start, as far as its text tells.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TelnetPrompt {
    Username,
    Password,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum State {
    Text,
    /// After a carriage return, which a server may follow with a NUL that means nothing.
    Return,
    Command,
    /// After a data mark on its own. Unix servers send the IAC before it as urgent data,
    /// which arrives apart from the rest or, through a tunnel, not at all.
    Mark,
    /// After WILL, WONT, DO or DONT.
    Option(u8),
    Sub,
    SubCommand,
}

/// The protocol without the network, so that it can be tested byte by byte.
struct Codec {
    state: State,
    sub: Vec<u8>,
    /// Options the server uses, and options we use, as agreed.
    theirs: [bool; 256],
    ours: [bool; 256],
    size: (u16, u16),
    /// What the user typed while the server doesn't echo. It is sent with Return.
    line: Vec<u8>,
}

#[derive(Default, Debug, PartialEq, Eq)]
struct Output {
    /// For the terminal.
    show: Vec<u8>,
    /// For the server.
    send: Vec<u8>,
}

impl Codec {
    fn new(columns: u16, rows: u16) -> Self {
        Self { state: State::Text, sub: Vec::new(), theirs: [false; 256], ours: [false; 256], size: (columns, rows), line: Vec::new() }
    }

    fn receive(&mut self, bytes: &[u8]) -> Output {
        let mut out = Output::default();
        for &b in bytes {
            if self.state == State::Mark {
                // In UTF-8, that byte is only text if another one of the same character follows.
                if b & 0xc0 == 0x80 {
                    out.show.push(DATA_MARK);
                }
                self.state = State::Text;
            }
            self.state = match self.state {
                State::Text | State::Return if b == DATA_MARK => State::Mark,
                State::Text | State::Return if b == IAC => State::Command,
                State::Return if b == 0 => State::Text,
                State::Text | State::Return => {
                    out.show.push(b);
                    if b == b'\r' && !self.theirs[usize::from(BINARY)] { State::Return } else { State::Text }
                }
                State::Command => match b {
                    IAC => {
                        out.show.push(IAC);
                        State::Text
                    }
                    WILL | WONT | DO | DONT => State::Option(b),
                    SB => {
                        self.sub.clear();
                        State::Sub
                    }
                    _ => State::Text,
                },
                State::Option(command) => {
                    self.negotiate(command, b, &mut out.send);
                    State::Text
                }
                State::Mark => State::Text, // Handled above.
                State::Sub if b == IAC => State::SubCommand,
                State::Sub => {
                    self.option_byte(b);
                    State::Sub
                }
                State::SubCommand if b == IAC => {
                    self.option_byte(b);
                    State::Sub
                }
                State::SubCommand => {
                    // Anything but the proper end is a broken option, so it is dropped.
                    if b == SE && self.sub == [TERMINAL_TYPE, 1] && self.ours[usize::from(TERMINAL_TYPE)] {
                        out.send.extend([IAC, SB, TERMINAL_TYPE, 0]);
                        out.send.extend(b"XTERM-256COLOR");
                        out.send.extend([IAC, SE]);
                    }
                    self.sub.clear();
                    State::Text
                }
            };
        }
        out
    }

    fn option_byte(&mut self, b: u8) {
        if self.sub.len() < MAX_OPTION {
            self.sub.push(b);
        }
    }

    /// Answers only what changes something. Otherwise two sides could answer each other forever.
    fn negotiate(&mut self, command: u8, option: u8, send: &mut Vec<u8>) {
        let at = usize::from(option);
        match command {
            WILL | WONT => {
                let on = command == WILL && matches!(option, ECHO | SUPPRESS_GO_AHEAD | BINARY);
                if on != self.theirs[at] {
                    self.theirs[at] = on;
                    send.extend([IAC, if on { DO } else { DONT }, option]);
                    if on && option == ECHO {
                        // The server shows what is typed from now on, so it needs all of it.
                        send.append(&mut self.line);
                    }
                } else if command == WILL && !on {
                    send.extend([IAC, DONT, option]);
                }
            }
            _ => {
                let on = command == DO && matches!(option, TERMINAL_TYPE | WINDOW_SIZE | SUPPRESS_GO_AHEAD | BINARY);
                if on != self.ours[at] {
                    self.ours[at] = on;
                    send.extend([IAC, if on { WILL } else { WONT }, option]);
                    if on && option == WINDOW_SIZE {
                        send.extend(self.window_size());
                    }
                } else if command == DO && !on {
                    send.extend([IAC, WONT, option]);
                }
            }
        }
    }

    fn window_size(&self) -> Vec<u8> {
        let mut out = vec![IAC, SB, WINDOW_SIZE];
        for b in [self.size.0.to_be_bytes(), self.size.1.to_be_bytes()].concat() {
            out.extend(if b == IAC { &[IAC, IAC][..] } else { std::slice::from_ref(&b) });
        }
        out.extend([IAC, SE]);
        out
    }

    fn resize(&mut self, columns: u16, rows: u16) -> Vec<u8> {
        if self.size == (columns, rows) {
            return Vec::new();
        }
        self.size = (columns, rows);
        if self.ours[usize::from(WINDOW_SIZE)] { self.window_size() } else { Vec::new() }
    }

    fn escaped(&self, bytes: &[u8]) -> Vec<u8> {
        let binary = self.ours[usize::from(BINARY)];
        let mut out = Vec::with_capacity(bytes.len() + 2);
        for &b in bytes {
            out.push(b);
            match b {
                IAC => out.push(IAC),
                b'\r' if !binary => out.push(0),
                _ => {}
            }
        }
        out
    }

    /// Keys from the terminal. A server that doesn't echo gets whole lines, and the
    /// user sees them as they type.
    fn typed(&mut self, bytes: &[u8]) -> Output {
        if self.theirs[usize::from(ECHO)] {
            return Output { show: Vec::new(), send: self.escaped(bytes) };
        }
        let mut out = Output::default();
        if bytes.first() == Some(&0x1b) {
            return out; // An arrow or function key means nothing here.
        }
        for &b in bytes {
            match b {
                b'\r' | b'\n' => {
                    let line = std::mem::take(&mut self.line);
                    out.send.extend(self.escaped(&line));
                    out.send.extend(b"\r\n");
                    out.show.extend(b"\r\n");
                }
                0x7f | 0x08 => {
                    // All bytes of one character.
                    while let Some(last) = self.line.pop() {
                        if last & 0xc0 != 0x80 {
                            out.show.extend(b"\x08 \x08");
                            break;
                        }
                    }
                }
                0x03 => {
                    self.line.clear();
                    out.send.extend([IAC, INTERRUPT]);
                    out.show.extend(b"^C\r\n");
                }
                0x20.. | b'\t' if self.line.len() < MAX_LINE => {
                    self.line.push(b);
                    out.show.push(b);
                }
                0x20.. | b'\t' => {}
                _ => {
                    let line = std::mem::take(&mut self.line);
                    out.send.extend(self.escaped(&line));
                    out.send.push(b);
                }
            }
        }
        out
    }

    /// A line that never shows up in the terminal through us.
    fn secret(&self, text: &str) -> Vec<u8> {
        let mut out = self.escaped(text.as_bytes());
        // The same as Return in `typed`. In binary mode, a NUL would count as typed too.
        out.extend(if self.theirs[usize::from(ECHO)] { self.escaped(b"\r") } else { b"\r\n".to_vec() });
        out
    }
}

/// Finds the first questions for a username and a password in the server's text.
#[derive(Default)]
struct Prompts {
    line: String,
    in_escape: bool,
    username: bool,
    password: bool,
    /// The user types by themselves, or the password was asked for: nothing more to find.
    done: bool,
}

impl Prompts {
    fn look(&mut self, text: &[u8]) -> Option<TelnetPrompt> {
        if self.done {
            return None;
        }
        for c in String::from_utf8_lossy(text).chars() {
            match c {
                '\u{1b}' => self.in_escape = true,
                _ if self.in_escape => self.in_escape = !c.is_ascii_alphabetic(),
                '\r' | '\n' => self.line.clear(),
                _ if self.line.len() < 200 => self.line.push(c),
                _ => {}
            }
        }
        let line = self.line.trim_end().to_lowercase();
        let line = line.strip_suffix(':')?;
        if line.ends_with("password") && !self.password {
            self.password = true;
            self.done = true;
            return Some(TelnetPrompt::Password);
        }
        if ["login", "username", "user name", "user"].iter().any(|w| line.ends_with(w)) && !self.username {
            self.username = true;
            return Some(TelnetPrompt::Username);
        }
        None
    }
}

/// What happens on a connection. Called on its own thread, which waits, so that a
/// server that sends a lot can't fill the memory.
#[uniffi::export(with_foreign)]
pub trait TelnetEvents: Send + Sync {
    fn connected(&self);
    /// For the terminal.
    fn received(&self, data: Vec<u8>);
    /// Comes at most once for each kind, and not after the user has typed something.
    fn asked(&self, prompt: TelnetPrompt);
    /// The last event. Without a problem, the server ended the session properly.
    fn closed(&self, problem: Option<String>);
}

struct Shared {
    codec: Codec,
    prompts: Prompts,
    outbox: Option<Sender<Vec<u8>>>,
    wire: Option<Wire>,
}

impl Shared {
    fn send(&self, bytes: Vec<u8>) {
        if let Some(outbox) = self.outbox.as_ref().filter(|_| !bytes.is_empty()) {
            let _ = outbox.send(bytes);
        }
    }
}

/// One Telnet connection. It closes when it is released.
#[derive(uniffi::Object)]
pub struct TelnetConnection {
    shared: Arc<Mutex<Shared>>,
    closed: Arc<AtomicBool>,
}

fn lock(shared: &Mutex<Shared>) -> MutexGuard<'_, Shared> {
    shared.lock().unwrap_or_else(PoisonError::into_inner)
}

#[uniffi::export]
impl TelnetConnection {
    /// Starts to connect and returns at once.
    #[uniffi::constructor]
    pub fn open(to: Endpoint, columns: u16, rows: u16, events: Arc<dyn TelnetEvents>) -> Self {
        let shared =
            Arc::new(Mutex::new(Shared { codec: Codec::new(columns, rows), prompts: Prompts::default(), outbox: None, wire: None }));
        let closed = Arc::new(AtomicBool::new(false));
        let connection = Self { shared: shared.clone(), closed: closed.clone() };
        std::thread::spawn(move || {
            let end = run(&to, &shared, &closed, &*events);
            let mut shared = lock(&shared);
            shared.outbox = None;
            if let Some(wire) = shared.wire.take() {
                wire.shutdown();
            }
            drop(shared);
            if !closed.swap(true, Ordering::SeqCst) {
                events.closed(end.err());
            }
        });
        connection
    }

    /// What the user typed. Returns what the terminal should show for it.
    pub fn typed(&self, data: Vec<u8>) -> Vec<u8> {
        let mut shared = lock(&self.shared);
        shared.prompts.done = true;
        let out = shared.codec.typed(&data);
        shared.send(out.send);
        out.show
    }

    /// Answers a [`TelnetPrompt`]. The text isn't shown, but it isn't encrypted either.
    pub fn answer(&self, text: String) {
        let text = Zeroizing::new(text);
        let shared = lock(&self.shared);
        shared.send(shared.codec.secret(&text));
    }

    pub fn resize(&self, columns: u16, rows: u16) {
        let mut shared = lock(&self.shared);
        let bytes = shared.codec.resize(columns, rows);
        shared.send(bytes);
    }

    /// Ends the connection. No event follows.
    pub fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        if let Some(wire) = &lock(&self.shared).wire {
            wire.shutdown();
        }
    }
}

impl Drop for TelnetConnection {
    fn drop(&mut self) {
        self.close();
    }
}

fn run(to: &Endpoint, shared: &Mutex<Shared>, closed: &AtomicBool, events: &dyn TelnetEvents) -> Result<(), String> {
    let mut wire = Wire::connect(to)?;
    {
        let mut shared = lock(shared);
        shared.outbox = Some(wire.outbox().map_err(|e| explain(&e))?);
        shared.wire = Some(wire.try_clone().map_err(|e| explain(&e))?);
    }
    // `close` may have been called before there was anything to shut down.
    if closed.load(Ordering::SeqCst) {
        return Ok(());
    }
    events.connected();
    let mut buffer = vec![0; 16 * 1024];
    loop {
        let count = match wire.read(&mut buffer) {
            Ok(0) => return Ok(()),
            Ok(count) => count,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(explain(&e)),
        };
        let (show, prompt) = {
            let mut shared = lock(shared);
            let out = shared.codec.receive(&buffer[..count]);
            shared.send(out.send);
            let prompt = shared.prompts.look(&out.show);
            (out.show, prompt)
        };
        if closed.load(Ordering::SeqCst) {
            return Ok(());
        }
        if !show.is_empty() {
            events.received(show);
        }
        if let Some(prompt) = prompt {
            events.asked(prompt);
        }
    }
}

#[cfg(test)]
#[path = "telnet_tests.rs"]
mod tests;
