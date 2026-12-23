use std::collections::HashMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

use fairlead_core::*;
use tempfile::{TempDir, tempdir};

fn item(kind: ItemKind, name: &str, parent: Option<&str>) -> Item {
    Item {
        id: String::new(),
        parent: parent.map(Into::into),
        kind,
        name: name.into(),
        host: if kind == ItemKind::Folder {
            "".into()
        } else {
            format!("{name}.corp.example")
        },
        port: if kind == ItemKind::Ssh { 22 } else { 3389 },
        own: HashMap::new(),
        favorite: false,
        nla_required: true,
        min_tls: MinTls::Tls12,
    }
}

struct Fixture {
    dir: TempDir,
    store: Store,
}

impl Fixture {
    fn new() -> Self {
        let dir = tempdir().unwrap();
        let store = Store::open(
            dir.path()
                .join("f/connections.json")
                .to_string_lossy()
                .into(),
        )
        .unwrap();
        Self { dir, store }
    }
    fn path(&self) -> PathBuf {
        self.dir.path().join("f/connections.json")
    }
    fn reopen(&self) -> Result<Store, CoreError> {
        Store::open(self.path().to_string_lossy().into())
    }
    fn add(&self, kind: ItemKind, name: &str, parent: Option<&str>) -> String {
        self.store.add(item(kind, name, parent)).unwrap()
    }
    fn get(&self, id: &str) -> Item {
        self.store.items().into_iter().find(|i| i.id == id).unwrap()
    }
    fn set(&self, id: &str, field: Field, value: &str) -> Result<(), CoreError> {
        let mut i = self.get(id);
        i.own.insert(field, value.into());
        self.store.update(i)
    }
}

#[test]
fn saves_and_reloads() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "Prod", None);
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    f.set(&a, Field::Username, "ops").unwrap();
    assert_eq!(f.reopen().unwrap().items(), f.store.items());
}

#[test]
fn file_and_folder_are_private() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    let mode = |p: PathBuf| fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(f.path()), 0o600);
    assert_eq!(mode(f.dir.path().join("f")), 0o700);
    assert_eq!(
        fs::read_dir(f.dir.path().join("f")).unwrap().count(),
        1,
        "no temporary files left"
    );
}

#[test]
fn inheritance() {
    let f = Fixture::new();
    let top = f.add(ItemKind::Folder, "top", None);
    let sub = f.add(ItemKind::Folder, "sub", Some(&top));
    let a = f.add(ItemKind::Rdp, "a", Some(&sub));
    f.set(&top, Field::Username, "admin").unwrap();
    f.set(&top, Field::Domain, "CORP").unwrap();
    f.set(&sub, Field::Username, "deploy").unwrap();
    let r = |field| f.store.resolve(a.clone(), field);
    assert_eq!(
        r(Field::Username),
        Resolved {
            value: "deploy".into(),
            source_id: Some(sub)
        }
    );
    assert_eq!(
        r(Field::Domain),
        Resolved {
            value: "CORP".into(),
            source_id: Some(top)
        }
    );
    assert_eq!(
        r(Field::Password),
        Resolved {
            value: "ask".into(),
            source_id: None
        }
    );
    f.set(&a, Field::Username, "").unwrap();
    assert_eq!(
        r(Field::Username).source_id,
        Some(a.clone()),
        "an empty own value still overrides"
    );
}

#[test]
fn search_keeps_folders() {
    let f = Fixture::new();
    let top = f.add(ItemKind::Folder, "top", None);
    let a = f.add(ItemKind::Rdp, "Alpha", Some(&top));
    f.add(ItemKind::Ssh, "beta", Some(&top));
    let mut hits = f.store.visible_ids(" ALPHA ".into(), false);
    let mut want = vec![top, a];
    hits.sort();
    want.sort();
    assert_eq!(hits, want);
    assert!(f.store.visible_ids("".into(), true).is_empty());
    assert_eq!(f.store.visible_ids("".into(), false).len(), 3);
}

#[test]
fn moving() {
    let f = Fixture::new();
    let top = f.add(ItemKind::Folder, "top", None);
    let sub = f.add(ItemKind::Folder, "sub", Some(&top));
    let a = f.add(ItemKind::Rdp, "a", None);
    let b = f.add(ItemKind::Rdp, "b", None);
    f.store.move_item(b.clone(), None, Some(a.clone())).unwrap();
    let order: Vec<_> = f
        .store
        .items()
        .into_iter()
        .filter(|i| i.parent.is_none())
        .map(|i| i.name)
        .collect();
    assert_eq!(order, ["top", "b", "a"]);
    f.store
        .move_item(a.clone(), Some(sub.clone()), None)
        .unwrap();
    assert_eq!(f.get(&a).parent, Some(sub.clone()));

    let before = f.store.items();
    assert!(
        f.store.move_item(top.clone(), Some(sub), None).is_err(),
        "folder into its own child"
    );
    assert!(
        f.store.move_item(top.clone(), Some(top), None).is_err(),
        "folder into itself"
    );
    assert!(
        f.store.move_item(b.clone(), Some(a), None).is_err(),
        "into a connection"
    );
    assert!(f.store.move_item(b, Some("missing".into()), None).is_err());
    assert_eq!(f.store.items(), before);
    assert_eq!(f.reopen().unwrap().items(), before);
}

#[test]
fn delete_returns_whole_subtree() {
    let f = Fixture::new();
    let top = f.add(ItemKind::Folder, "top", None);
    let a = f.add(ItemKind::Rdp, "a", Some(&top));
    let keep = f.add(ItemKind::Rdp, "keep", None);
    assert_eq!(f.store.delete(top.clone()).unwrap(), [top.clone(), a]);
    assert_eq!(f.store.items().len(), 1);
    assert_eq!(f.store.items()[0].id, keep);
    assert!(matches!(f.store.delete(top), Err(CoreError::NotFound)));
}

#[test]
fn a_copy_does_not_claim_a_saved_password() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    let copy = f.store.duplicate(a).unwrap();
    assert_eq!(f.store.resolve(copy, Field::Password).value, "ask");
}

#[test]
fn a_real_password_cannot_be_stored() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    assert!(f.set(&a, Field::Password, "FakePassw0rd!").is_err());
    assert!(
        !fs::read_to_string(f.path())
            .unwrap()
            .contains("FakePassw0rd!")
    );
}

#[test]
fn bad_edits_are_refused_and_change_nothing() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    let before = f.store.items();
    type Change = fn(&mut Item);
    let bad: [(&str, Change); 9] = [
        ("empty name", |i| i.name = "  ".into()),
        ("control char", |i| i.name = "a\nb".into()),
        ("option as host", |i| i.host = "-oProxyCommand=id".into()),
        ("shell in host", |i| i.host = "a;id".into()),
        ("no host", |i| i.host = "".into()),
        ("port 0", |i| i.port = 0),
        ("option as user", |i| {
            drop(i.own.insert(Field::Username, "-l".into()))
        }),
        ("resolution", |i| {
            drop(i.own.insert(Field::Resolution, "99999x1".into()))
        }),
        ("becomes folder", |i| i.kind = ItemKind::Folder),
    ];
    for (what, change) in bad {
        let mut i = f.get(&a);
        change(&mut i);
        assert!(f.store.update(i).is_err(), "{what}");
    }
    assert_eq!(f.store.items(), before);
    assert_eq!(f.reopen().unwrap().items(), before);
}

#[test]
fn failed_save_keeps_the_old_state() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    let dir = f.dir.path().join("f");
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o500)).unwrap();
    let result = f.store.add(item(ItemKind::Rdp, "b", None));
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(matches!(result, Err(CoreError::Io { .. })));
    assert_eq!(f.store.items().len(), 1);
    assert_eq!(f.reopen().unwrap().items().len(), 1);
}

#[test]
fn damaged_files_are_refused_and_left_alone() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    let good = fs::read_to_string(f.path()).unwrap();
    let cases = [
        ("empty", String::new()),
        ("cut off", good[..good.len() / 2].into()),
        ("not json", "<xml/>".into()),
        (
            "extra field",
            good.replacen("\"favorite\"", "\"ignore_cert\": true, \"favorite\"", 1),
        ),
        (
            "bad host",
            good.replace("a.corp.example", "-oProxyCommand=id"),
        ),
        (
            "missing folder",
            good.replace("\"parent\": null", "\"parent\": \"nope\""),
        ),
        ("bad tls", good.replace("\"1.2\"", "\"0.9\"")),
    ];
    for (what, text) in cases {
        assert_ne!(text, good, "{what}: test did not change the file");
        fs::write(f.path(), &text).unwrap();
        assert!(
            matches!(f.reopen(), Err(CoreError::Damaged { .. })),
            "{what}"
        );
        assert_eq!(
            fs::read_to_string(f.path()).unwrap(),
            text,
            "{what}: file was changed"
        );
    }
    fs::write(f.path(), [0xff, 0xfe, 0x00]).unwrap();
    assert!(matches!(f.reopen(), Err(CoreError::Damaged { .. })));
    fs::write(f.path(), r#"{"format": 2, "items": [], "new": 1}"#).unwrap();
    assert!(matches!(f.reopen(), Err(CoreError::TooNew)));
}

#[test]
fn loops_and_duplicate_ids_in_a_file_are_refused() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Folder, "aaa", None);
    let b = f.add(ItemKind::Folder, "bbb", Some(&a));
    let good = fs::read_to_string(f.path()).unwrap();
    fs::write(
        f.path(),
        good.replacen("\"parent\": null", &format!("\"parent\": \"{b}\""), 1),
    )
    .unwrap();
    assert!(matches!(f.reopen(), Err(CoreError::Damaged { .. })));
    fs::write(
        f.path(),
        good.replace(&format!("\"id\": \"{b}\""), &format!("\"id\": \"{a}\"")),
    )
    .unwrap();
    assert!(matches!(f.reopen(), Err(CoreError::Damaged { .. })));
}

#[test]
fn set_aside_keeps_the_damaged_file() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    fs::write(f.path(), "broken").unwrap();
    let moved = set_aside(f.path().to_string_lossy().into()).unwrap();
    assert_eq!(fs::read_to_string(moved).unwrap(), "broken");
    assert!(f.reopen().unwrap().items().is_empty());
}

#[test]
fn quick_connect() {
    let ok = |s: &str| parse_quick_connect(s.into());
    for host in [
        "web-01.corp.example",
        "192.0.2.7",
        "2001:db8::1",
        "::1",
        " host ",
    ] {
        assert!(ok(host).is_some(), "{host}");
    }
    let t = ok("CORP\\ops@dc01.example").unwrap();
    assert_eq!(
        (t.user.as_deref(), t.host.as_str()),
        (Some("CORP\\ops"), "dc01.example")
    );
    for bad in [
        "",
        "-oProxyCommand=id",
        "a@-oProxyCommand=id",
        "-x@host",
        "@host",
        "host;id",
        "host name",
        "$(id)",
        "a/b",
        "höst",
        "::",
        "...",
    ] {
        assert!(ok(bad).is_none(), "{bad}");
    }
}
