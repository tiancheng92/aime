"""Read a conservative subset of pinned Fig TypeScript specs as data.

No TS runtime, import resolution, expression evaluation, or shell callbacks.
Only the default export may refer to a top-level const. Every name in the
exported tree has to be a literal. Dynamic array entries are ignored.
"""

import re

import tree_sitter_typescript
from tree_sitter import Language, Parser


_TYPESCRIPT = Language(tree_sitter_typescript.language_typescript())
_WORD = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.+-]{0,95}")
_FLAG = re.compile(r"--?[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}")


def _members(node):
    if node is None or node.type != "object":
        return {}
    fields = {}
    for prop in node.named_children:
        if prop.type == "comment":
            continue
        # A spread, computed key or duplicate could override name or hidden.
        if prop.type != "pair":
            return {}
        key = prop.child_by_field_name("key")
        if key.type not in ("property_identifier", "string") or b"\\" in key.text:
            return {}
        name = key.text if key.type == "property_identifier" else key.text[1:-1]
        if name in fields:
            return {}
        fields[name] = prop.child_by_field_name("value")
    return fields


def _array(node):
    if node is None or node.type != "array":
        return []
    return [item for item in node.named_children if item.type != "comment"]


def _literal(node):
    if node is None or node.type != "string":
        return ""
    return node.text[1:-1].decode("utf-8")


def _description(fields):
    text = _literal(fields.get(b"description"))
    if not text.isprintable() or any(mark in text.lower() for mark in ("$(", "${", "`", "<script")):
        return ""
    return text.replace(r'\"', '"').replace(r"\'", "'").strip()


def _names(fields, pattern):
    hidden = fields.get(b"hidden")
    if hidden is not None and hidden.type != "false":
        return []
    node = fields.get(b"name")
    names = [_literal(item) for item in _array(node) or [node]]
    return names if all(pattern.fullmatch(name) for name in names) else []


def _flag(fields):
    names = _names(fields, _FLAG)
    if not names:
        return ""
    short = next((n for n in names if len(n) == 2), None)
    long = next((n for n in names if n.startswith("--")), None)
    label = ", ".join(n for n in (short, long) if n) or names[0]
    args = fields.get(b"args")
    if args is None:
        return label
    # The catalog can describe one argument per option, never a tuple.
    if args.type == "array" and len(_array(args)) != 1:
        return ""
    arg = _array(args)[0] if args.type == "array" else args
    if arg.type != "object":
        return ""
    props = _members(arg)
    if not props and any(n.type != "comment" for n in arg.named_children):
        return ""
    optional = props.get(b"isOptional")
    if optional is not None and optional.type not in ("true", "false"):
        return ""
    return label + ("?" if optional and optional.type == "true" else "=")


def _path_kind(arg):
    fields = _members(arg)
    if b"isCommand" in fields or b"parserDirectives" in fields:
        return None
    template = fields.get(b"template")
    if template is not None and b"generators" not in fields:
        kinds = {_literal(item) for item in _array(template) or [template]}
        if kinds <= {"filepaths", "folders"}:
            return "files" if "filepaths" in kinds else "directories"
    # Recognize only the literal filepaths({showFolders: "only"}) shape.
    # Never evaluate the generator or take suggestions from it.
    call = fields.get(b"generators")
    if template is None and call is not None and call.type == "call_expression":
        fn = call.child_by_field_name("function")
        args = call.child_by_field_name("arguments")
        if fn.text == b"filepaths" and len(args.named_children) == 1:
            config = _members(args.named_children[0])
            if set(config) == {b"showFolders"} and _literal(config[b"showFolders"]) == "only":
                return "directories"
    return None


def _command(node, root=None, depth=0):
    fields = _members(node)
    names = _names(fields, _WORD)
    if not names or (root and root not in names) or depth > 12:
        return {}
    result = {"name": root or names[0], "description": _description(fields)}
    # One rule covers all root positionals. Do not claim a filename when
    # another position accepts a branch, a host, a script or a subcommand.
    if root and b"args" in fields and not fields.keys() & {b"subcommands", b"generateSpec", b"loadSpec"}:
        args = fields[b"args"]
        kinds = {_path_kind(arg) for arg in _array(args) or [args]}
        if len(kinds) == 1 and None not in kinds:
            result["pathKind"] = kinds.pop()
    for item in _array(fields.get(b"options")):
        option = _members(item)
        flag = _flag(option)
        if flag:
            persistent = option.get(b"isPersistent")
            section = "persistentflags" if persistent and persistent.type == "true" else "flags"
            result.setdefault(section, {}).setdefault(flag, _description(option))
    children = {}
    for item in _array(fields.get(b"subcommands")):
        child = _command(item, depth=depth + 1)
        if child:
            children.setdefault(child["name"], child)
    if children:
        result["commands"] = list(children.values())
    return result


def parse_spec(name: str, source: bytes) -> dict:
    """Return Carapace-shaped data for a matching default export, or {}."""
    if not _WORD.fullmatch(name) or len(source) > 1024 * 1024:
        return {}
    try:
        source.decode("utf-8")
    except UnicodeDecodeError:
        return {}
    program = Parser(_TYPESCRIPT).parse(source).root_node
    if program.has_error:
        return {}
    constants = {}
    exported = None
    for statement in program.named_children:
        if statement.type == "lexical_declaration" and statement.child_by_field_name("kind").type == "const":
            for decl in statement.named_children:
                if decl.type == "variable_declarator":
                    constants[decl.child_by_field_name("name").text] = decl.child_by_field_name("value")
        elif statement.type == "export_statement" and any(c.type == "default" for c in statement.children):
            if exported is not None:
                return {}
            exported = statement.child_by_field_name("value")
    if exported is not None and exported.type == "identifier":
        exported = constants.get(exported.text)
    result = _command(exported, root=name)
    return result if result.keys() - {"name", "description"} else {}
