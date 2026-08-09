"""Run mobsfscan with its managed Semgrep dependency on Windows."""

import json
import os
import subprocess
import sys


WINDOWS_COMMAND_BUDGET = 24_000


def _semgrep_command(scan_rules: str) -> list[str]:
    return [
        "semgrep",
        "--metrics=off",
        "--no-rewrite-rule-ids",
        "--json",
        "-q",
        "--config",
        scan_rules,
    ]


def _chunk_paths(command: list[str], paths) -> list[list[str]]:
    batches: list[list[str]] = []
    current: list[str] = []
    for path in paths:
        value = path.as_posix()
        candidate = current + [value]
        if current and len(subprocess.list2cmdline(command + candidate)) > WINDOWS_COMMAND_BUDGET:
            batches.append(current)
            current = [value]
        else:
            current = candidate
        if len(subprocess.list2cmdline(command + current)) > WINDOWS_COMMAND_BUDGET:
            raise RuntimeError(f"MobSF scan path is too long for Windows: {value}")
    if current:
        batches.append(current)
    return batches


def invoke_semgrep_windows(paths, scan_rules: str) -> dict:
    command = _semgrep_command(scan_rules)
    merged = {"results": [], "errors": []}
    for batch in _chunk_paths(command, paths):
        completed = subprocess.run(
            command + batch,
            capture_output=True,
            text=True,
            check=False,
        )
        try:
            payload = json.loads(completed.stdout)
        except json.JSONDecodeError:
            detail = completed.stderr.strip() or completed.stdout.strip() or f"Semgrep exited {completed.returncode}"
            merged["errors"].append(detail)
            continue
        merged["results"].extend(payload.get("results") or [])
        merged["errors"].extend(payload.get("errors") or [])
    return merged


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit("Semgrep directory argument is required.")

    semgrep_dir = sys.argv.pop(1)
    os.environ["PATH"] = semgrep_dir + os.pathsep + os.environ.get("PATH", "")

    # libsast 3.1.6 disables Semgrep on Windows even though the pinned
    # Semgrep executable supports it. Keep the workaround local to this run.
    import libsast.core_sgrep.helpers as helpers

    helpers.platform.system = lambda: "Linux"
    helpers.invoke_semgrep = invoke_semgrep_windows

    from mobsfscan.__main__ import main as mobsfscan_main

    import libsast.core_sgrep.semantic_sgrep as semantic_sgrep

    semantic_sgrep.invoke_semgrep = invoke_semgrep_windows

    mobsfscan_main()


if __name__ == "__main__":
    main()
