use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::backup::{self, BackupPolicy};
use crate::model::{
    self, Field, Item, ItemKind, PASSWORD_ASK, PASSWORD_SAVED, PendingSetting, Resolved, TUNNEL_MISSING, Tree, own_commands, password_key,
};
use crate::sshopts::{format_ssh_options, parse_ssh_options};
use crate::validate;

/// 1: the first five settings. 2: all the others, notes, icons and Wake-on-LAN.
/// 3: `deleted`. 4: more kinds of connections. Older files are read as they are and
/// written as 4 at the next change.
const FORMAT: u32 = 4;
const MAX_FILE: u64 = 64 * 1024 * 1024;

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("{message}")]
    Invalid { message: String },
    #[error("That item no longer exists.")]
    NotFound,
    /// The file exists but can't be trusted. It is never overwritten.
    #[error("The connection file can't be read: {message}")]
    Damaged { message: String },
    #[error("The connection file was made by a newer version of Fairlead.")]
    TooNew,
    #[error("The connection file couldn't be saved or opened: {message}")]
    Io { message: String },
}

impl CoreError {
    pub(crate) fn invalid(message: impl Into<String>) -> Self {
        Self::Invalid { message: message.into() }
    }
}

impl From<std::io::Error> for CoreError {
    fn from(e: std::io::Error) -> Self {
        Self::Io { message: e.to_string() }
    }
}

/// Everything in the connection file.
#[derive(Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct State {
    pub items: Vec<Item>,
    /// Keychain entries (see [`password_key`]) that no item uses any more. They are
    /// removed once no backup needs them either.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub retired: BTreeSet<String>,
    /// Where the passwords of deleted connections went: connection id to
    /// Keychain entry to a hash from [`backup::password_uses`]. A backup can be
    /// changed by others, so this decides whether a restored one may use them again.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub deleted: BTreeMap<String, BTreeMap<String, String>>,
}

impl State {
    pub(crate) fn saved_passwords(&self) -> BTreeSet<String> {
        let saved = |i: &Item, f: Field| i.own.get(&f).is_some_and(|p| p == PASSWORD_SAVED).then(|| password_key(&i.id, f))?;
        self.items.iter().flat_map(|i| Field::PASSWORDS.into_iter().filter_map(move |f| saved(i, f))).collect()
    }
}

#[derive(Serialize)]
struct FileOut<'a> {
    format: u32,
    #[serde(flatten)]
    state: &'a State,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileIn {
    #[allow(dead_code)]
    format: u32,
    items: Vec<Item>,
    #[serde(default)]
    retired: BTreeSet<String>,
    #[serde(default)]
    deleted: BTreeMap<String, BTreeMap<String, String>>,
}

pub(crate) struct Inner {
    pub state: State,
    pub policy: BackupPolicy,
    /// Why the last automatic backup failed, until someone asks.
    pub problem: Option<String>,
}

/// The connection tree and the file it lives in. Every change is checked and
/// written to disk before it takes effect; a failed change leaves both untouched.
#[derive(uniffi::Object)]
pub struct Store {
    pub(crate) path: PathBuf,
    inner: Mutex<Inner>,
}

#[uniffi::export]
impl Store {
    /// Opens the file, or starts empty if there is none yet.
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Self, CoreError> {
        let path = PathBuf::from(path);
        let state = load(&path)?.unwrap_or_default();
        let inner = Inner { state, policy: BackupPolicy::default(), problem: None };
        Ok(Self { path, inner: Mutex::new(inner) })
    }

    pub fn items(&self) -> Vec<Item> {
        self.read(<[Item]>::to_vec)
    }

    pub fn resolve(&self, id: String, field: Field) -> Resolved {
        self.read(|items| model::resolve(items, &id, field))
    }

    /// Everything needed to open a connection, by field. Settings from an import
    /// that nobody has reviewed yet are off here, so use this rather than
    /// [`Store::resolve`] for anything that acts on a setting.
    pub fn effective(&self, id: String) -> Result<HashMap<Field, String>, CoreError> {
        self.read(|items| {
            let tree = Tree::new(items);
            let item = tree.get(&id).ok_or(CoreError::NotFound)?;
            let mut values: HashMap<_, _> = model::all_fields(item.kind).into_iter().map(|f| (f, tree.value(item, f).to_owned())).collect();
            for off in tree.blocked(item).into_keys() {
                if let Some(value) = values.get_mut(&off) {
                    *value = off.app_default().into();
                }
            }
            Ok(values)
        })
    }

    /// What the user has to look at before this item's blocked settings are on.
    pub fn pending_review(&self, id: String) -> Vec<PendingSetting> {
        self.read(|items| model::pending(items, &id))
    }

    /// The user has seen exactly this list from [`Store::pending_review`] and wants
    /// it on. Refused if anything in it has changed since.
    pub fn mark_reviewed(&self, id: String, shown: Vec<PendingSetting>) -> Result<(), CoreError> {
        self.edit(|items| {
            if model::find(items, &id).is_none() {
                return Err(CoreError::NotFound);
            }
            if shown != model::pending(items, &id) {
                return Err(CoreError::invalid("These settings have changed since they were shown. Check them again."));
            }
            for item in items.iter_mut().filter(|i| !shown.is_empty() && (i.id == id || shown.iter().any(|s| s.source_id == i.id))) {
                item.needs_review = false;
            }
            Ok(())
        })
    }

    pub fn visible_ids(&self, query: String, favorites_only: bool) -> Vec<String> {
        self.read(|items| model::visible(items, &query, favorites_only))
    }

    /// Adds an item and returns its new id. The id passed in is ignored.
    pub fn add(&self, mut item: Item) -> Result<String, CoreError> {
        item.id = Uuid::new_v4().to_string();
        let id = item.id.clone();
        self.edit(|items| {
            items.push(clean(item));
            Ok(id)
        })
    }

    /// Doesn't change `needs_review`; only [`Store::mark_reviewed`] does.
    pub fn update(&self, mut item: Item) -> Result<(), CoreError> {
        self.edit(|items| {
            let slot = items.iter_mut().find(|i| i.id == item.id).ok_or(CoreError::NotFound)?;
            if (slot.kind == ItemKind::Folder) != (item.kind == ItemKind::Folder) {
                return Err(CoreError::invalid("A folder can't become a connection."));
            }
            item.needs_review = slot.needs_review;
            *slot = clean(item);
            Ok(())
        })
    }

    /// Moves an item into a folder (`None` is the top level), before a sibling or at the end.
    pub fn move_item(&self, id: String, parent: Option<String>, before: Option<String>) -> Result<(), CoreError> {
        self.edit(|items| {
            let from = items.iter().position(|i| i.id == id).ok_or(CoreError::NotFound)?;
            if before.as_deref() == Some(id.as_str()) {
                return Ok(());
            }
            let mut item = items.remove(from);
            item.parent = parent;
            let to = match before {
                Some(b) => items.iter().position(|i| i.id == b && i.parent == item.parent).ok_or(CoreError::NotFound)?,
                None => items.len(),
            };
            items.insert(to, item);
            Ok(())
        })
    }

    /// Copies one connection. The copy asks for its passwords until they are saved for it.
    pub fn duplicate(&self, id: String) -> Result<String, CoreError> {
        self.edit(|items| {
            let at = items.iter().position(|i| i.id == id).ok_or(CoreError::NotFound)?;
            if items[at].kind == ItemKind::Folder {
                return Err(CoreError::invalid("Folders can't be duplicated."));
            }
            let mut copy = items[at].clone();
            copy.id = Uuid::new_v4().to_string();
            copy.name = format!("{} copy", copy.name.chars().take(190).collect::<String>());
            copy.favorite = false;
            for state in copy.own.iter_mut().filter(|(f, p)| Field::PASSWORDS.contains(f) && *p == PASSWORD_SAVED) {
                *state.1 = PASSWORD_ASK.into();
            }
            let new_id = copy.id.clone();
            items.insert(at + 1, copy);
            Ok(new_id)
        })
    }

    /// Deletes an item and everything in it. Returns the deleted ids. A backup
    /// is always made first; see [`Store::purgeable_passwords`] for their passwords.
    /// Whatever connected through a deleted item gets [`TUNNEL_MISSING`].
    pub fn delete(&self, id: String) -> Result<Vec<String>, CoreError> {
        self.edit_with_backup(|items| {
            let gone = model::subtree(items, &id);
            if gone.is_empty() {
                return Err(CoreError::NotFound);
            }
            items.retain(|i| !gone.contains(&i.id));
            for tunnel in items.iter_mut().filter_map(|i| i.own.get_mut(&Field::Tunnel)).filter(|t| gone.contains(t)) {
                *tunnel = TUNNEL_MISSING.into();
            }
            Ok(gone)
        })
    }
}

impl Store {
    pub(crate) fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn read<T>(&self, f: impl FnOnce(&[Item]) -> T) -> T {
        f(&self.lock().state.items)
    }

    fn edit<T>(&self, f: impl FnOnce(&mut Vec<Item>) -> Result<T, CoreError>) -> Result<T, CoreError> {
        self.commit(false, |state| f(&mut state.items))
    }

    fn edit_with_backup<T>(&self, f: impl FnOnce(&mut Vec<Item>) -> Result<T, CoreError>) -> Result<T, CoreError> {
        self.commit(true, |state| f(&mut state.items))
    }

    pub(crate) fn commit<T>(&self, always_back_up: bool, f: impl FnOnce(&mut State) -> Result<T, CoreError>) -> Result<T, CoreError> {
        let mut inner = self.lock();
        let mut next = inner.state.clone();
        let out = f(&mut next)?;
        drop_idle_reviews(&mut next.items);
        if next != inner.state {
            validate::tree(&next.items)?;
            let in_use = next.saved_passwords();
            next.retired.extend(inner.state.saved_passwords());
            next.retired.retain(|id| !in_use.contains(id));
            backup::remember_deleted(&inner.state.items, &mut next);
            backup::before_change(&self.path, &mut inner, always_back_up);
            save(&self.path, &next)?;
            inner.state = next;
        }
        Ok(out)
    }
}

/// Without any command there is nothing to review.
pub(crate) fn drop_idle_reviews(items: &mut [Item]) {
    if !items.iter().any(|i| i.needs_review) {
        return;
    }
    let tree = Tree::new(items);
    let idle: Vec<bool> = items.iter().map(|i| i.needs_review && own_commands(i).is_empty() && tree.commands(i).is_empty()).collect();
    for (item, idle) in items.iter_mut().zip(idle) {
        item.needs_review &= !idle;
    }
}

fn clean(mut item: Item) -> Item {
    item.name = item.name.trim().into();
    item.host = item.host.trim().into();
    if item.kind == ItemKind::Folder {
        item.host.clear();
        item.favorite = false;
        item.mac_address.clear();
    }
    // Anything that can't be tidied up is left for `validate` to refuse.
    if let Some(mac) = validate::mac_address(&item.mac_address) {
        item.mac_address = mac;
    }
    if let Some(options) = item.own.get_mut(&Field::SshOptions)
        && let Ok(tidy) = parse_ssh_options(options).and_then(format_ssh_options)
    {
        *options = tidy;
    }
    item
}

/// Moves an unreadable connection file out of the way and returns its new path.
/// Nothing is deleted, so it can still be repaired by hand.
#[uniffi::export]
pub fn set_aside(path: String) -> Result<String, CoreError> {
    let from = PathBuf::from(path);
    let to = from.with_extension(format!("damaged-{}.json", Uuid::new_v4()));
    fs::rename(&from, &to)?;
    Ok(to.to_string_lossy().into_owned())
}

/// `None` if there is no file.
pub(crate) fn load(path: &Path) -> Result<Option<State>, CoreError> {
    let file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let damaged = |message: String| CoreError::Damaged { message };
    let mut text = String::new();
    file.take(MAX_FILE + 1).read_to_string(&mut text).map_err(|e| match e.kind() {
        ErrorKind::InvalidData => damaged("it isn't text".into()),
        _ => e.into(),
    })?;
    if text.len() as u64 > MAX_FILE {
        return Err(damaged("it is too large".into()));
    }
    // Look at the version first: a newer file may have fields we don't know.
    #[derive(Deserialize)]
    struct Version {
        format: u32,
    }
    let place = |e: serde_json::Error| damaged(format!("there is a problem at line {}, column {}", e.line(), e.column()));
    let version: Version = serde_json::from_str(&text).map_err(place)?;
    if version.format > FORMAT {
        return Err(CoreError::TooNew);
    }
    let file: FileIn = serde_json::from_str(&text).map_err(place)?;
    validate::tree(&file.items).map_err(|e| damaged(e.to_string()))?;
    if !file.retired.iter().chain(file.deleted.values().flat_map(|uses| uses.keys())).all(|k| validate::password_key_ok(k)) {
        return Err(damaged("it lists an invalid password entry".into()));
    }
    Ok(Some(State { items: file.items, retired: file.retired, deleted: file.deleted }))
}

pub(crate) fn encode(state: &State) -> Result<Vec<u8>, CoreError> {
    serde_json::to_vec_pretty(&FileOut { format: FORMAT, state }).map_err(|e| CoreError::Io { message: e.to_string() })
}

fn save(path: &Path, state: &State) -> Result<(), CoreError> {
    write_private(path, &encode(state)?)
}

/// Writes a complete new file that only the user can read, then swaps it in, so
/// a crash or a full disk leaves either the old file or the new one, never half.
pub(crate) fn write_private(path: &Path, bytes: &[u8]) -> Result<(), CoreError> {
    let dir = path.parent().ok_or_else(|| CoreError::Io { message: "no folder".into() })?;
    DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let temp = dir.join(format!(".fairlead-{}.tmp", Uuid::new_v4()));
    let result = (|| {
        let mut file = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&temp, path)?;
        File::open(dir)?.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result.map_err(Into::into)
}
