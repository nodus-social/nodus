# Nodus

A recommendation engine for Mastodon — people to follow, derived from what
similar people already follow, like and reply to — plus a web client that shows
them in a **Feed** tab next to the timelines.

This repository is the **superproject**: it holds the dev environment and pins every
project that makes up the system.

| Submodule | Repository | What it is |
| --- | --- | --- |
| `sdk/` | `nodus-sdk` | Nodus-first client SDK: canonical HTTP/WS/SSE transport (`nodus-protocol`), thin Mastodon/Misskey adapters (`default = ["mastodon", "misskey"]`), and client state machine (`AppState`, `Command`, `LinkedChunk`, `SendQueue`, `SyncService`). |
| `server-sdk/` | `nodus-server-sdk` | Server-side protocol SDK: ActivityPub core, opt-in reader, federation, implementation extensions and service auth. |
| `recommender/` | `nodus-recommender` | Recommendation engine, background sync worker, API, database migrations. |
| `web/` | `nodus-web` | Leptos SSR/CSR web client over `nodus-protocol`. Renders SDK state; owns no Mastodon or scoring logic. |
| `nodus-backend/` | `nodus-backend` | The Nodus server API and storage layer. |

The boundary is deliberate: the recommender computes rankings and never renders; the
web client renders and never scores; the client SDK sits between them and is the only
place that knows what client state looks like; the server SDK owns protocol work that
never runs in a client. See
[`sdk/docs/`](sdk/docs/README.md) (start with
[02-architecture.md](sdk/docs/02-architecture.md)) and
[`web/docs/02-architecture.md`](web/docs/02-architecture.md).

## Layout

```text
nodus/
├── .devcontainer/        Rust stable, wasm32 target, trunk, Docker CLI
├── .gitmodules           sdk, server-sdk, recommender, web, nodus-backend
├── deploy/               AIO and release scripts, production Caddy site
├── integration/          the tested lab: compose, Caddy, Playwright e2e, CI
├── sdk/                  crates/{shared,client-core,mastodon,misskey,nodus,client-sdk,runtime,state,discovery,persist}
│   └── docs/             README, 01-scope … 06-crates, parity-mastodon
├── server-sdk/           crates/{activitypub-core,activitypub-client,activitypub,federation,extensions/{mastodon,misskey,nodus},service,server}
├── recommender/
│   ├── compose.yml       Postgres 17 + pgvector
│   ├── crates/           {core,store,calculator,feeds,cache,net}
│   ├── services/         {calculator,feeds,eval}
│   └── docs/             README, 01-vision … 13-evaluation, decisions
├── nodus-backend/
│   ├── crates/           {core,store,api,feed,media,scan,prune,calc,federation,...}
│   ├── services/         {api,calc,docs,feed,media,nodus,propagator,prune,scan}
│   └── docs/             00-scope … 19-library, entrypoints
└── web/
    ├── Trunk.toml
    ├── crates/           {ui,pages,route,shell,editor,web-client,web-server,web-shared}
    ├── e2e/              Playwright specs and baselines
    └── docs/             README, 01-scope … 15-hig-conformance
```

## Getting started

```bash
git clone --recurse-submodules https://github.com/nodus-social/nodus.git
cd nodus
code .          # reopen in the devcontainer; Postgres and the Rust toolchain come up with it
```

If you cloned without submodules:

```bash
git submodule update --init --recursive
```

Then run the integration lab, or use the host-side loop for day-to-day work:

```bash
# full stack: build the pinned images, start them, seed and run the browser suites
integration/scripts/build.sh
integration/scripts/up.sh
integration/scripts/seed.sh

# host loop: Postgres + Valkey in containers, nodus roles and trunk serve on the host
integration/scripts/dev.sh infra
integration/scripts/dev.sh api
integration/scripts/dev.sh web           # http://localhost:3301, proxies /api to the API
```

For a one-host deployment, the Nextcloud-AIO-style installer lives in
[`nodus-social/nodus-aio`](https://github.com/nodus-social/nodus-aio): its master
container orchestrates the published backend and web images as sibling containers behind
one Caddy ingress.
See [`integration/README.md`](integration/README.md) and
[`integration/docs/dev-loop.md`](integration/docs/dev-loop.md).

## Documentation

Documentation comes before code in this project, and it is split the same way the
repositories are:

- **Backend / system design** — [`recommender/docs/`](recommender/docs/README.md): vision,
  architecture, data model, ingestion, similarity, ranking, API, privacy,
  operations, roadmap, decisions.
- **Client** — [`web/docs/`](web/docs/README.md): scope and parity targets,
  architecture, data layer, UI, quality budgets.
- **SDK** — [`sdk/docs/`](sdk/docs/README.md): scope, architecture and the client
  state model, contract versioning, roadmap; [`sdk/README.md`](sdk/README.md) is the
  crate overview.

The contract between the sides is versioned; see
[`sdk/docs/03-contract.md`](sdk/docs/03-contract.md) § Version semantics.

## Contributor & Agent Guide

See [`AGENTS.md`](AGENTS.md) for repository boundaries, Rust edition notes,
deployment guardrails, and the strict CI policy (`warnings = "deny"`,
`RUSTFLAGS=-D warnings`, `cargo fmt --all -- --check`, and
`cargo clippy -- -D warnings` enforced across all repositories).

## Status

Implemented and deployed. The backend, recommendation engine, web client and both
SDKs serve a real instance behind Caddy; releases are recorded under
[`deploy/releases/`](deploy/releases/), newest
[`2026-12-04`](deploy/releases/2026-12-04.md). The integration lab builds the
pinned commits and runs the Playwright suites against those images.

## License

AGPL-3.0-or-later. See [`LICENSE`](LICENSE). A network service whose value is
improved by user-contributed code should stay open to those users; AGPL also
matches Mastodon itself, which keeps licensing of derived clients unambiguous.

## Naming and trademarks

Nodus is not affiliated with, endorsed by, or sponsored by Mastodon GmbH.
"Mastodon" is a trademark of Mastodon GmbH and is used here only to describe
compatibility — the mark never appears in the project, repository, crate or
binary names, and no Mastodon artwork is used. The rules we follow, and the
checklist for anything new, are in
[`recommender/docs/11-trademark.md`](recommender/docs/11-trademark.md).
