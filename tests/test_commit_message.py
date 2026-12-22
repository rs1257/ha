import unittest

from scripts.check_commit_message import CONVENTIONAL_SUBJECT


class ConventionalCommitTests(unittest.TestCase):
    def test_accepts_valid_subjects(self) -> None:
        for subject in (
            "feat: add assistant API",
            "fix(agent): handle empty requests",
            "feat(agent)!: change response format",
        ):
            with self.subTest(subject=subject):
                self.assertIsNotNone(CONVENTIONAL_SUBJECT.fullmatch(subject))

    def test_rejects_non_conventional_subjects(self) -> None:
        for subject in (
            "Add assistant API",
            "feature: add assistant API",
            "feat:add assistant API",
            "feat: ",
        ):
            with self.subTest(subject=subject):
                self.assertIsNone(CONVENTIONAL_SUBJECT.fullmatch(subject))


if __name__ == "__main__":
    unittest.main()
