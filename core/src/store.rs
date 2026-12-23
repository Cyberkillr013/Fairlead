use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::model::{self, Field, Item, ItemKind, PASSWORD_ASK, PASSWORD_SAVED, Resolved};
use crate::validate;

const FORMAT: u32 = 1;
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
        Self::Invalid {
            message: message.into(),
        }
    }
}

impl From<std::io::Error> for CoreError {
    fn from(e: std::io::Error) -> Self {
        Self::Io {
            message: e.to_string(),
        }
    }
}

#[derive(Serialize)]
struct FileOut<'a> {
    format: u32,
    items: &'a [Item],
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileIn {
    #[allow(dead_code)]
    format: u32,
    items: Vec<Item>,
}

/// The connection tree and the file it lives in. Every change is checked and
/// written to disk before it takes effect; a failed change leaves both untouched.
#[derive(uniffi::Object)]
pub struct Store {
    path: PathBuf,
    items: Mutex<Vec<Item>>,
}

#[uniffi::export]
impl Store {
    /// Opens the file, or starts empty if there is none yet.
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Self, CoreError> {
        let path = PathBuf::from(path);
        let items = load(&path)?;
        Ok(Self {
            path,
            items: Mutex::new(items),
        })
    }

    pub fn items(&self) -> Vec<Item> {
        self.read(<[Item]>::to_vec)
    }

    pub fn resolve(&self, id: String, field: Field) -> Resolved {
        self.read(|items| model::resolve(items, &id, field))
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

    pub fn update(&self, item: Item) -> Result<(), CoreError> {
        self.edit(|items| {
            let slot = items
                .iter_mut()
                .find(|i| i.id == item.id)
                .ok_or(CoreError::NotFound)?;
            if (slot.kind == ItemKind::Folder) != (item.kind == ItemKind::Folder) {
                return Err(CoreError::invalid("A folder can't become a connection."));
            }
            *slot = clean(item);
            Ok(())
        })
    }

    /// Moves an item into a folder (`None` is the top level), before a sibling or at the end.
    pub fn move_item(
        &self,
        id: String,
        parent: Option<String>,
        before: Option<String>,
    ) -> Result<(), CoreError> {
        self.edit(|items| {
            let from = items
                .iter()
                .position(|i| i.id == id)
                .ok_or(CoreError::NotFound)?;
            if before.as_deref() == Some(id.as_str()) {
                return Ok(());
            }
            let mut item = items.remove(from);
            item.parent = parent;
            let to = match before {
                Some(b) => items
                    .iter()
                    .position(|i| i.id == b && i.parent == item.parent)
                    .ok_or(CoreError::NotFound)?,
                None => items.len(),
            };
            items.insert(to, item);
            Ok(())
        })
    }

    /// Copies one connection. The copy asks for its password until one is saved for it.
    pub fn duplicate(&self, id: String) -> Result<String, CoreError> {
        self.edit(|items| {
            let at = items
                .iter()
                .position(|i| i.id == id)
                .ok_or(CoreError::NotFound)?;
            if items[at].kind == ItemKind::Folder {
                return Err(CoreError::invalid("Folders can't be duplicated."));
            }
            let mut copy = items[at].clone();
            copy.id = Uuid::new_v4().to_string();
            copy.name = format!("{} copy", copy.name.chars().take(190).collect::<String>());
            copy.favorite = false;
            if copy
                .own
                .get(&Field::Password)
                .is_some_and(|p| p == PASSWORD_SAVED)
            {
                copy.own.insert(Field::Password, PASSWORD_ASK.into());
            }
            let new_id = copy.id.clone();
            items.insert(at + 1, copy);
            Ok(new_id)
        })
    }

    /// Deletes an item and everything in it. Returns the deleted ids so that
    /// their Keychain entries can be removed too.
    pub fn delete(&self, id: String) -> Result<Vec<String>, CoreError> {
        self.edit(|items| {
            let gone = model::subtree(items, &id);
            if gone.is_empty() {
                return Err(CoreError::NotFound);
            }
            items.retain(|i| !gone.contains(&i.id));
            Ok(gone)
        })
    }
}

impl Store {
    fn read<T>(&self, f: impl FnOnce(&[Item]) -> T) -> T {
        f(&self.items.lock().unwrap_or_else(PoisonError::into_inner))
    }

    fn edit<T>(
        &self,
        f: impl FnOnce(&mut Vec<Item>) -> Result<T, CoreError>,
    ) -> Result<T, CoreError> {
        let mut items = self.items.lock().unwrap_or_else(PoisonError::into_inner);
        let mut next = items.clone();
        let out = f(&mut next)?;
        if next != *items {
            validate::tree(&next)?;
            save(&self.path, &next)?;
            *items = next;
        }
        Ok(out)
    }
}

fn clean(mut item: Item) -> Item {
    item.name = item.name.trim().into();
    item.host = item.host.trim().into();
    if item.kind == ItemKind::Folder {
        item.host.clear();
        item.favorite = false;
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

fn load(path: &Path) -> Result<Vec<Item>, CoreError> {
    let file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e.into()),
    };
    let damaged = |message: String| CoreError::Damaged { message };
    let mut text = String::new();
    file.take(MAX_FILE + 1)
        .read_to_string(&mut text)
        .map_err(|e| match e.kind() {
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
    let place = |e: serde_json::Error| {
        damaged(format!(
            "there is a problem at line {}, column {}",
            e.line(),
            e.column()
        ))
    };
    let version: Version = serde_json::from_str(&text).map_err(place)?;
    if version.format > FORMAT {
        return Err(CoreError::TooNew);
    }
    let file: FileIn = serde_json::from_str(&text).map_err(place)?;
    validate::tree(&file.items).map_err(|e| damaged(e.to_string()))?;
    Ok(file.items)
}

/// Writes a complete new file, then swaps it in, so a crash or a full disk
/// leaves either the old file or the new one, never half of each.
fn save(path: &Path, items: &[Item]) -> Result<(), CoreError> {
    let dir = path.parent().ok_or_else(|| CoreError::Io {
        message: "no folder".into(),
    })?;
    DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let temp = dir.join(format!(".connections-{}.tmp", Uuid::new_v4()));
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temp)?;
        let bytes = serde_json::to_vec_pretty(&FileOut {
            format: FORMAT,
            items,
        })
        .map_err(std::io::Error::other)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        fs::rename(&temp, path)?;
        File::open(dir)?.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result.map_err(Into::into)
}
