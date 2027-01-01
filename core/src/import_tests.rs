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

fn ssh(name: &str, more: &str) -> String {
    node(name, more).replace("\"RDP\"", "\"SSH2\"")
}

/// The plan's items in a store of their own.
fn stored(p: &ImportPlan) -> (tempfile::TempDir, Store) {
    let dir = tempdir().unwrap();
    let store = Store::open(dir.path().join("c.json").to_string_lossy().into()).unwrap();
    store.import(p).unwrap();
    (dir, store)
}

fn id(p: &ImportPlan, name: &str) -> String {
    p.items.iter().find(|i| i.name == name).unwrap().id.clone()
}

#[test]
fn whatever_can_run_something_is_off_until_reviewed() {
    let body = format!(
        "<Node Name=\"F\" Type=\"Container\" OpeningCommand=\"uptime\" PreExtApp=\"Folder tool\">{}{}</Node>",
        ssh(
            "a",
            "SSHOptions=\"-C -o ProxyCommand=evil -pw Fake-Secret\" InheritOpeningCommand=\"true\" PostExtApp=\"WinSCP\" ExtApp=\"C:\\evil.exe\""
        ),
        ssh("plain", ""),
    );
    let p = plan(&body);
    assert!(p.left_out().is_empty(), "{:?}", p.left_out());
    let notes = &p.rows()[0].notes;
    assert!(notes.contains(&"Off until you review it: SSH options, opening command, tool after disconnecting".into()), "{notes:?}");
    assert!(notes.contains(&"The SSH option ProxyCommand is left out".into()), "{notes:?}");
    let everything = format!("{:?} {:?}", p.items, p.rows());
    assert!(!everything.contains("evil") && !everything.contains("Fake-Secret"), "{everything}");
    assert!(p.rows()[1].notes.is_empty());

    let (_dir, store) = stored(&p);
    let (f, a) = (id(&p, "F"), id(&p, "a"));
    let get = |field| store.effective(a.clone()).unwrap()[&field].clone();
    assert_eq!((get(Field::OpeningCommand), get(Field::SshOptions), get(Field::ToolAfter)), Default::default());
    let shown = store.pending_review(a.clone());
    let list: Vec<_> = shown.iter().map(|p| (p.field, p.source_id.as_str())).collect();
    let want = [(Field::SshOptions, &a), (Field::ToolAfter, &a), (Field::OpeningCommand, &f), (Field::ToolBefore, &f)];
    assert_eq!(list, want.map(|(f, id)| (f, id.as_str())), "all of the folder's, not just what a inherits");
    store.mark_reviewed(a.clone(), shown).unwrap();
    assert_eq!((get(Field::SshOptions), get(Field::OpeningCommand)), ("Compression=yes".into(), "uptime".into()));
    assert!(store.pending_review(f).is_empty());
    assert!(store.effective(id(&p, "plain")).unwrap()[&Field::ToolBefore].is_empty(), "it didn't inherit in mRemoteNG");
}

#[test]
fn rdp_settings_are_mapped() {
    let more = "Descr=\"Line 1&#13;&#10;Line 2\" Icon=\"Database\" TabColor=\"#FF00AAFF\" EnvironmentTags=\"#PROD; web,\" MacAddress=\"00-11-22-AA-BB-CC\" \
        UserField=\"rack 4\" Colors=\"Colors16Bit\" Resolution=\"SmartSize\" DisplayWallpaper=\"false\" DisableFullWindowDrag=\"true\" \
        NetworkConnectionType=\"Lan\" RedirectSound=\"LeaveAtRemoteComputer\" SoundQuality=\"High\" RedirectAudioCapture=\"true\" \
        RedirectKeys=\"true\" RedirectDiskDrives=\"All\" ConnectToConsole=\"true\" UseRestrictedAdmin=\"true\" \
        RDGatewayUsageMethod=\"Detect\" RDGatewayHostname=\"gw.example\" RDGatewayUseConnectionCredentials=\"No\" RDGatewayUsername=\"gwuser\" \
        LoadBalanceInfo=\"tsv://fake\" StartProgram=\"C:\\app.exe\" RDPMinutesToIdleTimeout=\"30\"";
    let p = plan(&node("a", more));
    assert_eq!(p.left_out(), ["shared drives"]);
    assert_eq!(
        p.rows()[0].notes,
        ["Shares with the server: microphone", "Uses the gateway gw.example", "Off until you review it: start program"]
    );
    let i = &p.items[0];
    assert_eq!((i.notes.as_str(), i.icon, i.mac_address.as_str()), ("Line 1\nLine 2", Some(Icon::Database), "00:11:22:aa:bb:cc"));
    let want = [
        (Field::Password, "ask"),
        (Field::TabColor, "#00aaff"),
        (Field::Tags, "#PROD, web"),
        (Field::UserField, "rack 4"),
        (Field::ColorDepth, "16"),
        (Field::Resolution, "smart"),
        (Field::Wallpaper, "off"),
        (Field::WindowDrag, "off"),
        (Field::NetworkType, "lan"),
        (Field::Sound, "remote"),
        (Field::SoundQuality, "high"),
        (Field::Microphone, "on"),
        (Field::KeyCombinations, "on"),
        (Field::Console, "on"),
        (Field::CredentialProtection, "restricted_admin"),
        (Field::GatewayUsage, "detect"),
        (Field::GatewayHost, "gw.example"),
        (Field::GatewayLogin, "separate"),
        (Field::GatewayUsername, "gwuser"),
        (Field::LoadBalanceInfo, "tsv://fake"),
        (Field::StartProgram, "C:\\app.exe"),
        (Field::IdleTimeout, "30"),
    ];
    assert_eq!(i.own, want.into_iter().map(|(f, v)| (f, v.to_owned())).collect(), "and nothing else");
    assert!(i.needs_review);
}

#[test]
fn new_settings_follow_the_inheritance_in_the_file() {
    let body = format!(
        "<Node Name=\"F\" Type=\"Container\" Colors=\"Colors16Bit\" ConnectToConsole=\"true\" Descr=\"from F\" RedirectPrinters=\"true\">{}{}</Node>",
        node(
            "yes",
            "InheritColors=\"true\" InheritUseConsoleSession=\"true\" InheritDescription=\"true\" InheritRedirectPrinters=\"true\""
        ),
        node("no", "Colors=\"Colors24Bit\""),
    );
    let p = plan(&body);
    let (_dir, store) = stored(&p);
    let folder = id(&p, "F");
    for field in [Field::ColorDepth, Field::Console, Field::Printers] {
        assert_eq!(store.resolve(id(&p, "yes"), field).source_id.as_ref(), Some(&folder), "{field:?}");
    }
    let no = store.effective(id(&p, "no")).unwrap();
    assert_eq!((no[&Field::ColorDepth].as_str(), no[&Field::Console].as_str(), no[&Field::Printers].as_str()), ("24", "off", "off"));
    assert_eq!(p.items.iter().map(|i| i.notes.as_str()).collect::<Vec<_>>(), ["from F", "from F", ""]);
}

#[test]
fn gateway_passwords_are_kept_apart() {
    let body = format!(
        "<Node Name=\"F\" Type=\"Container\" RDGatewayPassword=\"{}\">{}{}</Node>",
        sealed("Fake-Gateway"),
        node("a", &format!("Password=\"{}\" InheritRDGatewayPassword=\"true\"", sealed("Fake-Main"))),
        node("b", "RDGatewayPassword=\"AAAA\""),
    );
    let p = plan(&body);
    let (folder, a) = (id(&p, "F"), id(&p, "a"));
    assert_eq!(p.password_ids(), [format!("{folder}.gateway"), a.clone()]);
    assert_eq!(p.password(format!("{folder}.gateway")).as_deref(), Some("Fake-Gateway"));
    assert_eq!(p.rows()[1].notes, ["Its gateway password couldn't be read"]);

    let (dir, store) = stored(&p);
    store.passwords_saved(p.password_ids()).unwrap();
    let get = |id: &str, f| store.resolve(id.into(), f).value;
    assert_eq!((get(&a, Field::Password), get(&a, Field::GatewayPassword)), ("saved".into(), "saved".into()));
    assert_eq!((get(&folder, Field::Password), get(&folder, Field::GatewayPassword)), ("ask".into(), "saved".into()));
    assert_eq!(get(&id(&p, "b"), Field::GatewayPassword), "ask");
    assert!(!std::fs::read_to_string(dir.path().join("c.json")).unwrap().contains("Fake-"));
}

#[test]
fn tunnels_are_found_by_name() {
    let tunnel = |name: &str| format!("SSHTunnelConnectionName=\"{name}\"");
    let body = [
        node("a", &tunnel("jump")),
        node("jump", ""),
        ssh("jump", ""),
        node("lost", &tunnel("nowhere")),
        ssh("x", &tunnel("y")),
        ssh("y", &tunnel("x")),
        ssh("self", &tunnel("self")),
        format!(
            "<Node Name=\"F\" Type=\"Container\" {}>{}{}</Node>",
            tunnel("gone"),
            node("inherits", "InheritSSHTunnelConnectionName=\"true\""),
            node("direct", "")
        ),
    ];
    let p = plan(&body.concat());
    let (_dir, store) = stored(&p);
    let get = |name| store.resolve(id(&p, name), Field::Tunnel).value;
    let jump = p.items.iter().find(|i| i.name == "jump" && i.kind == ItemKind::Ssh).unwrap().id.clone();
    assert_eq!(get("a"), jump);
    for name in ["lost", "x", "self", "inherits"] {
        assert_eq!(get(name), TUNNEL_MISSING, "{name}");
        assert_eq!(p.rows().iter().find(|r| r.name == name).unwrap().notes.len(), 1, "{name}");
    }
    assert_eq!((get("y"), get("direct")), (id(&p, "x"), "".into()));
}

#[test]
fn values_that_make_no_sense_are_left_out_with_a_note() {
    let long = "x".repeat(20_000);
    let more = format!(
        "Descr=\"{long}\" UserField=\"{long}\" RDGatewayHostname=\"-oProxyCommand=evil\" RDPMinutesToIdleTimeout=\"-3\" MacAddress=\"evil\" \
         TabColor=\"evil\" Colors=\"evil\" Resolution=\"Res1x1\" PreExtApp=\"../evil\" StartProgram=\"a&#10;evil\""
    );
    let p = plan(&node("a", &more));
    assert_eq!(p.items[0].own, [(Field::Password, "ask".into())].into());
    assert_eq!(p.items[0].notes.len(), MAX_NOTES);
    assert_eq!(p.rows()[0].notes.len(), 8, "{:?}", p.rows()[0].notes);
}

#[test]
fn unusable_connections_are_skipped_with_a_reason() {
    let body = [
        node("ica", "").replace("\"RDP\"", "\"ICA\""),
        node("x", "").replace("x.example", "-oProxyCommand=evil"),
        node("y", "").replace("y.example", ""),
        node("ssh", "Username=\"-oProxyCommand=evil\"").replace("\"RDP\"", "\"SSH2\"").replace("3389", "99999"),
        node("v6", "").replace("v6.example", "[2001:db8::1]"),
    ];
    let p = plan(&body.concat());
    let rows = p.rows();
    assert_eq!(rows.iter().map(|r| r.skipped).collect::<Vec<_>>(), [true, true, true, false, false]);
    assert_eq!(rows[0].notes, ["ICA isn't supported yet"]);
    assert_eq!(p.items.len(), 2);
    assert_eq!((p.items[0].port, p.items[0].own.len(), rows[3].notes.len()), (22, 1, 2));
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

#[test]
fn a_small_file_cannot_use_up_the_memory() {
    // Long folder settings and very many children: once 2 GB from 1 MB.
    let long = "x".repeat(100_000);
    let children = "<Node Name=\"a\"/>".repeat(MAX_ITEMS + 1);
    let folder = |more: &str, inside: &str| {
        format!("<Node Name=\"f\" Type=\"Container\" SSHTunnelConnectionName=\"{long}\" Descr=\"{long}\" {more}>{inside}</Node>")
    };
    let result = open(&file(&folder("", &children))).unwrap().unlock("".into());
    assert!(matches!(result, Err(ImportError::Unsupported { .. })));

    let child = "<Node Name=\"a\" Hostname=\"a.example\" InheritDescription=\"true\" InheritSSHTunnelConnectionName=\"true\"/>";
    let result = open(&file(&folder("", &child.repeat(20_000)))).unwrap().unlock("".into());
    assert!(matches!(result, Err(ImportError::Unsupported { .. })), "the notes alone would be 200 MB");
}

#[test]
fn absurd_amounts_of_decryption_are_refused() {
    let slow = Scheme::Aead { engine: Engine_::Aes, mode: Mode::Gcm, iterations: 200_000 };
    let text = format!(
        "<Connections EncryptionEngine=\"AES\" BlockCipherMode=\"GCM\" KdfIterations=\"200000\" Protected=\"{}\" ConfVersion=\"2.8\">{}</Connections>",
        encrypt(slow, "ThisIsNotProtected", DEFAULT_PASSWORD),
        node("a", "Password=\"AAAA\"").repeat(6000)
    );
    let started = std::time::Instant::now();
    let error = open(&text).unwrap().unlock("".into()).err().unwrap().to_string();
    assert!(error.contains("too long"), "{error}");
    assert!(started.elapsed().as_secs() < 60);
}

#[test]
fn unlocking_can_be_cancelled() {
    let slow = Scheme::Aead { engine: Engine_::Aes, mode: Mode::Gcm, iterations: 100_000 };
    let text = format!(
        "<Connections EncryptionEngine=\"AES\" BlockCipherMode=\"GCM\" KdfIterations=\"100000\" Protected=\"{}\" ConfVersion=\"2.8\">{}</Connections>",
        encrypt(slow, "ThisIsNotProtected", DEFAULT_PASSWORD),
        node("a", &format!("Password=\"{}\"", "A".repeat(100))).repeat(9000)
    );
    let f = open(&text).unwrap();
    std::thread::scope(|scope| {
        let unlock = scope.spawn(|| f.unlock("".into()).err());
        std::thread::sleep(std::time::Duration::from_millis(500));
        assert!(!unlock.is_finished());
        let started = std::time::Instant::now();
        f.cancel();
        assert_eq!(unlock.join().unwrap(), Some(ImportError::Cancelled));
        assert!(started.elapsed().as_secs() < 3);
    });
    assert_eq!(f.unlock("".into()).err(), Some(ImportError::Cancelled));
}

#[test]
fn imported_connections_do_not_get_the_default_sign_in() {
    let body = format!(
        "{}<Node Name=\"F\" Type=\"Container\">{}</Node><Node Name=\"G\" Type=\"Container\" Password=\"{}\">{}</Node>",
        node("bare", ""),
        node("inherits nothing", "InheritPassword=\"true\"").replace("inherits nothing.example", "b.example"),
        sealed("Fake-1"),
        node("inherits", "InheritPassword=\"true\""),
    );
    let p = plan(&body);
    let own = |name: &str| p.items.iter().find(|i| i.name == name).unwrap().own.get(&Field::Password).cloned();
    assert_eq!((own("bare").as_deref(), own("inherits nothing").as_deref()), (Some("ask"), Some("ask")));
    assert_eq!(own("inherits"), None, "its folder has a password");
    assert!(p.rows().iter().all(|r| r.notes.is_empty()));
    assert_eq!(p.rows().iter().map(|r| r.password).collect::<Vec<_>>(), [RowPassword::None, RowPassword::None, RowPassword::Inherited]);
}

#[test]
fn imported_start_programs_wait_for_a_review() {
    let p = plan(&(node("a", "StartProgram=\"evil.exe\"") + &node("b", "StartProgram=\"evil&#8238;exe\"")));
    let (_dir, store) = stored(&p);
    let a = id(&p, "a");
    assert_eq!((store.effective(a.clone()).unwrap()[&Field::StartProgram].as_str(), store.pending_review(a).len()), ("", 1));
    assert_eq!(p.rows()[0].notes, ["Off until you review it: start program"]);
    assert_eq!(p.rows()[1].notes, ["Its start program wasn't valid and is left out"]);
}

fn other(name: &str, protocol: &str, port: &str, more: &str) -> String {
    format!("<Node Name=\"{name}\" Type=\"Connection\" Protocol=\"{protocol}\" Port=\"{port}\" Hostname=\"{name}.example\" {more}/>")
}

#[test]
fn telnet_is_imported_and_marked() {
    let p = plan(&format!(
        "<Node Name=\"Lab\" Type=\"Container\" Username=\"lab\" Password=\"{}\">{}{}{}</Node>",
        sealed("Fake-Lab"),
        other("switch", "Telnet", "2323", "InheritUsername=\"true\" InheritPassword=\"true\" PuttySession=\"Mine\""),
        other("router", "Telnet", "x", &format!("Username=\"ann\" Password=\"{}\"", sealed("Fake-Own"))),
        other("old", "Rlogin", "513", ""),
    ));
    let switch = p.items.iter().find(|i| i.name == "switch").unwrap();
    assert_eq!((switch.kind, switch.port, switch.own.len()), (ItemKind::Telnet, 2323, 0), "everything comes from the folder");
    let router = p.items.iter().find(|i| i.name == "router").unwrap();
    assert_eq!((router.port, router.own[&Field::Username].as_str()), (23, "ann"));
    assert_eq!(p.password(router.id.clone()).as_deref(), Some("Fake-Own"));
    let rows = p.rows();
    assert_eq!(
        (rows[0].protocol.as_str(), rows[0].password, &rows[0].notes[..]),
        ("Telnet", RowPassword::Inherited, &["Not encrypted".to_owned()][..])
    );
    assert!(rows[2].skipped && p.items.iter().all(|i| i.name != "old"));
    assert_eq!(p.left_out(), ["PuTTY sessions"]);
}

#[test]
fn web_addresses_are_taken_apart() {
    let web = |name: &str, protocol: &str, port: &str, host: &str| {
        format!("<Node Name=\"{name}\" Type=\"Connection\" Protocol=\"{protocol}\" Port=\"{port}\" Hostname=\"{host}\"/>")
    };
    let p = plan(
        &[
            web("plain", "HTTPS", "8443", "web.example"),
            web("page", "HTTP", "80", "web.example/admin?a=1"),
            web("full", "HTTP", "80", "https://web.example/ui/"),
            web("port", "HTTPS", "443", "https://[2001:db8::1]:9443"),
            web("login", "HTTPS", "443", "https://ann:Fake@web.example"),
        ]
        .concat(),
    );
    let got: Vec<_> =
        p.items.iter().map(|i| (i.kind, i.host.as_str(), i.port, i.own.get(&Field::WebPath).map_or("", String::as_str))).collect();
    assert_eq!(
        got,
        [
            (ItemKind::Https, "web.example", 8443, ""),
            (ItemKind::Http, "web.example", 80, "/admin?a=1"),
            (ItemKind::Https, "web.example", 443, "/ui/"),
            (ItemKind::Https, "2001:db8::1", 9443, ""),
        ]
    );
    let rows = p.rows();
    assert_eq!(rows[1].notes, ["Not encrypted"]);
    assert!(rows[2].notes.is_empty() && rows[4].skipped, "a password in an address isn't taken over");
}

#[test]
fn vnc_and_macs_are_imported() {
    let p = plan(&format!(
        "<Node Name=\"Desks\" Type=\"Container\" VNCViewOnly=\"true\" VNCProxyType=\"ProxyNone\">{}{}{}</Node>",
        other("pc", "VNC", "5901", &format!("Password=\"{}\" VNCSmartSizeMode=\"SmartSNo\" VNCViewOnly=\"false\"", sealed("Fake-Vnc"))),
        other("proxied", "VNC", "5900", "InheritVNCViewOnly=\"true\" VNCProxyType=\"ProxySocks5\" VNCSmartSizeMode=\"SmartSAspect\""),
        other("mac", "ARD", "5900", "Username=\"ann\" VNCViewOnly=\"false\""),
    ));
    let get = |name: &str| p.items.iter().find(|i| i.name == name).unwrap();
    let pc = get("pc");
    assert_eq!((pc.kind, pc.port, pc.own[&Field::ScreenSize].as_str()), (ItemKind::Vnc, 5901, "actual"));
    assert_eq!(pc.own[&Field::ViewOnly], "off", "unlike its folder");
    assert_eq!(p.password(pc.id.clone()).as_deref(), Some("Fake-Vnc"));
    assert!(!get("proxied").own.contains_key(&Field::ViewOnly), "from its folder");
    assert_eq!((get("mac").kind, get("mac").own[&Field::Username].as_str()), (ItemKind::Ard, "ann"));
    assert!(p.items.iter().all(|i| !i.own.contains_key(&Field::ScreenClipboard)));
    assert_eq!(p.rows()[1].notes, ["Not encrypted", "Its proxy isn't supported, so it connects directly"]);
    assert_eq!(p.left_out(), ["VNC proxies"]);
}
