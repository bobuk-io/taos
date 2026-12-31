# TaoS: rules for agents

TaoS is an end-to-end encrypted messenger: a broker (`Server/`, Rust and SQLite), a bot library (`Bot/`, Python), apps for Mac and
iPhone (`Client/TaoS`, Swift), Android (`Client/TaoAndroid`, Kotlin) and Windows (`Client/TaoWindows`, C#) with their
shared Rust core (`Client/tao-core`), the codes the apps scan (`Baukode/`), and Taps (`Taps/`, Python).
`CONTRIBUTING.md` has how to build and test each part and the rules of a change; read it first.

## This repository is public

- Everything here is written for strangers, in English: no names of anybody's servers, hosts, people or private projects, no
  paths of a home folder, no keys, tokens or `.env` contents. Examples use `chat.example.org`.
- Our own bundle ids and keys come from outside: `Client/TaoS/Config/Local.xcconfig` is never committed.

## Languages

- Code, comments, log lines, documents and commit messages are in English.
- Every text a person sees has an English source and **Russian and Ukrainian** translations, in all four apps and on the server's own
  pages (`Server/web`). Apple: `Localizable.xcstrings`; Android: `values-ru`, `values-uk`; Windows: `TaoText.cs`.

## The apps keep parity

A feature, a fix or a change of the protocol goes into the Mac, iPhone, Android and Windows apps, unless the task names one.
`docs/client.md` and `docs/client-ui.md` say how they behave; `docs/protocol.md` is the contract. Calls on Windows are switched off
until its media library works (`docs/windows-calls.md`).

Not wanted, so do not propose them: disappearing messages, and a password backup of the account.

## Checks

Run what the change touches; each part is independent.

| Part | In | Command |
| --- | --- | --- |
| Server | `Server` | `cargo test --locked && cargo clippy --locked --all-targets -- -D warnings` |
| Its pages and the codes | the root | `node --test Baukode/test/*.test.js Server/web/test/*.test.js` |
| Bot library | `Bot` | `uv run pytest` |
| Taps | `Taps` | `uv run --all-extras pytest && uv run --all-extras mypy` |
| Rust core | `Client/tao-core` | `cargo test --locked && cargo clippy --locked --all-targets -- -D warnings` |
| Android | `Client/TaoAndroid` | `./gradlew :buildSrc:test testDebugUnitTest compileDebugAndroidTestKotlin` |
| Mac and iPhone | the root | the `apple` job of `.github/workflows/ci.yml` |
| Windows | `Client/TaoWindows` | needs Windows: the `windows` job of `.github/workflows/ci.yml` |

Tests never use a real account, server, phone or Telegram. Never quit or replace the TaoS a person is using on the machine.

## Releases

A release is a task of its own, «Release TaoS <version>»: write `docs/releases/v<version>.md` (for the people who use the apps and run
servers; earlier ones show the form), run `scripts/prepare-release.sh <version>`, and nothing else. Only the deploy of `main` builds, signs and
publishes; a task never does. A version that is out is never built again, and the server is deployed from `main` with no new version.
