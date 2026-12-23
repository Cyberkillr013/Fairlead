use crate::validate::{host_ok, username_ok};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QuickTarget {
    pub user: Option<String>,
    pub host: String,
}

/// Parses "host" or "user@host". Returns `None` for anything that isn't plainly that.
#[uniffi::export]
pub fn parse_quick_connect(text: String) -> Option<QuickTarget> {
    let text = text.trim();
    if text.chars().any(char::is_whitespace) {
        return None;
    }
    let (user, host) = match text.rsplit_once('@') {
        Some((user, host)) => (Some(user), host),
        None => (None, text),
    };
    if !host_ok(host) || user.is_some_and(|u| u.is_empty() || !username_ok(u)) {
        return None;
    }
    Some(QuickTarget {
        user: user.map(Into::into),
        host: host.into(),
    })
}
