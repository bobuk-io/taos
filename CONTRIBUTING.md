# Contributing

Issues and pull requests are welcome. For a larger change, open an issue first, so that nobody writes for nothing.

## Building and testing

The broker needs a stable Rust (the oldest that works is `rust-version` in `Server/Cargo.toml`) and a C
compiler:

```bash
cd Server
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
```

The codes the apps scan (`Baukode/`) and the small copy of their encoder in the broker's pages need only Node.js;
with ImageMagick 7 the pictures are read too:

```bash
node --test Baukode/test/*.test.js Server/web/test/*.test.js
```

The bot library needs Python 3.12 and [uv](https://docs.astral.sh/uv/):

```bash
cd Bot
uv run pytest
```

Tests against a real broker are skipped until there is a build of it (`cargo build` in `Server`).

Taps needs Python 3.11 and uv. Its tests use a fake Telegram and a fake phone, so they run on a Mac too, and nothing is
signed in or called:

```bash
cd Taps
uv sync --all-extras
uv run pytest
uv run mypy
```

The apps have their own instructions: [Apple](Client/TaoS/README.md), [Android](Client/TaoAndroid/README.md),
[Windows](Client/TaoWindows/README.md). The Rust core under the Android and Windows ones:

```bash
cd Client/tao-core
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
```

Run a broker for yourself with an empty database in the current directory:

```bash
cd Server
TAO_ADMIN_TOKEN=$(openssl rand -hex 32) cargo run
```

## Making a change

- `docs/protocol.md` is the contract. A change of what goes over the wire changes it in the same pull
  request, and older clients must keep working: add an optional field or a capability, do not change the
  meaning of what exists.
- A database change is a new file in `Server/sql/migrations/` and a new number in
  `Server/sql/runtime/set_user_version.sql`. Existing migrations are never edited.
- Fixing a bug comes with a test that fails without the fix.
- Text people see is in English, Russian and Ukrainian, in every app.
- The same rule is often written three times, in Swift, Rust and Python. The test vectors
  (`Bot/tests/*_vectors.json` and their copies in the apps; `Baukode/shared` for the codes on the screen) keep the
  three together: change them together.
- Code, comments and commit messages are in English. The code is not formatted with `rustfmt`; follow the
  file you are in.

## Releases

The server and the Mac, Android and Windows apps have one version, in `version.env`. A release is a change of its own: it writes
`docs/releases/v<version>.md` and runs `scripts/prepare-release.sh <version>`, which raises the version in every file that has it. When it is on
`main`, a maintainer's machine builds, signs and publishes the apps under Releases with those notes; the tag `v<version>`
gives the server's image the same version.

What you contribute is under the same licence as the project, [MIT](LICENSE).
