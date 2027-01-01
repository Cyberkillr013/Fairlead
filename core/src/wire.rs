//! A connection to a server: over the network, or through the socket of an SSH tunnel.

use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpStream, ToSocketAddrs};
use std::os::unix::net::UnixStream;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::{Duration, Instant};

/// Where a session that isn't run by ssh or FreeRDP connects to.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Endpoint {
    pub host: String,
    pub port: u16,
    /// The exit of an SSH tunnel. If there is one, `host` is only for messages: it is
    /// never connected to directly, because that could be another machine entirely.
    pub socket: Option<String>,
    pub timeout_seconds: u32,
}

pub(crate) enum Wire {
    Tcp(TcpStream),
    Unix(UnixStream),
}

impl Wire {
    pub fn connect(to: &Endpoint) -> Result<Self, String> {
        if let Some(path) = &to.socket {
            return UnixStream::connect(path).map(Self::Unix).map_err(|e| explain(&e));
        }
        let addresses = (to.host.as_str(), to.port).to_socket_addrs().map_err(|_| format!("The name {} wasn't found.", to.host))?;
        let deadline = Instant::now() + Duration::from_secs(u64::from(to.timeout_seconds.max(1)));
        let mut problem = format!("The name {} wasn't found.", to.host);
        for address in addresses {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match TcpStream::connect_timeout(&address, left) {
                Ok(stream) => {
                    stream.set_nodelay(true).map_err(|e| explain(&e))?;
                    return Ok(Self::Tcp(stream));
                }
                Err(e) => problem = explain(&e),
            }
        }
        Err(problem)
    }

    pub fn try_clone(&self) -> io::Result<Self> {
        Ok(match self {
            Self::Tcp(s) => Self::Tcp(s.try_clone()?),
            Self::Unix(s) => Self::Unix(s.try_clone()?),
        })
    }

    /// Also wakes up whoever is reading or writing.
    pub fn shutdown(&self) {
        let _ = match self {
            Self::Tcp(s) => s.shutdown(Shutdown::Both),
            Self::Unix(s) => s.shutdown(Shutdown::Both),
        };
    }

    /// A thread that sends what it is given, so that a server that doesn't read can't
    /// block the app. It ends when the sender is dropped or the connection breaks.
    pub fn outbox(&self) -> io::Result<Sender<Vec<u8>>> {
        let mut wire = self.try_clone()?;
        let (sender, list): (Sender<Vec<u8>>, Receiver<Vec<u8>>) = channel();
        std::thread::Builder::new().name("fairlead.outbox".into()).spawn(move || {
            while let Ok(bytes) = list.recv() {
                if wire.write_all(&bytes).is_err() {
                    wire.shutdown();
                    return;
                }
            }
        })?;
        Ok(sender)
    }
}

impl Read for Wire {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Tcp(s) => s.read(buffer),
            Self::Unix(s) => s.read(buffer),
        }
    }
}

impl Write for Wire {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        match self {
            Self::Tcp(s) => s.write(bytes),
            Self::Unix(s) => s.write(bytes),
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// For the user. The system's own text has error numbers in it.
pub(crate) fn explain(error: &io::Error) -> String {
    use io::ErrorKind::*;
    match error.kind() {
        ConnectionRefused => "The server refused the connection. Check the port, and whether the service is running.".into(),
        TimedOut | WouldBlock => "The server didn't answer in time.".into(),
        HostUnreachable | NetworkUnreachable | NetworkDown => "The server can't be reached from this network.".into(),
        ConnectionReset | ConnectionAborted | BrokenPipe | UnexpectedEof => "The server closed the connection.".into(),
        PermissionDenied => "macOS didn't allow the connection. Check Privacy & Security, Local Network, in System Settings.".into(),
        _ => "The connection failed.".into(),
    }
}
