//! Which SSH host keys the user has approved, and the rules for using them.
//!
//! - A server without an approved key is unknown: ask.
//! - A server that shows anything but its approved key has changed: refuse.
//!   There is no way to override that, only to forget the old key on purpose.
//! - If the approved keys can't be read, refuse everything. Treating them as
//!   missing would turn "changed" into "unknown".

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::store::{CoreError, write_private};
use crate::validate::host_ok;

/// The name Fairlead gives every server in the file it hands to ssh, so odd host
/// names, ports and the user's own ssh settings can't affect the lookup.
pub const HOST_KEY_ALIAS: &str = "fairlead-host";
const MAX_FILE: u64 = 16 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HostKey {
    /// Such as "ssh-ed25519".
    pub algorithm: String,
    /// The public key, base64.
    pub key: String,
    /// "SHA256:…", as ssh-keygen shows it.
    pub fingerprint: String,
    /// When the user approved it, if they did.
    pub since_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum HostKeyVerdict {
    Trusted,
    Unknown,
    Changed { trusted: HostKey },
}

fn algorithm_ok(a: &str) -> bool {
    matches!(
        a,
        "ssh-ed25519"
            | "ssh-rsa"
            | "ecdsa-sha2-nistp256"
            | "ecdsa-sha2-nistp384"
            | "ecdsa-sha2-nistp521"
            | "sk-ssh-ed25519@openssh.com"
            | "sk-ecdsa-sha2-nistp256@openssh.com"
    )
}

impl HostKey {
    fn new(algorithm: &str, key: &str, since_ms: Option<u64>) -> Option<Self> {
        let blob = STANDARD.decode(key).ok().filter(|b| b.len() <= 8192)?;
        // The key names its own algorithm; both must agree.
        let (length, rest) = blob.split_first_chunk::<4>()?;
        let inner = rest.get(..u32::from_be_bytes(*length) as usize)?;
        if !algorithm_ok(algorithm) || inner != algorithm.as_bytes() || rest.len() <= inner.len() {
            return None;
        }
        let fingerprint = format!("SHA256:{}", STANDARD_NO_PAD.encode(Sha256::digest(&blob)));
        Some(Self { algorithm: algorithm.into(), key: key.into(), fingerprint, since_ms })
    }

    fn same(&self, other: &Self) -> bool {
        self.algorithm == other.algorithm && self.key == other.key
    }
}

/// Reads the one key that ssh wrote to a throwaway known_hosts file.
#[uniffi::export]
pub fn parse_presented_key(known_hosts: String) -> Option<HostKey> {
    let mut lines = known_hosts.lines().filter(|l| !l.trim().is_empty() && !l.starts_with('#'));
    let mut words = lines.next()?.split_ascii_whitespace();
    let (_, algorithm, key) = (words.next().filter(|h| !h.starts_with('@'))?, words.next()?, words.next()?);
    if lines.next().is_some() {
        return None;
    }
    HostKey::new(algorithm, key, None)
}

/// The known_hosts file that makes ssh accept this key and nothing else.
#[uniffi::export]
pub fn known_hosts_for(key: &HostKey) -> String {
    format!("{HOST_KEY_ALIAS} {} {}\n", key.algorithm, key.key)
}

/// The value for ssh's HostKeyAlgorithms that goes with this key.
#[uniffi::export]
pub fn host_key_algorithms_for(key: &HostKey) -> String {
    // SHA-1 signatures ("ssh-rsa") are left out on purpose.
    if key.algorithm == "ssh-rsa" { "rsa-sha2-512,rsa-sha2-256".into() } else { key.algorithm.clone() }
}

#[uniffi::export]
pub fn host_key_alias() -> String {
    HOST_KEY_ALIAS.into()
}

/// Compares what a server shows with the key approved for it.
#[uniffi::export]
pub fn judge_host_key(presented: &HostKey, trusted: Option<HostKey>) -> HostKeyVerdict {
    match trusted {
        None => HostKeyVerdict::Unknown,
        Some(t) if t.same(presented) => HostKeyVerdict::Trusted,
        Some(trusted) => HostKeyVerdict::Changed { trusted },
    }
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    host: String,
    port: u16,
    algorithm: String,
    key: String,
    since_ms: u64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct FileData {
    format: u32,
    keys: Vec<Entry>,
}

type Keys = BTreeMap<(String, u16), HostKey>;

#[derive(uniffi::Object)]
pub struct HostKeyStore {
    path: PathBuf,
    keys: Mutex<Keys>,
}

/// Host names don't distinguish case, and a trailing dot means the same host.
fn place(host: &str, port: u16) -> Result<(String, u16), CoreError> {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    if !host_ok(&host) || port == 0 {
        return Err(CoreError::invalid("Enter a valid host name or address."));
    }
    Ok((host, port))
}

#[uniffi::export]
impl HostKeyStore {
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Self, CoreError> {
        let path = PathBuf::from(path);
        let damaged = || CoreError::Damaged { message: "the list of trusted servers is damaged".into() };
        let mut keys = Keys::new();
        match File::open(&path) {
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
            Ok(file) => {
                let mut bytes = Vec::new();
                file.take(MAX_FILE).read_to_end(&mut bytes)?;
                let data: FileData = serde_json::from_slice(&bytes).map_err(|_| damaged())?;
                if data.format != 1 {
                    return Err(CoreError::TooNew);
                }
                for e in data.keys {
                    let key = HostKey::new(&e.algorithm, &e.key, Some(e.since_ms)).ok_or_else(damaged)?;
                    // Two keys for one server: no telling which one was approved.
                    if keys.insert(place(&e.host, e.port).map_err(|_| damaged())?, key).is_some() {
                        return Err(damaged());
                    }
                }
            }
        }
        Ok(Self { path, keys: Mutex::new(keys) })
    }

    pub fn lookup(&self, host: String, port: u16) -> Option<HostKey> {
        self.lock().get(&place(&host, port).ok()?).cloned()
    }

    /// Remembers a key the user approved. Never replaces a different one: the
    /// old one has to be forgotten first.
    pub fn trust(&self, host: String, port: u16, key: &HostKey) -> Result<(), CoreError> {
        let place = place(&host, port)?;
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
        let key = HostKey::new(&key.algorithm, &key.key, Some(now)).ok_or_else(|| CoreError::invalid("That isn't a usable host key."))?;
        self.edit(|keys| match keys.get(&place) {
            Some(old) if !old.same(&key) => Err(CoreError::invalid("A different key is already trusted for this server.")),
            Some(_) => Ok(()),
            None => {
                keys.insert(place, key);
                Ok(())
            }
        })
    }

    pub fn forget(&self, host: String, port: u16) -> Result<(), CoreError> {
        let place = place(&host, port)?;
        self.edit(|keys| {
            keys.remove(&place);
            Ok(())
        })
    }
}

impl HostKeyStore {
    fn lock(&self) -> MutexGuard<'_, Keys> {
        self.keys.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn edit(&self, f: impl FnOnce(&mut Keys) -> Result<(), CoreError>) -> Result<(), CoreError> {
        let mut keys = self.lock();
        let mut next = keys.clone();
        f(&mut next)?;
        let list = next.iter().map(|((host, port), k)| Entry {
            host: host.clone(),
            port: *port,
            algorithm: k.algorithm.clone(),
            key: k.key.clone(),
            since_ms: k.since_ms.unwrap_or(0),
        });
        let data = FileData { format: 1, keys: list.collect() };
        let bytes = serde_json::to_vec_pretty(&data).map_err(|e| CoreError::Io { message: e.to_string() })?;
        write_private(&self.path, &bytes)?;
        *keys = next;
        Ok(())
    }
}
