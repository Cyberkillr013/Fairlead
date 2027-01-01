use std::fs;
use std::os::unix::fs::PermissionsExt;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use fairlead_core::*;
use tempfile::tempdir;

/// A made-up public key. No private half exists.
fn key(algorithm: &str, fill: u8) -> HostKey {
    let mut blob = (algorithm.len() as u32).to_be_bytes().to_vec();
    blob.extend(algorithm.as_bytes());
    blob.extend(32u32.to_be_bytes());
    blob.extend([fill; 32]);
    parse_presented_key(format!("fairlead-host {algorithm} {}\n", STANDARD.encode(blob))).unwrap()
}

fn open(dir: &tempfile::TempDir) -> Result<HostKeyStore, CoreError> {
    HostKeyStore::open(dir.path().join("keys.json").to_string_lossy().into())
}

#[test]
fn fingerprint_matches_ssh_keygen() {
    // From `ssh-keygen -lf` on this throwaway public key.
    let k = parse_presented_key(include_str!("fake_host_key.pub.txt").into()).unwrap();
    assert_eq!(k.fingerprint, include_str!("fake_host_key.fingerprint.txt").trim());
}

#[test]
fn unknown_trusted_changed() {
    let dir = tempdir().unwrap();
    let store = open(&dir).unwrap();
    let (a, b) = (key("ssh-ed25519", 1), key("ssh-ed25519", 2));
    let judge = |s: &HostKeyStore, k: &HostKey| judge_host_key(k, s.lookup("Web.Example.".into(), 22));
    assert_eq!(judge(&store, &a), HostKeyVerdict::Unknown);
    store.trust("web.example".into(), 22, &a).unwrap();
    for s in [&store, &open(&dir).unwrap()] {
        assert_eq!(judge(s, &a), HostKeyVerdict::Trusted);
        assert!(matches!(judge(s, &b), HostKeyVerdict::Changed { trusted } if trusted.fingerprint == a.fingerprint));
        // The same bytes under another algorithm are a change as well.
        assert!(matches!(judge(s, &key("ecdsa-sha2-nistp256", 1)), HostKeyVerdict::Changed { .. }));
        assert_eq!(s.lookup("web.example".into(), 2222), None, "another port is another server");
        assert_eq!(s.lookup("other.example".into(), 22), None);
    }
}

#[test]
fn a_trusted_key_is_never_replaced_silently() {
    let dir = tempdir().unwrap();
    let store = open(&dir).unwrap();
    let (a, b) = (key("ssh-ed25519", 1), key("ssh-ed25519", 2));
    store.trust("web.example".into(), 22, &a).unwrap();
    assert!(store.trust("WEB.example".into(), 22, &b).is_err());
    assert_eq!(store.lookup("web.example".into(), 22).unwrap().key, a.key);
    store.forget("web.example".into(), 22).unwrap();
    assert_eq!(open(&dir).unwrap().lookup("web.example".into(), 22), None);
    store.trust("web.example".into(), 22, &b).unwrap();
}

#[test]
fn a_damaged_list_is_refused_not_ignored() {
    let dir = tempdir().unwrap();
    let store = open(&dir).unwrap();
    store.trust("web.example".into(), 22, &key("ssh-ed25519", 1)).unwrap();
    let path = dir.path().join("keys.json");
    assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let good = fs::read_to_string(&path).unwrap();
    let entry = good[good.find("    {").unwrap()..good.rfind(']').unwrap()].trim();
    let twice = good.replacen(entry, &format!("{entry}, {entry}"), 1);
    for bad in
        ["", "{}", "[]", &good[..good.len() - 5], &good.replace("ssh-ed25519", "ssh-rsa"), &good.replace("web.example", "-bad"), &twice]
    {
        fs::write(&path, bad).unwrap();
        assert!(open(&dir).is_err(), "{bad}");
    }
    fs::write(&path, good).unwrap();
    assert!(open(&dir).is_ok());
}

#[test]
fn only_one_clean_key_line_is_accepted() {
    let good = known_hosts_for(&key("ssh-ed25519", 1));
    assert!(parse_presented_key(format!("# comment\n\n{good}")).is_some());
    let dsa = good.replace("ssh-ed25519", "ssh-dss");
    for bad in [
        "",
        "\n",
        "host",
        "host ssh-ed25519",
        "host ssh-ed25519 !!!!",
        "host ssh-ed25519 AAAA",
        &dsa,
        &format!("@revoked {good}"),
        &format!("{good}{good}"),
    ] {
        assert_eq!(parse_presented_key(bad.into()), None, "{bad}");
    }
}

#[test]
fn rsa_never_falls_back_to_sha1() {
    assert_eq!(host_key_algorithms_for(&key("ssh-rsa", 1)), "rsa-sha2-512,rsa-sha2-256");
    assert_eq!(host_key_algorithms_for(&key("ssh-ed25519", 1)), "ssh-ed25519");
}
