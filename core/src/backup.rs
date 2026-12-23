//! Backups of the connection file.
//!
//! A backup is a plain copy of the file, so like the file it never contains a
//! password, only a note that one is in the Keychain.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::model::{Item, ItemKind, MinTls};
use crate::store::{CoreError, Inner, State, Store, encode, load, write_private};

/// Small edits in quick succession share one backup, so a few minutes of work
/// can't push out all the older ones.
const QUIET_MS: u64 = 10 * 60 * 1000;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BackupPolicy {
    /// Back up on its own, before changes and on a schedule.
    pub automatic: bool,
    /// How many automatic backups to keep. Manual ones are never removed.
    pub keep: u32,
    /// `None` is a "Backups" folder next to the connection file.
    pub folder: Option<String>,
}

impl Default for BackupPolicy {
    fn default() -> Self {
        Self { automatic: true, keep: 20, folder: None }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BackupInfo {
    pub name: String,
    pub created_ms: u64,
    pub manual: bool,
    /// Connections in it, or `None` if the file is damaged.
    pub connections: Option<u32>,
}

/// What restoring a backup would do, as item names.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RestorePreview {
    pub returning: Vec<String>,
    pub removed: Vec<String>,
    pub changed: Vec<String>,
    /// Connections that would come back with weaker security than they have now.
    pub weaker: Vec<String>,
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// "connections-20261223-084512-123-auto.json", in UTC so names always sort by age.
fn file_name(ms: u64, manual: bool) -> String {
    let (secs, day) = (ms / 1000 % 86_400, (ms / 86_400_000) as i64);
    // Days since 1970 to a calendar date (Howard Hinnant's civil_from_days).
    let z = day + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (d, m) = (doy - (153 * mp + 2) / 5 + 1, if mp < 10 { mp + 3 } else { mp - 9 });
    let y = yoe + era * 400 + i64::from(m <= 2);
    let kind = if manual { "manual" } else { "auto" };
    format!("connections-{y:04}{m:02}{d:02}-{:02}{:02}{:02}-{:03}-{kind}.json", secs / 3600, secs / 60 % 60, secs % 60, ms % 1000)
}

/// Reads a name made by [`file_name`]. Anything else is not ours to list, restore or delete.
fn parse_name(name: &str) -> Option<(u64, bool)> {
    let rest = name.strip_prefix("connections-")?.strip_suffix(".json")?;
    let parts: Vec<&str> = rest.split('-').collect();
    let [date, time, milli, kind] = parts[..] else { return None };
    let number = |s: &str, len: usize| (s.len() == len && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse::<u64>().ok())?;
    let (date, time, milli) = (number(date, 8)?, number(time, 6)?, number(milli, 3)?);
    let manual = match kind {
        "manual" => true,
        "auto" => false,
        _ => return None,
    };
    let (y, m, d) = ((date / 10_000) as i64, (date / 100 % 100) as i64, (date % 100) as i64);
    let (yy, mm) = if m <= 2 { (y - 1, m + 9) } else { (y, m - 3) };
    let era = yy.div_euclid(400);
    let yoe = yy.rem_euclid(400);
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + (153 * mm + 2) / 5 + d - 1 - 719_468;
    let secs = time / 10_000 * 3600 + time / 100 % 100 * 60 + time % 100;
    let ms = u64::try_from(days).ok()? * 86_400_000 + secs * 1000 + milli;
    (file_name(ms, manual) == name).then_some((ms, manual))
}

fn folder(path: &Path, policy: &BackupPolicy) -> PathBuf {
    match &policy.folder {
        Some(f) => PathBuf::from(f),
        None => path.parent().unwrap_or(Path::new(".")).join("Backups"),
    }
}

/// Our backups in the folder, newest first. Links are ignored.
fn list(dir: &Path) -> Result<Vec<(String, u64, bool)>, CoreError> {
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e.into()),
    };
    let mut found = Vec::new();
    for entry in entries {
        let entry = entry?;
        if let Some((name, (ms, manual))) = entry.file_name().to_str().and_then(|n| Some((n.to_owned(), parse_name(n)?)))
            && entry.file_type()?.is_file()
        {
            found.push((name, ms, manual));
        }
    }
    found.sort_by(|a, b| (b.1, &b.0).cmp(&(a.1, &a.0)));
    Ok(found)
}

fn open(dir: &Path, name: &str) -> Result<State, CoreError> {
    if parse_name(name).is_none() || !fs::symlink_metadata(dir.join(name)).is_ok_and(|m| m.is_file()) {
        return Err(CoreError::NotFound);
    }
    load(&dir.join(name))?.ok_or(CoreError::NotFound)
}

fn create(path: &Path, inner: &Inner, manual: bool) -> Result<String, CoreError> {
    let dir = folder(path, &inner.policy);
    let mut ms = now_ms();
    while dir.join(file_name(ms, manual)).exists() {
        ms += 1;
    }
    let name = file_name(ms, manual);
    let copy = State { items: inner.state.items.clone(), ..State::default() };
    write_private(&dir.join(&name), &encode(&copy)?)?;
    let old = list(&dir)?.into_iter().filter(|(_, _, manual)| !manual).skip(inner.policy.keep.max(1) as usize);
    for (name, ..) in old {
        fs::remove_file(dir.join(name))?;
    }
    Ok(name)
}

/// Whether the newest backup is at least this old and different from what we have now.
fn due(path: &Path, inner: &Inner, min_age_ms: u64) -> Result<bool, CoreError> {
    let dir = folder(path, &inner.policy);
    let Some((name, ms, _)) = list(&dir)?.into_iter().next() else { return Ok(true) };
    let now = now_ms();
    // A backup "from the future" means the clock was wrong; don't wait for it.
    if ms <= now && now - ms < min_age_ms {
        return Ok(false);
    }
    Ok(open(&dir, &name).map_or(true, |s| s.items != inner.state.items))
}

/// Backs up the state that is about to be replaced. A failure must not block the
/// user's edit, so it is kept for the app to show.
pub(crate) fn before_change(path: &Path, inner: &mut Inner, always: bool) {
    if !inner.policy.automatic || inner.state.items.is_empty() {
        return;
    }
    let result =
        due(path, inner, if always { 0 } else { QUIET_MS }).and_then(|due| if due { create(path, inner, false).map(drop) } else { Ok(()) });
    inner.problem = result.err().map(|e| e.to_string());
}

fn weaker(old: &Item, new: Option<&Item>) -> bool {
    let rank = |t: MinTls| match t {
        MinTls::Tls10 => 0,
        MinTls::Tls12 => 1,
        MinTls::Tls13 => 2,
    };
    old.kind == ItemKind::Rdp
        && match new {
            Some(n) => (n.nla_required && !old.nla_required) || rank(old.min_tls) < rank(n.min_tls),
            None => !old.nla_required || old.min_tls == MinTls::Tls10,
        }
}

#[uniffi::export]
impl Store {
    pub fn set_backup_policy(&self, policy: BackupPolicy) -> Result<(), CoreError> {
        if policy.folder.as_ref().is_some_and(|f| !Path::new(f).is_absolute()) {
            return Err(CoreError::invalid("Choose a folder for backups."));
        }
        self.lock().policy = policy;
        Ok(())
    }

    pub fn backup_folder(&self) -> String {
        folder(&self.path, &self.lock().policy).to_string_lossy().into_owned()
    }

    /// Makes a backup that is kept until the user deletes it.
    pub fn back_up_now(&self) -> Result<(), CoreError> {
        let inner = self.lock();
        if inner.state.items.is_empty() {
            return Err(CoreError::invalid("There is nothing to back up yet."));
        }
        create(&self.path, &inner, true).map(drop)
    }

    /// For the schedule: backs up if the newest one is old enough and something changed.
    pub fn back_up_if_due(&self, min_age_seconds: u64) -> Result<bool, CoreError> {
        let inner = self.lock();
        if !inner.policy.automatic || inner.state.items.is_empty() || !due(&self.path, &inner, min_age_seconds.saturating_mul(1000))? {
            return Ok(false);
        }
        create(&self.path, &inner, false).map(|_| true)
    }

    /// Why the last automatic backup failed. Asking clears it.
    pub fn take_backup_problem(&self) -> Option<String> {
        self.lock().problem.take()
    }

    pub fn backups(&self) -> Result<Vec<BackupInfo>, CoreError> {
        let dir = folder(&self.path, &self.lock().policy);
        let count = |s: State| s.items.iter().filter(|i| i.kind != ItemKind::Folder).count() as u32;
        Ok(list(&dir)?
            .into_iter()
            .map(|(name, created_ms, manual)| BackupInfo { connections: open(&dir, &name).ok().map(count), name, created_ms, manual })
            .collect())
    }

    pub fn preview_restore(&self, name: String) -> Result<RestorePreview, CoreError> {
        let inner = self.lock();
        let backup = open(&folder(&self.path, &inner.policy), &name)?;
        let index = |items: &[Item]| items.iter().map(|i| (i.id.clone(), i.clone())).collect::<BTreeMap<_, _>>();
        let (now, then) = (index(&inner.state.items), index(&backup.items));
        let names = |items: &[Item], keep: &dyn Fn(&Item) -> bool| items.iter().filter(|i| keep(i)).map(|i| i.name.clone()).collect();
        Ok(RestorePreview {
            returning: names(&backup.items, &|i| !now.contains_key(&i.id)),
            removed: names(&inner.state.items, &|i| !then.contains_key(&i.id)),
            changed: names(&backup.items, &|i| now.get(&i.id).is_some_and(|n| n != i)),
            weaker: names(&backup.items, &|i| weaker(i, now.get(&i.id))),
        })
    }

    /// Replaces the tree with a backup, after backing up what is there now.
    /// If that safety backup can't be made, nothing is restored.
    pub fn restore(&self, name: String) -> Result<(), CoreError> {
        let backup = {
            let inner = self.lock();
            let backup = open(&folder(&self.path, &inner.policy), &name)?;
            if !inner.state.items.is_empty() && due(&self.path, &inner, 0)? {
                create(&self.path, &inner, false)?;
            }
            backup
        };
        self.commit(true, |state| {
            state.items = backup.items;
            Ok(())
        })
    }

    pub fn delete_backup(&self, name: String) -> Result<(), CoreError> {
        let dir = folder(&self.path, &self.lock().policy);
        if !list(&dir)?.iter().any(|(n, ..)| *n == name) {
            return Err(CoreError::NotFound);
        }
        fs::remove_file(dir.join(name)).map_err(Into::into)
    }

    /// Keychain entries (see `password_key`) that nothing needs any more: not the tree, and not
    /// any backup. If a backup can't be read this fails, because it may need one.
    pub fn purgeable_passwords(&self) -> Result<Vec<String>, CoreError> {
        let inner = self.lock();
        if inner.state.retired.is_empty() {
            return Ok(Vec::new());
        }
        let dir = folder(&self.path, &inner.policy);
        let mut needed = BTreeSet::new();
        for (name, ..) in list(&dir)? {
            needed.extend(open(&dir, &name)?.saved_passwords());
        }
        Ok(inner.state.retired.difference(&needed).cloned().collect())
    }

    /// Call after removing those Keychain entries.
    pub fn passwords_purged(&self, keys: Vec<String>) -> Result<(), CoreError> {
        self.commit(false, |state| {
            state.retired.retain(|key| !keys.contains(key));
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_round_trip() {
        assert_eq!(file_name(1_798_013_112_007, true), "connections-20261223-080512-007-manual.json");
        for ms in [0, 951_782_400_000, 1_709_164_799_999, 1_798_675_199_999, 4_102_444_800_000] {
            assert_eq!(parse_name(&file_name(ms, false)), Some((ms, false)));
        }
    }

    #[test]
    fn foreign_names_are_refused() {
        for name in [
            "connections.json",
            "../connections-20261223-080512-007-auto.json",
            "connections-20261223-080512-007-auto.json/..",
            "connections-20261399-080512-007-auto.json",
            "connections-20261223-080512-007-other.json",
            "connections-2026122é-080512-007-auto.json",
            "",
        ] {
            assert_eq!(parse_name(name), None, "{name}");
        }
    }
}
