//! A local SSH server for tests: fake-ssh-server <host key file> <password>
//! Listens on a free port on 127.0.0.1, prints the port, and only accepts that
//! password; with an empty one it lets everyone in without asking. Each sign-in
//! attempt is logged to stderr as "<method> <user>". macOS's own sshd can't check passwords without running as root.
//! With a third argument "jump" it also forwards connections, and logs every
//! connection, forward and (fake) password it gets.
//! With a fourth argument it offers the files in that folder over SFTP, with macOS's own server.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use russh::keys::load_secret_key;
use russh::server::{Auth, Config, Handler, Msg, Response, Server as _, Session};
use russh::{Channel, ChannelId, ChannelOpenFailure, MethodKind, MethodSet, server};
use tokio::net::{TcpListener, TcpStream};

struct Fake {
    password: Arc<str>,
    line: Vec<u8>,
    jump: bool,
    /// Channels that only carry another connection.
    forwards: HashSet<ChannelId>,
    /// Sessions that haven't said yet what they are for.
    waiting: HashMap<ChannelId, Channel<Msg>>,
    files: Option<Arc<str>>,
}

impl server::Server for Fake {
    type Handler = Self;
    fn new_client(&mut self, _: Option<std::net::SocketAddr>) -> Self {
        self.trace("connection");
        Self::new(self.password.clone(), self.jump, self.files.clone())
    }
}

impl Fake {
    fn new(password: Arc<str>, jump: bool, files: Option<Arc<str>>) -> Self {
        Self { password, line: Vec::new(), jump, forwards: HashSet::new(), waiting: HashMap::new(), files }
    }

    fn trace(&self, text: &str) {
        if self.jump {
            eprintln!("{text}");
        }
    }

    fn reject() -> Auth {
        Auth::Reject {
            proceed_with_methods: Some(MethodSet::from(&[MethodKind::Password, MethodKind::KeyboardInteractive][..])),
            partial_success: false,
        }
    }
}

impl Handler for Fake {
    type Error = russh::Error;

    async fn auth_none(&mut self, user: &str) -> Result<Auth, Self::Error> {
        eprintln!("none {user}");
        Ok(if self.password.is_empty() { Auth::Accept } else { Self::reject() })
    }

    async fn auth_password(&mut self, user: &str, password: &str) -> Result<Auth, Self::Error> {
        eprintln!("password {user}");
        self.trace(&format!("received {password}"));
        Ok(if password == &*self.password { Auth::Accept } else { Self::reject() })
    }

    /// Users starting with "otp" get a question that isn't about their password.
    async fn auth_keyboard_interactive<'a>(&'a mut self, user: &str, _: &str, response: Option<Response<'a>>) -> Result<Auth, Self::Error> {
        let Some(mut answers) = response else {
            eprintln!("keyboard-interactive {user}");
            let prompt = if user.starts_with("otp") { "One-time code: " } else { "Password: " };
            return Ok(Auth::Partial { name: "".into(), instructions: "".into(), prompts: vec![(prompt.into(), false)].into() });
        };
        let answer = answers.next().map(|a| a.as_ref().to_vec()).unwrap_or_default();
        self.trace(&format!("received {}", String::from_utf8_lossy(&answer)));
        let good = answer == self.password.as_bytes();
        Ok(if good { Auth::Accept } else { Self::reject() })
    }

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        self.waiting.insert(channel.id(), channel);
        Ok(())
    }

    async fn subsystem_request(&mut self, id: ChannelId, name: &str, session: &mut Session) -> Result<(), Self::Error> {
        let (Some(channel), Some(folder), "sftp") = (self.waiting.remove(&id), self.files.clone(), name) else {
            return session.channel_failure(id);
        };
        self.trace("files");
        let (ours, theirs) = std::os::unix::net::UnixStream::pair()?;
        std::process::Command::new("/usr/libexec/sftp-server")
            .args(["-d", &folder])
            .stdin(std::process::Stdio::from(std::os::fd::OwnedFd::from(theirs.try_clone()?)))
            .stdout(std::process::Stdio::from(std::os::fd::OwnedFd::from(theirs)))
            .spawn()?;
        ours.set_nonblocking(true)?;
        let mut there = tokio::net::UnixStream::from_std(ours)?;
        self.forwards.insert(id);
        session.channel_success(id)?;
        tokio::spawn(async move {
            let _ = tokio::io::copy_bidirectional(&mut channel.into_stream(), &mut there).await;
        });
        Ok(())
    }

    async fn channel_open_direct_tcpip(
        &mut self,
        channel: Channel<Msg>,
        host: &str,
        port: u32,
        _: &str,
        _: u32,
        reply: server::ChannelOpenHandle,
        _: &mut Session,
    ) -> Result<(), Self::Error> {
        if !self.jump {
            return Ok(());
        }
        self.trace(&format!("forward {host}:{port}"));
        let Ok(mut there) = TcpStream::connect((host, port as u16)).await else {
            reply.reject(ChannelOpenFailure::ConnectFailed).await;
            return Ok(());
        };
        self.forwards.insert(channel.id());
        reply.accept().await;
        tokio::spawn(async move {
            let _ = tokio::io::copy_bidirectional(&mut channel.into_stream(), &mut there).await;
        });
        Ok(())
    }

    async fn shell_request(&mut self, channel: ChannelId, session: &mut Session) -> Result<(), Self::Error> {
        self.waiting.remove(&channel);
        session.channel_success(channel)?;
        // The second line tries to read and then replace the Mac's clipboard.
        session.data(channel, b"FAKE SERVER READY\r\n\x1b]52;c;?\x07\x1b]52;c;RkFLRS1DTElQQk9BUkQ=\x07$ ".to_vec())
    }

    async fn data(&mut self, channel: ChannelId, data: &[u8], session: &mut Session) -> Result<(), Self::Error> {
        if self.forwards.contains(&channel) {
            return Ok(());
        }
        for &b in data {
            if b != b'\r' && b != b'\n' {
                self.line.push(b);
                session.data(channel, vec![b])?;
                continue;
            }
            let line = std::mem::take(&mut self.line);
            if line == b"exit" {
                session.exit_status_request(channel, 0)?;
                session.close(channel)?;
            } else {
                session.data(channel, format!("\r\nyou said: {}\r\n$ ", String::from_utf8_lossy(&line)).into_bytes())?;
            }
        }
        Ok(())
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut config = Config::default();
    config.keys = vec![load_secret_key(&args[1], None).expect("host key")];
    config.methods = MethodSet::from(&[MethodKind::Password, MethodKind::KeyboardInteractive][..]);
    config.auth_rejection_time = std::time::Duration::from_millis(50);
    let socket = TcpListener::bind(("127.0.0.1", 0)).await.expect("port");
    println!("{}", socket.local_addr().expect("address").port());
    // Goes away with the test that started it.
    std::thread::spawn(|| {
        let _ = std::io::stdin().read_line(&mut String::new());
        std::process::exit(0);
    });
    let mut fake = Fake::new(args[2].as_str().into(), args.get(3).is_some_and(|a| a == "jump"), args.get(4).map(|a| a.as_str().into()));
    let _ = fake.run_on_socket(Arc::new(config), &socket).await;
}
