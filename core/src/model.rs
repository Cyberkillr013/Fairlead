use std::collections::{BTreeMap, HashMap, HashSet};

use serde::{Deserialize, Serialize, Serializer};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum ItemKind {
    Folder,
    Rdp,
    Ssh,
}

/// Settings that a connection can inherit from its folders.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum Field {
    Username,
    Domain,
    /// Only [`PASSWORD_SAVED`] or [`PASSWORD_ASK`]; never the password.
    Password,
    Clipboard,
    Resolution,
}

pub const PASSWORD_SAVED: &str = "saved";
pub const PASSWORD_ASK: &str = "ask";

impl Field {
    pub const ALL: [Field; 5] = [Field::Username, Field::Domain, Field::Password, Field::Clipboard, Field::Resolution];

    pub fn app_default(self) -> &'static str {
        match self {
            Field::Username | Field::Domain => "",
            Field::Password => PASSWORD_ASK,
            Field::Clipboard => "on",
            Field::Resolution => "fit",
        }
    }
}

#[uniffi::export]
pub fn fields_for(kind: ItemKind) -> Vec<Field> {
    match kind {
        ItemKind::Ssh => vec![Field::Username, Field::Password],
        ItemKind::Rdp | ItemKind::Folder => Field::ALL.to_vec(),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum MinTls {
    /// A security exception. Never a default.
    #[serde(rename = "1.0")]
    Tls10,
    #[serde(rename = "1.2")]
    Tls12,
    #[serde(rename = "1.3")]
    Tls13,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(deny_unknown_fields)]
pub struct Item {
    pub id: String,
    pub parent: Option<String>,
    pub kind: ItemKind,
    pub name: String,
    pub host: String,
    pub port: u16,
    /// Values set on this item. A missing field is inherited.
    #[serde(serialize_with = "sorted")]
    pub own: HashMap<Field, String>,
    pub favorite: bool,
    /// Security settings belong to one connection and are never inherited.
    pub nla_required: bool,
    pub min_tls: MinTls,
}

/// Keeps the file stable, so backups and diffs only show real changes.
fn sorted<S: Serializer>(map: &HashMap<Field, String>, s: S) -> Result<S::Ok, S::Error> {
    map.iter().collect::<BTreeMap<_, _>>().serialize(s)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Resolved {
    pub value: String,
    /// The item that supplies the value, or `None` for the app default.
    pub source_id: Option<String>,
}

pub(crate) fn find<'a>(items: &'a [Item], id: &str) -> Option<&'a Item> {
    items.iter().find(|i| i.id == id)
}

/// The item and its folders, nearest first. Stops if a damaged tree loops.
fn chain<'a>(items: &'a [Item], id: &str) -> Vec<&'a Item> {
    let (mut out, mut seen) = (Vec::new(), HashSet::new());
    let mut next = find(items, id);
    while let Some(item) = next {
        if !seen.insert(item.id.as_str()) {
            break;
        }
        out.push(item);
        next = item.parent.as_deref().and_then(|p| find(items, p));
    }
    out
}

pub(crate) fn resolve(items: &[Item], id: &str, field: Field) -> Resolved {
    for item in chain(items, id) {
        if let Some(value) = item.own.get(&field) {
            return Resolved { value: value.clone(), source_id: Some(item.id.clone()) };
        }
    }
    Resolved { value: field.app_default().into(), source_id: None }
}

pub(crate) fn resolve_from(items: &[Item], parent: Option<&str>, field: Field) -> String {
    parent.map_or_else(|| field.app_default().into(), |p| resolve(items, p, field).value)
}

/// The item and everything below it.
pub(crate) fn subtree(items: &[Item], id: &str) -> Vec<String> {
    items.iter().filter(|i| chain(items, &i.id).iter().any(|a| a.id == id)).map(|i| i.id.clone()).collect()
}

/// Connections matching a search, plus the folders that lead to them.
pub(crate) fn visible(items: &[Item], query: &str, favorites_only: bool) -> Vec<String> {
    let needle = query.trim().to_lowercase();
    if needle.is_empty() && !favorites_only {
        return items.iter().map(|i| i.id.clone()).collect();
    }
    let mut ids = HashSet::new();
    for item in items.iter().filter(|i| i.kind != ItemKind::Folder) {
        let hit = needle.is_empty() || item.name.to_lowercase().contains(&needle) || item.host.to_lowercase().contains(&needle);
        if hit && (item.favorite || !favorites_only) {
            ids.extend(chain(items, &item.id).iter().map(|i| i.id.clone()));
        }
    }
    ids.into_iter().collect()
}
