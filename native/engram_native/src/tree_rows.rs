//! One page of the file tree: encrypted names in, JSON objects out, in one
//! pass, so no decrypted name becomes an Elixir term.

use crate::names::open_name;
use engram_core::envelope::OpenKey;

pub struct Row<'a> {
    pub id: &'a [u8],
    /// The AAD binds the id (`dek_version >= 2`).
    pub bind: bool,
    pub name: (&'a [u8], &'a [u8]),
    pub parent: Option<&'a [u8]>,
    /// More JSON members, each with its leading comma; may be empty.
    pub extra: &'a [u8],
}

fn push_uuid(out: &mut Vec<u8>, id: &[u8]) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    for (i, b) in id.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            out.push(b'-');
        }
        out.push(HEX[(b >> 4) as usize]);
        out.push(HEX[(b & 15) as usize]);
    }
}

/// `{"id":..,"parent_id":..,"<label>":<name><extra>}` per row, joined by
/// commas, and how many rows were left out because the name did not open.
/// None: the key is not a key, or an id is not 16 bytes.
pub fn encode(key: &[u8], prefix: &[u8], label: &str, rows: &[Row]) -> Option<(Vec<u8>, usize)> {
    let key = OpenKey::new(key).ok()?;
    let size = rows.iter().map(|r| r.name.0.len() + r.extra.len() + 116);
    let mut out = Vec::with_capacity(size.sum());
    let mut skipped = 0;
    for row in rows {
        if row.id.len() != 16 || row.parent.is_some_and(|p| p.len() != 16) {
            return None;
        }
        let Some(name) = open_name(&key, prefix, row.id, row.bind, row.name) else {
            skipped += 1;
            continue;
        };
        if !out.is_empty() {
            out.push(b',');
        }
        out.extend_from_slice(b"{\"id\":\"");
        push_uuid(&mut out, row.id);
        out.extend_from_slice(b"\",\"parent_id\":");
        match row.parent {
            Some(p) => {
                out.push(b'"');
                push_uuid(&mut out, p);
                out.push(b'"');
            }
            None => out.extend_from_slice(b"null"),
        }
        out.extend_from_slice(b",\"");
        out.extend_from_slice(label.as_bytes());
        out.extend_from_slice(b"\":");
        serde_json::to_writer(&mut out, &name).ok()?;
        out.extend_from_slice(row.extra);
        out.push(b'}');
    }
    Some((out, skipped))
}
