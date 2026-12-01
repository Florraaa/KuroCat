# Vendored: ungive/mediaremote-adapter

- Upstream: https://github.com/ungive/mediaremote-adapter
- Commit: `9e9dcbe` (2026-11-27)
- License: BSD 3-Clause (`LICENSE`)
- Copied as-is: `LICENSE`, `README.md`, `CMakeLists.txt`, `bin/`, `include/`, `src/`. No local modifications.

Used by the macOS app to read the system Now Playing state (KuroCat's headphones
detection). `build.sh` compiles `MediaRemoteAdapter.framework` and
`MediaRemoteAdapterTestClient` from `src/` and bundles them with
`bin/mediaremote-adapter.pl` into `KuroCat.app/Contents/Resources/MediaRemoteAdapter/`.

To update: replace these files with a newer upstream checkout, update the commit above,
and re-test with `perl bin/mediaremote-adapter.pl <framework> <test-client> test`.
