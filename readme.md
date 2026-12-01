# github-workflows

The shared CI of the `dlepaux/*` repos, in two halves:

- **[.github/workflows/](.github/workflows/)**: reusable GitHub Actions workflows (`release`, `docker-build-push*`, `deploy`, `rust-service`, `rust-crate`), called with `uses: dlepaux/github-workflows/.github/workflows/<name>.yml@main` by the repos still on GitHub. Each workflow's `on.workflow_call` block is its interface: inputs, outputs and secrets.
- **[forgejo/](forgejo/)**: renderers for the forge, which cannot share a workflow between repos, so each repo commits a generated copy. `render.py` renders the Rust crates listed in `crates.tsv` from `rust-crate.yml`; `render_repo.py` renders the repos in `repos.yml`, each by its family, holding only what differs per repo.

## Rules that bite

- **A rendered repo's `.forgejo/workflows/` is never edited by hand.** Change `repos.yml` or the renderer, then re-render. A hand copy drifts (HL-711).
- Re-render after any change: `forgejo/sync.sh <clones-dir>` after `rust-crate.yml` changes (the forge's crate CI must run what GitHub runs), `forgejo/sync-repos.sh <clones-dir>` after `repos.yml`, `render_repo.py` or `deploy.yml`'s webhook step. `--check` exits 1 on any drift.
- A key `render_repo.py` does not know fails the render rather than being dropped.
- `deploy.yml` POSTs a deploy once and retries only a POST that never reached the webhook: a second POST would run the deploy again.
- `docker-build-push.yml` uses a per-job `DOCKER_CONFIG` on the shared self-hosted runners, so one repo's registry token never reaches another's job.
- The Rust workflows use per-ref concurrency and queue on the same ref, since the persistent `CARGO_TARGET_DIR` is per repo.
- Library crates under `rust-crate.yml` get no Postgres: a test that needs one belongs in the calling service.

## Tests

Each `tests/<name>/run.sh` is a bash suite (Python 3 with `pyyaml`), run in CI by the `test-*.yml` workflows:

```sh
for t in tests/*/run.sh; do bash "$t" || echo "FAIL $t"; done
```
