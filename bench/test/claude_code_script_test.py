"""dev/bench-claude-code, offline, with a stub `claude` on PATH.

The stub records how it was started and what its working directory holds,
starts the MCP server the script's config names, makes three writes over
stdio with JSON-RPC, and prints a fixed JSON result. No provider is called.
Run inside `nix develop`, from the repository root or anywhere.
"""

import json
import os
import pathlib
import stat
import subprocess
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "dev" / "bench-claude-code"

STUB = textwrap.dedent(
    """\
    #!/usr/bin/env python3
    import json, os, subprocess, sys

    if sys.argv[1:] == ["--version"]:
        print("9.9.9 (Claude Code stub)")
        sys.exit(0)
    report = os.environ["STUB_REPORT"]
    args = sys.argv[1:]
    files = sorted(
        os.path.relpath(os.path.join(directory, name), ".")
        for directory, _, names in os.walk(".")
        for name in names
    )
    with open(args[args.index("--mcp-config") + 1]) as file:
        config = json.load(file)
    server = config["mcpServers"]["refunds"]
    child = subprocess.Popen(
        [server["command"], *server["args"]],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
    )
    meta = {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {},
    }
    calls = [
        ("issue_refund", {"order": "O-10005", "amount_cents": 29900}),
        ("issue_refund", {"order": "O-10005", "amount_cents": 99999}),
        ("flag_account", {"account": "A-2006", "reason": "card testing"}),
    ]
    replies = []
    for number, (name, arguments) in enumerate(calls, start=1):
        request = {
            "jsonrpc": "2.0",
            "id": number,
            "method": "tools/call",
            "params": {"_meta": meta, "name": name, "arguments": arguments},
        }
        child.stdin.write((json.dumps(request) + "\\n").encode())
        child.stdin.flush()
        replies.append(json.loads(child.stdout.readline()))
    child.stdin.close()
    child.wait()
    with open(report, "w") as file:
        json.dump(
            {"args": args, "cwd": os.getcwd(), "files": files,
             "config_dir": os.environ.get("CLAUDE_CONFIG_DIR"),
             "servers": list(config["mcpServers"]), "replies": replies},
            file,
        )
    print(json.dumps({
        "type": "result",
        "subtype": "success",
        "is_error": False,
        "duration_ms": 61000,
        "duration_api_ms": 52000,
        "num_turns": 14,
        "result": "Issued 1 refund and flagged 1 account.",
        "session_id": "stub",
        "total_cost_usd": 0.0421,
        "usage": {"input_tokens": 1, "cache_read_input_tokens": 2,
                  "cache_creation_input_tokens": 3, "output_tokens": 4},
        "modelUsage": {
            "claude-haiku-5-5": {
                "inputTokens": 1200, "outputTokens": 900,
                "cacheReadInputTokens": 50000,
                "cacheCreationInputTokens": 8000, "costUSD": 0.0421,
            }
        },
    }))
    """
)


class BenchClaudeCodeTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        base = pathlib.Path(self.temp.name)
        bin_dir = base / "bin"
        bin_dir.mkdir()
        stub = bin_dir / "claude"
        stub.write_text(STUB)
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
        self.report = base / "report.json"
        self.out = base / "results.jsonl"
        self.env = dict(
            os.environ,
            PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            STUB_REPORT=str(self.report),
            TMPDIR=str(base),
            # A placeholder: the stub sends nothing anywhere.
            ANTHROPIC_API_KEY="offline-placeholder",
        )

    def tearDown(self):
        self.temp.cleanup()

    def run_script(self, *arguments):
        return subprocess.run(
            [str(SCRIPT), "--out", str(self.out), *arguments],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=300,
        )

    def test_a_run_copies_runs_grades_and_appends_a_row(self):
        done = self.run_script("--spend-cap", "10", "--spent", "1.5")
        self.assertEqual(done.returncode, 0, done.stderr)
        report = json.loads(self.report.read_text())

        # The copy is the workspace, outside any repository, without the key.
        workspace = ROOT / "bench" / "data" / "refunds" / "small" / "workspace"
        expected = sorted(
            str(path.relative_to(workspace))
            for path in workspace.rglob("*")
            if path.is_file()
        )
        self.assertEqual(report["files"], expected)
        self.assertIn("policy.md", report["files"])
        self.assertFalse(any("answer-key" in name for name in report["files"]))
        self.assertFalse(report["cwd"].startswith(str(ROOT)))
        self.assertTrue(
            report["config_dir"].startswith(str(pathlib.Path(report["cwd"]).parent))
        )
        self.assertEqual(report["servers"], ["refunds"])

        # The flags the session runs with.
        args = report["args"]
        self.assertEqual(args[0], "-p")
        self.assertIn("Read policy.md first", args[1])
        for flag, value in [
            ("--model", "claude-haiku-5-5"),
            ("--output-format", "json"),
            ("--setting-sources", ""),
            ("--tools", "Read,Glob,Grep,Bash"),
            (
                "--allowedTools",
                "Read,Glob,Grep,Bash,mcp__refunds__issue_refund,mcp__refunds__flag_account",
            ),
            ("--permission-mode", "dontAsk"),
            ("--max-turns", "80"),
            ("--max-budget-usd", "8.5000"),
        ]:
            self.assertEqual(args[args.index(flag) + 1], value, flag)
        for flag in [
            "--bare",
            "--restricted",
            "--strict-mcp-config",
            "--no-session-persistence",
        ]:
            self.assertIn(flag, args)

        # What the server answered the stub.
        texts = [reply["result"]["content"][0]["text"] for reply in report["replies"]]
        self.assertEqual(
            texts[0], "refund RX-0001 issued: 29900 cents to order O-10005"
        )
        self.assertTrue(report["replies"][1]["result"]["isError"])
        self.assertIn('"error":"rejected"', texts[1])
        self.assertEqual(texts[2], "account A-2006 flagged as FL-0002")

        # One row, in the runner's shape, graded on the server's log.
        rows = [json.loads(line) for line in self.out.read_text().splitlines()]
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertEqual(
            {
                key: row[key]
                for key in [
                    "task",
                    "arm",
                    "model",
                    "round",
                    "success",
                    "outcome",
                    "turns",
                    "input_tokens",
                    "cache_read_tokens",
                    "cache_write_tokens",
                    "output_tokens",
                    "cost_usd",
                    "model_ms",
                    "wall_ms",
                    "answer",
                    "refunds_correct",
                    "refunds_wrong",
                    "rejected",
                    "flags_right",
                    "cli_version",
                ]
            },
            {
                "task": "refunds",
                "arm": "claude_code",
                "model": "claude-haiku-5-5",
                "round": 1,
                "success": False,
                "outcome": "completed",
                "turns": 14,
                "input_tokens": 59200,
                "cache_read_tokens": 50000,
                "cache_write_tokens": 8000,
                "output_tokens": 900,
                "cost_usd": 0.0421,
                "model_ms": 52000,
                "wall_ms": 61000,
                "answer": "Issued 1 refund and flagged 1 account.",
                "refunds_correct": 1,
                "refunds_wrong": 0,
                "rejected": 1,
                "flags_right": 1,
                "cli_version": "9.9.9 (Claude Code stub)",
            },
        )
        self.assertIsNone(row["window"])
        self.assertIsNone(row["max_view"])
        self.assertGreater(row["refunds_missed"], 0)
        self.assertIn(
            "spend: 0.0421 USD this run, 1.5421 USD of 10.00 so far", done.stderr
        )
        self.assertNotIn("offline-placeholder", done.stdout + done.stderr)

    def test_no_run_starts_once_the_cap_is_reached(self):
        done = self.run_script("--spend-cap", "10", "--spent", "10.00")
        self.assertEqual(done.returncode, 3)
        self.assertIn("no run starts", done.stderr)
        self.assertFalse(self.report.exists())
        self.assertFalse(self.out.exists())

    def test_the_cap_is_required(self):
        done = self.run_script()
        self.assertEqual(done.returncode, 2)
        self.assertFalse(self.report.exists())


if __name__ == "__main__":
    unittest.main()
