use std::net::{TcpListener, TcpStream};
use std::time::Duration;

use miniz_oxide::deflate::core::{CompressorOxide, create_comp_flags_from_zip_params};
use miniz_oxide::deflate::stream::deflate;

use super::*;

/// Compresses like a server: one stream for all rectangles.
struct Zip(Box<CompressorOxide>);

impl Zip {
    fn new() -> Self {
        Self(Box::new(CompressorOxide::new(create_comp_flags_from_zip_params(6, 1, 0))))
    }
    fn add(&mut self, data: &[u8]) -> Vec<u8> {
        let mut out = vec![0; data.len() * 2 + 1000];
        let step = deflate(&mut self.0, data, &mut out, miniz_oxide::MZFlush::Sync);
        assert_eq!(step.bytes_consumed, data.len());
        out.truncate(step.bytes_written);
        [&(out.len() as u32).to_be_bytes()[..], &out].concat()
    }
}

fn px(color: u32) -> [u8; 4] {
    color.to_le_bytes()
}
fn small(color: u32) -> [u8; 3] {
    [color as u8, (color >> 8) as u8, (color >> 16) as u8]
}

#[test]
fn raw_rre_and_hextile() {
    let raw = decode::raw(&mut &[px(1), px(0xff00_0002)].concat()[..], 2, 1).unwrap();
    assert_eq!(raw.pixels, [1, 2]);

    let rre = [&2u32.to_be_bytes()[..], &px(9), &px(5), &[0, 1, 0, 0, 0, 1, 0, 2], &px(6), &[0, 0, 0, 1, 0, 1, 0, 1]].concat();
    assert_eq!(decode::rre(&mut &rre[..], 2, 2).unwrap().pixels, [9, 5, 6, 5]);

    // 17 pixels wide, so two tiles: colors carry over to the second one.
    let mut hex = [&[2 | 4 | 8][..], &px(7), &px(8), &[1, 0x10, 0x00]].concat();
    hex.extend([8 | 16, 1]);
    hex.extend([&px(3)[..], &[0x00, 0x00]].concat());
    let got = decode::hextile(&mut &hex[..], 17, 1).unwrap().pixels;
    assert_eq!(got, [vec![7, 8], vec![7; 14], vec![3]].concat());
    let raw_tile = [&[1][..], &px(4), &px(5)].concat();
    assert_eq!(decode::hextile(&mut &raw_tile[..], 2, 1).unwrap().pixels, [4, 5]);
}

#[test]
fn zrle_in_all_its_forms_over_one_stream() {
    let (mut zip, mut unzip) = (Zip::new(), Unzip::new());
    let mut run = |tiles: &[u8], w, h| decode::zrle(&mut &zip.add(tiles)[..], &mut unzip, w, h).map(|p| p.pixels);
    assert_eq!(run(&[&[0][..], &small(1), &small(0xaabbcc)].concat(), 2, 1).unwrap(), [1, 0xaabbcc]);
    assert_eq!(run(&[&[1][..], &small(5)].concat(), 3, 2).unwrap(), [5; 6]);
    // Two colors are one bit each, and every row starts with a new byte.
    assert_eq!(run(&[&[2][..], &small(1), &small(2), &[0b0100_0000, 0b1000_0000]].concat(), 2, 2).unwrap(), [1, 2, 2, 1]);
    assert_eq!(run(&[&[3][..], &small(1), &small(2), &small(3), &[0b0001_1000]].concat(), 3, 1).unwrap(), [1, 2, 3]);
    let sixteen: Vec<u8> = (0..16).flat_map(small).collect();
    assert_eq!(run(&[&[16][..], &sixteen, &[0xf0, 0x10]].concat(), 3, 1).unwrap(), [15, 0, 1]);
    // Runs, one longer than a byte can say.
    assert_eq!(run(&[&[128][..], &small(7), &[255, 43], &small(8), &[0]].concat(), 60, 5).unwrap(), [vec![7; 299], vec![8]].concat());
    assert_eq!(run(&[&[130][..], &small(1), &small(2), &[0, 0x81, 1]].concat(), 3, 1).unwrap(), [1, 2, 2]);
    // Two tiles.
    assert_eq!(run(&[&[1][..], &small(1), &[1], &small(2)].concat(), 65, 1).unwrap(), [vec![1; 64], vec![2]].concat());
}

#[test]
fn zrle_that_makes_no_sense() {
    let run = |tiles: &[u8], w, h| decode::zrle(&mut &Zip::new().add(tiles)[..], &mut Unzip::new(), w, h).is_err();
    assert!(run(&[1, 0, 0], 1, 1), "too short");
    assert!(run(&[1, 0, 0, 0, 0], 1, 1), "too long");
    assert!(run(&[17], 1, 1) && run(&[129], 1, 1), "unknown kinds");
    assert!(run(&[&[3][..], &[0; 9], &[0xc0]].concat(), 1, 1), "a color that isn't in the palette");
    assert!(run(&[&[130][..], &[0; 6], &[2]].concat(), 1, 1), "the same with runs");
    assert!(run(&[&[128][..], &[0; 3], &[1]].concat(), 1, 1), "a run past the end");
    assert!(run(&vec![0; 50_000_000], 1, 1), "a lot of data in a few bytes");
    assert!(decode::zrle(&mut &[0xff; 8][..], &mut Unzip::new(), 4, 4).is_err(), "a huge length");
}

#[test]
fn random_bytes_are_errors_and_not_crashes() {
    let mut seed = 0x1234_5678_9abc_def0u64;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    for _ in 0..4000 {
        let data: Vec<u8> = (0..next() % 400).map(|_| (next() >> (next() % 8)) as u8 & if next() % 2 == 0 { 0x0f } else { 0xff }).collect();
        let (w, h) = (1 + next() as usize % 80, 1 + next() as usize % 80);
        let _ = decode::raw(&mut &data[..], w, h);
        let _ = decode::rre(&mut &data[..], w, h);
        let _ = decode::hextile(&mut &data[..], w, h);
        let _ = decode::zrle(&mut &data[..], &mut Unzip::new(), w, h);
        let _ = decode::zrle(&mut &Zip::new().add(&data)[..], &mut Unzip::new(), w, h);
        let _ = cursor(&mut &data[..], w, h, w, h);
        let shared = shared(w, h);
        let _ = watch(&mut &data[..], &shared, &Silent);
    }
}

struct Silent;
impl VncEvents for Silent {
    fn asked(&self, _: bool) {}
    fn connected(&self, _: String) {}
    fn changed(&self) {}
    fn cursor(&self, _: VncCursor) {}
    fn copied(&self, _: String) {}
    fn bell(&self) {}
    fn closed(&self, _: VncEnd) {}
}

fn shared(w: usize, h: usize) -> Shared {
    let mut picture = Picture::default();
    picture.resize(w, h).unwrap();
    Shared {
        wire: Mutex::default(),
        outbox: Mutex::default(),
        picture: Mutex::new(picture),
        told: AtomicBool::default(),
        closed: AtomicBool::default(),
        ready: AtomicBool::default(),
    }
}

#[test]
fn pictures() {
    let mut p = Picture::default();
    assert!(p.resize(0, 5).is_err() && p.resize(16_000, 16_000).is_err() && p.resize(usize::from(u16::MAX), 1).is_err());
    p.resize(4, 4).unwrap();
    assert_eq!(p.take().unwrap().pixels.len(), 64);
    assert_eq!(p.take(), None);
    p.put(1, 1, &Patch { width: 2, height: 1, pixels: vec![0x010203, 0x040506] });
    let change = p.take().unwrap();
    assert_eq!((change.x, change.y, change.part_width, change.part_height), (1, 1, 2, 1));
    assert_eq!(change.pixels, [3, 2, 1, 255, 6, 5, 4, 255]);
    // Onto itself, down and up.
    let column = |p: &Picture| (0..4).map(|y| p.pixels[y * 16]).collect::<Vec<_>>();
    p.put(0, 0, &Patch { width: 1, height: 4, pixels: vec![1, 2, 3, 4] });
    p.copy((0, 0), (0, 1), 1, 3);
    assert_eq!(column(&p), [1, 1, 2, 3]);
    p.copy((0, 1), (0, 0), 1, 3);
    assert_eq!(column(&p), [1, 2, 3, 3]);
}

struct Log(Sender<String>);
impl Log {
    fn say(&self, text: String) {
        let _ = self.0.send(text);
    }
}
impl VncEvents for Log {
    fn asked(&self, needs_username: bool) {
        self.say(format!("asked {needs_username}"));
    }
    fn connected(&self, name: String) {
        self.say(format!("connected {name}"));
    }
    fn changed(&self) {
        self.say("changed".into());
    }
    fn cursor(&self, c: VncCursor) {
        self.say(format!("cursor {}x{} {},{} {:?}", c.width, c.height, c.x, c.y, c.pixels));
    }
    fn copied(&self, text: String) {
        self.say(format!("copied {text}"));
    }
    fn bell(&self) {
        self.say("bell".into());
    }
    fn closed(&self, end: VncEnd) {
        self.say(format!("closed {end:?}"));
    }
}

struct Lab {
    server: TcpStream,
    events: Receiver<String>,
    client: VncConnection,
}

impl Lab {
    fn new(apple_only: bool, view_only: bool) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let to = Endpoint { host: "127.0.0.1".into(), port: listener.local_addr().unwrap().port(), socket: None, timeout_seconds: 5 };
        let (sender, events) = channel();
        let client = VncConnection::open(to, apple_only, view_only, Arc::new(Log(sender)));
        let server = listener.accept().unwrap().0;
        server.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        Self { server, events, client }
    }
    fn next(&self) -> String {
        self.events.recv_timeout(Duration::from_secs(5)).unwrap()
    }
    fn say(&mut self, data: &[u8]) {
        self.server.write_all(data).unwrap();
    }
    fn hear(&mut self, count: usize) -> Vec<u8> {
        let mut got = vec![0; count];
        self.server.read_exact(&mut got).unwrap();
        got
    }
    /// Lets the client in without a password.
    fn welcome(&mut self, w: u16, h: u16) {
        self.say(b"RFB 003.008\n");
        assert_eq!(self.hear(12), b"RFB 003.008\n");
        self.say(&[1, 1]);
        assert_eq!(self.hear(1), [1]);
        self.say(&[0; 4]);
        assert_eq!(self.hear(1), [1], "shared");
        self.say(&[&w.to_be_bytes()[..], &h.to_be_bytes(), &[0; 16], &4u32.to_be_bytes(), b"fa\nk"].concat());
        self.hear(20);
        let encodings = self.hear(4);
        self.hear(usize::from(encodings[3]) * 4);
        assert_eq!(self.hear(10)[..2], [3, 0], "asks for a whole picture");
        assert_eq!(self.next(), "connected fak");
    }
}

fn head(x: u16, y: u16, w: u16, h: u16, kind: i32) -> Vec<u8> {
    [&x.to_be_bytes()[..], &y.to_be_bytes(), &w.to_be_bytes(), &h.to_be_bytes(), &kind.to_be_bytes()].concat()
}

#[test]
fn a_session() {
    let mut lab = Lab::new(false, false);
    lab.welcome(4, 4);
    lab.say(&[&[0, 0, 0, 1][..], &head(0, 0, 1, 1, RAW), &px(0x112233)].concat());
    assert_eq!(lab.next(), "changed");
    assert_eq!(lab.hear(10), [3, 1, 0, 0, 0, 0, 0, 4, 0, 4], "only what changes from now on");
    let change = lab.client.take_change().unwrap();
    assert_eq!((change.width, change.part_width, change.pixels[..4].to_vec()), (4, 4, vec![0x33, 0x22, 0x11, 255]));

    lab.client.pointer(3, 70_000, 1);
    lab.client.key(0xff0d, true);
    lab.client.copy("a\r\n\u{e9}\u{20ac}".into());
    assert_eq!(lab.hear(6), [5, 1, 0, 3, 0xff, 0xff]);
    assert_eq!(lab.hear(8), [4, 1, 0, 0, 0, 0, 0xff, 0x0d]);
    assert_eq!(lab.hear(12), [6, 0, 0, 0, 0, 0, 0, 4, b'a', b'\n', 0xe9, b'?']);

    // A new size, the pointer, an early end, then a bell and some text.
    let pointer = [&head(1, 0, 2, 1, CURSOR)[..], &px(1), &px(2), &[0b0100_0000]].concat();
    lab.say(&[&[0, 0, 0xff, 0xff][..], &head(0, 0, 2, 3, SIZE), &pointer, &head(0, 0, 0, 0, LAST)].concat());
    assert_eq!(lab.next(), "cursor 2x1 1,0 [0, 0, 0, 0, 2, 0, 0, 255]");
    assert_eq!(lab.next(), "changed");
    assert_eq!(lab.hear(10), [3, 0, 0, 0, 0, 0, 0, 2, 0, 3], "the whole new picture");
    assert_eq!(lab.client.take_change().map(|c| (c.width, c.height)), Some((2, 3)));
    lab.say(&[2, 1, 0, 0, 0, 0, 1, 9, 9, 9, 9, 9, 9, 3, 0, 0, 0, 0, 0, 0, 2, b'h', 0xe9]);
    assert_eq!((lab.next(), lab.next()), ("bell".into(), "copied h\u{e9}".into()));
    lab.say(&[&[0, 0, 0, 1][..], &head(1, 0, 2, 1, RAW)].concat());
    assert!(lab.next().contains("isn't valid VNC"), "a rectangle outside the picture");
}

#[test]
fn passwords_and_refusals() {
    let mut lab = Lab::new(false, false);
    lab.say(b"RFB 005.000\n");
    assert_eq!(lab.hear(12), b"RFB 003.008\n");
    lab.say(&[2, 5, 2]);
    assert_eq!(lab.hear(1), [2]);
    lab.say(b"0123456789abcdef");
    assert_eq!(lab.next(), "asked false");
    lab.client.sign_in(String::new(), "Fake".into());
    assert_eq!(lab.hear(16), auth::vnc_response("Fake", *b"0123456789abcdef"));
    lab.say(&[&1u32.to_be_bytes()[..], &3u32.to_be_bytes(), b"No."].concat());
    assert_eq!(lab.next(), "closed SignIn { message: \"No.\" }");

    let refusals: [(&[u8], &str); 5] = [
        (b"HTTP/1.1 400", "isn't a VNC server"),
        (b"RFB 003.008\n\x01\x13", "doesn't know"),
        (b"RFB 003.008\n\x00\x00\x00\x00\x04Busy", "Busy"),
        (b"RFB 003.003\n\x00\x00\x00\x05", "doesn't know"),
        (b"RFB 003.008\n\x00\xff\xff\xff\xff", "isn't valid"),
    ];
    for (greeting, why) in refusals {
        let mut lab = Lab::new(false, false);
        lab.say(greeting);
        let end = lab.next();
        assert!(end.contains(why), "{end}");
    }
}

#[test]
fn a_mac_cannot_be_talked_into_less() {
    for offer in [&[1, 1][..], &[1, 2], &[2, 1, 2]] {
        let mut lab = Lab::new(true, false);
        lab.say(b"RFB 003.889\n");
        lab.say(offer);
        assert!(lab.next().contains("doesn't offer Apple's sign-in"));
    }
    let mut lab = Lab::new(true, false);
    lab.say(b"RFB 003.889\n");
    lab.hear(12);
    lab.say(&[3, 1, 2, 30]);
    assert_eq!(lab.hear(1), [30]);
    lab.say(&[&[0, 2, 0, 128][..], &[0xff; 128], &[5; 128]].concat());
    assert_eq!(lab.next(), "asked true");
    lab.client.sign_in("ann".into(), "Fake".into());
    lab.hear(256);
}

#[test]
fn looking_only_and_closing() {
    let mut lab = Lab::new(false, true);
    lab.welcome(4, 4);
    lab.client.pointer(1, 1, 1);
    lab.client.key(1, true);
    lab.client.copy("x".into());
    lab.say(&[&[0, 0, 0, 0][..]].concat());
    assert_eq!(lab.hear(10)[0], 3, "nothing but the request for more");
    lab.client.close();
    assert_eq!(lab.server.read(&mut [0]).unwrap(), 0);
    while let Ok(event) = lab.events.recv_timeout(Duration::from_millis(200)) {
        assert!(!event.starts_with("closed"), "{event}");
    }

    // While someone is asked for the password.
    let mut lab = Lab::new(false, false);
    lab.say(b"RFB 003.008\n");
    lab.say(&[1, 2]);
    lab.say(&[0; 16]);
    assert_eq!(lab.next(), "asked false");
    lab.client.close();
    lab.hear(13);
    assert_eq!(lab.server.read(&mut [0]).unwrap(), 0);
}
