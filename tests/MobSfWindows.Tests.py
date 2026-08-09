import importlib.util
import json
import pathlib
import subprocess
import unittest
from unittest import mock


LAUNCHER_PATH = pathlib.Path(__file__).parents[1] / "tools" / "Invoke-MobSfScan.py"
SPEC = importlib.util.spec_from_file_location("invoke_mobsf_scan", LAUNCHER_PATH)
LAUNCHER = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(LAUNCHER)


class MobSfWindowsLauncherTests(unittest.TestCase):
    def test_semgrep_paths_are_chunked_and_results_are_merged(self) -> None:
        paths = [pathlib.Path("app/src/main") / (("segment" * 20) + f"-{index}.kt") for index in range(400)]
        payloads = [
            {"results": [{"check_id": "first"}], "errors": []},
            {"results": [{"check_id": "second"}], "errors": [{"message": "fixture"}]},
        ]

        def completed(command, **_kwargs):
            payload = payloads[completed.call_count] if completed.call_count < len(payloads) else {"results": [], "errors": []}
            completed.call_count += 1
            return subprocess.CompletedProcess(command, 0, json.dumps(payload), "")

        completed.call_count = 0
        with mock.patch.object(LAUNCHER.subprocess, "run", side_effect=completed) as run:
            result = LAUNCHER.invoke_semgrep_windows(paths, "rules.yml")

        self.assertGreater(run.call_count, 1)
        self.assertEqual(["first", "second"], [item["check_id"] for item in result["results"]])
        self.assertEqual([{"message": "fixture"}], result["errors"])
        for call in run.call_args_list:
            self.assertLessEqual(
                len(subprocess.list2cmdline(call.args[0])),
                LAUNCHER.WINDOWS_COMMAND_BUDGET,
            )


if __name__ == "__main__":
    unittest.main()
