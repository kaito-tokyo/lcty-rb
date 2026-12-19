<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# lcty-rb

A personal chat web UI for [llama.cpp](https://github.com/ggml-org/llama.cpp)'s `llama-server`, served by a small
Ruby server on your own machine. Conversations are plain HTML files you can open, back up and keep.

- Chat with a local model; undo, regenerate and fork from any message.
- Search every conversation from the sidebar: keywords and semantic search (EmbeddingGemma 2), merged.
- Tags carry a system prompt and a memory; the model can propose memory items from a conversation.

## Requirements

- Ruby 4.0 first on `PATH` (on macOS, Homebrew's `ruby@4.0`: `/opt/homebrew/opt/ruby@4.0/bin`) with Bundler, and the
  libraries of the `Gemfile` (WEBrick, SQLite3, Nokogiri) installed by `bundle install`. The code keeps to Ruby 2.6,
  so macOS's own `/usr/bin/ruby`, which has those libraries already, still runs it without Bundler (`/usr/bin/ruby
  lcty.rb`); it is tested in CI, but is no longer the Ruby lcty-rb is set up for.
- `llama-server` from the latest llama.cpp release on `PATH`, for the chat model and the embedding model.
- A current browser (Chrome or Safari).

## Run

Start the chat model (router mode: the models of `llm-backend/llama-cpp.ini`, on port 9931):

```bash
llm-backend/run-llama-cpp.sh
```

Install the libraries once (again after the `Gemfile` changes):

```bash
bundle install
```

Start the server and open http://127.0.0.1:45280/:

```bash
bundle exec ruby lcty.rb
```

The browser talks to the chat model's `llama-server` directly; the Ruby server serves the pages and keeps the
conversations, the tags and the search index. For semantic search it starts a `llama-server` of its own with the
embedding model (downloaded at the first start) and embeds every message in the background.

The dev container `.devcontainer/ruby-4.0.10` gives the same Ruby and libraries (`ruby:4.0.10` with `Gemfile.lock`,
installed into its image; rebuild it after changing the `Gemfile`), and `.devcontainer/ruby-2.6.10` the Ruby and
libraries of macOS's `/usr/bin/ruby` (`ruby:2.6.10` with nokogiri 1.13.8, sqlite3 1.3.13 and webrick 1.9.1, installed
by its `Dockerfile`). Run `ruby lcty.rb` in either; port 45280 is forwarded. Their data directory
(`~/.local/share/tokyo.kaito.lcty-rb/Data`) is the volume `lcty-rb-data`, so it outlives a rebuild.

## Settings

- Server:
  - `LCTY_DATA_DIR` (an environment variable) says where the data directory is (default
    `~/Library/Application Support/tokyo.kaito.lcty-rb/Data` on macOS, `$XDG_DATA_HOME/tokyo.kaito.lcty-rb/Data`,
    that is `~/.local/share/…` by default, on Linux).
  - The port is the environment variable `LCTY_PORT`, else `PORT`. Without either the server takes the first free
    port from 45280 to 45379 and prints it.
  - The other settings are options of `lcty.rb` (`bundle exec ruby lcty.rb --help` lists them), written one per line in
    `server_settings.txt` of the data directory, read when the server starts:

    ```
    # lcty-rb
    --bind-ip=127.0.0.1
    --bind-ip=192.168.1.10
    --base-url=/
    --allowed-origin=http://127.0.0.1:45280
    --allowed-origin=http://192.168.1.10:45280
    --allowed-origin=http://umireon-macbook-pro-2021.local:45280
    ```

    - `--bind-ip`: an IP address to listen on, once per address, all at one port (default 127.0.0.1 only).
    - `--base-url`: the path the site is served under (default `/`).
    - `--allowed-origin`: an origin whose pages may use `/v1/rpc`, once per origin. Add the URL you open the site with
      when it is not one of the addresses listened on or `localhost` (a `.local` name, say, or the name of a reverse
      proxy): the server answers no other host (421) and takes no write from another origin (403), and logs the Host
      or the Origin it refused.
    - For a quick start the environment variables `LCTY_BIND_IP`, `LCTY_BASE_URL` and `LCTY_ALLOWED_ORIGIN` override
      the file with one value each (several addresses or origins go in the file or on the command line), and the
      command line overrides both. `LCTY_DATA_DIR` is an environment variable only.
  - Authentication: give a user with `--basic-auth` and every request needs one of the users (HTTP Basic).
    `tools/hash_password.rb` asks for the password (15 characters or more) and prints the line, to add to
    `server_settings.txt`:

    ```bash
    bundle exec ruby tools/hash_password.rb alice >> "$HOME/Library/Application Support/tokyo.kaito.lcty-rb/Data/server_settings.txt"
    ```

    Basic sends the password itself; from outside the machine, put HTTPS in front of the server (a reverse proxy). A
    `.htdigest` of an older version stops the server: give its users with `--basic-auth`, then remove it.
  - What the server guards against (LCTYSP-0016): it answers only the hosts it is reached by, takes writes only from
    its own pages, and sends every response with a Content Security Policy and the other protective headers. What
    needs HTTPS is the reverse proxy's: `Strict-Transport-Security` (for example `max-age=63072000; includeSubDomains`)
    and TLS itself. With nginx, an `add_header` in a `location` block drops those of the `server` block, so give the
    header in the block that proxies lcty-rb.
  - Semantic search (LCTYSP-0019): lcty.rb starts a `llama-server` of its own for the embedding model, on a UNIX
    socket, and embeds every message (of conversations in the `lcty-msg` format, below) in the background.
    - `--llama-server=PATH`: the `llama-server` to start (default `llama-server`, from `PATH`).
    - `--embedding-hf-repo=REPO:TAG`: the model, as `--hf-repo` of llama-server (default
      `ggml-org/embeddinggemma-2-GGUF:Q8_0`).
    - `--no-embedding`: start no embedding server. A `llama-server` that cannot be started is not an error either:
      the server logs why and goes on without it. The child's own output goes to `_llama-server.log`.
- Everything else (the `llama-server` URL, API key, model names) is set in the settings dialog (the ⚙︎ button in the sidebar) and stored in the
  browser. The default API key is `<hostname>-<user>`, the same as `run-llama-cpp.sh` uses.

## Data

Everything is in the data directory, `~/Library/Application Support/tokyo.kaito.lcty-rb/Data/` by default on macOS
(`LCTY_DATA_DIR`; see Settings for Linux):

- `c/<id>.html`: one file per conversation. Opened through the server (`/c/<id>.html`) it shows as the conversation.
- `t/<name>.html`: one file per tag (its name, its place in the order, prompt and memory); the order is changed on `/t/`.
- `lcty_t.sqlite`: the current tags of conversations, one row per tag and conversation (an older version's `tags.sqlite` is
  renamed to it when the server starts). Tag definitions and memory kept there by an older version are dropped when it
  starts (they are not converted; define the tags again).
- `lcty_c.sqlite`: the timings, usage and client of the replies of conversations in the new format (`lcty-msg`),
  written by the server and by `tools/convert.rb` (below).
- `c-former/`: every conversation file as it was before `tools/convert.rb` converted it.
- `lcty_fuzzy_search.eg2_264.dat` and `.idx`: the vectors of semantic search, which the server makes of every message
  (LCTYSP-0019). They are derived, but making them again embeds every message, so they are kept. A start drops the
  rows of messages that went away by writing `.dat.new` and `.idx.new` and renaming them into place. The
  `lcty_fuzzy_search.sqlite` of an older version, whose vectors the browser made, is not read any more and can be
  deleted. `lcty_embedding.pid` names the server's `llama-server` while it runs.
- Files starting with `_` are derived (the search index) and are made anew at every start.

Back up everything that does not start with `_`:

```bash
rsync -a --exclude='_*' "$HOME/Library/Application Support/tokyo.kaito.lcty-rb/Data/" backup/
```

### Converting the conversation files

The conversations are moving to the format of LCTYSP-0013 (`lcty-msg`), which `/v1/rpc` writes. `tools/convert.rb`
converts the files of `c/` once, with the server stopped. It is never run at startup. The pages write only files in
the new format and show the others read-only, so run it once after updating. Back up the data directory first
(above), then:

```bash
bundle exec ruby tools/convert.rb
```

The tools are scripts of `tools/`, run on their own; `lcty.rb` only starts the server. Each file is copied to
`c-former/` before it is replaced. A file that is converted already is left as it is, so
running it again converts only the rest. Replies that were not completed are dropped. A file with a reply that has no
HTML rendered by the page (an older version) is not converted and stays read-only, since only the browser renders
Markdown.

## Tests

The frontend unit tests that need no browser run in Node.js (26 or later, for its Web Workers) with its test runner,
`node:test`; the other frontend tests run in Chromium, WebKit and Firefox with [Playwright](https://playwright.dev/).
Node.js is needed for them only; the server itself needs only the libraries of the `Gemfile`. The backend tests run on
the server's Ruby with Minitest (in the `Gemfile`; Ruby 2.6 bundles it).

- **Frontend unit tests** (`tests/unit/`): one module of `public/` on its own, such as a worker or a function. Their
  behaviour is written as Gherkin features, `docs/specs/LCTYSP-1xxx_*.feature`, and each feature is tested by one test
  per Scenario, with the Scenario's title and its lines as the test's steps: in Node.js (a `.test.js` here) when the
  module needs no browser, or else on an empty page in the browsers (a `.spec.js`); a feature may have both
  ([LCTYSP-1000](docs/specs/LCTYSP-1000_frontend-unit-tests.md) explains them).
- **Frontend UI tests** (`tests/ui/`): drive the pages. Their Gherkin features will be
  `docs/specs/LCTYSP-2xxx_*.feature`.
- **Backend unit tests** (`tests/backend/`): one part of the Ruby server (`lib/`) on its own. Like the frontend unit
  tests, their Gherkin features are `docs/specs/LCTYSP-3xxx_*.feature`, and each feature has a `_test.rb` here that has
  one test per Scenario, with the Scenario's title and its lines as the steps
  ([LCTYSP-3000](docs/specs/LCTYSP-3000_backend-unit-tests.md) explains them).

The backend unit tests need neither Node.js nor a running server (the HTTP tests start their own on a free port), and
they use a new, empty data directory in the temporary folder, removed afterwards (`LCTY_TEST_KEEP_DATA=1` keeps it):

```bash
bundle exec ruby tests/backend/run.rb
```

`npm run test:backend` does the same. Each test file runs in a process of its own, as many at a time as there are
CPUs (`LCTY_TEST_JOBS` to change it). For the frontend tests:

```bash
npm install
```

```bash
npm run test:ui:install
```

```bash
npm test
```

`npm test` runs the frontend unit and UI tests; `npm run test:unit` and `npm run test:ui` run one of the two. The unit
tests in Node.js need neither the server nor the browsers and take about a second: `npm run test:node` runs only them
(it also writes `test-results-node/scenarios.json`, which
`npm run check:scenarios -- --node test-results-node/scenarios.json` compares with the features). The browser tests
start their own servers (from port 45290, `LCTY_TEST_PORT` to change it) with empty data directories in the temporary folder, removed afterwards
(`LCTY_TEST_KEEP_DATA=1` keeps it). `llama-server` is not used: the browser's requests to it are answered by a fake in
`tests/ui/fixtures.js`, so your conversations and models are never touched. Run one browser with
`npm test -- --project='*-chromium'`, or watch the browser tests with `npm test -- --ui`. The unit tests run in
parallel. The UI tests of a browser share its server's data directory, so they run one at a time; each browser has a
server of its own (ports 45290, 45291 and 45292 for Chromium, WebKit and Firefox), so the browsers run side by side.
With `LCTY_TEST_SERVER_URL` the browsers share that one server, so they run one after another: Chromium, WebKit, then
Firefox.

`npm run check:biome` lints and checks the formatting (JavaScript, JSON and Markdown) with the Biome version pinned in
`package.json`, as CI does; `npx biome check --write` fixes the formatting. A bare `npx biome` without `npm install`
runs an unrelated npm package named `biome`.

CI runs on Linux. The unit tests in Node.js run on their own, without the server or the browsers
(`.github/workflows/node.yml`). The backend unit tests run inside each of the dev containers `.devcontainer/ruby-4.0.10`
and `.devcontainer/ruby-2.6.10`, started from its `devcontainer.json` with the Dev Container CLI
(`.github/workflows/backend.yml`; the commands are in LCTYSP-3000). For the frontend tests, the `compose.yml` of each dev
container runs the server on its own in the image of that dev container, and the tests are pointed at it with
`LCTY_TEST_SERVER_URL`; each browser and Ruby has a job of its own there, with a server of its own. To do the same by
hand (`--build` rebuilds the image when the `Gemfile` or the `Dockerfile` has changed; `ruby-2.6.10` for the other):

```bash
docker compose -f .devcontainer/ruby-4.0.10/compose.yml up --build --detach --wait
```

```bash
LCTY_TEST_SERVER_URL=http://127.0.0.1:45290 npm test
```

```bash
docker compose -f .devcontainer/ruby-4.0.10/compose.yml down
```

Its data directory is emptied whenever the container restarts (`docker compose -f .devcontainer/ruby-4.0.10/compose.yml restart`).

## Documentation

The design is in [docs/specs](docs/specs/README.md) (LCTYSP-0001 to LCTYSP-0011). Start with
[LCTYSP-0001 Architecture](docs/specs/LCTYSP-0001_architecture.md).

## License

[Apache-2.0](LICENSE)
