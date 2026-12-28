# Contributing

Thanks for helping out. This page is the practical part. The design docs under
[`docs/`](docs/) explain why things are the way they are.

## Setup

```sh
git clone https://github.com/joaodrp/controld-cli
cd controld-cli
cargo build
```

The toolchain and MSRV (1.85) come from `Cargo.toml`.

## Test gates

Every change must pass:

```sh
cargo test
cargo clippy --all-targets -- -D warnings
cargo fmt --check
```

`cargo test` never touches the network. Test layers and the fixture policy are in
[testing](docs/testing.md). New fixtures in `tests/fixtures/api/` must be sanitized (no
emails, device names, real domains, public IPs, or account PKs).

## The live suite

The opt-in live suite runs against the real API:

```sh
cp .env.example .env   # supplies CONTROLD_API_TOKEN
CONTROLD_LIVE_TESTS=1 cargo test --test live
```

> [!WARNING]
> Live tests confine their writes to a temporary `cdctl-test-*` profile they create and delete
> ([Live-test isolation](docs/testing.md#live-test-isolation)). Manual probes mutate whatever
> you point them at. A free trial account is the safe default.

## The API spec

Control D publish no downloadable OpenAPI spec, but every rendered docs page embeds its
reduced schema. [`scripts/fetch-spec.sh`](scripts/fetch-spec.sh) fetches all endpoint pages,
merges them deterministically, and asserts their shared metadata and overlapping definitions
agree:

```console
$ ./scripts/fetch-spec.sh
==> Fetching reference sidebar
==> Found 55 endpoint pages
==> Fetching all endpoint pages
==> Merging and cross-verifying embedded schemas
    merged 55 pages cleanly (sha256 8f4d6ae9d17bd54c)
    40 paths, 55 operations
==> Unchanged (matches docs/reference/controld-openapi.json)
```

The API is unversioned (*"[breaking changes can be introduced without
warning](https://docs.controld.com/reference/get-started)"*), so CI re-fetches and diffs weekly.
Where the spec came from and how far to trust it:
[spec-provenance](docs/reference/spec-provenance.md). Read
[hazards](docs/reference/hazards.md) before touching `src/api/` or any write path.

## Conventions

- [decisions](docs/decisions.md) is authoritative. Several decisions look wrong until you
  read the reasoning. Changing one needs the maintainer's explicit approval, recorded by
  amending that file.
- Commit messages and PR titles follow [Conventional Commits](https://www.conventionalcommits.org/).
- Two contracts are public API and semver-major to break: the exit codes and the stdout-is-data
  rule. [AGENTS](AGENTS.md) states both.

## Bug reports

Open an [issue](https://github.com/joaodrp/controld-cli/issues) with `cdctl --version`, the
command you ran, and if possible a `--debug` trace (the token is always redacted).
