# HiveSense

HiveSense is a HAF-based application designed to enable **semantic search** among posts
on the Hive blockchain. It leverages **machine learning embeddings** to provide a
powerful and efficient way to find related content based on meaning rather than exact
keywords. The system integrates with [**Hivemind**](https://gitlab.syncad.com/hive/hivemind), a structured SQL-based database
layer for Hive social media data, to collect root posts, compute embeddings, and store
them in a **PostgreSQL vector database**. Through a **REST API**, HiveSense allows
clients to search for posts similar to a given text or retrieve posts similar to a
specific existing post. This enhances content discovery and engagement within the Hive
ecosystem.

## Software Architecture

### Dependencies

Ubuntu
Docker

```bash
sudo apt-get install postgresql-plpython3-17 postgresql-17-pgvector
```

#### External containers

1. [HAF](https://gitlab.syncad.com/hive/haf) server includes
    - [**Hivemind**](https://gitlab.syncad.com/hive/hivemind)
    - [pgai](https://github.com/Postgres-artificialintelligence/PGAI)
    - [pgvector](https://github.com/pgvector/pgvector)
2. [OLLAMA server](https://github.com/ollama/ollama)

### System context diagram

![system-context](./doc/images/system_context.png)

![containers](./doc/images/containers.png)

### Structure of sources

| **Directory Structure** | **Description**                                                          |
| ----------------------- | ------------------------------------------------------------------------ |
| **db/**                 | SQL code: schema definitions, runtime plpgsql code, HAF application code |
| **doc/**                | Resources for documentation                                              |
| **docker/**             | Scripts for docker container                                             |
| **endpoints/**          | REST API definitions                                                     |
| **scripts/**            | shell scripts                                                            |
| **submodules/**         | git submodules                                                           |
| **tests/**              | Tests                                                                    |

### Advantages of Using Ollama

Ollama simplifies the deployment of large language models by exposing them through a
lightweight REST API. Its minimal setup and support for GGUF-formatted models make it ideal
for building scalable, distributed vectorization systems. With Ollama, each node can run
independently, requiring no additional orchestration beyond standard container or process
management. This enables effortless horizontal scaling—just add more nodes and place them
behind a load balancer. Ollama internally handles batching and GPU scheduling, allowing
high-throughput inference without the need to implement complex worker queues or embedding
pipelines manually.

#### Install dockerized version of ollama server

Because the process of computing the embeddings is very resource-intensive, there are two
ways to configure HiveSense: you can have it generate the embeddings locally, or you can download 
embeddings generated from another HiveSense instance.  If you want to generate embeddings locally,
you will absolutely need a GPU, the fastest CPUs available today will not be able to keep up with
the rate new posts are being added.

If you sync embeddings from another HiveSense instance, your node will be storing and indexing
the embeddings for posts, but it won't be doing the expensive work of computing them.  Your node
will still need to run an ollama instance to generate embeddings for the search terms.  Since 
it's faster to generate embeddings for short things like search terms, a decent server CPU will
be able to create an embedding for a typical search term in a few hundred milliseconds.  As long
as the rate of search API calls is relatively low, a CPU-only node can still provide a good
search experience.

##### Requirements for GPU

- PC with AMD or NVIDIA graphics card(s)

For NVIDIA graphics cards, you'll also need:
- installed the [latest drivers](https://www.nvidia.com/en-us/drivers/) for the NVIDIA card
- installed [CUDA toolkit](https://developer.nvidia.com/cuda-downloads)
- installed [docker container toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html) to run containers with GPU support

Read [documentation](https://github.com/ollama/ollama/blob/main/docs/README.md) from ollama and this document about [docker](https://github.com/ollama/ollama/blob/main/docs/docker.md). We can run several instances of ollama server depending on the computing power of our GPU card(s). In our case, we had an NVIDIA 3060RTX card with 12GB of NVRAM, which allowed us to run 2 instances of ollama server to achieve full GPU load.

contents of **compose.yml**:

```bash
---

services:
  ollama1:
    image: ollama/ollama:latest
    environment:
      - TZ=America/New_York
      - OLLAMA_HOST=0.0.0.0
      - NVIDIA_DRIVER_CAPABILITIES=compute,video,utility
      - NVIDIA_VISIBLE_DEVICES=all
      - OLLAMA_NUM_PARALLEL=16
      - OLLAMA_NUM_THREADS=16
      - OLLAMA_KEEP_ALIVE=-1
    tty: true
    ports:
      - "11435:11434"
    volumes:
      - type: bind
        source: ${PWD}/.ollama
        target: /root/.ollama

```

Run ollama server:

```bash
docker compose up -d
```

To add another instance just copy the compose.yml file and change the input port and service name in the ***compose.yml*** file to a different one. If you have the ability, in order to speed up data processing, you can run several or more servers (they can be located on different machines) and then expose them using a load balancer.

#### Load balancer

Example configuration for an nginx web server that performs simple load balancing:

contents of **default.conf**:

```bash
upstream backend {
#
# enter your endpoints for
# installed ollama servers...
# example:
    server 192.168.1.2:11435;
    server 192.168.1.3:11435;
    server 192.168.1.4:11435;
    server 192.168.1.4:11436;
    server 192.168.1.4:11437;
    }

server {
    listen 80;
    server_name _;

    include /etc/nginx/mime.types;

    location / {
        proxy_pass http://backend;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}

```

contents of **compose.yml**:

```bash
name: nginx-rev
services:
    nginx-rev
        tty: true
        stdin_open: true
        restart: always
        container_name: nginx-rev
        ports:
            - 11434:80
        volumes:
            - ${PWD}/default.conf:/etc/nginx/conf.d/default.conf:ro
        image: nginx:latest

```

Running with the command

```bash
docker compose up -d
```

launches an endpoint on port 11434, which will distribute traffic among several machines/servers.

### Database

#### Sync chains and regenerations

Downstream nodes follow this node's embeddings by `sync_uuid`. Regenerating
embeddings with the same model (e.g. after a splitter change) does not have to
break them: see [docs/sync_chain_rebase.md](docs/sync_chain_rebase.md) for the
rebase procedure and the `/sync-chains` endpoint.

#### PostgreSQL roles

- **hivesense_owner** is able to modify the database tables, their content and modify schema. If used to start HiveSense
  haf application main loop that fill the tables
- **hivesense_user** has only read access to the HiveSense tables, used to execute queries started by REST API server

#### Index

For searching among vectorized posts, an HNSW index is used. This index requires a large amount of shared memory 
to be available to the PostgreSQL server. Therefore, the HAF container must be configured
with at least 8 GB of shared memory, which can be set using the --shm-size option when running the container.
The index build sets `maintenance_work_mem` to its graph's estimated size (plus 10%) when that fits within
`--maintenance-work-mem` (GB), a quarter of RAM and 90% of `/dev/shm`; otherwise it keeps the server's setting
and the build spills to disk, which is much slower. A mainnet-size graph needs more than 8 GB of `/dev/shm`;
the build's log names the size it needs.

The build is one `CREATE INDEX`, which holds an xid and a snapshot (`backend_xid` and `backend_xmin` in
`pg_stat_activity`, its parallel workers too) for its whole run, and so keeps vacuum from removing any row deleted
meanwhile. It therefore never overlaps hivemind's index restore, finalization or catch-up: it starts once
hivemind is live, or at the end of the massive sync (see below), or early, while hivemind's HAF stage is `MASSIVE_WITHOUT_INDEXES` (hivemind's indexes are dropped
and it runs no `CREATE INDEX` and no finalization) and hivesense is within `--hnsw-early-build-blocks` (default
0: early builds are off, see below) of the chain's estimated head block (`hive.get_estimated_hive_head_block()`:
HAF's consistent block plus one block per 3 s since it was produced), not of HAF's consistent block, which during a
replay is only just ahead of the apps (a replay of a block log that ends long before today never comes within the
window of that estimate, so it builds no early index). hivemind leaves that stage 2,000,000 blocks from the same estimate, so
an early build finishes before hivemind goes live and hivesense goes live with it. An early build shares the host with
hivemind's massive sync and hived's replay, so it uses at most `--hnsw-early-build-workers` (default 8) parallel
workers. The block processor and the syncer watch an early build on a second connection
(`hivesense_app.stop_early_index_build()`, every 10 s) and cancel it once hivemind leaves `MASSIVE_WITHOUT_INDEXES`.
The procedure then waits for hivemind to be live and builds the index there, as it would without the early build.
That watchdog dies with its process, so the build's own connection sets `client_connection_check_interval = '10s'`
before its `CALL`: PostgreSQL (14+, on Linux) then aborts the build within 10 s of the client going away, instead of
letting it run on into hivemind's index restore. PostgreSQL arms that check only when a top-level statement starts,
so the procedure cannot set it for itself; it builds early only when the session had it set at the `CALL`, and
otherwise waits for hivemind to be live.
The end-of-sync build starts once hivesense has caught up with hivemind's committed head
(`hivesense_app.hivemind_committed_block()`) and either hivemind is live, or HAF is in its index phase and hivemind has
every block HAF has: HAF's sync state is `LIVE` (`hive.get_sync_state()`, the replay has reached its head), the instance
is not ready (`hive.is_instance_ready()` false, HAF restores its indexes) and hivemind's committed block is HAF's last
block (`hive.app_get_irreversible_block()`). On a full replay that is while hivemind finalizes its massive sync and HAF
restores its indexes. No new block reaches hivemind or hivesense until HAF is live, so the vectors are complete up to
the block hivemind goes live from: hivesense embeds `hive_posts`' `id`, `root_id`, `block_num_created`, `block_num` and
`counter_deleted` and `hive_post_data`'s `title` and `body`, and hivemind's finalization (votes, children, muted flags,
notifications, indexes) writes none of them. Not while hived still replays (sync state `REINDEX`, the instance is not
ready then either) nor with hivemind behind HAF's last block: hivemind still syncs there, and the build would hold up
the syncer's inserts. hivemind's HAF stage cannot tell the index phase: HAF measures it against an estimated head that
follows the wall clock while no block arrives, so it stays `MASSIVE_WITHOUT_INDEXES` until HAF is live. The build logs
the blocks, HAF's readiness and its sync state it decided on (`hivesense_app.caught_up_index_build_condition()`).
The decision is `hivesense_app.caught_up_index_build_wait_reason(<block>)`; the syncer
evaluates it while it waits for hivemind's head and after each empty page, the block processor after each range, and
both run the build in the background with `CALL hivesense_app.ensure_indexes_are_created(<block>)` and keep applying
(their inserts wait for the build). It is not an early build: the early-build watchdog
leaves it alone, and it too needs `client_connection_check_interval` set at the `CALL`.
Once a build that is not early (end-of-sync or with hivemind live) may start so, it waits for hivemind's own work after
its massive sync (`hivesense_app.hivemind_post_sync_wait_reason()`): while hivemind's finalization is pending
(`hivemind_app.hive_state.last_completed_block_num` 1) and hivemind is not live, since its finalization runs several
`CREATE INDEX` steps with other work between them, and then while hivemind owes its `hive_posts` compaction
(`hivemind_app.hive_state.hive_posts_compaction_owed`, which hivemind sets with its finalization marker): hivemind runs
that `VACUUM (FULL)` once live and only when no older snapshot is open, so a build running then would hold it for the
whole build or make hivemind skip it (after `--compaction-horizon-wait`). A skipped compaction stays owed until hivemind
starts again, so with hivemind live this waits at most `--hnsw-compaction-wait-minutes` (default 45) from when the wait
first saw hivemind live (`hivesense_app_status.hivemind_live_since`), then logs that it gave up and builds. A hivemind
without that column owes nothing. An early build does not wait for this: it runs during hivemind's massive sync and is
cancelled when hivemind leaves it.
Once any build (early, end-of-sync or with hivemind live) may start so, it also waits for the host: it sets hivesense's
finalizing flag in HAF (`hive.app_set_finalizing`, so hived starts no `CREATE INDEX CONCURRENTLY` of an index registered
with `hive.register_index_dependency` meanwhile, up to its `psql-index-build-max-deferral`), and then waits
(`hivesense_app.index_build_contention()`) while another session runs a plain `CREATE INDEX` or `REINDEX` (HAF restoring
its indexes, an application's finalization: they take the parallel workers and the memory the graph needs), while one
runs a `CREATE INDEX CONCURRENTLY` already started (the build's snapshot would hold it at its wait phases for the whole
build), or while fewer than `--hnsw-min-build-workers` (default 8) parallel workers are free (`max_parallel_workers`
less the running ones). That floor is capped at the workers the build requests, and is 0 for a table pgvector builds
without workers (below `min_parallel_table_scan_size`). The wait notice names what it waits for. The end-of-sync `CALL`
sets the flag as soon as it starts waiting and holds it through every wait above (hivemind's finalization and
compaction included), so that no registered `CREATE INDEX CONCURRENTLY` starts beside hivemind's compaction or ahead of
the build; the others set it only once they wait for the host alone. The flag is cleared once the build ends, however
it ends, while an early build or one with hivemind live waits for any other reason, and when the block processor or
the syncer starts. PostgreSQL allots a build its parallel workers only when it launches, so about 60 s into each
build the watchdog counts the workers it launched (`hivesense_app.verify_index_build_workers()`) and logs them, and
cancels a build short of the floor; a cancelled build is no error: the procedure waits again and rebuilds.
Once a build ends, the running block processor or syncer decides afresh from the database: an index that is missing
again (dropped, or its build failed) is rebuilt as soon as a build may start, without a restart; a failed build is
logged and the next one starts no sooner than 5 minutes later.

Each vector stored after the build goes into the built index as a single-row insert, which costs much more than its
share of a build. On pgvector 0.8.7 and PostgreSQL 17, with random vectors and a single backend inserting
1000-row statements:

| index | build, 8 parallel workers | inserts into the built index |
|---|---|---|
| halfvec(128), m=16, ef_construction=200 (1M vectors) | 3,866 vectors/s (430 per process) | 178 vectors/s |
| halfvec(128), m=32, ef_construction=400 (500k vectors) | 1,154 vectors/s (128 per process) | 40 vectors/s |

That is 22-29 times the wall-clock time per vector of a parallel build.

Early builds are therefore off by default (`--hnsw-early-build-blocks` 0), and hivesense builds its index once hivemind
is live. On a mainnet full replay (run `20261207-aidev-23664553`, about 16.9M vectors, 8 workers) a window of
20,000,000 blocks let the early build finish, but:

- the build's `CREATE INDEX` holds a lock that blocks the syncer's `COPY` into `posts_vectors`, so the syncer applied
  nothing for the build's whole 48 minutes while hivemind went on syncing;
- with the index in place the syncer applied 140-290 ops/s, about one seventh of its 1,100-2,900 ops/s before the
  build, and while HAF restored its indexes and hivemind finalized, the random reads of each HNSW insert brought it
  down to 1-5 ops/s;
- when hivemind reached the head hivesense was 10.3M blocks behind it. Without an early build, on the same host
  (run `20261206-aidev-546e61b4`), hivesense went live 24 min 19 s after hivemind.

A longer window makes both costs larger, and a short one (3,000,000 blocks) leaves the build too little time before
hivemind leaves `MASSIVE_WITHOUT_INDEXES`, so it is cancelled.

The installer stores the value in `hivesense_app.hivesense_app_status.hnsw_early_build_blocks`, and every run of
`install_app.sh` (install, reinstall or upgrade) sets it to `--hnsw-early-build-blocks` or the default. A stack that is
not reinstalled keeps its stored value; change it there with
`UPDATE hivesense_app.hivesense_app_status SET hnsw_early_build_blocks = <blocks>` (0 turns early builds off).

### Vectorization

- Only root posts are vectorized
- Posts are cleaned from links and other tags
- Posts which contain less than 75 tokens (about 55 words) after cleanup are discarded
- Posts are chunked: 512 tokens (about 380 words) per chunk with 15% of those being overlapped with the previous chunk
- For performance reasons, we will only return the 1000 nearest posts when searching

Most of the numbers above can be tweaked via config settings.

#### HAF application(s)

##### Parallel LLM Queries using Workers

HiveSense uses multiple **workers** to query
the LLM in parallel. Each worker runs as a separate process, started by the
[`./scripts/process_blocks.sh`](./scripts/process_blocks.sh) script.

There is one **scheduler** task which is a HAF application.  It gets a range
of blocks from HAF, divides up the posts from that range of blocks into smaller 
batches, and puts them in a queue for the workers to crunch on.

Before working on a range of blocks, Hivemind must have already completed
processing that range.

##### Contexts

- context schema(default): **hivesense_app**

##### Stages
1.  **MASSIVE_PROCESSING** started when the context is more than 10 blocks after hive head. Max. 100 blocks in a one batch

### Continuous Integration (CI) Overview

The CI pipeline includes several key steps to ensure quality, build consistency, and up-to-date images for all critical components.

#### Linters
- **Shell scripts** and **SQL scripts** are automatically checked with linters to enforce coding standards and catch errors early.

#### Docker Image Builds
- Builds Docker images based on the current submodule versions for:
   - `haf` 
   - `hivemind`
   - `haf_api_node`
   - `hivesense`
   - `hivesense/rewriter`

#### Sync Job
- The sync job starts `haf_api_node` with:
   - `hivesense`
   - A local **Ollama** server

- It performs a blockchain sync for:
   - `haf`
   - `hivemind`
   - `hivesense`
   - Up to **1 million blocks**

### Start CI Tasks on Host
To reproduce CI-related issues on your local machine, you can replicate the environment using the following steps:

1. **Build Docker Images**
   ```bash
   ./scripts/build_images.sh             # Builds Docker images for hivesense and the PostgREST rewriter.
   ```

2. **Download a Blocklog**
   - Download a `blocklog` file containing **at least 1 million blocks** and place it in a local directory.

3. **Start the Test Environment**
   ```bash
   ./scripts/ci-helpers/start-ci-test-environment.sh \
     --block-log-directory=<path_to_blocklog_directory> \
     --haf-data-directory=<path_to_haf_api_node_data_directory>
   ```

4. **Wait for Hivesense to Sync**
   ```bash
   ./scripts/ci-helpers/wait-for-hivesense-startup.sh
   ```

Once the environment is up and synced, you can reproduce, debug, and test changes as they would occur during CI execution.

## Installation

### API Node
The Hivesense is intended to run as a part of [HAF_API_NODE](https://gitlab.syncad.com/hive/haf_api_node), you must
add hivesense to `COMPOSE_PROFILES` variable in th `.env` file. To customize setup set variables:
- `HIVESENSE_SYNC_ARGS` - process_blocks.sh parameters
- `HIVESENSE_OLLAMA` - Ollama endpoint address
- `HIVESENSE_MODEL` - LLM used to vectorization
- `HIVESENSE_VECTOR_SIZE` - LLM vector size
- `HIVESENSE_START_BLOCK` - From which block start vectorization 
- `HIVESENSE_WORKERS` - How many vectorization workers use 

### Dockerized setup

1. Build HAF docker image with AI support
   A version of HAF is added as submodule to the project, and corresponding base_instance HAF docker image
   is used as a base layer for HAF wit AI support (see [Dockerfile.haf_ai](./Dockerfile.haf_ai). Use 'scripts/build_haf_ai_image.sh':

   ```bash
   ./scripts/build_haf_ai_image.sh
   ```

   The script will build an image `registry.gitlab.syncad.com/hive/hivesense/haf/ai-instance:<HAF image tag>`. THe HiveSense can
   be deployed only on `ai-instance` HAF.
2. Build HiveSense docker image.

   ```bash
   ./scripts/build_images.sh
   ```

   The script will build hivesense and its query rewriter images:

   ```bash
   registry.gitlab.syncad.com/hive/hivesense:<8 digit git sha>
   registry.gitlab.syncad.com/hive/hivesense/postgrest-rewriter:<8 digit git sha>
   ```

   With using switch '--push' new images will also be pushed to registry
3. Run hivesense container

   ```bash
   docker run registry.gitlab.syncad.com/hive/hivesense:<8 digit git sha> (install_app|process_blocks|uninstall_app)
   ```

   Possible options starts scripts explained  in the pragraph below

### On host installation

It must be installed alongside HAF and an already synced Hivemind.

1. **Install**
   You need to choose an Ollama host and an LLM model along with its vector
   size. It is also possible to specify the address of a HAF server with
   Hivemind. See `./scripts/install_app.sh --help` for details.

   ```bash
   ./scripts/install_app.sh --llm='bge-m3:latest' --vector_size=1024 \
       --ollama=http://192.168.6.186:11434 --parallel_workers=8
   ```

   It is possible to start vectorizing post from a given block with using '--start_block'

   ```bash
   ./scripts/install_app.sh --llm='bge-m3:latest' --vector_size=1024 \
       --ollama=http://192.168.6.186:11434 --parallel_workers=8 --start_block=1000000
   ```

2. **Start synchronization**
   By default, it will synchronize indefinitely, but you can set a block
   height to stop at.

   ```bash
   time ./scripts/process_blocks.sh --stop-at-block=5000000
   ```

3. **Uninstall**
   Completely remove the HiveSense data from HAF.

   ```bash
   ./scripts/uninstall_app.sh
   ```
## Hivesense API Reference

The Hivesense API provides AI-powered semantic search capabilities for the Hive social network. Base URL: `/hivesense-api`

### API Documentation

#### Interactive Documentation
Interactive API documentation is available at `/hivesense-swagger`, where you can:
- Explore all endpoints in detail
- Test API calls directly in the browser
- View complete request/response schemas
- Try out different parameter combinations

#### OpenAPI Definition
The OpenAPI/Swagger definition is available in JSON format at:
- `/hivesense-api/` - Raw OpenAPI specification
This can be imported into API tools and used for generating client libraries.

### Endpoints

#### Semantic Search Endpoints

##### GET `/similarposts`
Finds posts semantically similar to a text pattern.

**Parameters:**
- `pattern` (required): Text query to find similar posts (e.g. "astronauts on moon")
- `tr_body` (required): Post body truncation length (0 for full content)
- `posts_limit` (required): Number of posts to return
- `observer` (optional): Hive account name for filtering results
- `start_author`, `start_permlink` (optional): Pagination parameters

**Example:**
```bash
curl -X 'GET' \
  'https://localhost/hivesense-api/similarposts?pattern=astronauts%20on%20moon&tr_body=200&posts_limit=5' \
  -H 'accept: application/json'
````

##### GET `/similarpostsbypost`
Gets semantically similar posts to a given Hive post. Performs semantic similarity search to find posts that are contextually similar to a specified Hive post. The endpoint analyzes the content and context of the target post and returns up to 50 related posts, ranked by their similarity score.

Key features:
- Semantic analysis considers post content and context
- Results are ordered by similarity (most similar first)
- Optional content filtering through observer blacklists
- Configurable body length truncation for preview purposes
- Maximum of 50 posts returned to ensure performance

The similarity analysis takes into account:
- Post content and context
- Semantic relationships between posts
- Topic relevance and contextual meaning

**Parameters:**
- `author` (required): The Hive username of the post author. This is the account name that created the original post for which you want to find similar content. Must be a valid Hive account name.
- `permlink` (required): The unique permlink identifier of the post. This is the URL-friendly version of the post title that appears in the post URL on Hive. Together with the author name, it uniquely identifies the post.
- `tr_body` (required): Controls the length of returned post bodies in the results. When set to 0, returns complete post content. Any other positive value will truncate the post body to that many characters. Useful for generating previews or reducing response size. Maximum value is 65535 characters.
- `posts_limit` (required): Specifies the maximum number of similar posts to return. Must be between 1 and 50. The posts are returned in order of similarity, with the most similar posts first. Setting a lower limit can improve response times and reduce data transfer.
- `observer` (optional): Optional Hive account name with blacklists that will be used to filter the results. When provided, any posts from authors in the observer blacklist will be excluded from the results. Leave empty to disable blacklist filtering. Useful for content moderation and personalization.

**Example:**

```bash
curl -X 'GET' \
  'https://localhost/hivesense-api/similarpostsbypost?author=bue-witness&permlink=my-blog-post&tr_body=20&posts_limit=10' \
  -H 'accept: application/json'
```

##### GET `/thematiccontributors`
Identifies and ranks Hive authors who contribute significantly to specific topics or themes using semantic analysis. This endpoint leverages AI-powered embeddings to discover subject matter experts and thought leaders across different domains on the Hive blockchain.
Key features:
- Discovers content creators specializing in specific topics
- Ranks authors based on semantic relevance and contribution volume
- Optional content filtering through observer blacklists
- Helps identify domain experts and thought leaders

The contributor analysis considers:
- Content relevance using semantic understanding
- Author's contribution frequency in the topic area
- Depth and quality of thematic content
- Recent activity in the subject matter

**Parameters:**
- `thematic` (required): Text describing the thematic area to analyze. This can be a topic, concept, field of interest, or any subject matter (e.g., "blockchain technology", "sustainable farming"). Must be descriptive enough to capture the semantic context.
- `authors_limit` (required): Maximum number of contributors to return.  
- `observer` (optional): Hive account name with blacklists to filter results. When provided, authors in the observer's blacklist will be excluded. Leave empty to disable filtering.

**Example:**
``` bash
curl -X 'GET' \
  'https://localhost/hivesense-api/thematiccontributors?thematic=cryptocurrency%20mining&authors_limit=10' \
  -H 'accept: application/json'
```

