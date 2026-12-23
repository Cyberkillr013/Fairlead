//! The ssh options a connection may set.
//!
//! This is a list of what is allowed, not of what is forbidden: ssh has options
//! that run programs, load libraries or switch off the host key check, and new
//! versions add more. Everything here is harmless, or can only make a connection
//! stricter than ssh's defaults.

use crate::store::CoreError;
use crate::validate::{hides_text, host_ok};

const MAX_OPTIONS: usize = 50;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SshOption {
    pub key: String,
    pub value: String,
}

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    YesNo,
    Number(u32, u32),
    OneOf(&'static [&'static str]),
    /// A comma-separated choice from algorithms that are safe today. Without ssh's
    /// "+" and wildcards, this can only narrow the defaults, never bring back old ones.
    Algorithms(&'static [&'static str]),
    KeyFile,
    /// "port host:port", listening on the local machine only.
    Forward,
    /// "port", listening on the local machine only.
    Listen,
}

const ALLOWED: &[(&str, Kind)] = &[
    ("AddressFamily", Kind::OneOf(&["any", "inet", "inet6"])),
    (
        "Ciphers",
        Kind::Algorithms(&[
            "chacha20-poly1305@openssh.com",
            "aes256-gcm@openssh.com",
            "aes128-gcm@openssh.com",
            "aes256-ctr",
            "aes192-ctr",
            "aes128-ctr",
        ]),
    ),
    ("Compression", Kind::YesNo),
    ("ConnectionAttempts", Kind::Number(1, 10)),
    ("ConnectTimeout", Kind::Number(1, 600)),
    ("DynamicForward", Kind::Listen),
    ("IdentitiesOnly", Kind::YesNo),
    ("IdentityFile", Kind::KeyFile),
    (
        "KexAlgorithms",
        Kind::Algorithms(&[
            "mlkem768x25519-sha256",
            "sntrup761x25519-sha512",
            "sntrup761x25519-sha512@openssh.com",
            "curve25519-sha256",
            "curve25519-sha256@libssh.org",
            "ecdh-sha2-nistp256",
            "ecdh-sha2-nistp384",
            "ecdh-sha2-nistp521",
            "diffie-hellman-group-exchange-sha256",
            "diffie-hellman-group16-sha512",
            "diffie-hellman-group18-sha512",
        ]),
    ),
    ("LocalForward", Kind::Forward),
    (
        "MACs",
        Kind::Algorithms(&[
            "hmac-sha2-256-etm@openssh.com",
            "hmac-sha2-512-etm@openssh.com",
            "umac-128-etm@openssh.com",
            "hmac-sha2-256",
            "hmac-sha2-512",
            "umac-128@openssh.com",
        ]),
    ),
    ("RemoteForward", Kind::Forward),
    ("ServerAliveCountMax", Kind::Number(1, 100)),
    ("ServerAliveInterval", Kind::Number(0, 3600)),
    ("TCPKeepAlive", Kind::YesNo),
];

/// Only for a clearer message. Anything not in `ALLOWED` is refused either way.
const DANGEROUS: &[&str] = &[
    "CheckHostIP",
    "ControlMaster",
    "ControlPath",
    "ControlPersist",
    "ForwardAgent",
    "ForwardX11",
    "ForwardX11Trusted",
    "GlobalKnownHostsFile",
    "HostKeyAlgorithms",
    "HostKeyAlias",
    "Include",
    "KnownHostsCommand",
    "LocalCommand",
    "Match",
    "PermitLocalCommand",
    "PKCS11Provider",
    "ProxyCommand",
    "ProxyJump",
    "ProxyUseFdpass",
    "SecurityKeyProvider",
    "SendEnv",
    "SetEnv",
    "StrictHostKeyChecking",
    "UpdateHostKeys",
    "UserKnownHostsFile",
    "VerifyHostKeyDNS",
    "XAuthLocation",
];

fn port_ok(port: &str) -> bool {
    !port.starts_with(['+', '0']) && port.parse::<u16>().is_ok()
}

fn listen_ok(listen: &str) -> bool {
    // Any other address would open the port to the whole network.
    let port = ["localhost:", "127.0.0.1:", "[::1]:"].iter().find_map(|b| listen.strip_prefix(b)).unwrap_or(listen);
    port_ok(port)
}

fn target_ok(target: &str) -> bool {
    target.rsplit_once(':').is_some_and(|(host, port)| {
        let inner = host.strip_prefix('[').and_then(|h| h.strip_suffix(']'));
        port_ok(port) && inner.map_or(host_ok(host) && !host.contains(':'), |h| host_ok(h) && h.contains(':'))
    })
}

fn file_ok(path: &str) -> bool {
    // ssh gives "%", "$" and quotes a meaning of their own.
    (path.starts_with('/') || path.starts_with("~/"))
        && !path.ends_with('/')
        && path.chars().count() <= 500
        && !path.chars().any(|c| matches!(c, '%' | '$' | '"' | '\'' | '\\') || hides_text(c))
}

fn value_ok(kind: Kind, value: &str) -> bool {
    match kind {
        Kind::YesNo => value == "yes" || value == "no",
        Kind::Number(min, max) => value.parse().is_ok_and(|n: u32| (min..=max).contains(&n) && n.to_string() == value),
        Kind::OneOf(list) => list.contains(&value),
        Kind::Algorithms(list) => value.split(',').all(|a| list.contains(&a)),
        Kind::KeyFile => file_ok(value),
        Kind::Forward => value.split_once(' ').is_some_and(|(listen, target)| listen_ok(listen) && target_ok(target)),
        Kind::Listen => listen_ok(value),
    }
}

/// An option's name for a message, from whatever was typed.
fn usual_name(key: &str) -> String {
    let known = ALLOWED.iter().map(|(k, _)| k).chain(DANGEROUS).find(|k| k.eq_ignore_ascii_case(key));
    known.map_or_else(|| key.chars().filter(char::is_ascii_alphanumeric).take(40).collect(), |k| (*k).into())
}

/// Checks one option and gives its key the usual spelling. Errors name the
/// option but never its value, which could be a secret someone put in the wrong place.
pub(crate) fn check(key: &str, value: &str) -> Result<SshOption, CoreError> {
    let (key, value) = (key.trim(), value.trim());
    let Some((name, kind)) = ALLOWED.iter().find(|(k, _)| k.eq_ignore_ascii_case(key)) else {
        let name = usual_name(key);
        return Err(CoreError::invalid(if DANGEROUS.contains(&name.as_str()) {
            format!(
                "The SSH option {name} isn't allowed. It could run programs, share more of this Mac or weaken the check of the server's identity."
            )
        } else {
            format!("Fairlead doesn't support the SSH option {name}.")
        }));
    };
    if !value_ok(*kind, value) {
        return Err(CoreError::invalid(match kind {
            Kind::Forward => format!("Enter {name} as a port, a space and host:port, such as \"8080 intranet.example:80\"."),
            Kind::Listen => format!("Enter a port from 1 to 65535 for {name}."),
            Kind::KeyFile => format!("Enter the full path of a key file for {name}."),
            Kind::Algorithms(_) => format!("{name} can only list algorithms that are considered safe."),
            _ => format!("The SSH option {name} has an invalid value."),
        }));
    }
    Ok(SshOption { key: (*name).into(), value: value.into() })
}

/// Turns options into the text that is stored for [`crate::Field::SshOptions`].
#[uniffi::export]
pub fn format_ssh_options(options: Vec<SshOption>) -> Result<String, CoreError> {
    if options.len() > MAX_OPTIONS {
        return Err(CoreError::invalid("There are too many SSH options."));
    }
    let mut out: Vec<SshOption> = Vec::new();
    for option in options {
        let option = check(&option.key, &option.value)?;
        let repeats = matches!(option.key.as_str(), "IdentityFile" | "LocalForward" | "RemoteForward" | "DynamicForward");
        if out.iter().any(|o| o.key == option.key && (!repeats || o.value == option.value)) {
            return Err(CoreError::invalid(format!("The SSH option {} is there twice.", option.key)));
        }
        out.push(option);
    }
    Ok(out.iter().map(|o| format!("{}={}", o.key, o.value)).collect::<Vec<_>>().join("\n"))
}

/// Reads "Key=Value" lines and checks every one of them.
#[uniffi::export]
pub fn parse_ssh_options(text: &str) -> Result<Vec<SshOption>, CoreError> {
    let mut out = Vec::new();
    for line in text.lines().map(str::trim).filter(|l| !l.is_empty()) {
        let Some((key, value)) = line.split_once('=') else {
            return Err(CoreError::invalid("Enter SSH options as Name=Value, one on each line."));
        };
        out.push(check(key, value)?);
    }
    format_ssh_options(out.clone()).map(|_| out)
}

/// The names of all options that can be set.
#[uniffi::export]
pub fn ssh_option_names() -> Vec<String> {
    ALLOWED.iter().map(|(k, _)| (*k).into()).collect()
}

/// What to put after each `-o` when starting ssh. Fairlead's own options must come
/// first: ssh uses the first value it sees.
#[uniffi::export]
pub fn ssh_option_arguments(text: &str) -> Result<Vec<String>, CoreError> {
    let quoted = |o: SshOption| match o.key.as_str() {
        "IdentityFile" => format!("{}=\"{}\"", o.key, o.value),
        _ => format!("{}={}", o.key, o.value),
    };
    Ok(parse_ssh_options(text)?.into_iter().map(quoted).collect())
}

/// Options from a PuTTY command line, as mRemoteNG stores them, and notes about
/// what was left out. Never repeats a value in a note.
pub(crate) fn from_putty(line: &str) -> (String, Vec<String>) {
    let (mut options, mut notes) = (Vec::new(), Vec::new());
    let mut words = split_words(line).into_iter().peekable();
    let check = |key: &str, value: &str| check(key, value).map_err(|_| format!("The SSH option {} is left out", usual_name(key.trim())));
    while let Some(word) = words.next() {
        let mut next = || words.next().unwrap_or_default();
        let result = match word.as_str() {
            "-C" => check("Compression", "yes"),
            "-4" => check("AddressFamily", "inet"),
            "-6" => check("AddressFamily", "inet6"),
            "-L" => check("LocalForward", &forward(&next())),
            "-R" => check("RemoteForward", &forward(&next())),
            "-D" => check("DynamicForward", &next()),
            "-i" => check("IdentityFile", &next()),
            "-pw" | "-pwfile" => {
                next();
                Err("A password in its SSH options is left out".into())
            }
            "-ssh" | "-2" | "-v" | "-batch" => continue,
            w if w.starts_with("-o") => {
                let option = if w == "-o" { next() } else { w[2..].to_owned() };
                let (key, value) = option.split_once(['=', ' ']).unwrap_or((&option, ""));
                check(key, value)
            }
            w => {
                // An unknown switch may be followed by its value. Don't take that for a switch.
                while words.next_if(|n| !n.starts_with('-')).is_some() {}
                let name: String = w.chars().filter(char::is_ascii_alphanumeric).take(12).collect();
                let known = w.starts_with('-') && !name.is_empty();
                Err(if known {
                    format!("The SSH option -{name} is left out")
                } else {
                    "Some of its SSH options weren't understood and are left out".into()
                })
            }
        };
        match result {
            Ok(o) if options.len() < MAX_OPTIONS && !options.iter().any(|p: &SshOption| p.key == o.key && p.value == o.value) => {
                options.push(o)
            }
            Ok(_) => {}
            Err(note) => {
                if notes.len() < 10 && !notes.contains(&note) {
                    notes.push(note);
                }
            }
        }
    }
    let text = format_ssh_options(options).unwrap_or_else(|e| {
        notes.push(e.to_string());
        String::new()
    });
    (text, notes)
}

/// "[address:]port:host:port" to "[address:]port host:port".
fn forward(spec: &str) -> String {
    let split = || {
        let (rest, port) = spec.rsplit_once(':')?;
        let at = if rest.ends_with(']') { rest.rfind('[')?.checked_sub(1)? } else { rest.rfind(':')? };
        Some(format!("{} {}:{port}", rest.get(..at)?, rest.get(at + 1..)?))
    };
    split().unwrap_or_default()
}

fn split_words(line: &str) -> Vec<String> {
    let (mut words, mut word, mut quoted, mut started) = (Vec::new(), String::new(), false, false);
    for c in line.chars() {
        if c == '"' {
            (quoted, started) = (!quoted, true);
        } else if c.is_whitespace() && !quoted {
            if started {
                words.push(std::mem::take(&mut word));
            }
            started = false;
        } else {
            word.push(c);
            started = true;
        }
    }
    if started {
        words.push(word);
    }
    words
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn harmless_options_are_accepted_and_spelled_the_usual_way() {
        let text = "compression=yes\n serveraliveinterval = 30 \nIdentityFile=~/.ssh/fake key\nLocalForward=8080 intranet.example:80\n\
                    LocalForward=127.0.0.1:8081 [2001:db8::1]:80\nDynamicForward=1080\nCiphers=aes256-ctr,aes128-gcm@openssh.com";
        let options = parse_ssh_options(text).unwrap();
        let stored = format_ssh_options(options.clone()).unwrap();
        assert!(stored.starts_with("Compression=yes\nServerAliveInterval=30\n"));
        assert_eq!(parse_ssh_options(&stored).unwrap(), options);
        assert_eq!(ssh_option_arguments(&stored).unwrap()[2], "IdentityFile=\"~/.ssh/fake key\"");
        assert!(parse_ssh_options("").unwrap().is_empty());
    }

    #[test]
    fn dangerous_options_are_refused_in_any_spelling() {
        for key in DANGEROUS {
            for key in [key.to_string(), key.to_uppercase(), format!(" {} ", key.to_lowercase())] {
                let error = parse_ssh_options(&format!("{key}=Fake-Value")).unwrap_err().to_string();
                assert!(error.contains("isn't allowed") && !error.contains("Fake-Value"), "{error}");
            }
            assert!(!ALLOWED.iter().any(|(a, _)| a == key), "{key}");
        }
        for text in ["Made Up=1", "Compression", "=yes", "Compression yes"] {
            assert!(parse_ssh_options(text).is_err(), "{text}");
        }
    }

    #[test]
    fn bad_values_are_refused() {
        for text in [
            "Compression=maybe",
            "ServerAliveInterval=-1",
            "ServerAliveInterval=007",
            "ServerAliveInterval=99999",
            "Ciphers=+3des-cbc",
            "Ciphers=aes*",
            "Ciphers=aes256-ctr,3des-cbc",
            "Ciphers=",
            "KexAlgorithms=diffie-hellman-group1-sha1",
            "MACs=hmac-md5",
            "IdentityFile=relative",
            "IdentityFile=~/.ssh/%h",
            "IdentityFile=/a/${HOME}",
            "IdentityFile=/a\" ProxyCommand=\"id",
            "LocalForward=0.0.0.0:8080 a.example:80",
            "LocalForward=*:8080 a.example:80",
            "LocalForward=/tmp/socket a.example:80",
            "LocalForward=8080",
            "LocalForward=8080 -oProxyCommand:80",
            "LocalForward=8080 2001:db8::1:80",
            "RemoteForward=8080",
            "DynamicForward=0",
            "DynamicForward=70000",
            "Compression=yes\nCompression=no",
        ] {
            assert!(parse_ssh_options(text).is_err(), "{text}");
        }
    }

    #[test]
    fn putty_command_lines() {
        let (text, notes) =
            from_putty("-ssh -C -L 8080:intranet.example:80 -R 9000:[2001:db8::1]:90 -D 1080 -o ServerAliveInterval=30 -i /keys/fake");
        assert_eq!(
            text,
            "Compression=yes\nLocalForward=8080 intranet.example:80\nRemoteForward=9000 [2001:db8::1]:90\nDynamicForward=1080\n\
             ServerAliveInterval=30\nIdentityFile=/keys/fake"
        );
        assert!(notes.is_empty(), "{notes:?}");
    }

    #[test]
    fn nothing_dangerous_or_secret_survives_a_putty_command_line() {
        let line = "-pw Fake-Secret -A -proxycmd \"Fake-Secret x\" -o \"ProxyCommand Fake-Secret\" -oLocalCommand=Fake-Secret \
                    -o stricthostkeychecking=no -L *:1:a.example:2 -m Fake-Secret stray -i C:\\Fake-Secret.ppk -o";
        let (text, notes) = from_putty(line);
        assert_eq!(text, "");
        assert!(!notes.join(" ").contains("Fake-Secret"), "{notes:?}");
        assert!(notes.iter().any(|n| n.contains("password")) && notes.iter().any(|n| n.contains("ProxyCommand")));
        for odd in ["-L", "-L ]", "-L :[", "\"", "-", "-L é:é:é", "-oé"] {
            assert_eq!(from_putty(odd).0, "", "{odd}");
        }
    }
}
