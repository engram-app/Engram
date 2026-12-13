//! Each shard writer's Tantivy indexing budget: worker threads and the heap
//! they share (`KW_WRITER_THREADS`, `KW_WRITER_HEAP_MB`). The heap is the
//! writer's total, split evenly over its threads, as Tantivy's
//! `writer_with_num_threads` takes it. A segment writer (and its arena) only
//! exists while a writer holds uncommitted docs, and the feed loop commits
//! each shard right after applying it, so an idle open writer holds no arena.

/// Tantivy's floor per indexing thread (`MEMORY_BUDGET_NUM_BYTES_MIN`, 15 MB
/// in tantivy 0.27; not exported). `tantivy_floor_matches` pins it.
pub const MIN_BYTES_PER_THREAD: usize = 15_000_000;
/// Tantivy's ceiling per thread (`MEMORY_BUDGET_NUM_BYTES_MAX`), exclusive.
pub const MAX_BYTES_PER_THREAD: usize = u32::MAX as usize - 1_000_000;
/// Tantivy's own cap on indexing threads (`MAX_NUM_THREAD`).
pub const MAX_THREADS: usize = 8;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WriterBudget {
    pub threads: usize,
    pub heap_bytes: usize,
}

impl WriterBudget {
    /// One thread, 50 MiB: sized for a 1 GiB host where the whole process
    /// gets about 150 MiB and the rest is page cache for the index.
    pub const DEFAULT: WriterBudget = WriterBudget {
        threads: 1,
        heap_bytes: 50 << 20,
    };

    /// From the raw env values (`None` = unset, the default). An error names
    /// the variable and the bound, so a bad value refuses to boot instead of
    /// failing the first writer open.
    pub fn parse(threads: Option<&str>, heap_mb: Option<&str>) -> Result<WriterBudget, String> {
        let num = |var: &str, v: &str| {
            v.trim()
                .parse::<usize>()
                .map_err(|_| format!("{var} must be a whole number, got {v:?}"))
        };
        let threads = match threads {
            None => Self::DEFAULT.threads,
            Some(v) => num("KW_WRITER_THREADS", v)?,
        };
        if !(1..=MAX_THREADS).contains(&threads) {
            return Err(format!(
                "KW_WRITER_THREADS must be 1 to {MAX_THREADS}, got {threads}"
            ));
        }
        let heap_bytes = match heap_mb {
            None => Self::DEFAULT.heap_bytes,
            Some(v) => num("KW_WRITER_HEAP_MB", v)?
                .checked_mul(1 << 20)
                .ok_or("KW_WRITER_HEAP_MB is too large")?,
        };
        let per_thread = heap_bytes / threads;
        if per_thread < MIN_BYTES_PER_THREAD {
            return Err(format!(
                "KW_WRITER_HEAP_MB over KW_WRITER_THREADS must be at least \
                 {MIN_BYTES_PER_THREAD} bytes per thread (Tantivy's floor), got {per_thread}"
            ));
        }
        if per_thread >= MAX_BYTES_PER_THREAD {
            return Err(format!(
                "KW_WRITER_HEAP_MB over KW_WRITER_THREADS must stay under \
                 {MAX_BYTES_PER_THREAD} bytes per thread, got {per_thread}"
            ));
        }
        Ok(WriterBudget {
            threads,
            heap_bytes,
        })
    }

    /// The smallest budget Tantivy accepts: one thread at its floor. Tests.
    #[cfg(test)]
    pub const MIN: WriterBudget = WriterBudget {
        threads: 1,
        heap_bytes: MIN_BYTES_PER_THREAD,
    };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unset_is_one_thread_50_mib() {
        assert_eq!(WriterBudget::parse(None, None), Ok(WriterBudget::DEFAULT));
        assert_eq!(WriterBudget::DEFAULT.threads, 1);
        assert_eq!(WriterBudget::DEFAULT.heap_bytes, 50 << 20);
    }

    #[test]
    fn parses_threads_and_heap() {
        let b = WriterBudget::parse(Some("2"), Some(" 64 ")).unwrap();
        assert_eq!(
            b,
            WriterBudget {
                threads: 2,
                heap_bytes: 64 << 20
            }
        );
    }

    #[test]
    fn enforces_tantivys_floor_per_thread() {
        // 15 MiB on one thread clears the 15 MB floor; split over two it does not.
        assert!(WriterBudget::parse(Some("1"), Some("15")).is_ok());
        let e = WriterBudget::parse(Some("2"), Some("15")).unwrap_err();
        assert!(e.contains("per thread"), "{e}");
        // 14 MiB (14.68 MB) is under the floor even on one thread.
        assert!(WriterBudget::parse(None, Some("14")).is_err());
        assert!(WriterBudget::parse(None, Some("0")).is_err());
        // The 50 MiB default holds three threads, not four.
        assert!(WriterBudget::parse(Some("3"), None).is_ok());
        assert!(WriterBudget::parse(Some("4"), None).is_err());
    }

    #[test]
    fn bounds_threads_and_the_ceiling() {
        for bad in ["0", "9", "-1", "two", ""] {
            let e = WriterBudget::parse(Some(bad), Some("1000")).unwrap_err();
            assert!(e.contains("KW_WRITER_THREADS"), "{bad}: {e}");
        }
        assert!(WriterBudget::parse(Some("8"), Some("1000")).is_ok());
        let e = WriterBudget::parse(None, Some("4096")).unwrap_err();
        assert!(e.contains("under"), "{e}");
        let e = WriterBudget::parse(None, Some("lots")).unwrap_err();
        assert!(e.contains("KW_WRITER_HEAP_MB"), "{e}");
        assert!(WriterBudget::parse(None, Some(&usize::MAX.to_string())).is_err());
    }

    /// The mirrored floor is Tantivy's: it opens a writer at exactly the
    /// floor and refuses one byte under it. Fails if a Tantivy bump moves it.
    #[test]
    fn tantivy_floor_matches() {
        let mut sb = tantivy::schema::Schema::builder();
        sb.add_u64_field("n", tantivy::schema::INDEXED);
        let index = tantivy::Index::create_in_ram(sb.build());
        let at =
            index.writer_with_num_threads::<tantivy::TantivyDocument>(2, 2 * MIN_BYTES_PER_THREAD);
        assert!(at.is_ok());
        drop(at);
        let under =
            index.writer_with_num_threads::<tantivy::TantivyDocument>(1, MIN_BYTES_PER_THREAD - 1);
        assert!(under.is_err());
    }
}
