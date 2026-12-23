//! Which RDP certificates the user has approved, and the rules for using them.
//!
//! - A server that shows anything but its approved certificate has changed:
//!   refuse, even if a public authority signed the new one or it looks like a
//!   renewal. The only way on is to forget the old one on purpose.
//! - A server without an approved certificate is accepted silently only if macOS
//!   trusts it for exactly that name and nothing is wrong with it. Otherwise ask.
//! - If the approved certificates can't be read, refuse everything. Treating them
//!   as missing would turn "changed" into "unknown".

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::net::IpAddr;
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use x509_cert::Certificate;
use x509_cert::attr::AttributeValue;
use x509_cert::der::{Decode, Tag, Tagged};
use x509_cert::ext::pkix::SubjectAltName;
use x509_cert::ext::pkix::name::GeneralName;
use x509_cert::name::Name;

use crate::store::{CoreError, write_private};
use crate::validate::{hides_text, host_ok};

const MAX_FILE: u64 = 16 * 1024 * 1024;
const MAX_DER: usize = 64 * 1024;
const MAX_NAMES: usize = 50;
/// For one part of a name, and for a whole name.
const MAX_PART: usize = 100;
const MAX_TEXT: usize = 300;

/// What a server shows. The texts come from the server: cleaned, but not to be
/// believed, and never to be treated as markup.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ServerCertificate {
    /// Of the whole certificate, as lower-case hex.
    pub sha256: String,
    /// Whom it was issued to, such as "CN=web.example, O=Example".
    pub subject: String,
    pub issuer: String,
    pub not_before_ms: u64,
    pub not_after_ms: u64,
    /// The host names and addresses it is for, at most 50. For display only.
    pub names: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovedCertificate {
    pub sha256: String,
    pub subject: String,
    pub issuer: String,
    /// When the user approved it.
    pub since_ms: u64,
}

/// Why a certificate isn't accepted without asking.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CertificateReason {
    HostMismatch,
    Expired,
    NotYetValid,
    SelfSigned,
    /// macOS doesn't trust it for this host. The server may just not have sent
    /// the certificates in between.
    NotTrustedBySystem,
    /// A problem this version doesn't know.
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum CertificateVerdict {
    SystemTrusted,
    Approved,
    Unknown { reasons: Vec<CertificateReason> },
    Changed { approved: ApprovedCertificate },
}

/// The bits of fairlead_rdp.h's FAIRLEAD_RDP_CERT_FLAG_….
const FLAGS: [(u32, CertificateReason); 4] = [
    (1, CertificateReason::HostMismatch),
    (2, CertificateReason::Expired),
    (4, CertificateReason::NotYetValid),
    (8, CertificateReason::SelfSigned),
];

/// Invisible characters beyond the usual ones, and unusual spaces.
fn misleads(c: char) -> bool {
    hides_text(c)
        || (c != ' ' && c.is_whitespace())
        || matches!(c, '\u{ad}' | '\u{34f}' | '\u{61c}' | '\u{115f}' | '\u{1160}' | '\u{17b4}' | '\u{17b5}' | '\u{180b}'..='\u{180f}'
            | '\u{2800}' | '\u{3164}' | '\u{fe00}'..='\u{fe0f}' | '\u{ffa0}' | '\u{fff0}'..='\u{fffb}' | '\u{e0000}'..='\u{e0fff}')
}

fn clean(text: &str, max: usize) -> String {
    let mut chars = text.chars().filter(|c| !misleads(*c));
    let mut out: String = chars.by_ref().take(max).collect();
    if chars.next().is_some() {
        out.pop();
        out.push('…');
    }
    out
}

/// The text of one part of a name. Older encodings are common in company certificates.
fn part_text(value: &AttributeValue) -> String {
    let bytes = value.value();
    match value.tag() {
        Tag::BmpString => char::decode_utf16(bytes.chunks(2).map(|b| b.iter().fold(0, |n, b| n << 8 | u16::from(*b))))
            .map(|c| c.unwrap_or(char::REPLACEMENT_CHARACTER))
            .collect(),
        Tag::TeletexString => bytes.iter().map(|b| char::from(*b)).collect(),
        Tag::Utf8String | Tag::PrintableString | Tag::Ia5String | Tag::NumericString | Tag::VisibleString => {
            String::from_utf8_lossy(bytes).into_owned()
        }
        _ => "?".into(),
    }
}

fn name_text(name: &Name) -> String {
    let parts = name.iter().map(|part| {
        let oid = part.oid.to_string();
        let label = match oid.as_str() {
            "2.5.4.3" => "CN",
            "2.5.4.6" => "C",
            "2.5.4.7" => "L",
            "2.5.4.8" => "ST",
            "2.5.4.10" => "O",
            "2.5.4.11" => "OU",
            "0.9.2342.19200300.100.1.25" => "DC",
            "1.2.840.113549.1.9.1" => "E",
            other => other,
        };
        let mut value = String::new();
        for c in clean(&part_text(&part.value), MAX_PART).chars() {
            // So that one part can't pass itself off as several.
            if matches!(c, ',' | '=' | '\\') {
                value.push('\\');
            }
            value.push(c);
        }
        format!("{}={value}", clean(label, 40))
    });
    // Certificates put the most specific part last; people look for it first.
    let mut parts: Vec<_> = parts.collect();
    parts.reverse();
    clean(&parts.join(", "), MAX_TEXT)
}

/// Reads the certificate a server shows. `None` means refuse, not ask.
#[uniffi::export]
pub fn parse_certificate(der: Vec<u8>) -> Option<ServerCertificate> {
    if der.len() > MAX_DER {
        return None;
    }
    // Refuses anything after the certificate, too.
    let certificate = Certificate::from_der(&der).ok()?;
    let tbs = certificate.tbs_certificate();
    let ms = |t: x509_cert::time::Time| t.to_unix_duration().as_millis() as u64;
    let names = tbs.get_extension::<SubjectAltName>().ok()?.map(|(_, names)| names.0).unwrap_or_default();
    let names = names.iter().filter_map(|name| match name {
        GeneralName::DnsName(n) => Some(clean(n.as_str(), 253)),
        GeneralName::IpAddress(ip) => {
            let ip = ip.as_bytes();
            let v4 = <[u8; 4]>::try_from(ip).map(IpAddr::from);
            v4.or_else(|_| <[u8; 16]>::try_from(ip).map(IpAddr::from)).ok().map(|ip| ip.to_string())
        }
        _ => None,
    });
    Some(ServerCertificate {
        sha256: Sha256::digest(&der).iter().map(|b| format!("{b:02x}")).collect(),
        subject: name_text(tbs.subject()),
        issuer: name_text(tbs.issuer()),
        not_before_ms: ms(tbs.validity().not_before),
        not_after_ms: ms(tbs.validity().not_after),
        names: names.take(MAX_NAMES).collect(),
    })
}

/// "AB CD …" in four rows of eight, to compare by eye.
#[uniffi::export]
pub fn certificate_fingerprint(sha256: String) -> String {
    let digits: Vec<char> = sha256.to_ascii_uppercase().chars().filter(char::is_ascii_hexdigit).collect();
    let row = |row: &[char]| row.chunks(2).map(String::from_iter).collect::<Vec<_>>().join(" ");
    digits.chunks(16).map(row).collect::<Vec<_>>().join("\n")
}

/// Compares what a server shows with the certificate approved for it.
/// `system_trusted` is macOS's opinion for exactly this host; `flags` come from
/// the connection.
#[uniffi::export]
pub fn judge_certificate(
    presented: &ServerCertificate,
    approved: Option<ApprovedCertificate>,
    system_trusted: bool,
    flags: u32,
) -> CertificateVerdict {
    match approved {
        Some(a) if a.sha256 == presented.sha256 => return CertificateVerdict::Approved,
        Some(approved) => return CertificateVerdict::Changed { approved },
        None if system_trusted && flags == 0 => return CertificateVerdict::SystemTrusted,
        None => {}
    }
    let mut reasons: Vec<_> = FLAGS.iter().filter(|(bit, _)| flags & bit != 0).map(|(_, reason)| *reason).collect();
    if flags & !FLAGS.iter().fold(0, |all, (bit, _)| all | bit) != 0 {
        reasons.push(CertificateReason::Other);
    }
    if !system_trusted {
        reasons.push(CertificateReason::NotTrustedBySystem);
    }
    CertificateVerdict::Unknown { reasons }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    host: String,
    port: u16,
    sha256: String,
    subject: String,
    issuer: String,
    since_ms: u64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct FileData {
    format: u32,
    certificates: Vec<Entry>,
}

impl ApprovedCertificate {
    fn new(sha256: &str, subject: &str, issuer: &str, since_ms: u64) -> Option<Self> {
        let hash_ok = sha256.len() == 64 && sha256.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
        hash_ok.then(|| Self { sha256: sha256.into(), subject: clean(subject, MAX_TEXT), issuer: clean(issuer, MAX_TEXT), since_ms })
    }
}

type Certificates = BTreeMap<(String, u16), ApprovedCertificate>;

#[derive(uniffi::Object)]
pub struct CertificateStore {
    path: PathBuf,
    certificates: Mutex<Certificates>,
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
impl CertificateStore {
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Self, CoreError> {
        let path = PathBuf::from(path);
        let damaged = || CoreError::Damaged { message: "the list of approved certificates is damaged".into() };
        let mut certificates = Certificates::new();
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
                for e in data.certificates {
                    let approved = ApprovedCertificate::new(&e.sha256, &e.subject, &e.issuer, e.since_ms).ok_or_else(damaged)?;
                    // Two for one server: no telling which one was approved.
                    if certificates.insert(place(&e.host, e.port).map_err(|_| damaged())?, approved).is_some() {
                        return Err(damaged());
                    }
                }
            }
        }
        Ok(Self { path, certificates: Mutex::new(certificates) })
    }

    /// Fails for an impossible host or port, so that it can't pass for "nothing approved".
    pub fn lookup(&self, host: String, port: u16) -> Result<Option<ApprovedCertificate>, CoreError> {
        Ok(self.lock().get(&place(&host, port)?).cloned())
    }

    /// Remembers a certificate the user approved. Never replaces a different one:
    /// the old one has to be forgotten first.
    pub fn trust(&self, host: String, port: u16, certificate: &ServerCertificate) -> Result<(), CoreError> {
        let place = place(&host, port)?;
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
        let new = ApprovedCertificate::new(&certificate.sha256, &certificate.subject, &certificate.issuer, now)
            .ok_or_else(|| CoreError::invalid("That isn't a usable certificate."))?;
        self.edit(|certificates| match certificates.get(&place) {
            Some(old) if old.sha256 != new.sha256 => {
                Err(CoreError::invalid("A different certificate is already approved for this server."))
            }
            Some(_) => Ok(()),
            None => {
                certificates.insert(place, new);
                Ok(())
            }
        })
    }

    pub fn forget(&self, host: String, port: u16) -> Result<(), CoreError> {
        let place = place(&host, port)?;
        self.edit(|certificates| {
            certificates.remove(&place);
            Ok(())
        })
    }
}

impl CertificateStore {
    fn lock(&self) -> MutexGuard<'_, Certificates> {
        self.certificates.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn edit(&self, f: impl FnOnce(&mut Certificates) -> Result<(), CoreError>) -> Result<(), CoreError> {
        let mut certificates = self.lock();
        let mut next = certificates.clone();
        f(&mut next)?;
        let list = next.iter().map(|((host, port), c)| Entry {
            host: host.clone(),
            port: *port,
            sha256: c.sha256.clone(),
            subject: c.subject.clone(),
            issuer: c.issuer.clone(),
            since_ms: c.since_ms,
        });
        let data = FileData { format: 1, certificates: list.collect() };
        let bytes = serde_json::to_vec_pretty(&data).map_err(|e| CoreError::Io { message: e.to_string() })?;
        write_private(&self.path, &bytes)?;
        *certificates = next;
        Ok(())
    }
}
