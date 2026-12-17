# hivesense under AIDEV

AIDEV verifies changes to this repository through the slots in `project.yaml`,
integrates them into `aidev/integration`, and hands that off to `develop` through a
merge request (as in hive/HAfAH, hive/haf and hive/hivemind): `aidev handoff hivesense
--session <name>` opens or updates the merge request, starts the GitLab pipeline on
`aidev/integration` and sets auto-merge (`branches.handoff` in `project.yaml`;
`aidev handoff status hivesense` follows it). Merge them
**keeping the source branch**: this project deletes source branches on merge by
default, and `aidev/integration` must survive (it is protected for that reason).
GitLab CI doesn't run for AIDEV branches (`ai/*`, `session/*`, pushes to
`aidev/integration`); see `.gitlab-ci.yml` `workflow:`. It still gates the merge into
`develop`: see [GitLab CI before merging into develop](#gitlab-ci-before-merging-into-develop).

## Branches

- `aidev/integration` — the integration branch. Automated work lands here and nowhere else.
- `ai/*` — one branch per task, created and deleted by the platform. Do not commit to them.
- `session/*` — a session's accumulated work, landed on the integration branch as a batch.

## Suites

`.aidev/run-checks.sh <suite> <step>...` runs the named steps and writes
`test-results/<suite>/junit.xml`, one test case per step, with the step's log tail as
the failure body; `embed-search`, `embed-slice`, `embed-pca` and `api-smoke` also
write one case per call (`embed-search.xml`, `embed-slice.xml`, `embed-pca.xml`,
`api-smoke.xml`).

| Step | What |
|---|---|
| `shellcheck` | ShellCheck (the runtime base's, the one CI's `lint_bash_scripts` runs) at warning severity on every `*.sh` — the files CI's `lint_bash_scripts` checks — and at default severity on `.aidev/`'s own scripts |
| `sqlfluff` | `sqlfluff lint` (the runtime base's, the one CI's `lint_sql_scripts` runs) with `.sqlfluff`, as CI's `lint_sql_scripts`; any violation `.sqlfluff` does not list under `warnings` fails |
| `unit` | `tests/unit` with python's `unittest` (no database, no network) |
| `sql-registered` | every `.sql` under `db/` and `endpoints/` is applied by `scripts/install_app.sh` |
| `stack-pins` | the HAF, hafah, reputation_tracker and hivemind images of `test-stack.compose.yml` match `.gitlab-ci.yml`'s `UPSTREAM_BRANCH` and `x-apps-release` (see [the stack](#the-haf-test-stack-test-stackcomposeyml)), and `x-hivemind-votes-mode-image` is pinned as `repo:tag@sha256:<digest>`; fails naming each stale image and the expected branch. Reads only the tree, no registry |
| `install` | `scripts/install_app.sh` into the stack's HAF database as `haf_admin`, then `hivesense_app.init_local_sync_identity()` (what the block processor runs at start-up) `tests/test_sync_chains.sql` and `tests/test_early_block_processing.sql` (HAF's keep-monotonic replay state, from `hive.disable_indexes_of_irreversible('keep-monotonic')` in a rolled-back transaction: the context is delivered blocks, does not finalize, and no `hivesense_app` function reads a table with deferred core indexes), `tests/test_index_build_gate.sql` (rolled back: the HNSW build's worker floor is capped at the workers it requests and is 0 for a table pgvector builds without workers, the host gate names free vs needed parallel workers, the finalizing flag is set and cleared where HAF has it and left alone without a hivesense_app context, and `hivemind_post_sync_wait_reason()` names hivemind's pending finalization and its owed hive_posts compaction, which it waits for up to `hnsw_compaction_wait_minutes` after hivemind went live and then gives up, its NOTICE logged exactly once, and nothing on a hivemind without `hive_posts_compaction_owed`), `tests/test_caught_up_index_build.sql` (rolled back: the end-of-sync HNSW build may start once hivesense has caught up with hivemind's committed head and hivemind is live, or has completed its first finalization while HAF is not live; not with hivesense behind hivemind, hivemind still finalizing, or HAF live and hivemind behind it) and `tests/test_deleted_posts.sql` (rolled back: a post hivemind deletes loses its vectors in block processing with one tombstone, a post deleted before it was processed is never embedded nor tombstoned, and `purge_deleted_post_vectors()` purges on a primary, one tombstone per post and nothing on a second call, and refuses on a node that is not a chain primary). The runtime image carries `install_with_app_lock.py`, so `install_app.sh` re-runs itself under the app's exclusive install lock as in hivesense's install image; the step fails if the log has the `install_with_app_lock.py wrapper not found` WARNING or lacks the wrapper's `Acquired install lock for hivesense` |
| `events-id` | CI's `events_id_test` (#54), with CI's messages: set `hafd.contexts.events_id = 0` for `hivesense_app`, call the tree's `sync_embeddings.ensure_context_detached` with psycopg, expect `events_id = hive.unreachable_event_id()` |
| `install-lock` | CI's `lock_skip_test`: a background psql session holds the app's shared install lock (`pg_advisory_lock_shared(hashtext('hive_fork_manager_app_lock'), hashtext('hivesense'))`, as a block processor does), then `install_app.sh` runs with other options; it must exit 0, log `Skipping hivesense install … lock held by`, and leave the installed objects (by oid) and the configuration row unchanged. The holder is ended (client and server session) however the check ends. Runs after `install` |
| `reinstall` | `scripts/uninstall_app.sh`, then `install` again |
| `registry` | hivesense's row in HAF's application registry after `install`: exactly one registration holds the `hivesense_app` context, and it is named `hivesense` (the block-processor lock name); it depends on `hivemind` when hivemind is registered under that name. `hivesense_app.install_health()` returns NULL, and with `sync_chains` dropped (rolled back) names it. On a HAF whose `hive.app_register` takes `_health_function`, the row names `hivesense_app.install_health`, and with `publish_visible_sync_seq` dropped (rolled back) `hive.acquire_app_block_processor_locks(array['hivesense'])` fails with `reinstall the application` naming the missing function; on an older HAF it reports the registration has no health function. Then `install_app.sh` over a paused registration must keep `paused`, and over a planted leftover `hivesense_app` registration of the context must exit non-zero naming it and `SELECT hive.app_unregister('hivesense_app');`, the row unchanged. Then the leftover row is unregistered and `install` runs again, and the context must be registered as `hivesense` alone |
| `hivemind-reinstall` | what hivemind's uninstall and reinstall do to the `hivemind` role, under an installed hivesense: the role is dropped (its objects parked on a holding role, its own memberships, attributes and settings kept) and recreated owning them again, which takes `hivesense_owner`'s and `hivesense_user`'s membership away; then `install` must give both back and let both roles read `hivemind_app.hive_posts`. First, in a rolled-back transaction with no `hivemind` role, `db/builtin_roles.sql` must fail with `role "hivemind" does not exist: install hivemind before hivesense`. Runs after `install` |
| `sync-apply` | `tests/integration/sync_apply_test.py`: the syncer's batched apply (`resolve_batch_posts`, `apply_batch` of `scripts/sync_embeddings.py`) against the installed schema. It seeds its own hivemind posts (one live per author/permlink, two deleted and re-created, one deleted, plus one author/permlink hivemind lacks), applies a 400-op stream (several ops per post) row by row with the syncer's pre-batching per-op statements, then three times in batches (one batch; pages of 37; pages of 37 with pages 2, 5 and 6 killed after their writes, before their commit, and resumed from `get_last_seq()` on a new connection); `posts_vectors`, `post_data` and `deleted_embeddings` of its posts (row count and md5) must be identical each time, `max_visible_sync_seq` at the stream's last seq and `skipped_op_count` raised by the absent post's inserts. Cleans its rows up and puts the status row and `sync_seq` back. Runs after `install`; `embed-pca` runs it again in PCA mode, where `posts_vectors_reduced` is compared too |
| `embed-search` | reinstall configured as CI's `sync` job (`--llm=all-minilm:l6-v2 --vector_size=384 --tokenizer-model=all-MiniLM-L6-v2 --ollama=http://ollama:11434`, empty prefixes, `--min-token-threshold=200`, see below), apply `seed_posts.sql`, check `posts_in_range` finds the seeded posts, embed them with `generate_embeddings_for_posts` and publish them; check `posts_vectors` holds a non-zero 384-dim embedding for every long seeded post and none for the short one; build the HNSW index with `ensure_indexes_are_created()` (what the block processor does on reaching HAF's head): first with hivemind's context at HAF's head but its finalization marker `hivemind_app.hive_state.last_completed_block_num` at its seed 1, where it must log that it waits, build nothing and commit between its 10 s polls (its `pg_stat_activity.xact_start` younger than 12 s after 20 s), then with the marker moved, where it must build (hivemind's marker and context block are put back afterwards); then, with the index dropped and hivemind's marker at 1, the early build: with HAF's consistent block a block the check adds within the window of hivesense, and with hivemind's stage (`hafd.contexts.loop`) at `MASSIVE_WITH_INDEXES`, or `hnsw_early_build_blocks` 0, or HAF replaying (that block's `created_at` putting `hive.get_estimated_hive_head_block()` 3,001,000 blocks ahead of hivesense), `early_index_build_due()` is false, and `early_index_build_wait_reason()` names the estimated head block, at `MASSIVE_WITHOUT_INDEXES` with the estimate 2,999,000 blocks ahead true; an early `ensure_indexes_are_created()` held at its `CREATE INDEX` by a session locking `posts_vectors` runs under `early_index_build_application_name()`, `stop_early_index_build()` leaves it alone in `MASSIVE_WITHOUT_INDEXES` and cancels it in `MASSIVE_WITH_INDEXES`, after which the procedure logs the cancel, waits for hivemind and builds once the marker moves; with the index dropped again, a `CALL` without `client_connection_check_interval` set logs that it builds no early build and waits for hivemind, and an early build held at its lock with `client_connection_check_interval = '2s'` whose `psql` is killed (`SIGKILL`) ends within 5 s, with no backend left under `early_index_build_application_name()` and hivemind still in `MASSIVE_WITHOUT_INDEXES`; and then it builds early at once with `hnsw_early_build_workers` 1, its notice naming the estimated head block (hivemind's state, HAF's consistent block and the early settings are put back afterwards); then, with the index dropped and hivemind's marker at 1 again, the end-of-sync `CALL hivesense_app.ensure_indexes_are_created(<block>)` (`<block>` hivemind's committed head) must log that it waits and why no end-of-sync build may start, build nothing, and hold `hafd.contexts.is_finalizing` set for `hivesense_app` while it waits (where HAF has it), then build once the marker moves, not as an early build, the flag cleared; then the build's host gate with hivemind live: while another session runs a plain `CREATE INDEX`, then a `CREATE INDEX CONCURRENTLY` (held in its build by a sleeping index expression on a scratch table), `CALL hivesense_app.ensure_indexes_are_created(<block>)` waits naming it with `hafd.contexts.is_finalizing` set for `hivesense_app` (where HAF has it) and builds once it is cancelled, the flag cleared; a cancel of the build itself (held at its lock) is logged and waited out, with no `ERROR`; and `verify_index_build_workers()` cancels a session building under `index_build_application_name()` with no parallel workers; check the index `get_hnsw_index_name()` names exists; then the embedding-backed calls of `.aidev/hivesense_smoke.py embed-search` (below); then, in a rolled-back transaction, hivemind deletes the embedded post 900103 while 900105 is edited in the same block, and one `generate_embeddings_for_posts` pass over that block must drop 900103's vectors, re-embed only 900105, and `embedding_updates` must serve a `delete` op for 900103 before 900105's `update`. Also rolled back: the full posts of `posts_similar`, `posts_search`, `posts_by_ids` and `posts_by_ids_query` embed `active_votes` on the stack's hivemind (which predates `create_bridge_post_object`'s `_votes_mode`), and with that function swapped for a stub of the nine-argument one they are requested vote-free (`_votes_mode` 1, `_top_votes` 0, the observer's id) and are otherwise the same posts in the same order (`posts_search`'s two pasta posts in either order). Fails fast when the embedding server is down: before reinstalling it probes `http://ollama:11434/api/tags` (10 s timeout) and fails with `embedding server http://ollama:11434 did not answer` unless it lists the model; and `generate_embeddings_for_posts`, whose sync-path retries never give up, runs under `statement_timeout = '600s'` (PL/Python sees the cancel at its next retry notice, so up to one retry cycle later). The 600 s leave room for `ollama_embed`'s adaptive request timeout on a loaded host: each timed-out attempt doubles the next one's timeout (30 s, 60 s, 120 s, 240 s), so a slow but working server still answers within it. Finally, pass or fail, reinstalls as `install` does, so the steps after it see a fresh installation |
| `votes-mode` | the full posts of `posts_similar`, `posts_search`, `posts_by_ids` and `posts_by_ids_query` against a real hivemind whose `create_bridge_post_object` has `_votes_mode` (the stack's second HAF, `haf-votes-mode`; `HIVESENSE_TEST_VOTES_MODE_DB_HOST`), where `embed-search`'s stub check cannot reach: fails unless that hivemind has the nine-argument function and logs its revision; then `install` and `embed-search`'s reinstall, seeding and embedding on that HAF. In a rolled-back transaction the observer `aidev-witness` votes on the sauce post's best match, and `posts_similar` (3 full posts), `posts_search` for pasta (2 full posts) and `posts_by_ids`/`posts_by_ids_query` for the pasta and sauce posts, each for that observer, must return full posts with no `active_votes`, `observer_vote` = that vote's `rshares`/`percent` on the voted post and `null` on the others, and otherwise equal, in the same order, to hivemind's seven-argument `create_bridge_post_object` output for the same posts (whose `active_votes` hold the vote). Logs `similar vote-free checks: PASS` |
| `embed-slice` | `embed-search` in CI's slice configuration (`.gitlab-ci.yml` `slice_phase`): `--llm=hf.co/mixedbread-ai/mxbai-embed-xsmall-v1:F16 --use-reduced-embeddings=true --reduction-mode=slice --reduced-dim=256` and CI's query prefix `Represent this sentence for searching relevant passages: `, the other options as `embed-search`. Also checks the installed `reduction_mode`/`use_reduced_embeddings`/`reduced_dims` and that every long seeded post (not the short one) has non-zero 256-dim slices; the index is the slice expression index. Then reinstalls the default |
| `embed-pca` | `embed-search`'s model in PCA mode: `--reduction-mode=pca --reduced-dim=32 --reduced-matrix-source=<file>`, the matrix a deterministic orthonormal 32×384 projection the step writes (`test-results/<suite>/pca-matrix.json`; `run_pca.py` needs numpy and a corpus, and four posts would give a degenerate fit). Checks the configuration, `reducing_matrix` has 32 rows, every chunk of every long seeded post has a non-zero 32-dim row in `posts_vectors_reduced` (the short post none), the PCA HNSW index exists, `.aidev/hivesense_smoke.py embed-pca`, and `sync-apply`'s check in PCA mode. Then reinstalls the default |
| `api-smoke` | `.aidev/hivesense_smoke.py`: PostgREST over the installed schema (as `docker/ci/compose.yml`'s `hivesense-postgrest` runs it), then calls to `/`, `get_hivesense_version`, `get_hivesense_sync_status`, `get_sync_settings`, `get_sync_chains`, `embedding_updates` (matching and unknown `sync_uuid`), `posts_by_ids_query` and `posts_similar`, each checked against what an empty chain with no embeddings answers |

| Slot | Steps | HAF stack |
|---|---|---|
| quick | shellcheck, sqlfluff, unit, sql-registered, stack-pins | no |
| coverage | unit, sql-registered | no |
| full, canary | quick's steps plus install, events-id, install-lock, reinstall, registry, hivemind-reinstall, sync-apply, embed-search, votes-mode, embed-slice, embed-pca, api-smoke | yes |
| baseline | install, reinstall, embed-search, api-smoke | yes |

`static` and `system` are unbound: AIDEV runs neither for a project.

### `embed-search`

`seed_posts.sql` writes five root posts straight into the stack's empty hivemind
(accounts, permlinks, posts, post data; blocks 101–105): long posts on witness voting,
mountain hiking and a tomato sauce for pasta, a second long pasta post by another
author, and a one-sentence post (title only) below the token threshold.

The threshold is 200, not CI's 75: the pinned `all-MiniLM-L6-v2` `tokenizer.json`
pads (and truncates) every encode to 128 tokens and hivesense's chunker counts tokens
per sentence without turning that off, so every sentence counts 128 and no post ever
falls below 75. 200 separates the one-sentence post (128 padded, ~13 unpadded) from
the long ones (>= 2048 padded, >= 253 unpadded), so the check stays valid once the
chunker stops counting padding. The padding also makes each long post several chunks.

The checks assert rank order, never a similarity value:

| Case | Asserts |
|---|---|
| `posts_search.pasta` / `.hiking` / `.witness` | a query on one topic ranks that topic's posts above all others; the short post is never returned |
| `posts_similar.sauce` | the other pasta post comes first, the post itself is not returned |
| `posts_similar.unembedded` | the short (unembedded) post answers HTTP 200 with `[]` (#60) |
| `authors_search.hiking` | the hiking post's author comes first |
| `embedding_updates` | with the primary `sync_uuid`: one insert/update per embedded post, each with 384-dim embeddings; anything else is a `delete` without embeddings |

Account and post ids are not in ranking order, so embeddings that carry no meaning
(e.g. all zero) cannot tie-break into the expected ranking.

`embed-slice` and `embed-pca` run the same calls (check sets `embed-slice`,
`embed-pca`) unweakened: both modes run the ANN step on reduced vectors but rerank by
the full embedding, and the seeded corpus is far below the ANN candidate count, so
the full-mode ranks apply. mxbai-embed-xsmall-v1 ranks the seeded posts as
all-minilm does.

Not covered: block processing (`scripts/hivesense_block_processor.py`), `run_pca.py`
and the full bridge-post objects of the smoke calls (they ask for stubs; the full posts
of `posts_similar`, `posts_search` and `posts_by_ids(_query)` are covered by `embed-search` and `votes-mode`). See the next section for what GitLab CI still gates.

## GitLab CI before merging into develop

AIDEV can't run what needs docker-in-docker or a block log, so GitLab CI remains the
gate for:

- hivesense's image builds (`build_images`);
- block processing: the `main_loop.sql` scheduler/worker loop, `process_blocks.sh`,
  `hivesense_block_processor.py`;
- the 1M-block sync (`sync`: HAF replay, hivemind sync, embeddings in full, PCA and
  slice configurations) and `run_pca.py`;
- the rebase rehearsal (`legacy_rebase.sql`, `tests/integration/api_node/hivesense_rebase_test.sh`);
- the PostgREST rewriter;
- the JMeter benchmarks (and `tests/ai`).

**Before each merge of `aidev/integration` into `develop`, run a web- or API-triggered
pipeline on `aidev/integration`** (Build → Pipelines → Run pipeline, branch
`aidev/integration`; the `workflow:` rules of `.gitlab-ci.yml` run exactly those for
that branch) **and merge only when it is green.** `aidev handoff hivesense` does both:
it starts that pipeline (an API-sourced one) and arms merge-when-pipeline-succeeds on
the hand-off merge request. A promote into `aidev/integration` while that auto-merge is
pending waits for it, since moving the source branch would cancel it.

## The HAF test stack (`test-stack.compose.yml`)

`haf`: the HAF testnet image CI resolves for `UPSTREAM_BRANCH` `develop` (HAF commit
`a1baea26`, pinned as `pin-a1baea26`, with the 4-argument `hive.app_register` and `hive.app_set_health_function` of haf#474, the health-function check of haf#454, and haf#563's `hive.finalizing_contexts()`, which lists a context with `is_finalizing` set whether or not it is attached, so `tests/test_index_build_gate.sql` checks that it lists the detached `hivesense_app`), started empty with the `sleep_infinity` maintenance script. It already
carries pgvector, plpython3u and the python `tokenizers` / `pysbd` modules hivesense's
SQL imports. Then one-shot services install hivesense's dependencies in the order
`docker/ci/compose.yml` does: `haf-init` (`hive.initialize_extension_data()`, what hived
does when it first connects), `hafah-install` and `reputation-tracker-install`, then
`hivemind-install` (`setup`). `ready` turns healthy once `hivemind_endpoints` exists,
which is what `docker compose up --wait` waits for. About 30 s on a warm host.

`haf-votes-mode`: a second HAF of the same image, installed the same way
(`haf-votes-mode-init`, `hafah-install-votes-mode`,
`reputation-tracker-install-votes-mode`, `hivemind-install-votes-mode`) but with
the hivemind of `x-hivemind-votes-mode-image`, whose `create_bridge_post_object`
has `_votes_mode` (hivemind d87d0e714), for the `votes-mode` check; `ready` also
waits for its hivemind install. The main `haf` keeps the release hivemind, so
`embed-search` still covers the full-post endpoints on a hivemind without the mode. The
pin is release `1.28.11` (hivemind `b3353882b`), the first release with `_votes_mode`,
as `repo:tag@sha256:<digest>`. It used to be a develop build pinned through its `pin-`
tag, until the hivemind registry's cleanup deleted that tag, digest and all: a `pin-` tag is not guaranteed to survive cleanup, while release tags (`1.x`) are kept.
Once `x-apps-release` reaches a release with `_votes_mode`, `haf` itself has it and
the variant can go.

`ollama`: CI's `hivesense/ollama:0.18.0` with CI's models pulled at build time,
`all-minilm:l6-v2` and the slice-mode `hf.co/mixedbread-ai/mxbai-embed-xsmall-v1:F16`
(Matryoshka-trained, 384 dims, MiniLM tokenizer), so the stack pulls nothing at run
time; healthy once `ollama list` shows `all-minilm:l6-v2` (the embed steps probe for
their own model). The same image carries the MiniLM `tokenizer.json` both models use
(HF commit `1110a243`) at
`/tokenizer-files/all-MiniLM-L6-v2/`; the one-shot `tokenizer-copy` copies it into
the `tokenizer-files` volume, which `haf` mounts read-only at
`/home/hived/tokenizer-files`, where hivesense's chunker reads it
(`db/posts_preprocessing.sql`). `haf` starts after the copy. `haf-votes-mode` mounts the
same volume with `nocopy`: Docker copies the HAF image's own tokenizer files into the
volume for every non-`nocopy` mount, and two such copies starting together race
(`file exists`), so only `haf` copies them.

hafah, reputation_tracker and hivemind are their `1.28.8-rc3` release images, recorded
in the top-level `x-apps-release`: `develop` has no app release images, so while HAF
follows `develop` they stay at the newest release. Each of the four is pinned as
`repo:tag@sha256:<digest>`: docker pulls the digest, and the tag says what the digest
is (the HAF commit for `haf`, the release for the others). The top-level
`x-haf-upstream-branch` records the HAF branch the commit was resolved for. CI
resolves the newest HAF image for `UPSTREAM_BRANCH` on every run; `stack-pins` fails
the `quick` slot when `x-haf-upstream-branch` differs from `.gitlab-ci.yml`'s
`UPSTREAM_BRANCH`, when a release tag differs from `x-apps-release`, or when
`x-apps-release` differs from a release `UPSTREAM_BRANCH`, naming each stale image.
When it moves, re-pin all four images together: HAF to
`registry.gitlab.syncad.com/hive/haf/testnet:pin-<new HAF commit, 8 chars>@<its linux/amd64
digest>`, as `aidev image pin registry.gitlab.syncad.com/hive/haf/testnet:<commit>` prints it
(the registry cleanup deletes a bare commit tag after 7 days, digest and all; a `pin-`
tag is not guaranteed to survive it either, see `haf-votes-mode` above, so pin a release
tag wherever a release has what the stack needs), with `x-haf-upstream-branch` set to the branch, the others to
`<repo>:<release>@<digest>` with `x-apps-release` set to the release. (A newer HAF commit on the same
branch isn't detected: that needs the registry.)

To run the stack checks by hand:

```bash
docker compose -p hivesense-checks -f .aidev/test-stack.compose.yml up -d --wait
docker build -t hivesense-aidev-tests \
    --build-arg BASE_IMAGE=registry.gitlab.syncad.com/hive/common-ci-configuration/python-test-tools:develop .aidev/runtime
docker run --rm --user "$(id -u):$(id -g)" --network hivesense-checks_default -v "$PWD:/w" -w /w hivesense-aidev-tests \
    .aidev/run-checks.sh full shellcheck sqlfluff unit sql-registered stack-pins install events-id install-lock reinstall hivemind-reinstall sync-apply embed-search votes-mode embed-slice embed-pca api-smoke
docker compose -p hivesense-checks -f .aidev/test-stack.compose.yml down -v
```

## The embedding server image (`runtime/ollama.Dockerfile`)

`registry.gitlab.syncad.com/hive/hivesense/aidev-ollama`, pinned by digest in
`test-stack.compose.yml`. To change the model, the tokenizer or the base, edit
`runtime/ollama.Dockerfile` (keep the `FROM` digest and the `ADD --checksum` pinned),
then rebuild and re-pin **in the same commit**:

```bash
.aidev/runtime/build.sh --image=ollama --push
# put the printed repo@sha256:<digest> into test-stack.compose.yml's `ollama` image
```

`build.sh` can build through a pull-through registry cache near the build host: set
`AIDEV_IMAGE_CACHE_BY_REGION` to `region=host:port` pairs, e.g.
`us=steem-9.syncad.com:5001,*=steem-9.syncad.com:5001`: a pair applies when its region
is a label of the host's FQDN, and `*` applies to any other host. Unset, the image is
built straight from `registry.gitlab.syncad.com`.

A new model also means new install options in `run-checks.sh` (`EMBEDDING_MODEL` or
`SLICE_MODEL`, `--vector_size`, `--tokenizer-model`) and `EMBEDDING_DIMS` in
`hivesense_smoke.py`; re-check that the seeded posts still rank as asserted.

## The test runtime image (`runtime/`)

The checks run in a container with your uid, built from `runtime/Dockerfile` on
`common-ci-configuration/python-test-tools:develop` — the image CI's lint jobs run in
(`PYTHON_TEST_TOOLS_IMAGE` of common-ci-configuration's templates) — which brings
python, `postgresql-client`, `git`, `postgrest`, ShellCheck and sqlfluff. The
Dockerfile adds `psycopg` and `psycopg2` for the unit tests and
`/usr/local/bin/install_with_app_lock.py` from the `common-ci-configuration/psql` image
hivesense's `Dockerfile` names in `PSQL_CLIENT_VERSION` (it needs only python3 and
psycopg2), so `install_app.sh` takes its advisory-lock path. It pins no tool version:
the tools are the ones common-ci-configuration's `docker-bake.hcl` defines, so the
`shellcheck` and `sqlfluff` steps and CI lint with the same versions.

`project.yaml` declares that base as a followed base (`environment.base`, `follow:
true`): AIDEV resolves the tag before each run and builds and publishes the runtime
itself when the tag moves or `runtime/Dockerfile` changes, so neither needs a re-pin
here. `environment.image` is only the seed pin (the base's digest when it was adopted)
and never has to move. When a new tool release breaks a check, fix the tree (or
`.sqlfluff`) forward rather than pinning the tool.

