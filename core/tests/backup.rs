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
    for bad in ["", "{", &good.replace("a.corp.example", "-oProxyCommand=id"), &good.replace("\"format\": 2", "\"format\": 9")] {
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
