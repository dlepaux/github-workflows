#!/usr/bin/env bash
# HL-711: forgejo/render_repo.py assembles each flipped repo's forge workflow. These cases hold what
# the render exists for: no job can test one commit and publish another, and a key or a family the
# render does not know fails it instead of being dropped.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

python3 - "$ROOT" <<'PY'
import copy, os, re, subprocess, sys, tempfile, textwrap
import yaml
root = sys.argv[1]
sys.path.insert(0, f"{root}/forgejo")
import render_repo as rr
from render import RenderError

table = rr.load_table()
DEPLOY = "deploy step from deploy.yml\n"
passed = failed = 0


def check(name, cond):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print(f"FAIL: {name}")


def refuses(name, repo, entry, word):
    try:
        rr.render_repo(repo, entry, DEPLOY)
    except RenderError as e:
        check(f"{name}: refused for the right reason ({e})", word in str(e))
    else:
        check(f"{name}: refused", False)


def plain(job_id):
    """A leg, or one of several images, answers to the rules of the job it builds for."""
    return "docker" if job_id.endswith("-image") else re.sub(r"-(arm64|x64)$", "", job_id)


def work(job):
    """The step a job exists for: its last, past the move of :latest that follows a build (HL-1221)."""
    return [s for s in job["steps"] if s.get("name") != "Move latest"][-1]


def work_move(job):
    """The step that moves :latest."""
    return next(s for s in job["steps"] if s.get("name") == "Move latest")


def checkouts(job):
    """The steps that check the repo out. The tree check (HL-1259) and a side image's path check (HL-1424)
    fetch commits and check nothing out."""
    return [s for s in job["steps"] if "git init" in (s.get("run") or "") and s.get("id") not in ("tree", "changed")]


def side_pull_request_jobs(entry):
    """The jobs a pull request alone runs, by the side images that ask for them (HL-1424)."""
    return {f"{name}{job}" for name, side in entry.get("side_images", {}).items() if "pull_request" in side
            for job in ("-changed", "-pr-arm64", "-pr-x64")}


def ends(entry):
    """The gates a later job needs: each one no gathering gate gathers (HL-1252)."""
    gathered = {g for spec in entry["gates"].values() for g in spec.get("gathers", [])}
    return {g for g in entry["gates"] if g not in gathered}


rendered = {r: yaml.safe_load(rr.render_repo(r, e, DEPLOY)) for r, e in table.items()}
# The gates a tree check vouches for, by repo (HL-1259).
TESTED_GATES = {r: set(spec["gathers"]) for r, e in table.items() for spec in e.get("gates", {}).values()
                if isinstance(spec, dict) and spec.get("tested_tree")}

for repo, wf in rendered.items():
    for job_id, job in wf["jobs"].items():
        for step in checkouts(job):
            where = f"{repo}/{job_id}"
            # A hand dispatch has no release to build, so it takes the commit, as a gate does.
            if plain(job_id) == "docker" and step.get("if") != "needs.release.outputs.version == ''":
                # The release commit sits past github.sha, so the image takes the tag it was given.
                check(f"{where} builds the release tag", step["env"]["REF"].startswith("refs/tags/v${{"))
                continue
            check(f"{where} pins the pushed commit", step["env"].get("SHA") == "${{ github.sha }}")
            check(f"{where} checks out that commit",
                  re.search(r'^git checkout -q (--detach|-B main) "\$SHA"$', step["run"], re.M) is not None)
            check(f"{where} proves HEAD is it", 'test "$(git rev-parse HEAD)" = "$SHA"' in step["run"])
        check(f"{repo}/{job_id} has a timeout", "timeout-minutes" in job)
        # Forgejo 17 evaluates a job's `if` on the server, skipping a false one without a runner, unless
        # it reads env or secrets, which only a runner has (homelab docs/ci-capacity.md, HL-1259).
        check(f"{repo}/{job_id}: its condition is the server's to evaluate",
              not re.search(r"\b(env|secrets)\.", str(job.get("if", ""))))
    check(f"{repo} mails a failed run", wf.get("enable-email-notifications") is True)
    check(f"{repo}: every `checkout` placeholder was replaced",
          "checkout" not in [s for j in wf["jobs"].values() for s in j["steps"]])

# What holds a publish behind its gates.
for repo, wf in rendered.items():
    jobs = wf["jobs"]
    if "release" not in jobs:
        continue
    gates = [j for j in jobs if plain(j) not in ("release", "docker", "rebuild", "deploy", "image", "smoke", "publish-site", "evals")]
    needs = jobs["release"].get("needs", [])
    needs = [needs] if isinstance(needs, str) else needs
    check(f"{repo}: release waits for every gate", sorted(needs) == sorted(gates))
    on_push = rr.TAG_PUSH if table[repo]["family"] == "tag-release" else "github.event_name == 'push'"
    check(f"{repo}: release runs on a push only", jobs["release"]["if"] == on_push)
    if "docker" in jobs and table[repo].get("multi_arch"):
        for job_id, first in (("docker", ["release"]), ("rebuild", gates)):
            legs = [f"{job_id}-arm64", f"{job_id}-x64"]
            check(f"{repo}: {job_id} merges only after both legs", jobs[job_id]["needs"] == first + legs)
            leg_needs = first[0] if len(first) == 1 else first
            check(f"{repo}: {job_id}'s legs follow {first}", all(jobs[l]["needs"] == leg_needs for l in legs))
            # The legs carry the guard; the merge needs them, so the server skips it past a skipped leg.
            check(f"{repo}: {job_id}'s legs carry its guard and the merge has none",
                  len({jobs[l].get("if") for l in legs}) == 1 and jobs[legs[0]].get("if") and "if" not in jobs[job_id])
            check(f"{repo}: each leg builds on its own hardware",
                  jobs[legs[0]]["runs-on"] == ["self-hosted", "arm64", "ci-heavy"]
                  and jobs[legs[1]]["runs-on"] == ["self-hosted", "x64", "ci-heavy"])
            platforms = [work(jobs[l])["env"]["PLATFORM"] for l in legs]
            check(f"{repo}: each leg asks for its own platform", platforms == ["linux/arm64", "linux/amd64"])
            merge_env = work(jobs[job_id])["env"]
            check(f"{repo}: {job_id} merges each leg's digest",
                  all(merge_env[f"DIGEST_{a}"] == f"${{{{ needs.{job_id}-{a.lower()}.outputs.digest }}}}"
                      for a in ("ARM64", "X64")))
        check(f"{repo}: a rebuild claims no version", all("VERSION" not in work(jobs[j])["env"]
              for j in ("rebuild", "rebuild-arm64", "rebuild-x64")))
    elif "docker" in jobs:
        check(f"{repo}: the image waits for a release", jobs["docker"]["needs"] == "release"
              and jobs["docker"]["if"] == "needs.release.outputs.version != ''")
        rebuild_needs = jobs["rebuild"].get("needs", [])
        rebuild_needs = [rebuild_needs] if isinstance(rebuild_needs, str) else rebuild_needs
        if table[repo].get("image_on_every_push"):
            check(f"{repo}: a rebuild waits for every gate and the release", sorted(rebuild_needs) == sorted([*gates, "release"]))
            continue
        check(f"{repo}: a rebuild runs only on the schedule or by hand",
              jobs["rebuild"]["if"] == "github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')")
        check(f"{repo}: a rebuild waits for every gate", sorted(rebuild_needs) == sorted(gates))

# A pull request gets gates and nothing that publishes; a host repo gets no check at all, which is
# what holds its updates to a human's merge (HL-130). The guards are pinned whole, since `always()`
# on a job would otherwise pass here and fire its write secret from a pull request.
PUBLISHERS = {
    "release": "github.event_name == 'push'",
    "docker": "needs.release.outputs.version != ''",
    # Needs docker, which succeeds only on a release (HL-798).
    "smoke": None,
    "rebuild": "github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
    "deploy": None,
    "publish-site": "github.ref == 'refs/heads/main'",
    # Needs the release, which runs on a push alone (HER-124).
    "evals": "needs.release.outputs.version != ''",
}
EVERY_PUSH_REBUILD = (
    "always() && needs.quality.result == 'success' && (github.event_name == 'schedule' || "
    "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main') || (github.event_name == 'push' && "
    "needs.release.result == 'success' && needs.release.outputs.version == ''))"
)
# A rebuild deploys only what it moved :latest to: a run whose branch moved on leaves both to the newer
# run (HL-1221).
DEPLOY_REBUILD = ("always() && (needs.docker.result == 'success' || "
                  "(needs.rebuild.result == 'success' && needs.rebuild.outputs.latest == 'true'))")
LINT_ON = {
    "push": {"branches": ["main"], "paths": [
        "docker-compose*.yml",
        "loopback-bind.allowlist",
        "scripts/check-loopback-bindings.sh",
        ".forgejo/workflows/loopback-bindings-lint.yml",
    ]},
    "workflow_dispatch": {},
}

def needs_of(job):
    n = job.get("needs", [])
    return [n] if isinstance(n, str) else list(n)


# The image job's PUBLISH condition, and :latest moved: a pull request's or a branch's build is never
# deployed, nor one whose branch moved on before it published.
IMAGE_DEPLOY = {
    "ghcr": "(github.ref == 'refs/heads/main' && github.event_name != 'pull_request') && needs.image.outputs.latest == 'true'",
    "forge": f"({rr.FORGE_PUBLISHES}) && needs.image.outputs.latest == 'true'",
}
# A release test waits for the side images too, and runs when one failed (HL-1295).
TESTED_DEPLOY = f"!cancelled() && needs.image.result == 'success' && {IMAGE_DEPLOY['forge']}"
for repo, wf in rendered.items():
    if table[repo]["family"] == "lint":
        check(f"{repo}: a host repo's triggers put no status on a Renovate branch", wf["on"] == LINT_ON)
        continue
    check(f"{repo}: pull requests into main only", wf["on"]["pull_request"] == {"branches": ["main"]})
    for job_id, job in wf["jobs"].items():
        if plain(job_id) in PUBLISHERS:
            pinned = {
                **({"rebuild": EVERY_PUSH_REBUILD} if table[repo].get("image_on_every_push") else {}),
                **({"deploy": DEPLOY_REBUILD} if table[repo].get("deploy_rebuild") else {}),
                # The image job's PUBLISH condition: a pull request's or a branch's build is never published.
                **({"deploy": IMAGE_DEPLOY[rr.registry_of(table[repo])]} if table[repo]["family"] == "image" else {}),
                **({"deploy": TESTED_DEPLOY} if table[repo].get("release_test") else {}),
                # Its own cases are below: one image's guard, and a deploy past all of them.
                **({"docker": job.get("if"), "deploy": job.get("if")} if table[repo]["family"] == "images" else {}),
                **({"release": rr.TAG_PUSH} if table[repo]["family"] == "tag-release" else {}),
                # A multi-arch merge needs its legs, which carry the guard (HL-798).
                **({job_id: None} if table[repo].get("multi_arch") and job_id in ("docker", "rebuild") else {}),
            }
            check(f"{repo}/{job_id}: guard pinned", job.get("if") == pinned.get(plain(job_id), PUBLISHERS[plain(job_id)]))
        elif table[repo]["family"] == "image" and plain(job_id) in ("image", *table[repo].get("side_images", {})):
            continue  # Their own cases are below: these jobs publish, behind the gates.
        elif job_id in side_pull_request_jobs(table[repo]):
            continue  # HL-1424's own cases are below: they run on a pull request alone, and hold nothing.
        elif table[repo]["family"] != "pages":
            # A gate runs on the pull request, so only the read-only install token may reach it.
            names = set(re.findall(r"secrets\.([A-Z_]+)", yaml.safe_dump(job)))
            # HUB_SOURCES_READ_TOKEN is read:repository on the hub's sources alone (homelab HL-947).
            # A gathering gate's one condition is always(), so a red gate it gathers fails it (HL-1252).
            gathering = "gathers" in table[repo].get("gates", {}).get(job_id, {})
            # HL-1259: the tree job runs on main's push alone, and the gates it vouches for skip on its yes.
            tested = TESTED_GATES.get(repo, set())
            want_if = ("always()" if gathering else rr.TESTED_TREE_IF if job_id == rr.TESTED_TREE_JOB
                       else rr.TESTED_GATE_IF if job_id in tested else None)
            check(f"{repo}/{job_id}: a gate holds no write secret",
                  job.get("if") == want_if
                  and names <= {"NPM_TOKEN", "FORGE_PACKAGE_READ_TOKEN", "HUB_SOURCES_READ_TOKEN"})

# A site builds on a pull request and publishes on main only: the key sits on the guarded step, and
# what it uploads is what the gates in the same job just built.
for repo, wf in rendered.items():
    if table[repo]["family"] != "pages":
        continue
    job = wf["jobs"]["publish"]
    guarded = job["steps"][-2:]
    check(f"{repo}: publish and served close the job", [s["name"] for s in guarded] == ["Publish", "Served"])
    check(f"{repo}: both run on main only, served only past a publish",
          guarded[0]["if"] == "github.ref == 'refs/heads/main'"
          and guarded[1]["if"] == "github.ref == 'refs/heads/main' && steps.publish.outputs.published == 'true'")
    built = job["steps"][:-2]
    check(f"{repo}: the build runs on a pull request", all("if" not in s for s in built) and "if" not in job)
    check(f"{repo}: only the guarded steps hold a secret", "secrets." not in yaml.safe_dump({**job, "steps": built}))
    check(f"{repo}: uploads what it built", f"tar -cz -C {table[repo]['site_dir']} ." in guarded[0]["run"])
    check(f"{repo}: the key is never in argv", "printf '%s\\n' \"$DEPLOY_KEY\"" in guarded[0]["run"])

# A service's docs publish on main only, and a release never waits for them.
for repo, wf in rendered.items():
    if "site" not in table[repo]:
        continue
    job = wf["jobs"]["publish-site"]
    check(f"{repo}: publish and served close its site job", [s["name"] for s in job["steps"][-2:]] == ["Publish", "Served"])
    check(f"{repo}: its site uploads what it built", f"tar -cz -C {table[repo]['site']['dir']} ." in job["steps"][-2]["run"])
    check(f"{repo}: only the publish step holds a secret", "secrets." not in yaml.safe_dump({**job, "steps": job["steps"][:-2]}))
    check(f"{repo}: a release does not wait for its site", "publish-site" not in wf["jobs"]["release"]["needs"])
    names = [s["name"] for s in job["steps"]]
    check(f"{repo}: its site dates pages from the whole history",
          names.index(rr.FULL_HISTORY_STEP["name"]) == names.index(rr.CHECKOUT["name"]) + 1)

# A page last touched past the checkout's depth keeps its own commit once the history step ran, and
# the step does not refuse a repo that already fits in that depth.
with tempfile.TemporaryDirectory() as tmp:
    def git(cwd, *args, **env):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=cwd, check=True,
                              text=True, capture_output=True, env={**os.environ, **env}).stdout.strip()
    def step(step_def, cwd):
        return subprocess.run(["bash", "-c", step_def["run"]], cwd=cwd, text=True, capture_output=True, env={
            **os.environ, "REPO_URL": f"file://{tmp}/src", "REF": "refs/heads/main", "SHA": git(f"{tmp}/src", "rev-parse", "HEAD")})
    os.makedirs(f"{tmp}/src")
    git(f"{tmp}/src", "init", "-q", "-b", "main")
    open(f"{tmp}/src/page.md", "w").close()
    git(f"{tmp}/src", "add", "page.md")
    git(f"{tmp}/src", "commit", "-qm", "page", GIT_COMMITTER_DATE="2020-01-01T00:00:00Z")
    page_commit = git(f"{tmp}/src", "rev-parse", "HEAD")
    os.makedirs(f"{tmp}/small")
    check("the checkout takes a repo that fits in its depth", step(rr.CHECKOUT, f"{tmp}/small").returncode == 0)
    check("the history step does not refuse one", step(rr.FULL_HISTORY_STEP, f"{tmp}/small").returncode == 0)
    for i in range(60):
        git(f"{tmp}/src", "commit", "-q", "--allow-empty", "-m", str(i))
    os.makedirs(f"{tmp}/big")
    check("the checkout takes a deep repo", step(rr.CHECKOUT, f"{tmp}/big").returncode == 0)
    check("the shallow checkout loses the page's commit (the bug this step fixes)",
          git(f"{tmp}/big", "log", "-1", "--format=%H", "--", "page.md") != page_commit)
    check("the history step fetches", step(rr.FULL_HISTORY_STEP, f"{tmp}/big").returncode == 0)
    check("the page dates from its own commit", git(f"{tmp}/big", "log", "-1", "--format=%H", "--", "page.md") == page_commit)

# These scripts were written against GitHub's shell, without pipefail.
for repo, wf in rendered.items():
    if table[repo]["family"] in ("verify", "pages"):
        check(f"{repo}: shell pinned", wf["defaults"] == {"run": {"shell": "bash -e {0}"}})

# OpenSCAD comes from one pin, and its step is what each job's env feeds.
for repo, wf in rendered.items():
    for job in wf["jobs"].values():
        uses = any(s.get("name") == rr.OPENSCAD_STEP["name"] for s in job["steps"])
        if uses:
            check(f"{repo}: OpenSCAD is the one pin", job["env"]["OPENSCAD_SHA256"] == rr.OPENSCAD_SHA256)
            check(f"{repo}: its version is checked", "OpenSCAD version $OPENSCAD_VERSION" in rr.OPENSCAD_STEP["run"])

# Deploy comes from the docker job only, and carries deploy.yml's step whole.
for repo, wf in rendered.items():
    deploy = wf["jobs"].get("deploy")
    tested = table[repo].get("release_test", False)
    check(f"{repo}: deploy matches the table", (deploy is not None) == ("deploy_url" in table[repo] or tested))
    if deploy:
        expected = ["docker", "rebuild"] if table[repo].get("deploy_rebuild") else "docker"
        expected = "image" if table[repo]["family"] == "image" else expected
        expected = [f"{n}-image" for n in table[repo]["images"]] if table[repo]["family"] == "images" else expected
        expected = ["image", "sandbox"] if tested else expected
        check(f"{repo}: deploy follows the image", deploy["needs"] == expected)
        if not tested:
            check(f"{repo}: deploy runs deploy.yml's step", deploy["steps"][0]["run"] == DEPLOY)

# HL-1295: Jidoka ships only through its release test. Its deploy job runs the repo's own script on the digest
# this run pushed, under the name and the condition the line and jidoka-web follow, and holds no deploy key.
check("only jidoka asks for a release test", [r for r, e in table.items() if e.get("release_test")] == ["jidoka"])
tested_text, tested_jobs = rr.render_repo("jidoka", table["jidoka"], DEPLOY), rendered["jidoka"]["jobs"]
check("jidoka: nothing reads the deploy key or calls the webhook",
      "WEBHOOK_DEPLOY_KEY" not in tested_text and "apps.webhook" not in tested_text and DEPLOY.strip() not in tested_text)
check("jidoka: the deploy job checks its commit out, then runs the release test's script",
      len(tested_jobs["deploy"]["steps"]) == 2 and checkouts(tested_jobs["deploy"]) == tested_jobs["deploy"]["steps"][:1]
      and work(tested_jobs["deploy"])["run"] == "python3 -I .forgejo/prove-release.py")
check("jidoka: the script gets the digest the image job named and the one token, and nothing else",
      work(tested_jobs["deploy"])["env"] == {"DIGEST": "${{ needs.image.outputs.digest }}",
                                            "PROVE_DISPATCH_TOKEN": "${{ secrets.PROVE_DISPATCH_TOKEN }}"}
      and tested_jobs["image"]["outputs"] == {"latest": "${{ steps.latest.outputs.moved }}",
                                              "digest": "${{ steps.latest.outputs.digest }}"})
check("jidoka: the image job's move names that digest, and the sandbox's names none",
      work_move(tested_jobs["image"])["run"] == rr.move_latest_run("forge", names_digest=True)
      and work_move(tested_jobs["sandbox"])["run"] == rr.move_latest_run("forge"))
check("jidoka: the token is read once in the file", tested_text.count("secrets.PROVE_DISPATCH_TOKEN") == 1)
check("jidoka: the deploy job outlasts the script's 120 minutes", tested_jobs["deploy"]["timeout-minutes"] == 130)
by_webhook = {k: v for k, v in table["jidoka"].items() if k != "release_test"}
by_webhook["deploy_url"] = "https://example.test/deploy"
by_webhook_jobs = yaml.safe_load(rr.render_repo("jidoka", by_webhook, DEPLOY))["jobs"]
check("jidoka: a webhook deploy waits for the image alone, on the same runner",
      by_webhook_jobs["deploy"]["needs"] == "image" and by_webhook_jobs["deploy"]["if"] == IMAGE_DEPLOY["forge"]
      and by_webhook_jobs["deploy"]["runs-on"] == tested_jobs["deploy"]["runs-on"])
check("a webhook deploy names no digest", by_webhook_jobs["image"]["outputs"] == {"latest": "${{ steps.latest.outputs.moved }}"}
      and "digest=" not in work_move(by_webhook_jobs["image"])["run"])
refuses("a release test beside a webhook", "jidoka", {**table["jidoka"], "deploy_url": "https://example.test/deploy"}, "two ways to ship")
refuses("a release test off the forge", "jidoka",
        {**{k: v for k, v in table["jidoka"].items() if k != "side_images"}, "registry": "ghcr"}, "registry: forge")
refuses("a release test that is no yes or no", "jidoka", {**table["jidoka"], "release_test": "yes"}, "true or false")

# The image family: its publish sits behind every gate, and a pull request never holds the token. On
# the forge PUBLISH is the token's own guard, so the token is there exactly when the script may push.
def image_family_checks(repo, entry, wf):
    job = wf["jobs"]["image"]
    needs = [job["needs"]] if isinstance(job["needs"], str) else job["needs"]
    check(f"{repo}: image needs every gate", set(needs) == ends(entry))
    env = work(job)["env"]
    if rr.registry_of(entry) == "forge":
        check(f"{repo}: PUBLISH is the token's guard",
              env.get("PUBLISH") == "${{ " + rr.FORGE_PUBLISHES + " }}" and env.get("FORGE_REGISTRY_TOKEN") == rr.FORGE_TOKEN)
        check(f"{repo}: deploys what PUBLISH published",
              "deploy" not in wf["jobs"] or wf["jobs"]["deploy"].get("if")
              == (TESTED_DEPLOY if entry.get("release_test") else IMAGE_DEPLOY["forge"]))
    else:
        check(f"{repo}: a pull request holds no token", "github.event_name != 'pull_request' &&" in env.get("GHCR_WRITE_TOKEN", ""))
        check(f"{repo}: only main publishes", "refs/heads/main" in env.get("PUBLISH", "") and "pull_request" in env.get("PUBLISH", ""))
    check(f"{repo}: image builds on a pull request only if asked",
          ("if" in job) != entry.get("image_on_pull_request", False))


for repo, wf in rendered.items():
    if table[repo]["family"] == "image":
        image_family_checks(repo, table[repo], wf)


# A side image (JID-61) publishes past every gate, on main only, exactly as the main image's PUBLISH
# says, and the deploy does not wait on it: srv-apps runs none of them.
def side_image_checks(repo, entry, wf):
    jobs = wf["jobs"]
    image_env = work(jobs["image"])["env"]
    for name, side in entry.get("side_images", {}).items():
        if "arches" in side:
            side_image_leg_checks(repo, entry, wf, name, side)
            continue
        job = jobs[name]
        needs = [job["needs"]] if isinstance(job["needs"], str) else job["needs"]
        step = work(job)
        check(f"{repo}/{name}: needs every gate", set(needs) == ends(entry))
        check(f"{repo}/{name}: runs only where the image publishes", "${{ " + job["if"] + " }}" == image_env["PUBLISH"])
        check(f"{repo}/{name}: never on a pull request", "pull_request" not in job["if"])
        check(f"{repo}/{name}: the script is told which images", step["run"] == f"{rr.BUILD_IMAGE} {name}")
        check(f"{repo}/{name}: the push env is the image's, plus its own vars",
              step["env"] == {**image_env, **side.get("env", {})})
        check(f"{repo}/{name}: one checkout of the pushed commit",
              len(checkouts(job)) == 1 and job["steps"][0]["env"]["SHA"] == "${{ github.sha }}")
        check(f"{repo}/{name}: the deploy does not wait on it", name not in str(jobs.get("deploy", {}).get("needs", "")))


# A side image on both arches (JID-103): a leg per arch on its own hardware, past every gate and on main
# only as the one job was, and a merge that needs them both, under the job's plain name.
def side_image_leg_checks(repo, entry, wf, name, side):
    jobs = wf["jobs"]
    image_env = work(jobs["image"])["env"]
    legs = [f"{name}-arm64", f"{name}-x64"]
    for leg, platform in zip(legs, ("linux/arm64", "linux/amd64")):
        job = jobs[leg]
        needs = [job["needs"]] if isinstance(job["needs"], str) else job["needs"]
        step = work(job)
        check(f"{repo}/{leg}: needs every gate", set(needs) == ends(entry))
        check(f"{repo}/{leg}: runs only where the image publishes", "${{ " + job["if"] + " }}" == image_env["PUBLISH"])
        check(f"{repo}/{leg}: builds on its own arch's heavy runner",
              job["runs-on"] == ["self-hosted", leg.rsplit("-", 1)[1], "ci-heavy"])
        check(f"{repo}/{leg}: the script is told which images", step["run"] == f"{rr.BUILD_IMAGE} {name}")
        check(f"{repo}/{leg}: the push env is the image's, plus its own vars and its platform",
              step["env"] == {**image_env, **side.get("env", {}), "PLATFORM": platform})
        check(f"{repo}/{leg}: hands on the digests its step wrote, and moves no latest",
              job["outputs"] == {"digests": "${{ steps.leg.outputs.digests }}"} and step["id"] == "leg"
              and len(job["steps"]) == 2)
        check(f"{repo}/{leg}: one checkout of the pushed commit",
              len(checkouts(job)) == 1 and job["steps"][0]["env"]["SHA"] == "${{ github.sha }}")
    merge = jobs[name]
    step = work(merge)
    check(f"{repo}/{name}: the merge needs every gate, then both legs", merge["needs"] == sorted(ends(entry)) + legs)
    check(f"{repo}/{name}: the merge has no condition, as its legs carry the guard (HL-798)", "if" not in merge)
    check(f"{repo}/{name}: the merge runs on a medium runner", merge["runs-on"][-1] == "ci-medium")
    check(f"{repo}/{name}: the script is told to merge", step["run"] == f"{rr.BUILD_IMAGE} {name}-merge")
    check(f"{repo}/{name}: the merge's env is the image's push env and each leg's digests, not the build's vars",
          step["env"] == {**image_env, "DIGESTS_ARM64": f"${{{{ needs.{legs[0]}.outputs.digests }}}}",
                          "DIGESTS_X64": f"${{{{ needs.{legs[1]}.outputs.digests }}}}"})
    check(f"{repo}/{name}: the merge moves no latest of its own", merge["steps"][-1]["name"] == "Move latest"
          and merge["steps"][-1]["env"]["REQUIRE"] == "false")
    check(f"{repo}/{name}: a webhook deploy waits on neither leg nor the merge, a release test on the merge alone",
          {name, *legs} & set(needs_of(jobs.get("deploy", {}))) == ({name} if entry.get("release_test") else set()))


sided = [r for r, e in table.items() if e.get("side_images")]
check("some repo declares side images", bool(sided))
for repo in sided:
    side_image_checks(repo, table[repo], rendered[repo])
if sided:
    side = sided[0]
    with_side = lambda images: {**table[side], "side_images": images}
    refuses("a side image named like the images family's", side, with_side({"sbx-image": {"timeout": 9}}), "without -image")
    refuses("a side image named like a gate", side, with_side({next(iter(table[side]["gates"])): {"timeout": 9}}), "of its own")
    refuses("a side image named image", side, with_side({"image": {"timeout": 9}}), "of its own")
    refuses("a side image named deploy", side, with_side({"deploy": {"timeout": 9}}), "of its own")
    refuses("a side image with no timeout", side, with_side({"sbx": {}}), "missing")
    refuses("a side image key the render does not carry", side, with_side({"sbx": {"timeout": 9, "arch": "x64"}}), "does not carry")
    refuses("a side image env from a secret", side, with_side({"sbx": {"timeout": 9, "env": {"X": "${{ secrets.X }}"}}}), "repo variable")
    refuses("a side image env set literally", side, with_side({"sbx": {"timeout": 9, "env": {"X": "1"}}}), "repo variable")
    refuses("a side image env over the push env", side,
            with_side({"sbx": {"timeout": 9, "env": {"IMAGE": "${{ vars.IMAGE }}"}}}), "repo variable")
    refuses("side images as a list", side, with_side([{"sbx": {"timeout": 9}}]), "mapping")
    for arches in (["x64"], ["x64", "arm64"], ["arm64", "x64", "x64"], "both", []):
        refuses(f"a side image on arches {arches!r}", side, with_side({"sbx": {"timeout": 9, "arches": arches}}), "arches must be")
    a_gate = next(g for g, spec in table[side]["gates"].items() if "gathers" not in spec and "tested_tree" not in spec)
    refuses("a side image whose leg is named like a gate", side,
            {**with_side({"sbx": {"timeout": 9, "arches": ["arm64", "x64"]}}),
             "gates": {**table[side]["gates"], "sbx-x64": table[side]["gates"][a_gate]}}, "of its own")
    refuses("side images on the images family", "dinle", {**table["dinle"], "side_images": {"sbx": {"timeout": 9}}}, "does not carry")


# The images family: nothing builds on a pull request or a push without a release, and the deploy
# waits for every image, since the app's start requeues failures onto the worker's image (dinle).
def images_family_checks(repo, entry, wf):
    jobs = wf["jobs"]
    built = [f"{n}-image" for n in entry["images"]]
    for job_id in built:
        job = jobs[job_id]
        check(f"{repo}/{job_id}: follows the release", "release" in job["needs"])
        check(f"{repo}/{job_id}: guard pinned", job["if"] == (
            "always() && github.ref == 'refs/heads/main' && needs.app.result == 'success' && "
            "needs.worker.result == 'success' && (github.event_name == 'workflow_dispatch' || "
            "(github.event_name == 'push' && needs.release.result == 'success' && needs.release.outputs.version != ''))"
        ))
        for gate in entry["gates"]:
            check(f"{repo}/{job_id}: {gate} must be green", f"needs.{gate}.result == 'success'" in job["if"])
        check(f"{repo}/{job_id}: main only", "refs/heads/main" in job["if"])
        check(f"{repo}/{job_id}: a push needs a release", "needs.release.outputs.version != ''" in job["if"])
        check(f"{repo}/{job_id}: pull_request is not among the events", "pull_request" not in job["if"])
        check(f"{repo}/{job_id}: a release builds its tag",
              job["steps"][1]["env"]["REF"].startswith("refs/tags/v${{") and "!= ''" in job["steps"][1]["if"])
        check(f"{repo}/{job_id}: a dispatch builds its commit",
              job["steps"][0]["env"]["SHA"] == rr.CHECKOUT["env"]["SHA"] and "== ''" in job["steps"][0]["if"])
        check(f"{repo}/{job_id}: the script is told which image",
              job["steps"][2]["run"] == f"{rr.BUILD_IMAGE} {job_id.removesuffix('-image')}")
    for job_id in built:
        check(f"{repo}: deploy needs {job_id} green", f"needs.{job_id}.result == 'success'" in jobs["deploy"]["if"])
    check(f"{repo}: a checkout holds no token",
          all(not {"GHCR_WRITE_TOKEN", "FORGE_REGISTRY_TOKEN"} & set(jobs[j]["steps"][i].get("env", {}))
              for j in built for i in (0, 1)))


for repo, wf in rendered.items():
    if table[repo]["family"] == "images":
        images_family_checks(repo, table[repo], wf)

# Every env value that reads the owner-wide push token carries FORGE_TOKEN's main-only guard, a
# hand-written release_env included (homelab HL-946), so no branch or pull request run can hold it.
for repo, wf in rendered.items():
    for job_id, job in wf["jobs"].items():
        for step in job.get("steps", []):
            for key, value in step.get("env", {}).items():
                if "secrets.FORGE_REGISTRY_TOKEN" in str(value):
                    check(f"{repo}/{job_id}/{key}: the push token is guarded", value == rr.FORGE_TOKEN)
check("homelab-schema publishes with the forge push token",
      work(rendered["homelab-schema"]["jobs"]["release"])["env"]["NODE_AUTH_TOKEN"] == rr.FORGE_TOKEN)
# homelab-grafana-generator installs a private package before it publishes (HL-945): its release
# Install reads with the read token, and the push token stays on the semantic-release step alone.
grafana_release = {s["name"]: s for s in rendered["homelab-grafana-generator"]["jobs"]["release"]["steps"]}
check("grafana-generator publishes with the forge push token",
      grafana_release["Run semantic-release (forge)"]["env"]["NODE_AUTH_TOKEN"] == rr.FORGE_TOKEN)
check("grafana-generator's release install reads with the read token alone",
      grafana_release["Install"].get("env") == {"NODE_AUTH_TOKEN": "${{ secrets.FORGE_PACKAGE_READ_TOKEN }}"})
# homelab-nginx-generator is the same shape (HL-944).
nginx_release = {s["name"]: s for s in rendered["homelab-nginx-generator"]["jobs"]["release"]["steps"]}
check("nginx-generator publishes with the forge push token",
      nginx_release["Run semantic-release (forge)"]["env"]["NODE_AUTH_TOKEN"] == rr.FORGE_TOKEN)
check("nginx-generator's release install reads with the read token alone",
      nginx_release.get("Install", {}).get("env") == {"NODE_AUTH_TOKEN": "${{ secrets.FORGE_PACKAGE_READ_TOKEN }}"})
# homelab-hub generates docs/data in CI from origin/main of its sources (homelab HL-948): the
# quality job fetches them with the hub's own read token, generates, then builds, and the image
# job hands the same token to build-image.sh. @dlepaux installs read the forge, never NPM_TOKEN.
hub = rendered["homelab-hub"]
hub_quality = [s.get("name") for s in hub["jobs"]["quality"]["steps"]]
# The fetch runs before the install, so no dependency code has run in the workspace when the
# token's step executes the checked-out script (review of HL-948).
check("hub quality fetches the sources first, then generates and builds last",
      hub_quality[1:3] == ["Fetch the sources", "Install"]
      and hub_quality[-2:] == ["Generate data", "Build site"])
hub_steps = {s.get("name"): s for s in hub["jobs"]["quality"]["steps"]}
check("hub's fetch step holds the sources token and nothing else",
      hub_steps["Fetch the sources"]["env"] == {"HUB_SOURCES_READ_TOKEN": "${{ secrets.HUB_SOURCES_READ_TOKEN }}"})
check("hub's sources token never reaches the run line",
      "HUB_SOURCES_READ_TOKEN" not in hub_steps["Fetch the sources"]["run"])
check("hub generates from the fetched checkouts",
      hub_steps["Generate data"]["env"] == {"HUB_SOURCES_DIR": ".hub-sources"})
check("hub installs with the forge read token",
      hub_steps["Install"]["env"] == {"NODE_AUTH_TOKEN": "${{ secrets.FORGE_PACKAGE_READ_TOKEN }}"})
for job_id in ("docker", "rebuild"):
    build = {s["name"]: s for s in hub["jobs"][job_id]["steps"]}["Build and push"]
    check(f"hub {job_id} hands build-image.sh the sources token",
          build["env"].get("HUB_SOURCES_READ_TOKEN") == "${{ secrets.HUB_SOURCES_READ_TOKEN }}")
check("hub's render names NPM_TOKEN nowhere", "NPM_TOKEN" not in yaml.safe_dump(hub))
check("a package without release_install_env keeps a bare release Install",
      all("env" not in s for s in rendered["homelab-schema"]["jobs"]["release"]["steps"] if s["name"] == "Install"))

# The tag-release family: only a pushed tag publishes, past every gate, and a tag runs the gates.
for repo, wf in rendered.items():
    if table[repo]["family"] != "tag-release":
        continue
    job = wf["jobs"]["release"]
    needs = [job["needs"]] if isinstance(job["needs"], str) else job["needs"]
    check(f"{repo}: release needs every gate", set(needs) == ends(table[repo]))
    check(f"{repo}: a tag starts the run", wf["on"]["push"]["tags"] == ["v*"])
    check(f"{repo}: main still starts the run", wf["on"]["push"]["branches"] == ["main"])
    check(f"{repo}: only a tag's push publishes", job["if"] == "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')")
    check(f"{repo}: the token is the publish step's alone", list(work(job)["env"]) == ["FORGEJO_TOKEN"])

check("deploy.yml's step is found at HEAD", "curl" in rr.deploy_step_source("HEAD"))

# The multi-arch route: the shared scripts parse, and a leg that left no digest makes no manifest.
arch_repo = next(r for r, e in table.items()
                 if e["family"] == "service" and "quality" in e.get("gates", {}) and "image_env" not in e)
arch_wf = yaml.safe_load(rr.render_repo(arch_repo, {**table[arch_repo], "multi_arch": True}, DEPLOY))
check("multi_arch adds both legs of both publishers",
      {"docker", "docker-arm64", "docker-x64", "rebuild", "rebuild-arm64", "rebuild-x64"} <= set(arch_wf["jobs"]))
check("a release's leg builds the tag", arch_wf["jobs"]["docker-x64"]["steps"][0]["env"]["REF"].startswith("refs/tags/v${{"))
check("a rebuild's leg builds the pushed commit", arch_wf["jobs"]["rebuild-x64"]["steps"][0]["env"]["SHA"] == "${{ github.sha }}")
check("deploy still follows the manifest", arch_wf["jobs"].get("deploy", {"needs": "docker"})["needs"] == "docker")
for name, script in (("leg", rr.BUILD_LEG), ("merge", rr.MERGE_LEGS)):
    check(f"the {name} script parses", subprocess.run(["bash", "-n"], input=script, text=True).returncode == 0)
refused = subprocess.run(["bash", "-c", rr.MERGE_LEGS], text=True, capture_output=True, env={
    "PATH": os.environ["PATH"], "GHCR_WRITE_TOKEN": "x", "IMAGE": "ghcr.io/x/y", "GITHUB_SHA": "a" * 40,
    "DOCKER_HOST": "unix:///nonexistent", "DIGEST_ARM64": "", "DIGEST_X64": "sha256:" + "0" * 64,
})
check("the manifest is checked before any tag moves",
      rr.MERGE_LEGS.index("--dry-run") < rr.MERGE_LEGS.index('create "${tags[@]}"'))
smoke_entry = {**table[arch_repo], "multi_arch": True, "image_smoke": "true\n"}
smoke_wf = yaml.safe_load(rr.render_repo(arch_repo, smoke_entry, DEPLOY))
for arch, labels in (("arm64", "arm64"), ("x64", "x64")):
    job = smoke_wf["jobs"][f"smoke-{arch}"]
    check(f"smoke-{arch} runs on its own hardware", job["runs-on"] == ["self-hosted", labels, "ci-heavy"])
    check(f"smoke-{arch} follows the manifest", job["needs"] == ["release", "docker"])
    check(f"the smoke script parses ({arch})",
          subprocess.run(["bash", "-n"], input=job["steps"][0]["run"], text=True).returncode == 0)
# epubarr's real smoke against a stub docker: a typo in it would only show after the version is out.
with tempfile.TemporaryDirectory() as stub_dir:
    stub = os.path.join(stub_dir, "docker")
    with open(stub, "w") as f:
        f.write(textwrap.dedent("""\
            #!/bin/bash
            case "$1 $2" in
              "run --rm") echo "epubarr ${STUB_PRINTS:-1.2.3}" ;;
              "image inspect") echo "${STUB_LABEL:-1.2.3}" ;;
              "buildx imagetools") case "$4" in *:1.2) echo "${STUB_MINOR:-same}" ;; *) echo same ;; esac ;;
              "login forgejo.lepaux.com") [ "$(cat)" = "${STUB_TOKEN:-}" ] || exit 9 ;;
              *) echo "unexpected docker $*" >&2; exit 9 ;;
            esac
            """))
    os.chmod(stub, 0o755)
    def smoke(script="set -euo pipefail\n" + table["epubarr"]["image_smoke"], **env):
        return subprocess.run(
            ["bash", "-c", script],
            env={"PATH": f"{stub_dir}:{os.environ['PATH']}", "IMAGE": "img", "VERSION": "1.2.3",
                 "PLATFORM": "linux/arm64", **env}, capture_output=True, text=True).returncode
    check("epubarr's smoke passes a right image", smoke() == 0)
    check("epubarr's smoke fails a wrong --version", smoke(STUB_PRINTS="1.2.2") == 1)
    check("epubarr's smoke fails a wrong label", smoke(STUB_LABEL="1.2.2") == 1)
    check("epubarr's smoke fails a minor tag on another digest", smoke(STUB_MINOR="other") == 1)
    # The step a forge render runs: the read token's login, then the same smoke.
    forge_smoke = yaml.safe_load(rr.render_repo("epubarr", {**table["epubarr"], "registry": "forge"}, DEPLOY))
    forge_smoke = forge_smoke["jobs"]["smoke-arm64"]["steps"][0]["run"]
    read = {"FORGE_REGISTRY_USER": "dlepaux", "FORGE_PACKAGE_READ_TOKEN": "the-read-token", "STUB_TOKEN": "the-read-token"}
    check("epubarr's forge smoke logs in with the read token, then passes a right image", smoke(forge_smoke, **read) == 0)
    check("epubarr's forge smoke still fails a wrong --version", smoke(forge_smoke, **read, STUB_PRINTS="1.2.2") == 1)
    check("epubarr's forge smoke stops on an empty read token", smoke(forge_smoke, **{**read, "FORGE_PACKAGE_READ_TOKEN": ""}) != 0)
for repo, entry in table.items():
    if "image_smoke" in entry:
        check(f"{repo}: its smoke script parses",
              subprocess.run(["bash", "-n"], input=entry["image_smoke"], text=True).returncode == 0)
refuses("image_arch with multi_arch", arch_repo, {**table[arch_repo], "multi_arch": True, "image_arch": "x64"}, "image_arch")
refuses("every push with multi_arch", arch_repo, {**table[arch_repo], "multi_arch": True, "image_on_every_push": True}, "image_on_every_push")

# One image for the other arch: both its publishers build there, and nothing else moves.
single = next(r for r, e in table.items() if e["family"] == "service" and not e.get("multi_arch") and "image_arch" not in e)
refuses("an arch the render does not know", single, {**table[single], "image_arch": "riscv"}, "image_arch")
x64_wf = yaml.safe_load(rr.render_repo(single, {**table[single], "image_arch": "x64"}, DEPLOY))
arm_wf = yaml.safe_load(rr.render_repo(single, table[single], DEPLOY))
check("image_arch moves docker", x64_wf["jobs"]["docker"]["runs-on"] == ["self-hosted", "x64", "ci-heavy"])
check("image_arch moves rebuild", x64_wf["jobs"]["rebuild"]["runs-on"] == ["self-hosted", "x64", "ci-heavy"])
check("image_arch moves nothing else", {
    j: v for j, v in x64_wf["jobs"].items() if j not in ("docker", "rebuild")
} == {j: v for j, v in arm_wf["jobs"].items() if j not in ("docker", "rebuild")})
check("the default arch stays arm64", arm_wf["jobs"]["docker"]["runs-on"] == ["self-hosted", "arm64", "ci-heavy"])

# Every push: a commit with no release builds, past green gates only, and a pull request never does.
every_entry = {**table[single], "image_on_every_push": True, "deploy_rebuild": True, "deploy_url": "https://example.test/deploy"}
refuses("every push that never ships", single, {k: v for k, v in every_entry.items() if k != "deploy_rebuild"}, "deploy_rebuild")
refuses("a rebuild's deploy with nowhere to go", single,
        {**{k: v for k, v in table[single].items() if k != "deploy_url"}, "deploy_rebuild": True}, "deploy_url")
every_wf = yaml.safe_load(rr.render_repo(single, every_entry, DEPLOY))
guard = every_wf["jobs"]["rebuild"]["if"]
every_gates = [j for j in every_wf["jobs"] if j not in ("release", "docker", "rebuild", "deploy")]
check("every push: rebuild waits for the release that decides it", "release" in every_wf["jobs"]["rebuild"]["needs"])
check("every push: always() is what lets a skipped release through", guard.startswith("always() && "))
for g in every_gates:
    check(f"every push: {g} must be green", f"needs.{g}.result == 'success'" in guard)
check("every push: a release's own commit stays the docker job's", "needs.release.outputs.version == ''" in guard)
check("every push: a failed release builds nothing", "needs.release.result == 'success'" in guard)
check("every push: pull_request is not among the events", "pull_request" not in guard and "!= 'push'" not in guard)
check("every push: the release job still builds its tag",
      every_wf["jobs"]["docker"]["steps"][0]["env"]["REF"].startswith("refs/tags/v${{"))
check("every push: deploy follows either build", every_wf["jobs"]["deploy"]["needs"] == ["docker", "rebuild"]
      and every_wf["jobs"]["deploy"]["if"] == DEPLOY_REBUILD)


def guard_is(expr, event, quality, release, version, ref="refs/heads/main"):
    """The guard's truth for one run: the expression is only these names, `&&`, `||` and parentheses."""
    for word, value in (
        ("github.event_name", repr(event)), ("github.ref", repr(ref)), ("needs.quality.result", repr(quality)),
        ("needs.release.result", repr(release)), ("needs.release.outputs.version", repr(version)),
        ("always()", "True"), ("&&", " and "), ("||", " or "),
    ):
        expr = expr.replace(word, value)
    return eval(expr, {"__builtins__": {}})


for event, quality, release, version, builds in (
    ("push", "success", "success", "", True),
    ("push", "success", "success", "1.2.3", False),
    ("push", "success", "failure", "", False),
    ("push", "failure", "skipped", "", False),
    ("push", "cancelled", "skipped", "", False),
    ("schedule", "success", "skipped", "", True),
    ("schedule", "failure", "skipped", "", False),
    ("workflow_dispatch", "success", "skipped", "", True),
    ("pull_request", "success", "skipped", "", False),
    ("pull_request", "success", "success", "", False),
):
    check(f"every push guard: {event} quality={quality} release={release} version={version!r} -> {builds}",
          guard_is(guard, event, quality, release, version) is builds)
check("every push guard: a dispatch on a branch builds nothing",
      guard_is(guard, "workflow_dispatch", "success", "skipped", "", ref="refs/heads/forge-ci") is False)
# Read from Forgejo's action_run: a schedule's ref is `main`, where a dispatch's is refs/heads/main.
check("every push guard: a schedule builds on its bare ref",
      guard_is(guard, "schedule", "success", "skipped", "", ref="main") is True)
# No cancel of a branch's older runs, and no queue: a queue strands its first job until ci-dispatch
# can retry one (HL-738), and a cancel hides what an older commit broke (HL-1221).
NO_CANCEL = {"cancel-in-progress": False}
for repo, wf in rendered.items():
    check(f"{repo}: every run finishes, unqueued", wf.get("concurrency") == NO_CANCEL)
check("the note says a rebuild deploys", "The rebuild deploys too" in rr.render_repo("nilufer", table["nilufer"], DEPLOY))
check("the note says a rebuild does not", "The rebuild does not deploy" in rr.render_repo(single, table[single], DEPLOY))
check("without it, deploy follows docker alone", arm_wf["jobs"].get("deploy", {"needs": "docker"})["needs"] == "docker")

refuses("a smoke with no manifest to check", arch_repo, {**table[arch_repo], "image_smoke": "true\n"}, "needs multi_arch")
refuses("multi_arch with image_env", arch_repo, {**table[arch_repo], "multi_arch": True, "image_env": {"X": "1"}}, "image_env")
check("a missing digest stops the merge before any login", refused.returncode == 1 and "left no digest" in refused.stdout)

# Refusals.
service = next(r for r, e in table.items() if e["family"] == "service" and "gates" in e)
package = next(r for r, e in table.items() if e["family"] == "package")
lint = next(r for r, e in table.items() if e["family"] == "lint")
refuses("unknown family", service, {**table[service], "family": "nope"}, "unknown family")
refuses("unknown repo key", service, {**table[service], "automerge": True}, "does not carry")
refuses("a package key on a service", service, {**table[service], "release_install": True}, "does not carry")
refuses("an install env with no release install", package,
        {**{k: v for k, v in table[package].items() if k != "release_install"}, "release_install_env": {"X": "1"}},
        "needs release_install")
refuses("an empty install env", "homelab-grafana-generator",
        {**table["homelab-grafana-generator"], "release_install_env": {}}, "non-empty mapping")
refuses("the push token in the release install", "homelab-grafana-generator",
        {**table["homelab-grafana-generator"], "release_install_env": {"NODE_AUTH_TOKEN": rr.FORGE_TOKEN}},
        "must not carry FORGE_REGISTRY_TOKEN")

# HL-1140: a repo whose main is protected releases through its deploy key. The option changes the release
# step alone: the key reaches no gate job, and a repo without it keeps the job token's push.
def release_step(wf):
    return next(st for st in wf["jobs"]["release"]["steps"] if st["name"] == "Run semantic-release (forge)")

def secrets_outside_release(wf):
    return [j for j, job in wf["jobs"].items() if j != "release" and "RELEASE_DEPLOY_KEY" in yaml.safe_dump(job)]

for fam_repo in (package, service):
    keyed = yaml.safe_load(rr.render_repo(fam_repo, {**table[fam_repo], "release_push": "deploy_key"}, DEPLOY))
    st = release_step(keyed)
    check(f"{fam_repo}: a deploy-key release reads the key and the forge's host key from secrets",
          st["env"].get("RELEASE_DEPLOY_KEY") == "${{ secrets.RELEASE_DEPLOY_KEY }}"
          and st["env"].get("RELEASE_KNOWN_HOSTS") == "${{ secrets.RELEASE_KNOWN_HOSTS }}")
    check(f"{fam_repo}: a deploy-key release rewrites only the push to the forge's SSH",
          st["env"]["GIT_CONFIG_COUNT"] == "2"
          and st["env"]["GIT_CONFIG_KEY_1"] == "url.ssh://git@forgejo.lepaux.com:2222/.pushInsteadOf"
          and st["env"]["GIT_CONFIG_VALUE_1"] == "https://forgejo.lepaux.com/"
          and st["env"]["GIT_CONFIG_KEY_0"].endswith(".extraHeader"))
    check(f"{fam_repo}: a deploy-key release pins the host key and still runs the forge release",
          "StrictHostKeyChecking=yes" in st["run"] and "UserKnownHostsFile=$keys/known_hosts" in st["run"]
          and st["run"].rstrip().endswith(rr.SEMANTIC_RELEASE) and "unset RELEASE_DEPLOY_KEY" in st["run"])
    check(f"{fam_repo}: the deploy key reaches no job but the release", secrets_outside_release(keyed) == [])
    bare = {k: v for k, v in table[fam_repo].items() if k != "release_push"}
    st0 = release_step(yaml.safe_load(rr.render_repo(fam_repo, bare, DEPLOY)))
    check(f"{fam_repo}: without release_push the release keeps the job token's push",
          "RELEASE_DEPLOY_KEY" not in st0["env"] and st0["env"]["GIT_CONFIG_COUNT"] == "1" and st0["run"] == rr.SEMANTIC_RELEASE)
refuses("an unknown release_push", package, {**table[package], "release_push": "ssh"}, "release_push must be one of")
refuses("a release_env that sets the push rewrite", package,
        {**table[package], "release_push": "deploy_key", "release_env": {"GIT_CONFIG_KEY_1": "x"}},
        "which the deploy-key push owns")
refuses("release_push on a family that pushes no release commit", lint, {**table[lint], "release_push": "deploy_key"},
        "does not carry")
pages = next(r for r, e in table.items() if e["family"] == "pages")
refuses("a site with no served proof", pages, {k: v for k, v in table[pages].items() if k != "served"}, "missing")
refuses("a site split over two jobs", pages, {**table[pages], "gates": {**table[pages]["gates"], "extra": table[pages]["gates"]["publish"]}}, "one job")
sited = next(r for r, e in table.items() if "site" in e)
refuses("a service's site with no served proof", sited,
        {**table[sited], "site": {k: v for k, v in table[sited]["site"].items() if k != "served"}}, "missing")
refuses("a service's site with no directory", sited,
        {**table[sited], "site": {k: v for k, v in table[sited]["site"].items() if k != "dir"}}, "missing")
refuses("a lint repo with gates", lint, {"family": "lint", "gates": {}}, "does not carry")
refuses("a service with no image timeout", service,
        {k: v for k, v in table[service].items() if k != "image_timeout"}, "missing")
image = next(r for r, e in table.items() if e["family"] == "image")
refuses("an image repo with no timeout", image, {k: v for k, v in table[image].items() if k != "image_timeout"}, "missing")
refuses("a package with no gates", package, {"family": "package"}, "missing")
for name, mutate, word in [
    ("a gate with no checkout", lambda g: g["steps"].remove("checkout"), "exactly one checkout"),
    ("a gate with two checkouts", lambda g: g["steps"].append("checkout"), "exactly one checkout"),
    ("a gate with an unknown key", lambda g: g.update(needs="x"), "does not carry"),
    ("a gate with no timeout", lambda g: g.pop("timeout"), "missing"),
    ("a gate on an unknown class", lambda g: g.update({"class": "huge"}), "unknown job class"),
]:
    entry = copy.deepcopy(table[service])
    mutate(next(iter(entry["gates"].values())))
    refuses(name, service, entry, word)

# HL-1225: a gate's class is its label, which is all that routes it to its Nomad job.
for job_class in ("heavy", "medium", "large", "sized", "browser"):
    entry = copy.deepcopy(table[service])
    gate_id, gate = next(iter(entry["gates"].items()))
    gate["class"] = job_class
    job = rr.gate_job(service, gate_id, gate)
    check(f"a {job_class} gate runs on ci-{job_class}", job["runs-on"] == ["self-hosted", "arm64", f"ci-{job_class}"])
# HL-1257: a sized-any gate names no arch, so a sized runner of either arch, srv-compute's included, takes it.
entry = copy.deepcopy(table[service])
gate_id, gate = next(iter(entry["gates"].items()))
gate["class"] = "sized-any"
check("a sized-any gate runs on ci-sized-any and names no arch",
      rr.gate_job(service, gate_id, gate)["runs-on"] == ["self-hosted", "ci-sized-any"])
check("an arch passed to sized-any is not offered", rr.runs_on("sized-any", "x64") == ["self-hosted", "ci-sized-any"])
# HL-1404: heavy-any the same, on homelab's opt-in job.
gate["class"] = "heavy-any"
check("a heavy-any gate runs on ci-heavy-any and names no arch",
      rr.gate_job(service, gate_id, gate)["runs-on"] == ["self-hosted", "ci-heavy-any"])

# HL-1252: gates side by side, gathered under the one name a branch rule and a deploy read. A gate whose
# need did not succeed is skipped, and a skipped job's status may pass a required check, so the gathering
# gate always runs and fails unless each gate it gathers succeeded: a red, a cancelled and a skipped
# gate each fail it, as its own step decides with the forge's results put in.
jidoka = rendered["jidoka"]["jobs"]
gather = jidoka["quality"]
check("jidoka: quality gathers lint, test and extras, past the tree check, and a pull request's sandbox builds (HL-1424)",
      gather["needs"] == ["tree", "lint", "test", "extras", "sandbox-changed", "sandbox-pr-arm64", "sandbox-pr-x64"])
check("jidoka: quality always runs", gather["if"] == "always()")
check("jidoka: quality runs nothing of the repo's", checkouts(gather) == [] and len(gather["steps"]) == 1)
check("jidoka: the image needs quality alone", jidoka["image"]["needs"] == "quality")
check("jidoka: each sandbox leg needs quality alone, and the merge quality and both legs (JID-103)",
      jidoka["sandbox-arm64"]["needs"] == jidoka["sandbox-x64"]["needs"] == "quality"
      and jidoka["sandbox"]["needs"] == ["quality", "sandbox-arm64", "sandbox-x64"])
check("jidoka: lint, test and extras run side by side, each past the tree check alone",
      all(jidoka[g]["needs"] == "tree" for g in ("lint", "test", "extras")))
check("jidoka: test keeps a sized runner to itself, on either arch (HL-1257)",
      jidoka["test"]["runs-on"] == ["self-hosted", "ci-sized-any"])
check("jidoka: test links with lld on arm64, and leaves the debug level to Cargo.toml (HL-1258)",
      jidoka["test"].get("env") == {"CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS": "-C link-arg=-fuse-ld=lld"})
check("jidoka: extras runs where a browser's libraries are", jidoka["extras"]["runs-on"][-1] == "ci-browser")
check("jidoka: lint runs on a lean heavy runner of either arch (HL-1404)",
      jidoka["lint"]["runs-on"] == ["self-hosted", "ci-heavy-any"])
# Nothing of the one gate it was is lost: each step the one gate ran, in one gate alone and in its order.
# The list is written out here, since main stops carrying the one gate once this lands. The split
# first left out the gate script (HL-1265), which this list then missed too.
steps = {g: [s["name"] for s in table["jidoka"]["gates"][g]["steps"]
             if isinstance(s, dict) and s["name"] != "Point at the runner's toolchain"]
         for g in ("lint", "test", "extras")}
check("jidoka: every step the one gate ran, run once", steps == {
    "lint": ["No file memory", "Build script", "Gate script", "Format", "Clippy", "Each crate alone", "Docs", "Dependencies"],
    "test": ["Test"],
    "extras": ["Wide sweep"],
})
# Jidoka's memories live in Jidoka (JID-360, HL-1308): lint runs the repo's own memory check, and runs it
# bare, so a missing script fails the step (bash exits 127) instead of skipping it.
memory_step = [s for s in jidoka["lint"]["steps"] if s.get("name") == "No file memory"]
check("jidoka: lint runs the memory check, failing closed (HL-1308)",
      len(memory_step) == 1 and memory_step[0]["run"] == "bash .claude/memory-check.sh")
# The portfolio's memories live in Jidoka too (GS-151), and its DAL check was once only in a hand edit of
# its rendered files, which a re-render would have dropped.
portfolio_runs = [s.get("run") for s in rendered["dlepaux.github.io"]["jobs"]["quality"]["steps"]]
check("dlepaux.github.io: the gate runs the memory check and the DAL check (GS-151)",
      "bash .claude/memory-check.sh" in portfolio_runs and "npm run check:dal" in portfolio_runs)
# The béret's memories live in Jidoka too, and its seal holds only if the gate the branch rule requires runs it.
# It runs before the LFS fetch and the compile, so a file memory fails the gate in seconds.
beret_steps = [s.get("name") or s.get("run") for s in rendered["the-beret-game"]["jobs"]["check"]["steps"]]
beret_memory = [s for s in rendered["the-beret-game"]["jobs"]["check"]["steps"] if s.get("name") == "No file memory"]
check("the-beret-game: the required gate runs the memory check, before the LFS fetch",
      len(beret_memory) == 1 and beret_memory[0]["run"] == "bash .claude/memory-check.sh"
      and "Fetch the LFS assets" in beret_steps
      and beret_steps.index("No file memory") < beret_steps.index("Fetch the LFS assets"))
# pedigree-tree's memories live in Jidoka too, and its one gate, verify, is the one the branch rule requires.
# It runs before the install, whose canvas compile is the job's first heavy step.
pedigree_steps = [s.get("name") or s.get("run") for s in rendered["pedigree-tree"]["jobs"]["verify"]["steps"]]
pedigree_memory = [s for s in rendered["pedigree-tree"]["jobs"]["verify"]["steps"] if s.get("name") == "No file memory"]
check("pedigree-tree: the required gate runs the memory check, before the install",
      len(pedigree_memory) == 1 and pedigree_memory[0]["run"] == "bash .claude/memory-check.sh"
      and "Install" in pedigree_steps
      and pedigree_steps.index("No file memory") < pedigree_steps.index("Install"))


# A pull request that left the sandbox's files alone, and main's push, where its pull request jobs are skipped.
UNCHANGED = ("pull_request", {"sandbox-changed": "success", "sandbox-pr-arm64": "skipped", "sandbox-pr-x64": "skipped"}, "false")
ON_PUSH = ("push", {"sandbox-changed": "skipped", "sandbox-pr-arm64": "skipped", "sandbox-pr-x64": "skipped"}, "")


def tested_gather_exit(job, results, tested, side=ON_PUSH):
    event, side_results, build = side
    step, results = job["steps"][0], {**results, **side_results}
    def put_in(value):
        value = re.sub(r"\$\{\{ needs\.([a-z0-9-]+)\.result \}\}", lambda m: results[m.group(1)], value)
        return value.replace("${{ needs.sandbox-changed.outputs.build }}", build).replace("${{ github.event_name }}", event)
    env = {**{k: put_in(v) for k, v in step["env"].items()}, "TESTED": tested,
           "TESTED_RUN": "https://forge.test/dlepaux/x/actions/runs/7/jobs/3", "PATH": os.environ["PATH"]}
    return subprocess.run(["bash", "-e", "-c", step["run"]], capture_output=True, text=True, env=env)


def gather_exit(job, results):
    """The gathering step, run as the runner would, with the forge's results for its needs put in."""
    return tested_gather_exit(job, results, "")


green = {"lint": "success", "test": "success", "extras": "success"}
check("jidoka: quality passes when every gate succeeded", gather_exit(gather, green).returncode == 0)
for gate in green:
    for result in ("failure", "cancelled", "skipped"):
        ran = gather_exit(gather, {**green, gate: result})
        check(f"jidoka: quality fails when {gate} ended {result}",
              ran.returncode != 0 and f"the gate {gate} ended {result}" in ran.stdout)

# HL-1259: a push to main whose tree is a pull request head's whose quality passed runs no gate again.
# Forgejo 17 evaluates a job's `if` on the server once its needs are done (job_emitter.go), so the tree
# job skips itself on a pull request and another branch's dispatch, and a gate it vouches for skips without a runner.
tree = jidoka["tree"]
check("jidoka: the tree check runs on a push to main and a dispatch of it alone",
      tree["if"] == "(github.event_name == 'push' || github.event_name == 'workflow_dispatch') && github.ref == 'refs/heads/main'")
check("jidoka: the tree check takes a light runner, briefly", tree["runs-on"] == ["self-hosted", "arm64", "ci-medium"]
      and tree["timeout-minutes"] == 5)
check("jidoka: the tree check needs nothing, so it starts the run", "needs" not in tree)
check("jidoka: a gate skips only on the tree check's yes",
      all(jidoka[g]["if"] == "!cancelled() && needs.tree.outputs.tested != 'true'" for g in ("lint", "test", "extras")))
tree_step = tree["steps"][0]
check("jidoka: the tree check trusts quality's status alone, by the run's own event",
      tree_step["env"]["GATE"] == "CI / quality" and tree_step["env"]["EVENT"] == "${{ github.event_name }}")
check("jidoka: the tree check reads with the run's own token, which holds no write secret",
      tree_step["env"]["RUN_TOKEN"] == "${{ github.token }}" and "secrets." not in yaml.safe_dump(tree))
check("jidoka: quality trusts a yes only from a tree check that succeeded",
      gather["steps"][0]["env"]["TESTED"] == "${{ needs.tree.result == 'success' && needs.tree.outputs.tested || '' }}")


skipped = {"lint": "skipped", "test": "skipped", "extras": "skipped"}
ran = tested_gather_exit(gather, skipped, "true")
check("jidoka: quality passes on a tested tree, naming the run that tested it",
      ran.returncode == 0 and "actions/runs/7/jobs/3" in ran.stdout)
check("jidoka: quality fails skipped gates with no yes", tested_gather_exit(gather, skipped, "").returncode != 0)
check("jidoka: quality takes no yes but `true`", tested_gather_exit(gather, skipped, "True").returncode != 0)
check("jidoka: quality fails a red gate with no yes", tested_gather_exit(gather, {**green, "lint": "failure"}, "").returncode != 0)


def git_in(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True,
                          env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": "/dev/null"}).stdout.strip()


def commit_file(repo, name, text):
    with open(f"{repo}/{name}", "w") as f:
        f.write(text)
    git_in(repo, "add", name)
    git_in(repo, "commit", "-q", "-m", name)
    return git_in(repo, "rev-parse", "HEAD")


import http.server, json as _tjson, threading, urllib.parse


class FakeStatuses(http.server.BaseHTTPRequestHandler):
    """The forge's combined status, per commit: (HTTP status, the statuses it lists); and its runs, per
    commit: (HTTP status, the runs it lists). Forgejo 17.0.4 filters `event` on the event it recorded,
    `pull_request_sync` for a head pushed to an open pull request, and answers `pull_request` for it: a
    query for event=pull_request finds no such run (HL-1259)."""
    answers, runs, asked = {}, {}, []

    def do_GET(self):
        FakeStatuses.asked.append((self.path, self.headers.get("Authorization")))
        m = re.fullmatch(r"/api/v1/repos/dlepaux/x/commits/([0-9a-f]{40})/status\?limit=50", self.path)
        path, _, query = self.path.partition("?")
        if path == "/api/v1/repos/dlepaux/x/actions/runs":
            asked = dict(urllib.parse.parse_qsl(query))
            code, runs = FakeStatuses.runs.get(asked.get("head_sha"), (404, []))
            runs = [{k: v for k, v in r.items() if k != "recorded"} for r in runs
                    if asked.get("event") in (None, r["recorded"])]
            body = {"total_count": len(runs), "workflow_runs": runs}
        else:
            code, statuses = FakeStatuses.answers.get(m and m.group(1), (404, []))
            body = {"state": "success", "statuses": statuses}
        if self.headers.get("Authorization") != "token run-token":
            code = 401
        body = _tjson.dumps(body).encode()
        self.send_response(code)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def status(context="CI / quality (pull_request)", state="success", creator=None,
           url="/dlepaux/x/actions/runs/7/jobs/3"):
    return {"context": context, "status": state, "creator": creator, "target_url": url}


def run(sha, number=7, state="success", event="pull_request", recorded="pull_request_sync"):
    """A run as Forgejo 17.0.4 answers it, `workflow_id` the file's name on every event (read on Jidoka's
    push 23674, pull request 23665 and dispatch 23683)."""
    return {"id": 20000 + number, "index_in_repo": number, "event": event, "commit_sha": sha, "status": state,
            "workflow_id": "ci.yml", "recorded": recorded}


with tempfile.TemporaryDirectory() as tree_dir:
    src = f"{tree_dir}/src"
    os.mkdir(src)
    git_in(src, "init", "-q", "-b", "main")
    git_in(src, "config", "uploadpack.allowFilter", "true")  # as the forge serves it: commits without their trees
    base = commit_file(src, "a", "1")
    git_in(src, "checkout", "-q", "-b", "pr")
    head = commit_file(src, "b", "2")
    git_in(src, "checkout", "-q", "main")
    git_in(src, "merge", "-q", "--no-ff", "-m", "merge", "pr")
    merge = git_in(src, "rev-parse", "HEAD")  # main had not moved: the merge's tree is the head's
    git_in(src, "checkout", "-q", "-b", "moved", base)
    commit_file(src, "c", "3")
    git_in(src, "merge", "-q", "--no-ff", "-m", "merge", "pr")
    moved = git_in(src, "rev-parse", "HEAD")  # main had moved: the merge holds a tree no run tested
    git_in(src, "checkout", "-q", "-b", "o1", base)
    o1 = commit_file(src, "d", "4")
    git_in(src, "checkout", "-q", "-b", "o2", base)
    commit_file(src, "e", "5")
    git_in(src, "merge", "-q", "--no-ff", "-m", "octopus", "o1", "pr")
    octopus = git_in(src, "rev-parse", "HEAD")
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeStatuses)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    api = f"http://127.0.0.1:{server.server_address[1]}/api/v1"

    def tree_check(sha, answers, repo_url=f"file://{src}", runs=None, seed=False, token="run-token", event="push"):
        """By default each commit the statuses name has one green pull request run, #7."""
        FakeStatuses.answers, FakeStatuses.asked = answers, []
        FakeStatuses.runs = {c: (200, [run(c)]) for c in answers} if runs is None else runs
        work = tempfile.mkdtemp(dir=tree_dir)
        if seed:
            open(f"{work}/left-over", "w").close()
        out = f"{work}.out"
        open(out, "w").close()
        done = subprocess.run(["bash", "-e", "-c", tree_step["run"]], cwd=work, capture_output=True, text=True, env={
            "PATH": os.environ["PATH"], "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_COUNT": "0",
            "REPO_URL": repo_url, "SHA": sha, "RUN_TOKEN": token, "GATE": "CI / quality", "EVENT": event,
            "GITHUB_OUTPUT": out, "GITHUB_API_URL": api, "GITHUB_REPOSITORY": "dlepaux/x",
            "GITHUB_SERVER_URL": "https://forge.test/"})
        return done, open(out).read()

    yes = "tested=true\nrun=https://forge.test/dlepaux/x/actions/runs/7/jobs/3\n"
    done, said = tree_check(merge, {head: (200, [status(), status("CI / lint (pull_request)")])})
    check("tree: a merge whose tree is its tested head's says yes, with the run that tested it",
          done.returncode == 0 and said == yes)
    # A limit alone is ignored: without a page, the forge answers every run it has (17 MB on Jidoka).
    check("tree: it asks the head's statuses, then a page of its runs, with the run's own token",
          FakeStatuses.asked == [(f"/api/v1/repos/dlepaux/x/commits/{head}/status?limit=50", "token run-token"),
                                 (f"/api/v1/repos/dlepaux/x/actions/runs?head_sha={head}&page=1&limit=50",
                                  "token run-token")])
    done, said = tree_check(head, {head: (200, [status()])})
    check("tree: a fast-forward to a tested head says yes", done.returncode == 0 and said == yes)
    done, said = tree_check(merge, {head: (200, [status()])}, runs={head: (200, [run(head, recorded="pull_request")])})
    check("tree: a head tested as its pull request opened says yes", done.returncode == 0 and said == yes)
    done, said = tree_check(head, {head: (200, [status()])}, runs={head: (200, [
        run(head, number=8, state="running", event="push", recorded="push"), run(head)])})
    check("tree: a head's other runs do not hide the one its status names", done.returncode == 0 and said == yes)
    for name, sha, answers in (
        ("a merge past a moved main", moved, {head: (200, [status()])}),
        ("a merge of three parents", octopus, {head: (200, [status()]), o1: (200, [status()])}),
    ):
        done, said = tree_check(sha, answers)
        check(f"tree: {name} says no, asking the forge nothing", done.returncode == 0 and said == "" and FakeStatuses.asked == []
              and "runs its whole gate" in done.stdout)
    for name, answers in (
        ("a head whose quality is pending", {head: (200, [status(state="pending")])}),
        ("a head whose quality failed", {head: (200, [status(state="failure")])}),
        ("a head whose quality a user posted", {head: (200, [status(creator={"login": "dlepaux"})])}),
        ("a head whose quality links another repo's run", {head: (200, [status(url="/dlepaux/y/actions/runs/7/jobs/3")])}),
        ("a head whose quality links no run", {head: (200, [status(url="https://evil.test/dlepaux/x/actions/runs/7/jobs/3")])}),
        ("a head with no quality status", {head: (200, [status("CI / lint (pull_request)")])}),
        ("a head whose quality status is twice", {head: (200, [status(), status()])}),
        ("a head with quality on a push alone", {head: (200, [status("CI / quality (push)")])}),
        ("a head the forge refuses to tell of", {head: (404, [status()])}),
    ):
        done, said = tree_check(merge, answers)
        check(f"tree: {name} says no, and the step passes", done.returncode == 0 and said == "")
    for name, runs in (
        ("a head whose runs the forge does not list", {head: (403, [run(head)])}),
        ("a head with no run of the status's number", {head: (200, [run(head, number=8)])}),
        ("a head whose run of that number is twice", {head: (200, [run(head), run(head)])}),
        ("a head whose run failed as a whole", {head: (200, [run(head, state="failure")])}),
        ("a head whose run is still running", {head: (200, [run(head, state="running")])}),
        ("a head whose run is another commit's", {head: (200, [run(base)])}),
        ("a head whose run is a push's", {head: (200, [run(head, event="push", recorded="push")])}),
    ):
        done, said = tree_check(merge, {head: (200, [status()])}, runs=runs)
        check(f"tree: {name} says no, and the step passes",
              done.returncode == 0 and said == "" and "runs its whole gate" in done.stdout)
    done, said = tree_check(merge, {head: (200, [status()])}, token="")
    check("tree: a request it cannot make is a doubt, not a red step",
          done.returncode == 0 and said == "" and "::error::" not in done.stdout and "runs its whole gate" in done.stdout)
    done, said = tree_check(merge, {head: (200, [status()])}, seed=True)
    check("tree: a workspace that is not empty says no, asking the forge nothing",
          done.returncode == 0 and said == "" and FakeStatuses.asked == [] and "not empty" in done.stdout)
    done, said = tree_check(merge, {head: (200, [status()])}, repo_url=f"file://{tree_dir}/nowhere")
    check("tree: a fetch that fails says no, and the step passes",
          done.returncode == 0 and said == "" and "did not finish" in done.stdout)
    # A dispatch on main builds its head again: the push run of that very commit vouches for it, whatever
    # shape the commit has, and nothing else does.
    pushed = status("CI / quality (push)")
    push_run = run(moved, event="push", recorded="push")
    dispatched = {"number": 8, "state": "success", "event": "", "recorded": "workflow_dispatch"}
    done, said = tree_check(moved, {moved: (200, [pushed])}, event="workflow_dispatch",
                            runs={moved: (200, [run(moved, **dispatched), push_run])})
    check("tree: a dispatch of a commit whose push run was green says yes, with that run", done.returncode == 0 and said == yes)
    for name, answers, runs in (
        ("whose push run failed past its gate", [pushed], [{**push_run, "status": "failure"}]),
        ("whose push run is still running", [pushed], [{**push_run, "status": "running"}]),
        ("whose push run is another workflow's", [pushed], [{**push_run, "workflow_id": "other.yml"}]),
        ("no push run tested", [], []),
        ("only a pull request's run tested", [status()], [run(moved)]),
        ("whose push status links a pull request's run", [pushed], [run(moved)]),
        ("whose push status links another dispatch", [pushed], [run(moved, **{**dispatched, "number": 7})]),
    ):
        done, said = tree_check(moved, {moved: (200, answers)}, runs={moved: (200, runs)}, event="workflow_dispatch")
        check(f"tree: a dispatch of a commit {name} says no, and the step passes",
              done.returncode == 0 and said == "" and "runs its whole gate" in done.stdout)
    done, said = tree_check(merge, {head: (200, [status()])}, event="workflow_dispatch")
    check("tree: a dispatch does not ask its merge's pull request head", done.returncode == 0 and said == "")
    server.shutdown()

for name, mutate, word in (
    ("tested_tree that is not true or false", lambda e: e["gates"]["quality"].update(tested_tree="yes"), "true or false"),
    ("tested_tree past a gate named tree", lambda e: e["gates"].update(tree=copy.deepcopy(e["gates"]["lint"])), "named tree"),
    ("tested_tree over a gate whose step runs by event",
     lambda e: e["gates"]["lint"]["steps"][-1].update({"if": "github.event_name == 'push'"}), "alike on every event"),
    ("tested_tree over a gate that reads the event",
     lambda e: e["gates"]["lint"]["steps"][-1].update(run="echo ${{ github.event_name }}"), "alike on every event"),
    ("tested_tree over a gate that reads its ref in the shell",
     lambda e: e["gates"]["lint"]["steps"][-1].update(run='[ "$GITHUB_REF" = refs/heads/main ] || exit 0'), "alike on every event"),
    ("tested_tree over a gate that reads the base ref",
     lambda e: e["gates"]["lint"]["steps"][-1].update(run="echo ${GITHUB_BASE_REF}"), "alike on every event"),
    ("tested_tree over a gate whose env reads the ref",
     lambda e: e["gates"]["lint"].update(env={"R": "${{ github.ref }}"}), "alike on every event"),
    ("tested_tree over a gate that reads a secret",
     lambda e: e["gates"]["lint"]["steps"][-1].update(run="echo ${{ secrets.X }}"), "alike on every event"),
):
    entry = copy.deepcopy(table["jidoka"])
    mutate(entry)
    refuses(name, "jidoka", entry, word)
entry = copy.deepcopy(table["jidoka"])
entry["family"] = "verify"
for key in set(entry) - rr.FAMILY_KEYS["verify"]:
    entry.pop(key)
refuses("tested_tree outside the image family", "jidoka", entry, "image family's alone")
entry = copy.deepcopy(table["jidoka"])
entry["gates"]["quality"].pop("tested_tree")
plain_jobs = yaml.safe_load(rr.render_repo("jidoka", entry, DEPLOY))["jobs"]
check("jidoka: without tested_tree, no tree check and the gates need nothing",
      "tree" not in plain_jobs and all("needs" not in plain_jobs[g] for g in ("lint", "test", "extras")))

gathers = copy.deepcopy(table["jidoka"])
for name, gathered, word in [
    ("a gathering gate naming no gate", [], "gathers takes"),
    ("a gathering gate naming a gate twice", ["lint", "lint"], "gathers takes"),
    ("a gathering gate naming an unknown gate", ["lint", "nope"], "gathers takes"),
    ("a gathering gate naming a gathering gate", ["lint", "quality"], "gathers takes"),
    ("a gathering gate naming no list", "lint", "gathers takes"),
]:
    entry = copy.deepcopy(gathers)
    entry["gates"]["quality"] = {"gathers": gathered}
    refuses(name, "jidoka", entry, word)
entry = copy.deepcopy(gathers)
entry["gates"]["quality"]["steps"] = ["checkout"]
refuses("a gathering gate with steps of its own", "jidoka", entry, "does not carry")

# HL-798: a service ships as SERVICE_FILES, the model above split by trigger. The split must run the
# same jobs as the model on every run, and leave no job holding a runner to skip itself on an event
# its file already rules out. Forgejo 15.0.11's rule (services/actions/job_emitter.go): a job with
# an `if:` always goes to a runner, which evaluates it; a job with none runs when every need succeeded
# and is skipped by the server otherwise. A condition with no status function is success() && it.
# Forgejo 17 evaluates the `if` on the server too (HL-1259), so `wasted` now counts the runners 15
# would have taken; the split's reason is gone but its runs must still match the model's.
import itertools
import schedule


def evaluate(expr, event, ref, needs, results, versions, latests=None):
    """The conditions' whole vocabulary; any other word is a NameError, so the case fails loudly."""
    def need(m, value):
        if m.group(1) not in needs:
            raise KeyError(f"{expr!r} reads needs.{m.group(1)}, which the job does not need")
        return repr(value(m.group(1)))
    py = re.sub(r"needs\.([a-z0-9-]+)\.result", lambda m: need(m, results.get), expr)
    py = re.sub(r"needs\.([a-z0-9-]+)\.outputs\.version", lambda m: need(m, lambda j: versions.get(j, "")), py)
    py = re.sub(r"needs\.([a-z0-9-]+)\.outputs\.latest", lambda m: need(m, lambda j: (latests or {}).get(j, "")), py)
    # HL-1259's tree check: what it answered, when it succeeded; a skipped job has no outputs.
    py = re.sub(r"needs\.([a-z0-9-]+)\.outputs\.tested",
                lambda m: need(m, lambda j: TREE_SAYS if results.get(j) == "success" else ""), py)
    # HL-1424's path check, the same way.
    py = re.sub(r"needs\.([a-z0-9-]+)\.outputs\.build",
                lambda m: need(m, lambda j: CHANGED_SAYS if results.get(j) == "success" else ""), py)
    for word, value in (("github.event_name", repr(event)), ("github.ref", repr(ref)), ("always()", "True"),
                        ("!cancelled()", "True"), ("!=", " != "),
                        ("&&", " and "), ("||", " or ")):
        py = py.replace(word, value)
    return eval(py, {"__builtins__": {}})


def run(wf, event, ref, outcome):
    """Each job's result, and the jobs a runner took only to skip."""
    jobs, results, versions, latests, wasted = wf["jobs"], {}, {}, {}, set()
    pending = list(jobs)
    while pending:
        job_id = next(j for j in pending if all(n in results for n in needs_of(jobs[j])))
        pending.remove(job_id)
        job, needs = jobs[job_id], needs_of(jobs[job_id])
        green = all(results[n] == "success" for n in needs)
        if "if" not in job:
            runs = green
        else:
            value = evaluate(job["if"], event, ref, needs, results, versions, latests)
            # A status function lifts the rule that every need succeeded; no run here is cancelled.
            runs = value if "always()" in job["if"] or "cancelled()" in job["if"] else green and value
            if not runs:
                wasted.add(job_id)
        # A third value is the build's `latest` output: "false" when its branch had moved on (HL-1221).
        result, version, *latest = outcome(job_id) if runs else ("skipped", "")
        results[job_id] = result
        if version:
            versions[job_id] = version
        if result == "success":
            latests[job_id] = latest[0] if latest else "true"
    return results, wasted


TREE_SAYS = ""  # The tree check's answer in every run below but its own cases' (HL-1259).
CHANGED_SAYS = "true"  # And a side image's path check's (HL-1424).
RUNS = (("push", "refs/heads/main"), ("pull_request", "refs/pull/7/head"), ("schedule", "main"),
        ("workflow_dispatch", "refs/heads/main"), ("workflow_dispatch", "refs/heads/forge-ci"))
OUTCOMES = list(itertools.product(("success", "failure"), (("success", "1.2.3"), ("success", ""), ("failure", "")),
                                  ("success", "stale", "failure")))


def outcome_of(gates, gate, release, build):
    def outcome(job_id):
        if job_id == "release":
            return release
        if job_id in gates:
            return (gate if job_id == gates[0] else "success"), ""
        if plain(job_id) in ("docker", "rebuild") or job_id == "image" or job_id.endswith("-image"):
            # A stale build is green but left :latest to the newer run, which deploys instead.
            return ("success", "", "false") if build == "stale" else (build, "")
        return "success", ""
    return outcome


def split_cases(name, repo, entry):
    model = yaml.safe_load(rr.render_repo(repo, entry, DEPLOY))
    files = {f: yaml.safe_load(rr.render_file(repo, entry, f, DEPLOY)) for f in rr.files_of(entry)}
    check(f"{name}: its files are SERVICE_FILES", list(files) == list(rr.SERVICE_FILES))
    check(f"{name}: each event in exactly one file",
          sorted(e for wf in files.values() for e in wf["on"]) == sorted(model["on"]))
    check(f"{name}: each file triggers as the model does", all(wf["on"][e] == model["on"][e] for wf in files.values() for e in wf["on"]))
    check(f"{name}: every file keeps the name required checks are keyed on", all(wf["name"] == "CI/CD" for wf in files.values()))
    check(f"{name}: every file mails a failed run", all(wf["enable-email-notifications"] is True for wf in files.values()))
    check(f"{name}: every file lets each run finish, unqueued", all(wf.get("concurrency") == NO_CANCEL for wf in files.values()))
    for f, wf in files.items():
        for job_id, job in wf["jobs"].items():
            same = {k: v for k, v in job.items() if k not in ("needs", "if")}
            check(f"{name}/{f}/{job_id}: the model's job but for needs and if",
                  job_id in model["jobs"] and same == {k: v for k, v in model["jobs"][job_id].items() if k not in ("needs", "if")})
            check(f"{name}/{f}/{job_id}: needs only jobs in its file", set(needs_of(job)) <= set(wf["jobs"]))
    gates = [j for j in model["jobs"] if "if" not in model["jobs"][j] and not needs_of(model["jobs"][j])]
    wasted_model = wasted_split = 0
    seen = {}  # per file and job: (runs, every need green) over the file's runs
    for (event, ref), (gate, release, build) in itertools.product(RUNS, OUTCOMES):
        outcome = outcome_of(gates, gate, release, build)
        results, wasted = run(model, event, ref, outcome)
        ran_model = {j for j, r in results.items() if r != "skipped"}
        wasted_model += len(wasted)
        ran = set()
        for f, wf in files.items():
            if event not in wf["on"]:
                continue
            results, wasted = run(wf, event, ref, outcome)
            ran |= {j for j, r in results.items() if r != "skipped"}
            wasted_split += len(wasted)
            for job_id, job in wf["jobs"].items():
                if "if" in job:
                    green = all(results[n] == "success" for n in needs_of(job))
                    seen.setdefault((f, job_id), set()).add((results[job_id] != "skipped", green))
        if ran != ran_model:
            check(f"{name}: {event} {ref} gate={gate} release={release} build={build} runs as the model", False)
            break
    else:
        check(f"{name}: every run runs exactly the model's jobs", True)
    # A condition that never holds in its file, or holds exactly when every need is green, is one the
    # trigger already decided: the job holds a runner for nothing, or should have no `if:` at all.
    for (f, job_id), pairs in seen.items():
        check(f"{name}/{f}/{job_id}: its condition can hold", any(r for r, _ in pairs))
        check(f"{name}/{f}/{job_id}: its condition decides something", any(r != g for r, g in pairs))
    check(f"{name}: fewer runners taken to skip ({wasted_model} -> {wasted_split})", wasted_split < wasted_model)
    return wasted_model, wasted_split


variants = [(r, r, e) for r, e in table.items() if e["family"] == "service"] + [
    ("multi_arch", arch_repo, {**table[arch_repo], "multi_arch": True}),
    ("multi_arch with a smoke", arch_repo, smoke_entry),
    ("an x64 image", single, {**table[single], "image_arch": "x64"}),
    ("every push, deployed", single, every_entry),
    ("a rebuild deployed", single, {**table[single], "deploy_rebuild": True, "deploy_url": "https://example.test/deploy"}),
]
covered = {k for _, _, e in variants for k in ("multi_arch", "image_smoke", "image_on_every_push", "deploy_rebuild", "site", "deploy_url") if e.get(k)}
check("the split's cases cover every option that moves a job", covered == {
    "multi_arch", "image_smoke", "image_on_every_push", "deploy_rebuild", "site", "deploy_url"})
totals = [split_cases(*v) for v in variants]
print(f"split: runners taken to skip over {len(RUNS) * len(OUTCOMES)} runs per variant: "
      f"{sum(t[0] for t in totals)} -> {sum(t[1] for t in totals)}")

# What the split moves, named: a pull request runs the gates alone, and only a push can release.
for repo, entry in table.items():
    if entry["family"] != "service":
        continue
    files = {f: yaml.safe_load(rr.render_file(repo, entry, f, DEPLOY)) for f in rr.files_of(entry)}
    check(f"{repo}: a pull request runs its gates and nothing else",
          set(files["pull-request.yml"]["jobs"]) == set(entry.get("gates", {})))
    check(f"{repo}: the push file releases with no condition", "if" not in files["ci.yml"]["jobs"]["release"])
    check(f"{repo}: nothing else releases", all("release" not in wf["jobs"] for f, wf in files.items() if f != "ci.yml"))
    check(f"{repo}: the weekly line is its own minute, in rebuild.yml alone",
          files["rebuild.yml"]["on"]["schedule"] == [{"cron": schedule.cron(repo, "1")}]
          and all("schedule" not in wf["on"] for f, wf in files.items() if f != "rebuild.yml"))
    check(f"{repo}: each file says why it is split", all("One of three files" in rr.render_file(repo, entry, f, DEPLOY)
                                                          for f in files))
check("the model does not claim to be split", "One of three files" not in rr.render_repo(single, table[single], DEPLOY))
check("--list names a service's three files and one for the rest", [
    line.split(" ") for line in subprocess.run([sys.executable, f"{root}/forgejo/render_repo.py", "--list"],
                                               text=True, capture_output=True, check=True).stdout.splitlines()
] == [[r, f] for r, e in table.items() for f in rr.files_of(e)])
for name, call, word in (
    ("a file the service does not have", lambda: rr.render_file(single, table[single], "other.yml", DEPLOY), "not other.yml"),
    ("a split for a package", lambda: rr.render_repo(package, table[package], DEPLOY, ("push",)), "only a service"),
    ("an event a service does not take", lambda: rr.render_repo(single, table[single], DEPLOY, ("release",)), "not a service's"),
    ("no events at all", lambda: rr.render_repo(single, table[single], DEPLOY, ()), "not a service's"),
):
    try:
        call()
    except RenderError as e:
        check(f"refused: {name} ({e})", word in str(e))
    else:
        check(f"refused: {name}", False)

# The forge registry (homelab HL-787 item 6, HL-843). FORGE_REGISTRY_TOKEN is owner-wide
# write:package, so it may sit in the env of a pushing step alone, and only behind FORGE_PUBLISHES: a
# pull request's or a branch's run reads it empty whatever its job's condition. A smoke pulls with
# FORGE_PACKAGE_READ_TOKEN, owner-wide too and guarded the same way. Each GHCR render stays as it was.
FORGE_STDIN_LOGIN = """printf '%s' "$FORGE_REGISTRY_TOKEN" | docker login forgejo.lepaux.com -u "$FORGE_REGISTRY_USER" --password-stdin"""
FORGE_READ_STDIN_LOGIN = """printf '%s' "$FORGE_PACKAGE_READ_TOKEN" | docker login forgejo.lepaux.com -u "$FORGE_REGISTRY_USER" --password-stdin"""
# Each token: its guarded expression, the line that logs in with it, and the jobs that may hold it.
# The lines are written out here, not read from the generator, so a constant that gains a leak fails
# these checks instead of redefining them.
TOKENS = {
    "FORGE_REGISTRY_TOKEN": (rr.FORGE_TOKEN, FORGE_STDIN_LOGIN, ("docker", "rebuild", "image")),
    "FORGE_PACKAGE_READ_TOKEN": (rr.FORGE_READ_TOKEN, FORGE_READ_STDIN_LOGIN, ("smoke",)),
}


def ghcr_twin(repo):
    """The entry as it would be on GHCR: a real forge entry (GS-116 was the first) loses its key."""
    entry = copy.deepcopy(table[repo])
    entry.pop("registry", None)
    if entry.pop("release_test", False):  # HL-1295: the forge's alone, so its twin ships by the webhook
        entry["deploy_url"] = "https://example.test/deploy"
    return entry


def forge_twin(repo):
    """The entry as it is, or would be, on the forge."""
    return {**copy.deepcopy(table[repo]), "registry": "forge"}


# The move of :latest (HL-1221) reads the push token in this one line, to trade it at the registry's
# token realm over https: never into argv or a log.
MOVE_READS = {"FORGE_REGISTRY_TOKEN":
              'CREDENTIAL = os.environ.get("FORGE_REGISTRY_USER", ""), os.environ.get("FORGE_REGISTRY_TOKEN", "")'}


def mover(step, name):
    return (step.get("name") == "Move latest" and name in MOVE_READS
            and step.get("run") in (rr.move_latest_run("forge"), rr.move_latest_run("forge", names_digest=True))
            and [line for line in step["run"].splitlines() if name in line] == [MOVE_READS[name]])


def script_call(run):
    """The repo's own build script, alone or told which image; sync-repos.sh holds it to its contract."""
    return re.fullmatch(re.escape(rr.BUILD_IMAGE) + r"( [a-z][a-z0-9-]*)?", run) is not None


NPM_READ = "${{ secrets.FORGE_PACKAGE_READ_TOKEN }}"


def npm_carrier(step, name):
    """A step that holds the read token only as npm's install credential: a gate's `npm ci`, or the
    build script whose image installs @dlepaux packages (render_repo.py's FORGE_READ_TOKEN note,
    homelab HL-945, HL-948). Those read it unguarded, as NPM_TOKEN did; a registry login never does."""
    env, run = step.get("env", {}), step.get("run", "")
    return (name == "FORGE_PACKAGE_READ_TOKEN" and env.get("NODE_AUTH_TOKEN") == NPM_READ
            and name not in env and (re.fullmatch(r"npm ci( --[a-z-]+)*", run.strip()) or script_call(run)))


def token_steps(wf, name):
    for job_id, job in wf["jobs"].items():
        for step in job.get("steps", []):
            if name in yaml.safe_dump(step) and not npm_carrier(step, name):
                yield job_id, step


def npm_carriers(wf, name):
    return [s for job in wf["jobs"].values() for s in job.get("steps", []) if npm_carrier(s, name)]


single = next(r for r, e in table.items() if e["family"] == "service" and not e.get("multi_arch") and "image_env" not in e)
image_family = next(r for r, e in table.items() if e["family"] == "image")
images_family = next(r for r, e in table.items() if e["family"] == "images")
# Every entry whose family can carry a registry renders for the forge, so each repo HL-843 flips is
# checked before its flip as well as after it.
forge_renders = {}
for repo in [r for r, e in table.items() if "registry" in rr.FAMILY_KEYS[e["family"]]]:
    entry = forge_twin(repo)
    scopes = [rr.SERVICE_EVENTS, *rr.SERVICE_FILES.values()] if entry["family"] == "service" else [rr.SERVICE_EVENTS]
    for events in scopes:
        forge_renders[(repo, tuple(events))] = rr.render_repo(repo, entry, DEPLOY, events=events)
    check(f"{repo}: registry ghcr renders as no registry key",
          rr.render_repo(repo, {**ghcr_twin(repo), "registry": "ghcr"}, DEPLOY) == rr.render_repo(repo, ghcr_twin(repo), DEPLOY))
# The table is the coverage, so it must keep a case of every option and family that moves a token.
forge_covered = {table[r]["family"] for r, _ in forge_renders} | {
    k for r, _ in forge_renders for k in ("multi_arch", "image_smoke", "image_env", "image_on_every_push",
                                           "deploy_rebuild", "deploy_url") if table[r].get(k)}
check(f"the forge renders cover every option and family that moves a token ({sorted(forge_covered)})", forge_covered >= {
    "service", "image", "images", "multi_arch", "image_smoke", "image_env", "image_on_every_push", "deploy_rebuild", "deploy_url"})

rendered_tokens = {name: set() for name in TOKENS}
for (repo, events), text in forge_renders.items():
    wf = yaml.safe_load(text)
    where = f"{repo} forge {'+'.join(wf['on'])}"
    check(f"{where}: no GHCR credential left", "GHCR_WRITE_TOKEN" not in text and "docker login ghcr.io" not in text)
    for name, (guarded, stdin_login, holders) in TOKENS.items():
        # Each mention of the secret is the guarded expression, so no step reads it bare.
        check(f"{where}: {name} is read only behind FORGE_PUBLISHES",
              text.count(f"secrets.{name}") - len(npm_carriers(wf, name)) == text.count(guarded))
        steps = list(token_steps(wf, name))
        for job_id, step in steps:
            env, body = step.get("env", {}), step.get("run", "")
            check(f"{where}/{job_id}: {name} is guarded", env.get(name) == guarded)
            if name in env:
                rendered_tokens[name].add(env[name])
            check(f"{where}/{job_id}: the image is the forge's", env.get("IMAGE") == f"forgejo.lepaux.com/dlepaux/{repo}")
            check(f"{where}/{job_id}: the user is the repo var", env.get("FORGE_REGISTRY_USER") == "${{ vars.FORGE_REGISTRY_USER }}")
            # A step that holds it logs in with it: inline, or in the repo's build script.
            check(f"{where}/{job_id}: only a step that logs in holds {name}",
                  script_call(body) or stdin_login + "\n" in body or mover(step, name))
            # Past its emptiness check and its stdin login, a script names the token nowhere: an echo, a
            # `docker login -p` or a `-e` beside them would leak it.
            named = [line for line in body.splitlines() if name in line]
            allowed = [line for line in named if re.fullmatch(r': "\$\{' + name + r':\?[^}$`]*\}"', line) or line == stdin_login]
            check(f"{where}/{job_id}: {name} is in no argv or log",
                  mover(step, name) or named == allowed and (script_call(body) or len(named) == 2))
        check(f"{where}: every {'/'.join(holders)} job holds {name}, and no other job",
              {j for j, _ in steps} == {j for j in wf["jobs"] if plain(j) in holders
                                                  or ("image" in holders and plain(j) in table[repo].get("side_images", {}))})
        check(f"{where}: no job holds {name} outside its steps",
              all(name not in yaml.safe_dump({k: v for k, v in job.items() if k != "steps"}) for job in wf["jobs"].values()))
    family_checks = {"image": image_family_checks, "images": images_family_checks}.get(table[repo]["family"])
    if family_checks:
        family_checks(f"{repo} forge", forge_twin(repo), wf)

# The token expressions the renders carry, evaluated here: what a step reads on each event. They are
# the rendered strings, not FORGE_PUBLISHES, so a constant that drops the guard fails the table.
# Python's and/or mirror the expression language's &&/|| on these strings; this checks the logic,
# not how Forgejo's parser reads it (GitHub, for one, compares strings case-insensitively).
SECRETS = {"FORGE_REGISTRY_TOKEN": "the-push-token", "FORGE_PACKAGE_READ_TOKEN": "the-read-token"}


def value_of(expr, event, ref):
    """One `${{ }}` expression on a run: a token reads its secret's value or '', PUBLISH a bool."""
    py = expr[4:-3].replace("&&", " and ").replace("||", " or ")
    names = {"github": type("G", (), {"event_name": event, "ref": ref}), "secrets": type("S", (), SECRETS)}
    return eval(py, {"__builtins__": {}}, names)


for name in TOKENS:
    check(f"every forge step carries one {name} expression", len(rendered_tokens[name]) == 1)
    if len(rendered_tokens[name]) != 1:
        continue  # the check above failed, and no one expression is left to evaluate
    expr = next(iter(rendered_tokens[name]))
    check(f"the {name} expression is a ${{{{ }}}} block", expr.startswith("${{ ") and expr.endswith(" }}"))
    for event, ref, want in [
        ("push", "refs/heads/main", True),
        ("workflow_dispatch", "refs/heads/main", True),
        ("schedule", "main", True),  # Forgejo hands a schedule the bare branch
        ("schedule", "refs/heads/main", True),
        ("workflow_dispatch", "refs/heads/feature", False),
        ("workflow_dispatch", "main", False),
        ("push", "refs/heads/feature", False),
        ("push", "refs/tags/v1.0.0", False),
        ("pull_request", "refs/pull/3/head", False),
        ("pull_request", "refs/heads/main", False),
        ("pull_request_target", "refs/heads/main", False),
        ("release", "refs/heads/main", False),
    ]:
        check(f"a {name} step on {event} {ref} reads {'it' if want else 'nothing'}",
              value_of(expr, event, ref) == (SECRETS[name] if want else ""))

# Every run of every forge render, through the simulator above: a job that runs holding a token finds
# it set, so no publish fails on an empty one. The image family's build alone runs where it may not
# publish, and its script reads PUBLISH, so it must find the token set exactly when PUBLISH is true.
for (repo, events), text in forge_renders.items():
    wf = yaml.safe_load(text)
    where = f"{repo} forge {'+'.join(wf['on'])}"
    # RUNS' one push is to main, which holds only while the trigger takes no other branch: a branch's
    # push would read the token empty, and an image on every push would then fail its login there.
    check(f"{where}: a push runs on main only", "push" not in wf["on"] or wf["on"]["push"] == {"branches": ["main"]})
    gates = [j for j in wf["jobs"] if ("if" not in wf["jobs"][j] and not needs_of(wf["jobs"][j]))
             or wf["jobs"][j].get("if") == rr.TESTED_GATE_IF]
    holding = [(j, s) for name in TOKENS for j, s in token_steps(wf, name)]
    wrong = []
    for (event, ref), (gate, release, build) in itertools.product(RUNS, OUTCOMES):
        if event not in wf["on"]:
            continue
        results, _ = run(wf, event, ref, outcome_of(gates, gate, release, build))
        for job_id, step in holding:
            if results[job_id] == "skipped":
                continue
            env = step["env"]
            publish = value_of(env["PUBLISH"], event, ref) if "PUBLISH" in env else True
            reads = {name: value_of(env[name], event, ref) for name in TOKENS if name in env}
            if any(bool(value) != publish for value in reads.values()):
                wrong.append(f"{job_id} on {event} {ref} gate={gate} release={release} build={build}: "
                             f"PUBLISH={publish}, reads {reads}")
    check(f"{where}: a job that runs finds its token set exactly when it may publish"
          + (f" ({len(wrong)} runs, first: {wrong[0]})" if wrong else ""), not wrong)

# HL-1259 through the simulator: on the tree check's yes main runs no gate and still builds and
# deploys; on its no, or where it is skipped, every gate runs.
jidoka_wf = yaml.safe_load(forge_renders[next(k for k in forge_renders if k[0] == "jidoka")])
for says, event, ref, gates_run in (("true", "push", "refs/heads/main", False), ("", "push", "refs/heads/main", True),
                                    ("true", "pull_request", "refs/pull/7/head", True),
                                    ("true", "workflow_dispatch", "refs/heads/main", False),
                                    ("", "workflow_dispatch", "refs/heads/main", True),
                                    ("true", "workflow_dispatch", "refs/heads/feature", True)):
    TREE_SAYS = says
    results, _ = run(jidoka_wf, event, ref, outcome_of([], "success", ("success", ""), "success"))
    on_main = ref == "refs/heads/main"
    check(f"jidoka: on {event} {ref} with the tree check saying {says or 'no'}, the gates {'run' if gates_run else 'skip'}",
          all((results[g] == "success") is gates_run for g in ("lint", "test", "extras"))
          and results["tree"] == ("success" if on_main else "skipped") and results["quality"] == "success")
    if on_main:
        check(f"jidoka: on {event} with the tree check saying {says or 'no'}, main still builds and deploys",
              results["image"] == "success" and results["deploy"] == "success")
TREE_SAYS = ""

# HL-1424: a side image that asks for it is built by a pull request that changes its paths. A pull request's
# code runs in those jobs, so all each may hold is written out here, not read from the renderer.
SIDE_ENV = {"PUBLISH": "false", "IMAGE": "forgejo.lepaux.com/dlepaux/jidoka",
            "JIDOKA_LAB_CA_PEM": "${{ vars.JIDOKA_LAB_CA_PEM }}"}
SIDE_JOBS = ("sandbox-changed", "sandbox-pr-arm64", "sandbox-pr-x64")
SANDBOX_PATHS = ["sandbox/runner/", ".forgejo/build-image.sh", ".forgejo/workflows/ci.yml"]
check("only jidoka's sandbox builds on a pull request",
      {r: side_pull_request_jobs(e) for r, e in table.items() if side_pull_request_jobs(e)} == {"jidoka": set(SIDE_JOBS)})
for wf_name, jobs in (("jidoka", rendered["jidoka"]["jobs"]), ("jidoka on the forge", jidoka_wf["jobs"])):
    for job_id in SIDE_JOBS:
        text = yaml.safe_dump(jobs[job_id])
        check(f"{wf_name}/{job_id}: a pull request's job names no secret, registry user or login",
              not re.search(r"secrets|FORGE_REGISTRY|FORGE_PACKAGE|GHCR|DEPLOY_KEY|docker login", text, re.I))
        # The checkout's own token, which every gate has, and no other context's.
        check(f"{wf_name}/{job_id}: its expressions read nothing else",
              set(re.findall(r"\$\{\{ (.*?) \}\}", text)) <= {
                  "github.server_url", "github.repository", "github.token", "github.ref", "github.sha",
                  "vars.JIDOKA_LAB_CA_PEM", "steps.changed.outputs.build", "steps.archive.outputs.path"})
        check(f"{wf_name}/{job_id}: no env on the job, where every step would read it", "env" not in jobs[job_id])
    for arch, platform, extra in (("arm64", "linux/arm64", {"SANDBOX_ARCHIVE": "${{ steps.archive.outputs.path }}"}),
                                  ("x64", "linux/amd64", {})):
        leg = jobs[f"sandbox-pr-{arch}"]
        build = [s for s in leg["steps"] if s.get("run") == f"{rr.BUILD_IMAGE} sandbox"]
        check(f"{wf_name}: the {arch} build is told to publish nothing, and nothing more than this",
              len(build) == 1 and build[0]["env"] == {**SIDE_ENV, "PLATFORM": platform, **extra})
        check(f"{wf_name}: the {arch} build is on its own hardware, after the path check",
              leg["runs-on"] == ["self-hosted", arch, "ci-heavy"] and leg["needs"] == "sandbox-changed")
        check(f"{wf_name}: the {arch} build hands no digest on", "outputs" not in leg)
        check(f"{wf_name}: the {arch} build checks the pull request's head out", len(checkouts(leg)) == 1
              and leg["steps"][0]["env"]["SHA"] == "${{ github.sha }}")
    check(f"{wf_name}: the x64 leg keeps nothing", len(jobs["sandbox-pr-x64"]["steps"]) == 2)
    kept = jobs["sandbox-pr-arm64"]["steps"]
    check(f"{wf_name}: the arm64 leg keeps its image, then removes the archive whatever happened",
          [s["name"] for s in kept[1:]] == ["Name the archive", "Build the sandbox images for linux/arm64 and publish nothing",
                                            "Keep the image for a day", "Remove the archive"]
          and [s.get("if") for s in kept] == [None] * 4 + ["always()"]
          and kept[3]["env"] == {"ARTIFACT": "sandbox-arm64", "ARCHIVE": "${{ steps.archive.outputs.path }}"})
    check(f"{wf_name}: no job past the gates waits on a pull request's builds",
          all(not set(SIDE_JOBS) & set(needs_of(job)) for j, job in jobs.items()
              if j not in ("quality", "sandbox-pr-arm64", "sandbox-pr-x64")))

# Main's jobs are the ones it has without the setting: only quality differs, by what it waits on.
without = copy.deepcopy(table["jidoka"])
del without["side_images"]["sandbox"]["pull_request"]
without = yaml.safe_load(rr.render_repo("jidoka", without, DEPLOY))["jobs"]
check("jidoka: the setting adds three jobs and leaves every other as it was, but quality",
      {j: job for j, job in rendered["jidoka"]["jobs"].items() if j not in (*SIDE_JOBS, "quality")}
      == {j: job for j, job in without.items() if j != "quality"} and "SIDE_IMAGES" not in yaml.safe_dump(without))

# Quality's verdict on a pull request, by what the path check and the two builds ended as.
greens = {"lint": "success", "test": "success", "extras": "success"}
RESULTS = ("success", "failure", "cancelled", "skipped")
for changed, build, arm64, x64 in itertools.product(RESULTS, ("true", "false", "", "False"), RESULTS, RESULTS):
    ran = tested_gather_exit(gather, greens, "", ("pull_request", dict(zip(SIDE_JOBS, (changed, arm64, x64))), build))
    want = ((arm64, x64) == ("success", "success")
            or (changed, build, arm64, x64) == ("success", "false", "skipped", "skipped"))
    if (ran.returncode == 0) is not want or (not want and "neither built nor left unchanged" not in ran.stdout):
        check(f"jidoka: quality with the path check {changed} saying {build!r}, arm64 {arm64}, x64 {x64} is {'green' if want else 'red'}", False)
        break
else:
    check("jidoka: quality is green on a pull request only when both arches were built, or a sure no skipped both", True)
check("jidoka: an unchanged sandbox does not hide a red gate",
      tested_gather_exit(gather, {**greens, "test": "failure"}, "", UNCHANGED).returncode != 0)
for event, want in (("push", True), ("workflow_dispatch", True), ("schedule", False), ("", False)):
    check(f"jidoka: quality on {event or 'no event'} {'passes' if want else 'fails'} with no pull request build",
          (tested_gather_exit(gather, greens, "", (event, *ON_PUSH[1:])).returncode == 0) is want)

# The same through the forge's own rules: which jobs run, and what main does past a pull request's skip.
for says, broken, event, ref, built in (
    ("true", None, "pull_request", "refs/pull/7/head", "success"),
    ("false", None, "pull_request", "refs/pull/7/head", "skipped"),
    ("false", "sandbox-changed", "pull_request", "refs/pull/7/head", "success"),  # a check that died builds
    ("", None, "pull_request", "refs/pull/7/head", "success"),
    ("false", None, "push", "refs/heads/main", "skipped"),
    ("false", None, "workflow_dispatch", "refs/heads/main", "skipped"),
    ("false", None, "workflow_dispatch", "refs/heads/feature", "skipped"),
):
    for TREE_SAYS in ("", "true"):
        CHANGED_SAYS = says
        def outcome(job_id):
            return ("failure" if job_id == broken else "success"), ""
        results, _ = run(jidoka_wf, event, ref, outcome)
        where = f"jidoka: on {event} {ref}, the path check {'failing' if broken else 'saying ' + repr(says)}, the tree check {TREE_SAYS!r}"
        check(f"{where}: a pull request's builds end {built}", results["sandbox-pr-arm64"] == results["sandbox-pr-x64"] == built)
        main = "success" if ref == "refs/heads/main" else "skipped"
        check(f"{where}: main's own legs and merge end {main}",
              results["sandbox-arm64"] == results["sandbox-x64"] == results["sandbox"] == main)
TREE_SAYS, CHANGED_SAYS = "", "true"

# HL-1295: the release test runs the sandbox image of its commit, so it starts after that job, whatever it ended
# as: jidoka-web takes a skipped deploy beside a green image for main having moved on. A red image, or one its
# branch overtook, still skips it, and so does everything that is no publishing run of main.
for event, ref, image, moved, sandbox, want in (
    ("push", "refs/heads/main", "success", "true", "success", "success"),
    ("workflow_dispatch", "refs/heads/main", "success", "true", "failure", "success"),
    ("push", "refs/heads/main", "success", "false", "success", "skipped"),
    ("push", "refs/heads/main", "failure", "", "success", "skipped"),
    ("push", "refs/heads/main", "failure", "", "failure", "skipped"),
    ("workflow_dispatch", "refs/heads/feature", "success", "true", "success", "skipped"),
    ("pull_request", "refs/pull/7/head", "success", "true", "success", "skipped"),
):
    def outcome(job_id):
        return {"image": (image, "", moved), "sandbox": (sandbox, "")}.get(job_id, ("success", ""))
    results, _ = run(jidoka_wf, event, ref, outcome)
    check(f"jidoka: on {event} {ref}, image {image} moved {moved!r}, sandbox {sandbox}: the release test ends {want}",
          results["deploy"] == want)
for broken, sandbox, want in (("quality", "skipped", "skipped"), ("sandbox-x64", "skipped", "success")):
    results, _ = run(jidoka_wf, "push", "refs/heads/main", lambda j: ("failure" if j == broken else "success", ""))
    check(f"jidoka: with {broken} red, the sandbox ends {sandbox} and the release test {want}",
          (results["sandbox"], results["deploy"]) == (sandbox, want))

# The path check itself, run against real repos. Forge-like: a filter is served, and the workspace starts empty.
changed_step = rendered["jidoka"]["jobs"]["sandbox-changed"]["steps"][0]
check("jidoka: the path check is told the paths", changed_step["env"]["PATHS"].split() == SANDBOX_PATHS)
with tempfile.TemporaryDirectory() as side_dir:
    src = f"{side_dir}/src"
    for d in ("sandbox/runner", "sandbox/runner-notes", ".forgejo/workflows"):
        os.makedirs(f"{src}/{d}")
    git_in(src, "init", "-q", "-b", "main")
    git_in(src, "config", "uploadpack.allowFilter", "true")
    git_in(src, "config", "uploadpack.allowAnySHA1InWant", "true")
    for name in ("sandbox/runner/Dockerfile", ".forgejo/build-image.sh", ".forgejo/workflows/ci.yml", "a"):
        root_sha = commit_file(src, name, "1")

    def on(branch, base, *files):
        git_in(src, "checkout", "-q", "-B", branch, base)
        for name, text in files:
            commit_file(src, name, text)
        return git_in(src, "rev-parse", "HEAD")

    def says(sha, seed=False, url=None, paths=None):
        work = tempfile.mkdtemp(dir=side_dir)
        if seed:
            open(f"{work}/left-over", "w").close()
        out = f"{work}.out"
        open(out, "w").close()
        done = subprocess.run(["bash", "-e", "-c", changed_step["run"]], cwd=work, capture_output=True, text=True, env={
            "PATH": os.environ["PATH"], "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_COUNT": "0", "NAME": "sandbox",
            "REPO_URL": url or f"file://{src}", "SHA": sha, "PATHS": paths or changed_step["env"]["PATHS"], "GITHUB_OUTPUT": out})
        return done.returncode, open(out).read()

    BUILD, SKIP = (0, "build=true\n"), (0, "build=false\n")
    other = on("other", root_sha, ("a", "2"), ("b", "2"))
    check("paths: commits that leave them alone skip", says(other) == SKIP)
    check("paths: a name that only starts like one skips", says(on("near", root_sha, ("sandbox/runner-notes/x", "1"))) == SKIP)
    for path in ("sandbox/runner/Dockerfile", ".forgejo/build-image.sh", ".forgejo/workflows/ci.yml", "sandbox/runner/new"):
        check(f"paths: {path} changed builds", says(on("one", root_sha, (path, "2"))) == BUILD)
    first = on("several", root_sha, ("sandbox/runner/Dockerfile", "2"), ("a", "3"), ("b", "3"))
    check("paths: a change in the first of several commits builds", says(first) == BUILD)
    git_in(src, "checkout", "-q", "-B", "moved-file", root_sha)
    git_in(src, "mv", "sandbox/runner/Dockerfile", "sandbox/runner/Containerfile")
    git_in(src, "commit", "-q", "-m", "mv")
    check("paths: a file renamed under one builds", says(git_in(src, "rev-parse", "HEAD")) == BUILD)
    git_in(src, "checkout", "-q", "-B", "gone", root_sha)
    git_in(src, "rm", "-q", "-r", "sandbox/runner")
    git_in(src, "commit", "-q", "-m", "rm")
    check("paths: a path the head no longer holds builds", says(git_in(src, "rev-parse", "HEAD")) == BUILD)
    check("paths: a path no commit ever held builds, so a typo never skips", says(other, paths="sandbox/runer/") == BUILD)
    # Main moves on, and changes the sandbox itself.
    git_in(src, "checkout", "-q", "main")
    moved_main = commit_file(src, "sandbox/runner/Dockerfile", "3")
    check("paths: main's own change since is not the pull request's", says(other) == SKIP)
    check("paths: rebased past it, a pull request that leaves them alone skips", says(on("re", "main", ("a", "2"))) == SKIP)
    check("paths: rebased past it, one that changes them builds",
          says(on("re2", "main", (".forgejo/build-image.sh", "9"), ("a", "9"))) == BUILD)
    git_in(src, "checkout", "-q", "-B", "merged", other)
    git_in(src, "merge", "-q", "--no-ff", "-m", "m", "main")
    check("paths: with main merged in, one that leaves them alone skips", says(git_in(src, "rev-parse", "HEAD")) == SKIP)
    check("paths: a head already in main builds", says(moved_main) == BUILD)
    git_in(src, "checkout", "-q", "--orphan", "alone")
    git_in(src, "commit", "-q", "-m", "alone")
    check("paths: a head that shares nothing with main builds", says(git_in(src, "rev-parse", "HEAD")) == BUILD)
    check("paths: a commit the forge does not hold builds", says("0" * 39 + "1") == BUILD)
    check("paths: a fetch that fails builds", says(other, url=f"file://{side_dir}/nowhere") == BUILD)
    check("paths: a workspace that is not empty builds", says(other, seed=True) == BUILD)

# The artifact's upload, against a forge that answers as Forgejo 17.0.4 does behind its nginx: a body over
# 1 MiB is refused, blocks are joined by the list alone, and a run's token names its run and job.
import base64, hashlib, io, time, zipfile
keep_step = rendered["jidoka"]["jobs"]["sandbox-pr-arm64"]["steps"][3]


class FakeArtifacts(http.server.BaseHTTPRequestHandler):
    seen, blocks, body, puts = [], {}, b"", []
    lose, busy, lost_answer, drop = 0, 0, False, False

    def answer(self, code, body):
        self.send_response(code)
        self.end_headers()
        self.wfile.write(_tjson.dumps(body).encode())

    def do_POST(self):
        cls, method = FakeArtifacts, self.path.rsplit("/", 1)[1]
        asked = _tjson.loads(self.rfile.read(int(self.headers["Content-Length"])))
        cls.seen.append((method, asked))
        if self.headers.get("Authorization") != f"Bearer {RUNTIME_TOKEN}" or asked["workflow_run_backend_id"] != "41":
            return self.answer(401, {})
        if method == "CreateArtifact":
            return self.answer(200, {"ok": True, "signedUploadUrl": f"http://127.0.0.1:{self.server.server_address[1]}/up?sig=s3cret"})
        if method == "FinalizeArtifact" and cls.lost_answer:
            return self.answer(500, {})  # as a second finalize is, once the first took the block list
        if method == "FinalizeArtifact":
            return self.answer(200, {"ok": True, "artifactId": "9"})
        return self.answer(200, {"artifacts": [{"name": asked["name_filter"], "size": str(len(cls.body) - cls.lose)}]})

    def do_PUT(self):
        cls, query = FakeArtifacts, dict(urllib.parse.parse_qsl(self.path.partition("?")[2]))
        data = self.rfile.read(int(self.headers["Content-Length"]))
        if cls.drop:
            return self.connection.close()
        if cls.busy:
            cls.busy -= 1
            return self.answer(429, {})
        cls.puts.append(time.monotonic())
        if len(data) > 1024 * 1024:
            return self.answer(413, {})
        if query.get("comp") == "block":
            cls.blocks[query["blockid"]] = data
        else:
            cls.body = b"".join(cls.blocks[n] for n in re.findall(r"<Latest>([^<]*)</Latest>", data.decode()))
        self.answer(201, "ok")

    def log_message(self, *a):
        pass


scope = base64.urlsafe_b64encode(b'{"scp": "Actions.Results:41:77", "TaskID": 5}').decode().rstrip("=")
RUNTIME_TOKEN = f"e30.{scope}.sig"
with tempfile.TemporaryDirectory() as up_dir:
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeArtifacts)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    image = os.urandom(2_500_000)  # three blocks of what a zip cannot shrink
    with open(f"{up_dir}/sandbox-arm64.tar", "wb") as f:
        f.write(image)

    # Its two waits, for a busy forge and for a lost one, are cut out of the script, not waited for.
    waits = ("PAUSE = 5\n", "time.sleep(10)")
    check("artifact: the upload waits where these cases cut the wait", all(keep_step["run"].count(w) == 1 for w in waits))
    hurried = keep_step["run"].replace(waits[0], "PAUSE = 0\n").replace(waits[1], "time.sleep(0)")

    def keep(path=f"{up_dir}/sandbox-arm64.tar", token=RUNTIME_TOKEN, **forge):
        for key, value in {"seen": [], "blocks": {}, "body": b"", "puts": [], "lose": 0, "busy": 0,
                           "lost_answer": False, "drop": False, **forge}.items():
            setattr(FakeArtifacts, key, value)
        return subprocess.run(["bash", "-e", "-c", hurried], capture_output=True, text=True, env={
            "PATH": os.environ["PATH"], "ARTIFACT": "sandbox-arm64", "ARCHIVE": path, "ACTIONS_RUNTIME_TOKEN": token,
            "ACTIONS_RESULTS_URL": f"http://127.0.0.1:{server.server_address[1]}/"})

    done = keep()
    check(f"artifact: an image past the proxy's 1 MiB is kept ({done.stdout[-200:]}{done.stderr[-300:]})", done.returncode == 0)
    if done.returncode == 0:
        with zipfile.ZipFile(io.BytesIO(FakeArtifacts.body)) as kept_zip:
            check("artifact: it unzips to the image, byte for byte",
                  kept_zip.namelist() == ["sandbox-arm64.tar"] and kept_zip.read("sandbox-arm64.tar") == image)
        asked = dict(FakeArtifacts.seen)
        check("artifact: it names the run and the job of its token",
              all((a["workflow_run_backend_id"], a["workflow_job_run_backend_id"]) == ("41", "77") for a in asked.values()))
        check("artifact: the forge is given its size and hash", asked["FinalizeArtifact"]["size"] == str(len(FakeArtifacts.body))
              and asked["FinalizeArtifact"]["hash"] == "sha256:" + hashlib.sha256(FakeArtifacts.body).hexdigest())
        # Forgejo keeps int(hours / 24) days.
        import datetime
        left = datetime.datetime.fromisoformat(asked["CreateArtifact"]["expires_at"].replace("Z", "+00:00")) \
            - datetime.datetime.now(datetime.timezone.utc)
        check("artifact: it is kept one day", int(left.total_seconds() / 3600 / 24) == 1)
        # Four requests, three gaps: unpaced they take a few milliseconds.
        puts = FakeArtifacts.puts
        check("artifact: its blocks are paced under the proxy's rate", len(puts) == 4 and puts[-1] - puts[0] > 0.3)
    first_ids = set(FakeArtifacts.blocks)
    done = keep(busy=3)
    check("artifact: a busy proxy is waited out", done.returncode == 0 and len(FakeArtifacts.body) > len(image))
    check("artifact: a second upload takes block names of its own", first_ids and not first_ids & set(FakeArtifacts.blocks))
    check("artifact: a merge whose answer was lost is kept, as its size says", keep(lost_answer=True).returncode == 0)
    for name, args, word in (
        ("a merge that lost a byte", {"lose": 1}, "bytes, not"),
        ("a build that wrote no archive", {"path": f"{up_dir}/nothing"}, "wrote no archive"),
        ("a step with no token", {"token": ""}, "no artifact token"),
        ("a proxy that stays busy", {"busy": 99}, "(HTTP 429)"),
        ("a forge that hangs up", {"drop": True}, "/up?... is unreachable"),
        ("a token the forge refuses", {"token": RUNTIME_TOKEN + "x"}, "refused CreateArtifact (HTTP 401)"),
    ):
        done = keep(**args)
        check(f"artifact: {name} is red, and says so", done.returncode == 1 and word in done.stdout and "s3cret" not in done.stdout + done.stderr)
    server.shutdown()

    # The archive goes with its directory, and a job that never named one still ends clean.
    name_step, remove_step = (rendered["jidoka"]["jobs"]["sandbox-pr-arm64"]["steps"][i] for i in (1, 4))
    check("archive: what is removed is what was named", remove_step["env"] == {"ARCHIVE": "${{ steps.archive.outputs.path }}"}
          and name_step["id"] == "archive")
    out = f"{up_dir}/named"
    subprocess.run(["bash", "-e", "-c", name_step["run"]], check=True,
                   env={"PATH": os.environ["PATH"], "TMPDIR": up_dir, "GITHUB_OUTPUT": out})
    named = open(out).read().removeprefix("path=").strip()
    with open(named, "w") as f:
        f.write("x")
    removes = lambda path: subprocess.run(["bash", "-e", "-c", remove_step["run"]], cwd=up_dir,
                                          env={"PATH": os.environ["PATH"], "ARCHIVE": path}).returncode
    check("archive: its directory is removed, and nothing beside it", removes(named) == 0
          and not os.path.exists(os.path.dirname(named)) and os.path.exists(f"{up_dir}/sandbox-arm64.tar"))
    check("archive: with none named, nothing is removed", removes("") == 0 and os.path.exists(f"{up_dir}/sandbox-arm64.tar"))

for name, change, word in (
    ("no paths", {"paths": None}, "plain paths"),
    ("an empty list of paths", {"paths": []}, "plain paths"),
    ("a path twice", {"paths": ["a", "a"]}, "plain paths"),
    ("a path out of the repo", {"paths": ["../a"]}, "plain paths"),
    ("an absolute path", {"paths": ["/a"]}, "plain paths"),
    ("a glob", {"paths": ["sandbox/*"]}, "plain paths"),
    ("a path with a space", {"paths": ["a b"]}, "plain paths"),
    ("a key the render does not carry", {"branches": ["main"]}, "does not carry"),
    ("an archive of no arch", {"archive": {"env": "SANDBOX_ARCHIVE"}}, "missing"),
    ("an archive of an unknown arch", {"archive": {"arch": "riscv", "env": "SANDBOX_ARCHIVE"}}, "arch must be"),
    ("an archive that would set PUBLISH", {"archive": {"arch": "arm64", "env": "PUBLISH"}}, "ending in _ARCHIVE"),
):
    entry = copy.deepcopy(table["jidoka"])
    entry["side_images"]["sandbox"]["pull_request"].update(change)
    refuses(f"a side image's pull_request with {name}", "jidoka", entry, word)
entry = copy.deepcopy(table["jidoka"])
del entry["side_images"]["sandbox"]["arches"]
refuses("a side image's pull_request with no arches", "jidoka", entry, "needs arches")
entry = copy.deepcopy(table["jidoka"])
entry["side_images"]["sandbox"]["pull_request"] = True
refuses("a side image's pull_request that is no mapping", "jidoka", entry, "mapping")
entry = copy.deepcopy(table["jidoka"])
del entry["gates"]["quality"]
refuses("a side image's pull_request with no gathering gate", "jidoka", entry, "one gathering gate")
entry = copy.deepcopy(table["jidoka"])
entry["gates"]["sandbox-changed"] = copy.deepcopy(entry["gates"]["lint"])
refuses("a side image's pull_request job named like a gate", "jidoka", entry, "another job has")

# The forge's leg and merge against a stub docker that logs each call, takes a login only with the
# token on stdin and into the script's own config, and answers `manifest inspect` as the registry
# would: a leg's one manifest, or a list of the legs unless told to serve another. It knows no plain
# `build` or `push`, so a leg that pushed a tag would fail here.
for name, script in (("forge leg", rr.FORGE_BUILD_LEG), ("forge merge", rr.FORGE_MERGE_LEGS)):
    check(f"the {name} script parses", subprocess.run(["bash", "-n"], input=script, text=True).returncode == 0)
FORGE_STUB = textwrap.dedent("""\
    #!/bin/bash
    printf '%s\\n' "$*" >> "$STUB_LOG"
    list() {
      printf '{"schemaVersion": 2, "manifests": [{"digest": "%s", "platform": {"architecture": "arm64", "os": "linux", "variant": "v8"}}, {"digest": "%s", "platform": {"architecture": "%s", "os": "linux"}}]}\\n' "$1" "$2" "${STUB_X64_ARCH:-amd64}"
    }
    case "$1" in
      login)
        for a in "$@"; do case "$a" in -p|--password|--password=*) exit 9 ;; esac; done
        [ "$(cat)" = "$STUB_TOKEN" ] || { echo "login without the token on stdin" >&2; exit 9; }
        [ -d "$DOCKER_CONFIG" ] && echo "config $DOCKER_CONFIG" >> "$STUB_LOG" ;;
      buildx)
        case "$2" in
          create|rm) ;;
          build)
            prev=""
            for a in "$@"; do
              [ "$prev" != "--metadata-file" ] || printf '{"containerimage.digest": "%s"}\\n' "$STUB_DIGEST" > "$a"
              prev="$a"
            done ;;
          *) exit 9 ;;
        esac ;;
      manifest)
        case "$2" in
          create) ;;
          push) [ "$4" != "${STUB_FAIL_PUSH:-}" ] || exit 1; touch "$STUB_LOG.pushed" ;;
          inspect)
            if [ "$3" = "--verbose" ]; then
              [ -z "${STUB_LIST:-}" ] || { printf '[{"Descriptor": {"digest": "%s"}}]\\n' "$STUB_DIGEST"; exit 0; }
              printf '{"Ref": "%s", "Descriptor": {"mediaType": "application/vnd.docker.distribution.manifest.v2+json", "digest": "%s", "size": 952, "platform": {"architecture": "%s", "os": "linux"}}}\\n' "$4" "$STUB_DIGEST" "$STUB_ARCH"
            elif [ -e "$STUB_LOG.pushed" ] && [ -n "${STUB_SERVES:-}" ]; then
              list "$DIGEST_ARM64" "$STUB_SERVES"
            else
              list "$DIGEST_ARM64" "$DIGEST_X64"
            fi ;;
          *) exit 9 ;;
        esac ;;
      *) echo "unexpected docker $*" >&2; exit 9 ;;
    esac
    """)
with tempfile.TemporaryDirectory() as tmp:
    os.makedirs(f"{tmp}/bin")
    with open(f"{tmp}/bin/docker", "w") as f:
        f.write(FORGE_STUB)
    os.chmod(f"{tmp}/bin/docker", 0o755)
    subprocess.run(["git", "init", "-q", "-b", "main", f"{tmp}/src"], check=True)
    subprocess.run(["git", "-C", f"{tmp}/src", "-c", "user.name=t", "-c", "user.email=t@t",
                    "commit", "-q", "--allow-empty", "-m", "c"], check=True)
    head = subprocess.run(["git", "-C", f"{tmp}/src", "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
    IMG, ARM, X64 = "forgejo.lepaux.com/dlepaux/x", "sha256:" + "a" * 64, "sha256:" + "b" * 64
    seen_calls, configs = [], []

    def forge_script(script, **env):
        """The script's status, its docker calls, and what it wrote to GITHUB_OUTPUT."""
        log, out = f"{tmp}/log", f"{tmp}/out"
        for path in (log, f"{log}.pushed", out):
            if os.path.exists(path):
                os.remove(path)
        open(out, "w").close()
        done = subprocess.run(["bash", "-c", script], cwd=f"{tmp}/src", capture_output=True, text=True, env={
            "PATH": f"{tmp}/bin:{os.environ['PATH']}", "HOME": tmp, "STUB_LOG": log, "STUB_TOKEN": "the-token",
            "FORGE_REGISTRY_TOKEN": "the-token", "FORGE_REGISTRY_USER": "dlepaux", "IMAGE": IMG,
            "GITHUB_OUTPUT": out, "GITHUB_SHA": head, "GITHUB_RUN_ID": "7", "GITHUB_JOB": "docker-arm64", **env})
        calls = open(log).read().splitlines() if os.path.exists(log) else []
        seen_calls.extend(calls)
        configs.extend(c.split(" ", 1)[1] for c in calls if c.startswith("config "))
        said = done.stdout + done.stderr
        return done.returncode, [c for c in calls if not c.startswith("config ")], open(out).read(), said

    leg = {"PLATFORM": "linux/arm64", "STUB_ARCH": "arm64", "STUB_DIGEST": ARM}
    builder = "forge-7-docker-arm64"
    rc, calls, output, _ = forge_script(rr.FORGE_BUILD_LEG, VERSION="1.2.3", **leg)
    build = next((c for c in calls if c.startswith("buildx build ")), "")
    check("the forge leg passes", rc == 0)
    check("the forge leg hands on the digest it pushed", output == f"digest={ARM}\n")
    check("the forge leg logs in, builds in a builder of its own, reads its digest back and removes the builder",
          [" ".join(c.split(" ")[:2]) for c in calls]
          == ["login forgejo.lepaux.com", "buildx create", "buildx build", "manifest inspect", "buildx rm"]
          and calls[1].startswith(f"buildx create --name {builder} --driver docker-container --driver-opt network=host ")
          and calls[3] == f"manifest inspect --verbose {IMG}@{ARM}" and calls[4] == f"buildx rm --force {builder}")
    # By digest and under no tag: a tag a later run of the commit re-pushed would delete the child
    # every live list built from it names (render_repo.py, FORGE_BUILD_LEG).
    check("the forge leg pushes one plain image of a patched base for its platform, by digest",
          build.startswith(f"buildx build --builder {builder} --pull --platform linux/arm64 --provenance=false --sbom=false ")
          and build.endswith(f" --output type=image,name={IMG},push-by-digest=true,name-canonical=true,push=true,"
                             "oci-mediatypes=false ."))
    check("no forge leg call names a tag of the image", calls and not any(f"{IMG}:" in c for c in calls))
    check("a released leg labels its version", "--label org.opencontainers.image.version=1.2.3 " in build)
    rc, calls, output, _ = forge_script(rr.FORGE_BUILD_LEG, PLATFORM="linux/amd64", STUB_ARCH="amd64", STUB_DIGEST=X64)
    build = next((c for c in calls if c.startswith("buildx build ")), "")
    check("a rebuild's leg builds its commit, claims no version and names no tag", rc == 0 and output == f"digest={X64}\n"
          and f"--build-arg VERSION=sha-{head[:7]} " in build and "org.opencontainers.image.version" not in build
          and f"manifest inspect --verbose {IMG}@{X64}" in calls and not any(f"{IMG}:" in c for c in calls))
    # Each refusal names its own guard, so a guard deleted is not covered by another failing later.
    for case, env, reason in (
        ("a manifest list", {**leg, "STUB_LIST": "1"}, "the leg pushed a manifest list"),
        ("another platform's manifest", {**leg, "STUB_ARCH": "amd64"}, "not linux/arm64"),
        ("no digest", {**leg, "STUB_DIGEST": ""}, "::error::no image digest: \n"),
        ("a malformed digest", {**leg, "STUB_DIGEST": "sha256:zz"}, "::error::no image digest: sha256:zz"),
    ):
        rc, calls, output, said = forge_script(rr.FORGE_BUILD_LEG, VERSION="1.2.3", **env)
        check(f"a forge leg whose push reads back as {case} fails on that, handing on nothing, its builder removed",
              rc != 0 and output == "" and reason in said and calls[-1:] == [f"buildx rm --force {builder}"])
    rc, calls, output, said = forge_script(rr.FORGE_BUILD_LEG, VERSION="1.2.3", **leg, FORGE_REGISTRY_TOKEN="")
    check("a forge leg with no token stops before any docker call",
          rc != 0 and calls == [] and "FORGE_REGISTRY_TOKEN is empty" in said)

    merge = {"DIGEST_ARM64": ARM, "DIGEST_X64": X64}

    def pushed(calls):
        return [c.split(" ")[3] for c in calls if c.startswith("manifest push --purge ")]

    rc, calls, output, _ = forge_script(rr.FORGE_MERGE_LEGS, VERSION="1.2.3", **merge)
    tags = [f"{IMG}:sha-{head[:7]}", f"{IMG}:1.2.3", f"{IMG}:1.2"]
    creates = [i for i, c in enumerate(calls) if c.startswith("manifest create ")]
    pushes = [i for i, c in enumerate(calls) if c.startswith("manifest push ")]
    check("the forge merge passes, logged in first", rc == 0 and bool(calls) and calls[0].startswith("login "))
    check("each tag's list is the two legs by digest",
          [calls[i] for i in creates] == [f"manifest create {t} {IMG}@{ARM} {IMG}@{X64}" for t in tags])
    check("every list is checked before any tag moves", creates and pushes and max(creates) < min(pushes))
    check("the tags move in order, never :latest", pushed(calls) == tags)
    check("each list is read back after it is made and after it is pushed",
          all(calls[i + 1] == f"manifest inspect {calls[i].split(' ')[-1 if i in pushes else 2]}" for i in creates + pushes))
    check("the merge names its commit's tag for the move of :latest", output == f"latest={tags[0]}\n")
    rc, calls, output, _ = forge_script(rr.FORGE_MERGE_LEGS, **merge)
    check("a rebuild's merge moves its commit's tag only, and names it for :latest",
          rc == 0 and pushed(calls) == [tags[0]] and output == f"latest={tags[0]}\n")
    # `create` fetches each leg by its digest, so before a push only the platforms can be wrong: here
    # the x64 leg's digest names an arm64 image.
    rc, calls, _, said = forge_script(rr.FORGE_MERGE_LEGS, VERSION="1.2.3", **merge, STUB_X64_ARCH="arm64")
    check("a list whose legs are not one arm64 and one amd64 moves no tag",
          rc != 0 and pushed(calls) == [] and "not the legs" in said)
    rc, calls, _, said = forge_script(rr.FORGE_MERGE_LEGS, VERSION="1.2.3", **merge, STUB_SERVES="sha256:" + "c" * 64)
    check("a push the registry serves otherwise stops the merge there",
          rc != 0 and pushed(calls) == tags[:1] and "not the legs" in said)
    rc, calls, output, _ = forge_script(rr.FORGE_MERGE_LEGS, VERSION="1.2.3", **merge, STUB_FAIL_PUSH=tags[2])
    check("a failed push names nothing for :latest", rc != 0 and pushed(calls) == tags[:3] and output == "")
    rc, calls, _, said = forge_script(rr.FORGE_MERGE_LEGS, VERSION="1.2.3", DIGEST_ARM64="", DIGEST_X64=X64)
    check("a leg that left no digest stops the forge merge before any docker call",
          rc == 1 and calls == [] and "a leg left no digest" in said)
    check("no docker call ever carries the token", seen_calls and not any("the-token" in c for c in seen_calls))
    check("each script logged in to a config of its own, gone once it exits",
          configs and all(not c.startswith(f"{tmp}/.docker") and not os.path.exists(c) for c in configs))

for repo in (single, image_family, images_family):
    refuses(f"an unknown registry ({table[repo]['family']})", repo, {**ghcr_twin(repo), "registry": "quay"},
            "registry must be one of")
refuses("a registry on a package", package, {**table[package], "registry": "forge"}, "does not carry")
for registry in rr.REGISTRIES:
    for key in ("FORGE_REGISTRY_TOKEN", "GHCR_WRITE_TOKEN", "IMAGE"):
        refuses(f"a {registry} image_env setting {key}", single,
                {**ghcr_twin(single), "registry": registry, "image_env": {key: "${{ secrets.FORGE_REGISTRY_TOKEN }}"}},
                "image_env may not set")
# The forge build script's contract, on scripts written the ways a port could go wrong.
GOOD_SCRIPT = (
    '#!/usr/bin/env bash\nset -euo pipefail\n'
    ': "${FORGE_REGISTRY_TOKEN:?FORGE_REGISTRY_TOKEN is empty}"\n'
    'DOCKER_CONFIG=$(mktemp -d)\nexport DOCKER_CONFIG\n'
    + FORGE_STDIN_LOGIN + '\n'
    'docker buildx build --push -t "$IMAGE:sha-${GIT_SHA:0:7}" .\n'
)
check("a forge build script that keeps the contract passes", rr.forge_script_faults(GOOD_SCRIPT) == [])
for name, script, word in [
    ("still on GHCR", GOOD_SCRIPT.replace('"$IMAGE', 'ghcr.io/dlepaux/x'), "names GHCR"),
    ("a hardcoded image", GOOD_SCRIPT.replace('"$IMAGE', '"forgejo.lepaux.com/dlepaux/x'), "does not push to $IMAGE"),
    ("$IMAGE only in its guard", GOOD_SCRIPT.replace('"$IMAGE:sha-${GIT_SHA:0:7}"', '"forgejo.lepaux.com/dlepaux/x"')
     + ': "${IMAGE:?unset}"\n', "does not push to $IMAGE"),
    ("$IMAGE only in a comment", GOOD_SCRIPT.replace('"$IMAGE:sha-${GIT_SHA:0:7}"', '"forgejo.lepaux.com/dlepaux/x"')
     + '# pushes to "$IMAGE"\n', "does not push to $IMAGE"),
    ("no push at all", GOOD_SCRIPT.replace("docker buildx build --push", "docker buildx build"), "does not push"),
    ("a push only in a comment", GOOD_SCRIPT.replace("docker buildx build --push", "docker buildx build")
     + '# then docker push "$IMAGE"\n', "does not push"),
    ("no stdin login", GOOD_SCRIPT.replace(FORGE_STDIN_LOGIN, 'docker login forgejo.lepaux.com -u u -p "$FORGE_REGISTRY_TOKEN"'), "on stdin"),
    ("the token lent to trivy", GOOD_SCRIPT + 'docker run -e TRIVY_PASSWORD="$FORGE_REGISTRY_TOKEN" aquasec/trivy image "$IMAGE"\n', "hands the token on"),
    ("the token passed into a container", GOOD_SCRIPT + 'docker run -e FORGE_REGISTRY_TOKEN alpine true\n', "hands the token on"),
    ("the token copied first", GOOD_SCRIPT + 'tok=$FORGE_REGISTRY_TOKEN\n', "hands the token on"),
    ("the token echoed", GOOD_SCRIPT + 'echo "$FORGE_REGISTRY_TOKEN"\n', "hands the token on"),
]:
    faults = rr.forge_script_faults(script)
    check(f"a forge build script with {name} is refused", any(word in f for f in faults))
# Each shape a port pushes by (HL-881): the old build-then-`docker push`, and MK-1472's untagged
# push-by-digest leg, whose push is its --output's push=true and whose digest is read from --metadata-file.
SCRIPT_HEAD = GOOD_SCRIPT[:GOOD_SCRIPT.index("docker buildx build")]
DOCKER_PUSH_SCRIPT = SCRIPT_HEAD + 'docker build -t "$IMAGE:sha-${GIT_SHA:0:7}" .\ndocker push "$IMAGE:sha-${GIT_SHA:0:7}"\n'
BY_DIGEST_SCRIPT = SCRIPT_HEAD + (
    'docker buildx build --builder "$builder" --platform "$PLATFORM" \\\n'
    '  --provenance=false --metadata-file "$DOCKER_CONFIG/meta.json" \\\n'
    '  --output "type=image,name=$IMAGE,push-by-digest=true,name-canonical=true,push=true" .\n'
    """digest=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["containerimage.digest"])' "$DOCKER_CONFIG/meta.json")\n"""
)
for name, script in [("the old docker push", DOCKER_PUSH_SCRIPT), ("a buildx push by digest", BY_DIGEST_SCRIPT),
                     ("a buildx push to type=registry", SCRIPT_HEAD + 'docker buildx build --output type=registry,name="$IMAGE" .\n'),
                     ("the forge leg's own push", SCRIPT_HEAD + rr.FORGE_BUILD_LEG),
                     # bash still runs a last command left on a continuation
                     ("a last push left on a continuation", SCRIPT_HEAD + 'docker push "$IMAGE" \\'),
                     ("docker image push", SCRIPT_HEAD + 'docker build -t "$IMAGE" .\ndocker image push "$IMAGE"\n'),
                     ("a buildx bake push", SCRIPT_HEAD + 'IMAGE="$IMAGE" docker buildx bake --push\n'),
                     # a `#` inside quotes or a parameter expansion is no comment
                     ("a # that is no comment", SCRIPT_HEAD + 'n=${#IMAGE}; docker buildx build -t "$IMAGE" --label "a #b" --push .\n'),
                     ("a container run before the login, as curatarr's check is",
                      SCRIPT_HEAD.replace("DOCKER_CONFIG=", 'docker run --rm --entrypoint node "$IMAGE:x" /check.cjs\nDOCKER_CONFIG=')
                      + 'docker push "$IMAGE"\n')]:
    check(f"a forge build script with {name} passes", rr.forge_script_faults(script) == [])
for name, script, word in [
    ("a buildx build by digest without push=true", BY_DIGEST_SCRIPT.replace(",push=true", ""), "does not push"),
    ("push=true only on a comment line", BY_DIGEST_SCRIPT.replace(",push=true", "")
     + '# docker buildx build --output "type=image,name=$IMAGE,push=true" .\n', "does not push"),
    ("push=true on a build that is not buildx's", SCRIPT_HEAD + 'docker build --label push=true -t "$IMAGE" .\n', "does not push"),
    ("a by-digest push with no --metadata-file", BY_DIGEST_SCRIPT.replace('--metadata-file "$DOCKER_CONFIG/meta.json" ', ""),
     "reads no digest"),
    ("a by-digest push whose digest is never read", BY_DIGEST_SCRIPT[:BY_DIGEST_SCRIPT.index("digest=$(")], "reads no digest"),
    ("the old shape that only builds", DOCKER_PUSH_SCRIPT.replace('docker push "$IMAGE:sha-${GIT_SHA:0:7}"', "true"),
     "does not push"),
    # bash ends a command at a comment, and a backslash before a space escapes the space, not the newline.
    ("--push only in a trailing comment", SCRIPT_HEAD + 'docker buildx build -t "$IMAGE" . # --push\n', "does not push"),
    ("a backslash then a space before --push", SCRIPT_HEAD + 'docker buildx build -t "$IMAGE" . \\ \n--push\n', "does not push"),
    # After the login, the config file holds the token as much as the variable does.
    ("its login config mounted into a container", GOOD_SCRIPT + 'docker run --rm -v "$DOCKER_CONFIG:/root/.docker:ro" scanner "$IMAGE"\n',
     "hands the registry login on"),
    ("a config.json passed into a container", GOOD_SCRIPT + 'docker create -v "$HOME/.docker/config.json:/c.json" alpine\n',
     "hands the registry login on"),
]:
    faults = rr.forge_script_faults(script)
    check(f"a forge build script with {name} is refused", any(word in f for f in faults))
check("the by-digest output's push=true is the push the check reads, not push-by-digest=true",
      rr.forge_script_faults(BY_DIGEST_SCRIPT.replace(",push=true", ",push=false")) == ["does not push"])

# A sibling whose config/services.yaml feeds srv-apps' generated config asks srv-apps to move its
# sources lock (homelab HL-1153). srv-apps itself never does, and srv-media's call follows its publish.
TRIGGER = rr.SOURCES_LOCK_FILE
triggering = sorted(r for r, e in table.items() if TRIGGER in rr.files_of(e))
check(f"the seven siblings with a sources-lock trigger ({triggering})", triggering == [
    "srv-core", "srv-runner-1", "srv-runner-2", "srv-runner-3", "srv-runner-4", "srv-swiss", "vps-edge"])
for repo in triggering:
    trig = yaml.safe_load(rr.render_file(repo, table[repo], TRIGGER, DEPLOY))
    check(f"{repo}: the trigger runs on a services.yaml change on main, or by hand", trig["on"] == {
        "push": {"branches": ["main"], "paths": ["config/services.yaml", f".forgejo/workflows/{TRIGGER}"]},
        "workflow_dispatch": {}})
    (step,) = trig["jobs"]["trigger"]["steps"]
    check(f"{repo}: the key comes from its own secret", step["env"]["KEY"] == "${{ secrets.SOURCES_LOCK_TRIGGER_KEY }}")
    check(f"{repo}: the key never reaches the run line", "secrets." not in step["run"])
    check(f"{repo}: the trigger leaves the repo's own workflow as it was",
          rr.render_file(repo, table[repo], rr.files_of(table[repo])[0], DEPLOY) == rr.render_repo(repo, table[repo], DEPLOY))
check("srv-apps does not trigger itself", TRIGGER not in rr.files_of(table["srv-apps"]))
pages = next(r for r, e in table.items() if e["family"] == "pages")
refuses("a trigger on a pages repo", pages, {**table[pages], "sources_lock_trigger": True}, "sources_lock_trigger")
for bad in ("yes", 1, None):
    try:
        rr.files_of({"family": "lint", "sources_lock_trigger": bad})
    except RenderError as e:
        check(f"refused: sources_lock_trigger {bad!r} ({e})", "true or false" in str(e))
    else:
        check(f"refused: sources_lock_trigger {bad!r}", False)

# The step itself, run against a stub curl: what it answers for each outcome, and that the key goes
# to curl on stdin, never in its argv (a runner's /proc/<pid>/cmdline is world-readable).
STUB_CURL = """#!/bin/sh
n=$(($(cat "$STUB/calls" 2>/dev/null || echo 0) + 1)); echo "$n" > "$STUB/calls"
printf '%s\\n' "$*" >> "$STUB/argv"; cat >> "$STUB/stdin"
out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
echo "stub body" > "$out"
rc=$(sed -n "${n}p" "$STUB/rcs"); [ -n "$rc" ] || rc=$(tail -1 "$STUB/rcs")
[ "$rc" = 0 ] && printf '%s' "$STUB_CODE"
exit "$rc"
"""
def trigger_step(key, rcs, code="202", script=rr.SOURCES_LOCK_RUN):
    stub = tempfile.mkdtemp()
    for name, body in (("curl", STUB_CURL), ("sleep", "#!/bin/sh\nexit 0\n")):
        with open(f"{stub}/{name}", "w") as f:
            f.write(body)
        os.chmod(f"{stub}/{name}", 0o755)
    with open(f"{stub}/rcs", "w") as f:
        f.write("\n".join(map(str, rcs)) + "\n")
    env = {**os.environ, "PATH": f"{stub}:{os.environ['PATH']}", "STUB": stub, "STUB_CODE": code,
           "KEY": key, "URL": rr.SOURCES_LOCK_URL}
    # No stdin of its own, so a step that stops feeding curl the key fails here instead of hanging.
    try:
        run = subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True,
                             stdin=subprocess.DEVNULL, timeout=30)
    except subprocess.TimeoutExpired:
        return -1, "timed out", 0, "", ""
    read = lambda name: open(f"{stub}/{name}").read() if os.path.exists(f"{stub}/{name}") else ""
    return run.returncode, run.stdout, int(read("calls") or 0), read("argv"), read("stdin")

KEY = "k3y-0123abcd"
for code in ("200", "202"):
    rc, out, calls, argv, stdin = trigger_step(KEY, [0], code)
    check(f"HTTP {code} is a dispatch", rc == 0 and "dispatched" in out and calls == 1)
    check(f"HTTP {code}: the key is on curl's stdin and nowhere in its argv",
          KEY not in argv and stdin == f'header = "Authorization: Bearer {KEY}"\n')
rc, out, calls, *_ = trigger_step(KEY, [0], "429")
check("HTTP 429 warns and stays green", rc == 0 and "::warning::" in out and calls == 1)
for code in ("401", "500"):
    rc, out, calls, *_ = trigger_step(KEY, [0], code)
    check(f"HTTP {code} turns the run red, once", rc == 1 and f"HTTP {code}" in out and calls == 1)
rc, out, calls, *_ = trigger_step(KEY, [7, 6, 0])
check("an unreachable webhook is retried, and a later success counts", rc == 0 and calls == 3 and "dispatched" in out)
rc, out, calls, *_ = trigger_step(KEY, [35])
check("unreachable three times turns the run red", rc == 1 and calls == 3 and "unreachable 3 times" in out)
rc, out, calls, *_ = trigger_step(KEY, [28])
check("a call that may have arrived is never sent twice", rc == 1 and calls == 1 and "curl exit 28" in out)
for name, key in (("empty", ""), ("a double quote", 'a"b'), ("a backslash", "a\\b"), ("a newline", "a\nb")):
    rc, out, calls, *_ = trigger_step(key, [0])
    check(f"a key holding {name} is refused before any call", rc == 1 and calls == 0 and "::error::" in out)

# A service that opts in asks for the evals of each release (HER-124). The step is the sources lock's
# script in other words, so its outcomes are held above, and here only its words and where it stands.
evals = {(r, f) for r, e in table.items() for f in rr.files_of(e)
         if "EVALS_TRIGGER_KEY" in rr.render_file(r, e, f, DEPLOY)}
check(f"only livrarr-mcp's push asks for evals ({sorted(evals)})", evals == {("livrarr-mcp", "ci.yml")})
job = yaml.safe_load(rr.render_file("livrarr-mcp", table["livrarr-mcp"], "ci.yml", DEPLOY))["jobs"]["evals"]
check("the evals follow the release, not the image", job["needs"] == "release")
rc, out, calls, argv, stdin = trigger_step(KEY, [0], script=job["steps"][0]["run"])
check(f"the evals step dispatches and names its workflow ({out.strip()})",
      rc == 0 and calls == 1 and out == "household-mcp-evals' evals workflow dispatched (HTTP 202)\n")
check("the evals step keeps the key off argv", KEY not in argv and KEY in stdin)
for script in (rr.EVALS_RUN, rr.SOURCES_LOCK_RUN):
    check("no word of the call is left unfilled", not re.search(r"\{(secret|workflow|service|backstop)\}", script))
refuses("evals_trigger: yes, as a word", "livrarr-mcp", {**table["livrarr-mcp"], "evals_trigger": "yes"}, "true or false")


# The move of :latest (HL-1221) and the head guard, run in-process against a fake forge and registry:
# urlopen is the scripts' one way out, so patching it sees every request they make.
import base64, hashlib, io, json as _json, urllib.error, urllib.request
from email.message import Message

HEAD = "a" * 40
LIST = _json.dumps({"schemaVersion": 2, "manifests": []}).encode()
LIST_TYPE = "application/vnd.oci.image.index.v1+json"


class FakeRemote:
    def __init__(self, head=HEAD, branch_status=200, secret="the-token", serves_other=False,
                 tags=("1.2.2", "1.2.3"), past=(), compare_status=200):
        self.head, self.branch_status, self.secret, self.serves_other = head, branch_status, secret, serves_other
        # `past`: the commits from HEAD to the branch's head, oldest first, as (sha, first parent, message).
        self.tags, self.past, self.compare_status = tags, past, compare_status
        self.manifests = {("dlepaux/x", "sha-aaaaaaa"): (LIST_TYPE, LIST)}
        self.requests = []

    def answer(self, status, body=b"", headers=None):
        msg = Message()
        for k, v in (headers or {}).items():
            msg[k] = v
        if status >= 400:
            raise urllib.error.HTTPError("u", status, "no", msg, io.BytesIO(body))

        class Answer:
            def __enter__(s):
                return s

            def __exit__(s, *a):
                return False
        a = Answer()
        a.status, a.headers, a.read = status, msg, lambda: body
        return a

    def urlopen(self, request, timeout=None):
        url, method, headers = request.full_url, request.get_method(), {k.lower(): v for k, v in request.header_items()}
        self.requests.append((method, url, headers))
        if url == "https://forge.test/api/v1/repos/dlepaux/x/git/refs/tags/v":
            if headers.get("authorization") != "token run-token" or self.branch_status != 200:
                return self.answer(self.branch_status if self.branch_status != 200 else 401)
            refs = [{"ref": f"refs/tags/v{t}"} for t in self.tags] + [{"ref": "refs/tags/v2-rc"}]
            return self.answer(200, _json.dumps(refs).encode())
        if url.startswith("https://forge.test/api/v1/repos/dlepaux/x/compare/"):
            return self.answer(404)  # Forgejo refuses the run's token here (HL-1221): the guard must not ask
        if url == (f"https://forge.test/api/v1/repos/dlepaux/x/commits?sha={self.head}"
                   "&limit=21&stat=false&verification=false&files=false"):
            if headers.get("authorization") != "token run-token" or self.compare_status != 200:
                return self.answer(self.compare_status if self.compare_status != 200 else 401)
            # The head's history, newest first, as the forge lists it, down to and past HEAD.
            commits = [{"sha": c, "parents": [{"sha": p}], "commit": {"message": m}} for c, p, m in reversed(self.past)]
            commits.append({"sha": HEAD, "parents": [{"sha": "f" * 40}], "commit": {"message": "feat: x"}})
            return self.answer(200, _json.dumps(commits).encode())
        if url.startswith("https://forge.test/api/v1/repos/dlepaux/x/branches/"):
            if headers.get("authorization") != "token run-token" or self.branch_status != 200:
                return self.answer(self.branch_status if self.branch_status != 200 else 401)
            return self.answer(200, _json.dumps({"commit": {"id": self.head}}).encode())
        if url == "https://forgejo.lepaux.com/v2/":
            return self.answer(401, headers={"WWW-Authenticate":
                               'Bearer realm="https://forgejo.lepaux.com/v2/token",service="container_registry"'})
        if url.startswith("https://forgejo.lepaux.com/v2/token?"):
            want = "Basic " + base64.b64encode(f"dlepaux:{self.secret}".encode()).decode()
            return self.answer(200, b'{"token": "bearer-1"}') if headers.get("authorization") == want else self.answer(401)
        m = re.fullmatch(r"https://forgejo\.lepaux\.com/v2/(.+)/manifests/([^/]+)", url)
        if m and headers.get("authorization") == "Bearer bearer-1":
            key = (m.group(1), m.group(2))
            if method == "PUT":
                self.manifests[key] = (headers["content-type"], request.data)
                return self.answer(201)
            if key not in self.manifests:
                return self.answer(404)
            media, body = self.manifests[key]
            digest = "sha256:" + hashlib.sha256(b"other" if self.serves_other else body).hexdigest()
            return self.answer(200, b"" if method == "HEAD" else body,
                               {"Content-Type": media, "Docker-Content-Digest": digest})
        return self.answer(403)



def run_py(script, remote, **env):
    """The script's exit code, what it wrote to GITHUB_OUTPUT, what it printed, and the requests it made."""
    out = tempfile.NamedTemporaryFile("r", delete=False)
    base = {"GITHUB_OUTPUT": out.name, "GITHUB_API_URL": "https://forge.test/api/v1", "GITHUB_REPOSITORY": "dlepaux/x",
            "GITHUB_REF": "refs/heads/main", "GITHUB_SHA": HEAD, "RUN_TOKEN": "run-token",
            "IMAGE": "forgejo.lepaux.com/dlepaux/x", "REF": "forgejo.lepaux.com/dlepaux/x:sha-aaaaaaa",
            "GUARD": "true", "REQUIRE": "true", "FORGE_REGISTRY_USER": "dlepaux", "FORGE_REGISTRY_TOKEN": "the-token"}
    saved, real_open, real_sleep = dict(os.environ), urllib.request.urlopen, __import__("time").sleep
    os.environ.clear()
    os.environ.update({k: v for k, v in {**base, **env}.items() if v is not None})
    urllib.request.urlopen, __import__("time").sleep = remote.urlopen, lambda s: None
    real_stdout, sys.stdout = sys.stdout, io.StringIO()
    code = 0
    try:
        exec(compile(script, "<move>", "exec"), {"__name__": "__main__"})
    except SystemExit as e:
        code = e.code or 0
    finally:
        printed, sys.stdout = sys.stdout.getvalue(), real_stdout
        os.environ.clear()
        os.environ.update(saved)
        urllib.request.urlopen, __import__("time").sleep = real_open, real_sleep
    said = open(out.name).read()
    os.remove(out.name)
    return code, said, printed, remote.requests


MOVE = rr.move_latest_run("forge").split("<<'PY'\n", 1)[1].rsplit("PY\n", 1)[0]
check("the move step's run is its script in a heredoc, failing the step on any error",
      rr.move_latest_run("forge").startswith("set -euo pipefail\npython3 -I - <<'PY'\n"))
check("a GHCR move reads GHCR's credential alone",
      "FORGE_REGISTRY_TOKEN" not in rr.move_latest_run("ghcr") and 'os.environ.get("GHCR_WRITE_TOKEN", "")' in rr.move_latest_run("ghcr"))


def puts(requests):
    return [u for m, u, _ in requests if m == "PUT"]


latest = ("dlepaux/x", "latest")
for name, remote, env in (("a guarded run at the head", FakeRemote(), {}),
                          ("the newest release, behind the head", FakeRemote(head="b" * 40),
                           {"GUARD": "release", "VERSION": "1.2.3"}),
                          ("the newest release by number, not by string", FakeRemote(tags=("1.9.0", "1.10.0")),
                           {"GUARD": "release", "VERSION": "1.10.0"}),
                          ("a schedule on its bare ref", FakeRemote(), {"GITHUB_REF": "main"}),
                          ("a run whose head is past it only by its release commit",
                           FakeRemote(head="c" * 40, past=(("c" * 40, HEAD, "chore(release): 1.2.3 [skip ci]"),)), {})):
    code, said, _, requests = run_py(MOVE, remote, **env)
    check(f"move: {name} moves :latest to the ref's own bytes",
          code == 0 and said == "moved=true\n" and remote.manifests.get(latest) == (LIST_TYPE, LIST))
    check(f"move: {name} never puts the token in a URL", not any("the-token" in u or "run-token" in u for _, u, _ in requests))
# HL-1295: what the release test is asked for is the digest of the bytes moved, and a run that moved nothing names none.
NAMING = rr.move_latest_run("forge", names_digest=True).split("<<'PY'\n", 1)[1].rsplit("PY\n", 1)[0]
code, said, _, _ = run_py(NAMING, FakeRemote())
check("move: a move that names its digest names the moved bytes' own",
      code == 0 and said == f"digest=sha256:{hashlib.sha256(LIST).hexdigest()}\nmoved=true\n")
code, said, _, _ = run_py(NAMING, FakeRemote(head="b" * 40))
check("move: a move left to a newer run names no digest", code == 0 and said == "moved=false\n")
code, said, _, _ = run_py(NAMING, FakeRemote(serves_other=True))
check("move: a :latest that serves other bytes names no digest", code == 1 and said == "")
remote = FakeRemote(head="b" * 40)
code, said, _, requests = run_py(MOVE, remote)
check("move: a guarded run whose branch moved on leaves :latest alone", code == 0 and said == "moved=false\n" and puts(requests) == [])
for name, past in (
    ("a commit that starts a run", (("c" * 40, HEAD, "fix: a newer change"),)),
    ("a skipped commit off another line", (("c" * 40, "d" * 40, "chore(release): 1.2.3 [skip ci]"),)),
    ("a skipped commit, then one that starts a run",
     (("c" * 40, HEAD, "chore(release): 1.2.3 [skip ci]"), ("e" * 40, "c" * 40, "fix: newer"))),
):
    code, said, _, requests = run_py(MOVE, FakeRemote(head=past[-1][0], past=past))
    check(f"move: a run whose head is past it by {name} leaves :latest alone",
          code == 0 and said == "moved=false\n" and puts(requests) == [])
code, said, _, requests = run_py(MOVE, FakeRemote(tags=("1.2.3", "1.3.0")), GUARD="release", VERSION="1.2.3")
check("move: a release a newer one overtook leaves :latest alone", code == 0 and said == "moved=false\n" and puts(requests) == [])
for name, env, remote, word in (
    ("an empty REF a build must name", {"REF": ""}, FakeRemote(), "named no image"),
    ("REF is :latest itself", {"REF": "forgejo.lepaux.com/dlepaux/x:latest"}, FakeRemote(), "no pushed tag"),
    ("REF is another image", {"REF": "forgejo.lepaux.com/dlepaux/y:sha-aaaaaaa"}, FakeRemote(), "no pushed tag"),
    ("a GUARD that is neither", {"GUARD": "false"}, FakeRemote(), "GUARD"),
    ("a release with no version", {"GUARD": "release", "VERSION": ""}, FakeRemote(), "VERSION"),
    ("a release the forge has no tag of", {"GUARD": "release", "VERSION": "1.2.4"}, FakeRemote(), "not among"),
    ("a release whose tags are not told", {"GUARD": "release", "VERSION": "1.2.3"}, FakeRemote(branch_status=404),
     "did not list"),
    ("a branch the forge does not tell", {}, FakeRemote(branch_status=404), "did not tell"),
    ("a head whose history the forge does not list", {}, FakeRemote(head="c" * 40, compare_status=404), "did not list the history"),
    ("no run token", {"RUN_TOKEN": ""}, FakeRemote(), "RUN_TOKEN is empty"),
    ("an empty push token", {"FORGE_REGISTRY_TOKEN": ""}, FakeRemote(), "credential"),
    ("a refused push token", {}, FakeRemote(secret="another"), "refused the push credential"),
    ("a ref the registry lacks", {"REF": "forgejo.lepaux.com/dlepaux/x:sha-bbbbbbb"}, FakeRemote(), "could not be read back"),
    ("a :latest served as another digest", {}, FakeRemote(serves_other=True), "serves"),
):
    code, said, printed, requests = run_py(MOVE, remote, **env)
    check(f"move: {name} fails the step, naming why", code == 1 and word in printed and "moved=true" not in said)
code, said, _, requests = run_py(MOVE, FakeRemote(), REF="", REQUIRE="false")
check("move: a build that named no ref, where none is required, moves nothing", code == 0 and said == "moved=false\n" and requests == [])
code, said, _, requests = run_py(MOVE, FakeRemote(), PUBLISH="false", FORGE_REGISTRY_TOKEN="")
check("move: a run that publishes nothing asks nothing of anyone", code == 0 and said == "moved=false\n" and requests == [])

GUARD = rr.HEAD_GUARD_PY
for name, remote, env, want in (("at the head", FakeRemote(), {}, 0), ("moved on", FakeRemote(head="b" * 40), {}, 10),
                                ("unanswered", FakeRemote(branch_status=500), {}, 1),
                                ("past only by its release commit",
                                 FakeRemote(head="c" * 40, past=(("c" * 40, HEAD, "chore(release): 1.2.3 [skip ci]"),)), {}, 0),
                                ("on a tag's ref", FakeRemote(), {"GITHUB_REF": "refs/tags/v1.0.0"}, 1)):
    code, _, _, requests = run_py(GUARD, remote, **env)
    check(f"head guard: a run {name} exits {want}", code == want)
    if name == "unanswered":
        check("head guard: a 5xx is asked three times before it fails", len(requests) == 3)

for name, script, faults in (
    ("pushes :latest", 'docker push "$IMAGE:latest"\n', 1),
    ("tags :latest in a build", 'docker buildx build --push -t "$IMAGE:latest" .\n', 1),
    ("names its ref for the move", 'echo "latest=$IMAGE:sha-${GITHUB_SHA:0:7}" >> "$GITHUB_OUTPUT"\n', 0),
    ("tags a -latest suffix", 'docker push "$IMAGE:node-latest"\n', 0),
    ("tags a latest- prefix", 'docker push "$IMAGE:latest-node"\n', 0),
    ("defaults a variable", 'TAG="${TAG:-latest}"\n', 0),
):
    check(f"latest_faults: a script that {name} has {faults} fault", len(rr.latest_faults(script)) == faults)

# Which guard each move carries: a release's version decides where a later push may build nothing,
# the head where every push builds; an image job that a deploy follows must name its ref.
for repo, entry in table.items():
    wf = yaml.safe_load(rr.render_repo(repo, entry, DEPLOY)) if entry["family"] in ("service", "image", "images") else None
    for job_id, job in (wf or {}).get("jobs", {}).items():
        move = next((st for st in job.get("steps", []) if st.get("name") == "Move latest"), None)
        if move is None:
            continue
        env = move["env"]
        if entry["family"] == "images":
            want = "${{ needs.release.outputs.version != '' && 'release' || 'true' }}"
        elif job_id == "docker":
            want = "true" if entry.get("image_on_every_push") else "release"
        else:
            want = "true"
        check(f"{repo}/{job_id}: the move's guard is {want}", env["GUARD"] == want)
        check(f"{repo}/{job_id}: a release guard reads the release's version",
              (env.get("VERSION") == "${{ needs.release.outputs.version }}") is (want != "true"))
        if job_id == "image":
            check(f"{repo}/image: a ref is required exactly where a deploy follows",
                  env["REQUIRE"] == ("true" if "deploy_url" in entry or entry.get("release_test") else "false"))

# The publish step's wrapper around the head guard, with python3, tar and ssh stubbed: 0 uploads, 10
# publishes nothing and passes, anything else fails before any upload.
with tempfile.TemporaryDirectory() as stub_dir:
    for tool, body in (("python3", 'cat > /dev/null; exit "$GUARD_RC"'), ("tar", 'echo tar >> "$CALLS"'),
                       ("ssh", 'cat > /dev/null; echo ssh >> "$CALLS"')):
        with open(f"{stub_dir}/{tool}", "w") as f:
            f.write(f"#!/bin/sh\n{body}\n")
        os.chmod(f"{stub_dir}/{tool}", 0o755)
    publish_run = rr.publish_step("dist")["run"]
    for guard_rc, rc_want, out_want, uploads in (("0", 0, "published=true\n", True), ("10", 0, "published=false\n", False),
                                                 ("1", 1, "", False), ("2", 1, "", False)):
        out, calls = f"{stub_dir}/out-{guard_rc}", f"{stub_dir}/calls-{guard_rc}"
        open(out, "w").close()
        done = subprocess.run(["bash", "-c", publish_run], capture_output=True, text=True, env={
            "PATH": f"{stub_dir}:/usr/bin:/bin", "GUARD_RC": guard_rc, "GITHUB_OUTPUT": out, "CALLS": calls,
            "DEPLOY_KEY": "k", "KNOWN_HOSTS": "h"})
        check(f"publish: a head guard exiting {guard_rc} ends the step {rc_want}, {out_want.strip() or 'publishing nothing'}",
              done.returncode == rc_want and open(out).read() == out_want and os.path.exists(calls) is uploads)

# A rebuild that found its branch moved on is green but deploys nothing: the newer run deploys.
stale_repo = next(r for r, e in table.items() if e.get("deploy_rebuild") and not e.get("multi_arch"))
stale_wf = yaml.safe_load(rr.render_repo(stale_repo, table[stale_repo], DEPLOY))
stale_gates = [j for j in stale_wf["jobs"] if "if" not in stale_wf["jobs"][j] and not needs_of(stale_wf["jobs"][j])]
for build, deploys in (("success", True), ("stale", False)):
    results, _ = run(stale_wf, "schedule", "main", outcome_of(stale_gates, "success", ("success", ""), build))
    check(f"{stale_repo}: a {build} rebuild {'deploys' if deploys else 'deploys nothing'}",
          (results["deploy"] == "success") is deploys)

print(f"{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY

# sync-repos.sh against fake clones: written, checked, then a stale copy, then a missing clone.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export RENDER_REF=HEAD
repos="$(python3 "$ROOT/forgejo/render_repo.py" --list | cut -d' ' -f1)"
for repo in $repos; do mkdir -p "$WORK/$repo/.git"; done
"$ROOT/forgejo/sync-repos.sh" "$WORK" > /dev/null
needs_script="$(grep -l 'forgejo/build-image\.sh' "$WORK"/*/.forgejo/workflows/* | sed -E 's|/\.forgejo/.*||')"
[ -n "$needs_script" ] || { echo "FAIL: no repo renders the build script, so the check below proves nothing"; exit 1; }
# Each stub keeps the forge contract, since a real repo may render for the forge (GS-116 onwards); a
# GHCR render never applies it.
stub_script="$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import render_repo as rr; print(
  "#!/bin/sh\n: \"${FORGE_REGISTRY_TOKEN:?empty}\"\n" + rr.FORGE_SCRIPT_LOGIN + "\ndocker push \"$IMAGE\"")' "$ROOT/forgejo")"
for dir in $needs_script; do printf '%s\n' "$stub_script" > "$dir/.forgejo/build-image.sh"; chmod +x "$dir/.forgejo/build-image.sh"; done
"$ROOT/forgejo/sync-repos.sh" --check "$WORK"
script_victim="$(printf '%s\n' $needs_script | head -1)"
chmod -x "$script_victim/.forgejo/build-image.sh"
if "$ROOT/forgejo/sync-repos.sh" --check "$WORK" > "$WORK/out"; then
  echo "FAIL: --check passed a repo whose build script cannot run"; exit 1
fi
grep -q "no build script: $script_victim/" "$WORK/out" || { echo "FAIL: --check did not name the missing build script"; exit 1; }
chmod +x "$script_victim/.forgejo/build-image.sh"
victim="$(printf '%s\n' $repos | head -1)"
echo "# by hand" >> "$WORK/$victim/.forgejo/workflows/ci.yml"
if "$ROOT/forgejo/sync-repos.sh" --check "$WORK" > "$WORK/out"; then
  echo "FAIL: --check passed a hand-edited copy"; exit 1
fi
grep -q "stale: .*$victim/" "$WORK/out" || { echo "FAIL: --check named another file"; exit 1; }
service="$(python3 "$ROOT/forgejo/render_repo.py" --list | awk '$2 == "rebuild.yml" { print $1; exit }')"
for f in ci.yml pull-request.yml rebuild.yml; do
  [ -s "$WORK/$service/.forgejo/workflows/$f" ] || { echo "FAIL: $service: $f was not written"; exit 1; }
done
# Each file as written triggers on its own events, read from the file and not from the renderer.
wf="$WORK/$service/.forgejo/workflows"
triggers() { python3 -c 'import sys, yaml; print(" ".join(sorted(map(str, (lambda d: d.get("on", d.get(True, {})))(yaml.safe_load(open(sys.argv[1])))))))' "$1"; }
[ "$(triggers "$wf/ci.yml")" = "push" ] || { echo "FAIL: $service: ci.yml triggers on $(triggers "$wf/ci.yml")"; exit 1; }
[ "$(triggers "$wf/pull-request.yml")" = "pull_request" ] || { echo "FAIL: $service: pull-request.yml triggers wrong"; exit 1; }
[ "$(triggers "$wf/rebuild.yml")" = "schedule workflow_dispatch" ] || { echo "FAIL: $service: rebuild.yml triggers wrong"; exit 1; }
"$ROOT/forgejo/sync-repos.sh" "$WORK" > /dev/null
echo "# by hand" >> "$WORK/$service/.forgejo/workflows/rebuild.yml"
if "$ROOT/forgejo/sync-repos.sh" --check "$WORK" > "$WORK/out"; then
  echo "FAIL: --check passed a hand-edited rebuild.yml"; exit 1
fi
grep -q "stale: .*$service/.forgejo/workflows/rebuild.yml" "$WORK/out" || { echo "FAIL: --check did not name rebuild.yml"; exit 1; }
rm -rf "$WORK/$victim"
if "$ROOT/forgejo/sync-repos.sh" --check "$WORK" > /dev/null 2>&1; then
  echo "FAIL: a missing clone passed"; exit 1
fi
# A forge render's build script is held to its contract: a scratch copy of this repo with one
# service flipped, its script a GHCR one (a port not yet done), then the contract's own.
FORGE_COPY="$(mktemp -d)"
trap 'rm -rf "$WORK" "$FORGE_COPY"' EXIT
cp -R "$ROOT/." "$FORGE_COPY/"
flipped="$(python3 - "$FORGE_COPY/forgejo/repos.yml" <<'FLIP'
import sys, yaml
path = sys.argv[1]
table = yaml.safe_load(open(path))
repos = table["repos"] if "repos" in table else table
repo = next(r for r, e in repos.items() if e.get("family") == "service" and not e.get("multi_arch")
            and "image_smoke" not in e and not e.get("image_on_every_push"))
repos[repo]["registry"] = "forge"
yaml.safe_dump(table, open(path, "w"), sort_keys=False)
print(repo)
FLIP
)"
FORGE_WORK="$FORGE_COPY/clones"
mkdir -p "$FORGE_WORK/$flipped/.git"
for repo in $repos; do mkdir -p "$FORGE_WORK/$repo/.git"; done
"$FORGE_COPY/forgejo/sync-repos.sh" "$FORGE_WORK" > /dev/null
for dir in $(grep -l 'forgejo/build-image\.sh' "$FORGE_WORK"/*/.forgejo/workflows/* | sed -E 's|/\.forgejo/.*||'); do
  printf '%s\n' "$stub_script" > "$dir/.forgejo/build-image.sh"; chmod +x "$dir/.forgejo/build-image.sh"
done
script="$FORGE_WORK/$flipped/.forgejo/build-image.sh"
printf '#!/bin/sh\nIMAGE=ghcr.io/dlepaux/%s\nprintf %%s "$GHCR_WRITE_TOKEN" | docker login ghcr.io -u dlepaux --password-stdin\n' "$flipped" > "$script"
if "$FORGE_COPY/forgejo/sync-repos.sh" --check "$FORGE_WORK" > "$FORGE_WORK/out"; then
  echo "FAIL: --check passed $flipped's forge render with a GHCR build script"; exit 1
fi
grep -q "forge build script $script: still names GHCR" "$FORGE_WORK/out" \
  || { echo "FAIL: --check did not name $flipped's GHCR build script:"; cat "$FORGE_WORK/out"; exit 1; }
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import render_repo as rr; open(sys.argv[2], "w").write(
  "#!/bin/sh\n: \"${FORGE_REGISTRY_TOKEN:?empty}\"\n" + rr.FORGE_SCRIPT_LOGIN + "\ndocker push \"$IMAGE\"\n")' \
  "$FORGE_COPY/forgejo" "$script"
"$FORGE_COPY/forgejo/sync-repos.sh" --check "$FORGE_WORK" > "$FORGE_WORK/out" \
  || { echo "FAIL: --check refused $flipped's contract-keeping build script:"; cat "$FORGE_WORK/out"; exit 1; }
echo "ok: sync-repos.sh writes the table, and --check names a hand edit, a missing build script, a forge build script off its contract, and refuses a missing clone"
