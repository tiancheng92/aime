"""Offline checks for the static subset of Fig specs."""

import unittest

from extended import normalize
from fig_static import parse_spec


class FigStaticTest(unittest.TestCase):
    def test_path_positionals(self):
        for args, kind in (
            ("{template: 'filepaths'}", "files"),
            ("{template: ['folders', 'filepaths'], isVariadic: true}", "files"),
            ("[{template: 'filepaths'}, {template: 'filepaths'}]", "files"),
            ("{template: 'folders'}", "directories"),
            ("{generators: filepaths({showFolders: 'only'})}", "directories"),
            ("{template: 'filepaths', isCommand: true}", None),
            ("[{name: 'host'}, {template: 'filepaths'}]", None),
            ("{template: ['filepaths', 'history']}", None),
            ("{template: dynamic}", None),
            ("{generators: filepaths({showFolders: decide()})}", None),
            ("{template: 'filepaths'}, subcommands: [{name: 'sub'}]", None),
        ):
            with self.subTest(args=args):
                source = "export default {name: 'demo', args: " + args + "};"
                self.assertEqual(parse_spec("demo", source.encode()).get("pathKind"), kind)
        option = b"export default {name: 'demo', options: [{name: '-f', args: {template: 'filepaths'}}]};"
        self.assertNotIn("pathKind", parse_spec("demo", option))

    def test_hidden_flags_cannot_be_restored_by_translations(self):
        rules = normalize("demo", {"flags": {
            "--hidden": "==SUPPRESS==", "--silent": {"description": " ==SUPPRESS== "},
            "--first": "", "--second": "", "--third": ""
        }}, {"--hidden": "测试"})
        self.assertEqual([option["name"] for option in rules["demo"]["options"]],
                         ["--first", "--second", "--third"])

    def test_literal_tree(self):
        data = parse_spec("example", b"""
            const demo: Fig.Spec = {
              name: ["example", "ex"], description: 'An example',
              options: [
                { name: ["--verbose", "-v"], isPersistent: true, description: "Log more" },
                { name: "--color", args: [{name: "style", isOptional: true}] },
              ],
              subcommands: [
                { name: "show", options: [
                    { name: ["-n", "--limit"], args: {name: "count"} },
                    { name: "--all", description: "All items" },
                ] },
                { name: "help" },
              ],
            };
            export default demo;
        """)
        self.assertEqual(data, {
            "name": "example", "description": "An example",
            "persistentflags": {"-v, --verbose": "Log more"},
            "flags": {"--color?": ""},
            "commands": [
                {"name": "show", "description": "", "flags": {"-n, --limit=": "", "--all": "All items"}},
                {"name": "help", "description": ""},
            ],
        })

    def test_ignore_scripts_generators_and_indirect_values(self):
        data = parse_spec("example", b"""
            import { options } from './not-a-module';
            throw new Error("never execute");
            export default {
              name: "example", description: generateDescription(),
              options: [
                ...options, {name: "--dynamic", args: generated()},
                {name: "--tuple", args: [{}, {}]},
                {name: "--flag", description: "$(not-a-description)"},
                {name: "--pick", args: {generators: {script: ["embedded", "code"]}}},
              ],
              subcommands: [
                {name: "go", generateSpec: async () => ({name: "dynamic"})},
                {name: 'hidden', hidden: true}, {name: 'maybe', hidden: condition},
                {name: 'changed', ...changes}, {name: 'sneaky', [key]: value},
                {name: 'duplicate', 'name': 'replaced'}, {name: 'a;bad'},
                {name: ["alias", renamed()]}, {name: `template-${name}`},
              ]
            };
        """)
        self.assertEqual(data, {
            "name": "example", "description": "",
            "flags": {"--flag": "", "--pick=": ""},
            "commands": [{"name": "go", "description": ""}],
        })

    def test_reject_unusable_roots(self):
        for source in (
            b"export default {name: 'other', options: [{name: '--flag'}]};",
            b"export default {name: 'example', hidden: true, options: [{name: '--flag'}]};",
            b"export default {name: compute(), options: [{name: '--flag'}]};",
            b"export default {name: 'example', options: [{name: '--flag;bad'}]};",
            b"export default {name: 'example', options: [{name: '--hidden', hidden: true}]};",
            b"export default {name: 'example', options: makeOptions()};",
            b"const spec = {name: 'example', options: [{name: '--flag'}]}; export default fn(spec);",
            b"export default {name: 'example', options: [",
            b"\xff",
        ):
            with self.subTest(source=source):
                self.assertEqual(parse_spec("example", source), {})


if __name__ == "__main__":
    unittest.main()
