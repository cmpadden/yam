#!/usr/bin/env python3
"""Exercise the packaged skill installer without touching real harness settings."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def verify(yam, markdown):
    with tempfile.TemporaryDirectory(prefix="yam-skills-") as tmp:
        root = Path(tmp).resolve()
        home = root / "home"
        project = root / "project"
        claude = root / "custom" / "claude"
        home.mkdir()
        project.mkdir()
        env = dict(os.environ, HOME=str(home), CLAUDE_CONFIG_DIR=str(claude))

        def skills(*args, ok=True):
            result = subprocess.run([yam, "skills", *args], env=env, cwd=project,
                                    capture_output=True, timeout=10)
            assert (result.returncode == 0) == ok, (args, result.stdout, result.stderr)
            return result.stdout

        assert skills("list") == b"yam\n"
        assert skills("show") == markdown
        assert skills("install", "pi", "--dry-run").startswith(b"would_install:")
        assert not any(home.iterdir()), "preview wrote files"

        assert skills("install", "pi").startswith(b"installed:")
        assert skills("install", "codex").startswith(b"unchanged:")
        existing = home / ".agents/skills/yam/SKILL.md"
        assert existing.read_bytes() == markdown
        existing.write_bytes(b"user edits")
        assert skills("install", "codex", ok=False).startswith(b"conflict:")
        assert existing.read_bytes() == b"user edits"

        assert skills("install", "claude", "--dry-run").startswith(b"would_install:")
        assert not claude.parent.exists(), "preview created the Claude config root"
        assert skills("install", "claude").startswith(b"installed:")
        assert (claude / "skills/yam/SKILL.md").read_bytes() == markdown
        assert not (home / ".claude").exists()

        assert skills("install", "claude", "--project", "--dry-run").startswith(b"would_install:")
        assert not any(project.iterdir()), "preview wrote to the project"
        assert skills("install", "claude", "--project").startswith(b"installed:")
        assert (project / ".claude/skills/yam/SKILL.md").read_bytes() == markdown
        assert not list(root.rglob("hooks.json"))
        assert not list(root.rglob("settings.json"))
        print("PASS: bundled skill, install scope, dry run, Claude override, and conflict handling")


verify(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).read_bytes())
