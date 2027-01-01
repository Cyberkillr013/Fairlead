use std::io::Write;
use std::net::TcpListener;
use std::sync::mpsc::{Receiver, channel};
use std::time::Duration;

use super::*;

fn codec() -> Codec {
    Codec::new(80, 24)
}

fn sent(bytes: &[u8]) -> Output {
    Output { show: Vec::new(), send: bytes.to_vec() }
}

#[test]
fn text_and_commands_are_told_apart_wherever_they_are_split() {
    let stream =
        [b"a".as_slice(), &[IAC, IAC], b"b\r\0c\r\n", &[IAC, 241], &[IAC, WILL, ECHO], &[IAC, SB, 99, 1, IAC, IAC, 2, IAC, SE], b"d"]
            .concat();
    let whole = codec().receive(&stream);
    assert_eq!(whole.show, b"a\xffb\rc\r\nd");
    assert_eq!(whole.send, [IAC, DO, ECHO]);
    let mut split = codec();
    let mut out = Output::default();
    for b in stream {
        let more = split.receive(&[b]);
        out.show.extend(more.show);
        out.send.extend(more.send);
    }
    assert_eq!(out, whole);
}

#[test]
fn options_are_answered_once() {
    let mut c = codec();
    assert_eq!(c.receive(&[IAC, DO, WINDOW_SIZE]), sent(&[IAC, WILL, WINDOW_SIZE, IAC, SB, WINDOW_SIZE, 0, 80, 0, 24, IAC, SE]));
    assert_eq!(c.receive(&[IAC, DO, WINDOW_SIZE]), Output::default(), "agreed already");
    assert_eq!(c.receive(&[IAC, DONT, WINDOW_SIZE]), sent(&[IAC, WONT, WINDOW_SIZE]));
    assert_eq!(c.receive(&[IAC, DONT, WINDOW_SIZE]), Output::default());
    assert!(c.resize(100, 40).is_empty(), "not agreed any more");
    // Nothing that tells the server about this Mac, such as its environment.
    for option in (0..=255).filter(|o| ![BINARY, SUPPRESS_GO_AHEAD, TERMINAL_TYPE, WINDOW_SIZE].contains(o)) {
        assert_eq!(c.receive(&[IAC, DO, option]), sent(&[IAC, WONT, option]));
    }
}

#[test]
fn window_size_and_terminal_type() {
    let mut c = codec();
    c.receive(&[IAC, DO, WINDOW_SIZE]);
    assert_eq!(c.resize(255, 50), [IAC, SB, WINDOW_SIZE, 0, IAC, IAC, 0, 50, IAC, SE]);
    assert!(c.resize(255, 50).is_empty());
    assert_eq!(c.receive(&[IAC, SB, TERMINAL_TYPE, 1, IAC, SE]), Output::default(), "not agreed yet");
    c.receive(&[IAC, DO, TERMINAL_TYPE]);
    let answer = c.receive(&[IAC, SB, TERMINAL_TYPE, 1, IAC, SE]).send;
    assert_eq!(answer, [&[IAC, SB, TERMINAL_TYPE, 0][..], b"XTERM-256COLOR", &[IAC, SE]].concat());
}

#[test]
fn an_endless_option_does_not_fill_the_memory() {
    let mut c = codec();
    c.receive(&[IAC, SB]);
    c.receive(&vec![7; 1_000_000]);
    assert!(c.sub.len() <= MAX_OPTION);
    assert_eq!(c.receive(&[IAC, SE, b'x']).show, b"x");
}

#[test]
fn a_server_that_echoes_gets_every_key() {
    let mut c = codec();
    c.receive(&[IAC, WILL, ECHO]);
    assert_eq!(c.typed(b"a\r\x1b[A\xff"), sent(b"a\r\0\x1b[A\xff\xff"));
}

#[test]
fn without_an_echo_lines_are_edited_here() {
    let mut c = codec();
    let out = c.typed("ab\u{e9}\u{7f}\r".as_bytes());
    assert_eq!(out.send, b"ab\r\n");
    assert_eq!(out.show, "ab\u{e9}\x08 \x08\r\n".as_bytes());
    assert_eq!(c.typed(b"\x1b[A"), Output::default());
    c.typed(b"half");
    assert_eq!(c.typed(b"\x03").send, [IAC, INTERRUPT]);
    c.typed(b"rest");
    assert_eq!(c.receive(&[IAC, WILL, ECHO]).send, [&[IAC, DO, ECHO][..], b"rest"].concat(), "nothing typed gets lost");
}

#[test]
fn an_answer_is_never_shown() {
    let mut c = codec();
    assert_eq!(c.secret("Fake\u{ff}"), "Fake\u{ff}\r\n".as_bytes());
    c.receive(&[IAC, WILL, ECHO]);
    assert_eq!(c.secret("Fake"), b"Fake\r\0");
    c.receive(&[IAC, DO, BINARY]);
    assert_eq!(c.secret("Fake"), b"Fake\r", "in binary mode, the server would take a NUL as typed");
}

#[test]
fn a_data_mark_without_its_iac_is_not_text() {
    let mut c = codec();
    assert_eq!(c.receive(b"\xf2^C\r\n$ ").show, b"^C\r\n$ ");
    assert_eq!(c.receive(&[b'a', DATA_MARK]).show, b"a");
    assert_eq!(c.receive(&[IAC, WILL, ECHO, b'b']).show, b"b", "also between two packets and before a command");
    let rare = "\u{a0000}".as_bytes(); // begins with the same byte
    assert_eq!(rare[0], DATA_MARK);
    assert_eq!(c.receive(rare).show, rare);
}

#[test]
fn prompts() {
    let look = |texts: &[&str]| -> Vec<TelnetPrompt> {
        let mut p = Prompts::default();
        texts.iter().filter_map(|t| p.look(t.as_bytes())).collect()
    };
    use TelnetPrompt::*;
    assert_eq!(look(&["Welcome\r\n\r\nhost lo", "gin: ", "ann\r\n", "Password: "]), [Username, Password]);
    assert_eq!(look(&["\x1b[1mUsername:\x1b[0m "]), [Username]);
    assert_eq!(look(&["Password:", "\r\nPassword:"]), [Password], "a wrong one isn't sent again");
    assert_eq!(look(&["Last login: yesterday\r\n$ ", "Change your password: now\r\n"]), []);
}

struct Log(Sender<String>);

impl TelnetEvents for Log {
    fn connected(&self) {
        self.0.send("connected".into()).unwrap();
    }
    fn received(&self, data: Vec<u8>) {
        self.0.send(format!("text {}", String::from_utf8_lossy(&data))).unwrap();
    }
    fn asked(&self, prompt: TelnetPrompt) {
        self.0.send(format!("asked {prompt:?}")).unwrap();
    }
    fn closed(&self, problem: Option<String>) {
        self.0.send(format!("closed {}", problem.unwrap_or_default())).unwrap();
    }
}

fn next(events: &Receiver<String>) -> String {
    events.recv_timeout(Duration::from_secs(5)).unwrap()
}

fn to(port: u16) -> Endpoint {
    Endpoint { host: "127.0.0.1".into(), port, socket: None, timeout_seconds: 5 }
}

#[test]
fn a_whole_session() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let (sender, events) = channel();
    let connection = TelnetConnection::open(to(listener.local_addr().unwrap().port()), 80, 24, Arc::new(Log(sender)));
    let (mut server, _) = listener.accept().unwrap();
    let expect = |server: &mut std::net::TcpStream, bytes: &[u8]| {
        let mut got = vec![0; bytes.len()];
        server.read_exact(&mut got).unwrap();
        assert_eq!(got, bytes);
    };
    assert_eq!(next(&events), "connected");
    server.write_all(b"login: ").unwrap();
    assert_eq!((next(&events), next(&events)), ("text login: ".into(), "asked Username".into()));
    connection.answer("ann".into());
    expect(&mut server, b"ann\r\n");
    server.write_all(&[&[IAC, WILL, ECHO][..], b"\r\nPassword: "].concat()).unwrap();
    expect(&mut server, &[IAC, DO, ECHO]);
    assert_eq!((next(&events), next(&events)), ("text \r\nPassword: ".into(), "asked Password".into()));
    connection.answer("Fake-Passw0rd".into());
    expect(&mut server, b"Fake-Passw0rd\r\0");
    connection.typed(b"q".to_vec());
    expect(&mut server, b"q");
    drop(server);
    assert_eq!(next(&events), "closed ");
}

#[test]
fn closing_is_quiet_and_refusals_are_explained() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let (sender, events) = channel();
    let connection = TelnetConnection::open(to(port), 80, 24, Arc::new(Log(sender)));
    let (mut server, _) = listener.accept().unwrap();
    assert_eq!(next(&events), "connected");
    connection.close();
    assert_eq!(server.read(&mut [0]).unwrap(), 0);
    drop(connection);
    assert!(events.recv_timeout(Duration::from_millis(300)).is_err());
    drop((server, listener));

    let (sender, events) = channel();
    let _refused = TelnetConnection::open(to(port), 80, 24, Arc::new(Log(sender)));
    assert!(next(&events).contains("refused"));
}

#[test]
fn a_tunnel_is_never_bypassed() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let mut through = to(listener.local_addr().unwrap().port());
    through.socket = Some("/nonexistent/fairlead".into());
    let (sender, events) = channel();
    let _connection = TelnetConnection::open(through, 80, 24, Arc::new(Log(sender)));
    assert!(next(&events).starts_with("closed "));
    assert!(listener.accept().is_err());
}
