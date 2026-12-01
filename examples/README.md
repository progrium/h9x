# Examples

Small apps to try h9x on: a Go web server, a Zig command-line tool, and a Python API. Each is an ordinary project with no h9x files in it. Railpack works out how to build and start it, and h9x builds and runs it on h9.

From the repository's root, with `h9x` on your `PATH`:

| Example | What it is | Try it |
| --- | --- | --- |
| [`go-http`](go-http) | An HTTP server, standard library only | `h9x run examples/go-http --listen 8080`, then `curl localhost:8080/info` |
| [`zig-cli`](zig-cli) | `wordfreq`, a word counter for files or stdin | `h9x run examples/zig-cli` |
| [`python-api`](python-api) | A to-do list API with FastAPI and uv | `h9x run examples/python-api --listen 8000`, then `curl localhost:8000/` |

The first build of each takes a few minutes: h9x fetches the toolchain and the dependencies, and builds the app's layers. A second `h9x run` with nothing changed rebuilds nothing. Change a line of the app's code and only its app layer is rebuilt.

## go-http

A server on `$PORT` (8080 by default) with three routes: `/` greets you (`/?name=you`), `/echo` returns your request as JSON, and `/info` shows the Go version, the OS and architecture, and the CPUs the machine has.

```sh
h9x run examples/go-http --listen 8080
curl 'localhost:8080/?name=h9x'
curl localhost:8080/info
```

## zig-cli

`wordfreq [-n N] [--sample] [FILE...]` counts the words in each FILE, or in stdin, and prints the most common ones. `--sample` counts a short poem built into the program. Its `railpack.json` sets the start command to `wordfreq --sample`, so that's what `h9x run` does. Give a command after `--` to run something else in the app's machine, or use `h9x shell` to work in the build stage, where the source and Zig are:

```sh
h9x run examples/zig-cli
echo "the cat and the hat" | h9x run examples/zig-cli -- ./zig-out/bin/wordfreq
h9x shell examples/zig-cli -- zig build test
h9x shell examples/zig-cli -- zig build run -- -n 5 build.zig
```

`h9x pack --exe` makes one executable of the app that runs with nothing installed. It carries h9 and the app's whole run stage, so it's about 200 MB. Its arguments follow the start command:

```sh
h9x pack examples/zig-cli --exe -o wordfreq
./wordfreq -n 3
```

## python-api

A to-do list kept in memory, served by uvicorn on `$PORT` (8000 by default). uv installs the locked dependencies (`uv.lock`) in the build.

```sh
h9x run examples/python-api --listen 8000
curl -X POST localhost:8000/todos -H 'content-type: application/json' -d '{"title": "try h9x"}'
curl localhost:8000/todos
curl -X POST localhost:8000/todos/1/done
```

FastAPI's docs page is at <http://localhost:8000/docs>.

## Tested

`zig build integration` builds and runs each of these, along with Railpack's own examples. `H9X_EXAMPLES_ONLY=go-http,zig-cli,python-api` limits it to these three.
