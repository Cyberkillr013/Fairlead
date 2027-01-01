//! Backups of the connection file.
//!
//! A backup is a plain copy of the file, so like the file it never contains a
//! password, only a note that one is in the Keychain.
//!
//! Someone else may be able to write to the backup folder, so a restored item may
//! not run a command the user hasn't seen, nor send a saved password anywhere it
//! didn't go before. See [`vet`].

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use sha2::{Digest, Sha256};

use crate::model::{
    Field, Item, ItemKind, MinTls, PASSWORD_ASK, PASSWORD_SAVED, Tree, all_fields, field_info, kind_info, own_commands, password_key,
};
use crate::store::{CoreError, Inner, State, Store, drop_idle_reviews, encode, load, write_private};
use crate::validate::{MAX_ITEMS, hides_text};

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
    /// Connections that are new, or would go to another server or gateway than now.
    pub new_targets: Vec<RestoredTarget>,
    /// Everything that will be off until it is reviewed.
    pub commands: Vec<RestoredCommand>,
    /// Other changes to who gets access to what, the most serious ones first.
    /// At most 500; `details_total` says how many there are.
    pub details: Vec<RestoredChange>,
    pub details_total: u32,
}

/// Texts are ready to show.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RestoredChange {
    pub name: String,
    pub setting: String,
    /// `None` if the item isn't there now.
    pub old: Option<String>,
    pub new: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RestoredTarget {
    pub name: String,
    /// Whether this is about its gateway rather than the server itself.
    pub is_gateway: bool,
    /// As host:port, or just the host for a gateway. `None` if there was none.
    pub old: Option<String>,
    pub new: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RestoredCommand {
    pub name: String,
    pub setting: String,
    pub value: String,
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
    let exception = old.kind == ItemKind::Rdp
        && match new {
            Some(n) => (n.nla_required && !old.nla_required) || rank(old.min_tls) < rank(n.min_tls),
            None => !old.nla_required || old.min_tls == MinTls::Tls10,
        };
    exception || (!kind_info(old.kind).encrypted && new.is_none_or(|n| kind_info(n.kind).encrypted))
}

fn server(item: &Item) -> String {
    let host = item.host.to_ascii_lowercase();
    if host.contains(':') { format!("[{host}]:{}", item.port) } else { format!("{host}:{}", item.port) }
}

/// The gateway an item has, used or not.
fn gateway<'a>(tree: &Tree<'a>, item: &'a Item) -> Option<&'a str> {
    Some(tree.value(item, Field::GatewayHost)).filter(|h| !h.is_empty() && item.kind == ItemKind::Rdp)
}

/// Stand-ins for a Keychain entry when nothing decides about the password, so that
/// the app may use its default sign-in: with its username as well, or not because
/// the connection has another one. Real entries start with an item's long id.
const DEFAULT: &str = "default";
const UNDECIDED: &str = "undecided";

/// The passwords a connection uses, each with a hash of where it sends them.
pub(crate) fn password_uses(tree: &Tree, item: &Item) -> Vec<(Field, String, String)> {
    let Some(item) = tree.get(&item.id).filter(|i| i.kind != ItemKind::Folder) else { return Vec::new() };
    let gateway = gateway(tree, item).map(str::to_ascii_lowercase);
    let uses = Field::PASSWORDS.into_iter().filter_map(|field| {
        let key = match tree.resolve(item, field) {
            Some((PASSWORD_SAVED, source)) => password_key(&source.id, field)?,
            None if field == Field::Password => {
                let own_user = [Field::Username, Field::Domain]
                    .into_iter()
                    .any(|f| (f == Field::Username || item.kind == ItemKind::Rdp) && tree.resolve(item, f).is_some());
                if own_user { UNDECIDED.into() } else { DEFAULT.into() }
            }
            _ => return None,
        };
        let place = if field == Field::GatewayPassword {
            gateway.clone()?
        } else {
            // The gateway sees this password, too, unless it has its own.
            let shared = gateway.clone().filter(|_| tree.value(item, Field::GatewayLogin) == "connection");
            format!("{:?} {} {}", item.kind, server(item), shared.unwrap_or_default())
        };
        let digest = Sha256::digest(format!("{} {field:?} {place}", item.id));
        Some((field, key, digest.iter().map(|b| format!("{b:02x}")).collect()))
    });
    uses.collect()
}

/// Notes where the passwords of connections that are no longer there went.
pub(crate) fn remember_deleted(old: &[Item], next: &mut State) {
    let here: BTreeSet<&str> = next.items.iter().filter(|i| i.kind != ItemKind::Folder).map(|i| i.id.as_str()).collect();
    next.deleted.retain(|id, _| !here.contains(id.as_str()));
    let gone: Vec<_> = old.iter().filter(|i| i.kind != ItemKind::Folder && !here.contains(i.id.as_str())).collect();
    if gone.is_empty() {
        return;
    }
    // Forgetting only means that a restored connection asks. Keeps the file from
    // growing without end.
    if next.deleted.len() + gone.len() > MAX_ITEMS {
        next.deleted.clear();
    }
    let tree = Tree::new(old);
    for item in gone {
        let uses: BTreeMap<_, _> = password_uses(&tree, item).into_iter().map(|(_, key, hash)| (key, hash)).collect();
        if !uses.is_empty() {
            next.deleted.insert(item.id.clone(), uses);
        }
    }
}

/// Makes the items of a backup safe to use, compared with what is there now:
/// - Commands that are new or different, or would now run for another server, need
///   a review. What the backup says about that itself doesn't count.
/// - A connection asks for its password unless it had that same password for the
///   same server and gateway, now or when it was deleted. That goes for the app's
///   default sign-in as well.
fn vet(now: &State, items: Vec<Item>) -> Vec<Item> {
    let mut items = items;
    let current = Tree::new(&now.items);
    for item in &mut items {
        let known = current.get(&item.id).filter(|c| (c.kind == ItemKind::Folder) == (item.kind == ItemKind::Folder));
        // Shown for a review, so it has to look like what it is.
        item.own.retain(|f, v| {
            !f.can_run_code() || !v.chars().any(|c| c != '\n' && hides_text(c)) || known.is_some_and(|k| k.own.get(f) == Some(v))
        });
        let same = known.filter(|c| own_commands(c) == own_commands(item) && c.kind == item.kind && server(c) == server(item));
        item.needs_review = same.is_none_or(|c| c.needs_review);
        // An entry that belongs to nothing we know, or to something of another kind.
        for field in Field::PASSWORDS {
            let ours = known.is_some()
                || (current.get(&item.id).is_none() && password_key(&item.id, field).is_some_and(|k| now.retired.contains(&k)));
            if let Some(state) = item.own.get_mut(&field).filter(|_| !ours) {
                *state = PASSWORD_ASK.into();
            }
        }
    }

    let tree = Tree::new(&items);
    let (mut review, mut ask) = (BTreeSet::new(), Vec::new());
    for item in items.iter().filter(|i| i.kind != ItemKind::Folder) {
        let known = current.get(&item.id).filter(|c| c.kind != ItemKind::Folder);
        // Commands from a folder that itself needs a review are off already.
        let before = known.map(|c| current.commands(c)).unwrap_or_default();
        let unseen = |(field, (value, source)): (&Field, &(&str, &Item))| {
            !source.needs_review && before.get(field).is_none_or(|(old, _)| old != value)
        };
        if tree.commands(item).iter().any(unseen) {
            review.insert(item.id.clone());
        }
        let allowed: BTreeMap<String, String> = match known {
            Some(c) => password_uses(&current, c).into_iter().map(|(_, key, hash)| (key, hash)).collect(),
            None => now.deleted.get(&item.id).cloned().unwrap_or_default(),
        };
        for (field, key, hash) in password_uses(&tree, item) {
            let had = |key: &str| allowed.get(key) == Some(&hash);
            if !had(&key) && !(key == UNDECIDED && had(DEFAULT)) {
                ask.push((item.id.clone(), field));
            }
        }
    }
    let ask: BTreeMap<String, Vec<Field>> = ask.into_iter().fold(BTreeMap::new(), |mut all, (id, field)| {
        all.entry(id).or_insert_with(Vec::new).push(field);
        all
    });
    for item in &mut items {
        item.needs_review |= review.contains(&item.id);
        for field in ask.get(&item.id).into_iter().flatten() {
            item.own.insert(*field, PASSWORD_ASK.into());
        }
    }
    drop_idle_reviews(&mut items);
    items
}

fn new_targets(now: &[Item], then: &[Item]) -> Vec<RestoredTarget> {
    let (now, tree) = (Tree::new(now), Tree::new(then));
    let mut out = Vec::new();
    for item in then.iter().filter(|i| i.kind != ItemKind::Folder) {
        let known = now.get(&item.id).filter(|c| c.kind != ItemKind::Folder);
        let mut add = |is_gateway, old: Option<String>, new: Option<String>| {
            if let Some(new) = new.filter(|n| old.as_ref() != Some(n)) {
                out.push(RestoredTarget { name: shown(&item.name), is_gateway, old, new });
            }
        };
        add(false, known.map(server), Some(server(item)));
        let lower = |g: &str| g.to_ascii_lowercase();
        add(true, known.and_then(|c| gateway(&now, c)).map(lower), gateway(&tree, item).map(lower));
    }
    out
}

/// Settings that decide who gets access to what, the most serious ones first, so
/// that many harmless changes can't push them off the list. The first ones give a
/// server access to this Mac and only matter when they are turned on.
const SHARING: [Field; 6] =
    [Field::Microphone, Field::Drives, Field::SmartCards, Field::Printers, Field::Clipboard, Field::ScreenClipboard];
const ACCESS: [Field; 8] = [
    Field::CredentialProtection,
    Field::GatewayUsage,
    Field::GatewayHost,
    Field::GatewayLogin,
    // Sent before the connection is encrypted.
    Field::LoadBalanceInfo,
    Field::Tunnel,
    Field::Domain,
    Field::Username,
];
const MAX_DETAILS: usize = 500;

/// Text from a backup as it can be shown: short, and with nothing invisible in it.
fn shown(text: &str) -> String {
    let mut out: String = text.chars().take(200).map(|c| if hides_text(c) { char::REPLACEMENT_CHARACTER } else { c }).collect();
    if text.chars().nth(200).is_some() {
        out.push('…');
    }
    out
}

fn display(tree: &Tree, field: Field, value: &str) -> String {
    if let Some(choice) = field_info(field).choices.into_iter().find(|c| c.value == value) {
        return choice.title;
    }
    match (field, tree.get(value)) {
        // With the server, because two connections can have the same name.
        (Field::Tunnel, Some(target)) => format!("{} ({})", shown(&target.name), server(target)),
        (Field::Tunnel, None) if !value.is_empty() => "Deleted connection".into(),
        _ if value.is_empty() => "Not set".into(),
        _ => shown(value),
    }
}

fn details(now: &[Item], then: &[Item]) -> (Vec<RestoredChange>, u32) {
    let (now, tree) = (Tree::new(now), Tree::new(then));
    let (mut out, mut total) = (Vec::new(), 0);
    for field in SHARING.into_iter().chain(ACCESS) {
        let sharing = SHARING.contains(&field);
        for item in then.iter().filter(|i| all_fields(i.kind).contains(&field)) {
            let new = tree.value(item, field);
            let known = now.get(&item.id);
            // A setting that the item's present kind doesn't have counts as the default.
            let old = known.filter(|c| all_fields(c.kind).contains(&field)).map_or(field.app_default(), |c| now.value(c, field));
            if new == old || (sharing && new == "off") || (!sharing && known.is_none()) {
                continue;
            }
            total += 1;
            if out.len() < MAX_DETAILS {
                out.push(RestoredChange {
                    name: shown(&item.name),
                    setting: field.title().into(),
                    old: known.map(|_| display(&now, field, old)),
                    new: display(&tree, field, new),
                });
            }
        }
    }
    (out, total)
}

fn commands(items: &[Item]) -> Vec<RestoredCommand> {
    let tree = Tree::new(items);
    let waiting = items.iter().filter(|i| i.needs_review).flat_map(|i| {
        let mut all = own_commands(i);
        all.extend(tree.commands(i).into_iter().map(|(field, (value, _))| (field, value)));
        all.into_iter().map(|(f, v)| RestoredCommand { name: shown(&i.name), setting: f.title().into(), value: v.into() })
    });
    waiting.collect()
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
        let restored = vet(&inner.state, backup.items);
        let index = |items: &[Item]| items.iter().map(|i| (i.id.clone(), i.clone())).collect::<BTreeMap<_, _>>();
        let (now, then) = (index(&inner.state.items), index(&restored));
        let names = |items: &[Item], keep: &dyn Fn(&Item) -> bool| items.iter().filter(|i| keep(i)).map(|i| i.name.clone()).collect();
        let (details, details_total) = details(&inner.state.items, &restored);
        Ok(RestorePreview {
            returning: names(&restored, &|i| !now.contains_key(&i.id)),
            removed: names(&inner.state.items, &|i| !then.contains_key(&i.id)),
            changed: names(&restored, &|i| now.get(&i.id).is_some_and(|n| n != i)),
            weaker: names(&restored, &|i| weaker(i, now.get(&i.id))),
            new_targets: new_targets(&inner.state.items, &restored),
            commands: commands(&restored),
            details,
            details_total,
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
            state.items = vet(state, backup.items);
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
    /// any backup. If a backup or a chosen folder can't be read this fails, because
    /// it may need one: a missing folder can be a disk that isn't plugged in.
    pub fn purgeable_passwords(&self) -> Result<Vec<String>, CoreError> {
        let inner = self.lock();
        let mut needed = inner.state.saved_passwords();
        if inner.state.retired.is_subset(&needed) {
            return Ok(Vec::new());
        }
        if let Some(chosen) = &inner.policy.folder {
            fs::read_dir(chosen)?;
        }
        // The usual folder counts as well: it keeps its backups when another is chosen.
        let usual = folder(&self.path, &BackupPolicy::default());
        for dir in BTreeSet::from([usual, folder(&self.path, &inner.policy)]) {
            for (name, ..) in list(&dir)? {
                needed.extend(open(&dir, &name)?.saved_passwords());
            }
        }
        Ok(inner.state.retired.difference(&needed).cloned().collect())
    }

    /// Call after removing those Keychain entries.
    pub fn passwords_purged(&self, keys: Vec<String>) -> Result<(), CoreError> {
        self.commit(false, |state| {
            state.retired.retain(|key| !keys.contains(key));
            for uses in state.deleted.values_mut() {
                uses.retain(|key, _| !keys.contains(key));
            }
            state.deleted.retain(|_, uses| !uses.is_empty());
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
