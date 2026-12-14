"""Offline tests for the restricted Fig importer."""

import tempfile
import unittest
from pathlib import Path

from fig import literal_values, source


class FigTest(unittest.TestCase):
    def test_literals(self):
        values = literal_values(
            'suggestions: ["auto", { name: ["always", "yes"], description: "Enabled" }, '
            '{ name: "never" },],'
        )
        self.assertEqual(values, ["auto", "always", "never"])

    def test_reject_entire_expression(self):
        for expression in (
            '["yes", getValues()]', '["auto"].map(f)', '["ok", ...names]',
            '[{ name: "GET", insertValue: "other" }]', '["unsafe;value"]',
            '[`interpolate${name}`]', '["a" "b"]', '[]',
        ):
            with self.subTest(expression=expression):
                with self.assertRaises(ValueError):
                    literal_values(f"suggestions: {expression},")

    def test_modified_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory)
            (cache / "src").mkdir()
            (cache / "src/curl.ts").write_text("unexpected upstream revision")
            with self.assertRaisesRegex(ValueError, "digest"):
                source(cache, "curl")


if __name__ == "__main__":
    unittest.main()
