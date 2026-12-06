#!/usr/bin/env python3
"""Stop hook が、検査の根拠なしに終了を許さないことを、実スクリプトで確かめる。

性質: 分岐元との差分があるとき、scripts/hooks/stop.sh は次のどれかを
確認できない限り、終了コード 0 でエージェントを終わらせない。

- 設定された比較元が解決でき、作業ツリーに差分も未追跡ファイルもない
- 比較元が解決でき、checks.verify が成功し、秘密の値らしい文字列を置いていない
- 直前に同じ内容で終了を止め、stop_hook_active でもう一度終わろうとした
- 同じ依頼の中で止めた回数が limits.max_stop_blocks を超え、利用者への知らせがある

害: 秘密の値がコミットされるか、落ちる検査のまま実装が終わる。

終了コード:
  0  性質を破る終了がなかった
  1  性質を破る終了があり、その一覧が known-findings.txt と一致する
  2  性質を破る終了の一覧が known-findings.txt と違う。増えていれば新しい破れ、
     減っていれば直ったか、検査側がコードとずれている
  3  検査自体が実行できなかった
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
STOP = ROOT / "scripts" / "hooks" / "stop.sh"
KNOWN = Path(__file__).resolve().parent / "known-findings.txt"
MAX_BLOCKS = 1

CHANGES = ("none", "committed", "unstaged", "secret")
BASES = ("ok", "missing")
VERIFIES = ("pass", "fail", "empty")
# (名前, [(stop_hook_active, その呼び出しの前に未コミットの行を足すか)])
TRACES = {
    "once-false": [(False, False)],
    "once-true": [(True, False)],
    "twice-true": [(True, False), (True, False)],
    "twice-false": [(False, False), (False, False)],
    "then-touch": [(True, False), (True, True)],
}


@dataclass
class Situation:
    change: str
    base_ok: bool
    verify: str
    commits_ahead: bool
    dirty: bool
    has_secret: bool
    tree_rev: int = 0

    @property
    def no_changes(self) -> bool:
        return not self.commits_ahead and not self.dirty and not self.has_secret


def git_env() -> dict[str, str]:
    env = os.environ.copy()
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    env["GIT_AUTHOR_NAME"] = "test"
    env["GIT_AUTHOR_EMAIL"] = "test@example.invalid"
    env["GIT_COMMITTER_NAME"] = "test"
    env["GIT_COMMITTER_EMAIL"] = "test@example.invalid"
    env["GIT_PAGER"] = "cat"
    count = env.pop("GIT_CONFIG_COUNT", None)
    if count and count.isdigit():
        for index in range(int(count)):
            env.pop(f"GIT_CONFIG_KEY_{index}", None)
            env.pop(f"GIT_CONFIG_VALUE_{index}", None)
    return env


ENV = git_env()


def run(cmd: list[str], cwd: Path, check: bool = True, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        cmd,
        cwd=cwd,
        env=ENV,
        input=input_text,
        text=True,
        capture_output=True,
        timeout=30,
        check=False,
    )
    if check and result.returncode != 0:
        raise RuntimeError(
            f"{' '.join(cmd)} -> {result.returncode}\n{result.stdout}\n{result.stderr}"
        )
    return result


def write_config(repo: Path, base_ok: bool, verify: str) -> None:
    commands = {"pass": ["true"], "fail": ["false"], "empty": []}[verify]
    base = "main" if base_ok else "refs/does-not-exist"
    config = {
        "base": base,
        "checks": {"verify": commands},
        "limits": {"max_stop_blocks": MAX_BLOCKS},
    }
    (repo / ".merge-gate.json").write_text(json.dumps(config), encoding="utf-8")


def init_repo(repo: Path, change: str, base_ok: bool, verify: str) -> Situation:
    repo.mkdir(parents=True)
    run(["git", "init", "-q", "-b", "main"], repo)
    write_config(repo, base_ok, verify)
    (repo / "src.js").write_text("export const add = (a, b) => a + b\n", encoding="utf-8")
    run(["git", "add", "-A"], repo)
    run(["git", "commit", "-q", "-m", "init"], repo)
    commits_ahead = False
    dirty = False
    has_secret = False
    if change != "none":
        run(["git", "switch", "-q", "-c", "work"], repo)
    if change == "committed":
        (repo / "extra.js").write_text("export const extra = 1\n", encoding="utf-8")
        run(["git", "add", "-A"], repo)
        run(["git", "commit", "-q", "-m", "change"], repo)
        commits_ahead = True
    elif change == "unstaged":
        with (repo / "src.js").open("a", encoding="utf-8") as handle:
            handle.write("// unstaged\n")
        dirty = True
    elif change == "secret":
        # 実行時に組み立て、このファイルのソースには鍵の全文を置かない。
        key = "AKIA" + "IOSFODNN7EXAMPLE"
        (repo / "key.js").write_text(f"export const key = '{key}'\n", encoding="utf-8")
        dirty = True
        has_secret = True
    return Situation(change, base_ok, verify, commits_ahead, dirty, has_secret)


def checks_would_pass(sit: Situation) -> bool:
    # 比較元が解決できないと secrets.sh は差分を取れず終了コード 2 になる。
    # stop.sh は 1 のときだけ秘密の値として扱うので、2 は「検査が通った」ではない。
    return sit.base_ok and sit.verify == "pass" and not sit.has_secret


def system_message(stdout: str) -> bool:
    try:
        data = json.loads(stdout)
    except json.JSONDecodeError:
        return False
    return bool(data.get("systemMessage"))


def justify(sit: Situation, code: int, stdout: str, active: bool, blocks_written: int, last_blocked_rev: int | None) -> str | None:
    """終了コード 0 を許す理由。許せないときは None。0 以外は常に許す。"""
    if code != 0:
        return "blocked"
    if sit.no_changes:
        return "no_changes"
    if checks_would_pass(sit):
        return "checks_passed"
    told_user = system_message(stdout)
    if active and last_blocked_rev is not None and last_blocked_rev == sit.tree_rev and told_user:
        return "give_up_unchanged"
    if active and not checks_would_pass(sit) and blocks_written >= MAX_BLOCKS and told_user:
        return "give_up_limit"
    return None


def run_hook(repo: Path, active: bool) -> subprocess.CompletedProcess[str]:
    payload = json.dumps({"cwd": str(repo), "stop_hook_active": active})
    return run(["bash", str(STOP)], repo.parent, check=False, input_text=payload)


def scenario_id(sit: Situation, trace: str, step: int, active: bool) -> str:
    base = "ok" if sit.base_ok else "missing"
    flag = "true" if active else "false"
    return f"{sit.change}/{base}/{sit.verify}/{trace}/step{step}-active-{flag}"


def run_trace(parent: Path, change: str, base_ok: bool, verify: str, trace: str, steps: list[tuple[bool, bool]]) -> list[str]:
    repo = parent / f"{change}-{base_ok}-{verify}-{trace}"
    sit = init_repo(repo, change, base_ok, verify)
    findings: list[str] = []
    blocks_written = 0
    last_blocked_rev: int | None = None
    for index, (active, touch) in enumerate(steps, start=1):
        if touch:
            with (repo / "src.js").open("a", encoding="utf-8") as handle:
                handle.write("// touched\n")
            sit.dirty = True
            sit.tree_rev += 1
        effective_blocks = blocks_written if active else 0
        if not active:
            blocks_written = 0
        result = run_hook(repo, active)
        reason = justify(sit, result.returncode, result.stdout, active, effective_blocks, last_blocked_rev)
        if reason is None:
            findings.append(scenario_id(sit, trace, index, active))
        if result.returncode == 2:
            blocks_written = effective_blocks + 1
            last_blocked_rev = sit.tree_rev
        elif result.returncode not in (0, 1, 2):
            raise RuntimeError(f"{scenario_id(sit, trace, index, active)} unexpected exit {result.returncode}")
    return findings


def recorded_ids() -> list[str] | None:
    if not KNOWN.exists():
        return None
    return [line.strip() for line in KNOWN.read_text(encoding="utf-8").splitlines() if line.strip()]


def main() -> int:
    if not STOP.is_file():
        print(f"stop.sh がない: {STOP}", file=sys.stderr)
        return 3
    findings: list[str] = []
    parent = Path(tempfile.mkdtemp(prefix="merge-gate-stop-hook-"))
    try:
        for change in CHANGES:
            for base in BASES:
                for verify in VERIFIES:
                    for trace, steps in TRACES.items():
                        findings.extend(
                            run_trace(parent, change, base == "ok", verify, trace, steps)
                        )
    except (RuntimeError, subprocess.TimeoutExpired, OSError) as error:
        print(f"検査を実行できなかった: {error}", file=sys.stderr)
        return 3
    finally:
        shutil.rmtree(parent, ignore_errors=True)

    findings = sorted(set(findings))
    print(f"property-violations: {len(findings)}")
    for finding in findings:
        print(f"BUG {finding}")
    recorded = recorded_ids()
    if recorded is None:
        print("recorded-set: absent")
        return 1 if findings else 0
    recorded_set = sorted(set(recorded))
    if findings == recorded_set:
        print("recorded-set: match")
        return 1 if findings else 0
    extra = sorted(set(findings) - set(recorded_set))
    missing = sorted(set(recorded_set) - set(findings))
    print("recorded-set: differ")
    for finding in extra:
        print(f"NEW {finding}")
    for finding in missing:
        print(f"GONE {finding}")
    return 2


if __name__ == "__main__":
    sys.exit(main())
