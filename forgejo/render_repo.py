#!/usr/bin/env python3
"""Render a flipped repo's forge workflow from forgejo/repos.yml (HL-508, HL-711).

The forge cannot share a workflow between repos, as render.py explains, so each repo commits its
own copy. A copy written by hand drifts: seven of them checked out the branch tip instead of the
pushed commit, so a later job could publish what an earlier one never tested (HL-711). So the
parts repos share live here once, and repos.yml holds only what differs: a repo's gates, its env
and its deploy target. A key this script does not know fails the render instead of being dropped.

Families:
  service  gates, then semantic-release, the image on a release, a weekly image rebuild, and
           optionally the deploy webhook. With multi_arch, each image is built natively per
           architecture and merged into one manifest, and image_smoke runs against a release's
           manifest on each architecture's own hardware
  package  gates, then semantic-release, which publishes the package
  image    gates, then the repo's own build script, publishing from main: no release and no rebuild.
           With release_test, its deploy is a test of the image it pushed, whose service ships a green one
  lint     the fleet repos' loopback-binding check
  verify   gates and nothing after them
  pages    one job that builds a static site, and on main uploads it to the edge and proves it serves

service, image and images push to GHCR, or with `registry: forge` to the forge's registry (HL-696,
HL-843), where only a run on main reads the push token.

A service is written as three files, one per kind of trigger (SERVICE_FILES, HL-798). Forgejo
evaluates a job's `if:` only in a runner (services/actions/job_emitter.go, v15.0.11), so a job whose
condition names another event still held a runner and a cap slot to skip itself: 28% of the forge's
jobs did that. Split by trigger, each file carries only the jobs its events can run, and a job past a
red or skipped need with no `if:` is skipped by the server without a runner. Every file is the same
render, service_workflow(), for its own events; with every event it is the one workflow these
families were written as, which is what tests/forgejo-repo-render reasons about.

Usage:
  render_repo.py --list               # print each "<repo> <workflow file>", one line per file
  render_repo.py --check-forge-script <path>   # exit 1 naming each way a forge build script breaks its contract
  render_repo.py --check-latest <path>         # exit 1 if a GHCR build script moves :latest itself (HL-1221)
  render_repo.py <repo> <file>        # print that workflow
  RENDER_REF=<ref> overrides the ref deploy.yml is read at (default v1).
"""
import os
import re
import subprocess
import sys

import yaml

import schedule
from render import CHECKOUT, GIT_AUTH, RELEASE_CHECKOUT, BlockDumper, RenderError

HERE = os.path.dirname(os.path.abspath(__file__))
SEMANTIC_RELEASE = "node /usr/local/lib/ci-toolchain/semantic-release/forge-release.mjs"
BUILD_IMAGE = ".forgejo/build-image.sh"
# large is a heavy job on the bigger reservation (docs/ci-capacity.md in homelab): arm64 only, and only
# for a repo measured past lean's, as its own label is what routes it to that Nomad job. sized is a heavy
# job that keeps a Pi 5's cores to itself (about 3.4 of 4, HL-1066): arm64 only, one per runner, and
# srv-core refuses it, so two of them never share three CI cores (HL-1225). browser is a heavy job on the
# clients that carry a browser's system libraries (HL-927), which srv-core and srv-apps refuse (HL-974).
# sized-any is sized on either arch (HL-1257): its label names no arch, so it runs on the Pis' sized
# runners first and overflows to srv-compute's x64 when both hold one. Only a gate whose work passes on
# both arches may take it, and homelab binds the label to the repos that opted in.
# heavy-any is lean heavy on either arch (HL-1404), under the same two rules: srv-runner-4's x64 first, then
# the Pis and srv-core, never srv-compute.
CLASSES = ("heavy", "medium", "large", "sized", "browser", "sized-any", "heavy-any")
ARCHLESS_CLASSES = ("sized-any", "heavy-any")
GATE_REQUIRED = {"class", "timeout", "steps"}
GATE_KEYS = GATE_REQUIRED | {"env"}
FAMILY_KEYS = {
    "service": {"family", "gates", "image_timeout", "image_env", "deploy_url", "multi_arch", "image_smoke", "site",
                "image_arch", "image_on_every_push", "deploy_rebuild", "registry", "release_push", "evals_trigger"},
    "package": {"family", "gates", "release_install", "release_install_env", "release_env", "release_push"},
    "image": {"family", "gates", "note", "image_timeout", "image_on_pull_request", "deploy_url", "registry",
              "side_images", "release_test"},
    "images": {"family", "gates", "note", "images", "deploy_url", "registry", "release_push"},
    "tag-release": {"family", "gates", "note", "release_script", "release_timeout"},
    "lint": {"family", "sources_lock_trigger"},
    "verify": {"family", "gates", "note", "sources_lock_trigger"},
    "pages": {"family", "gates", "note", "site_dir", "served"},
}
ALWAYS_PRESENT = {
    "service": {"family", "image_timeout"},
    "package": {"family", "gates"},
    "image": {"family", "gates", "note", "image_timeout"},
    "images": {"family", "gates", "note", "images", "deploy_url"},
    "tag-release": {"family", "gates", "note", "release_script", "release_timeout"},
    "lint": {"family"},
    "verify": {"family", "gates", "note"},
    "pages": {"family", "gates", "note", "site_dir", "served"},
}
# A service's files are SERVICE_FILES'.
WORKFLOW_FILE = {
    "package": "ci.yml",
    "image": "ci.yml",
    "images": "ci.yml",
    "tag-release": "ci.yml",
    "lint": "loopback-bindings-lint.yml",
    "verify": "ci.yml",
    "pages": "pages.yml",
}

# A service's events, in the order its single workflow listed them, and the files they are split into.
# A pull request's required check is named "<workflow name> / <job> (<event>)" (the forge's
# protected_branch rows), and every file keeps the name CI/CD, so the split renames no check.
# ci.yml stays the push's file, so the run history a push links to keeps its name.
SERVICE_EVENTS = ("push", "pull_request", "workflow_dispatch", "schedule")
SERVICE_FILES = {
    "ci.yml": ("push",),
    "pull-request.yml": ("pull_request",),
    "rebuild.yml": ("workflow_dispatch", "schedule"),
}

# A pull request's run is the green check Renovate's automerge waits for (HL-130). The lint family
# stays off it on purpose: the srv-* host repos are held to a human's merge by having no check.
GATED_TRIGGERS = {
    "push": {"branches": ["main"]},
    "pull_request": {"branches": ["main"]},
    "workflow_dispatch": {},
}

# GitHub's default for a `run:` step with no `shell:`, which these families' scripts were written
# against: forgejo-runner would add pipefail (render.py's shell-default).
RUN_DEFAULTS = {"run": {"shell": "bash -e {0}"}}
# A pull request's ref is refs/pull/N/head, so a build there cannot publish by mistake. It is no
# boundary: a run takes the workflow from the pull request's head, and only the owner and Renovate push.
ON_MAIN = "github.ref == 'refs/heads/main'"
# A dispatch names any branch, and a rebuild moves :latest and deploys, so it is held to main (HL-747).
# A schedule is not: it only fires on the default branch, and Forgejo gives it the ref bare, `main`,
# so ON_MAIN would silently skip every weekly rebuild.
REBUILD_EVENTS = f"github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' && {ON_MAIN})"
TAG_PUSH = "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')"
EDGE = "static-sites@82.112.240.209"
# The pinned checkout is 50 commits deep. VitePress dates a page, and its sitemap entry, from the
# commit that last touched it, so past that depth the boundary commit's date moves with every push.
# A huge depth rather than --unshallow, which refuses a repo that fits in 50 commits.
FULL_HISTORY_STEP = {
    "name": "Fetch the whole history (plain git)",
    "env": {**GIT_AUTH, "REPO_URL": CHECKOUT["env"]["REPO_URL"], "REF": CHECKOUT["env"]["REF"]},
    "run": 'git fetch -q --depth=2147483647 "$REPO_URL" "+$REF:refs/remotes/origin/ref"\n',
}
OPENSCAD_VERSION = "2026.04.26"
# sha256 of OpenSCAD-2026.04.26-WebAssembly-node.zip, read 2026-10-30; bump both together.
OPENSCAD_SHA256 = "cffe65689337f0ed16b3577545c53372ac556fe6e0ab582d481670602e39bfe8"
OPENSCAD_ENV = {"OPENSCAD_VERSION": OPENSCAD_VERSION, "OPENSCAD_SHA256": OPENSCAD_SHA256}
# The forge's runners are arm64 and OpenSCAD ships no aarch64 snapshot, hence the WebAssembly build,
# into the job's own workspace, which the runner discards.
OPENSCAD_STEP = {
    "name": "Install OpenSCAD (WebAssembly)",
    "run": (
        "set -euo pipefail\n"
        'dir="$PWD/.openscad"; mkdir -p "$dir/bin"\n'
        'curl -fsSL --retry 5 --retry-delay 10 -o "$dir/openscad.zip" \\\n'
        '  "https://files.openscad.org/snapshots/OpenSCAD-${OPENSCAD_VERSION}-WebAssembly-node.zip"\n'
        'echo "$OPENSCAD_SHA256  $dir/openscad.zip" | sha256sum -c -\n'
        'python3 -I -m zipfile -e "$dir/openscad.zip" "$dir/x"\n'
        "# openscad.js is CommonJS; without this, node takes the repo's \"type\": \"module\" and fails.\n"
        """printf '{"type":"commonjs"}\\n' > "$dir/x/package.json"\n"""
        """printf '#!/usr/bin/env bash\\nexec node %q "$@"\\n' "$dir/x/openscad.js" > "$dir/bin/openscad"\n"""
        'chmod +x "$dir/bin/openscad"\n'
        "# This build exits 7 after printing --version (a render exits 0, a failed one 1), so the check\n"
        "# is on what it prints, not on its status.\n"
        'v="$("$dir/bin/openscad" --version 2>&1 || true)"; echo "$v"\n'
        '[ "$v" = "OpenSCAD version $OPENSCAD_VERSION" ] || { echo "::error::expected OpenSCAD $OPENSCAD_VERSION"; exit 1; }\n'
    ),
}

HEADER = """\
# Generated by dlepaux/github-workflows forgejo/render_repo.py from forgejo/repos.yml (HL-711).
# Do not edit: change repos.yml or the family, and re-render with forgejo/sync-repos.sh.
# The forge is primary and GitHub a push mirror (homelab HL-508). No job can load a workflow from
# another repo here, as the forge forces every repo private, so each step lives in this file.
"""
SERVICE_NOTE = """\
# A release's image comes from its tag, and the weekly schedule's rebuild republishes :latest on a
# patched base, since a stable service never releases and its base would otherwise never change.
"""
NO_REBUILD_DEPLOY_NOTE = """\
# The rebuild does not deploy: image-update-exporter reports the digest, and the pull stays a decision.
"""
REBUILD_DEPLOY_NOTE = """\
# The rebuild deploys too: the image roller leaves this service to its pipeline, so nothing else would ship it.
"""
# Each architecture builds on its own hardware, since a rootless runner cannot register QEMU (HL-722).
# A leg's Docker config and builder are its own: the runner keeps one daemon across jobs, and
# docker-container is the driver that can push by digest, which each registry's legs do.
IMAGE_PLATFORMS = {"arm64": "linux/arm64", "x64": "linux/amd64"}
GHCR_LOGIN = (
    ': "${GHCR_WRITE_TOKEN:?GHCR_WRITE_TOKEN is not set on this repo (homelab forgejo_actions_repo_secrets)}"\n'
    'DOCKER_CONFIG=$(mktemp -d)\n'
    'export DOCKER_CONFIG\n'
)
GHCR_LOGIN_LINE = """printf '%s' "$GHCR_WRITE_TOKEN" | docker login ghcr.io -u dlepaux --password-stdin\n"""
# The forge registry (homelab HL-696, HL-787). A private repo's images move there one repo at a time
# (`registry: forge`); a public repo's stay on GHCR. FORGE_REGISTRY_TOKEN is owner-wide write:package,
# as Forgejo 15 cannot scope a package token to a repo, so a job that holds it could overwrite any
# image. It is therefore in the env of the push step alone, and empty there unless the run is on
# main: a pull request's, or a branch's, never reads it, whatever the job's own condition says. A
# schedule's ref is the bare `main` (REBUILD_EVENTS), hence both forms.
FORGE_REGISTRY = "forgejo.lepaux.com"
# An allowlist of events, not a denylist: pull_request_target reports the base ref, so a
# `!= 'pull_request'` guard would hand it the token the day a service file triggers on it. A schedule
# takes both ref forms, so a forge that stops sending the bare branch keeps its rebuilds.
FORGE_PUBLISHES = (
    "(github.event_name == 'schedule' && (github.ref == 'main' || github.ref == 'refs/heads/main'))"
    " || ((github.event_name == 'push' || github.event_name == 'workflow_dispatch') && github.ref == 'refs/heads/main')"
)
FORGE_TOKEN = f"${{{{ ({FORGE_PUBLISHES}) && secrets.FORGE_REGISTRY_TOKEN || '' }}}}"
FORGE_LOGIN = (
    ': "${FORGE_REGISTRY_TOKEN:?FORGE_REGISTRY_TOKEN is empty: not set on this repo (homelab forgejo_registry_repos), or the run is not on main}"\n'
    ': "${FORGE_REGISTRY_USER:?FORGE_REGISTRY_USER is empty: the repo var homelab forgejo_registry_repos sets is missing}"\n'
    'DOCKER_CONFIG=$(mktemp -d)\n'
    'export DOCKER_CONFIG\n'
)
FORGE_LOGIN_LINE = (
    """printf '%s' "$FORGE_REGISTRY_TOKEN" | docker login forgejo.lepaux.com -u "$FORGE_REGISTRY_USER" --password-stdin\n"""
)
# A forge smoke pulls with the owner's read:package token (homelab `packages-read`, which a repo that
# installs from the forge in CI already carries under this name), never the push token. It is
# owner-wide too, as Forgejo 15 lets no other account read a private user's packages, so it is
# guarded as the push token is. The one exception is a gate's `npm ci` of a private @dlepaux package
# (homelab HL-945): a gate runs on pull requests, so it reads `secrets.FORGE_PACKAGE_READ_TOKEN`
# unguarded, as GitHub's owner-wide NPM_TOKEN did there before it.
FORGE_READ_TOKEN = f"${{{{ ({FORGE_PUBLISHES}) && secrets.FORGE_PACKAGE_READ_TOKEN || '' }}}}"
FORGE_READ_LOGIN = (
    ': "${FORGE_PACKAGE_READ_TOKEN:?FORGE_PACKAGE_READ_TOKEN is empty: not set on this repo (homelab forgejo_actions_repo_secrets), or the run is not on main}"\n'
    ': "${FORGE_REGISTRY_USER:?FORGE_REGISTRY_USER is empty: the repo var homelab forgejo_registry_repos sets is missing}"\n'
    'DOCKER_CONFIG=$(mktemp -d)\n'
    'export DOCKER_CONFIG\n'
)
FORGE_READ_LOGIN_LINE = (
    """printf '%s' "$FORGE_PACKAGE_READ_TOKEN" | docker login forgejo.lepaux.com -u "$FORGE_REGISTRY_USER" --password-stdin\n"""
)
REGISTRIES = ("ghcr", "forge")
BUILD_LEG = (
    "set -euo pipefail\n"
    + GHCR_LOGIN +
    'builder="forge-${GITHUB_RUN_ID}-${GITHUB_JOB}"\n'
    """trap 'docker buildx rm --force "$builder" >/dev/null 2>&1 || true; rm -rf "$DOCKER_CONFIG"' EXIT\n"""
    """printf '%s' "$GHCR_WRITE_TOKEN" | docker login ghcr.io -u dlepaux --password-stdin\n"""
    'sha=$(git rev-parse HEAD)\n'
    'args=(--build-arg "GIT_SHA=$sha" --build-arg "VERSION=${VERSION:-sha-${sha:0:7}}"\n'
    '  --build-arg "BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)")\n'
    "# A released image names its version whether or not its Dockerfile labels one.\n"
    'if [ -n "${VERSION:-}" ]; then args+=(--label "org.opencontainers.image.version=$VERSION"); fi\n'
    'docker buildx create --name "$builder" --driver docker-container --bootstrap >/dev/null\n'
    "# --pull: a rebuild exists to take a patched base, so a cached one must not stand in for it.\n"
    'docker buildx build --builder "$builder" --pull --platform "$PLATFORM" \\\n'
    '  --sbom=true --provenance=mode=max "${args[@]}" --metadata-file "$DOCKER_CONFIG/meta.json" \\\n'
    '  --output "type=image,name=$IMAGE,push-by-digest=true,name-canonical=true,push=true" .\n'
    """digest=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["containerimage.digest"])' "$DOCKER_CONFIG/meta.json")\n"""
    '[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::no image digest: $digest"; exit 1; }\n'
    'echo "digest=$digest" >> "$GITHUB_OUTPUT"\n'
)
# X.Y follows the newest release of its minor line, so a host can pin a minor and take its patches.
# The dry run shows the manifest before any tag moves, so one missing an architecture fails here and
# no tag moves. An attestation's entry has platform unknown/unknown, which the check ignores. :latest
# is not among the tags: the merge names its list, and the move step after it moves :latest (HL-1221).
MERGE_LEGS = (
    "set -euo pipefail\n"
    'for digest in "$DIGEST_ARM64" "$DIGEST_X64"; do\n'
    '  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::a leg left no digest: \'$digest\'"; exit 1; }\n'
    'done\n'
    + GHCR_LOGIN +
    """trap 'rm -rf "$DOCKER_CONFIG"' EXIT\n"""
    """printf '%s' "$GHCR_WRITE_TOKEN" | docker login ghcr.io -u dlepaux --password-stdin\n"""
    'tags=("--tag=$IMAGE:sha-${GITHUB_SHA:0:7}")\n'
    'if [ -n "${VERSION:-}" ]; then tags+=("--tag=$IMAGE:$VERSION"); fi\n'
    'if [[ "${VERSION:-}" =~ ^([0-9]+)\\.([0-9]+)\\.[0-9]+$ ]]; then\n'
    '  tags+=("--tag=$IMAGE:${BASH_REMATCH[1]}.${BASH_REMATCH[2]}")\n'
    'fi\n'
    'docker buildx imagetools create --dry-run "$IMAGE@$DIGEST_ARM64" "$IMAGE@$DIGEST_X64" | python3 -I -c \'\n'
    'import json, sys\n'
    'seen = {m.get("platform", {}).get("architecture") for m in json.load(sys.stdin)["manifests"]}\n'
    'sys.exit(0 if {"amd64", "arm64"} <= seen else f"manifest has only {sorted(map(str, seen))}")\n'
    "'\n"
    'docker buildx imagetools create "${tags[@]}" "$IMAGE@$DIGEST_ARM64" "$IMAGE@$DIGEST_X64"\n'
    'echo "latest=$IMAGE:sha-${GITHUB_SHA:0:7}" >> "$GITHUB_OUTPUT"\n'
)
# The forge's legs and merge. Its registry fails `buildx imagetools create`, the GHCR merge's tool
# (forgejo#780), so each leg pushes one plain manifest and the merge joins the two by digest with
# `docker manifest`. `docker manifest` joins plain manifests only, so a forge image carries no SBOM or
# provenance attestation where a GHCR one does: nothing in the fleet reads them, a trade HL-843 records.
# A leg pushes by digest and under no tag. Forgejo 15 deletes a re-pushed tag's old version with its
# files at once (createPackageAndVersion), and serves a list's child only while some version holds it,
# so a leg tag that a later run of the commit re-pushed would pull the child out from under every
# live list built from it, until that run's merge, or for good if the merge never ran. Untagged, a
# leg is a `sha256:` version: cleanup rules skip it, and the cleanup cron drops it only once no list
# names it (homelab roles/forgejo readme, Registry retention). The leg names Docker's media types
# rather than take the default of the floating BuildKit image its builder runs, so a BuildKit release
# cannot change the type of what it pushes.
FORGE_BUILD_LEG = (
    "set -euo pipefail\n"
    + FORGE_LOGIN +
    'builder="forge-${GITHUB_RUN_ID}-${GITHUB_JOB}"\n'
    """trap 'docker buildx rm --force "$builder" >/dev/null 2>&1 || true; rm -rf "$DOCKER_CONFIG"' EXIT\n"""
    + FORGE_LOGIN_LINE +
    'sha=$(git rev-parse HEAD)\n'
    'args=(--build-arg "GIT_SHA=$sha" --build-arg "VERSION=${VERSION:-sha-${sha:0:7}}"\n'
    '  --build-arg "BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)")\n'
    "# A released image names its version whether or not its Dockerfile labels one.\n"
    'if [ -n "${VERSION:-}" ]; then args+=(--label "org.opencontainers.image.version=$VERSION"); fi\n'
    "# network=host: the builder's own container network does not use the runner's resolver, so it found\n"
    "# the forge by its public record, hairpinned through the CPE and met /v2's LAN-only rule (a 403;\n"
    "# mako-spawner v5.8.6, MK-1472, HL-877). On the host network it reaches the LAN address, as the daemon does.\n"
    "# The trade, declared: with no CNI config in the builder, a Dockerfile's RUN steps share that host network\n"
    "# too, so a build on the runner can reach the runner's own loopback listeners. Only main's pushes and the\n"
    "# schedule run this leg. Narrowing it (a CNI network for RUN, or the LAN resolver handed to buildkitd)\n"
    "# needs a test on a runner, so it is left for its own card.\n"
    'docker buildx create --name "$builder" --driver docker-container --driver-opt network=host --bootstrap >/dev/null\n'
    "# --pull: a rebuild exists to take a patched base, so a cached one must not stand in for it.\n"
    'docker buildx build --builder "$builder" --pull --platform "$PLATFORM" \\\n'
    '  --provenance=false --sbom=false "${args[@]}" --metadata-file "$DOCKER_CONFIG/meta.json" \\\n'
    '  --output "type=image,name=$IMAGE,push-by-digest=true,name-canonical=true,push=true,oci-mediatypes=false" .\n'
    """digest=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["containerimage.digest"])' "$DOCKER_CONFIG/meta.json")\n"""
    '[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::no image digest: $digest"; exit 1; }\n'
    "# What the registry now serves under that digest: one manifest, for this leg's platform.\n"
    """docker manifest inspect --verbose "$IMAGE@$digest" | python3 -I -c '\n"""
    "import json, os, sys\n"
    "d = json.load(sys.stdin)\n"
    "if not isinstance(d, dict):\n"
    '    sys.exit("the leg pushed a manifest list, which docker manifest cannot join")\n'
    'p = d["Descriptor"].get("platform", {})\n'
    'if p.get("os", "") + "/" + p.get("architecture", "") != os.environ["PLATFORM"]:\n'
    '    sys.exit("the leg pushed " + json.dumps(p) + ", not " + os.environ["PLATFORM"])\n'
    "'\n"
    'echo "digest=$digest" >> "$GITHUB_OUTPUT"\n'
)
# Every tag's list is made and checked before any is pushed. `create` fetches each leg by its digest,
# so the check before a push proves the platforms: a list that is not one arm64 and one amd64 leg
# moves no tag. --purge drops the local list, so the check after each push reads what the registry
# serves, digests and platforms both, and a push that fails leaves the tags not yet pushed where they
# were. :latest is not among them: the move step after the merge moves it (HL-1221).
FORGE_MERGE_LEGS = (
    "set -euo pipefail\n"
    'for digest in "$DIGEST_ARM64" "$DIGEST_X64"; do\n'
    '  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::a leg left no digest: \'$digest\'"; exit 1; }\n'
    'done\n'
    + FORGE_LOGIN +
    """trap 'rm -rf "$DOCKER_CONFIG"' EXIT\n"""
    + FORGE_LOGIN_LINE +
    "is_the_legs() {\n"
    "  python3 -I -c '\n"
    "import json, os, sys\n"
    'want = sorted([["linux/arm64", os.environ["DIGEST_ARM64"]], ["linux/amd64", os.environ["DIGEST_X64"]]])\n'
    "got = sorted([m.get(\"platform\", {}).get(\"os\", \"\") + \"/\" + m.get(\"platform\", {}).get(\"architecture\", \"\"),\n"
    '              m.get("digest", "")] for m in json.load(sys.stdin).get("manifests", []))\n'
    'sys.exit(0 if got == want else "the list is " + json.dumps(got) + ", not the legs " + json.dumps(want))\n'
    "'\n"
    "}\n"
    'tags=("$IMAGE:sha-${GITHUB_SHA:0:7}")\n'
    'if [ -n "${VERSION:-}" ]; then tags+=("$IMAGE:$VERSION"); fi\n'
    'if [[ "${VERSION:-}" =~ ^([0-9]+)\\.([0-9]+)\\.[0-9]+$ ]]; then\n'
    '  tags+=("$IMAGE:${BASH_REMATCH[1]}.${BASH_REMATCH[2]}")\n'
    'fi\n'
    'for tag in "${tags[@]}"; do\n'
    '  docker manifest create "$tag" "$IMAGE@$DIGEST_ARM64" "$IMAGE@$DIGEST_X64"\n'
    '  docker manifest inspect "$tag" | is_the_legs\n'
    'done\n'
    'for tag in "${tags[@]}"; do\n'
    '  docker manifest push --purge "$tag"\n'
    '  docker manifest inspect "$tag" | is_the_legs\n'
    'done\n'
    'echo "latest=$IMAGE:sha-${GITHUB_SHA:0:7}" >> "$GITHUB_OUTPUT"\n'
)
# HL-1221: no run is cancelled, so two runs of one branch can overlap, and the older one's publish may
# finish last. Whatever moves (:latest outside a release, a site) moves only while the run's commit is
# still its branch's head, read from the forge just before the move: a newer push then has its own
# gates and build ahead of it, so an older run that passes the check moves first. It is check-then-act,
# as no registry offers a compare-and-swap on a tag: it goes wrong only if a newer push's whole run (its
# gates, build and move) fits between this check and this run's PUT, seconds against minutes, and the
# next push's run puts :latest right again. Every program reads its secrets from its env, never argv,
# and reaches the network through `call`.
# FORGE_CALL_PY is the requests alone, and calls a `fail` each program defines for itself: a guard
# fails red, while the tree check (TESTED_TREE_PY) only doubts and runs the gates.
FORGE_CALL_PY = r'''
import json, os, re, sys, time, urllib.error, urllib.request


def call(url, headers=None, method="GET", data=None):
    """One request, retried only on a 5xx or no connection; any other answer is the caller's to judge."""
    for attempt in range(3):
        request = urllib.request.Request(url, data=data, method=method, headers=headers or {})
        try:
            with urllib.request.urlopen(request, timeout=60) as answer:
                return answer.status, answer.headers, answer.read()
        except urllib.error.HTTPError as e:
            if e.code < 500 or attempt == 2:
                return e.code, e.headers, e.read()
        except OSError as e:  # URLError, a timeout mid-read, a reset connection
            if attempt == 2:
                fail(f"{url} is unreachable: {getattr(e, 'reason', e)}")
        time.sleep(10)


def forge_api(path):
    """GET this repo's `path` from the forge's API with the run's own token, which never reaches argv."""
    if not os.environ.get("RUN_TOKEN"):
        fail("RUN_TOKEN is empty: the step's env must carry github.token")
    url = f"{os.environ['GITHUB_API_URL']}/repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    return call(url, {"Authorization": f"token {os.environ['RUN_TOKEN']}"})
'''
FORGE_API_PY = FORGE_CALL_PY + r'''

def fail(message):
    print(f"::error::{message}")
    sys.exit(1)


def branch_head():
    """The branch's commit now, from the forge's API with the run's own token. A schedule's ref is bare."""
    ref = os.environ["GITHUB_REF"]
    branch = ref[len("refs/heads/"):] if ref.startswith("refs/heads/") else ref
    if not re.fullmatch(r"[A-Za-z0-9._-]+", branch):
        fail(f"the run's ref {ref!r} names no branch")
    status, _, body = forge_api(f"branches/{branch}")
    if status != 200:
        fail(f"the forge did not tell {branch}'s head (HTTP {status}), so nothing moves")
    head = json.loads(body).get("commit", {}).get("id", "")
    if not re.fullmatch(r"[0-9a-f]{40}", head):
        fail(f"the forge's answer for {branch} names no commit: {head!r}")
    return head


SKIP_CI = ("[skip ci]", "[ci skip]", "[no ci]", "[skip actions]", "[actions skip]")


def at_head():
    """(still the newest run, the head). The head may be past the run's commit only by commits that start
    no run of their own, such as the release commit `chore(release): … [skip ci]` this run pushed."""
    sha, head = os.environ["GITHUB_SHA"], branch_head()
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        fail(f"GITHUB_SHA {sha!r} is no commit")
    if head == sha:
        return True, head
    # The head's own history, not compare/: Forgejo answers compare 404 to the run's token, which reads
    # code but not pull requests, while the commit list needs code only, like branches/ (HL-1221).
    status, _, body = forge_api(f"commits?sha={head}&limit=21&stat=false&verification=false&files=false")
    if status != 200:
        fail(f"the forge did not list the history of the head {head[:7]} (HTTP {status}), so nothing moves")
    commits = {c.get("sha"): c for c in json.loads(body) or [] if isinstance(c, dict)}
    current = head
    # Walk down from the head while each commit is a skip-ci one with a single parent; the window holds
    # 20 such commits, and a run whose commit is not reached in it has been overtaken.
    for _ in range(20):
        commit = commits.get(current)
        if commit is None:
            return False, head
        parents = [p.get("sha") for p in commit.get("parents") or []]
        message = commit.get("commit", {}).get("message", "")
        if len(parents) != 1 or not any(mark in message for mark in SKIP_CI):
            return False, head
        current = parents[0]
        if current == sha:
            return True, head
    return False, head
'''
# Exit 0: the run is still its branch's newest. 10: the branch moved on. Anything else: no answer.
HEAD_GUARD_PY = FORGE_API_PY + 'sys.exit(0 if at_head()[0] else 10)\n'
# :latest becomes the ref the build named (REF, from its `latest=` output), by a copy of that ref's
# manifest made in the registry: the bytes the build pushed, so the digest under :latest is the one it
# tested, list or single image alike, on GHCR and the forge both (where `imagetools create` fails).
MOVE_LATEST_PY = FORGE_API_PY + r'''
import base64, hashlib, urllib.parse

MEDIA = ("application/vnd.oci.image.index.v1+json", "application/vnd.oci.image.manifest.v1+json",
         "application/vnd.docker.distribution.manifest.list.v2+json",
         "application/vnd.docker.distribution.manifest.v2+json")


def moved(value):
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        out.write(f"moved={'true' if value else 'false'}\n")


def registry_auth(registry, name):
    """The registry's bearer token for a push to `name`, through the challenge its /v2/ answers with."""
    user, secret = CREDENTIAL
    if not user or not secret:
        fail(f"the push credential for {registry} is empty: the run is not on main, or the repo lacks it")
    status, headers, _ = call(f"https://{registry}/v2/")
    challenge = headers.get("WWW-Authenticate", "") if status == 401 else ""
    params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
    realm = urllib.parse.urlsplit(params.get("realm", ""))
    # The Basic credential goes only to the registry's own host, at a realm with no query of its own.
    if not challenge.lower().startswith("bearer ") or realm.scheme != "https" or realm.hostname != registry or realm.query:
        fail(f"{registry} answered /v2/ with HTTP {status} and no bearer challenge of its own")
    query = urllib.parse.urlencode({"service": params.get("service", ""), "scope": f"repository:{name}:pull,push"})
    basic = base64.b64encode(f"{user}:{secret}".encode()).decode()
    status, _, body = call(f"{params['realm']}?{query}", {"Authorization": f"Basic {basic}"})
    token = json.loads(body).get("token", "") if status == 200 else ""
    if not token:
        fail(f"{registry} refused the push credential (HTTP {status})")
    return {"Authorization": f"Bearer {token}"}


def newest_release():
    """The highest vX.Y.Z tag on the forge, from git's refs (unpaginated), with the run's own token."""
    status, _, body = forge_api("git/refs/tags/v")
    if status != 200:
        fail(f"the forge did not list the release tags (HTTP {status}), so nothing moves")
    refs = json.loads(body)
    found = [re.fullmatch(r"refs/tags/v(\d+)\.(\d+)\.(\d+)", r.get("ref", "")) for r in (refs if isinstance(refs, list) else [refs])]
    return max((tuple(int(g) for g in m.groups()) for m in found if m), default=None)


def move(ref):
    registry, path = ref.split("/", 1)
    name, tag = path.rsplit(":", 1)
    auth = registry_auth(registry, name)
    base = f"https://{registry}/v2/{name}/manifests"
    status, headers, body = call(f"{base}/{tag}", {**auth, "Accept": ", ".join(MEDIA)})
    media = headers.get("Content-Type", "").split(";")[0].strip()
    if status != 200 or media not in MEDIA:
        fail(f"{ref} could not be read back (HTTP {status}, {media or 'no type'})")
    digest = "sha256:" + hashlib.sha256(body).hexdigest()
    status, _, _ = call(f"{base}/latest", {**auth, "Content-Type": media}, "PUT", body)
    if status not in (200, 201):
        fail(f"{registry} refused {name}:latest (HTTP {status})")
    status, headers, _ = call(f"{base}/latest", {**auth, "Accept": ", ".join(MEDIA)}, "HEAD")
    served = headers.get("Docker-Content-Digest", "") if status == 200 else f"HTTP {status}"
    if served != digest:
        fail(f"{name}:latest serves {served}, not {tag}'s {digest}")
    print(f"{registry}/{name}:latest is {tag} ({digest})")


def main():
    ref, image, guard = os.environ.get("REF", ""), os.environ["IMAGE"], os.environ["GUARD"]
    if guard not in ("true", "release"):
        fail(f"GUARD is {guard!r}, not true or release")
    # A build that may run without publishing (the image family's pull request) passes its PUBLISH.
    if os.environ.get("PUBLISH", "true") != "true":
        print("This run publishes nothing, so :latest stays")
        return moved(False)
    if not ref:
        if os.environ.get("REQUIRE") == "true":
            fail("the build named no image for :latest: it writes latest=<the ref it pushed> to $GITHUB_OUTPUT")
        print("The build named no image for :latest, so nothing moves")
        return moved(False)
    found = re.fullmatch(re.escape(image) + r"(-[a-z0-9]+)*:([A-Za-z0-9_][A-Za-z0-9_.-]{0,127})", ref)
    if not found or found.group(2) == "latest":
        fail(f"{ref!r} is no pushed tag of {image} or its -suffixed images")
    if guard == "true":
        newest, head = at_head()
        sha = os.environ["GITHUB_SHA"]
        if not newest:
            print(f"::notice::The branch moved on to {head[:7]}, so :latest stays for its run to move, not {sha[:7]}")
            return moved(False)
    else:
        # A release's order is its version's: semantic-release tags in git order, so a newer tag means a
        # newer release whose own run moves :latest, however the two builds' times fall.
        version = os.environ.get("VERSION", "")
        if not re.fullmatch(r"\d+\.\d+\.\d+", version):
            fail(f"VERSION is {version!r}, not the release's X.Y.Z")
        newest, own = newest_release(), tuple(int(p) for p in version.split("."))
        if newest is None or newest < own:
            fail(f"v{version} is not among the forge's release tags (newest: {newest})")
        if newest != own:
            print(f"::notice::v{'.'.join(map(str, newest))} is released, so :latest stays for its run, not v{version}")
            return moved(False)
    move(ref)
    moved(True)


main()
'''
# Each registry's push credential, the one line of the script that reads it: a render names only its own.
MOVE_CREDENTIAL = {
    "ghcr": 'CREDENTIAL = "dlepaux", os.environ.get("GHCR_WRITE_TOKEN", "")\n',
    "forge": 'CREDENTIAL = os.environ.get("FORGE_REGISTRY_USER", ""), os.environ.get("FORGE_REGISTRY_TOKEN", "")\n',
}


# HL-1295: a release test is asked for the bytes this run pushed, so for their digest and never for a tag, which
# another run or another repo's token can move. Only a repo that asks for one names it: the others' copies stay.
MOVE_LAST_LINE = '    print(f"{registry}/{name}:latest is {tag} ({digest})")\n'
MOVE_NAMES_DIGEST = """\
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        out.write(f"digest={digest}\\n")
"""


def move_latest_run(registry, names_digest=False):
    script = MOVE_LATEST_PY.lstrip("\n").replace("\n\n\ndef fail(", "\n" + MOVE_CREDENTIAL[registry] + "\n\ndef fail(", 1)
    assert "CREDENTIAL = " in script
    if names_digest:
        assert script.count(MOVE_LAST_LINE) == 1
        script = script.replace(MOVE_LAST_LINE, MOVE_LAST_LINE + MOVE_NAMES_DIGEST)
    return "set -euo pipefail\npython3 -I - <<'PY'\n" + script + "PY\n"


HEAD_GUARD_RUN = "python3 -I - <<'PY' || rc=$?\n" + HEAD_GUARD_PY.lstrip("\n") + "PY\n"
# Without a group, cancel-in-progress: false turns off Forgejo's cancel of a ref's older push runs and
# queues nothing (Forgejo PR #9434; DECISION on HL-1221): every run finishes and runs its checks.
NO_CANCEL = {"cancel-in-progress": False}


def with_no_cancel(workflow):
    """The workflow with NO_CANCEL right after its triggers."""
    out = {}
    for key, value in workflow.items():
        out[key] = value
        if key == "on":
            out["concurrency"] = NO_CANCEL
    assert "concurrency" in out, "a workflow without triggers"
    return out


def release_guard(entry):
    """A release's move. Where every push builds, the newer commit's run builds too, so the head decides;
    elsewhere a later push may build nothing, and the newest release tag decides."""
    return "true" if entry.get("image_on_every_push") else "release"


def move_latest_step(repo, entry, from_step, guard, require, credential, publish=None, names_digest=False):
    """Moves :latest to the ref the step `from_step` named, as MOVE_LATEST_PY says. `guard` is 'true' where
    the run's commit must still be the head, 'release' where its version must be the newest release, or an
    expression that evaluates to one; `credential` is the push step's own, so it is read exactly where that is.
    With `names_digest`, the step also outputs the moved image's `digest`."""
    image = f"ghcr.io/dlepaux/{repo}" if registry_of(entry) == "ghcr" else f"{FORGE_REGISTRY}/dlepaux/{repo}"
    return {
        "name": "Move latest",
        "id": "latest",
        "env": {
            "REF": f"${{{{ steps.{from_step}.outputs.latest }}}}",
            "IMAGE": image,
            "GUARD": guard,
            **({"VERSION": "${{ needs.release.outputs.version }}"} if guard != "true" else {}),
            "REQUIRE": "true" if require else "false",
            "RUN_TOKEN": "${{ github.token }}",
            **({"PUBLISH": publish} if publish else {}),
            **credential,
        },
        "run": move_latest_run(registry_of(entry), names_digest),
    }


def credential_of(env):
    return {k: v for k, v in env.items() if k in ("GHCR_WRITE_TOKEN", "FORGE_REGISTRY_USER", "FORGE_REGISTRY_TOKEN")}


LATEST_OUTPUT = {"latest": "${{ steps.latest.outputs.moved }}"}


SPLIT_NOTE = """\
# One of three files, one per kind of trigger: ci.yml (a push), pull-request.yml, and rebuild.yml (the
# schedule and a dispatch). Forgejo reads a job's `if:` only in a runner, so a job left to skip itself
# on another event's run would hold one (HL-798).
"""
LINT_NOTE = """\
# Layer 1 of the three-layer auth model: every compose service is loopback-bound or allowlisted.
"""

# A source of srv-apps' generated config (its config/sources.lock) asks srv-apps to move the lock when
# its services.yaml changes (homelab HL-1153): the webhook's sources-lock service dispatches srv-apps'
# sources-lock workflow. `sources_lock_trigger: true` in repos.yml adds this file to the repo's own.
SOURCES_LOCK_FILE = "sources-lock-trigger.yml"
SOURCES_LOCK_URL = "https://apps.webhook.lepaux.com/deploy"
SOURCES_LOCK_NOTE = """\
# Asks srv-apps to move config/sources.lock to this repo's new head (homelab HL-1153). srv-apps'
# scheduled sources-lock run is the backstop, so a call the webhook rate-limits loses nothing and stays green.
"""
# The key reaches curl on stdin, never argv: a runner's /proc/<pid>/cmdline is world-readable. Only a
# request that never reached the webhook is retried; a second dispatch would cost a run, not break one.
WEBHOOK_CALL = r"""set -uo pipefail
[ -n "$KEY" ] || { echo "::error::{secret} is empty: homelab's forgejo_actions_repo_secrets does not hand it to this repo"; exit 1; }
case "$KEY" in
  *'"'*|*'\'*|*$'\n'*) echo "::error::The key holds a double quote, a backslash or a newline, so it cannot be sent safely"; exit 1 ;;
esac
body=$(mktemp)
for attempt in 1 2 3; do
  rc=0
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$KEY" | curl -K - -s -o "$body" -w '%{http_code}' \
    --connect-timeout 10 --max-time 60 -X POST "$URL") || rc=$?
  case "$rc" in
    0) break ;;
    6|7|35) echo "::warning::Attempt $attempt never reached the webhook (curl exit $rc)"; [ "$attempt" -lt 3 ] && sleep 20 ;;
    *) echo "::error::The call may have reached the webhook and failed (curl exit $rc). {backstop}"; exit 1 ;;
  esac
done
[ "$rc" -eq 0 ] || { echo "::error::The webhook at $URL was unreachable 3 times. {backstop}"; exit 1; }
case "$code" in
  200|202) echo "{workflow} dispatched (HTTP $code)" ;;
  429) echo "::warning::The webhook's {service} cap is spent this hour (HTTP 429). {backstop}" ;;
  *) echo "::error::The webhook answered HTTP $code: $(head -c 300 "$body")"; exit 1 ;;
esac
"""


def webhook_call(**words):
    """WEBHOOK_CALL for one service. Not str.format: the script is full of braces of its own."""
    script = WEBHOOK_CALL
    for name, word in words.items():
        script = script.replace("{" + name + "}", word)
    return script


SOURCES_LOCK_RUN = webhook_call(secret="SOURCES_LOCK_TRIGGER_KEY", workflow="srv-apps' sources-lock workflow",
                                service="sources-lock", backstop="srv-apps' scheduled run picks the change up.")

# `evals_trigger: true` on a service adds a job that asks household-mcp-evals to score a release: a model
# drives the released server against fake backends (HER-124). Its weekly run is the backstop.
EVALS_URL = "https://apps.webhook.lepaux.com/deploy"
EVALS_RUN = webhook_call(secret="EVALS_TRIGGER_KEY", workflow="household-mcp-evals' evals workflow",
                         service="mcp-evals", backstop="The evals' weekly run scores the release.")


def runs_on(job_class, arch="arm64"):
    if job_class not in CLASSES:
        raise RenderError(f"unknown job class {job_class}")
    if job_class in ARCHLESS_CLASSES:
        return ["self-hosted", f"ci-{job_class}"]
    return ["self-hosted", arch, f"ci-{job_class}"]


def checked_keys(name, entry, allowed, required):
    unknown = set(entry) - allowed
    if unknown:
        raise RenderError(f"{name}: keys this render does not carry: {sorted(unknown)}")
    missing = required - set(entry)
    if missing:
        raise RenderError(f"{name}: missing {sorted(missing)}")


def gate_job(repo, gate_id, gate):
    """A gate's steps are the repo's own, with `checkout` standing for the one pinned checkout."""
    checked_keys(f"{repo}/{gate_id}", gate, GATE_KEYS, GATE_REQUIRED)
    if gate["steps"].count("checkout") != 1:
        raise RenderError(f"{repo}/{gate_id}: a gate takes exactly one checkout")
    named = {"checkout": CHECKOUT, "full-history": FULL_HISTORY_STEP, "openscad": OPENSCAD_STEP}
    steps = [named[s] if isinstance(s, str) else s for s in gate["steps"]]
    job = {"runs-on": runs_on(gate["class"]), "timeout-minutes": gate["timeout"]}
    env = {**gate.get("env", {}), **(OPENSCAD_ENV if "openscad" in gate["steps"] else {})}
    if env:
        job["env"] = env
    job["steps"] = steps
    return job


# HL-1252: gates that run side by side, gathered under the one name a branch rule and a deploy read. A
# gate whose need failed, was cancelled or was skipped is skipped itself, and a skipped job's status may
# pass a required check, so the gathering job always runs and passes only when every gate it gathers
# succeeded, whatever the forge makes of a skip (the pattern of rust-service.yml's release).
GATHER_STEP = "Every gate succeeded"
GATHER_RUN = """set -eu
failed=0
for gate in $RESULTS; do
  case "$gate" in
    *=success) ;;
    *) echo "::error::the gate ${gate%%=*} ended ${gate#*=}, not success"; failed=1 ;;
  esac
done
exit "$failed"
"""


def gather_job(repo, gate_id, gate, gates):
    """A gate that runs nothing of its own: it passes when each gate it gathers succeeded, or, with
    tested_tree, when a run already passed that gate on main's very tree (HL-1259)."""
    checked_keys(f"{repo}/{gate_id}", gate, {"gathers", "tested_tree"}, {"gathers"})
    gathered = gate["gathers"]
    if (not isinstance(gathered, list) or not gathered or len(set(gathered)) != len(gathered)
            or any(g not in gates or "gathers" in gates[g] for g in gathered)):
        raise RenderError(f"{repo}/{gate_id}: gathers takes a list of the repo's other gates, each once")
    if gate.get("tested_tree", False) not in (True, False):
        raise RenderError(f"{repo}/{gate_id}: tested_tree is true or false")
    results = " ".join(f"{g}=${{{{ needs.{g}.result }}}}" for g in gathered)
    step = {"name": GATHER_STEP, "env": {"RESULTS": results}, "run": GATHER_RUN}
    needs = list(gathered)
    if gate.get("tested_tree"):
        needs = [TESTED_TREE_JOB, *needs]
        step["env"] = {
            # A tree job that failed or was skipped vouches for nothing, whatever its outputs say.
            "TESTED": f"${{{{ needs.{TESTED_TREE_JOB}.result == 'success' && needs.{TESTED_TREE_JOB}.outputs.tested || '' }}}}",
            "TESTED_RUN": f"${{{{ needs.{TESTED_TREE_JOB}.outputs.run }}}}",
            **step["env"],
        }
        step["run"] = GATHER_RUN.replace("failed=0\n", TESTED_GATHER_PASS + "failed=0\n", 1)
    return {
        "needs": needing(needs),
        "if": "always()",
        "runs-on": runs_on("medium"),
        "timeout-minutes": 5,
        "steps": [step],
    }


# HL-1259 (David: "Yes, skip main's gate with the tree check"). A merge to main whose tree is, byte for
# byte, the pull request head's tested nothing new: that head's run passed the same gates, of the same
# workflow file, as the tree holds it. So a push to main first asks whether its tree is a head's whose
# gathering gate passed in its pull request run, and its gates run only when the answer is not a sure
# yes. Forgejo 17 evaluates a job's `if` on the server once its needs are done (job_emitter.go's
# prepareJobForEmitting), so a skipped gate takes no runner. The tree job's own `if` skips it on a pull
# request and on a dispatch of another branch, where every gate runs.
#
# A dispatch on main builds a commit again, as each jidoka-web release does to ship its page. Its gates
# read the commit alone, never that release, so it asks for main's own push run of that very commit in
# the pull request run's place: the push's status and run, read as below. A dispatch writes no status, so
# it cannot vouch for another.
#
# Every doubt runs the full gate: a fetch, an API answer or a status the check cannot read, a merge of
# more than two parents, a tree that differs, a gate that did not pass or whose status the forge's own
# Actions did not write. The head is the merge's second parent, or the pushed commit itself when the
# merge was a fast-forward; git says which, since the run's token reads no pull request (HL-1221). The
# trees come from git too: the forge's git/commits and git/trees answers give the commit's sha for its
# tree's. The status is the combined one, the newest per context, so a re-run still pending is no pass.
# The status names its run by number (target_url), and the check reads that run back from the forge's
# Actions: a run of ci.yml, of the event asked for, of the head itself, that ended green as a whole. The
# file is asked for since a status carries only its workflow's `name`, which another file could take. It
# asks for the head's runs of every event and judges the event itself: Forgejo 17.0.4 filters on the event
# it recorded, pull_request_sync for a head pushed to an open pull request, though its answer says
# pull_request. It asks for a page, since the forge ignores a limit without one and answers every run it
# matches.
#
# What the skip gives up: a check whose answer depends on the day, not the tree, such as cargo deny's
# advisory database, or a runner toolchain that changed since the pull request's run, is not asked again
# on main. An advisory published, or a toolchain moved, between the pull request's run and its merge is
# first seen by the next run that runs the gate, as it would be on any day without one. A dispatch on
# main is no way to ask again either, once that commit's push run is green.
TESTED_TREE_JOB = "tree"
EVENT_READ = re.compile(r"\bgithub\.|\bsecrets\.|\$\{?GITHUB_(?!(ENV|PATH|OUTPUT|STEP_SUMMARY)\b)")
TESTED_TREE_IF = f"(github.event_name == 'push' || github.event_name == 'workflow_dispatch') && {ON_MAIN}"
TESTED_GATE_IF = f"!cancelled() && needs.{TESTED_TREE_JOB}.outputs.tested != 'true'"
TESTED_TREE_PY = FORGE_CALL_PY + r'''
import subprocess


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout.strip()


def doubt(reason):
    print(f"::notice::{reason}, so main runs its whole gate")


def fail(message):
    """A request that cannot be made is one more doubt: the step passes with no yes, and the gates run."""
    doubt(message)
    sys.exit(0)


def green_run(number, head, event):
    """The doubt, if any, about `event` run `number` having tested `head` and ended green."""
    status, _, body = forge_api(f"actions/runs?head_sha={head}&page=1&limit=50")
    if status != 200:
        return f"the forge did not list {head[:7]}'s runs (HTTP {status})"
    runs = [r for r in json.loads(body).get("workflow_runs") or []
            if isinstance(r, dict) and r.get("index_in_repo") == number]
    if len(runs) != 1:
        return f"the forge lists {len(runs)} runs #{number} of {head[:7]}"
    run = runs[0]
    if run.get("event") != event or run.get("commit_sha") != head:
        return f"run #{number} is a {run.get('event')!r} run of {str(run.get('commit_sha'))[:7]}, not a {event} run of {head[:7]}"
    if run.get("workflow_id") != "ci.yml":
        return f"run #{number} of {head[:7]} is of {run.get('workflow_id')!r}, not of ci.yml"
    if run.get("status") != "success":
        return f"run #{number} of {head[:7]} ended {run.get('status')!r}"
    return None


def pull_request_head(sha):
    """The pull request head whose tree the pushed commit holds, else None."""
    parents = git("rev-list", "--parents", "-n", "1", sha).split()[1:]
    if len(parents) > 2:
        return doubt(f"{sha[:7]} merges {len(parents)} parents")
    head = parents[1] if len(parents) == 2 else sha
    tree, head_tree = git("rev-parse", f"{sha}^{{tree}}"), git("rev-parse", f"{head}^{{tree}}")
    if tree != head_tree:
        return doubt(f"{sha[:7]}'s tree is not its head {head[:7]}'s")
    return head


def tested_head():
    """(the run's link, the commit it tested) when a run passed the gate on main's very tree, else None."""
    sha = os.environ["SHA"]
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        return doubt(f"the run's commit {sha!r} is no sha")
    if os.environ["EVENT"] == "workflow_dispatch":
        head, event = sha, "push"
    else:
        head, event = pull_request_head(sha), "pull_request"
    if not head:
        return None
    context = f"{os.environ['GATE']} ({event})"
    status, _, body = forge_api(f"commits/{head}/status?limit=50")
    if status != 200:
        return doubt(f"the forge did not tell {head[:7]}'s statuses (HTTP {status})")
    statuses = [s for s in json.loads(body).get("statuses") or []
                if isinstance(s, dict) and s.get("context") == context]
    if len(statuses) != 1:
        return doubt(f"{head[:7]} has {len(statuses)} statuses named {context!r}")
    found = statuses[0]
    if found.get("status") != "success":
        return doubt(f"{context} ended {found.get('status')!r} on {head[:7]}")
    # The forge's Actions write their statuses with no creator; a person's names who posted it. A run's
    # own token may post one with none too, so this proves an Actions run of this repo wrote it: the
    # same trust main's required check already gives the status.
    if found.get("creator"):
        return doubt(f"{context} on {head[:7]} was posted by a user, not by the forge's Actions")
    path = found.get("target_url") or ""
    link = re.fullmatch(rf"/{re.escape(os.environ['GITHUB_REPOSITORY'])}/actions/runs/([0-9]+)/jobs/[0-9]+", path)
    if not link:
        return doubt(f"{context} on {head[:7]} links {path!r}, no run of this repo")
    run_doubt = green_run(int(link.group(1)), head, event)
    if run_doubt:
        return doubt(run_doubt)
    return os.environ["GITHUB_SERVER_URL"].rstrip("/") + path, head


found = tested_head()
if found:
    link, head = found
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        out.write(f"tested=true\nrun={link}\n")
    print(f"{os.environ['SHA'][:7]}'s tree is {head[:7]}'s, whose {os.environ['GATE']} passed: {link}")
'''
# The step never fails: an error anywhere is one more doubt, and the gates run.
TESTED_TREE_RUN = (
    # Rendered into the workflow, where the YAML keeps no comment: the trade-off is said where it is made.
    "# A yes skips main's gates, so a check whose answer depends on the day and not the tree (cargo deny's\n"
    "# advisories, the runner's toolchain) is not asked again on main: an advisory published, or a toolchain\n"
    "# moved, since that run is first seen by the next run that runs the gate (HL-1259).\n"
    "set -u\n"
    # A workspace that holds anything is not this run's alone: what git finds there is no proof.
    '[ -z "$(ls -A)" ] || { echo "::notice::the workspace is not empty, so main runs its whole gate"; exit 0; }\n'
    # Bounded, so a stalled fetch is a doubt and not a red job at the job's own timeout; the script's
    # requests are bounded too (three tries of 60 s), all well inside the job's 5 minutes.
    'git init -q . && timeout 60 git fetch -q --depth=2 --filter=tree:0 "$REPO_URL" "$SHA" \\\n'
    "  && python3 -I - <<'PY' || echo \"::warning::the tree check did not finish, so main runs its whole gate\"\n"
    + TESTED_TREE_PY.lstrip("\n") + "PY\n"
)
TESTED_GATHER_PASS = """if [ "$TESTED" = true ]; then
  echo "This tree passed its gate in $TESTED_RUN, so main did not run it again (HL-1259)"
  exit 0
fi
"""


def tested_tree_job(gate_context):
    return {
        "if": TESTED_TREE_IF,
        "runs-on": runs_on("medium"),
        "timeout-minutes": 5,
        "outputs": {"tested": "${{ steps.tree.outputs.tested }}", "run": "${{ steps.tree.outputs.run }}"},
        "steps": [{
            "name": "Has a run already tested this tree",
            "id": "tree",
            "env": {**GIT_AUTH, "REPO_URL": CHECKOUT["env"]["REPO_URL"], "SHA": "${{ github.sha }}",
                    "RUN_TOKEN": "${{ github.token }}", "EVENT": "${{ github.event_name }}", "GATE": gate_context},
            "run": TESTED_TREE_RUN,
        }],
    }


def gate_jobs(repo, entry):
    gates = entry.get("gates", {})
    jobs = {g: gather_job(repo, g, spec, gates) if isinstance(spec, dict) and "gathers" in spec
            else gate_job(repo, g, spec) for g, spec in gates.items()}
    tested = [g for g, spec in gates.items() if isinstance(spec, dict) and spec.get("tested_tree")]
    if not tested:
        return jobs
    # The status it trusts is named after the workflow, which is "CI" in the image family.
    if entry.get("family") != "image":
        raise RenderError(f"{repo}: tested_tree is the image family's alone")
    if len(tested) > 1 or TESTED_TREE_JOB in gates:
        raise RenderError(f"{repo}: tested_tree is one gathering gate's, and no gate is named {TESTED_TREE_JOB}")
    gathered = gates[tested[0]]["gathers"]
    # A gate that runs otherwise on a push than on a pull request passed nothing main would run: no step
    # `if`, and no reading of the run's context, a secret or GITHUB_* past the files a step writes to. The
    # rendered checkout differs by event (a branch on main, a detached head on a pull request), which a
    # gate that read its branch's name would see; none of these gates does.
    if any(EVENT_READ.search(yaml.safe_dump(gates[g])) or any(isinstance(s, dict) and "if" in s for s in gates[g]["steps"])
           for g in gathered):
        raise RenderError(f"{repo}/{tested[0]}: tested_tree takes gates whose steps run alike on every event")
    for g in gathered:
        jobs[g] = {"needs": TESTED_TREE_JOB,
                   "if": TESTED_GATE_IF, **jobs[g]}
    return {TESTED_TREE_JOB: tested_tree_job(f"CI / {tested[0]}"), **jobs}


def gate_ends(gates):
    """The gates a later job needs: each one no gathering gate gathers, as a gathered gate's red is its
    gathering gate's."""
    gathered = {n for job in gates.values() for n in needs_list(job)}
    return [g for g in gates if g not in gathered]


def needs_list(job):
    needs = job.get("needs", [])
    return [needs] if isinstance(needs, str) else list(needs)


def needing(jobs):
    """`needs` with one job reads as a scalar, as a person writes it."""
    return jobs[0] if len(jobs) == 1 else jobs


# A protected main takes no push from the job's own token (homelab HL-1140), so a repo whose main
# forgejo_branch_protections guards releases through its deploy key, the one pusher the rule allows
# (deploy_key_push), as the trading repos do (HL-797). Reads stay on HTTPS with the job's token, and
# only a push is rewritten to SSH. homelab's forgejo role makes the key and writes both secrets for each
# repo in forgejo_release_deploy_keys; the host key comes from the forge itself, never a copy here.
RELEASE_PUSH = ("token", "deploy_key")
DEPLOY_KEY_PUSH_ENV = {
    "GIT_CONFIG_COUNT": "2",
    "GIT_CONFIG_KEY_1": "url.ssh://git@forgejo.lepaux.com:2222/.pushInsteadOf",
    "GIT_CONFIG_VALUE_1": "https://forgejo.lepaux.com/",
    "RELEASE_DEPLOY_KEY": "${{ secrets.RELEASE_DEPLOY_KEY }}",
    "RELEASE_KNOWN_HOSTS": "${{ secrets.RELEASE_KNOWN_HOSTS }}",
}
DEPLOY_KEY_PUSH_RUN = (
    "set -eu\n"
    '[ "$GITHUB_SERVER_URL" = https://forgejo.lepaux.com ] \\\n'
    '  || { echo "::error::the push rewrite names forgejo.lepaux.com, the server is $GITHUB_SERVER_URL"; exit 1; }\n'
    '[ -n "$RELEASE_DEPLOY_KEY" ] && [ -n "$RELEASE_KNOWN_HOSTS" ] || {\n'
    '  echo "::error::RELEASE_DEPLOY_KEY or RELEASE_KNOWN_HOSTS is not set (homelab forgejo_release_deploy_keys, converge srv-apps)"; exit 1; }\n'
    'keys="$(mktemp -d)"\n'
    "trap 'rm -rf \"$keys\"' EXIT\n"
    """printf '%s\\n' "$RELEASE_DEPLOY_KEY" > "$keys/id"; chmod 600 "$keys/id"\n"""
    """printf '%s\\n' "$RELEASE_KNOWN_HOSTS" > "$keys/known_hosts"\n"""
    "unset RELEASE_DEPLOY_KEY RELEASE_KNOWN_HOSTS\n"
    'export GIT_SSH_COMMAND="ssh -i $keys/id -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes'
    ' -o UserKnownHostsFile=$keys/known_hosts"\n'
    f"{SEMANTIC_RELEASE}\n"
)


def release_push_key(repo, entry):
    """Whether the release pushes with the repo's deploy key; `token`, the default, is the job's own."""
    mode = entry.get("release_push", "token")
    if mode not in RELEASE_PUSH:
        raise RenderError(f"{repo}: release_push must be one of {list(RELEASE_PUSH)}, not {mode!r}")
    return mode == "deploy_key"


def release_job(gates, install=False, release_env=None, version_output=False, push_only=False, install_env=None,
                deploy_key=False):
    """`push_only`: the file triggers on a push alone, so the condition is the trigger's already.
    `install_env`: the Install step's own env, for a package whose dependencies are private (homelab
    HL-945: a read token), so the push token in release_env never reaches `npm ci`.
    `deploy_key`: the release commit and tag ride SSH as the repo's deploy key (release_push)."""
    steps = [RELEASE_CHECKOUT]
    if install:
        # npm publish's prepublishOnly builds, so this job needs the dependencies too. No scripts,
        # as `prepare` would install husky before the release commit, which would then run the hooks.
        steps.append({"name": "Install", **({"env": install_env} if install_env else {}),
                      "run": "npm ci --no-audit --no-fund --ignore-scripts"})
    env = {**GIT_AUTH, "FORGEJO_TOKEN": "${{ github.token }}", **(release_env or {})}
    if deploy_key:
        clash = set(env) & set(DEPLOY_KEY_PUSH_ENV) - {"GIT_CONFIG_COUNT"}
        if clash:
            raise RenderError(f"release_env sets {sorted(clash)}, which the deploy-key push owns")
        env.update(DEPLOY_KEY_PUSH_ENV)
    steps.append({
        "name": "Run semantic-release (forge)",
        "env": env,
        "run": DEPLOY_KEY_PUSH_RUN if deploy_key else SEMANTIC_RELEASE,
    })
    job = {"needs": needing(gate_ends(gates))} if gates else {}
    if not push_only:
        job["if"] = "github.event_name == 'push'"
    job.update({
        "runs-on": runs_on("medium"),
        "timeout-minutes": 15,
    })
    if version_output:
        job["outputs"] = {"version": "${{ steps.released.outputs.version }}"}
        # A release leaves its tag on HEAD, and a push that releases nothing leaves none.
        steps.append({
            "name": "Read the released version",
            "id": "released",
            "run": (
                "set -eu\n"
                "if tag=$(git describe --exact-match --tags HEAD 2>/dev/null); then\n"
                '  echo "version=${tag#v}" >> "$GITHUB_OUTPUT"\n'
                "fi\n"
            ),
        })
    job["steps"] = steps
    return job


def tag_checkout():
    """The image is built from what the release job tagged, which is past github.sha by the release commit."""
    env = {k: v for k, v in CHECKOUT["env"].items() if k not in ("REF", "SHA")}
    env["REF"] = "refs/tags/v${{ needs.release.outputs.version }}"
    return {
        "name": "Check out the release tag (plain git)",
        "env": env,
        "run": (
            "set -eu\n"
            '[ -z "$(ls -A)" ] || { echo "::error::workspace not empty"; exit 1; }\n'
            "git init -q .\n"
            'git fetch -q --depth=50 "$REPO_URL" "+$REF:refs/remotes/origin/ref"\n'
            "git checkout -q --detach refs/remotes/origin/ref\n"
        ),
    }


def build_step(repo, entry, version):
    env = {**push_env(repo, entry), **entry.get("image_env", {})}
    if version:
        env["VERSION"] = "${{ needs.release.outputs.version }}"
    return {"name": "Build and push", "id": "build", "env": env, "run": BUILD_IMAGE}


def deploy_job(deploy_step_run, url):
    return {
        "needs": "docker",
        "runs-on": runs_on("medium"),
        "timeout-minutes": 30,
        "steps": [{
            "name": "Trigger deploy webhook",
            "shell": "bash",
            "env": {
                "URL": url,
                "KEY": "${{ secrets.WEBHOOK_DEPLOY_KEY }}",
                "RETRIES": "3",
                "DELAY": "30",
                "DEPLOY_TIMEOUT": "900",
            },
            "run": deploy_step_run,
        }],
    }


# HL-1295: the image goes live only through jidoka-workspace's release test. The repo's own script
# (Jidoka's JID-594) starts that test, waits for its end and is green only if it is, so this job's end is still
# the deploy's. It gives up at 120 minutes, and the job's limit leaves it the time to say so. Today the CI
# runners stop any job at 90 (homelab HL-137), so a wait past that ends red without the script's own words.
RELEASE_TEST = ".forgejo/prove-release.py"


def release_test_job():
    return {
        "runs-on": runs_on("medium"),
        "timeout-minutes": 130,
        "steps": [CHECKOUT, {
            "name": "Test the image, which deploys a green one unless production is newer",
            "env": {
                "DIGEST": "${{ needs.image.outputs.digest }}",
                "PROVE_DISPATCH_TOKEN": "${{ secrets.PROVE_DISPATCH_TOKEN }}",
            },
            "run": f"python3 -I {RELEASE_TEST}",
        }],
    }


def registry_of(entry):
    return entry.get("registry", "ghcr")


def push_env(repo, entry):
    """The push credential, and on the forge the image's name, for the one step that pushes."""
    if registry_of(entry) == "ghcr":
        return {"GHCR_WRITE_TOKEN": "${{ secrets.GHCR_WRITE_TOKEN }}"}
    return {
        "IMAGE": f"{FORGE_REGISTRY}/dlepaux/{repo}",
        "FORGE_REGISTRY_USER": "${{ vars.FORGE_REGISTRY_USER }}",
        "FORGE_REGISTRY_TOKEN": FORGE_TOKEN,
    }


# Whichever registry, a script names its image for :latest and never pushes it (latest_faults).
# A forge repo's own .forgejo/build-image.sh receives the push step's env: IMAGE (the forge path),
# FORGE_REGISTRY_USER and the owner-wide FORGE_REGISTRY_TOKEN. Its contract: push to "$IMAGE", log in
# with the token on stdin, and hand the token to nothing else, a scanner's pull included (trivy's
# TRIVY_PASSWORD, a `-e` into another container), since that token could overwrite any image. The
# image family's script also reads PUBLISH, and the token is set exactly when PUBLISH is true, so it
# checks the token and logs in past that test only: a pull request's build has neither. An images
# repo's script names its other images from "$IMAGE" (dinle's worker: "$IMAGE-worker").
# sync-repos.sh --check holds each forge repo's script to it.
FORGE_SCRIPT_LOGIN = (
    """printf '%s' "$FORGE_REGISTRY_TOKEN" | docker login forgejo.lepaux.com -u "$FORGE_REGISTRY_USER" --password-stdin"""
)


def forge_script_commands(script):
    """The script's commands as bash splits them at newlines: comments dropped (a `#` that starts a word
    outside quotes, to the end of its line), a backslash-newline joined, and a newline inside quotes
    kept within its command. So a multi-line `docker buildx build` is read as the one command it is,
    and neither `... . # --push` nor a backslash followed by a space passes as a push (HL-881)."""
    commands, cur, quote, i, n = [], [], "", 0, len(script)
    while i < n:
        ch = script[i]
        if quote == "'":
            quote = "" if ch == "'" else quote
        elif ch == "\\" and i + 1 < n:
            if script[i + 1] != "\n":
                cur.append(script[i:i + 2])
            i += 2
            continue
        elif quote == '"':
            quote = "" if ch == '"' else quote
        elif ch in "'\"":
            quote = ch
        elif ch == "#" and (not cur or cur[-1][-1] in " \t;&|()"):
            while i < n and script[i] != "\n":
                i += 1
            continue
        elif ch == "\n":
            commands.append("".join(cur))
            cur = []
            i += 1
            continue
        cur.append(" " if ch == "\n" else ch)
        i += 1
    commands.append("".join(cur))
    return [c.strip() for c in commands if c.strip()]


def forge_command_pushes(command):
    """Whether one command pushes an image. A `docker buildx build` (or bake) pushes only through
    --push, an --output carrying push=true, or type=registry (which implies it). Without one it only
    builds, which is how a push-by-digest leg goes wrong when push=true is dropped (HL-881)."""
    if re.search(r'docker (image push|push|manifest push|buildx imagetools create)\b', command):
        return True
    if not re.search(r'docker buildx (build|bake)\b', command):
        return False
    return bool(re.search(r'--push\b|(?<![\w-])push=true\b|(?<![\w-])type=registry\b', command))


def latest_faults(script):
    """A build script, GHCR's or the forge's, never moves :latest: it writes `latest=<the ref it pushed>`
    to $GITHUB_OUTPUT, and the rendered move step moves :latest there while the run's commit is still
    the head (HL-1221). A script that pushed :latest itself would let an older run's image land last."""
    code = forge_script_commands(script)
    pushes_latest = [c for c in code if re.search(r':latest(?![\w.-])', c) and not c.startswith("echo ")]
    return [f"moves :latest itself (write latest=<ref> to $GITHUB_OUTPUT instead): {c}" for c in pushes_latest]


def forge_script_faults(script):
    """What a forge build script does against that contract, one line per fault; empty if it holds."""
    faults = latest_faults(script)
    if "ghcr.io" in script or "GHCR_WRITE_TOKEN" in script:
        faults.append("still names GHCR (ghcr.io or GHCR_WRITE_TOKEN)")
    # A static read, not dataflow: the script must push, and use $IMAGE beyond its `:?` guard. Comments
    # count for neither, and a guard alone once passed as a push (GS-116).
    code = forge_script_commands(script)
    if not any(forge_command_pushes(cmd) for cmd in code):
        faults.append("does not push")
    # An untagged push is reachable only by the digest the build wrote out (MK-1472's legs, HL-881).
    by_digest = [c for c in code if forge_command_pushes(c) and re.search(r'(?<![\w-])push-by-digest=true\b', c)]
    reads_digest = any("containerimage.digest" in c for c in code)
    if by_digest and not (reads_digest and all("--metadata-file" in c for c in by_digest)):
        faults.append("pushes by digest but reads no digest back from --metadata-file")
    if not any(re.search(r'\$\{?IMAGE\b', ln) and not re.fullmatch(r': "\$\{IMAGE:\?[^}$`]*\}"', ln) for ln in code):
        faults.append("does not push to $IMAGE")
    if FORGE_SCRIPT_LOGIN not in script:
        faults.append("does not log in with the token on stdin")
    # After the login the token also sits in $DOCKER_CONFIG/config.json, so a container given that
    # config holds it too. This reads names only: a host tool that finds the exported DOCKER_CONFIG
    # on its own (a host-side `trivy image` after the login) is beyond a static check, which is why
    # the contract puts any scan before the login.
    for cmd in code:
        if re.search(r'docker (run|create)\b', cmd) and re.search(r'DOCKER_CONFIG|config\.json|\.docker\b', cmd):
            faults.append(f"hands the registry login on: {cmd}")
    for line in script.splitlines():
        stripped = line.strip()
        if "FORGE_REGISTRY_TOKEN" not in stripped or stripped == FORGE_SCRIPT_LOGIN:
            continue
        if not re.fullmatch(r': "\$\{FORGE_REGISTRY_TOKEN:\?[^}$`]*\}"', stripped):
            faults.append(f"hands the token on: {stripped}")
    return faults


def multi_arch_jobs(job_id, repo, entry, guard, checkout, version):
    """One leg per architecture, then a job under the plain name that merges their digests, so
    whatever follows `docker` follows the manifest. A failed leg leaves no manifest at all."""
    if "image_env" in entry:
        raise RenderError(f"{repo}: multi_arch carries no image_env, as a leg's build takes only its own args")
    leg_script, merge_script = (BUILD_LEG, MERGE_LEGS) if registry_of(entry) == "ghcr" else (FORGE_BUILD_LEG, FORGE_MERGE_LEGS)
    needs = guard.get("needs", [])
    # On the forge, push_env names the image, over GHCR's.
    env = {"IMAGE": f"ghcr.io/dlepaux/{repo}", **push_env(repo, entry)}
    if version:
        env["VERSION"] = "${{ needs.release.outputs.version }}"
    legs = {
        f"{job_id}-{arch}": {
            **guard,
            "runs-on": runs_on("heavy", arch),
            "timeout-minutes": entry["image_timeout"],
            "outputs": {"digest": "${{ steps.leg.outputs.digest }}"},
            "steps": [checkout, {
                "name": f"Build and push {platform} by digest",
                "id": "leg",
                "env": {**env, "PLATFORM": platform},
                "run": leg_script,
            }],
        }
        for arch, platform in IMAGE_PLATFORMS.items()
    }
    merge_env = {**env, **{f"DIGEST_{a.upper()}": f"${{{{ needs.{job_id}-{a}.outputs.digest }}}}" for a in IMAGE_PLATFORMS}}
    # No condition of its own: it needs both legs, which carry the guard, so past a skipped leg the
    # server skips it, where an `if:` would hold a runner only to skip it there (HL-798).
    merge = {
        "needs": ([needs] if isinstance(needs, str) else needs) + list(legs),
        "runs-on": runs_on("medium"),
        "timeout-minutes": 10,
        "outputs": LATEST_OUTPUT,
        "steps": [
            {"name": "Merge into one manifest", "id": "merge", "env": merge_env, "run": merge_script},
            move_latest_step(repo, entry, "merge", release_guard(entry) if version else "true", True, credential_of(env)),
        ],
    }
    return {**legs, job_id: merge}


def smoke_jobs(repo, entry):
    """A check of the published image, on each architecture's own hardware: no emulation stands in
    for the binary a host will run. On GHCR it pulls with the push token, the repo's only one there; on
    the forge with the read token (FORGE_READ_TOKEN), as the push token could overwrite any image.
    Either way under its own config. No condition: docker succeeds only on a release, so needing it is
    the guard, and the server skips it past a skipped docker without a runner (HL-798)."""
    if registry_of(entry) == "ghcr":
        image = "ghcr.io/${{ github.repository }}"
        credential = {"GHCR_WRITE_TOKEN": "${{ secrets.GHCR_WRITE_TOKEN }}"}
        login, login_line = GHCR_LOGIN, GHCR_LOGIN_LINE
    else:
        image = f"{FORGE_REGISTRY}/dlepaux/{repo}"
        credential = {"FORGE_REGISTRY_USER": "${{ vars.FORGE_REGISTRY_USER }}", "FORGE_PACKAGE_READ_TOKEN": FORGE_READ_TOKEN}
        login, login_line = FORGE_READ_LOGIN, FORGE_READ_LOGIN_LINE
    return {
        f"smoke-{arch}": {
            "needs": ["release", "docker"],
            "runs-on": runs_on("heavy", arch),
            "timeout-minutes": 10,
            "steps": [{
                "name": f"Smoke {platform}",
                "env": {
                    "IMAGE": image,
                    "VERSION": "${{ needs.release.outputs.version }}",
                    "PLATFORM": platform,
                    **credential,
                },
                "run": (
                    "set -euo pipefail\n"
                    + login +
                    """trap 'rm -rf "$DOCKER_CONFIG"' EXIT\n"""
                    + login_line
                    + entry["image_smoke"]
                ),
            }],
        }
        for arch, platform in IMAGE_PLATFORMS.items()
    }


def every_push_guard(gates, push_only=False):
    """A site whose content lives in its image ships every push, so a commit no release follows is built too.

    `always()` because release is skipped on a schedule or a dispatch, and a skipped need otherwise skips
    this job; the gates are then named, so it still cannot publish past a red one. Named events, as a
    pull request must never publish :latest, and main only, as a dispatch names any branch. A release's
    own commit is the docker job's.

    In a file that triggers on a push alone there is no skipped release to let through, so the job needs
    every gate and the release green, which is the default rule, and only the version is left to read.
    """
    needs = gate_ends(gates) + ["release"]
    if push_only:
        return {"needs": needs, "if": "needs.release.outputs.version == ''"}
    green = " && ".join(f"needs.{g}.result == 'success'" for g in gate_ends(gates))
    return {
        "needs": needs,
        "if": (
            f"always() && {green} && ({REBUILD_EVENTS}"
            " || (github.event_name == 'push' && needs.release.result == 'success'"
            " && needs.release.outputs.version == ''))"
        ),
    }


def check_service(repo, entry):
    # image_env is merged after the push env, so a key in both would replace the credential or the image.
    push_keys = set(push_env(repo, {"registry": "ghcr"})) | set(push_env(repo, {"registry": "forge"}))
    clash = sorted(set(entry.get("image_env", {})) & push_keys)
    if clash:
        raise RenderError(f"{repo}: image_env may not set {clash}, the push step's own credential and image")
    if "image_smoke" in entry and not entry.get("multi_arch", False):
        raise RenderError(f"{repo}: image_smoke needs multi_arch, whose legs it checks")
    if entry.get("multi_arch", False) and "image_arch" in entry:
        raise RenderError(f"{repo}: multi_arch builds both arches, image_arch picks the one")
    if entry.get("multi_arch", False) and "image_on_every_push" in entry:
        raise RenderError(f"{repo}: image_on_every_push is for one image, not two legs and a merge")
    # The arch the image runs on: vps-edge is x86_64, and the render's default is the arm64 pool.
    if entry.get("image_arch", "arm64") not in IMAGE_PLATFORMS:
        raise RenderError(f"{repo}: image_arch must be one of {sorted(IMAGE_PLATFORMS)}")
    every_push = entry.get("image_on_every_push", False)
    deploy_rebuild = entry.get("deploy_rebuild", False)
    if deploy_rebuild and "deploy_url" not in entry:
        raise RenderError(f"{repo}: deploy_rebuild needs a deploy_url")
    if every_push and "deploy_url" in entry and not deploy_rebuild:
        raise RenderError(f"{repo}: image_on_every_push needs deploy_rebuild, or a push builds and never ships")
    if not isinstance(entry.get("evals_trigger", False), bool):
        raise RenderError(f"{repo}: evals_trigger must be true or false, not {entry['evals_trigger']!r}")


def service_publishers(repo, entry, gates, events):
    """docker, its smoke and rebuild, each only where the file's events can run it: a job whose
    condition rules out every event the file triggers on would only hold a runner to skip itself."""
    push_only = events == {"push"}
    every_push = entry.get("image_on_every_push", False)
    builds_release = "push" in events
    rebuilds = bool(events & {"schedule", "workflow_dispatch"}) or (builds_release and every_push)
    docker_guard = {"needs": "release", "if": "needs.release.outputs.version != ''"}
    # Every gate, as for a release: a rebuild moves :latest too, so it may not publish past a red one.
    rebuild_guard = {"needs": needing(gate_ends(gates))} if gates else {}
    # Named, not `!= 'push'`: a pull request must never publish :latest.
    rebuild_guard["if"] = REBUILD_EVENTS
    if every_push and builds_release:
        rebuild_guard = every_push_guard(gates, push_only)
    jobs = {}
    if entry.get("multi_arch", False):
        if builds_release:
            jobs.update(multi_arch_jobs("docker", repo, entry, docker_guard, tag_checkout(), version=True))
            if "image_smoke" in entry:
                jobs.update(smoke_jobs(repo, entry))
        if rebuilds:
            jobs.update(multi_arch_jobs("rebuild", repo, entry, rebuild_guard, CHECKOUT, version=False))
        return jobs
    image_arch = entry.get("image_arch", "arm64")
    timeout = entry["image_timeout"]
    if builds_release:
        build = build_step(repo, entry, version=True)
        jobs["docker"] = {
            **docker_guard,
            "runs-on": runs_on("heavy", image_arch),
            "timeout-minutes": timeout,
            "outputs": LATEST_OUTPUT,
            "steps": [tag_checkout(), build, move_latest_step(repo, entry, "build", release_guard(entry), True, credential_of(build["env"]))],
        }
    if rebuilds:
        build = build_step(repo, entry, version=False)
        jobs["rebuild"] = {
            **rebuild_guard,
            "runs-on": runs_on("heavy", image_arch),
            "timeout-minutes": timeout,
            "outputs": LATEST_OUTPUT,
            "steps": [CHECKOUT, build, move_latest_step(repo, entry, "build", "true", True, credential_of(build["env"]))],
        }
    return jobs


def service_deploy(entry, jobs, deploy_step_run):
    """The deploy follows whichever builds this file carries, or is absent when it carries none."""
    builders = [j for j in ("docker", "rebuild") if j in jobs and (j == "docker" or entry.get("deploy_rebuild", False))]
    if "deploy_url" not in entry or not builders:
        return None
    deploy = deploy_job(deploy_step_run, entry["deploy_url"])
    # A rebuild that found its branch moved on left :latest alone, and the newer run deploys (HL-1221).
    rebuilt = "needs.rebuild.outputs.latest == 'true'"
    if builders == ["docker"]:
        # A release a newer one overtook leaves :latest to it, and this deploy then redeploys the newest
        # :latest, which is harmless. Gating it would take a runner on every push to evaluate (HL-798),
        # so the default rule (every need green) stays the whole condition.
        return {**deploy, "needs": "docker"}
    if builders == ["rebuild"]:
        return {**deploy, "needs": "rebuild", "if": rebuilt}
    # The image roller leaves a webhook-deployed service to its pipeline, so a rebuild no deploy
    # follows never reaches the host. Either build published, and the other was skipped, so the
    # default rule that a skipped need skips the job would never deploy.
    return {
        "needs": builders,
        "if": f"always() && (needs.docker.result == 'success' || (needs.rebuild.result == 'success' && {rebuilt}))",
        **{k: v for k, v in deploy.items() if k != "needs"},
    }


def evals_job():
    """After the release and beside the image: the evals build the server from its tag, not from the image."""
    return {
        "needs": "release",
        "if": "needs.release.outputs.version != ''",
        "runs-on": runs_on("medium"),
        "timeout-minutes": 5,
        "steps": [{
            "name": "Ask for the evals",
            "env": {"URL": EVALS_URL, "KEY": "${{ secrets.EVALS_TRIGGER_KEY }}"},
            "run": EVALS_RUN,
        }],
    }


def service_workflow(repo, entry, deploy_step_run, events=SERVICE_EVENTS):
    """The whole service for `events`. With every event it is the one workflow the tests reason about;
    sync-repos.sh writes it as SERVICE_FILES, each the same render for its own events."""
    check_service(repo, entry)
    events = frozenset(events)
    if not events or events - set(SERVICE_EVENTS):
        raise RenderError(f"{repo}: events {sorted(events)} are not a service's")
    gates = gate_jobs(repo, entry)
    jobs = dict(gates)
    if "push" in events:
        jobs["release"] = release_job(gates, version_output=True, push_only=events == {"push"},
                                      deploy_key=release_push_key(repo, entry))
    jobs.update(service_publishers(repo, entry, gates, events))
    deploy = service_deploy(entry, jobs, deploy_step_run)
    if deploy:
        jobs["deploy"] = deploy
    if entry.get("evals_trigger", False) and "push" in events:
        jobs["evals"] = evals_job()
    # A pull request never publishes a site, and a push is to main, as its trigger says.
    if "site" in entry and events - {"pull_request"}:
        site = site_job(repo, entry["site"])
        jobs["publish-site"] = {k: v for k, v in site.items() if k != "if"} if events == {"push"} else site
    triggers = {**GATED_TRIGGERS, "schedule": [{"cron": schedule.cron(repo, "1")}]}
    # No concurrency group, though these repos queued under GitHub: a queued job's runner finds no task
    # and exits, and ci-dispatch never retries it (HL-738). Nor Forgejo's default cancel of the older push,
    # which hid the older commit's faults (HL-1221): every run finishes, and the move step keeps :latest
    # in commit order (with_no_cancel, MOVE_LATEST_PY).
    note = REBUILD_DEPLOY_NOTE if entry.get("deploy_rebuild", False) else NO_REBUILD_DEPLOY_NOTE
    on = {e: t for e, t in triggers.items() if e in events}
    return {"name": "CI/CD", "on": on, "jobs": jobs}, SERVICE_NOTE + note + (SPLIT_NOTE if len(events) < len(SERVICE_EVENTS) else "")


def package_workflow(repo, entry):
    gates = gate_jobs(repo, entry)
    jobs = dict(gates)
    install_env = entry.get("release_install_env")
    if install_env is not None:
        if not entry.get("release_install", False):
            raise RenderError(f"{repo}: release_install_env needs release_install: true")
        if not isinstance(install_env, dict) or not install_env:
            raise RenderError(f"{repo}: release_install_env must be a non-empty mapping")
        # An install only reads: the push token stays on the semantic-release step alone.
        if "FORGE_REGISTRY_TOKEN" in str(install_env):
            raise RenderError(f"{repo}: release_install_env must not carry FORGE_REGISTRY_TOKEN")
    jobs["release"] = release_job(
        gates, install=entry.get("release_install", False), release_env=entry.get("release_env"),
        install_env=install_env, deploy_key=release_push_key(repo, entry))
    return {"name": "CI/CD", "on": GATED_TRIGGERS, "jobs": jobs}, ""


def image_workflow(repo, entry, deploy_step_run):
    """A pull request may build, so a review covers what will ship, but never holds the push token.
    On the forge, PUBLISH is FORGE_PUBLISHES itself, which this family's triggers make the same runs as
    GHCR's condition, so the token is set exactly when the script may push."""
    release_test = entry.get("release_test", False)
    if not isinstance(release_test, bool):
        raise RenderError(f"{repo}: release_test must be true or false, not {release_test!r}")
    if release_test and "deploy_url" in entry:
        raise RenderError(f"{repo}: release_test and deploy_url are two ways to ship, and one would go round the test")
    if release_test and registry_of(entry) != "forge":
        raise RenderError(f"{repo}: release_test needs registry: forge, where its service reads the image")
    ships = release_test or "deploy_url" in entry
    gates = gate_jobs(repo, entry)
    side_builds = side_image_pull_request_jobs(repo, entry)
    if side_builds:
        gates = gather_side_builds(repo, gates, side_builds)
    job = {"needs": needing(gate_ends(gates))}
    if not entry.get("image_on_pull_request", False):
        job["if"] = "github.event_name != 'pull_request'"
    if registry_of(entry) == "ghcr":
        publishes = f"{ON_MAIN} && github.event_name != 'pull_request'"
        env = {
            "PUBLISH": f"${{{{ {publishes} }}}}",
            "GHCR_WRITE_TOKEN": "${{ github.event_name != 'pull_request' && secrets.GHCR_WRITE_TOKEN || '' }}",
        }
    else:
        publishes = FORGE_PUBLISHES
        env = {"PUBLISH": f"${{{{ {publishes} }}}}", **push_env(repo, entry)}
    job.update({
        "runs-on": runs_on("heavy"),
        "timeout-minutes": entry["image_timeout"],
        "outputs": {**LATEST_OUTPUT, "digest": "${{ steps.latest.outputs.digest }}"} if release_test else LATEST_OUTPUT,
        "steps": [CHECKOUT, {"name": "Build, and publish from main", "id": "build", "env": env, "run": BUILD_IMAGE},
                  # A script may name no ref (a versioned tag alone: hermes-image), unless a deploy follows it,
                  # which must then fail loudly, not wait forever on a move that never comes.
                  move_latest_step(repo, entry, "build", "true", ships, credential_of(env), env["PUBLISH"],
                                   names_digest=release_test)],
    })
    jobs = {**gates, "image": job, **side_image_jobs(repo, entry, gates, publishes, env)}
    for name, builds in side_builds.items():
        if set(builds) & set(jobs):
            raise RenderError(f"{repo}/{name}: its pull request jobs {sorted(builds)} take a name another job has")
        jobs.update(builds)
    if ships:
        # The same condition as PUBLISH: what the image job did not publish must not be deployed, nor
        # what it published while the branch had moved on, as :latest stayed for the newer run.
        jobs["deploy"] = {
            **(release_test_job() if release_test else deploy_job(deploy_step_run, entry["deploy_url"])),
            "needs": "image",
            "if": f"({publishes}) && needs.image.outputs.latest == 'true'",
        }
        if release_test:
            # The test also pulls the side images of the same commit, so it waits for them. It runs when one
            # failed, and is red by itself then: jidoka-web reads a skipped deploy beside a green image as main
            # having moved on, and would wait for a later run instead.
            jobs["deploy"]["needs"] = needing(["image", *entry.get("side_images", {})])
            jobs["deploy"]["if"] = f"!cancelled() && needs.image.result == 'success' && {jobs['deploy']['if']}"
    workflow = {"name": "CI", "on": GATED_TRIGGERS, "defaults": RUN_DEFAULTS, "jobs": jobs}
    return workflow, note_comment(entry["note"])


# A side image's job name, and the only env it may add: a repo variable, never a secret, since the push
# token is the one secret its step holds. `-image` is the images family's suffix, whose jobs build tags.
SIDE_IMAGE_NAME = re.compile(r"^[a-z][a-z0-9]*(-[a-z0-9]+)*$")
SIDE_IMAGE_ENV = re.compile(r"^\$\{\{ vars\.[A-Z][A-Z0-9_]* \}\}$")


def side_image_jobs(repo, entry, gates, publishes, push_step_env):
    """Images built beside the main one (JID-61's sandbox), each a job past every gate, on main only,
    which runs the repo's build script told its name. They publish what the server does not run, so a
    webhook deploy does not wait on them; a release test does, as it runs them. A pull request builds them only with `pull_request`, in jobs of their own."""
    side = entry.get("side_images", {})
    if not isinstance(side, dict):
        raise RenderError(f"{repo}: side_images must be a mapping of job name to its settings")
    jobs = {}
    for name, image in side.items():
        checked_keys(f"{repo}/{name}", image, {"timeout", "env", "arches", "pull_request"}, {"timeout"})
        legs = [f"{name}-{arch}" for arch in IMAGE_PLATFORMS] if "arches" in image else []
        if not SIDE_IMAGE_NAME.match(name) or name.endswith("-image") or {name, *legs} & (set(gates) | {"image", "deploy"}):
            raise RenderError(f"{repo}: side image {name!r} needs a job name of its own, without -image")
        env = image.get("env", {})
        if not isinstance(env, dict) or not all(
                isinstance(k, str) and isinstance(v, str) and SIDE_IMAGE_ENV.match(v) and k not in push_step_env
                for k, v in env.items()):
            raise RenderError(f"{repo}/{name}: env takes only new names set from a repo variable (${{{{ vars.NAME }}}})")
        if "arches" in image:
            jobs.update(side_image_legs(repo, entry, name, image, gates, publishes, {**push_step_env, **env}))
            continue
        jobs[name] = {
            "needs": needing(gate_ends(gates)),
            "if": publishes,
            "runs-on": runs_on("heavy"),
            "timeout-minutes": image["timeout"],
            "outputs": LATEST_OUTPUT,
            "steps": [CHECKOUT, {
                "name": f"Build and publish the {name} images",
                "id": "build",
                "env": {**push_step_env, **env},
                "run": f"{BUILD_IMAGE} {name}",
            }, move_latest_step(repo, entry, "build", "true", False, credential_of(push_step_env))],
        }
    return jobs


def side_image_legs(repo, entry, name, image, gates, publishes, step_env):
    """A side image on both arches (JID-103): multi_arch_jobs' shape, with the repo's script in both
    halves. Each leg runs `build-image.sh <name>` on its own arch's hardware for its PLATFORM, pushes
    by digest under no tag (FORGE_BUILD_LEG says why), and hands on `digests`, a line the script writes
    and alone reads, so the render names no image of the repo's. The merge, under the plain name, runs
    `build-image.sh <name>-merge` with each leg's line, and is the only job that tags. A leg's push by
    digest still needs the push token, as the fleet's legs do: on the forge it is owner-wide, so no
    token of a narrower write exists for it to hold instead (HL-1350)."""
    if image["arches"] != list(IMAGE_PLATFORMS):
        raise RenderError(f"{repo}/{name}: arches must be {list(IMAGE_PLATFORMS)}, as the merge joins both")
    legs = {
        f"{name}-{arch}": {
            "needs": needing(gate_ends(gates)),
            "if": publishes,
            "runs-on": runs_on("heavy", arch),
            "timeout-minutes": image["timeout"],
            "outputs": {"digests": "${{ steps.leg.outputs.digests }}"},
            "steps": [CHECKOUT, {
                "name": f"Build the {name} images for {platform} and push them by digest",
                "id": "leg",
                "env": {**step_env, "PLATFORM": platform},
                "run": f"{BUILD_IMAGE} {name}",
            }],
        }
        for arch, platform in IMAGE_PLATFORMS.items()
    }
    merge_env = {k: v for k, v in step_env.items() if k not in image.get("env", {})}
    merge_env.update({f"DIGESTS_{a.upper()}": f"${{{{ needs.{name}-{a}.outputs.digests }}}}" for a in IMAGE_PLATFORMS})
    # No condition of its own: past a skipped leg the server skips it without a runner (HL-798).
    merge = {
        "needs": gate_ends(gates) + list(legs),
        "runs-on": runs_on("medium"),
        "timeout-minutes": 10,
        "outputs": LATEST_OUTPUT,
        "steps": [CHECKOUT, {
            "name": f"Merge the {name} images' legs under their tags",
            "id": "build",
            "env": merge_env,
            "run": f"{BUILD_IMAGE} {name}-merge",
        }, move_latest_step(repo, entry, "build", "true", False, credential_of(step_env))],
    }
    return {**legs, name: merge}


# HL-1424: a side image with `pull_request` is also built by a pull request that changes one of its paths,
# so a broken one is red before main publishes it. Those jobs are apart from main's legs, which keep their
# own condition and always build main's commit again: a pull request's build, or its skip, proves nothing
# to main, whatever the tree check says (HL-1259). A pull request's code runs in these jobs, so their env is
# written out here, never taken from the push step's: PUBLISH is the word false, and no secret is named,
# not even in an expression that would read empty.
SIDE_IMAGE_PATH = re.compile(r"^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*/?$")
SIDE_CHANGED_IF = "github.event_name == 'pull_request'"
# What the pull request changed comes from git, since the run's token reads neither a pull request nor
# compare/ (HL-1221). It is read from the one commit the head and main last shared, so it covers every
# commit of the pull request, before and after a rebase, and nothing main did since. `build=false` is
# written on the last line alone: every doubt, a path the head does not hold included, builds.
SIDE_CHANGED_RUN = r'''set -u
build() {
  echo "::notice::$1, so this run builds the $NAME images"
  echo "build=true" >> "$GITHUB_OUTPUT"
  exit 0
}
[ -z "$(ls -A)" ] || build "the workspace is not empty"
git init -q . && timeout 60 git fetch -q --filter=blob:none "$REPO_URL" "$SHA" "+refs/heads/main:refs/remotes/origin/main" \
  || build "the commits could not be fetched"
base="$(git merge-base --all refs/remotes/origin/main "$SHA")" || build "$SHA shares no commit with main"
[ "$(printf '%s\n' "$base" | wc -l)" -eq 1 ] || build "$SHA shares more than one last commit with main"
[ "$base" != "$SHA" ] || build "$SHA is already in main"
for path in $PATHS; do
  git rev-parse -q --verify "$SHA:${path%/}" > /dev/null || build "$SHA holds no $path"
  git diff-tree -r --quiet --no-renames "$base" "$SHA" -- ":(top,literal)${path%/}" || build "$path changed since $base"
done
echo "Nothing under $PATHS changed since $base: no $NAME image to build"
echo "build=false" >> "$GITHUB_OUTPUT"
'''
# A leg's image, kept as an artifact of its run for a day. The forge's own artifact protocol (v4), spoken
# here since upload-artifact sends blocks of 8 MiB and the nginx in front of the forge takes 1 MiB; the
# blocks are paced under its 20 requests a second. Every job of the runner's host shares that rate, image
# pulls included, so a 429 is waited out. The size the forge says it holds is the one proof of the whole: it
# answers ok to a merge that lost bytes, and an error to a second finalize whose first answer was lost.
# Declared gap (HL-1425): the forge never removes the blocks of an upload that died, which stay in its
# tmpv4<run> directory.
ARTIFACT_UPLOAD_PY = FORGE_CALL_PY + r'''
import base64, datetime, hashlib, uuid, zipfile

BLOCK, PACE = 1_000_000, 0.12
PAUSE = 5


def fail(message):
    # An upload's URL is signed: its query is a credential, and stays out of the log.
    print("::error::" + re.sub(r"\?\S*", "?...", message))
    sys.exit(1)


def ids():
    # The run's and the job's own ids, as the forge wrote them in the token it gave this job.
    try:
        payload = os.environ["ACTIONS_RUNTIME_TOKEN"].split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        run, job = re.search(r"Actions\.Results:(\d+):(\d+)", claims["scp"]).groups()
    except (KeyError, IndexError, ValueError, AttributeError):
        fail("the runner gave this step no artifact token it can read")
    return {"workflow_run_backend_id": run, "workflow_job_run_backend_id": job}


def send(*request):
    for _ in range(12):
        status, _, answer = call(*request)
        if status != 429:
            break
        time.sleep(PAUSE)
    return status, answer


def ask(method, **body):
    url = (os.environ["ACTIONS_RESULTS_URL"].rstrip("/")
           + "/twirp/github.actions.results.api.v1.ArtifactService/" + method)
    return send(url, {"Authorization": "Bearer " + os.environ["ACTIONS_RUNTIME_TOKEN"],
                      "Content-Type": "application/json"}, "POST", json.dumps({**IDS, **body}).encode())


def service(method, **body):
    status, answer = ask(method, **body)
    if status != 200:
        fail(f"the forge refused {method} (HTTP {status})")
    return json.loads(answer)


class Blocks:
    # What the zip writes, sent on a block at a time, so the runner's disk holds no second copy.
    def __init__(self, url):
        self.url, self.held, self.names, self.size, self.sha, self.sent = url, bytearray(), [], 0, hashlib.sha256(), 0.0
        self.attempt = uuid.uuid4().hex  # a rerun's block of the same name would be taken for this one

    def put(self, query, data):
        time.sleep(max(0.0, self.sent + PACE - time.monotonic()))
        self.sent = time.monotonic()
        status, _ = send(f"{self.url}&{query}", {"Content-Type": "application/octet-stream"}, "PUT", data)
        if status != 201:
            fail(f"the forge refused block {len(self.names)} of {len(data)} bytes (HTTP {status})")

    def block(self, data):
        name = f"{self.attempt}-{len(self.names):06d}"
        self.put(f"comp=block&blockid={name}", data)
        self.names.append(name)
        self.size += len(data)
        self.sha.update(data)

    def write(self, data):
        self.held += data
        while len(self.held) >= BLOCK:
            self.block(bytes(self.held[:BLOCK]))
            del self.held[:BLOCK]
        return len(data)

    def flush(self):
        pass

    def finish(self):
        if self.held:
            self.block(bytes(self.held))
        latest = "".join(f"<Latest>{n}</Latest>" for n in self.names)
        self.put("comp=blocklist", f"<BlockList>{latest}</BlockList>".encode())


name, path, started = os.environ["ARTIFACT"], os.environ["ARCHIVE"], time.monotonic()
if not os.path.isfile(path) or not os.path.getsize(path):
    fail(f"the build wrote no archive at {path}")
IDS = ids()
# The forge keeps whole days, rounded down: a day and a half is one.
expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=36)
made = service("CreateArtifact", name=name, version=4, expires_at=expires.strftime("%Y-%m-%dT%H:%M:%SZ"))
blocks = Blocks(made["signedUploadUrl"])
with zipfile.ZipFile(blocks, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as archive:
    archive.write(path, os.path.basename(path))
blocks.finish()
merged, _ = ask("FinalizeArtifact", name=name, size=str(blocks.size), hash=f"sha256:{blocks.sha.hexdigest()}")
kept = [a.get("size") for a in service("ListArtifacts", name_filter=name).get("artifacts", [])]
if kept != [str(blocks.size)]:
    fail(f"the forge holds {name} at {kept} bytes, not {blocks.size} (it answered the merge HTTP {merged})")
print(f"{name}: {os.path.getsize(path)} bytes kept for a day as {blocks.size}, in {len(blocks.names)} blocks "
      f"and {time.monotonic() - started:.0f} s")
'''
ARTIFACT_UPLOAD_RUN = "python3 -I - <<'PY'\n" + ARTIFACT_UPLOAD_PY.lstrip("\n") + "PY\n"


def side_image_pull_request(repo, name, image):
    """The `pull_request` setting of one side image, checked: its paths and the leg whose image is kept."""
    where, setting = f"{repo}/{name}: pull_request", image["pull_request"]
    if not isinstance(setting, dict):
        raise RenderError(f"{where} must be a mapping")
    checked_keys(where, setting, {"paths", "archive"}, {"paths"})
    if "arches" not in image:
        raise RenderError(f"{where} needs arches, as its builds are one leg per arch")
    paths = setting["paths"]
    if (not isinstance(paths, list) or not paths or len(set(map(str, paths))) != len(paths)
            or not all(isinstance(p, str) and SIDE_IMAGE_PATH.match(p) and not {".", ".."} & set(p.split("/")) for p in paths)):
        raise RenderError(f"{where}.paths takes a list of plain paths from the repo's root, each once")
    archive = setting.get("archive")
    if archive is not None:
        checked_keys(f"{where}.archive", archive, {"arch", "env"}, {"arch", "env"})
        if archive["arch"] not in IMAGE_PLATFORMS:
            raise RenderError(f"{where}.archive.arch must be one of {list(IMAGE_PLATFORMS)}")
        taken = {"PUBLISH", "IMAGE", "PLATFORM", *image.get("env", {})}
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*_ARCHIVE", str(archive["env"])) or archive["env"] in taken:
            raise RenderError(f"{where}.archive.env takes a new name ending in _ARCHIVE")
    return paths, archive


def side_image_pull_request_jobs(repo, entry):
    """By side image that asks for it, the jobs a pull request runs: did its paths change, then a leg per arch."""
    side = entry.get("side_images", {})
    if not isinstance(side, dict):
        return {}  # side_image_jobs refuses it
    builds = {}
    for name, image in side.items():
        if not isinstance(image, dict) or "pull_request" not in image:
            continue
        paths, archive = side_image_pull_request(repo, name, image)
        changed = f"{name}-changed"
        jobs = {changed: {
            "if": SIDE_CHANGED_IF,
            "runs-on": runs_on("medium"),
            "timeout-minutes": 5,
            "outputs": {"build": "${{ steps.changed.outputs.build }}"},
            "steps": [{
                "name": f"Does this pull request change the {name} images",
                "id": "changed",
                "env": {**GIT_AUTH, "REPO_URL": CHECKOUT["env"]["REPO_URL"], "SHA": "${{ github.sha }}",
                        "NAME": name, "PATHS": " ".join(paths)},
                "run": SIDE_CHANGED_RUN,
            }],
        }}
        for arch, platform in IMAGE_PLATFORMS.items():
            jobs[f"{name}-pr-{arch}"] = {
                "needs": changed,
                # A check that failed said nothing, so its legs build: only its `false` skips them.
                "if": f"!cancelled() && {SIDE_CHANGED_IF} && needs.{changed}.outputs.build != 'false'",
                "runs-on": runs_on("heavy", arch),
                "timeout-minutes": image["timeout"],
                "steps": side_build_steps(repo, name, image, arch, platform, archive),
            }
        builds[name] = jobs
    return builds


def side_build_steps(repo, name, image, arch, platform, archive):
    build = {
        "name": f"Build the {name} images for {platform} and publish nothing",
        "env": {"PUBLISH": "false", "IMAGE": f"{FORGE_REGISTRY}/dlepaux/{repo}", **image.get("env", {}), "PLATFORM": platform},
        "run": f"{BUILD_IMAGE} {name}",
    }
    if not archive or archive["arch"] != arch:
        return [CHECKOUT, build]
    kept = {"ARCHIVE": "${{ steps.archive.outputs.path }}"}
    build["env"][archive["env"]] = kept["ARCHIVE"]
    return [
        CHECKOUT,
        # On the job's own scratch disk, outside the checkout the build reads.
        {"name": "Name the archive", "id": "archive",
         "run": f'dir="$(mktemp -d)"\necho "path=$dir/{name}-{arch}.tar" >> "$GITHUB_OUTPUT"\n'},
        build,
        {"name": "Keep the image for a day", "env": {"ARTIFACT": f"{name}-{arch}", **kept}, "run": ARTIFACT_UPLOAD_RUN},
        {"name": "Remove the archive", "if": "always()", "env": kept,
         "run": '[ -z "$ARCHIVE" ] || rm -rf -- "$(dirname "$ARCHIVE")"\n'},
    ]


SIDE_GATHER_RUN = '''for side in $SIDE_IMAGES; do
  case "$EVENT:$side" in
    push:* | workflow_dispatch:*) ;; # main builds its own images past this gate, in jobs that go red themselves
    pull_request:*:arm64=success:x64=success) ;;
    pull_request:*:changed=success:build=false:arm64=skipped:x64=skipped) ;;
    *) echo "::error::on $EVENT the side image $side was neither built nor left unchanged"; failed=1 ;;
  esac
done
'''


def gather_side_builds(repo, gates, side_builds):
    """The gathering gate, waiting on a pull request's side image builds too: red unless each was built, or
    skipped because its paths did not change."""
    gathering = [g for g, spec in gates.items() if spec["steps"][0].get("name") == GATHER_STEP]
    if len(gathering) != 1:
        raise RenderError(f"{repo}: a side image's pull_request needs one gathering gate to hold its result")
    gate = gates[gathering[0]]
    step = gate["steps"][0]
    sides = " ".join(
        f"{name}:changed=${{{{ needs.{name}-changed.result }}}}:build=${{{{ needs.{name}-changed.outputs.build }}}}"
        + "".join(f":{arch}=${{{{ needs.{name}-pr-{arch}.result }}}}" for arch in IMAGE_PLATFORMS)
        for name in side_builds)
    step = {**step, "env": {**step["env"], "SIDE_IMAGES": sides, "EVENT": "${{ github.event_name }}"},
            "run": step["run"].replace("failed=0\n", "failed=0\n" + SIDE_GATHER_RUN, 1)}
    needs = needs_list(gate) + [job for builds in side_builds.values() for job in builds]
    return {**gates, gathering[0]: {**gate, "needs": needs, "steps": [step]}}


def images_workflow(repo, entry, deploy_step_run):
    """A release ships several images, each on its own architecture's hardware, and deploys after all of
    them. `always()` lets a hand dispatch past the release it skips; only a release or a dispatch builds,
    since a build moves a `latest` that something else may be pulling."""
    gates = gate_jobs(repo, entry)
    release = release_job(gates, version_output=True, deploy_key=release_push_key(repo, entry))
    green = " && ".join(f"needs.{g}.result == 'success'" for g in gate_ends(gates))
    version = "needs.release.outputs.version"
    guard = {
        "needs": gate_ends(gates) + ["release"],
        "if": (
            f"always() && {ON_MAIN} && {green} && (github.event_name == 'workflow_dispatch'"
            f" || (github.event_name == 'push' && needs.release.result == 'success' && {version} != ''))"
        ),
    }
    images = {}
    for name, image in entry["images"].items():
        checked_keys(f"{repo}/{name}", image, {"arch", "timeout"}, {"arch", "timeout"})
        build = {**build_step(repo, entry, True), "run": f"{BUILD_IMAGE} {name}"}
        images[f"{name}-image"] = {
            **guard,
            "runs-on": runs_on("heavy", image["arch"]),
            "timeout-minutes": image["timeout"],
            "outputs": LATEST_OUTPUT,
            "steps": [
                {**CHECKOUT, "if": f"{version} == ''"},
                {**tag_checkout(), "if": f"{version} != ''"},
                build,
                # A release's order is its version's; a dispatch builds main's commit, which must still be the head.
                move_latest_step(repo, entry, "build", f"${{{{ {version} != '' && 'release' || 'true' }}}}", True,
                                 credential_of(build["env"])),
            ],
        }
    deploy = {
        **deploy_job(deploy_step_run, entry["deploy_url"]),
        "needs": list(images),
        "if": "always() && " + " && ".join(
            f"needs.{j}.result == 'success' && needs.{j}.outputs.latest == 'true'" for j in images),
    }
    jobs = {**gates, "release": release, **images, "deploy": deploy}
    workflow = {"name": "CI", "on": GATED_TRIGGERS, "defaults": RUN_DEFAULTS, "jobs": jobs}
    return workflow, note_comment(entry["note"])


def tag_release_workflow(repo, entry):
    """A person tags the version, and the repo's own script publishes it, past green gates."""
    gates = gate_jobs(repo, entry)
    release = {
        "needs": needing(gate_ends(gates)),
        "if": TAG_PUSH,
        "runs-on": runs_on("heavy"),
        "timeout-minutes": entry["release_timeout"],
        "steps": [CHECKOUT, {
            "name": "Build and publish",
            "env": {"FORGEJO_TOKEN": "${{ github.token }}"},
            "run": entry["release_script"],
        }],
    }
    on = {**GATED_TRIGGERS, "push": {"branches": ["main"], "tags": ["v*"]}}
    workflow = {"name": "CI", "on": on, "defaults": RUN_DEFAULTS, "jobs": {**gates, "release": release}}
    return workflow, note_comment(entry["note"])


def publish_step(site_dir):
    """The upload, unless main moved past this commit: its newer run then publishes its own build (HL-1221)."""
    return {
        "name": "Publish",
        "id": "publish",
        "if": ON_MAIN,
        "env": {
            "DEPLOY_KEY": "${{ secrets.STATIC_SITE_DEPLOY_KEY }}",
            "KNOWN_HOSTS": "${{ secrets.STATIC_SITE_KNOWN_HOSTS }}",
            "RUN_TOKEN": "${{ github.token }}",
        },
        "run": (
            "set -euo pipefail\n"
            "rc=0\n"
            + HEAD_GUARD_RUN +
            'if [ "$rc" -eq 10 ]; then\n'
            '  echo "::notice::main moved past this commit, so its own run publishes the site"\n'
            '  echo "published=false" >> "$GITHUB_OUTPUT"; exit 0\n'
            'fi\n'
            '[ "$rc" -eq 0 ] || exit 1\n'
            '[ -n "${DEPLOY_KEY:-}" ] && [ -n "${KNOWN_HOSTS:-}" ] || {\n'
            '  echo "::error::STATIC_SITE_DEPLOY_KEY or STATIC_SITE_KNOWN_HOSTS is not set (homelab static_sites, converge srv-apps)"; exit 1; }\n'
            'dir="$(mktemp -d)"; trap \'rm -rf "$dir"\' EXIT\n'
            "# printf is a builtin: the key never appears in a process's argv.\n"
            """printf '%s\\n' "$DEPLOY_KEY" > "$dir/key"; chmod 600 "$dir/key"\n"""
            """printf '%s\\n' "$KNOWN_HOSTS" > "$dir/known_hosts"\n"""
            "# The receiver picks the site from the key, so the remote command is ignored; none is sent.\n"
            f'tar -cz -C {site_dir} . | ssh -T -i "$dir/key" -o IdentitiesOnly=yes -o BatchMode=yes \\\n'
            '  -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$dir/known_hosts" \\\n'
            f"  {EDGE}\n"
            'echo "published=true" >> "$GITHUB_OUTPUT"\n'
        ),
    }


# The served check reads the edge, which holds this run's upload only if it made one.
SERVED_IF = f"{ON_MAIN} && steps.publish.outputs.published == 'true'"


def site_job(repo, site):
    """A service's docs: its own job, so an edge that refuses the upload never holds a release back."""
    checked_keys(f"{repo}/site", site, GATE_KEYS | {"dir", "served"}, GATE_REQUIRED | {"dir", "served"})
    job = gate_job(repo, "site", {k: v for k, v in site.items() if k in GATE_KEYS})
    job["steps"] = job["steps"] + [publish_step(site["dir"]), {**site["served"], "if": SERVED_IF}]
    return {"if": ON_MAIN, **job}


def note_comment(note):
    return "".join(f"# {line}\n" if line else "#\n" for line in note.splitlines())


def verify_workflow(repo, entry):
    workflow = {"name": "CI", "on": GATED_TRIGGERS, "defaults": RUN_DEFAULTS, "jobs": gate_jobs(repo, entry)}
    return workflow, note_comment(entry["note"])


def pages_workflow(repo, entry):
    jobs = gate_jobs(repo, entry)
    if list(jobs) != ["publish"]:
        raise RenderError(f"{repo}: a site has the one job, publish, as its build and upload share a workspace")
    jobs["publish"]["steps"] = jobs["publish"]["steps"] + [
        publish_step(entry["site_dir"]), {**entry["served"], "if": SERVED_IF}]
    workflow = {"name": "Pages", "on": GATED_TRIGGERS, "defaults": RUN_DEFAULTS, "jobs": jobs}
    return workflow, note_comment(entry["note"])


def lint_workflow():
    workflow = {
        "name": "loopback-bindings-lint",
        "on": {
            "push": {
                "branches": ["main"],
                "paths": [
                    "docker-compose*.yml",
                    "loopback-bind.allowlist",
                    "scripts/check-loopback-bindings.sh",
                    ".forgejo/workflows/loopback-bindings-lint.yml",
                ],
            },
            "workflow_dispatch": {},
        },
        "jobs": {
            "lint": {
                "name": "check-loopback-bindings",
                "runs-on": runs_on("medium"),
                "timeout-minutes": 2,
                "steps": [CHECKOUT, {
                    "name": "Run loopback-binding lint",
                    "env": {"NO_COLOR": "1"},
                    "run": "bash scripts/check-loopback-bindings.sh",
                }],
            },
        },
    }
    return workflow, LINT_NOTE


def sources_lock_workflow():
    workflow = {
        "enable-email-notifications": True,
        "name": "sources-lock-trigger",
        "on": {
            # Its own file too, so a render change proves the call once.
            "push": {"branches": ["main"], "paths": ["config/services.yaml", f".forgejo/workflows/{SOURCES_LOCK_FILE}"]},
            "workflow_dispatch": {},
        },
        "jobs": {
            "trigger": {
                "name": "ask srv-apps to move its sources lock",
                "runs-on": runs_on("medium"),
                "timeout-minutes": 5,
                "steps": [{
                    "name": "Call the webhook's sources-lock service",
                    "env": {"URL": SOURCES_LOCK_URL, "KEY": "${{ secrets.SOURCES_LOCK_TRIGGER_KEY }}"},
                    "run": SOURCES_LOCK_RUN,
                }],
            },
        },
    }
    return HEADER + SOURCES_LOCK_NOTE + yaml.dump(with_no_cancel(workflow), Dumper=BlockDumper, sort_keys=False, width=1000,
                                                    allow_unicode=True)


def render_repo(repo, entry, deploy_step_run, events=SERVICE_EVENTS):
    """One workflow. `events` scopes a service's (see SERVICE_FILES); the other families have one file."""
    family = entry.get("family")
    if family not in FAMILY_KEYS:
        raise RenderError(f"{repo}: unknown family {family}")
    checked_keys(repo, entry, FAMILY_KEYS[family], ALWAYS_PRESENT[family])
    # Only the families whose FAMILY_KEYS carry `registry` get this far with one.
    if registry_of(entry) not in REGISTRIES:
        raise RenderError(f"{repo}: registry must be one of {list(REGISTRIES)}")
    if family != "service" and tuple(events) != SERVICE_EVENTS:
        raise RenderError(f"{repo}: only a service is split by event")
    if family == "service":
        workflow, note = service_workflow(repo, entry, deploy_step_run, events)
    elif family == "package":
        workflow, note = package_workflow(repo, entry)
    elif family == "image":
        workflow, note = image_workflow(repo, entry, deploy_step_run)
    elif family == "images":
        workflow, note = images_workflow(repo, entry, deploy_step_run)
    elif family == "tag-release":
        workflow, note = tag_release_workflow(repo, entry)
    elif family == "verify":
        workflow, note = verify_workflow(repo, entry)
    elif family == "pages":
        workflow, note = pages_workflow(repo, entry)
    else:
        workflow, note = lint_workflow()
    # Forgejo 15 mails a run only when its workflow opts in, and the forge is these repos' only CI.
    workflow = with_no_cancel({"enable-email-notifications": True, **workflow})
    return HEADER + note + yaml.dump(workflow, Dumper=BlockDumper, sort_keys=False, width=1000, allow_unicode=True)


def files_of(entry):
    family = entry.get("family")
    if family == "service":
        return list(SERVICE_FILES)
    if family not in WORKFLOW_FILE:
        raise RenderError(f"unknown family {family}")
    trigger = entry.get("sources_lock_trigger", False)
    if not isinstance(trigger, bool):
        raise RenderError(f"sources_lock_trigger must be true or false, not {trigger!r}")
    return [WORKFLOW_FILE[family]] + ([SOURCES_LOCK_FILE] if trigger else [])


def render_file(repo, entry, name, deploy_step_run):
    """The file sync-repos.sh writes as `name`."""
    if name not in files_of(entry):
        raise RenderError(f"{repo}: renders {files_of(entry)}, not {name}")
    if name == SOURCES_LOCK_FILE:
        checked_keys(repo, entry, FAMILY_KEYS[entry["family"]], ALWAYS_PRESENT[entry["family"]])
        return sources_lock_workflow()
    if entry["family"] == "service":
        return render_repo(repo, entry, deploy_step_run, SERVICE_FILES[name])
    return render_repo(repo, entry, deploy_step_run)


def deploy_step_source(ref):
    """The webhook step is deploy.yml's own, so tests/deploy-step's cases still describe what runs."""
    text = subprocess.run(
        ["git", "-C", HERE, "show", f"{ref}:.github/workflows/deploy.yml"],
        check=True, capture_output=True, text=True,
    ).stdout
    jobs = yaml.safe_load(text)["jobs"]
    steps = [s for job in jobs.values() for s in job["steps"] if s.get("name") == "Trigger deploy webhook"]
    if len(steps) != 1:
        raise RenderError("deploy.yml no longer has one Trigger deploy webhook step")
    return steps[0]["run"]


def load_table():
    with open(os.path.join(HERE, "repos.yml"), encoding="utf-8") as f:
        return yaml.safe_load(f)


def main(argv):
    table = load_table()
    if argv[1:] == ["--list"]:
        try:
            for repo, entry in table.items():
                for name in files_of(entry):
                    print(repo, name)
        except RenderError as e:
            print(f"render_repo.py: {e}", file=sys.stderr)
            return 1
        return 0
    checks = {"--check-forge-script": ("forge build script", forge_script_faults),
              "--check-latest": ("build script", latest_faults)}
    if len(argv) == 3 and argv[1] in checks:
        what, faults_of = checks[argv[1]]
        with open(argv[2], encoding="utf-8") as f:
            faults = faults_of(f.read())
        for fault in faults:
            print(f"{what} {argv[2]}: {fault}")
        return 1 if faults else 0
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    if argv[1] not in table:
        print(f"render_repo.py: {argv[1]} is not in repos.yml", file=sys.stderr)
        return 2
    try:
        run = deploy_step_source(os.environ.get("RENDER_REF", "v1"))
        sys.stdout.write(render_file(argv[1], table[argv[1]], argv[2], run))
    except (RenderError, subprocess.CalledProcessError) as e:
        print(f"render_repo.py: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
