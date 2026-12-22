import re
import sys
from pathlib import Path

CONVENTIONAL_SUBJECT = re.compile(
    r"^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)"
    r"(\([^)]+\))?!?: \S.*$"
)


def main() -> int:
    if len(sys.argv) != 2:
        print("Usage: check_commit_message.py <commit-message-file>", file=sys.stderr)
        return 2

    lines = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
    subject = lines[0] if lines else ""
    if CONVENTIONAL_SUBJECT.fullmatch(subject):
        return 0

    print(
        "Commit subject must follow Conventional Commits "
        "(for example: feat(agent): add daily summary).",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
