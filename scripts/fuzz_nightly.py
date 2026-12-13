#!/usr/bin/env python3
# Ported from vercel-labs/fx scripts/fuzz_nightly.py (Apache-2.0).
# `display`, `show_error`, and `INVISIBLE_LAYOUT` are copied verbatim from
# fx's import-path rule module (see THIRD_PARTY_NOTICES.md); `run_child` and
# `time_limit_option` replace fx's child-process helpers, so this script is
# self-contained and runs as `python3 scripts/fuzz_nightly.py`.
"""Fuzzing driver for `task fuzz`, `task fuzz:long`, and nightly CI.

`matrix` prints the job matrix from `tests/fuzz/targets.json`.

`run` builds one target's instrumented test binary with a single iteration,
then fuzzes it in rounds of `zig build fuzz --fuzz=<iterations>` until its
time budget is spent. Zig keeps the fuzzer's corpus in `.zig-cache/f/`
between rounds, so each round continues where the last one stopped. The
build has its own timeout, so a round that outlives its timeout is a hang
rather than a slow build or an exhausted budget. When a round fails, `run` recovers the failing input,
confirms it by replaying it as a saved input of the target, and writes it to
the output folder with the log and `result.json`.

`report` opens the target's GitHub issue, or comments on it when one is
already open.

`short` runs every target once with at most SHORT_ITERATIONS iterations and a
SHORT_TIMEOUT_SECONDS search, and fails on the first target that does not end
cleanly. `long` searches every target for LONG_TIMEOUT_SECONDS; running out of
time is success there, and only a failing test fails it. A confirmed failing
input is written under `zig-out/fuzz/<target>/` with a `task fuzz:repro` line.

Two Zig 0.17 behaviors shape this script. `zig build --fuzz` exits 0 even
when it finds a failure, so a round is judged by its `error: test` line. The
input it copies to `.zig-cache/f/crash` can be empty, so the inputs are also
read from the fuzzer's `in<N>` files.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import math
import os
import pathlib
import re
import signal
import struct
import subprocess
import sys
import time
from collections.abc import Callable, Sequence


REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
REGISTRY_PATH = pathlib.PurePosixPath("tests/fuzz/targets.json")
CORPUS_PATH = pathlib.PurePosixPath("tests/fuzz/corpus")

# Zig 0.17 `std.Build.abi.fuzz.MmapInputHeader`, little-endian: pc_digest
# (u64), instance_id (u32), test_i (u32), len (u32). The input follows it.
INPUT_HEADER = struct.Struct("<QIII")
# Zig 0.17 `std.Build.abi.fuzz.SeenPcsHeader`, at the start of each coverage
# file in the cache's `v` folder: n_runs, unique_runs, and pcs_len, each a
# usize, little-endian on the 64-bit hosts that fuzz. The test process adds
# one to n_runs for each run of the fuzz test (`lib/fuzzer.zig` `Fuzzer.run`).
COVERAGE_HEADER = struct.Struct("<QQQ")
INPUT_FILE_NAME = re.compile(r"in[0-9a-f]+")

DEFAULT_BUDGET_SECONDS = 20 * 60
SHORT_ITERATIONS = 20000
# A limit for hangs, not for speed: a hosted macOS runner has needed 51 seconds for a
# target that takes 4 on Linux.
SHORT_TIMEOUT_SECONDS = 3 * 60
LONG_ITERATIONS = 10**12
LONG_TIMEOUT_SECONDS = 30 * 60
SWEEP_OUT_PATH = pathlib.PurePosixPath("zig-out/fuzz")
# Compiling the instrumented test binary has taken up to about seven minutes
# on a hosted runner, so it gets its own limit instead of a round's.
DEFAULT_BUILD_TIMEOUT_SECONDS = 15 * 60
DEFAULT_ROUND_TIMEOUT_SECONDS = 10 * 60
DEFAULT_REPLAY_TIMEOUT_SECONDS = 10 * 60
# How long one `gh` call may take, so a network that does not answer fails the
# report instead of the job's own time limit.
GH_SECONDS = 2 * 60

STATUS_OK = "ok"
STATUS_FAILURE = "failure"
STATUS_HANG = "hang"
STATUS_BUILD_ERROR = "build-error"
STATUS_MISSING_TEST = "missing-test"

# The lines of the report `zig build fuzz --fuzz=N` prints at its end: its
# header, then one entry for each fuzz test it heard from.
REPORT_HEADER = "======= FUZZING REPORT ======="
REPORT_ENTRY = 'Fuzz test: "'


class FuzzNightlyError(Exception):
    pass


def show_error(program: str, error: object) -> None:
    """Prints `program: error` on stderr, the error's text made safe as
    `display` makes it, since an error names outside text, such as a path."""
    print(f"{program}: {display(str(error))}", file=sys.stderr)


# Characters that change how a terminal lays out the text around them
# without showing themselves: the bidirectional marks, embeddings, overrides
# and isolates, which can make a name read as another, and the line and
# paragraph separators. They are written as \\uNNNN.
INVISIBLE_LAYOUT = frozenset((0x061C, 0x200E, 0x200F, *range(0x202A, 0x202F), *range(0x2066, 0x206A), 0x2028, 0x2029))


def display(text: str) -> str:
    """`text` made safe to print to a terminal: a decoded import path and a
    path from the repository are outside text, so their control bytes and the
    bytes that are not UTF-8 are written as \\xNN, and the characters that
    change the layout around them (INVISIBLE_LAYOUT) as \\uNNNN, so they
    cannot drive it or make it show other text. This is
    the rule of `display` in `.fx/skills/zig/scripts/zig_source.py`."""
    out = []
    for ch in text:
        o = ord(ch)
        if 0xDC80 <= o <= 0xDCFF:
            out.append(f"\\x{o - 0xDC00:02x}")
        elif o < 0x20 or 0x7F <= o < 0xA0:
            out.append(f"\\x{o:02x}")
        elif o in INVISIBLE_LAYOUT:
            out.append(f"\\u{o:04x}")
        else:
            out.append(ch)
    return "".join(out)


def time_limit_option(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"not a number of seconds: {text!r}") from None
    if not math.isfinite(value) or value <= 0:
        raise argparse.ArgumentTypeError(f"a time limit must be some seconds, not {text!r}")
    return value


def run_child(command, *, timeout_s, cwd=None, input=None, merge_stderr=False, check=False):
    proc = subprocess.Popen(
        list(command), cwd=cwd, start_new_session=True, text=True, errors="replace",
        stdin=subprocess.PIPE if input is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT if merge_stderr else subprocess.PIPE,
    )
    try:
        out, err = proc.communicate(input=input, timeout=timeout_s)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        out, err = proc.communicate()
        raise subprocess.TimeoutExpired(command, timeout_s, output=out, stderr=err) from None
    except BaseException:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        raise
    if check and proc.returncode != 0:
        raise subprocess.CalledProcessError(proc.returncode, command, out, err)
    return subprocess.CompletedProcess(command, proc.returncode, out, err)


@dataclasses.dataclass(frozen=True)
class Target:
    name: str
    module: str
    test: str
    iterations: int


@dataclasses.dataclass(frozen=True)
class Outcome:
    """What one `zig build` invocation printed. `returncode` is None when the
    invocation ran past its timeout and was killed."""

    output: str
    returncode: int | None


Runner = Callable[[Sequence[str], pathlib.Path, float], Outcome]


def load_targets(root: pathlib.Path = REPO_ROOT) -> list[Target]:
    data = json.loads((root / REGISTRY_PATH).read_text())
    targets = [
        Target(
            name=entry["name"],
            module=entry["module"],
            test=entry["test"],
            iterations=int(entry["iterations"]),
        )
        for entry in data["targets"]
    ]
    names = [target.name for target in targets]
    if len(set(names)) != len(names):
        raise FuzzNightlyError(f"{REGISTRY_PATH} lists a target twice")
    for target in targets:
        if target.iterations <= 0:
            raise FuzzNightlyError(f"{target.name}: iterations must be positive")
    return targets


def find_target(targets: Sequence[Target], name: str) -> Target:
    for target in targets:
        if target.name == name:
            return target
    raise FuzzNightlyError(f"unknown fuzz target {name!r}; see {REGISTRY_PATH}")


def matrix_names(targets: Sequence[Target], only: str = "") -> list[str]:
    if only:
        return [find_target(targets, only).name]
    return [target.name for target in targets]


def fuzz_command(name: str, iterations: int | None) -> list[str]:
    """`zig build fuzz` for one target. Without iterations it only replays the
    target's saved inputs."""
    command = ["zig", "build", "fuzz", f"-Dfuzz-target={name}"]
    if iterations is not None:
        command.append(f"--fuzz={iterations}")
    return command


def run_process(command: Sequence[str], cwd: pathlib.Path, timeout: float) -> Outcome:
    """Runs `command` in its own process group, so a timeout, Ctrl-C, or
    SIGTERM also stops the fuzzer processes the build runner started."""
    try:
        done = run_child(list(command), timeout_s=timeout, cwd=cwd, merge_stderr=True)
    except subprocess.TimeoutExpired as late:
        return Outcome(late.output or "", None)
    except OSError as error:
        # A tool that cannot start, such as one whose interpreter is missing,
        # fails the run with the reason, not a traceback.
        raise FuzzNightlyError(f"cannot run {command[0]}: {error.strerror or error}") from None
    return Outcome(done.stdout, done.returncode)


def classify(outcome: Outcome, test: str, *, ran: bool) -> str:
    """How one `zig build fuzz` run of `test` ended. A run that exits 0 found
    no failure. It is a clean run only when the test ran, which `ran` says
    (`fuzz_run` reads it from the coverage files' run counts), and its report
    names the test or has no entry at all; else it is missing-test.

    A test that skips in fuzz mode, such as with `error.SkipZigTest`, runs
    nothing, but its report still names it. A report with no entry at all
    comes from Zig 0.17's build runner (`lib/compiler/Maker/Step/Run.zig`,
    `FuzzTestRunner.listen`), which stops reading the test process once its
    stderr ends, so the message that names the test can be left unread when
    the process exits right after it sends it, as a one-iteration run can."""
    if outcome.returncode is None:
        return STATUS_HANG
    lines = outcome.output.splitlines()
    if any(line.startswith("error: test '") for line in lines):
        return STATUS_FAILURE
    if outcome.returncode != 0:
        return STATUS_BUILD_ERROR
    if not ran:
        return STATUS_MISSING_TEST
    entries = [line for line in lines if line.startswith(REPORT_ENTRY)]
    if any(test in line for line in entries):
        return STATUS_OK
    if not entries and REPORT_HEADER in lines:
        return STATUS_OK
    return STATUS_MISSING_TEST


def _local_cache(root: pathlib.Path) -> pathlib.Path:
    """The local cache of `zig build` run in `root`: ZIG_LOCAL_CACHE_DIR,
    read from `root` when it is relative, as the build reads it, or else
    `root/.zig-cache`. Set but empty, it names `root` itself, as for the
    build, which uses it whenever it is set."""
    folder = os.environ.get("ZIG_LOCAL_CACHE_DIR")
    return root / folder if folder is not None else root / ".zig-cache"


def run_counts(cache: pathlib.Path) -> dict[str, int]:
    """The run count of each coverage file in `cache`'s `v` folder, by name."""
    counts: dict[str, int] = {}
    folder = cache / "v"
    if not folder.is_dir():
        return counts
    for path in folder.iterdir():
        if not path.is_file():
            continue
        with path.open("rb") as file:
            header = file.read(COVERAGE_HEADER.size)
        if len(header) == COVERAGE_HEADER.size:
            counts[path.name] = COVERAGE_HEADER.unpack(header)[0]
    return counts


def fuzz_run(
    target: Target,
    root: pathlib.Path,
    iterations: int,
    timeout: float,
    runner: Runner,
) -> tuple[str, Outcome]:
    """Runs `zig build fuzz` on `target` and classifies how it ended. The
    test ran when a coverage file's run count grew while it ran: the test
    process writes that count, and the build runner can lose its report."""
    cache = _local_cache(root)
    before = run_counts(cache)
    outcome = runner(fuzz_command(target.name, iterations), root, timeout)
    ran = any(count > before.get(name, 0) for name, count in run_counts(cache).items())
    return classify(outcome, target.test, ran=ran), outcome


def clear_fuzzer_inputs(cache: pathlib.Path) -> None:
    """Removes inputs left by earlier runs, keeping the fuzzer's corpus."""
    inputs = cache / "f"
    if not inputs.is_dir():
        return
    for path in inputs.iterdir():
        if path.is_file() and (path.name == "crash" or INPUT_FILE_NAME.fullmatch(path.name)):
            path.unlink()


def recover_inputs(cache: pathlib.Path) -> list[bytes]:
    """Every input the fuzzer was running when it stopped, without duplicates,
    starting with the one the build runner saved when it is not empty."""
    inputs_dir = cache / "f"
    found: list[bytes] = []
    crash = inputs_dir / "crash"
    if crash.is_file() and crash.stat().st_size > 0:
        found.append(crash.read_bytes())
    if inputs_dir.is_dir():
        for path in sorted(inputs_dir.iterdir()):
            if not path.is_file() or not INPUT_FILE_NAME.fullmatch(path.name):
                continue
            data = path.read_bytes()
            if len(data) < INPUT_HEADER.size:
                continue
            length = INPUT_HEADER.unpack_from(data)[3]
            payload = data[INPUT_HEADER.size : INPUT_HEADER.size + length]
            if len(payload) == length:
                found.append(payload)
    unique: list[bytes] = []
    for data in found:
        if data not in unique:
            unique.append(data)
    return unique


def input_digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:12]


def confirm_reproducer(
    target: Target,
    root: pathlib.Path,
    candidates: Sequence[bytes],
    timeout: float,
    runner: Runner,
) -> bytes | None:
    """Replays each candidate as a saved input of the target and returns the
    first one that fails or hangs. Returns None when the target's replay
    already fails without a candidate, since no candidate can then be blamed."""
    if not candidates:
        return None
    if runner(fuzz_command(target.name, None), root, timeout).returncode != 0:
        return None
    folder = root / CORPUS_PATH / target.name
    # Deepest first, so the cleanup below can remove each one once it is empty.
    created = [path for path in (folder, *folder.parents) if path.is_relative_to(root) and not path.exists()]
    folder.mkdir(parents=True, exist_ok=True)
    try:
        for data in candidates:
            path = folder / f"nightly-{input_digest(data)}"
            path.write_bytes(data)
            try:
                outcome = runner(fuzz_command(target.name, None), root, timeout)
            finally:
                path.unlink()
            if outcome.returncode != 0:
                return data
    finally:
        for path in created:
            if path.is_dir() and not any(path.iterdir()):
                path.rmdir()
    return None


def fuzz_target(
    target: Target,
    root: pathlib.Path,
    out_dir: pathlib.Path,
    *,
    budget: float = DEFAULT_BUDGET_SECONDS,
    build_timeout: float = DEFAULT_BUILD_TIMEOUT_SECONDS,
    round_timeout: float = DEFAULT_ROUND_TIMEOUT_SECONDS,
    replay_timeout: float = DEFAULT_REPLAY_TIMEOUT_SECONDS,
    runner: Runner = run_process,
    clock: Callable[[], float] = time.monotonic,
) -> dict:
    """Builds `target`, then fuzzes it until the budget is spent or a round
    does not end cleanly, then writes `fuzz.log`, `result.json`, and any
    confirmed reproducer to `out_dir`. Returns the result."""
    out_dir.mkdir(parents=True, exist_ok=True)
    cache = _local_cache(root)
    clear_fuzzer_inputs(cache)
    deadline = clock() + budget
    log: list[str] = []
    rounds = 0
    # One iteration compiles the binary that every round reuses. A build that
    # runs out of time has not started fuzzing, so it is not a hang.
    status, outcome = fuzz_run(target, root, 1, build_timeout, runner)
    if status == STATUS_HANG:
        status = STATUS_BUILD_ERROR
    log.append(f"=== build: {status} ===\n{outcome.output}")
    print(f"{target.name}: build: {status}", flush=True)
    while status == STATUS_OK:
        status, outcome = fuzz_run(target, root, target.iterations, round_timeout, runner)
        rounds += 1
        log.append(f"=== round {rounds}: {status} ===\n{outcome.output}")
        print(f"{target.name}: round {rounds}: {status}", flush=True)
        if clock() >= deadline:
            break
    (out_dir / "fuzz.log").write_text("\n".join(log))

    result: dict = {
        "target": target.name,
        "test": target.test,
        "status": status,
        "rounds": rounds,
        "round_timeout_seconds": round_timeout,
        "reproducer": None,
    }
    if status in (STATUS_FAILURE, STATUS_HANG):
        reproducer = confirm_reproducer(
            target, root, recover_inputs(cache), replay_timeout, runner
        )
        if reproducer is not None:
            name = f"{target.name}-{input_digest(reproducer)}"
            (out_dir / name).write_bytes(reproducer)
            result["reproducer"] = name
    (out_dir / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return result


def issue_title(name: str) -> str:
    return f"Nightly fuzz failure: {name}"


def issue_body(result: dict, run_url: str, commit: str) -> str:
    name = result["target"]
    status = result["status"]
    what = {
        STATUS_FAILURE: f"found an input that fails `{result['test']}`",
        STATUS_HANG: (
            f"found an input that hangs `{result['test']}`: a round ran past "
            f"{int(result.get('round_timeout_seconds', 0))} seconds"
        ),
        STATUS_BUILD_ERROR: "could not build or start the fuzz target",
        STATUS_MISSING_TEST: (
            f"ran no fuzz test named `{result['test']}`, so the entry in "
            f"`{REGISTRY_PATH}` no longer matches a test"
        ),
    }.get(status, "failed before it started fuzzing")
    lines = [
        f"Nightly fuzzing of `{name}` {what}.",
        "",
        f"- Run: {run_url}",
        f"- Commit: `{commit}`",
        f"- Rounds: {result['rounds']}",
    ]
    if result.get("unreadable"):
        lines.append("- Result: `result.json` in the artifact could not be read, so the run is reported as one that did not start.")
    reproducer = result.get("reproducer")
    if reproducer:
        lines += [
            f"- Reproducer: `{reproducer}` in the `fuzz-{name}` artifact",
            "",
            "To reproduce:",
            "",
            f"1. Download the `fuzz-{name}` artifact from the run.",
            f"2. Copy `{reproducer}` into `{CORPUS_PATH}/{name}/`.",
            f"3. Run `zig build fuzz -Dfuzz-target={name}`. It builds in Debug, which adds allocation stack traces to leak reports.",
            "4. Fix the bug and keep the file in the fix PR, so `zig build test` replays it on every PR.",
        ]
    elif status in (STATUS_FAILURE, STATUS_HANG):
        lines += [
            "- Reproducer: none of the recovered inputs reproduced it on replay. `fuzz.log` in the artifact has the failure.",
        ]
    elif status == "setup" and not result.get("unreadable"):
        # The run stopped before it wrote result.json; fuzz.log may or may not
        # be there, but the workflow run's log has the output either way.
        lines += ["", "The run wrote no `result.json`; the workflow run's log has the output."]
    else:
        lines += ["", "`fuzz.log` in the artifact has the output."]
    return "\n".join(lines) + "\n"


def read_result(out_dir: pathlib.Path, target: str) -> dict:
    """The run's `result.json`, or, when the run wrote none or one that
    `issue_body` cannot read, the result of a run that did not start."""
    not_started = {"target": target, "test": "", "status": "setup", "rounds": 0, "reproducer": None}
    path = out_dir / "result.json"
    if not path.is_file():
        return not_started
    try:
        result = json.loads(path.read_bytes())
    except (OSError, ValueError):
        # A file that cannot be read, or not JSON, such as a file cut short
        # or bytes that are not UTF-8.
        result = None
    if not _is_result(result):
        return {**not_started, "unreadable": True}
    return result


def _is_result(value: object) -> bool:
    """Whether `value` holds each field `issue_body` reads, with the type
    `fuzz_target` writes."""
    if not isinstance(value, dict):
        return False
    rounds = value.get("rounds")
    timeout = value.get("round_timeout_seconds", 0)
    reproducer = value.get("reproducer")
    return (
        all(isinstance(value.get(field), str) for field in ("target", "test", "status"))
        # JSON's true and false load as bool, which isinstance counts as int.
        and isinstance(rounds, int)
        and not isinstance(rounds, bool)
        # JSON can hold NaN and Infinity, which int() refuses.
        and isinstance(timeout, (int, float))
        and not isinstance(timeout, bool)
        and math.isfinite(timeout)
        and (reproducer is None or isinstance(reproducer, str))
    )


GhRunner = Callable[[Sequence[str], str | None], str]


def run_gh(args: Sequence[str], stdin: str | None) -> str:
    try:
        completed = run_child(["gh", *args], timeout_s=GH_SECONDS, input=stdin, check=True)
    except subprocess.TimeoutExpired:
        raise FuzzNightlyError(f"gh {args[0]} did not finish in {GH_SECONDS} s") from None
    except OSError as error:
        raise FuzzNightlyError(f"cannot run gh {args[0]}: {error.strerror or error}") from None
    except subprocess.CalledProcessError as error:
        # main prints it through show_error, which makes gh's words safe.
        reason = (error.stderr or "").strip()
        raise FuzzNightlyError(f"gh {args[0]} failed with status {error.returncode}" + (f": {reason}" if reason else "")) from None
    return completed.stdout


def report(
    result: dict,
    *,
    repo: str,
    run_url: str,
    commit: str,
    gh: GhRunner = run_gh,
) -> str:
    """Comments on the target's open issue, or opens one. Returns the action.
    A run that passed has nothing to report, so it touches no issue."""
    if result["status"] == STATUS_OK:
        return "nothing to report: the run passed"
    title = issue_title(result["target"])
    body = issue_body(result, run_url, commit)
    listed = gh(
        [
            "issue", "list", "--repo", repo, "--state", "open",
            "--search", f'"{title}" in:title', "--json", "number,title", "--limit", "100",
        ],
        None,
    )
    for issue in json.loads(listed or "[]"):
        if issue["title"] == title:
            gh(["issue", "comment", str(issue["number"]), "--repo", repo, "--body-file", "-"], body)
            return f"commented on #{issue['number']}"
    gh(["issue", "create", "--repo", repo, "--title", title, "--body-file", "-"], body)
    return "opened an issue"


def has_failure_line(output: str) -> bool:
    return any(line.startswith("error: test '") for line in output.splitlines())


def sweep(
    targets: Sequence[Target],
    root: pathlib.Path,
    out_root: pathlib.Path,
    *,
    iterations: Callable[[Target], int],
    timeout: float,
    timeout_is_success: bool,
    build_timeout: float = DEFAULT_BUILD_TIMEOUT_SECONDS,
    replay_timeout: float = DEFAULT_REPLAY_TIMEOUT_SECONDS,
    runner: Runner = run_process,
) -> int:
    """Builds and searches each target once, in registry order. Returns 1 at
    the first target that does not end cleanly, after writing its confirmed
    failing input to `out_root/<target>/`; returns 0 when every target passes.
    With `timeout_is_success`, a search that runs out of time without a
    failing test passes."""
    if not targets:
        print("no fuzz targets registered", flush=True)
        return 0
    cache = _local_cache(root)
    for target in targets:
        clear_fuzzer_inputs(cache)
        # One iteration compiles the binary the search reuses, under its own
        # limit, so the search's timeout measures fuzzing alone.
        status, outcome = fuzz_run(target, root, 1, build_timeout, runner)
        if status == STATUS_HANG:
            status = STATUS_BUILD_ERROR
        if status == STATUS_OK:
            status, outcome = fuzz_run(target, root, iterations(target), timeout, runner)
            if status == STATUS_HANG and has_failure_line(outcome.output):
                status = STATUS_FAILURE
            if status == STATUS_HANG and timeout_is_success:
                status = STATUS_OK
        print(f"{display(target.name)}: {status}", flush=True)
        if status == STATUS_OK:
            continue
        sys.stdout.write(outcome.output)
        if outcome.output and not outcome.output.endswith("\n"):
            sys.stdout.write("\n")
        if status in (STATUS_FAILURE, STATUS_HANG):
            reproducer = confirm_reproducer(target, root, recover_inputs(cache), replay_timeout, runner)
            if reproducer is not None:
                out_dir = out_root / target.name
                out_dir.mkdir(parents=True, exist_ok=True)
                path = out_dir / f"{target.name}-{input_digest(reproducer)}"
                path.write_bytes(reproducer)
                shown = path.relative_to(root) if path.is_relative_to(root) else path
                print(f"reproduce: task fuzz:repro -- {display(target.name)} {display(str(shown))}", flush=True)
            else:
                print(f"{display(target.name)}: no recovered input reproduced the failure on replay", flush=True)
        return 1
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="scripts/fuzz_nightly.py")
    commands = parser.add_subparsers(dest="command", required=True)

    matrix = commands.add_parser("matrix", help="print the job matrix as a GitHub output line")
    matrix.add_argument("--only", default="", help="limit the matrix to one target")

    run = commands.add_parser("run", help="fuzz one target")
    run.add_argument("--target", required=True)
    run.add_argument("--out", required=True, type=pathlib.Path)
    run.add_argument("--budget-seconds", type=time_limit_option, default=DEFAULT_BUDGET_SECONDS)
    run.add_argument("--round-timeout-seconds", type=time_limit_option, default=DEFAULT_ROUND_TIMEOUT_SECONDS)

    report_parser = commands.add_parser("report", help="open or update the target's issue")
    report_parser.add_argument("--target", required=True)
    report_parser.add_argument("--out", required=True, type=pathlib.Path)
    report_parser.add_argument("--repo", required=True)
    report_parser.add_argument("--run-url", required=True)
    report_parser.add_argument("--commit", required=True)

    commands.add_parser("short", help=f"search every target for at most {SHORT_ITERATIONS} iterations")
    commands.add_parser("long", help=f"search every target for {LONG_TIMEOUT_SECONDS // 60} minutes")

    args = parser.parse_args(argv)
    try:
        if args.command == "matrix":
            names = matrix_names(load_targets(), args.only)
            print(f"targets={json.dumps(names)}")
            return 0
        if args.command == "short":
            return sweep(
                load_targets(),
                REPO_ROOT,
                REPO_ROOT / SWEEP_OUT_PATH,
                iterations=lambda target: min(target.iterations, SHORT_ITERATIONS),
                timeout=SHORT_TIMEOUT_SECONDS,
                timeout_is_success=False,
            )
        if args.command == "long":
            return sweep(
                load_targets(),
                REPO_ROOT,
                REPO_ROOT / SWEEP_OUT_PATH,
                iterations=lambda target: LONG_ITERATIONS,
                timeout=LONG_TIMEOUT_SECONDS,
                timeout_is_success=True,
            )
        if args.command == "run":
            target = find_target(load_targets(), args.target)
            result = fuzz_target(
                target,
                REPO_ROOT,
                args.out,
                budget=args.budget_seconds,
                round_timeout=args.round_timeout_seconds,
            )
            return 0 if result["status"] == STATUS_OK else 1
        result = read_result(args.out, args.target)
        print(report(result, repo=args.repo, run_url=args.run_url, commit=args.commit))
        return 0
    except FuzzNightlyError as error:
        show_error("error", error)
        return 2


if __name__ == "__main__":
    sys.exit(main())
