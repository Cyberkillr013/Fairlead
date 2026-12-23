use super::*;
use crate::mrcrypt::seal::encrypt;
use tempfile::tempdir;

const GCM: Scheme = Scheme::Aead { engine: Engine_::Aes, mode: Mode::Gcm, iterations: 1000 };

fn open(text: &str) -> Result<ImportFile, ImportError> {
    let dir = tempdir().unwrap();
    let path = dir.path().join("fake.xml");
    std::fs::write(&path, text).unwrap();
    ImportFile::open(path.to_string_lossy().into())
}

fn file_with(master: &str, attributes: &str, body: &str) -> String {
    let word = if master == DEFAULT_PASSWORD { "ThisIsNotProtected" } else { "ThisIsProtected" };
    format!(
        "\u{feff}<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<mrng:Connections xmlns:mrng=\"http://mremoteng.org\" Name=\"Connections\" EncryptionEngine=\"AES\" BlockCipherMode=\"GCM\" KdfIterations=\"1000\" Protected=\"{}\" ConfVersion=\"2.8\" {attributes}>{body}</mrng:Connections>",
        encrypt(GCM, word, master)
    )
}

fn file(body: &str) -> String {
    file_with(DEFAULT_PASSWORD, "", body)
}

fn node(name: &str, more: &str) -> String {
    format!(
        "<Node Name=\"{name}\" Type=\"Connection\" Protocol=\"RDP\" Port=\"3389\" Hostname=\"{name}.example\" UseCredSsp=\"true\" RDPAuthenticationLevel=\"WarnOnFailedAuth\" RedirectClipboard=\"true\" {more}/>"
    )
}

fn plan(body: &str) -> ImportPlan {
    open(&file(body)).unwrap().unlock("".into()).unwrap()
}

fn sealed(secret: &str) -> String {
    encrypt(GCM, secret, DEFAULT_PASSWORD)
}

#[test]
fn folders_inheritance_and_passwords() {
    let body = format!(
        "<Node Name=\"Site\" Type=\"Container\" Username=\"admin\" Domain=\"CORP\" Password=\"{}\" Port=\"3390\" Protocol=\"RDP\" RedirectClipboard=\"true\">{}{}{}</Node>",
        sealed("Fake-1"),
        node("a", "InheritUsername=\"true\" InheritDomain=\"true\" InheritPassword=\"true\" InheritPort=\"True\" Favorite=\"true\""),
        node("b", &format!("Username=\"bob\" Password=\"{}\"", sealed("Fake-2"))),
        node("c", ""),
    );
    let p = plan(&body);
    assert_eq!((p.folder_count(), p.connection_count(), p.password_count()), (1, 3, 2));

    let dir = tempdir().unwrap();
    let store = Store::open(dir.path().join("c.json").to_string_lossy().into()).unwrap();
    store.import(&p).unwrap();
    let items = store.items();
    let id = |n: &str| items.iter().find(|i| i.name == n).unwrap().id.clone();
    let get = |n: &str, f| store.resolve(id(n), f).value;

    assert_eq!(get("a", Field::Password), PASSWORD_ASK, "not saved until the Keychain has it");
    store.passwords_saved(p.password_ids()).unwrap();
    assert_eq!((get("a", Field::Username), get("a", Field::Domain)), ("admin".into(), "CORP".into()));
    assert_eq!(store.resolve(id("a"), Field::Password), crate::Resolved { value: "saved".into(), source_id: Some(id("Site")) });
    assert_eq!(items.iter().find(|i| i.name == "a").map(|i| (i.port, i.favorite)), Some((3390, true)));
    assert_eq!((get("b", Field::Username), get("b", Field::Password)), ("bob".into(), "saved".into()));
    // "c" doesn't inherit and has nothing of its own, so it must not pick up the folder's sign-in.
    assert_eq!((get("c", Field::Username), get("c", Field::Password)), ("".into(), "ask".into()));
    assert_eq!(p.password(id("Site")).as_deref(), Some("Fake-1"));
    assert_eq!(p.password(id("b")).as_deref(), Some("Fake-2"));
    let kinds: Vec<_> = p.rows().iter().map(|r| r.password).collect();
    assert_eq!(kinds, [RowPassword::Inherited, RowPassword::Own, RowPassword::None]);
    assert!(!std::fs::read_to_string(dir.path().join("c.json")).unwrap().contains("Fake-"));
}

#[test]
fn master_passwords() {
    let secret = encrypt(GCM, "Fake-1", "Fake-Mäster");
    let text = file_with("Fake-Mäster", "", &node("a", &format!("Password=\"{secret}\"")));
    let f = open(&text).unwrap();
    assert!(f.needs_password());
    for wrong in ["", "mR3m", "fake-mäster", "Fake-Mäster "] {
        assert_eq!(f.unlock(wrong.into()).err(), Some(ImportError::WrongPassword), "{wrong}");
    }
    let p = f.unlock("Fake-Mäster".into()).unwrap();
    assert_eq!(p.password(p.password_ids()[0].clone()).as_deref(), Some("Fake-1"));
    assert!(!open(&file("")).unwrap().needs_password());
}

#[test]
fn fully_encrypted_files() {
    let inner = encrypt(GCM, &node("a", ""), "Fake-M");
    let f = open(&file_with("Fake-M", "FullFileEncryption=\"true\"", &inner)).unwrap();
    assert_eq!(f.unlock("nope".into()).err(), Some(ImportError::WrongPassword));
    assert_eq!(f.unlock("Fake-M".into()).unwrap().connection_count(), 1);
    let other = encrypt(GCM, &node("a", ""), "different");
    let f = open(&file_with("Fake-M", "FullFileEncryption=\"true\"", &other)).unwrap();
    assert!(matches!(f.unlock("Fake-M".into()), Err(ImportError::Damaged { .. })));
}

#[test]
fn old_files() {
    let secret = encrypt(Scheme::Legacy, "Fake-1", "Fake-M");
    let xml = format!(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?><Connections Name=\"C\" Protected=\"{}\" ConfVersion=\"2.5\">{}</Connections>",
        encrypt(Scheme::Legacy, "ThisIsProtected", "Fake-M"),
        node("a", &format!("Password=\"{secret}\""))
    );
    for text in [xml.clone(), encrypt(Scheme::Legacy, &xml, "Fake-M")] {
        let f = open(&text).unwrap();
        assert!(f.needs_password());
        // The old scheme has no real integrity check: about 1 in 256 wrong passwords
        // decrypts to rubbish without an error, so try many.
        for n in 0..1500 {
            assert_eq!(f.unlock(format!("wrong{n}")).err(), Some(ImportError::WrongPassword));
        }
        let p = f.unlock("Fake-M".into()).unwrap();
        assert_eq!(p.password(p.password_ids()[0].clone()).as_deref(), Some("Fake-1"));
    }
}

#[test]
fn weaker_security_is_never_imported() {
    let folder = format!(
        "<Node Name=\"F\" Type=\"Container\" RDPAuthenticationLevel=\"NoAuth\" UseCredSsp=\"false\">{}</Node>",
        node("inherits", "InheritRDPAuthenticationLevel=\"true\" InheritUseCredSsp=\"true\"")
    );
    let direct = node("direct", "").replace("WarnOnFailedAuth", "NoAuth").replace("UseCredSsp=\"true\"", "UseCredSsp=\"False\"");
    let p = plan(&(folder + &direct + &node("fine", "")));
    assert!(p.items.iter().all(|i| i.nla_required && i.min_tls == MinTls::Tls12));
    let notes: Vec<_> = p.rows().into_iter().map(|r| r.notes).collect();
    let both = ["Certificate check was off, now on".to_owned(), "NLA was off, now required".into()];
    assert_eq!(notes, [both.to_vec(), both.to_vec(), vec![]]);
}

#[test]
fn commands_are_not_imported() {
    let p = plan(&node("a", "SSHOptions=\"-o ProxyCommand=evil\" OpeningCommand=\"evil\" PreExtApp=\"evil\" Descr=\"hello\""));
    assert_eq!(p.left_out(), ["SSH options", "external tools", "notes", "opening commands"]);
    assert!(!format!("{:?}", p.items).contains("evil"));
}

#[test]
fn unusable_connections_are_skipped_with_a_reason() {
    let body = [
        node("vnc", "").replace("\"RDP\"", "\"VNC\""),
        node("x", "").replace("x.example", "-oProxyCommand=evil"),
        node("y", "").replace("y.example", ""),
        node("ssh", "Username=\"-oProxyCommand=evil\"").replace("\"RDP\"", "\"SSH2\"").replace("3389", "99999"),
        node("v6", "").replace("v6.example", "[2001:db8::1]"),
    ];
    let p = plan(&body.concat());
    let rows = p.rows();
    assert_eq!(rows.iter().map(|r| r.skipped).collect::<Vec<_>>(), [true, true, true, false, false]);
    assert_eq!(rows[0].notes, ["VNC isn't supported yet"]);
    assert_eq!(p.items.len(), 2);
    assert_eq!((p.items[0].port, p.items[0].own.len(), rows[3].notes.len()), (22, 0, 2));
    assert_eq!(p.items[1].host, "2001:db8::1");
}

#[test]
fn a_damaged_password_does_not_stop_the_import() {
    let p = plan(&(node("a", "Password=\"AAAA\"") + &node("b", &format!("Password=\"{}\"", sealed("Fake-1")))));
    assert_eq!((p.connection_count(), p.password_count()), (2, 1));
    assert_eq!(p.rows()[0].notes, ["Its password couldn't be read"]);
}

#[test]
fn ids_from_the_file_are_not_used() {
    let body = node("a", "Id=\"dup\"") + &node("b", "Id=\"dup\"");
    assert!(plan(&body).items.iter().all(|i| i.id != "dup"));
}

#[test]
fn hostile_xml_is_refused() {
    let bomb = "<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY a \"aaaa\"><!ENTITY b \"&a;&a;\">]><Connections ConfVersion=\"2.6\">&b;</Connections>";
    let external =
        "<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY a SYSTEM \"file:///etc/passwd\">]><Connections ConfVersion=\"2.6\">&a;</Connections>";
    for text in [bomb, external] {
        assert!(matches!(open(text), Err(ImportError::Unsupported { .. })));
    }
    assert!(matches!(open(&file("").replace("</mrng", "</other")), Err(ImportError::Damaged { .. })));
    for text in ["", "hello", "<html/>", "<Connections/>", "\0\u{1}", "{\"a\": 1}"] {
        assert!(open(text).is_err(), "{text:?}");
    }
    assert!(ImportFile::open("/dev/zero".into()).is_err());
    assert!(ImportFile::open("/nonexistent".into()).is_err());
}

#[test]
fn deep_nesting_is_refused_without_crashing() {
    let deep = |n: usize| "<Node Name=\"f\" Type=\"Container\">".repeat(n) + &"</Node>".repeat(n);
    assert_eq!(plan(&deep(25)).folder_count(), 25);
    for n in [40, 100_000] {
        let result = open(&file(&deep(n))).and_then(|f| f.unlock("".into()));
        assert!(result.is_err(), "{n}");
    }
}

#[test]
fn absurd_or_unknown_settings_are_refused() {
    let base = file("");
    for (from, to) in [
        ("KdfIterations=\"1000\"", "KdfIterations=\"4000000000\""),
        ("KdfIterations=\"1000\"", "KdfIterations=\"0\""),
        ("KdfIterations=\"1000\"", "KdfIterations=\"-5\""),
        ("\"AES\"", "\"ROT13\""),
        ("\"GCM\"", "\"ECB\""),
        ("\"2.8\"", "\"3.0\""),
        ("\"2.8\"", "\"1.0\""),
        ("ConfVersion=", "KeyProtection=\"Dpapi\" ConfVersion="),
    ] {
        assert!(open(&base.replace(from, to)).is_err(), "{to}");
    }
}

/// Writes the fake file used by the Swift tests:
/// `cargo test --lib write_fixture -- --ignored`
#[test]
#[ignore = "only to regenerate the fixture"]
fn write_fixture() {
    let body = format!(
        "\n<Node Name=\"Site\" Type=\"Container\" Username=\"admin\" Password=\"{}\" RedirectClipboard=\"true\">\n{}\n{}\n</Node>\n",
        sealed("Fake-Folder-1"),
        node("inherits", "InheritUsername=\"true\" InheritPassword=\"true\""),
        node("own", &format!("Username=\"bob\" Password=\"{}\"", sealed("Fake-Own-2"))),
    );
    let folder = concat!(env!("CARGO_MANIFEST_DIR"), "/../Tests/Fixtures");
    std::fs::create_dir_all(folder).unwrap();
    std::fs::write(format!("{folder}/fake-import.xml"), file(&body)).unwrap();
}

/// Reads files made by mRemoteNG itself. They aren't in this repository; point
/// MREMOTENG_FILES at mRemoteNGTests/Resources in a checkout of mRemoteNG.
#[test]
#[ignore = "needs a checkout of mRemoteNG"]
fn opens_files_made_by_mremoteng() {
    let dir = std::path::PathBuf::from(std::env::var("MREMOTENG_FILES").unwrap());
    for (name, master) in [
        ("confCons_v2_5.xml", ""),
        ("confCons_v2_5_fullencryption.xml", ""),
        ("confCons_v2_5_passwordis_Password_fullencryption.xml", "Password"),
        ("confCons_v2_6.xml", ""),
        ("confCons_v2_6_5k-iterations.xml", ""),
        ("confCons_v2_6_fullencryption.xml", ""),
        ("confCons_v2_6_passwordis_Password.xml", "Password"),
        ("confCons_v2_6_passwordis_Password_fullencryption.xml", "Password"),
    ] {
        let f = ImportFile::open(dir.join(name).to_string_lossy().into()).unwrap();
        assert_eq!(f.needs_password(), !master.is_empty(), "{name}");
        assert_eq!(f.unlock("wrong".into()).err(), Some(ImportError::WrongPassword), "{name}");
        let p = f.unlock(master.into()).unwrap();
        let unread = p.rows().iter().filter(|r| r.notes.iter().any(|n| n.contains("password"))).count();
        println!("{name}: {} folders, {} rows, {} passwords, {unread} unread", p.folder_count(), p.rows().len(), p.password_count());
        assert_eq!(unread, 0, "{name}");
        assert!(p.folder_count() > 0 && p.password_count() > 0, "{name}");
    }
}
