//! Addresses of web pages, as people type them and as mRemoteNG saves them.

use crate::model::ItemKind;
use crate::validate::{host_ok, web_path_ok};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WebAddress {
    /// `None` if the text doesn't say whether it is encrypted.
    pub kind: Option<ItemKind>,
    pub host: String,
    pub port: Option<u16>,
    /// Empty for the start page, otherwise it begins with a slash.
    pub path: String,
}

/// Takes "web.example", "web.example:8443/admin" or "https://web.example/". Returns `None`
/// for anything else, such as an address with a username in it.
#[uniffi::export]
pub fn parse_web_address(text: &str) -> Option<WebAddress> {
    let text = text.trim();
    let (kind, rest) = match text.split_once("://") {
        Some((scheme, rest)) if scheme.eq_ignore_ascii_case("https") => (Some(ItemKind::Https), rest),
        Some((scheme, rest)) if scheme.eq_ignore_ascii_case("http") => (Some(ItemKind::Http), rest),
        Some((before, _)) if !before.contains(['/', '?', '#']) => return None,
        _ => (None, text),
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let (place, path) = rest.split_at(end);
    let (host, port) = if let Some(inside) = place.strip_prefix('[') {
        let (host, after) = inside.split_once(']')?;
        (host, if after.is_empty() { None } else { Some(after.strip_prefix(':')?) })
    } else {
        match place.split_once(':') {
            // More than one colon: an IPv6 address without a port.
            Some((_, port)) if port.contains(':') => (place, None),
            Some((host, port)) => (host, Some(port)),
            None => (place, None),
        }
    };
    let port = port.map(|p| p.parse().ok().filter(|p| *p > 0)).map_or(Some(None), |p: Option<u16>| p.map(Some))?;
    let path = match path {
        "/" => String::new(),
        p if p.is_empty() || p.starts_with('/') => p.into(),
        p => format!("/{p}"),
    };
    (host_ok(host) && web_path_ok(&path)).then(|| WebAddress { kind, host: host.into(), port, path })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses() {
        let read = |text: &str| parse_web_address(text).map(|a| (a.kind, a.host, a.port, a.path));
        let some = |kind, host: &str, port, path: &str| Some((kind, host.to_owned(), port, path.to_owned()));
        assert_eq!(read("web.example"), some(None, "web.example", None, ""));
        assert_eq!(read(" HTTPS://web.example/ "), some(Some(ItemKind::Https), "web.example", None, ""));
        assert_eq!(read("http://192.0.2.1:8080/a?b=c#d"), some(Some(ItemKind::Http), "192.0.2.1", Some(8080), "/a?b=c#d"));
        assert_eq!(read("web.example?next=http://x"), some(None, "web.example", None, "/?next=http://x"));
        assert_eq!(read("https://[2001:db8::1]:444/x"), some(Some(ItemKind::Https), "2001:db8::1", Some(444), "/x"));
        assert_eq!(read("2001:db8::1"), some(None, "2001:db8::1", None, ""));
        for bad in [
            "",
            "https://",
            "https:///x",
            "ftp://web.example",
            "javascript://web.example/%0aalert(1)",
            "https://ann:Fake@web.example",
            "web.example:0",
            "web.example:99999",
            "web.example:x",
            "https://[2001:db8::1]x",
            "https://web.example/a b",
            "https://web.example/\u{202e}",
            "https://-web.example",
        ] {
            assert_eq!(read(bad), None, "{bad}");
        }
    }
}
