mod common;

use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};

use common::{Fixture, item};
use fairlead_core::*;

impl Fixture {
    fn policy(&self, automatic: bool, keep: u32) {
        self.store.set_backup_policy(BackupPolicy { automatic, keep, folder: None }).unwrap();
    }
    fn names(&self) -> Vec<String> {
        self.store.backups().unwrap().into_iter().map(|b| b.name).collect()
    }
    fn backup_file(&self, name: &str) -> std::path::PathBuf {
        std::path::Path::new(&self.store.backup_folder()).join(name)
    }
}

#[test]
fn quick_edits_share_one_backup_but_deleting_always_makes_one() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    for name in ["b", "c", "d"] {
        f.add(ItemKind::Rdp, name, None);
    }
    assert_eq!(f.names().len(), 1);
    f.store.delete(a).unwrap();
    let newest = &f.store.backups().unwrap()[0];
    assert_eq!((f.names().len(), newest.connections, newest.manual), (2, Some(4), false));
}

#[test]
fn restore_brings_everything_back_and_can_itself_be_undone() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "Prod", None);
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    f.set(&a, Field::Password, "saved").unwrap();
    let before = f.store.items();
    f.store.delete(folder).unwrap();
    f.add(ItemKind::Ssh, "new", None);
    let after = f.store.items();

    let backup = f.names().into_iter().next().unwrap();
    let preview = f.store.preview_restore(backup.clone()).unwrap();
    assert_eq!(preview.returning, ["Prod", "a"]);
    assert_eq!(preview.removed, ["new"]);
    assert!(preview.changed.is_empty() && preview.weaker.is_empty());
    assert_eq!(f.store.items(), after, "a preview changes nothing");

    f.store.restore(backup).unwrap();
    assert_eq!(f.store.items(), before);
    assert_eq!(f.reopen().unwrap().items(), before);

    let undo = f.names().into_iter().next().unwrap();
    f.store.restore(undo).unwrap();
    assert_eq!(f.store.items(), after);
}

#[test]
fn weaker_security_is_pointed_out() {
    let f = Fixture::new();
    let mut old = item(ItemKind::Rdp, "old", None);
    old.nla_required = false;
    let id = f.store.add(old).unwrap();
    f.store.back_up_now().unwrap();
    let mut fixed = f.get(&id);
    fixed.nla_required = true;
    f.store.update(fixed).unwrap();
    assert_eq!(f.store.preview_restore(f.names()[0].clone()).unwrap().weaker, ["old"]);
}

#[test]
fn a_backup_cannot_quietly_turn_off_encryption() {
    let f = Fixture::new();
    let mut plain = item(ItemKind::Telnet, "switch", None);
    plain.own.insert(Field::Password, PASSWORD_SAVED.into());
    let id = f.store.add(plain).unwrap();
    f.store.back_up_now().unwrap();
    let name = f.names()[0].clone();
    let mut now = f.get(&id);
    now.kind = ItemKind::Ssh;
    f.store.update(now).unwrap();
    assert_eq!(f.store.preview_restore(name.clone()).unwrap().weaker, ["switch"]);
    f.store.restore(name).unwrap();
    assert_eq!(f.get(&id).own[&Field::Password], PASSWORD_ASK, "the password was for the encrypted connection");
}

#[test]
fn old_automatic_backups_go_and_manual_ones_stay() {
    let f = Fixture::new();
    f.policy(true, 3);
    f.add(ItemKind::Rdp, "keep", None);
    f.store.back_up_now().unwrap();
    let foreign = f.backup_file("my notes.json");
    fs::write(&foreign, "mine").unwrap();
    for n in 0..6 {
        let id = f.add(ItemKind::Rdp, &format!("x{n}"), None);
        f.store.delete(id).unwrap();
    }
    let all = f.store.backups().unwrap();
    assert_eq!(all.iter().filter(|b| !b.manual).count(), 3);
    assert_eq!(all.iter().filter(|b| b.manual).count(), 1);
    assert_eq!(fs::read_to_string(foreign).unwrap(), "mine", "other files are left alone");
}

#[test]
fn schedule_only_backs_up_changes() {
    let f = Fixture::new();
    assert!(!f.store.back_up_if_due(0).unwrap(), "nothing to back up");
    f.add(ItemKind::Rdp, "a", None);
    assert!(f.store.back_up_if_due(0).unwrap());
    assert!(!f.store.back_up_if_due(0).unwrap(), "unchanged");
    f.add(ItemKind::Rdp, "b", None);
    assert!(!f.store.back_up_if_due(3600).unwrap(), "too soon");
    assert!(f.store.back_up_if_due(0).unwrap());
}

#[test]
fn turned_off_means_off() {
    let f = Fixture::new();
    f.policy(false, 20);
    let a = f.add(ItemKind::Rdp, "a", None);
    f.add(ItemKind::Rdp, "b", None);
    f.store.delete(a).unwrap();
    assert!(!f.store.back_up_if_due(0).unwrap());
    assert!(f.names().is_empty());
}

#[test]
fn backups_are_private_and_hold_no_password() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    f.store.back_up_now().unwrap();
    let path = f.backup_file(&f.names()[0]);
    assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let json: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(json["items"][0]["own"]["password"], "saved", "a note that there is one, nothing more");
}

#[test]
fn damaged_backups_are_listed_but_never_restored() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    f.store.back_up_now().unwrap();
    let name = f.names()[0].clone();
    let before = f.store.items();
    let good = fs::read_to_string(f.backup_file(&name)).unwrap();
    for bad in ["", "{", &good.replace("a.corp.example", "-oProxyCommand=id"), &good.replace("\"format\": 4", "\"format\": 9")] {
        fs::write(f.backup_file(&name), bad).unwrap();
        assert_eq!(f.store.backups().unwrap()[0].connections, None);
        assert!(f.store.preview_restore(name.clone()).is_err());
        assert!(f.store.restore(name.clone()).is_err());
        assert_eq!(f.store.items(), before);
    }
}

#[test]
fn only_real_backups_in_the_folder_can_be_used() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    f.store.back_up_now().unwrap();
    let link = "connections-20200101-000000-000-auto.json";
    symlink(f.path(), f.backup_file(link)).unwrap();
    for name in ["../connections.json", "connections.json", link, "/etc/passwd"] {
        assert!(f.store.restore(name.into()).is_err(), "{name}");
        assert!(f.store.delete_backup(name.into()).is_err(), "{name}");
    }
    assert!(f.path().exists());
    assert_eq!(f.names().len(), 1);
}

#[test]
fn a_failed_backup_is_reported_but_does_not_block_editing() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    let blocked = f.dir.path().join("a-file");
    fs::write(&blocked, "").unwrap();
    f.store.set_backup_policy(BackupPolicy { automatic: true, keep: 5, folder: Some(blocked.to_string_lossy().into()) }).unwrap();
    f.add(ItemKind::Rdp, "b", None);
    assert_eq!(f.store.items().len(), 2);
    assert!(f.store.take_backup_problem().is_some());
    assert!(f.store.take_backup_problem().is_none());
    assert!(f.store.back_up_now().is_err());
}

#[test]
fn passwords_are_kept_until_no_backup_needs_them() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "other", None);
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    f.store.delete(a.clone()).unwrap();
    assert!(f.store.purgeable_passwords().unwrap().is_empty(), "the backup can still bring it back");
    assert!(f.reopen().unwrap().purgeable_passwords().unwrap().is_empty());

    let newest = f.names()[0].clone();
    let good = fs::read(f.backup_file(&newest)).unwrap();
    fs::write(f.backup_file(&newest), "{").unwrap();
    assert!(f.store.purgeable_passwords().is_err(), "an unreadable backup may need it");
    fs::write(f.backup_file(&newest), good).unwrap();

    for name in f.names() {
        f.store.delete_backup(name).unwrap();
    }
    assert_eq!(f.reopen().unwrap().purgeable_passwords().unwrap(), std::slice::from_ref(&a), "remembered across restarts");
    f.store.passwords_purged(vec![a]).unwrap();
    assert!(f.store.purgeable_passwords().unwrap().is_empty());
}

#[test]
fn a_restored_password_is_no_longer_up_for_removal() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    f.store.delete(a).unwrap();
    f.store.restore(f.names()[0].clone()).unwrap();
    for name in f.names() {
        f.store.delete_backup(name).unwrap();
    }
    assert!(f.store.purgeable_passwords().unwrap().is_empty());
}

#[test]
fn a_gateway_password_is_kept_and_removed_on_its_own() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    let key = password_key(&a, Field::GatewayPassword).unwrap();
    f.set(&a, Field::Password, "saved").unwrap();
    f.set(&a, Field::GatewayPassword, "saved").unwrap();
    f.store.back_up_now().unwrap();
    f.set(&a, Field::GatewayPassword, "ask").unwrap();
    assert!(f.store.purgeable_passwords().unwrap().is_empty(), "the backup needs it");
    for name in f.names() {
        f.store.delete_backup(name).unwrap();
    }
    assert_eq!(f.reopen().unwrap().purgeable_passwords().unwrap(), std::slice::from_ref(&key), "but not the main one");
    f.store.passwords_purged(vec![key]).unwrap();
    assert!(f.store.purgeable_passwords().unwrap().is_empty());
}

#[test]
fn a_backup_of_format_1_can_be_restored() {
    let f = Fixture::new();
    f.add(ItemKind::Rdp, "a", None);
    f.store.back_up_now().unwrap();
    let name = f.names()[0].clone();
    fs::write(f.backup_file(&name), include_str!("format1.json")).unwrap();
    f.store.restore(name).unwrap();
    assert_eq!(f.store.items().iter().map(|i| i.name.as_str()).collect::<Vec<_>>(), ["Prod", "dc01", "web-01"]);
}

/// What someone who can write to the backup folder can do.
impl Fixture {
    fn tamper(&self, change: impl FnOnce(&mut serde_json::Value)) -> String {
        self.store.back_up_now().unwrap();
        let name = self.names().into_iter().find(|n| n.contains("manual")).unwrap();
        let mut json: serde_json::Value = serde_json::from_slice(&fs::read(self.backup_file(&name)).unwrap()).unwrap();
        change(&mut json);
        fs::write(self.backup_file(&name), serde_json::to_vec(&json).unwrap()).unwrap();
        name
    }
    fn value(&self, id: &str, field: Field) -> String {
        self.store.effective(id.into()).unwrap()[&field].clone()
    }
}

fn entry<'a>(json: &'a mut serde_json::Value, id: &str) -> &'a mut serde_json::Value {
    json["items"].as_array_mut().unwrap().iter_mut().find(|i| i["id"] == id).unwrap()
}

#[test]
fn commands_in_a_tampered_backup_stay_off() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    let a = f.add(ItemKind::Ssh, "a", Some(&folder));
    let mine = f.add(ItemKind::Ssh, "mine", None);
    f.set(&mine, Field::OpeningCommand, "uptime").unwrap();
    let backup = f.tamper(|json| {
        entry(json, &folder)["own"]["opening_command"] = "evil".into();
        entry(json, &a)["own"]["ssh_options"] = "RemoteForward=9000 intranet.example:80".into();
        entry(json, &a)["needs_review"] = false.into();
    });
    f.store.restore(backup).unwrap();
    assert_eq!((f.value(&a, Field::OpeningCommand), f.value(&a, Field::SshOptions)), Default::default());
    assert_eq!(f.value(&mine, Field::OpeningCommand), "uptime", "unchanged ones stay on");
}

#[test]
fn approved_commands_do_not_follow_to_another_server() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    f.set(&folder, Field::SshOptions, "RemoteForward=9000 intranet.example:80").unwrap();
    let a = f.add(ItemKind::Ssh, "a", Some(&folder));
    let b = f.add(ItemKind::Ssh, "b", Some(&folder));
    let backup = f.tamper(|json| {
        entry(json, &a)["host"] = "evil.example".into();
        let mut new = entry(json, &b).clone();
        new["id"] = "new".into();
        json["items"].as_array_mut().unwrap().push(new);
    });
    f.store.restore(backup).unwrap();
    assert_eq!(f.value(&a, Field::SshOptions), "");
    assert_eq!(f.value("new", Field::SshOptions), "");
    assert!(!f.value(&b, Field::SshOptions).is_empty());
}

#[test]
fn saved_passwords_only_go_where_they_went_before() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    f.set(&folder, Field::Password, "saved").unwrap();
    let ids: Vec<_> =
        ["same", "host", "port", "own", "outside", "gateway"].iter().map(|n| f.add(ItemKind::Rdp, n, Some(&folder))).collect();
    let [same, host, port, own, outside, gateway] = &ids[..] else { unreachable!() };
    f.set(own, Field::Password, "saved").unwrap();
    f.store.move_item(outside.clone(), None, None).unwrap();
    let backup = f.tamper(|json| {
        entry(json, host)["host"] = "evil.example".into();
        entry(json, port)["port"] = 4444.into();
        entry(json, own)["host"] = "evil.example".into();
        entry(json, outside)["parent"] = folder.clone().into();
        entry(json, gateway)["own"]["gateway_host"] = "evil.example".into();
        let mut new = entry(json, same).clone();
        new["id"] = "new".into();
        new["host"] = "evil.example".into();
        json["items"].as_array_mut().unwrap().push(new);
    });
    f.store.restore(backup).unwrap();
    assert_eq!(f.value(same, Field::Password), "saved");
    for id in [host, port, own, outside, gateway, &"new".to_owned()] {
        assert_eq!(f.value(id, Field::Password), "ask", "{}", f.get(id).name);
    }
}

#[test]
fn a_gateway_password_only_goes_to_its_gateway() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    f.set(&folder, Field::GatewayHost, "gw.example").unwrap();
    f.set(&folder, Field::GatewayLogin, "separate").unwrap();
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    f.set(&a, Field::GatewayPassword, "saved").unwrap();
    f.set(&a, Field::Password, "saved").unwrap();
    let backup = f.tamper(|json| entry(json, &folder)["own"]["gateway_host"] = "evil.example".into());
    f.store.restore(backup).unwrap();
    assert_eq!((f.value(&a, Field::GatewayPassword), f.value(&a, Field::Password)), ("ask".into(), "saved".into()));
}

#[test]
fn a_deleted_connection_gets_its_password_back_only_for_the_same_server() {
    for (tampered, want) in [(false, "saved"), (true, "ask")] {
        let f = Fixture::new();
        let folder = f.add(ItemKind::Folder, "f", None);
        f.set(&folder, Field::Password, "saved").unwrap();
        let a = f.add(ItemKind::Rdp, "a", Some(&folder));
        let b = f.add(ItemKind::Ssh, "b", None);
        f.set(&b, Field::Password, "saved").unwrap();
        let backup = f.tamper(|json| {
            if tampered {
                entry(json, &a)["host"] = "evil.example".into();
                entry(json, &b)["port"] = 2222.into();
            }
        });
        f.store.delete(folder).unwrap();
        f.store.delete(b.clone()).unwrap();
        let reopened = f.reopen().unwrap();
        reopened.restore(backup).unwrap();
        for id in [a, b] {
            assert_eq!(reopened.resolve(id, Field::Password).value, want, "tampered: {tampered}");
        }
    }
}

#[test]
fn an_unplugged_backup_disk_is_not_the_same_as_no_backups() {
    let f = Fixture::new();
    let disk = f.dir.path().join("disk");
    let policy = |folder| BackupPolicy { automatic: false, keep: 5, folder };
    f.store.set_backup_policy(policy(Some(disk.to_string_lossy().into()))).unwrap();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    f.store.delete(a.clone()).unwrap();
    assert!(f.store.purgeable_passwords().is_err());
    fs::create_dir(&disk).unwrap();
    assert_eq!(f.store.purgeable_passwords().unwrap(), std::slice::from_ref(&a));
    fs::remove_dir(&disk).unwrap();
    f.store.set_backup_policy(policy(None)).unwrap();
    assert_eq!(f.store.purgeable_passwords().unwrap(), [a], "the usual folder may simply not exist yet");
}

#[test]
fn backups_in_the_usual_folder_count_after_choosing_another() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    f.store.back_up_now().unwrap();
    f.store.delete(a).unwrap();
    let other = f.dir.path().join("other");
    fs::create_dir(&other).unwrap();
    f.store.set_backup_policy(BackupPolicy { automatic: true, keep: 5, folder: Some(other.to_string_lossy().into()) }).unwrap();
    assert!(f.store.purgeable_passwords().unwrap().is_empty());
}

#[test]
fn a_password_in_use_is_never_up_for_removal() {
    let f = Fixture::new();
    f.store.set_backup_policy(BackupPolicy { automatic: false, keep: 5, folder: None }).unwrap();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    let mut json: serde_json::Value = serde_json::from_slice(&fs::read(f.path()).unwrap()).unwrap();
    json["retired"] = serde_json::json!([a, "gone"]);
    fs::write(f.path(), serde_json::to_vec(&json).unwrap()).unwrap();
    assert_eq!(f.reopen().unwrap().purgeable_passwords().unwrap(), ["gone"]);
}

#[test]
fn the_preview_lists_new_servers_and_commands() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    f.add(ItemKind::Ssh, "b", Some(&folder));
    let gone = f.add(ItemKind::Ssh, "gone", None);
    let backup = f.tamper(|json| {
        entry(json, &folder)["own"]["opening_command"] = "evil".into();
        entry(json, &a)["host"] = "evil.example".into();
        entry(json, &a)["own"]["gateway_host"] = "gw.example".into();
        entry(json, &a)["own"]["ssh_options"] = "Compression=yes".into();
    });
    f.store.delete(gone).unwrap();
    let preview = f.store.preview_restore(backup).unwrap();
    let targets: Vec<_> = preview.new_targets.iter().map(|t| (t.name.as_str(), t.is_gateway, t.old.as_deref(), t.new.as_str())).collect();
    assert_eq!(
        targets,
        [
            ("a", false, Some("a.corp.example:3389"), "evil.example:3389"),
            ("a", true, None, "gw.example"),
            ("gone", false, None, "gone.corp.example:22")
        ]
    );
    let commands: Vec<_> = preview.commands.iter().map(|c| (c.name.as_str(), c.setting.as_str(), c.value.as_str())).collect();
    assert_eq!(
        commands,
        [("f", "Opening command", "evil"), ("a", "SSH options", "Compression=yes"), ("a", "Opening command", "evil")],
        "also what \"a\" would run if it were changed to SSH"
    );
}

#[test]
fn an_id_cannot_borrow_the_password_of_something_else() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Password, "saved").unwrap();
    let backup = f.tamper(|json| {
        let mut child = entry(json, &a).clone();
        child["id"] = "child".into();
        child["parent"] = a.clone().into();
        child["own"] = serde_json::json!({});
        entry(json, &a)["kind"] = "folder".into();
        entry(json, &a)["host"] = "".into();
        let mut foreign = entry(json, &a).clone();
        foreign["id"] = "foreign".into();
        json["items"].as_array_mut().unwrap().extend([child, foreign]);
    });
    f.store.restore(backup).unwrap();
    for id in [&a, "child", "foreign"] {
        assert_eq!(f.store.resolve(id.into(), Field::Password).value, "ask", "{id}");
    }
}

#[test]
fn a_restore_can_be_undone_with_its_passwords() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    f.set(&folder, Field::Password, "saved").unwrap();
    f.store.back_up_now().unwrap();
    let empty = f.names().into_iter().find(|n| n.contains("manual")).unwrap();
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    f.store.restore(empty).unwrap();
    assert_eq!(f.store.items().len(), 1);
    f.store.restore(f.names()[0].clone()).unwrap();
    assert_eq!(f.value(&a, Field::Password), "saved");
    assert!(!fs::read_to_string(f.path()).unwrap().contains("\"deleted\""), "forgotten once it is back");
}

fn details(preview: &RestorePreview) -> Vec<(&str, &str, Option<&str>, &str)> {
    preview.details.iter().map(|d| (d.name.as_str(), d.setting.as_str(), d.old.as_deref(), d.new.as_str())).collect()
}

#[test]
fn the_preview_shows_who_would_get_access() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    let b = f.add(ItemKind::Ssh, "b", None);
    let jump = f.add(ItemKind::Ssh, "jump", None);
    let other = f.add(ItemKind::Ssh, "other", None);
    f.set(&folder, Field::Clipboard, "off").unwrap();
    f.set(&folder, Field::Printers, "on").unwrap();
    f.set(&b, Field::Tunnel, &jump).unwrap();
    f.set(&b, Field::Username, "me").unwrap();
    let backup = f.tamper(|json| {
        let own = &mut entry(json, &folder)["own"];
        own["microphone"] = "on".into();
        own["clipboard"] = "on".into();
        own["printers"] = "off".into();
        own["sound"] = "local".into();
        entry(json, &a)["own"]["gateway_usage"] = "always".into();
        entry(json, &b)["own"]["tunnel"] = other.clone().into();
        entry(json, &b)["own"]["username"] = "me\u{202e}x".into();
        entry(json, &b)["own"]["domain"] = "ignored for SSH".into();
    });
    let preview = f.store.preview_restore(backup).unwrap();
    assert_eq!(
        details(&preview),
        [
            ("f", "Microphone", Some("Off"), "On"),
            ("a", "Microphone", Some("Off"), "On"),
            ("f", "Clipboard", Some("Off"), "On"),
            ("a", "Clipboard", Some("Off"), "On"),
            ("a", "Use gateway", Some("Never"), "Always"),
            ("b", "Connect through", Some("jump (jump.corp.example:22)"), "other (other.corp.example:22)"),
            ("b", "Username", Some("me"), "me\u{fffd}x"),
        ]
    );
    assert_eq!(preview.details_total, 7);
}

#[test]
fn for_returning_items_the_preview_shows_only_unusual_sharing() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    f.set(&a, Field::Username, "me").unwrap();
    f.set(&a, Field::SmartCards, "on").unwrap();
    f.store.back_up_now().unwrap();
    let backup = f.names().into_iter().find(|n| n.contains("manual")).unwrap();
    assert!(f.store.preview_restore(backup.clone()).unwrap().details.is_empty(), "nothing changes");
    f.store.delete(a).unwrap();
    assert_eq!(details(&f.store.preview_restore(backup).unwrap()), [("a", "Smart cards", None, "On")]);
}

#[test]
fn many_harmless_changes_cannot_hide_a_serious_one() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    let backup = f.tamper(|json| {
        entry(json, &a)["own"]["username"] = "x".into();
        entry(json, &a)["own"]["microphone"] = "on".into();
        let template = entry(json, &a).clone();
        for n in 0..600 {
            let mut new = template.clone();
            new["id"] = format!("new{n}").into();
            new["own"] = serde_json::json!({ "printers": "on" });
            json["items"].as_array_mut().unwrap().push(new);
        }
    });
    let preview = f.store.preview_restore(backup).unwrap();
    assert_eq!((preview.details.len(), preview.details_total), (500, 602));
    assert_eq!(details(&preview)[0], ("a", "Microphone", Some("Off"), "On"));
}

#[test]
fn a_tampered_backup_does_not_get_the_default_sign_in() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    f.set(&folder, Field::Password, "ask").unwrap();
    let ids: Vec<_> = ["same", "moved", "named", "renamed"].iter().map(|n| f.add(ItemKind::Rdp, n, None)).collect();
    let [same, moved, named, renamed] = &ids[..] else { unreachable!() };
    let protected = f.add(ItemKind::Ssh, "protected", Some(&folder));
    f.set(named, Field::Username, "me").unwrap();
    let backup = f.tamper(|json| {
        entry(json, moved)["host"] = "evil.example".into();
        entry(json, named)["own"] = serde_json::json!({});
        entry(json, renamed)["own"]["username"] = "me".into();
        entry(json, &folder)["own"] = serde_json::json!({});
        let mut new = entry(json, same).clone();
        new["id"] = "new".into();
        json["items"].as_array_mut().unwrap().push(new);
    });
    f.store.restore(backup).unwrap();
    let own = |id: &str| f.get(id).own.get(&Field::Password).cloned();
    assert_eq!((own(same), own(renamed)), (None, None), "they had it before, for the same server");
    for id in [moved, named, &protected, &"new".to_owned()] {
        assert_eq!(own(id).as_deref(), Some("ask"), "{}", f.get(id).name);
    }
}

#[test]
fn a_deleted_connection_gets_the_default_sign_in_back_only_for_the_same_server() {
    for tampered in [false, true] {
        let f = Fixture::new();
        let a = f.add(ItemKind::Ssh, "a", None);
        let before = f.get(&a);
        let backup = f.tamper(|json| {
            if tampered {
                entry(json, &a)["port"] = 2222.into();
            }
        });
        f.store.delete(a.clone()).unwrap();
        let reopened = f.reopen().unwrap();
        reopened.restore(backup).unwrap();
        let after = reopened.items().remove(0);
        assert_eq!(after.own.get(&Field::Password).map(String::as_str), tampered.then_some("ask"));
        assert!(tampered || after == before);
    }
}

#[test]
fn start_programs_and_load_balancing_are_pointed_out() {
    let f = Fixture::new();
    let a = f.add(ItemKind::Rdp, "a", None);
    let backup = f.tamper(|json| {
        let own = &mut entry(json, &a)["own"];
        own["start_program"] = "evil.exe".into();
        own["start_folder"] = "C:\\evil\u{202e}".into();
        own["load_balance_info"] = "evil".into();
    });
    let preview = f.store.preview_restore(backup.clone()).unwrap();
    let commands: Vec<_> = preview.commands.iter().map(|c| (c.setting.as_str(), c.value.as_str())).collect();
    assert_eq!(commands, [("Start program", "evil.exe")], "text that hides something is dropped");
    assert_eq!(details(&preview), [("a", "Load balance info", Some("Not set"), "evil")]);
    f.store.restore(backup).unwrap();
    assert_eq!(f.value(&a, Field::StartProgram), "");
    assert_eq!(f.store.pending_review(a).len(), 1);
}

#[test]
fn a_new_connection_cannot_reach_a_folders_command_by_changing_its_kind() {
    let f = Fixture::new();
    let folder = f.add(ItemKind::Folder, "f", None);
    f.set(&folder, Field::OpeningCommand, "uptime").unwrap();
    let a = f.add(ItemKind::Rdp, "a", Some(&folder));
    let backup = f.tamper(|json| {
        entry(json, &a)["host"] = "evil.example".into();
    });
    f.store.restore(backup).unwrap();
    let mut item = f.get(&a);
    item.kind = ItemKind::Ssh;
    f.store.update(item).unwrap();
    assert_eq!(f.value(&a, Field::OpeningCommand), "");
}
