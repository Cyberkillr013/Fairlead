//! A local SSH server for tests: fake-ssh-server <host key file> <password>
//! Listens on a free port on 127.0.0.1, prints the port, and only accepts that
//! password; with an empty one it lets everyone in without asking. Each sign-in
//! attempt is logged to stderr as "<method> <user>". macOS's own sshd can't check passwords without running as root.

use std::sync::Arc;

use russh::keys::load_secret_key;
use russh::server::{Auth, Config, Handler, Msg, Response, Server as _, Session};
use russh::{Channel, ChannelId, MethodKind, MethodSet, server};
use tokio::net::TcpListener;

#[derive(Clone)]
struct Fake {
    password: Arc<str>,
    line: Vec<u8>,
}

impl server::Server for Fake {
    type Handler = Self;
    fn new_client(&mut self, _: Option<std::net::SocketAddr>) -> Self {
        self.clone()
    }
}

impl Fake {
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
        Ok(if password == &*self.password { Auth::Accept } else { Self::reject() })
    }

    /// Users starting with "otp" get a question that isn't about their password.
    async fn auth_keyboard_interactive<'a>(&'a mut self, user: &str, _: &str, response: Option<Response<'a>>) -> Result<Auth, Self::Error> {
        let Some(mut answers) = response else {
            eprintln!("keyboard-interactive {user}");
            let prompt = if user.starts_with("otp") { "One-time code: " } else { "Password: " };
            return Ok(Auth::Partial { name: "".into(), instructions: "".into(), prompts: vec![(prompt.into(), false)].into() });
        };
        let good = answers.next().is_some_and(|a| a.as_ref() == self.password.as_bytes());
        Ok(if good { Auth::Accept } else { Self::reject() })
    }

    async fn channel_open_session(
        &mut self,
        _: Channel<Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }

    async fn shell_request(&mut self, channel: ChannelId, session: &mut Session) -> Result<(), Self::Error> {
        session.channel_success(channel)?;
        // The second line tries to read and then replace the Mac's clipboard.
        session.data(channel, b"FAKE SERVER READY\r\n\x1b]52;c;?\x07\x1b]52;c;RkFLRS1DTElQQk9BUkQ=\x07$ ".to_vec())
    }

    async fn data(&mut self, channel: ChannelId, data: &[u8], session: &mut Session) -> Result<(), Self::Error> {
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
    let _ = Fake { password: args[2].as_str().into(), line: Vec::new() }.run_on_socket(Arc::new(config), &socket).await;
}
