use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::{Command, Stdio};

use fairlead_core::*;
use tempfile::tempdir;

const MARK: &str = "SUBJECT-TO-REPLACE";

/// A throwaway self-signed certificate. Its key is deleted with the folder.
fn make(subject: &str, names: &str) -> Vec<u8> {
    let dir = tempdir().unwrap();
    let config = format!("[req]\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\n[ext]\nsubjectAltName={names}\n");
    fs::write(dir.path().join("config"), config).unwrap();
    let ok = Command::new("/usr/bin/openssl")
        .args(["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-sha256", "-days", "30", "-utf8"])
        .args(["-config", "config", "-keyout", "key", "-outform", "DER", "-out", "cert", "-subj", subject])
        .current_dir(&dir)
        .stderr(Stdio::null())
        .status()
        .unwrap();
    assert!(ok.success());
    fs::read(dir.path().join("cert")).unwrap()
}

fn sample() -> Vec<u8> {
    make("/C=XX/O=Example Ltd/CN=web.example", "DNS:web.example,DNS:*.web.example,IP:192.0.2.7,IP:2001:db8::7,email:a@web.example")
}

/// Puts raw bytes where the subject and issuer text was. Nothing checks the signature.
fn with_text(tag: u8, bytes: &[u8]) -> ServerCertificate {
    let mut text = bytes.to_vec();
    assert!(text.len() <= MARK.len());
    text.resize(MARK.len(), if tag == 0x1e { 0 } else { b'.' });
    let mut der = make(&format!("/CN={MARK}"), "DNS:web.example");
    let mut found = 0;
    for i in 2..der.len() - MARK.len() {
        if der[i..].starts_with(MARK.as_bytes()) {
            der[i - 2] = tag;
            der[i..i + MARK.len()].copy_from_slice(&text);
            found += 1;
        }
    }
    assert_eq!(found, 2, "issuer and subject");
    parse_certificate(der).unwrap()
}

/// Made-up certificates for the store, where only the hash matters.
fn fake(fill: &str) -> ServerCertificate {
    ServerCertificate {
        sha256: fill.repeat(32),
        subject: "CN=web.example".into(),
        issuer: "CN=Example CA".into(),
        not_before_ms: 0,
        not_after_ms: 1,
        names: vec![],
    }
}

fn open(dir: &tempfile::TempDir) -> Result<CertificateStore, CoreError> {
    CertificateStore::open(dir.path().join("rdp-certificates.json").to_string_lossy().into())
}

#[test]
fn reads_a_certificate() {
    let der = sample();
    let c = parse_certificate(der.clone()).unwrap();
    assert_eq!(c.subject, "CN=web.example, O=Example Ltd, C=XX");
    assert_eq!(c.issuer, c.subject);
    assert_eq!(c.names, ["web.example", "*.web.example", "192.0.2.7", "2001:db8::7"]);
    assert_eq!(c.not_after_ms - c.not_before_ms, 30 * 24 * 3600 * 1000);

    let dir = tempdir().unwrap();
    fs::write(dir.path().join("cert"), der).unwrap();
    let out = Command::new("/usr/bin/openssl")
        .args(["x509", "-inform", "DER", "-in", "cert", "-noout", "-fingerprint", "-sha256"])
        .current_dir(&dir)
        .output()
        .unwrap();
    let theirs = String::from_utf8(out.stdout).unwrap();
    let ours = certificate_fingerprint(c.sha256);
    assert_eq!(theirs.trim().split_once('=').unwrap().1, ours.replace([' ', '\n'], ":"));
    assert_eq!(ours.lines().map(str::len).collect::<Vec<_>>(), [23; 4]);
}

#[test]
fn unreadable_certificates_are_refused() {
    let good = sample();
    let mut trailing = good.clone();
    trailing.push(0);
    let twice = [good.clone(), good.clone()].concat();
    let mut huge = good.clone();
    huge.resize(10_000_000, 0);
    for (what, bad) in [
        ("empty", vec![]),
        ("garbage", b"garbage".to_vec()),
        ("zeros", vec![0; 500]),
        ("trailing byte", trailing),
        ("two certificates", twice),
        ("huge", huge),
        ("endless length", vec![0x30, 0x84, 0xff, 0xff, 0xff, 0xff]),
        ("nested", [0x30, 0x80].repeat(10_000)),
    ] {
        assert_eq!(parse_certificate(bad), None, "{what}");
    }
    for end in 0..good.len() {
        assert_eq!(parse_certificate(good[..end].to_vec()), None, "cut at {end}");
    }
    // Whatever a changed byte does, it is never the same certificate and never a crash.
    let hash = parse_certificate(good.clone()).unwrap().sha256;
    for i in 0..good.len() {
        for bit in [1, 0x80] {
            let mut bad = good.clone();
            bad[i] ^= bit;
            assert!(parse_certificate(bad).is_none_or(|c| c.sha256 != hash));
        }
    }
}

#[test]
fn hostile_text_is_made_harmless() {
    let subject = |tag, bytes: &[u8]| with_text(tag, bytes).subject.trim_end_matches('.').to_string();
    assert_eq!(subject(0x0c, "a\u{1b}[2J\n\0\u{202e}b\u{200b}\u{ad}".as_bytes()), "CN=a[2Jb");
    assert_eq!(subject(0x0c, "a\u{e0041}\u{2028}\u{3164}\u{a0}b".as_bytes()), "CN=ab");
    // One name can't pretend to be several.
    assert_eq!(subject(0x0c, b"a, O=Good\\"), "CN=a\\, O\\=Good\\\\");
    // Markup stays as it is; showing it as plain text is up to the app.
    assert_eq!(subject(0x0c, b"<b>[x](y)</b>"), "CN=<b>[x](y)</b>");
    // Older encodings, including broken ones.
    assert_eq!(subject(0x1e, &[0, b'H', 0x20, 0x2e, 0xd8, 0, 0, b'i']), "CN=H\u{fffd}i");
    assert_eq!(subject(0x14, &[0xe9, 0x9b]), "CN=é");

    // Neither one long part nor many short ones get through whole.
    let long = |subject: &str| parse_certificate(make(subject, "DNS:web.example")).unwrap().subject;
    let ou = format!("/OU={}", "x".repeat(60));
    let many = long(&format!("{}/CN=web.example", ou.repeat(20)));
    assert!(many.starts_with("CN=web.example, OU=x") && many.ends_with('…'), "{many}");
    assert_eq!(many.chars().count(), 300);
    let names: Vec<_> = (0..200).map(|i| format!("DNS:{i}.example")).collect();
    assert_eq!(parse_certificate(make("/CN=a", &names.join(","))).unwrap().names.len(), 50);
}

#[test]
fn unknown_approved_changed() {
    let dir = tempdir().unwrap();
    let store = open(&dir).unwrap();
    let (a, b) = (fake("ab"), fake("cd"));
    let judge = |s: &CertificateStore, c: &ServerCertificate, system: bool, flags: u32| {
        judge_certificate(c, s.lookup("Web.Example.".into(), 3389).unwrap(), system, flags)
    };
    assert!(matches!(judge(&store, &a, false, 0), CertificateVerdict::Unknown { .. }));
    assert_eq!(judge(&store, &a, true, 0), CertificateVerdict::SystemTrusted);
    assert_eq!(store.lookup("web.example".into(), 3389).unwrap(), None, "trusted by macOS is not approved");

    store.trust("web.example".into(), 3389, &a).unwrap();
    for s in [&store, &open(&dir).unwrap()] {
        assert_eq!(judge(s, &a, false, 0), CertificateVerdict::Approved);
        assert_eq!(judge(s, &a, false, 1 | 8), CertificateVerdict::Approved, "the user saw this when approving");
        // Same names, a proper authority, nothing wrong: still a change.
        for (system, flags) in [(false, 0), (true, 0), (true, 15)] {
            let verdict = judge(s, &b, system, flags);
            assert!(matches!(verdict, CertificateVerdict::Changed { approved } if approved.sha256 == a.sha256 && approved.since_ms > 0));
        }
        assert_eq!(s.lookup("web.example".into(), 3390).unwrap(), None, "another port is another server");
        assert_eq!(s.lookup("other.example".into(), 3389).unwrap(), None);
        for (host, port) in [("", 3389), (".", 3389), ("-x", 3389), ("a b", 3389), ("web.example", 0)] {
            assert!(s.lookup(host.into(), port).is_err(), "{host}:{port}");
            assert!(s.trust(host.into(), port, &a).is_err(), "{host}:{port}");
        }
    }
}

#[test]
fn any_problem_prevents_silent_acceptance() {
    use CertificateReason::*;
    let reasons = |system, flags| match judge_certificate(&fake("ab"), None, system, flags) {
        CertificateVerdict::Unknown { reasons } => reasons,
        other => panic!("{other:?}"),
    };
    assert_eq!(reasons(false, 0), [NotTrustedBySystem]);
    assert_eq!(reasons(false, 15), [HostMismatch, Expired, NotYetValid, SelfSigned, NotTrustedBySystem]);
    for (flags, reason) in [(1, HostMismatch), (2, Expired), (4, NotYetValid), (8, SelfSigned), (16, Other), (1 << 31, Other)] {
        assert_eq!(reasons(true, flags), [reason]);
    }
}

#[test]
fn an_approved_certificate_is_never_replaced_silently() {
    let dir = tempdir().unwrap();
    let store = open(&dir).unwrap();
    let (a, b) = (fake("ab"), fake("cd"));
    store.trust("web.example".into(), 3389, &a).unwrap();
    store.trust("web.example".into(), 3389, &a).unwrap();
    assert!(store.trust("WEB.example.".into(), 3389, &b).is_err());
    assert_eq!(open(&dir).unwrap().lookup("web.example".into(), 3389).unwrap().unwrap().sha256, a.sha256);
    store.forget("web.example".into(), 3389).unwrap();
    assert_eq!(open(&dir).unwrap().lookup("web.example".into(), 3389).unwrap(), None);
    store.trust("web.example".into(), 3389, &b).unwrap();
    for bad in ["", "ab", &"AB".repeat(32), &"zz".repeat(32)] {
        assert!(store.trust("new.example".into(), 3389, &ServerCertificate { sha256: bad.into(), ..fake("ab") }).is_err());
    }
}

#[test]
fn a_damaged_list_is_refused_not_ignored() {
    let dir = tempdir().unwrap();
    let store = open(&dir).unwrap();
    store.trust("web.example".into(), 3389, &fake("ab")).unwrap();
    let path = dir.path().join("rdp-certificates.json");
    assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let good = fs::read_to_string(&path).unwrap();
    let entry = good[good.find("    {").unwrap()..good.rfind(']').unwrap()].trim();
    let twice = |other: &str| good.replacen(entry, &format!("{entry}, {other}"), 1);
    for bad in [
        "",
        "{}",
        "[]",
        &good[..good.len() - 5],
        &good.replace("abab", "ABAB"),
        &good.replacen("abab", "ab", 1),
        &good.replace("web.example\",\n      \"port", "-bad\",\n      \"port"),
        &good.replace("3389", "0"),
        &good.replace("\"since_ms\"", "\"extra\": 1, \"since_ms\""),
        &good.replace("\"format\": 1", "\"format\": 2"),
        &twice(entry),
        &twice(&entry.replace("web.example\",\n      \"port", "WEB.example.\",\n      \"port")),
    ] {
        assert_ne!(bad, good);
        fs::write(&path, bad).unwrap();
        assert!(open(&dir).is_err(), "{bad}");
    }
    fs::write(&path, good.replace("\"format\": 1", "\"format\": 2")).unwrap();
    assert!(matches!(open(&dir), Err(CoreError::TooNew)));
    // Text someone slipped into the file is as harmless as text from a server.
    fs::write(&path, good.replace("CN=web.example", "CN=\\u202eweb\\n.example")).unwrap();
    assert_eq!(open(&dir).unwrap().lookup("web.example".into(), 3389).unwrap().unwrap().subject, "CN=web.example");
    fs::write(&path, &good).unwrap();
    assert!(open(&dir).is_ok());
    // A list that can't be opened is not a missing list.
    fs::remove_file(&path).unwrap();
    fs::create_dir(&path).unwrap();
    assert!(open(&dir).is_err());
}
