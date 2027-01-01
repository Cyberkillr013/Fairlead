//! One set of rules for everything that enters the tree: edits, the saved file
//! and imports. Files are untrusted input.

use std::collections::{HashMap, HashSet};

use crate::model::{Field, Item, ItemKind, Rule, TUNNEL_MISSING};
use crate::sshopts::{format_ssh_options, parse_ssh_options};
use crate::store::CoreError;

pub(crate) const MAX_ITEMS: usize = 50_000;
const MAX_DEPTH: usize = 32;
const MAX_TUNNELS: usize = 8;
pub(crate) const MAX_NOTES: usize = 10_000;

pub(crate) fn host_ok(host: &str) -> bool {
    host.len() <= 253
        && host.starts_with(|c: char| c.is_ascii_alphanumeric() || c == ':')
        && host.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '.' | ':'))
        && host.chars().any(|c| c.is_ascii_alphanumeric())
}

/// Usernames end up near ssh's argument list, so they may not look like an option.
pub(crate) fn username_ok(user: &str) -> bool {
    user.len() <= 256 && !user.starts_with('-') && !user.chars().any(char::is_control)
}

/// Characters that can make text look different from what it is.
pub(crate) fn hides_text(c: char) -> bool {
    c.is_control() || matches!(c, '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}')
}

fn line_ok(value: &str, max: usize) -> bool {
    value.chars().count() <= max && !value.chars().any(char::is_control)
}

fn number(text: &str, min: u32, max: u32) -> bool {
    text.parse().is_ok_and(|n: u32| (min..=max).contains(&n) && n.to_string() == text)
}

pub(crate) fn value_ok(field: Field, value: &str) -> bool {
    let (.., rule) = field.spec();
    match rule {
        Rule::Choice(choices) => choices.iter().any(|(v, _)| *v == value),
        Rule::Resolution => {
            matches!(value, "fit" | "smart" | "fullscreen")
                || value.split_once('x').is_some_and(|(w, h)| number(w, 200, 8192) && number(h, 200, 8192))
        }
        Rule::Username => username_ok(value),
        Rule::Text(max) => line_ok(value, max),
        Rule::Command(max) => line_ok(value, max) && !value.chars().any(hides_text),
        Rule::ToolName => {
            value.chars().count() <= 100
                && value.trim() == value
                && !value.starts_with(['-', '.'])
                && value.chars().all(|c| c.is_alphanumeric() || " -_.+()&#".contains(c))
        }
        Rule::WebPath => web_path_ok(value),
        Rule::Host => value.is_empty() || host_ok(value),
        Rule::Color => value.is_empty() || value.strip_prefix('#').is_some_and(|h| h.len() == 6 && lower_hex(h)),
        Rule::Minutes => number(value, 0, 240),
        // Only the usual spelling, so that nothing else has to understand variants.
        Rule::SshOptions => parse_ssh_options(value).and_then(format_ssh_options).is_ok_and(|v| v == value),
        // Whether the connection exists is checked for the whole tree.
        Rule::Tunnel => value.is_empty() || value == TUNNEL_MISSING || id_ok(value),
    }
}

/// What follows the server in a web address. Anything unusual has to be written as "%…".
pub(crate) fn web_path_ok(path: &str) -> bool {
    path.is_empty() || (path.starts_with('/') && path.len() <= 2000 && path.bytes().all(|b| b.is_ascii_graphic()))
}

fn lower_hex(text: &str) -> bool {
    text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn id_ok(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// A name made by [`crate::password_key`].
pub(crate) fn password_key_ok(key: &str) -> bool {
    id_ok(key.strip_suffix(".gateway").unwrap_or(key))
}

/// "AA-BB-CC-DD-EE-FF", "aabb.ccdd.eeff" and so on, as "aa:bb:cc:dd:ee:ff".
pub(crate) fn mac_address(text: &str) -> Option<String> {
    let digits: String = text.trim().chars().filter(|c| !matches!(c, ':' | '-' | '.' | ' ')).collect::<String>().to_ascii_lowercase();
    if digits.len() != 12 || !lower_hex(&digits) {
        return None;
    }
    Some((0..6).map(|i| &digits[i * 2..i * 2 + 2]).collect::<Vec<_>>().join(":"))
}

/// A name that is safe to put in a message.
fn short(name: &str) -> String {
    name.chars().filter(|c| !c.is_control()).take(60).collect()
}

fn item(i: &Item) -> Result<(), CoreError> {
    let label = || short(&i.name);
    if !id_ok(&i.id) {
        return Err(CoreError::invalid("An item has an invalid identifier."));
    }
    if i.name.trim().is_empty() {
        return Err(CoreError::invalid("Enter a name."));
    }
    if i.name.chars().count() > 200 || i.name.chars().any(char::is_control) {
        return Err(CoreError::invalid("The name is too long or contains invalid characters."));
    }
    if i.kind != ItemKind::Folder {
        if !host_ok(&i.host) {
            return Err(CoreError::invalid(format!("Enter a valid host name or address for {}.", label())));
        }
        if i.port == 0 {
            return Err(CoreError::invalid("Enter a port from 1 to 65535."));
        }
    }
    if i.notes.chars().count() > MAX_NOTES || i.notes.chars().any(|c| c.is_control() && c != '\n' && c != '\t') {
        return Err(CoreError::invalid(format!("The notes of {} are too long or contain invalid characters.", label())));
    }
    if !i.mac_address.is_empty() && mac_address(&i.mac_address).as_ref() != Some(&i.mac_address) {
        return Err(CoreError::invalid("Enter a MAC address such as 00:11:22:aa:bb:cc."));
    }
    for (field, value) in &i.own {
        if !value_ok(*field, value) {
            if *field == Field::SshOptions {
                parse_ssh_options(value)?;
            }
            return Err(CoreError::invalid(format!("{} has an invalid value for \"{}\".", label(), field.title())));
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
            let parent = parents.get(id).ok_or_else(|| CoreError::invalid("An item is in a folder that doesn't exist."))?;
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
    for i in items {
        if let Some(target) = i.own.get(&Field::Tunnel).filter(|t| !t.is_empty() && *t != TUNNEL_MISSING)
            && parents.get(target.as_str()).is_none_or(|t| t.kind != ItemKind::Ssh)
        {
            return Err(CoreError::invalid(format!("{} can only connect through an existing SSH connection.", short(&i.name))));
        }
    }
    let tunnels = tunnels(items);
    for i in items.iter().filter(|i| i.kind != ItemKind::Folder) {
        if tunnel_loops(&tunnels, &i.id) {
            return Err(CoreError::invalid(format!(
                "{} would connect through itself or through too many others. Change what it connects through first.",
                short(&i.name)
            )));
        }
    }
    Ok(())
}

/// What each connection connects through, inherited or not. Needs a tree without loops.
pub(crate) fn tunnels(items: &[Item]) -> HashMap<String, String> {
    if !items.iter().any(|i| i.own.contains_key(&Field::Tunnel)) {
        return HashMap::new();
    }
    let by_id: HashMap<&str, &Item> = items.iter().map(|i| (i.id.as_str(), i)).collect();
    let mut out = HashMap::new();
    for i in items.iter().filter(|i| i.kind != ItemKind::Folder) {
        let mut next = Some(i);
        while let Some(at) = next {
            if let Some(tunnel) = at.own.get(&Field::Tunnel) {
                if !tunnel.is_empty() && tunnel != TUNNEL_MISSING {
                    out.insert(i.id.clone(), tunnel.clone());
                }
                break;
            }
            next = at.parent.as_deref().and_then(|p| by_id.get(p).copied());
        }
    }
    out
}

pub(crate) fn tunnel_loops(tunnels: &HashMap<String, String>, id: &str) -> bool {
    let mut at = id;
    for _ in 0..=MAX_TUNNELS {
        match tunnels.get(at) {
            Some(next) => at = next,
            None => return false,
        }
    }
    true
}
