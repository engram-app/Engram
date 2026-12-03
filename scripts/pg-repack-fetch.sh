#!/bin/sh
# The ONE pin of pg_repack for Engram (Engram.Release.NotesRepack): the PGDG
# Debian bookworm build of 1.5.3 for PostgreSQL 18, by version and sha256.
# Prod RDS offers extension 1.5.3, and pg_repack refuses a client whose version
# differs from the extension's, so the client and the CI server extension both
# come from this one file. Bump the version and both hashes together, and only
# when RDS offers the new extension version.
#
#   pg-repack-fetch.sh client DIR   the `pg_repack` binary into DIR (needs libpq5 at runtime)
#   pg-repack-fetch.sh server       the server extension into the local PostgreSQL 18
#                                   (the CI Postgres image only; RDS ships its own)
#
# The package is unpacked, not installed: its Depends (postgresql-18 >> 18.7)
# would pull or upgrade a server. The client needs only libc and libpq5
# (`Depends: libpq5 >= 9.0`); its libpq calls all exist since 9.x.
# Needs curl, sha256sum, dpkg-deb, tar. Arch from TARGETARCH, else dpkg.
set -eu

DEB=postgresql-18-repack_1.5.3-3.pgdg12+1
VERSION=1.5.3
arch="${TARGETARCH:-$(dpkg --print-architecture)}"
case "$arch" in
  amd64) sum=c473750cc84981e7740768e7cf130cdc1510f1e8df9c41d154507b5dd9b9b594 ;;
  arm64) sum=124aa4fd7fb8415e1bd5b24530c59c3dac7f6d801fa892bb43b72d516012bd7c ;;
  *) echo "pg-repack-fetch: no pinned pg_repack for $arch" >&2; exit 1 ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/r.deb" \
  "https://apt.postgresql.org/pub/repos/apt/pool/main/p/pg-repack/$(echo "$DEB" | sed 's/+/%2B/')_${arch}.deb"
echo "$sum  $tmp/r.deb" | sha256sum -c -

case "${1:-}" in
  client)
    dest="${2:?usage: pg-repack-fetch.sh client DIR}"
    dpkg-deb --fsys-tarfile "$tmp/r.deb" | tar -xO ./usr/lib/postgresql/18/bin/pg_repack > "$dest/pg_repack"
    chmod 0755 "$dest/pg_repack"
    ;;
  server)
    # The .so and the extension's control/SQL files, where PGDG puts them.
    dpkg-deb --fsys-tarfile "$tmp/r.deb" | tar -x -C / --wildcards \
      './usr/lib/postgresql/18/lib/*' './usr/share/postgresql/18/extension/*'
    ;;
  *)
    echo "usage: pg-repack-fetch.sh client DIR | server" >&2; exit 2 ;;
esac
echo "pg-repack-fetch: $1 $VERSION ($arch)"
