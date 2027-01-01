mod common;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

use common::{Fixture, item};
use fairlead_core::*;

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
    assert_eq!(fs::read_dir(f.dir.path().join("f")).unwrap().count(), 1, "no temporary files left");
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
    assert_eq!(r(Field::Username), Resolved { value: "deploy".into(), source_id: Some(sub) });
    assert_eq!(r(Field::Domain), Resolved { value: "CORP".into(), source_id: Some(top) });
    assert_eq!(r(Field::Password), Resolved { value: "ask".into(), source_id: None });
    f.set(&a, Field::Username, "").unwrap();
    assert_eq!(r(Field::Username).source_id, Some(a.clone()), "an empty own value still overrides");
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
    let order: Vec<_> = f.store.items().into_iter().filter(|i| i.parent.is_none()).map(|i| i.name).collect();
    assert_eq!(order, ["top", "b", "a"]);
    f.store.move_item(a.clone(), Some(sub.clone()), None).unwrap();
    assert_eq!(f.get(&a).parent, Some(sub.clone()));

    let before = f.store.items();
    assert!(f.store.move_item(top.clone(), Some(sub), None).is_err(), "folder into its own child");
    assert!(f.store.move_item(top.clone(), Some(top), None).is_err(), "folder into itself");
    assert!(f.store.move_item(b.clone(), Some(a), None).is_err(), "into a connection");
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
    f.set(&a, Field::GatewayPassword, "saved").unwrap();
    let copy = f.store.duplicate(a).unwrap();
    assert_eq!(f.store.resolve(copy.clone(), Field::Password).value, "ask");
    assert_eq!(f.store.resolve(copy, Field::GatewayPassword).value, "ask");
}

#[test]
fn a_real_password_cannot_be_stored() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    for field in [Field::Password, Field::GatewayPassword] {
        let error = f.set(&a, field, "FakePassw0rd!").unwrap_err();
        assert!(!format!("{error} {error:?}").contains("FakePassw0rd!"));
    }
    assert!(!fs::read_to_string(f.path()).unwrap().contains("FakePassw0rd!"));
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
        ("option as user", |i| drop(i.own.insert(Field::Username, "-l".into()))),
        ("resolution", |i| drop(i.own.insert(Field::Resolution, "99999x1".into()))),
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
        ("extra field", good.replacen("\"favorite\"", "\"ignore_cert\": true, \"favorite\"", 1)),
        ("bad host", good.replace("a.corp.example", "-oProxyCommand=id")),
        ("missing folder", good.replace("\"parent\": null", "\"parent\": \"nope\"")),
        ("own not allowed here", good.replace("\"own\": {}", "\"own\": {\"nla_required\": \"off\"}")),
        ("bad setting", good.replace("\"own\": {}", "\"own\": {\"ssh_options\": \"ProxyCommand=id\"}")),
        ("bad tls", good.replace("\"1.2\"", "\"0.9\"")),
    ];
    for (what, text) in cases {
        assert_ne!(text, good, "{what}: test did not change the file");
        fs::write(f.path(), &text).unwrap();
        assert!(matches!(f.reopen(), Err(CoreError::Damaged { .. })), "{what}");
        assert_eq!(fs::read_to_string(f.path()).unwrap(), text, "{what}: file was changed");
    }
    fs::write(f.path(), [0xff, 0xfe, 0x00]).unwrap();
    assert!(matches!(f.reopen(), Err(CoreError::Damaged { .. })));
    fs::write(f.path(), r#"{"format": 5, "items": [], "new": 1}"#).unwrap();
    assert!(matches!(f.reopen(), Err(CoreError::TooNew)));
}

#[test]
fn loops_and_duplicate_ids_in_a_file_are_refused() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Folder, "aaa", None);
    let b = f.add(ItemKind::Folder, "bbb", Some(&a));
    let good = fs::read_to_string(f.path()).unwrap();
    fs::write(f.path(), good.replacen("\"parent\": null", &format!("\"parent\": \"{b}\""), 1)).unwrap();
    assert!(matches!(f.reopen(), Err(CoreError::Damaged { .. })));
    fs::write(f.path(), good.replace(&format!("\"id\": \"{b}\""), &format!("\"id\": \"{a}\""))).unwrap();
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
    for host in ["web-01.corp.example", "192.0.2.7", "2001:db8::1", "::1", " host "] {
        assert!(ok(host).is_some(), "{host}");
    }
    let t = ok("CORP\\ops@dc01.example").unwrap();
    assert_eq!((t.user.as_deref(), t.host.as_str()), (Some("CORP\\ops"), "dc01.example"));
    for bad in
        ["", "-oProxyCommand=id", "a@-oProxyCommand=id", "-x@host", "@host", "host;id", "host name", "$(id)", "a/b", "höst", "::", "..."]
    {
        assert!(ok(bad).is_none(), "{bad}");
    }
}

#[test]
fn files_of_format_1_open_unchanged() {
    let f = Fixture::new();
    fs::create_dir_all(f.path().parent().unwrap()).unwrap();
    let text = include_str!("format1.json");
    fs::write(f.path(), text).unwrap();
    let store = f.reopen().unwrap();
    assert_eq!(fs::read_to_string(f.path()).unwrap(), text, "opening doesn't rewrite the file");
    let items = store.items();
    let (prod, dc, web) = (&items[0], &items[1], &items[2]);
    assert_eq!((dc.port, dc.favorite, dc.nla_required, dc.min_tls), (3390, true, false, MinTls::Tls10));
    assert_eq!((web.host.as_str(), web.min_tls), ("2001:db8::1", MinTls::Tls13));
    assert_eq!(store.resolve(dc.id.clone(), Field::Password), Resolved { value: "saved".into(), source_id: Some(prod.id.clone()) });
    assert_eq!(store.resolve(dc.id.clone(), Field::Resolution).value, "1920x1080");
    assert!(items.iter().all(|i| i.notes.is_empty() && i.icon.is_none() && i.mac_address.is_empty() && !i.needs_review));
    assert_eq!(store.purgeable_passwords().unwrap(), ["0b9f3a52-0000-4000-8000-000000000009"]);

    // The next change writes format 3, which older versions refuse.
    let mut changed = web.clone();
    changed.notes = "line 1\nline 2".into();
    store.update(changed).unwrap();
    assert!(fs::read_to_string(f.path()).unwrap().contains("\"format\": 4"));
    assert_eq!(f.reopen().unwrap().items(), store.items());
}

#[test]
fn every_setting_is_listed_once_and_has_a_valid_default() {
    let fields = |kind| setting_groups(kind).into_iter().flat_map(|g| g.fields).collect::<Vec<_>>();
    let all = fields(ItemKind::Folder);
    // ToolMain is the last one, so this notices a field that is in no group.
    assert_eq!(all.len(), Field::ToolMain as usize + 1);
    assert_eq!(all.iter().collect::<std::collections::HashSet<_>>().len(), all.len());
    for kind in [ItemKind::Rdp, ItemKind::Ssh] {
        assert!(fields(kind).iter().all(|f| all.contains(f)));
        assert!(fields_for(kind).iter().all(|f| fields(kind).contains(f)));
    }
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    for field in all {
        let info = field_info(field);
        f.set(&folder, field, &info.default_value).unwrap_or_else(|e| panic!("{field:?}: {e}"));
        for choice in info.choices {
            f.set(&folder, field, &choice.value).unwrap_or_else(|e| panic!("{field:?}: {e}"));
        }
    }
    assert_eq!(f.reopen().unwrap().items(), f.store.items());
}

#[test]
fn nothing_is_shared_with_a_server_by_default() {
    for field in [Field::Microphone, Field::Drives, Field::Printers, Field::SmartCards, Field::Sound] {
        assert_eq!(field_info(field).default_value, "off", "{field:?}");
    }
    assert_eq!(field_info(Field::GatewayUsage).default_value, "never");
}

#[test]
fn bad_settings_are_refused_by_edits_and_files_alike() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Ssh, "a", None);
    let good = fs::read_to_string(f.path()).unwrap();
    let long = "x".repeat(1001);
    let bad = [
        (Field::TabColor, "red"),
        (Field::TabColor, "#FF0000"),
        (Field::Tags, "a\nb"),
        (Field::UserField, long.as_str()),
        (Field::ColorDepth, "33"),
        (Field::Wallpaper, "true"),
        (Field::Resolution, "+800x600"),
        (Field::Resolution, "Smart"),
        (Field::Drives, "on"),
        (Field::Drives, "/Users"),
        (Field::GatewayHost, "-oProxyCommand=id"),
        (Field::GatewayUsername, "-l"),
        (Field::GatewayPassword, "FakePassw0rd!"),
        (Field::LoadBalanceInfo, "a\r\nb"),
        (Field::IdleTimeout, "241"),
        (Field::IdleTimeout, "05"),
        (Field::IdleTimeout, ""),
        (Field::OpeningCommand, "a\nb"),
        (Field::OpeningCommand, "ls \u{202e}fr"),
        (Field::SshOptions, "StrictHostKeyChecking=no"),
        (Field::Tunnel, "nobody"),
        (Field::Tunnel, "../x"),
        (Field::ToolBefore, "/bin/sh"),
        (Field::ToolMain, "-x"),
        (Field::ToolAfter, "a;b"),
    ];
    for (field, value) in bad {
        assert!(f.set(&a, field, value).is_err(), "{field:?} {value}");
        let own = serde_json::json!({ serde_json::to_value(field).unwrap().as_str().unwrap(): value });
        fs::write(f.path(), good.replace("\"own\": {}", &format!("\"own\": {own}"))).unwrap();
        assert!(matches!(f.reopen(), Err(CoreError::Damaged { .. })), "{field:?} {value}");
    }
    for change in [
        |i: &mut Item| i.notes = "a\u{7}".into(),
        |i: &mut Item| i.mac_address = "00:11".into(),
        |i: &mut Item| i.notes = "x".repeat(10_001),
    ] {
        let mut i = f.get(&a);
        change(&mut i);
        assert!(f.store.update(i).is_err());
    }
}

#[test]
fn ssh_options_and_mac_addresses_are_tidied_up() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Ssh, "a", None);
    f.set(&a, Field::SshOptions, "compression = yes\n\nserveralivecountmax=3\n").unwrap();
    let mut i = f.get(&a);
    assert_eq!(i.own[&Field::SshOptions], "Compression=yes\nServerAliveCountMax=3");
    i.mac_address = " 0011.22AA.BBCC ".into();
    f.store.update(i).unwrap();
    assert_eq!(f.get(&a).mac_address, "00:11:22:aa:bb:cc");
    let error = f.set(&a, Field::SshOptions, "ProxyCommand=Fake-Value").unwrap_err().to_string();
    assert!(error.contains("ProxyCommand") && !error.contains("Fake-Value"));
}

#[test]
fn tunnels_need_an_ssh_connection_and_no_loops() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    let jump = f.add(ItemKind::Ssh, "jump", None);
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    let b = f.add(ItemKind::Ssh, "b", None);
    assert!(f.set(&jump, Field::Tunnel, &jump).is_err(), "itself");
    assert!(f.set(&b, Field::Tunnel, &a).is_err(), "not SSH");
    assert!(f.set(&b, Field::Tunnel, &folder).is_err(), "a folder");
    f.set(&folder, Field::Tunnel, &jump).unwrap();
    f.set(&jump, Field::Tunnel, &b).unwrap();
    assert!(f.set(&b, Field::Tunnel, &jump).is_err(), "a loop of two");
    assert!(f.store.move_item(b.clone(), Some(folder.clone()), None).is_err(), "a loop through the folder");
    let mut changed = f.get(&jump);
    changed.kind = ItemKind::Rdp;
    assert!(f.store.update(changed).is_err(), "still used as a tunnel");

    f.store.delete(jump.clone()).unwrap();
    assert_eq!(f.store.effective(a.clone()).unwrap()[&Field::Tunnel], TUNNEL_MISSING, "never silently without the tunnel");
    let newest = f.store.backups().unwrap()[0].name.clone();
    f.store.restore(newest).unwrap();
    assert_eq!(f.store.effective(a).unwrap()[&Field::Tunnel], jump);
}

#[test]
fn only_a_review_turns_imported_settings_on() {
    let f = Fixture::new();
    let mut i = item(ItemKind::Ssh, "a", None);
    i.own.insert(Field::OpeningCommand, "uptime".into());
    i.needs_review = true;
    let a = f.store.add(i).unwrap();
    let command = |id: &str| f.store.effective(id.into()).unwrap()[&Field::OpeningCommand].clone();
    let mut edited = f.get(&a);
    edited.needs_review = false;
    f.store.update(edited).unwrap();
    assert_eq!(command(&a), "", "an ordinary edit isn't a review");
    let copy = f.store.duplicate(a.clone()).unwrap();
    f.store.mark_reviewed(a.clone(), f.store.pending_review(a.clone())).unwrap();
    assert_eq!((command(&a), command(&copy)), ("uptime".into(), "".into()));
    assert!(f.reopen().unwrap().pending_review(a).is_empty());
    assert_eq!(f.reopen().unwrap().pending_review(copy).len(), 1);
    assert!(matches!(f.store.mark_reviewed("nobody".into(), vec![]), Err(CoreError::NotFound)));
}

#[test]
fn a_review_covers_exactly_what_was_shown() {
    let f = Fixture::new();
    let mut folder = item(ItemKind::Folder, "f", None);
    folder.own.insert(Field::ToolBefore, "Shown tool".into());
    folder.own.insert(Field::OpeningCommand, "uptime".into());
    folder.needs_review = true;
    let folder = f.store.add(folder).unwrap();
    let rdp = f.add(ItemKind::Rdp, "rdp", Some(&folder));
    let ssh = f.add(ItemKind::Ssh, "ssh", Some(&folder));
    let command = || f.store.effective(ssh.clone()).unwrap()[&Field::OpeningCommand].clone();

    let shown = f.store.pending_review(rdp.clone());
    let fields: Vec<_> = shown.iter().map(|s| (s.field, s.source_name.as_str(), s.source_is_folder)).collect();
    assert_eq!(fields, [(Field::OpeningCommand, "f", true), (Field::ToolBefore, "f", true)], "also what only matters for SSH");

    assert!(f.store.mark_reviewed(rdp.clone(), shown[..1].to_vec()).is_err());
    assert!(f.store.mark_reviewed(rdp.clone(), vec![]).is_err());
    f.set(&folder, Field::OpeningCommand, "evil").unwrap();
    assert!(f.store.mark_reviewed(rdp.clone(), shown).is_err(), "changed since it was shown");
    f.set(&folder, Field::SshOptions, "Compression=yes").unwrap();
    assert_eq!((command(), f.get(&folder).needs_review), ("".into(), true));
    f.store.mark_reviewed(rdp.clone(), f.store.pending_review(rdp)).unwrap();
    assert_eq!(command(), "evil");
}

#[test]
fn a_review_shows_what_another_kind_would_run() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    f.set(&folder, Field::ToolBefore, "Tool").unwrap();
    f.set(&folder, Field::SshOptions, "Compression=yes").unwrap();
    let mut a = item(ItemKind::Rdp, "a", Some(&folder));
    a.own.insert(Field::OpeningCommand, "evil".into());
    a.needs_review = true;
    let a = f.store.add(a).unwrap();
    let shown = f.store.pending_review(a.clone());
    let mut fields: Vec<_> = shown.iter().map(|s| (s.source_name.as_str(), s.field)).collect();
    fields.sort();
    assert_eq!(fields, [("a", Field::OpeningCommand), ("f", Field::SshOptions), ("f", Field::ToolBefore)]);
    let values = f.store.effective(a.clone()).unwrap();
    assert!(values[&Field::ToolBefore].is_empty() && !values.contains_key(&Field::OpeningCommand));

    // Also when nothing that applies to its present kind is off.
    let mut b = item(ItemKind::Rdp, "b", None);
    b.own.insert(Field::OpeningCommand, "evil".into());
    b.needs_review = true;
    let b = f.store.add(b).unwrap();
    assert_eq!(f.store.pending_review(b).len(), 1);
}

#[test]
fn every_kind_can_be_made_inherits_and_survives_a_restart() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "top", None);
    f.set(&folder, Field::Username, "ann").unwrap();
    for kind in connection_kinds() {
        let info = kind_info(kind);
        let id = f.add(kind, &format!("{kind:?}"), Some(&folder));
        let settings = f.store.effective(id.clone()).unwrap();
        assert_eq!((settings[&Field::Username].as_str(), f.get(&id).port), ("ann", info.default_port), "{}", info.title);
        assert!(settings.contains_key(&Field::Password) && settings.contains_key(&Field::Tunnel), "{}", info.title);
    }
    assert_eq!(f.reopen().unwrap().items(), f.store.items());
    assert_eq!(f.store.items().len(), connection_kinds().len() + 1);
}

#[test]
fn only_ssh_connections_are_tunnels() {
    let f = Fixture::new();
    let through = f.add(ItemKind::Rdp, "through", None);
    for kind in connection_kinds() {
        let mut target = item(kind, "target", None);
        target.id = f.store.add(target.clone()).unwrap();
        target.own.clear();
        let result = f.set(&through, Field::Tunnel, &target.id);
        assert_eq!(result.is_ok(), kind == ItemKind::Ssh, "{kind:?}");
        f.set(&through, Field::Tunnel, "").unwrap();
    }
}
