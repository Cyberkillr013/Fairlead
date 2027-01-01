//! A VNC client: the Remote Framebuffer protocol (RFC 6143) with Apple's sign-in for
//! Macs. The picture, keys and clipboard are not encrypted. The app has to say so.

mod auth;
mod decode;

use std::io::{BufReader, ErrorKind, Read, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use zeroize::Zeroizing;

use crate::wire::{Endpoint, Wire, explain};
use decode::{Patch, Unzip, bytes, u8_, u16_, u32_};

/// The largest picture: 8K with room to spare, 256 MB. A server chooses the size.
const MAX_PIXELS: usize = 64 * 1024 * 1024;
const MAX_SIDE: usize = 16_384;
const MAX_CURSOR: usize = 512;
/// Text for the clipboard. The rest is dropped.
const MAX_TEXT: usize = 1024 * 1024;

const NO_PASSWORD: u8 = 1;
const VNC_PASSWORD: u8 = 2;
const APPLE: u8 = 30;

/// Why a connection ended.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum VncEnd {
    /// The server didn't accept the name or password.
    SignIn {
        message: String,
    },
    /// The server can only do something that Fairlead can't, so trying again is no use.
    Unsupported {
        message: String,
    },
    Lost {
        message: String,
    },
}
use VncEnd as End;

impl From<std::io::Error> for End {
    fn from(e: std::io::Error) -> Self {
        Self::Lost { message: explain(&e) }
    }
}

fn broken() -> End {
    End::Lost { message: "The server sent something that isn't valid VNC.".into() }
}

fn unsupported(message: &str) -> End {
    End::Unsupported { message: message.into() }
}

/// The part of the picture that changed, as rows of blue, green, red and 255.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct VncChange {
    /// Of the whole picture.
    pub width: u32,
    pub height: u32,
    pub x: u32,
    pub y: u32,
    pub part_width: u32,
    pub part_height: u32,
    pub pixels: Vec<u8>,
}

/// The server's pointer, as rows of blue, green, red and alpha. Empty for none.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct VncCursor {
    pub width: u32,
    pub height: u32,
    /// The point that clicks.
    pub x: u32,
    pub y: u32,
    pub pixels: Vec<u8>,
}

/// What happens on a connection. Called on its own thread.
#[uniffi::export(with_foreign)]
pub trait VncEvents: Send + Sync {
    /// Answer with [`VncConnection::sign_in`], however long that takes.
    fn asked(&self, needs_username: bool);
    fn connected(&self, name: String);
    /// Look with [`VncConnection::take_change`]. Doesn't come again before that.
    fn changed(&self);
    fn cursor(&self, cursor: VncCursor);
    fn copied(&self, text: String);
    fn bell(&self);
    /// The last event.
    fn closed(&self, end: VncEnd);
}

#[derive(Default)]
struct Picture {
    width: usize,
    height: usize,
    /// Four bytes each.
    pixels: Vec<u8>,
    /// Left, top, right and bottom of what the app hasn't seen.
    changed: Option<[usize; 4]>,
}

impl Picture {
    fn resize(&mut self, width: usize, height: usize) -> Result<(), End> {
        if width == 0 || height == 0 || width > MAX_SIDE || height > MAX_SIDE || width * height > MAX_PIXELS {
            return Err(unsupported("The server's screen has a size that Fairlead can't show."));
        }
        self.pixels = [0, 0, 0, 255].repeat(width * height);
        (self.width, self.height) = (width, height);
        self.changed = Some([0, 0, width, height]);
        Ok(())
    }

    fn contains(&self, x: usize, y: usize, w: usize, h: usize) -> bool {
        x + w <= self.width && y + h <= self.height
    }

    fn mark(&mut self, x: usize, y: usize, w: usize, h: usize) {
        let [l, t, r, b] = self.changed.unwrap_or([x, y, x + w, y + h]);
        self.changed = Some([l.min(x), t.min(y), r.max(x + w), b.max(y + h)]);
    }

    fn put(&mut self, x: usize, y: usize, patch: &Patch) {
        for (i, row) in patch.pixels.chunks_exact(patch.width).enumerate() {
            let at = ((y + i) * self.width + x) * 4;
            for (to, p) in self.pixels[at..at + row.len() * 4].as_chunks_mut::<4>().0.iter_mut().zip(row) {
                *to = (p | 0xff00_0000).to_le_bytes();
            }
        }
        self.mark(x, y, patch.width, patch.height);
    }

    fn copy(&mut self, from: (usize, usize), to: (usize, usize), w: usize, h: usize) {
        let row = |i: usize| if to.1 > from.1 { h - 1 - i } else { i }; // the two may overlap
        for i in (0..h).map(row) {
            let at = ((from.1 + i) * self.width + from.0) * 4;
            self.pixels.copy_within(at..at + w * 4, ((to.1 + i) * self.width + to.0) * 4);
        }
        self.mark(to.0, to.1, w, h);
    }

    fn take(&mut self) -> Option<VncChange> {
        let [l, t, r, b] = self.changed.take()?;
        let mut pixels = Vec::with_capacity((r - l) * (b - t) * 4);
        for row in t..b {
            pixels.extend_from_slice(&self.pixels[(row * self.width + l) * 4..(row * self.width + r) * 4]);
        }
        let n = |v: usize| v as u32;
        Some(VncChange {
            width: n(self.width),
            height: n(self.height),
            x: n(l),
            y: n(t),
            part_width: n(r - l),
            part_height: n(b - t),
            pixels,
        })
    }
}

type Login = (Zeroizing<String>, Zeroizing<String>);

struct Shared {
    wire: Mutex<Option<Wire>>,
    outbox: Mutex<Option<Sender<Vec<u8>>>>,
    picture: Mutex<Picture>,
    /// The app knows of a change and hasn't looked yet.
    told: AtomicBool,
    closed: AtomicBool,
    /// Signed in, so keys and clicks make sense.
    ready: AtomicBool,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Shared {
    fn send(&self, bytes: Vec<u8>) {
        if let Some(outbox) = &*lock(&self.outbox) {
            let _ = outbox.send(bytes);
        }
    }
}

/// One connection to a VNC server. It closes when it is released.
#[derive(uniffi::Object)]
pub struct VncConnection {
    shared: Arc<Shared>,
    login: Mutex<Option<Sender<Login>>>,
    view_only: bool,
}

#[uniffi::export]
impl VncConnection {
    /// Starts to connect and returns at once.
    ///
    /// - `apple_only`: accept nothing but Apple's sign-in with a name and password, so that
    ///   no server can ask for less.
    #[uniffi::constructor]
    pub fn open(to: Endpoint, apple_only: bool, view_only: bool, events: Arc<dyn VncEvents>) -> Self {
        let shared = Arc::new(Shared {
            wire: Mutex::default(),
            outbox: Mutex::default(),
            picture: Mutex::default(),
            told: AtomicBool::new(false),
            closed: AtomicBool::new(false),
            ready: AtomicBool::new(false),
        });
        let (login, logins) = channel();
        let connection = Self { shared: shared.clone(), login: Mutex::new(Some(login)), view_only };
        std::thread::spawn(move || {
            let end = run(&to, apple_only, &shared, &logins, &*events).unwrap_err();
            shared.ready.store(false, Ordering::SeqCst);
            *lock(&shared.outbox) = None;
            if let Some(wire) = lock(&shared.wire).take() {
                wire.shutdown();
            }
            if !shared.closed.swap(true, Ordering::SeqCst) {
                events.closed(end);
            }
        });
        connection
    }

    pub fn sign_in(&self, username: String, password: String) {
        let login = (Zeroizing::new(username), Zeroizing::new(password));
        if let Some(sender) = &*lock(&self.login) {
            let _ = sender.send(login);
        }
    }

    pub fn take_change(&self) -> Option<VncChange> {
        self.shared.told.store(false, Ordering::SeqCst);
        lock(&self.shared.picture).take()
    }

    /// `buttons`: 1 left, 2 middle, 4 right, 8 and 16 the wheel, 32 and 64 the wheel sideways.
    pub fn pointer(&self, x: u32, y: u32, buttons: u8) {
        let small = |v: u32| u16::try_from(v).unwrap_or(u16::MAX).to_be_bytes();
        self.act([&[5, buttons][..], &small(x), &small(y)].concat());
    }

    /// `key` is an X11 keysym.
    pub fn key(&self, key: u32, down: bool) {
        self.act([&[4, u8::from(down), 0, 0][..], &key.to_be_bytes()].concat());
    }

    /// Puts text on the server's clipboard. What Latin-1 doesn't have becomes "?".
    pub fn copy(&self, text: String) {
        let text: Vec<u8> = text.replace("\r\n", "\n").chars().take(MAX_TEXT).map(|c| u8::try_from(u32::from(c)).unwrap_or(b'?')).collect();
        self.act([&[6, 0, 0, 0][..], &(text.len() as u32).to_be_bytes(), &text].concat());
    }

    /// Ends the connection. No event follows.
    pub fn close(&self) {
        self.shared.closed.store(true, Ordering::SeqCst);
        *lock(&self.login) = None;
        if let Some(wire) = &*lock(&self.shared.wire) {
            wire.shutdown();
        }
    }
}

impl VncConnection {
    fn act(&self, message: Vec<u8>) {
        if !self.view_only && self.shared.ready.load(Ordering::SeqCst) {
            self.shared.send(message);
        }
    }
}

impl Drop for VncConnection {
    fn drop(&mut self) {
        self.close();
    }
}

/// Text from the server that is safe to show.
fn clean(text: &[u8], max: usize) -> String {
    String::from_utf8_lossy(text).chars().filter(|c| !crate::validate::hides_text(*c)).take(max).collect()
}

fn reason(from: &mut impl Read) -> Result<String, End> {
    let size = u32_(from)? as usize;
    if size > 10_000 { Err(broken()) } else { Ok(clean(&bytes(from, size)?, 300)) }
}

fn run(to: &Endpoint, apple_only: bool, shared: &Shared, logins: &Receiver<Login>, events: &dyn VncEvents) -> Result<(), End> {
    let mut wire = Wire::connect(to).map_err(|message| End::Lost { message })?;
    *lock(&shared.wire) = Some(wire.try_clone()?);
    // `close` may have been called before there was anything to shut down.
    if shared.closed.load(Ordering::SeqCst) {
        return Err(broken());
    }
    let mut from = BufReader::with_capacity(64 * 1024, wire.try_clone()?);
    sign_in(&mut from, &mut wire, apple_only, logins, events)?;

    wire.write_all(&[1])?; // others may stay connected
    let (width, height) = (usize::from(u16_(&mut from)?), usize::from(u16_(&mut from)?));
    bytes(&mut from, 16)?; // its own pixels don't matter, since we ask for ours
    let size = u32_(&mut from)? as usize;
    if size > 10_000 {
        return Err(broken());
    }
    let name = clean(&bytes(&mut from, size)?, 200);
    lock(&shared.picture).resize(width, height)?;

    // 32 bits with 8 for each color: 0x00RRGGBB, the lowest byte first.
    let mut hello = vec![0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0];
    let known: [i32; 9] = [ZRLE, HEXTILE, RRE, COPY, RAW, CURSOR, SIZE, SIZE_EXTENDED, LAST];
    hello.extend([2, 0, 0, known.len() as u8]);
    hello.extend(known.iter().flat_map(|e| e.to_be_bytes()));
    hello.extend(request(false, width, height));
    wire.write_all(&hello)?;
    *lock(&shared.outbox) = Some(wire.outbox()?);
    shared.ready.store(true, Ordering::SeqCst);
    events.connected(name);
    watch(&mut from, shared, events)
}

/// Asks for the next picture. An incremental one only comes once something has changed.
fn request(incremental: bool, width: usize, height: usize) -> Vec<u8> {
    [&[3, u8::from(incremental), 0, 0, 0, 0][..], &(width as u16).to_be_bytes(), &(height as u16).to_be_bytes()].concat()
}

fn sign_in(from: &mut impl Read, to: &mut Wire, apple_only: bool, logins: &Receiver<Login>, events: &dyn VncEvents) -> Result<(), End> {
    let hello = bytes(from, 12)?;
    let number = |at: std::ops::Range<usize>| std::str::from_utf8(&hello[at]).ok()?.parse::<u32>().ok();
    let (Some(major), Some(minor)) = (number(4..7), number(8..11)) else {
        return Err(unsupported("This isn't a VNC server."));
    };
    if &hello[..4] != b"RFB " || major < 3 {
        return Err(unsupported("This isn't a VNC server."));
    }
    // Macs say 3.889 and RealVNC says 4 or 5. All of them know 3.8.
    let minor = if major > 3 || minor >= 8 {
        8
    } else if minor == 7 {
        7
    } else {
        3
    };
    to.write_all(format!("RFB 003.{minor:03}\n").as_bytes())?;

    let refused =
        |from: &mut _| -> Result<End, End> { Ok(End::Lost { message: format!("The server refused the connection: {}", reason(from)?) }) };
    let offered = if minor == 3 {
        match u32_(from)? {
            0 => return Err(refused(from)?),
            kind => vec![u8::try_from(kind).unwrap_or(0)],
        }
    } else {
        match u8_(from)? {
            0 => return Err(refused(from)?),
            count => bytes(from, usize::from(count))?,
        }
    };
    // The server's order, except that Apple's way needs a name that VNC usually has not.
    let usual = offered.iter().copied().find(|k| !apple_only && [NO_PASSWORD, VNC_PASSWORD].contains(k));
    let kind = usual.or(offered.contains(&APPLE).then_some(APPLE)).ok_or_else(|| {
        unsupported(if apple_only {
            "This computer doesn't offer Apple's sign-in. Turn on Remote Management or Screen Sharing there, or use the VNC protocol for other computers."
        } else {
            "This server only accepts kinds of sign-in that Fairlead doesn't know."
        })
    })?;
    if minor > 3 {
        to.write_all(&[kind])?;
    }
    let ask = |needs_username| -> Result<Login, End> {
        events.asked(needs_username);
        logins.recv().map_err(|_| broken()) // closed by the user
    };
    match kind {
        VNC_PASSWORD => {
            let challenge: [u8; 16] = bytes(from, 16)?.try_into().map_err(|_| broken())?;
            let (_, password) = ask(false)?;
            to.write_all(&auth::vnc_response(&password, challenge))?;
        }
        APPLE => {
            let (generator, size) = (u16_(from)?, usize::from(u16_(from)?));
            if !(64..=1024).contains(&size) {
                return Err(broken());
            }
            let (prime, theirs) = (bytes(from, size)?, bytes(from, size)?);
            let (username, password) = ask(true)?;
            let answer = auth::apple_response(&username, &password, generator, &prime, &theirs)
                .ok_or_else(|| unsupported("The username or password is too long, or the server's sign-in isn't safe."))?;
            to.write_all(&answer)?;
        }
        _ => {}
    }
    if kind == NO_PASSWORD && minor < 8 {
        return Ok(());
    }
    if u32_(from)? == 0 {
        return Ok(());
    }
    let message = if minor == 8 { reason(from).unwrap_or_default() } else { String::new() };
    Err(End::SignIn { message })
}

const RAW: i32 = 0;
const COPY: i32 = 1;
const RRE: i32 = 2;
const HEXTILE: i32 = 5;
const ZRLE: i32 = 16;
const SIZE: i32 = -223;
const LAST: i32 = -224;
const CURSOR: i32 = -239;
const SIZE_EXTENDED: i32 = -308;

/// Follows the session until it ends.
fn watch(from: &mut impl Read, shared: &Shared, events: &dyn VncEvents) -> Result<(), End> {
    let mut unzip = Unzip::new();
    loop {
        match u8_(from)? {
            0 => {
                update(from, &mut unzip, shared, events)?;
                if lock(&shared.picture).changed.is_some() && !shared.told.swap(true, Ordering::SeqCst) {
                    events.changed();
                }
            }
            1 => {
                // Colors for palettes, which we never ask for.
                bytes(from, 3)?;
                let count = usize::from(u16_(from)?);
                bytes(from, count * 6)?;
            }
            2 => events.bell(),
            3 => {
                bytes(from, 3)?;
                let size = u32_(from)? as usize;
                let text = bytes(from, size.min(MAX_TEXT))?;
                let rest = (size - text.len()) as u64;
                if std::io::copy(&mut from.take(rest), &mut std::io::sink())? != rest {
                    return Err(std::io::Error::from(ErrorKind::UnexpectedEof).into());
                }
                events.copied(text.iter().map(|b| char::from(*b)).collect());
            }
            _ => return Err(broken()),
        }
        if shared.closed.load(Ordering::SeqCst) {
            return Err(broken());
        }
    }
}

fn update(from: &mut impl Read, unzip: &mut Unzip, shared: &Shared, events: &dyn VncEvents) -> Result<(), End> {
    u8_(from)?;
    let count = u16_(from)?;
    let mut resized = false;
    for _ in 0..count {
        let [x, y, w, h] = [u16_(from)?, u16_(from)?, u16_(from)?, u16_(from)?].map(usize::from);
        let kind = u32_(from)? as i32;
        match kind {
            LAST => break,
            SIZE => {
                lock(&shared.picture).resize(w, h)?;
                resized = true;
                continue;
            }
            SIZE_EXTENDED => {
                let screens = usize::from(u8_(from)?);
                bytes(from, 3 + screens * 16)?;
                let mut picture = lock(&shared.picture);
                if y == 0 && (picture.width, picture.height) != (w, h) {
                    picture.resize(w, h)?;
                    resized = true;
                }
                continue;
            }
            CURSOR => {
                events.cursor(cursor(from, x, y, w, h)?);
                continue;
            }
            _ => {}
        }
        if !lock(&shared.picture).contains(x, y, w, h) {
            return Err(broken());
        }
        if w == 0 || h == 0 {
            if kind == ZRLE {
                return Err(broken());
            }
            continue;
        }
        let patch = match kind {
            RAW => decode::raw(from, w, h)?,
            RRE => decode::rre(from, w, h)?,
            HEXTILE => decode::hextile(from, w, h)?,
            ZRLE => decode::zrle(from, unzip, w, h)?,
            COPY => {
                let source = (usize::from(u16_(from)?), usize::from(u16_(from)?));
                let mut picture = lock(&shared.picture);
                if !picture.contains(source.0, source.1, w, h) {
                    return Err(broken());
                }
                picture.copy(source, (x, y), w, h);
                continue;
            }
            _ => return Err(broken()),
        };
        lock(&shared.picture).put(x, y, &patch);
    }
    let picture = lock(&shared.picture);
    shared.send(request(!resized, picture.width, picture.height));
    Ok(())
}

fn cursor(from: &mut impl Read, x: usize, y: usize, w: usize, h: usize) -> Result<VncCursor, End> {
    if w > MAX_CURSOR || h > MAX_CURSOR {
        return Err(broken());
    }
    let colors = bytes(from, w * h * 4)?;
    let line = w.div_ceil(8);
    let mask = bytes(from, line * h)?;
    let mut pixels = Vec::with_capacity(colors.len());
    for (i, p) in colors.as_chunks::<4>().0.iter().enumerate() {
        let (column, row) = (i % w, i / w);
        let shown = mask[row * line + column / 8] & (0x80 >> (column % 8)) != 0;
        pixels.extend(if shown { [p[0], p[1], p[2], 255] } else { [0; 4] });
    }
    let n = |v: usize| v as u32;
    Ok(VncCursor { width: n(w), height: n(h), x: n(x.min(w)), y: n(y.min(h)), pixels })
}

#[cfg(test)]
mod tests;
