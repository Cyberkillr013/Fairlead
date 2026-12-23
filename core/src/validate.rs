//! One set of rules for everything that enters the tree: edits, the saved file
//! and, later, imports. Files are untrusted input.

use std::collections::{HashMap, HashSet};

use crate::model::{Field, Item, ItemKind, PASSWORD_ASK, PASSWORD_SAVED};
use crate::store::CoreError;

pub(crate) const MAX_ITEMS: usize = 50_000;
const MAX_DEPTH: usize = 32;

pub(crate) fn host_ok(host: &str) -> bool {
    host.len() <= 253
        && host.starts_with(|c: char| c.is_ascii_alphanumeric() || c == ':')
        && host
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '.' | ':'))
        && host.chars().any(|c| c.is_ascii_alphanumeric())
}

/// Usernames end up near ssh's argument list, so they may not look like an option.
pub(crate) fn username_ok(user: &str) -> bool {
    user.len() <= 256 && !user.starts_with('-') && !user.chars().any(char::is_control)
}

fn value_ok(field: Field, value: &str) -> bool {
    match field {
        Field::Username => username_ok(value),
        Field::Domain => value.len() <= 256 && !value.chars().any(char::is_control),
        Field::Password => value == PASSWORD_SAVED || value == PASSWORD_ASK,
        Field::Clipboard => value == "on" || value == "off",
        Field::Resolution => {
            value == "fit"
                || value.split_once('x').is_some_and(|(w, h)| {
                    [w, h].iter().all(|n| {
                        n.bytes().all(|b| b.is_ascii_digit())
                            && n.parse().is_ok_and(|n: u32| (200..=8192).contains(&n))
                    })
                })
        }
    }
}

fn item(i: &Item) -> Result<(), CoreError> {
    let label = || {
        i.name
            .chars()
            .filter(|c| !c.is_control())
            .take(60)
            .collect::<String>()
    };
    if i.id.is_empty()
        || i.id.len() > 64
        || !i.id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return Err(CoreError::invalid("An item has an invalid identifier."));
    }
    if i.name.trim().is_empty() {
        return Err(CoreError::invalid("Enter a name."));
    }
    if i.name.chars().count() > 200 || i.name.chars().any(char::is_control) {
        return Err(CoreError::invalid(
            "The name is too long or contains invalid characters.",
        ));
    }
    if i.kind != ItemKind::Folder {
        if !host_ok(&i.host) {
            return Err(CoreError::invalid(format!(
                "Enter a valid host name or address for {}.",
                label()
            )));
        }
        if i.port == 0 {
            return Err(CoreError::invalid("Enter a port from 1 to 65535."));
        }
    }
    for (field, value) in &i.own {
        if !value_ok(*field, value) {
            return Err(CoreError::invalid(format!(
                "{} has an invalid {field:?} setting.",
                label()
            )));
        }
    }
    Ok(())
}

pub(crate) fn tree(items: &[Item]) -> Result<(), CoreError> {
    if items.len() > MAX_ITEMS {
        return Err(CoreError::invalid("There are too many items."));
    }
    let mut parents: HashMap<&str, &Item> = HashMap::with_capacity(items.len());
    for i in items {
        item(i)?;
        if parents.insert(&i.id, i).is_some() {
            return Err(CoreError::invalid("Two items share the same identifier."));
        }
    }
    for i in items {
        let mut seen = HashSet::from([i.id.as_str()]);
        let mut next = i.parent.as_deref();
        while let Some(id) = next {
            let parent = parents
                .get(id)
                .ok_or_else(|| CoreError::invalid("An item is in a folder that doesn't exist."))?;
            if parent.kind != ItemKind::Folder {
                return Err(CoreError::invalid("Items can only be placed in folders."));
            }
            if !seen.insert(id) {
                return Err(CoreError::invalid("A folder can't be moved into itself."));
            }
            if seen.len() > MAX_DEPTH {
                return Err(CoreError::invalid("Folders are nested too deeply."));
            }
            next = parent.parent.as_deref();
        }
    }
    Ok(())
}
