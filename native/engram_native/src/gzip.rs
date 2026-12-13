//! gzip for large HTTP replies (`EngramWeb.Plugs.GzipLarge`). OTP's
//! `:zlib.gzip/1` was 9% of web CPU (#2020); zlib-rs at a low level does the
//! same job for a fraction of it; replies over 16 KiB go dirty (`sized`).

use flate2::{write::GzEncoder, Compression};
use std::io::Write;

/// Chosen from `bench/gzip_reply.exs` (docs/context/native-nifs.md, "Reply
/// gzip").
pub const LEVEL: u32 = 4;

pub fn gzip(input: &[u8], level: u32) -> Vec<u8> {
    // JSON text shrinks to under half: one allocation in the common case.
    let out = Vec::with_capacity(input.len() / 2 + 64);
    let mut enc = GzEncoder::new(out, Compression::new(level));
    enc.write_all(input).expect("writing to a Vec cannot fail");
    enc.finish().expect("writing to a Vec cannot fail")
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::read::GzDecoder;
    use std::io::Read;

    /// Note-shaped JSON with no two lines alike.
    fn sample(bytes: usize) -> Vec<u8> {
        let mut s = String::new();
        let mut i = 0u64;
        while s.len() < bytes {
            let h = i.wrapping_mul(0x9E37_79B9_7F4A_7C15);
            s.push_str(&format!(
                "{{\"path\":\"Notes/{h:x}.md\",\"content\":\"## Item {i}\\n- [[Link {}]] #tag\\n\"}},",
                h % 997
            ));
            i += 1;
        }
        s.into_bytes()
    }

    #[test]
    fn round_trips() {
        for input in [Vec::new(), b"a".to_vec(), sample(200_000)] {
            let mut back = Vec::new();
            GzDecoder::new(&gzip(&input, LEVEL)[..])
                .read_to_end(&mut back)
                .unwrap();
            assert_eq!(back, input);
        }
    }

    /// Release throughput and ratio per level; CI's Rust step prints it.
    #[test]
    #[ignore = "bench"]
    fn gzip_bench() {
        let input = sample(1 << 20);
        for level in [1, 4, 6] {
            let start = std::time::Instant::now();
            let mut out = 0;
            for _ in 0..20 {
                out = std::hint::black_box(gzip(&input, level)).len();
            }
            println!(
                "gzip level {level}: {:?} per MiB, {} -> {out} bytes",
                start.elapsed() / 20,
                input.len()
            );
        }
    }
}
