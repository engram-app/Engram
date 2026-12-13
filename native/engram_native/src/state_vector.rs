//! The head marker of a Yjs state vector: sha256 of the vector re-encoded
//! with its clients in ascending order, url-safe base64 without padding.
//!
//! Why sorted: yrs encodes a state vector by iterating its `HashMap`, and
//! colliding client ids land in insertion order, so ONE state encodes to
//! different bytes depending on the order its updates were applied (see
//! `doc_order_changes_yrs_bytes_not_the_head` below). Hashing those bytes
//! made the head depend on replay order, and a client's vector (Yjs JS
//! writes its own order) could never be compared to it. Sorted, the head is
//! a function of the state alone: `CrdtTransport.head_marker/1` and the
//! delete fast path (`Notes.check_delete_base`) both hash through here.
//!
//! Strict: a vector that does not decode exactly (truncated, trailing bytes,
//! a client twice) has no head, so nothing is ever equal to it. Zero clocks
//! are dropped (a client with nothing seen is no client).

use base64::Engine;
use sha2::{Digest, Sha256};
use yrs::encoding::read::{Cursor, Read};
use yrs::encoding::write::Write;

/// `(client, clock)` pairs of a v1 state vector, ascending by client, zero
/// clocks dropped. `None` unless `sv` is exactly one well-formed vector.
pub fn sorted_entries(sv: &[u8]) -> Option<Vec<(u64, u32)>> {
    // A count the input cannot back is refused before anything is allocated
    // for it (the one rule for that: `yjs_bounds::sv_ok`).
    if !crate::yjs_bounds::sv_ok(sv) {
        return None;
    }
    let mut cur = Cursor::new(sv);
    let len: u64 = cur.read_var().ok()?;
    let mut entries = Vec::with_capacity(len as usize);
    for _ in 0..len {
        let client: u64 = cur.read_var().ok()?;
        let clock: u32 = cur.read_var().ok()?;
        if clock > 0 {
            entries.push((client, clock));
        }
    }
    if cur.has_content() {
        return None;
    }
    entries.sort_unstable_by_key(|&(client, _)| client);
    if entries.windows(2).any(|w| w[0].0 == w[1].0) {
        return None;
    }
    Some(entries)
}

/// The head marker of `sv` (see the module doc), `None` when it does not
/// decode.
pub fn head(sv: &[u8]) -> Option<String> {
    let entries = sorted_entries(sv)?;
    let mut buf: Vec<u8> = Vec::with_capacity(1 + entries.len() * 8);
    buf.write_var(entries.len() as u64);
    for (client, clock) in entries {
        buf.write_var(client);
        buf.write_var(clock);
    }
    Some(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(&buf)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use yrs::updates::decoder::Decode;
    use yrs::updates::encoder::Encode;
    use yrs::{Doc, ReadTxn, StateVector, Text, Transact, Update};

    fn edit(client: u64) -> Vec<u8> {
        let doc = Doc::with_client_id(client);
        let text = doc.get_or_insert_text("t");
        text.insert(&mut doc.transact_mut(), 0, &format!("x{client}"));
        let txn = doc.transact();
        txn.encode_state_as_update_v1(&StateVector::default())
    }

    fn sv_after(order: &[u64]) -> Vec<u8> {
        let doc = Doc::new();
        for &c in order {
            let u = Update::decode_v1(&edit(c)).unwrap();
            doc.transact_mut().apply_update(u).unwrap();
        }
        let txn = doc.transact();
        txn.state_vector().encode_v1()
    }

    // 1, 9, 17 and 25 share their low bits, so they collide in a small table
    // and keep their insertion order there.
    const CLIENTS: [u64; 4] = [1, 9, 17, 25];

    #[test]
    fn doc_order_changes_yrs_bytes_not_the_head() {
        let fwd = sv_after(&CLIENTS);
        let mut rev_order = CLIENTS;
        rev_order.reverse();
        let rev = sv_after(&rev_order);
        // The premise: yrs's own bytes depend on the apply order.
        assert_ne!(fwd, rev);
        assert_eq!(head(&fwd), head(&rev));
        assert!(head(&fwd).is_some());
    }

    #[test]
    fn every_insertion_order_gives_one_head() {
        let want = head(&sv_after(&CLIENTS)).unwrap();
        for order in [[9, 1, 25, 17], [17, 25, 1, 9], [25, 1, 9, 17]] {
            assert_eq!(head(&sv_after(&order)).unwrap(), want);
        }
    }

    #[test]
    fn a_different_state_has_a_different_head() {
        assert_ne!(head(&sv_after(&[1, 9])), head(&sv_after(&[1, 9, 17])));
    }

    #[test]
    fn a_one_client_vector_hashes_its_own_bytes() {
        let sv = sv_after(&[7]);
        let want = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(&sv));
        assert_eq!(head(&sv).unwrap(), want);
    }

    #[test]
    fn zero_clocks_are_no_client() {
        // {1: 2} and {1: 2, 5: 0}
        assert_eq!(head(&[1, 1, 2]), head(&[2, 1, 2, 5, 0]));
    }

    #[test]
    fn malformed_vectors_have_no_head() {
        assert_eq!(head(&[]), None); // no count
        assert_eq!(head(&[2, 1, 2]), None); // truncated
        assert_eq!(head(&[1, 1, 2, 9]), None); // trailing byte
        assert_eq!(head(&[2, 1, 2, 1, 3]), None); // client twice
                                                  // A count of 2^32 backed by 2 bytes: refused before any allocation.
        assert_eq!(head(&[0x80, 0x80, 0x80, 0x80, 0x10, 1, 2]), None);
    }

    // Golden heads, computed outside yrs (sha256 of the sorted lib0 varints,
    // url-safe base64). `notes.crdt_head` stores these, so the same string
    // on yrs 0.25 and 0.28 is what lets a release roll back without every
    // stored head going stale.

    #[test]
    fn heads_match_the_golden_values() {
        // {2^40 + 5: 16, 3_000_000_000: 9, 7: 3}, unsorted on the wire.
        let mixed = [
            3, 0x85, 0x80, 0x80, 0x80, 0x80, 0x20, 16, 0x80, 0xbc, 0xc1, 0x96, 0x0b, 9, 7, 3,
        ];
        assert_eq!(
            head(&mixed).unwrap(),
            "3yOD59Ni5XlwMS2M9euWmTOMfyRIQmtU4t-eUV7HMdg"
        );
        // Yjs 13.6.33's own vector for the 53-bit client's doc.
        let yjs = [0x01, 0x85, 0x80, 0x80, 0x80, 0x80, 0x20, 0x10];
        assert_eq!(
            head(&yjs).unwrap(),
            "xTQRAJI0_S82VQG3xqYxH_5mT2nzsKydDFzMi1eio7A"
        );
    }

    #[test]
    fn the_empty_vector_has_a_head() {
        assert!(head(&[0]).is_some());
    }
}
