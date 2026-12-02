#!/usr/bin/env python3
"""Turn the daemon's ws contract (contract/wsContract.json) into Swift for VHContract.

The contract is the server's ws command book and the models it names (core/usage, published by `vh_usage --json`),
vendored here from `web/src/util/generated/wsContract.json` in the server repository. This tool writes

  Sources/VHContract/Generated/WsContract.swift         WsContract (hashes), WsCommand and its metadata, `Ws`, `WsModel`
  Sources/VHContract/Generated/WsModel+<A-C>.swift      the server models, `WsModel.<Name>` (split by initial)
  Sources/VHContract/Generated/Ws+<Segment>.swift       one WsRequest type per command, by first name segment
  Tests/VHContractTests/Generated/ContractSamples.swift a minimal and a full JSON sample per payload and response
  Tests/VHContractTests/Generated/ModelSamples.swift    a minimal and a full JSON sample per model and patch

  gen-contract.py                     regenerate everything from contract/wsContract.json
  gen-contract.py --check             exit 1 when the vendored contract doesn't match its hashes or the committed Swift
                                      is not what it generates
  gen-contract.py --from ../vaulthalla [--note TEXT]
                                      vendor the server's contract (recording its version, commit, branch and hashes in
                                      contract/SOURCE.json), then regenerate
  gen-contract.py --baseline-from ../vaulthalla --baseline-ref v1.17.0
                                      vendor the compatibility baseline (contract/compat-baseline.json, recorded in
                                      contract/compat-baseline.SOURCE.json), then regenerate

Compatibility baseline: contract/compat-baseline.json is the ws contract of the oldest daemon release Desktop still
supports. A response member (of a model, a command's response or a share-mode variant's, nested inline objects
included) that the current contract requires but the baseline doesn't guarantee (absent there, optional there, or
nullable there and not here) is generated optional: an older daemon may leave it out, and decoding must not fail on
that. Request payloads stay as the current contract says. Models and commands the baseline doesn't have at all keep
their members as they are (an older daemon never sends them). `--check` validates the baseline too.

Latest release: contract/compat-released.json is the ws contract of the newest daemon release (vendored with
--released-from ../vaulthalla --released-ref v1.30.0). The baseline alone misses one case: a command or model added
after the baseline that later gains a response member. Daemons released in between send the command without that
member, so a member the latest release has the command or model for but doesn't guarantee is generated optional
too. Vendor it again at every server release Desktop is built against.

Type mapping, kept faithful rather than clever (the web's generated TypeScript is the reference):
  string -> String; integer -> Int64; number -> Double; boolean -> Bool.
  A string with `enum`: in a command payload a nested String enum; anywhere else it stays String (a newer daemon may
  add values) and a nested namespace of `static let` known values is generated.
  object: naming a `model` -> WsModel.<Name>; with `fields` -> a nested struct; with `values` -> [String: T];
  `partial` -> <Shape>.Patch (a merge patch: every member optional, nested shapes patched too, nullable members as
  Nullable<T>? so "leave alone" and "clear" differ); with no shape at all -> JSONObject (the doc says so).
  array: `element`, else `items` (+ `item_enum`, `model`, `fields`) -> [T].
  `one_of` -> a nested enum with associated values, decoded by trying the alternatives in the contract's order (the
  contract has no discriminator). Several types without `one_of` -> JSONValue.
  required -> T; required and nullable -> T? (the key is always sent); optional -> T? (the key is omitted when nil);
  required in a response but not guaranteed by the baseline -> T? (decoded when absent);
  optional and nullable -> Nullable<T>? (nil omits the key, .null sends null: "clear" and "leave alone" differ).
  A command whose `response_model` names a model answers with that model as a whole: Response = WsModel.<Name>.
Standard library only.
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable

ROOT = Path(__file__).resolve().parents[1]
CONTRACT_JSON = ROOT / "contract" / "wsContract.json"
SOURCE_JSON = ROOT / "contract" / "SOURCE.json"
BASELINE_JSON = ROOT / "contract" / "compat-baseline.json"
BASELINE_SOURCE_JSON = ROOT / "contract" / "compat-baseline.SOURCE.json"
RELEASED_JSON = ROOT / "contract" / "compat-released.json"
RELEASED_SOURCE_JSON = ROOT / "contract" / "compat-released.SOURCE.json"
SERVER_CONTRACT = "web/src/util/generated/wsContract.json"
SWIFT_DIR = ROOT / "Sources" / "VHContract" / "Generated"
SAMPLES_DIR = ROOT / "Tests" / "VHContractTests" / "Generated"
GENERATED_MARK = "// Generated by tools/gen-contract.py"
LINE_LIMIT = 120
# A models file is closed once it reaches this many lines (whole initials stay together): several files compile in
# parallel, one huge file doesn't.
MODELS_FILE_LINES = 2500

# 3 adds the `protocol` and `capabilities` sections (meta.hello); the generator reads neither yet.
CONTRACT_VERSIONS = {2, 3}
# The member a relaxed field carries in the (copied) contract while it is generated.
RELAXED = "_relaxed_by_baseline"
AUTH_LEVELS = {"public", "session", "human", "share", "pairing", "device", "any", "pending", "enrollment",
               "peer_pairing", "peer"}
INPUTS = {"payload", "none", "token"}

SWIFT_KEYWORDS = {
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout",
    "internal", "let", "open", "operator", "private", "precedencegroup", "protocol", "public", "rethrows", "static",
    "struct", "subscript", "typealias", "var", "break", "case", "catch", "continue", "default", "defer", "do",
    "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return", "throw", "switch", "where", "while",
    "Any", "as", "await", "false", "is", "nil", "self", "Self", "super", "throws", "true", "try",
}
# Type names the generated code refers to (or that Swift reserves as member types): a nested type with one of these
# names would shadow it, so nested types get a "Value" suffix and command segments and model names are refused.
RESERVED_TYPES = {
    "Type", "Protocol", "Self", "Any", "Payload", "Response", "CodingKeys", "ShareMode", "String", "Bool", "Int64",
    "Double", "Duration", "JSONValue", "JSONObject", "Nullable", "WsCommand", "WsRequest", "WsEmpty", "WsNoPayload",
    "WsAuth", "Codable", "Hashable", "Sendable", "Decoder", "Encoder", "Optional", "Array", "Dictionary", "Patch",
    "Ws", "WsModel", "WsContract", "WsConfirmation", "DecodingError",
}
ACRONYMS = {"id": "ID", "ids": "IDs", "url": "URL", "uuid": "UUID", "ip": "IP", "api": "API"}
KIND_CASES = {"string": "string", "integer": "integer", "number": "number", "boolean": "bool", "array": "array",
              "object": "object"}


class ContractError(Exception):
    pass


# ---- names -----------------------------------------------------------------------------------------------------

def words(name: str) -> list[str]:
    """snake_case and dotted names split into words; camelCase segments stay one word ("isAuthenticated")."""
    return [w for w in re.split(r"[._\-]", name) if w]


def upper_first(word: str) -> str:
    return word[:1].upper() + word[1:]


def lower_first(word: str) -> str:
    return word[:1].lower() + word[1:]


def type_name(name: str) -> str:
    out = "".join(ACRONYMS.get(w, upper_first(w)) for w in words(name))
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", out):
        raise ContractError(f"{name!r} does not make a Swift type name")
    return out


def member_name(name: str) -> str:
    ws = words(name)
    if not ws:
        raise ContractError(f"empty name {name!r}")
    out = ws[0] + "".join(ACRONYMS.get(w, upper_first(w)) for w in ws[1:])
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", out):
        raise ContractError(f"{name!r} does not make a Swift identifier")
    # `self` can't be a stored member backticks would rescue (`self.self` in an initializer is the instance).
    return out + "Value" if out in UNUSABLE_MEMBERS else out


UNUSABLE_MEMBERS = {"self", "Self", "init", "Type"}


def value_name(value: str) -> str:
    """A Swift case or constant for an enum string: "email_validated" -> emailValidated, "Backblaze B2" ->
    backblazeB2, "AWS" -> aws, "model:glb" -> modelGlb, "" -> empty (a value the daemon gives a meaning, such as
    "the core's" in mirror.relink.plan)."""
    if value == "":
        return "empty"
    ws = [w for w in re.split(r"[^A-Za-z0-9]+", value) if w]
    if not ws:
        raise ContractError(f"enum value {value!r} does not make a Swift identifier")
    first = ws[0].lower() if ws[0].isupper() else lower_first(ws[0])
    out = first + "".join(ACRONYMS.get(w, upper_first(w)) for w in ws[1:])
    return "_" + out if out[0].isdigit() else out


def escaped(identifier: str) -> str:
    return f"`{identifier}`" if identifier in SWIFT_KEYWORDS else identifier


def safe_type(base: str) -> str:
    return base + "Value" if base in RESERVED_TYPES else base


def singular(base: str) -> str:
    # The element of `recipient_role_assignments` is a `RecipientRoleAssignment`.
    return base[:-1] if base.endswith("s") and not base.endswith("ss") else base + "Item"


def swift_string(text: str) -> str:
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def doc_lines(text: str, indent: int) -> list[str]:
    pad = " " * indent + "/// "
    out: list[str] = []
    line = ""
    for word in text.split():
        if line and len(pad) + len(line) + 1 + len(word) > LINE_LIMIT:
            out.append(pad + line)
            line = word
        else:
            line = f"{line} {word}".strip()
    if line:
        out.append(pad + line)
    return out


def wrap_list(prefix: str, items: list[str], suffix: str, indent: int, separator: str = ", ") -> list[str]:
    """`prefix a, b, c suffix`, continued on further lines indented under the prefix when too long."""
    pad = " " * indent
    one = pad + prefix + separator.join(items) + suffix
    if len(one) <= LINE_LIMIT:
        return [one]
    lines: list[str] = []
    line = pad + prefix
    cont = " " * (indent + len(prefix))
    for i, item in enumerate(items):
        piece = item + (separator.rstrip() if i < len(items) - 1 else suffix)
        candidate = (line + piece) if line.endswith(prefix) else (line + " " + piece)
        if len(candidate) > LINE_LIMIT and line.strip() != prefix.strip():
            lines.append(line)
            line = cont + piece
        else:
            line = candidate
    lines.append(line)
    return lines


class Lines(list):
    """Code lines; one too long is broken after its first `(` with the arguments on a continuation line."""

    def append(self, line: str) -> None:
        if len(line) > LINE_LIMIT and "(" in line:
            head, args = line.split("(", 1)
            continuation = " " * (len(line) - len(line.lstrip()) + 4)
            super().append(head + "(")
            super().append(continuation + args)
        else:
            super().append(line)


# ---- type model ------------------------------------------------------------------------------------------------

# Shapes a `partial` member patches (a model name or a nested Struct), collected while the book is resolved; their
# Patch types (and those of the shapes nested in them) are generated after.
PATCH_ROOTS: list["str | Struct"] = []


class Ref:
    """A resolved Swift type. `patchable` is the shape behind it when it is one object (a model name or a nested
    Struct): a Patch of the owner patches that member with the shape's own Patch."""

    def __init__(self, swift: str, patchable: "str | Struct | None" = None):
        self.swift = swift
        self.patchable = patchable


def model_type(name: str) -> str:
    return f"WsModel.{name}"


def patch_type(target: "str | Struct") -> str:
    return (model_type(target) if isinstance(target, str) else target.name) + ".Patch"


def concrete_types(spec: dict[str, Any], path: str) -> list[str]:
    concrete = [t for t in spec.get("types", []) if t != "null"]
    if not concrete:
        raise ContractError(f"{path}: no types")
    return concrete


def resolve(spec: dict[str, Any], scope: "Scope", hint: str, payload: bool, notes: list[str], path: str) -> Ref:
    """The Swift type of one contract shape (a field, a union alternative, an array element or a map value), with
    the types it needs nested in `scope`. Null is the caller's business."""
    concrete = concrete_types(spec, path)
    if spec.get("one_of"):
        return Ref(scope.add(Union(safe_type(hint), spec["one_of"], payload, path)).name)
    if len(concrete) > 1:
        notes.append(union_note(spec, concrete))
        return Ref("JSONValue")
    kind = concrete[0]
    if kind == "string":
        if spec.get("enum"):
            return Ref(string_enum(spec["enum"], scope, hint, payload, notes, element=False))
        return Ref("String")
    if kind == "integer":
        return Ref("Int64")
    if kind == "number":
        return Ref("Double")
    if kind == "boolean":
        return Ref("Bool")
    if kind == "object":
        return resolve_object(spec, scope, hint, payload, notes, path, element=False)
    if kind == "array":
        element = spec.get("element")
        if element:
            inner = resolve(element, scope, singular(hint), payload, notes, path + "[]")
            return Ref("[" + inner.swift + ("?" if "null" in element["types"] else "") + "]")
        items = spec.get("items", "")
        if items == "string":
            if spec.get("item_enum"):
                return Ref(f"[{string_enum(spec['item_enum'], scope, singular(hint), payload, notes, element=True)}]")
            return Ref("[String]")
        if items == "integer":
            return Ref("[Int64]")
        if items == "number":
            return Ref("[Double]")
        if items == "boolean":
            return Ref("[Bool]")
        if items == "object":
            return Ref("[" + resolve_object(spec, scope, singular(hint), payload, notes, path + "[]",
                                            element=True).swift + "]")
        notes.append("The contract does not type the elements.")
        return Ref("JSONValue")
    raise ContractError(f"{path}: unknown JSON type {kind!r}")


def resolve_object(spec: dict[str, Any], scope: "Scope", hint: str, payload: bool, notes: list[str], path: str,
                   element: bool) -> Ref:
    if spec.get("partial") and not element:
        if spec.get("model"):
            PATCH_ROOTS.append(spec["model"])
            return Ref(patch_type(spec["model"]))
        if spec.get("fields"):
            nested = scope.add(Struct(safe_type(hint), spec["fields"], payload, path))
            PATCH_ROOTS.append(nested)
            return Ref(patch_type(nested))
    if spec.get("model"):
        return Ref(model_type(spec["model"]), spec["model"])
    if spec.get("fields"):
        nested = scope.add(Struct(safe_type(hint), spec["fields"], payload, path))
        return Ref(nested.name, nested)
    if spec.get("values") and not element:
        values = spec["values"]
        value_hint = type_name(values["name"]) if values.get("name") else hint + "Value"
        inner = resolve(values, scope, value_hint, payload, notes, path + "{}")
        return Ref("[String: " + inner.swift + ("?" if "null" in values["types"] else "") + "]")
    what = "Elements are objects" if element else "An object"
    notes.append(f"{what} the contract leaves open (no fields, model or value shape), kept as JSONObject.")
    return Ref("JSONObject")


def string_enum(values: list[str], scope: "Scope", hint: str, payload: bool, notes: list[str], element: bool) -> str:
    if payload:
        return scope.add(SwiftEnum(safe_type(hint), values)).name
    known = scope.add(KnownValues(safe_type(hint), values))
    notes.append(f"{'Each one of' if element else 'One of'} the known values in `{known.name}`; a newer daemon may "
                 "send others.")
    return "String"


def union_note(spec: dict[str, Any], concrete: list[str]) -> str:
    parts = []
    for t in concrete:
        if t == "array" and spec.get("items"):
            items = spec["items"]
            if spec.get("item_enum"):
                items += " (" + ", ".join(spec["item_enum"]) + ")"
            parts.append(f"array of {items}")
        else:
            parts.append(t)
    return "JSON: " + " | ".join(parts) + "."


class Scope:
    """A generated Swift type that nests others."""

    def __init__(self, name: str, path: str):
        self.name = name
        self.path = path
        self.nested: list[Any] = []

    def add(self, t: Any) -> Any:
        if any(n.name == t.name for n in self.nested):
            raise ContractError(f"{self.path}: nested types collide in Swift: {t.name}")
        self.nested.append(t)
        return t

    def nested_lines(self, indent: int) -> list[str]:
        out: list[str] = []
        for t in self.nested:
            out.append("")
            out.extend(t.lines(indent))
        return out


class Field:
    """One contract member resolved to Swift: its type, its optionality and how it is coded."""

    def __init__(self, raw: dict[str, Any], owner: "Struct", payload: bool):
        self.raw = raw
        self.json_name: str = raw["name"]
        self.swift_name = member_name(self.json_name)
        self.required: bool = raw["required"]
        self.nullable = "null" in raw["types"]
        self.notes: list[str] = []
        ref = resolve(raw, owner, type_name(self.json_name), payload, self.notes, f"{owner.path}.{self.json_name}")
        self.base = ref.swift
        self.patchable = ref.patchable
        self.relaxed = bool(raw.get(RELAXED))
        if self.base == "JSONValue":
            # JSONValue carries null itself, so a nullable union needs no extra wrapper.
            self.kind = "required" if self.required and not self.relaxed else "optional_json"
        elif self.required and self.relaxed:
            # Required here, but the baseline daemon may leave it out (or send null): nil when absent or null.
            self.kind = "optional"
        elif self.required:
            self.kind = "required_nullable" if self.nullable else "required"
        else:
            self.kind = "optional_nullable" if self.nullable else "optional"

    @property
    def doc(self) -> str:
        text = self.raw.get("description", "").strip()
        extra = list(self.notes)
        if "minimum" in self.raw:
            extra.append(f"Minimum {self.raw['minimum']}.")
        if "maximum" in self.raw:
            extra.append(f"Maximum {self.raw['maximum']}.")
        extra.extend(kind_note(self.kind))
        if self.relaxed:
            extra.append("Optional for older daemons: the compatibility baseline doesn't guarantee it.")
        return " ".join(([text] if text else []) + extra)


def kind_note(kind: str) -> list[str]:
    if kind == "required_nullable":
        return ["Always sent; nil is null."]
    if kind == "optional_nullable":
        return ["nil omits it, `.null` sends null."]
    if kind == "optional_json":
        return ["nil omits it."]
    return []


class PatchField:
    """A member of a Patch: the owner's member, optional, with a nested shape replaced by that shape's Patch."""

    def __init__(self, field: Field):
        self.json_name = field.json_name
        self.swift_name = field.swift_name
        self.base = patch_type(field.patchable) if field.patchable is not None else field.base
        if self.base == "JSONValue":
            self.kind = "optional_json"
        else:
            self.kind = "optional_nullable" if field.nullable else "optional"
        text = field.raw.get("description", "").strip()
        self.doc = " ".join(([text] if text else []) + field.notes + ["nil leaves it unchanged."]
                            + (["`.null` clears it."] if self.kind == "optional_nullable" else []))


class SwiftEnum:
    """A closed String enum: a payload member the daemon only accepts these values for."""

    def __init__(self, name: str, values: list[str]):
        self.name = name
        self.values = values
        self.cases = [value_name(v) for v in values]
        if len(set(self.cases)) != len(self.cases):
            raise ContractError(f"enum {name}: values collide as Swift cases: {values}")

    def lines(self, indent: int) -> list[str]:
        pad = " " * indent
        out = [f"{pad}public enum {self.name}: String, Codable, Hashable, Sendable, CaseIterable {{"]
        for case, value in zip(self.cases, self.values):
            raw = "" if case == value else f" = {swift_string(value)}"
            out.append(f"{pad}    case {escaped(case)}{raw}")
        out.append(f"{pad}}}")
        return out


class KnownValues:
    """The values the contract lists for a String member it keeps open: `static let` constants, never a closed
    enum (a newer daemon may answer with a value this build doesn't know)."""

    def __init__(self, name: str, values: list[str]):
        self.name = name
        self.values = values
        self.members = [value_name(v) for v in values]
        if len(set(self.members)) != len(self.members) or "allValues" in self.members:
            raise ContractError(f"known values {name}: values collide as Swift names: {values}")

    def lines(self, indent: int) -> list[str]:
        pad = " " * indent
        out = [f"{pad}/// Known values (the member stays a String: a newer daemon may send others).",
               f"{pad}public enum {self.name} {{"]
        for member, value in zip(self.members, self.values):
            out.append(f"{pad}    public static let {escaped(member)} = {swift_string(value)}")
        out.extend(wrap_list("public static let allValues: [String] = [", [escaped(m) for m in self.members], "]",
                             indent + 4))
        out.append(f"{pad}}}")
        return out


class Union(Scope):
    """A `one_of` member: an enum with one case per alternative, decoded by trying them in the contract's order."""

    def __init__(self, name: str, alternatives: list[dict[str, Any]], payload: bool, path: str):
        super().__init__(name, path)
        kinds = [concrete_types(a, f"{path}|{i}")[0] for i, a in enumerate(alternatives)]
        for i, a in enumerate(alternatives):
            if len(concrete_types(a, f"{path}|{i}")) != 1:
                raise ContractError(f"{path}: union alternative {i} has several types")
        self.cases: list[tuple[str, str, str]] = []  # (case, Swift type, doc)
        for i, alt in enumerate(alternatives):
            kind = kinds[i]
            case, hint = KIND_CASES[kind], upper_first(KIND_CASES[kind])
            if kinds.count(kind) > 1:
                case, hint = self.disambiguated(alt, kind, i)
            if kind == "array":
                hint = singular(name)
            if hint == name:
                hint += "Value"
            notes: list[str] = []
            ref = resolve(alt, self, hint, payload, notes, f"{path}|{case}")
            doc = " ".join(([alt["description"].strip()] if alt.get("description") else []) + notes)
            self.cases.append((case, ref.swift, doc))
        names = [c[0] for c in self.cases]
        if len(set(names)) != len(names):
            raise ContractError(f"{path}: union alternatives collide as Swift cases: {names}")

    @staticmethod
    def disambiguated(alt: dict[str, Any], kind: str, index: int) -> tuple[str, str]:
        """A case name (and a name for a nested type it needs) when several alternatives share a JSON type: after
        the model, or the first member of an inline object ({vault_id} -> vaultID(VaultIDObject))."""
        if alt.get("model"):
            return lower_first(alt["model"]) + ("s" if kind == "array" else ""), alt["model"]
        if kind == "object" and alt.get("fields"):
            first = alt["fields"][0]["name"]
            return member_name(first), type_name(first) + "Object"
        return KIND_CASES[kind] + str(index + 1), upper_first(KIND_CASES[kind]) + str(index + 1)

    def lines(self, indent: int) -> list[str]:
        pad = " " * indent
        inner = " " * (indent + 4)
        body = " " * (indent + 8)
        tried = ", ".join(c[0] for c in self.cases)
        out = Lines(doc_lines(f"One of these, tried in this order when decoding: {tried}.", indent))
        out.append(f"{pad}public enum {self.name}: Codable, Hashable, Sendable {{")
        for case, swift, doc in self.cases:
            if doc:
                out.extend(doc_lines(doc, indent + 4))
            out.append(f"{inner}case {escaped(case)}({swift})")
        out += ["", f"{inner}public init(from decoder: any Decoder) throws {{",
                f"{body}let container = try decoder.singleValueContainer()"]
        for i, (case, swift, _) in enumerate(self.cases):
            keyword = "if" if i == 0 else "} else if"
            out.append(f"{body}{keyword} let value = try? container.decode({swift}.self) {{")
            out.append(f"{body}    self = .{escaped(case)}(value)")
        out.append(f"{body}}} else {{")
        out.append(f"{body}    throw DecodingError.dataCorruptedError(")
        out.append(f"{body}        in: container,")
        out.append(f"{body}        debugDescription: {swift_string(f'{self.name}: none of {tried} matches')}")
        out.append(f"{body}    )")
        out.append(f"{body}}}")
        out.append(f"{inner}}}")
        out += ["", f"{inner}public func encode(to encoder: any Encoder) throws {{",
                f"{body}var container = encoder.singleValueContainer()", f"{body}switch self {{"]
        for case, _, _ in self.cases:
            out.append(f"{body}case .{escaped(case)}(let value): try container.encode(value)")
        out += [f"{body}}}", f"{inner}}}"]
        out.extend(self.nested_lines(indent + 4))
        out.append(f"{pad}}}")
        return list(out)


class Struct(Scope):
    def __init__(self, name: str, fields: list[dict[str, Any]], payload: bool, path: str, doc: str = ""):
        super().__init__(name, path)
        self.doc = doc
        self.needs_patch = False
        self.fields = [Field(f, self, payload) for f in fields]
        names = [f.swift_name for f in self.fields]
        if len(set(names)) != len(names):
            raise ContractError(f"{path}: members collide in Swift: {names}")

    def fields_raw(self) -> list[dict[str, Any]]:
        return [f.raw for f in self.fields]

    def lines(self, indent: int) -> list[str]:
        out = doc_lines(self.doc, indent) if self.doc else []
        nested = self.nested_lines(indent + 4)
        if self.needs_patch:
            nested += ["", *doc_lines(f"A merge patch of `{self.name}`: only the members set are sent.", indent + 4)]
            nested += struct_lines("Patch", [PatchField(f) for f in self.fields], indent + 4, [])
        return out + struct_lines(self.name, self.fields, indent, nested)


def struct_lines(name: str, members: list[Any], indent: int, nested: list[str]) -> list[str]:
    """A Codable struct: members (Field or PatchField: json_name, swift_name, base, kind, doc), memberwise init,
    coding keys, and explicit coding when a member must tell absent from null."""
    pad = " " * indent
    inner = " " * (indent + 4)
    out = [f"{pad}public struct {name}: Codable, Hashable, Sendable {{"]
    for f in members:
        if f.doc:
            out.extend(doc_lines(f.doc, indent + 4))
        out.append(f"{inner}public var {escaped(f.swift_name)}: {swift_type(f)}")
    if members:
        out.append("")

    params = [f"{f.swift_name}: {swift_type(f)}" + ("" if f.kind == "required" else " = nil") for f in members]
    out.extend(wrap_list("public init(", params, ") {", indent + 4))
    for f in members:
        out.append(f"{inner}    self.{f.swift_name} = {escaped(f.swift_name)}")
    out.append(f"{inner}}}")

    if members:
        out.append("")
        out.append(f"{inner}enum CodingKeys: String, CodingKey {{")
        for f in members:
            raw = "" if f.swift_name == f.json_name else f" = {swift_string(f.json_name)}"
            out.append(f"{inner}    case {escaped(f.swift_name)}{raw}")
        out.append(f"{inner}}}")

    # Synthesized Codable decodes and encodes T and T? correctly; nullable members need to tell absent from null.
    if any(f.kind in ("required_nullable", "optional_nullable", "optional_json") for f in members):
        out.extend(coding_lines(members, indent + 4))
    out.extend(nested)
    out.append(f"{pad}}}")
    return out


def swift_type(f: Any) -> str:
    if f.kind == "required":
        return f.base
    if f.kind == "optional_nullable":
        return f"Nullable<{f.base}>?"
    return f.base + "?"


def coding_lines(members: list[Any], indent: int) -> list[str]:
    pad = " " * indent
    body = " " * (indent + 4)
    out = Lines()
    out += ["", f"{pad}public init(from decoder: any Decoder) throws {{",
            f"{body}let container = try decoder.container(keyedBy: CodingKeys.self)"]
    for f in members:
        key = f".{escaped(f.swift_name)}"
        target = f"self.{f.swift_name}"
        if f.kind == "required":
            out.append(f"{body}{target} = try container.decode({f.base}.self, forKey: {key})")
        elif f.kind == "required_nullable":
            out.append(f"{body}{target} = try container.decode({f.base}?.self, forKey: {key})")
        elif f.kind == "optional":
            out.append(f"{body}{target} = try container.decodeIfPresent({f.base}.self, forKey: {key})")
        else:
            wrapped = f"Nullable<{f.base}>" if f.kind == "optional_nullable" else f.base
            out.append(f"{body}{target} = container.contains({key})")
            out.append(f"{body}    ? try container.decode({wrapped}.self, forKey: {key}) : nil")
    out.append(f"{pad}}}")
    out.append("")
    out.append(f"{pad}public func encode(to encoder: any Encoder) throws {{")
    out.append(f"{body}var container = encoder.container(keyedBy: CodingKeys.self)")
    for f in members:
        key = f".{escaped(f.swift_name)}"
        method = "encode" if f.kind in ("required", "required_nullable") else "encodeIfPresent"
        out.append(f"{body}try container.{method}(self.{f.swift_name}, forKey: {key})")
    out.append(f"{pad}}}")
    return list(out)


# ---- the book --------------------------------------------------------------------------------------------------

class Model:
    def __init__(self, raw: dict[str, Any]):
        self.raw = raw
        self.name: str = raw["name"]
        if not re.fullmatch(r"[A-Z][A-Za-z0-9]*", self.name) or self.name in RESERVED_TYPES:
            raise ContractError(f"model {self.name!r} does not make a Swift type name (or would shadow one)")
        self.struct = Struct(self.name, raw["fields"], False, f"model {self.name}", raw.get("description", ""))


class Command:
    def __init__(self, raw: dict[str, Any], models: dict[str, Model]):
        self.raw = raw
        self.name: str = raw["command"]
        self.segments = [type_name(s) for s in self.name.split(".")]
        for s in self.segments:
            if s in RESERVED_TYPES:
                raise ContractError(f"{self.name}: segment {s} would shadow a type the generated code uses")
        self.case = member_name(self.name.replace(".", "_"))
        self.swift_path = "Ws." + ".".join(self.segments)
        if raw["auth"] not in AUTH_LEVELS:
            raise ContractError(f"{self.name}: unknown auth level {raw['auth']!r}")
        if raw["input"] not in INPUTS:
            raise ContractError(f"{self.name}: unknown input {raw['input']!r}")
        for c in raw.get("confirmations", []):
            if not c.get("code"):
                raise ContractError(f"{self.name}: a confirmation without a code")
        response_model = raw.get("response_model")
        if response_model:
            if response_model not in models:
                raise ContractError(f"{self.name}: response_model {response_model!r} is not a declared model")
            if raw["response"] != models[response_model].raw["fields"]:
                raise ContractError(f"{self.name}: response does not list {response_model}'s fields")
        self.forms = [Form(self, None, raw["payload"], raw["response"], raw["description"], response_model)]
        for v in raw["variants"]:
            if v.get("mode") != "share":
                raise ContractError(f"{self.name}: unknown variant mode {v.get('mode')!r}")
            self.forms.append(Form(self, "ShareMode", v["payload"], v["response"], v.get("description", ""), None))


class Form:
    """A request type: the command's own shape, or a session-mode variant nested in it."""

    def __init__(self, command: Command, variant: str | None, payload: list[dict[str, Any]],
                 response: list[dict[str, Any]], description: str, response_model: str | None):
        self.command = command
        self.variant = variant
        self.description = description
        self.swift_path = command.swift_path + (f".{variant}" if variant else "")
        self.payload_input = command.raw["input"] == "payload"
        self.payload = Struct("Payload", payload, True, f"{command.name} payload") \
            if self.payload_input and payload else None
        self.response_model = response_model
        self.response_raw = response
        self.response = Struct("Response", response, False, f"{command.name} response") \
            if response and not response_model else None
        if not self.payload_input and payload:
            raise ContractError(f"{command.name}: input {command.raw['input']!r} but payload fields are listed")

    def structs(self) -> list[Struct]:
        return [s for s in (self.payload, self.response) if s is not None]

    def lines(self, indent: int) -> list[str]:
        pad = " " * indent
        inner = " " * (indent + 4)
        name = self.variant or self.command.segments[-1]
        out = doc_lines(self.description, indent) if self.description else []
        out.append(f"{pad}public enum {name}: WsRequest {{")
        out.append(f"{inner}public static let command = WsCommand.{escaped(self.command.case)}")
        if self.payload:
            out.append("")
            out.extend(self.payload.lines(indent + 4))
        elif self.payload_input:
            out.append(f"{inner}public typealias Payload = WsEmpty")
        else:
            reads = "nothing" if self.command.raw["input"] == "none" else "the envelope token"
            out.append(f"{inner}/// The daemon reads {reads}; the payload is sent as null.")
            out.append(f"{inner}public typealias Payload = WsNoPayload")
        if self.response_model:
            if self.payload:
                out.append("")
            out.append(f"{inner}/// The answer is the `{self.response_model}` model as a whole.")
            out.append(f"{inner}public typealias Response = {model_type(self.response_model)}")
        elif self.response:
            out.append("")
            out.extend(self.response.lines(indent + 4))
        else:
            if self.payload:
                out.append("")
            out.append(f"{inner}public typealias Response = WsEmpty")
        out.append(f"{pad}}}")
        return out


class Book:
    """The resolved contract: models, commands and which shapes need a Patch."""

    def __init__(self, contract: dict[str, Any], baseline: dict[str, Any] | None = None,
                 baseline_record: dict[str, Any] | None = None, released: dict[str, Any] | None = None):
        PATCH_ROOTS.clear()
        self.contract = contract
        self.baseline_record = baseline_record or {}
        self.relaxed = relax(contract, baseline) if baseline is not None else []
        if released is not None:
            # Members newer than the latest release, on commands and models it already has.
            self.relaxed += [path for path in relax(contract, released) if path not in self.relaxed]
        self.models: dict[str, Model] = {}
        for raw in contract["models"]:
            if raw["name"] in self.models:
                raise ContractError(f"model {raw['name']} is declared twice")
            self.models[raw["name"]] = Model(raw)
        self.commands = [Command(c, self.models) for c in contract["ws"]]
        names = [c.case for c in self.commands]
        if len(set(names)) != len(names):
            raise ContractError("command names collide as Swift cases")
        self.check_model_refs()
        self.mark_patches()

    def check_model_refs(self) -> None:
        def walk(spec: dict[str, Any], where: str) -> None:
            if spec.get("model") and spec["model"] not in self.models:
                raise ContractError(f"{where}: names model {spec['model']!r}, which the contract doesn't declare")
            for f in spec.get("fields", []) + spec.get("one_of", []):
                walk(f, where)
            for key in ("values", "element"):
                if spec.get(key):
                    walk(spec[key], where)

        for m in self.models.values():
            for f in m.raw["fields"]:
                walk(f, f"model {m.name}")
        for c in self.commands:
            for f in c.raw["payload"] + c.raw["response"]:
                walk(f, c.name)
            for v in c.raw["variants"]:
                for f in v["payload"] + v["response"]:
                    walk(f, c.name)

    def mark_patches(self) -> None:
        work = [self.models[t].struct if isinstance(t, str) else t for t in PATCH_ROOTS]
        while work:
            s = work.pop()
            if s.needs_patch:
                continue
            s.needs_patch = True
            for f in s.fields:
                if f.patchable is not None:
                    work.append(self.models[f.patchable].struct if isinstance(f.patchable, str) else f.patchable)

    def patched_models(self) -> list[Model]:
        return [m for m in self.models.values() if m.struct.needs_patch]


# ---- compatibility baseline ------------------------------------------------------------------------------------

def guaranteed(field: dict[str, Any], base: dict[str, Any] | None) -> bool:
    """Whether the baseline daemon always sends `field` in a shape the current type decodes: present there,
    required there, and not null there unless null is allowed here too."""
    if base is None or not base.get("required", False):
        return False
    return "null" not in base.get("types", []) or "null" in field.get("types", [])


def relax_fields(fields: list[dict[str, Any]], base_fields: list[dict[str, Any]] | None, where: str,
                 relaxed: list[str]) -> None:
    """Marks the required members of one response shape the baseline doesn't guarantee, then the inline objects
    nested in the members it has. No baseline shape (a model or command the baseline lacks): nothing changes."""
    if base_fields is None:
        return
    by_name = {f["name"]: f for f in base_fields}
    for f in fields:
        base = by_name.get(f["name"])
        if f.get("required") and not guaranteed(f, base):
            f[RELAXED] = True
            relaxed.append(f"{where}.{f['name']}")
        if base is not None:
            relax_nested(f, base, f"{where}.{f['name']}", relaxed)


def relax_nested(spec: dict[str, Any], base: dict[str, Any], where: str, relaxed: list[str]) -> None:
    # Inline objects only: a member naming a model is relaxed with that model. Union alternatives are left alone:
    # loosening one could let an earlier alternative match what a later one should.
    if spec.get("fields") and not spec.get("model") and not spec.get("one_of"):
        same_shape = base.get("fields") and not base.get("model")
        relax_fields(spec["fields"], base["fields"] if same_shape else None, where, relaxed)
    for key, suffix in (("element", "[]"), ("values", "{}")):
        if spec.get(key) and base.get(key):
            relax_nested(spec[key], base[key], where + suffix, relaxed)


def relax(contract: dict[str, Any], baseline: dict[str, Any]) -> list[str]:
    """Marks (in place) the response members `baseline` doesn't guarantee; returns them as `Model.member` and
    `command.member` paths. Payloads are never touched."""
    base_models = {m["name"]: m for m in baseline["models"]}
    base_commands = {c["command"]: c for c in baseline["ws"]}
    relaxed: list[str] = []
    for m in contract["models"]:
        base = base_models.get(m["name"])
        relax_fields(m["fields"], base["fields"] if base else None, m["name"], relaxed)
    for c in contract["ws"]:
        base = base_commands.get(c["command"])
        if c.get("response_model"):
            # The response is the model's member list: marked like the model (and listed there).
            model = base_models.get(c["response_model"])
            relax_fields(c["response"], model["fields"] if model else None, c["command"], [])
        else:
            relax_fields(c["response"], base["response"] if base else None, c["command"], relaxed)
        for v in c["variants"]:
            matches = [b for b in (base["variants"] if base else []) if b.get("mode") == v.get("mode")]
            relax_fields(v["response"], matches[0]["response"] if matches else None,
                         f"{c['command']} ({v.get('mode')})", relaxed)
    return relaxed


def load_baseline() -> tuple[dict[str, Any], dict[str, Any]]:
    """The vendored baseline and its source record, validated."""
    if not BASELINE_JSON.is_file():
        raise ContractError(f"{BASELINE_JSON.relative_to(ROOT)} is missing (vendor it with --baseline-from)")
    baseline = json.loads(BASELINE_JSON.read_text(encoding="utf-8"))
    validate(baseline, BASELINE_JSON.relative_to(ROOT))
    if not BASELINE_SOURCE_JSON.is_file():
        raise ContractError(f"{BASELINE_SOURCE_JSON.relative_to(ROOT)} is missing (vendor with --baseline-from)")
    record = json.loads(BASELINE_SOURCE_JSON.read_text(encoding="utf-8"))
    for key in ("ws_hash", "models_hash"):
        if record.get(key) != baseline[key]:
            raise ContractError(f"{BASELINE_SOURCE_JSON.relative_to(ROOT)} records {key} {str(record.get(key))[:12]}, "
                                f"the baseline has {baseline[key][:12]} (vendor with --baseline-from)")
    if not record.get("server_version"):
        raise ContractError(f"{BASELINE_SOURCE_JSON.relative_to(ROOT)} records no server_version")
    return baseline, record


def load_released() -> dict[str, Any] | None:
    """The latest release's contract, validated against its source record; None when it isn't vendored."""
    if not RELEASED_JSON.is_file():
        return None
    released = json.loads(RELEASED_JSON.read_text(encoding="utf-8"))
    validate(released, RELEASED_JSON.relative_to(ROOT))
    if not RELEASED_SOURCE_JSON.is_file():
        raise ContractError(f"{RELEASED_SOURCE_JSON.relative_to(ROOT)} is missing (vendor with --released-from)")
    record = json.loads(RELEASED_SOURCE_JSON.read_text(encoding="utf-8"))
    for key in ("ws_hash", "models_hash"):
        if record.get(key) != released[key]:
            raise ContractError(f"{RELEASED_SOURCE_JSON.relative_to(ROOT)} records {key} "
                                f"{str(record.get(key))[:12]}, the file has {released[key][:12]} "
                                "(vendor with --released-from)")
    return released


# ---- Swift output ----------------------------------------------------------------------------------------------

def source_hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def canonical_hash(value: Any) -> str:
    # Same canonical form as the server (core/usage/src/contract/Export.cpp).
    return source_hash(json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False))


def header(contract: dict[str, Any], text: str, what: str) -> list[str]:
    return [
        f"{GENERATED_MARK} from contract/wsContract.json: {what}. Do not edit.",
        "// Refresh from the server with `python3 tools/gen-contract.py --from <server repo>`.",
        f"// contract_version {contract['contract_version']}, ws_hash {contract['ws_hash']}",
        f"// models_hash {contract['models_hash']}",
        f"// source sha256 {source_hash(text)}",
    ]


def swift_text(text: str, indent: int) -> list[str]:
    """A string literal; one too long for a line becomes a multi-line literal with line continuations."""
    pad = " " * indent
    single = pad + swift_string(text)
    if len(single) <= LINE_LIMIT:
        return [single]
    body = text.replace("\\", "\\\\").replace('"""', '\\"""')
    lines: list[str] = []
    line = ""
    for word in body.split(" "):
        # A continued line keeps its separating space at the start of the next line (never trailing whitespace).
        piece = word if not line else " " + word
        if line and len(pad) + len(line) + len(piece) + 2 > LINE_LIMIT:
            lines.append(line + "\\")
            line = " " + word
        else:
            line += piece
    lines.append(line)
    return [pad + '"""'] + [pad + l for l in lines] + [pad + '"""']


def grouped_switch(commands: list[Command], value_of: Callable[[Command], Any],
                   render: Callable[[Any, int], list[str]], indent: int, default: str | None = None) -> list[str]:
    """A switch over WsCommand with one `case` per distinct value (cases listed in contract order). `render` turns a
    value into the lines of its expression at an indent."""
    pad = " " * indent
    groups: dict[str, list[str]] = {}
    order: list[str] = []
    for c in commands:
        v = value_of(c)
        if default is not None and render(v, 0) == [default]:
            continue
        key = json.dumps(v, sort_keys=True)
        if key not in groups:
            groups[key] = []
            order.append(key)
        groups[key].append("." + escaped(c.case))
    out = [f"{pad}switch self {{"]
    for key in order:
        out.extend(wrap_list("case ", groups[key], ":", indent))
        out.extend(render(json.loads(key), indent + 4))
    if default is not None:
        out.append(f"{pad}default: {default}")
    out.append(f"{pad}}}")
    return out


def confirmations_expr(value: list[dict[str, Any]], indent: int) -> list[str]:
    pad = " " * indent
    if not value:
        return [pad + "[]"]
    out = [pad + "["]
    for c in value:
        accept = swift_string(c["accept_field"]) if c.get("accept_field") else "nil"
        out.append(f"{pad}    WsConfirmation(")
        out.append(f"{pad}        code: {swift_string(c['code'])}, acceptField: {accept},")
        summary = swift_text(c.get("description", ""), indent + 12)
        if len(summary) == 1 and len(pad) + 17 + len(summary[0].strip()) <= LINE_LIMIT:
            out.append(f"{pad}        summary: {summary[0].strip()}")
        else:
            out.append(f"{pad}        summary:")
            out.extend(summary)
        out.append(f"{pad}    ),")
    out.append(pad + "]")
    return out


def protocol_lines(contract: dict[str, Any]) -> list[str]:
    """The daemon's protocol range and capabilities (contract_version 3's `protocol` and `capabilities`): what the
    daemon this contract came from speaks and announces in `meta.hello`. Absent (nil, empty) before version 3."""
    proto = contract.get("protocol") or {}
    low, high = proto.get("min"), proto.get("max", proto.get("version"))
    if (low is None) != (high is None) or (low is not None and not (isinstance(low, int) and isinstance(high, int))):
        raise ContractError("`protocol` needs integer min and version (or max)")
    rng = f"{low}...{high}" if low is not None else "nil"
    out = [
        "",
        "    /// The protocol versions the daemon this contract came from speaks (contract `protocol`; nil before",
        "    /// contract_version 3). This build's own range is `WsProtocol.supported`.",
        f"    public static let serverProtocol: ClosedRange<Int>? = {rng}",
        "    /// The capabilities that daemon announces in `meta.hello` (contract `capabilities`), each with the release",
        "    /// that introduced it; empty before contract_version 3.",
    ]
    caps = contract.get("capabilities") or []
    for c in caps:
        if not c.get("name") or not isinstance(c.get("name"), str):
            raise ContractError("a capability without a name")
    entries = [f"{swift_string(c['name'])}: {swift_string(str(c.get('since', '')))}" for c in caps]
    if entries:
        out.append("    public static let capabilities: [String: String] = [")
        for e in entries:
            out.append(f"        {e},")
        out.append("    ]")
    else:
        out.append("    public static let capabilities: [String: String] = [:]")
    return out


def generate_contract_swift(book: Book, text: str) -> str:
    contract = book.contract
    commands = book.commands
    out = header(contract, text, "the ws command book as Swift")
    out += [
        "",
        "/// The contract this code was generated from. `meta.contract.get` answers the daemon's own `ws_hash` and",
        "/// `models_hash`: when one differs, the daemon was built from another command book (commands may have changed",
        "/// shape) or serializes its models differently.",
        "public enum WsContract {",
        f"    public static let contractVersion = {contract['contract_version']}",
        f"    public static let wsHash = {swift_string(contract['ws_hash'])}",
        f"    public static let modelsHash = {swift_string(contract['models_hash'])}",
        "",
        "    /// The compatibility baseline (contract/compat-baseline.json): the oldest daemon release this build supports.",
        "    /// Response members the current contract requires but the baseline doesn't guarantee are optional in the",
        f"    /// generated types ({len(book.relaxed)}, `relaxedMembers`).",
        f"    public static let baselineServerVersion = {swift_string(str(book.baseline_record.get('server_version', '')))}",
        f"    public static let baselineWsHash = {swift_string(str(book.baseline_record.get('ws_hash', '')))}",
        "    /// `Model.member` and `command.member` paths (nested inline objects dotted further).",
    ]
    out += wrap_list("public static let relaxedMembers: [String] = [", [swift_string(r) for r in book.relaxed], "]", 4)
    out += protocol_lines(contract)
    out += [
        "}",
        "",
        "/// The server models the book names (`User`, `FsEntry`, ...), as the daemon's serializers write them",
        f"/// ({len(book.models)}). Enum-like strings stay `String` with their known values alongside.",
        "public enum WsModel {}",
        "",
        "/// Request types, namespaced like the command names: `auth.user.change_password` is",
        "/// `Ws.Auth.User.ChangePassword`. Each one ties a `WsCommand` to its `Payload` and `Response`.",
        "public enum Ws {}",
        "",
        f"/// Every command the contract types ({len(commands)}). Commands the daemon has but the contract doesn't",
        "/// type yet go through `WsClient.send(command:payload:)`.",
        "public enum WsCommand: String, CaseIterable, Sendable {",
    ]
    for c in commands:
        out.extend(doc_lines(c.raw["description"], 4))
        out.append(f"    case {escaped(c.case)} = {swift_string(c.name)}")

    out += ["", "    /// What the session must be before the router runs the command.",
            "    public var auth: WsAuth {"]
    out += grouped_switch(commands, lambda c: c.raw["auth"], lambda v, i: [" " * i + f".{escaped(value_name(v))}"], 8)
    out += ["    }", "",
            "    /// How long a client waits before reporting \"no answer yet\" (never \"failed\": the daemon may",
            "    /// still be working on it).",
            "    public var clientTimeout: Duration {"]
    out += grouped_switch(commands, lambda c: c.raw["client_timeout_ms"],
                          lambda v, i: [" " * i + f".milliseconds({v})"], 8)
    out += ["    }", "",
            "    /// The `OperationSpec` the command runs, when it is one of the daemon's catalogued operations.",
            "    public var operation: String? {"]
    out += grouped_switch(commands, lambda c: c.raw["operation"],
                          lambda v, i: [" " * i + ("nil" if v is None else swift_string(v))], 8, default="nil")
    out += ["    }", "",
            "    /// The refusals the command can answer with: its `refusalKinds` plus its `confirmations` codes.",
            "    public var refusalCodes: [String] {"]
    out += grouped_switch(commands, lambda c: c.raw["refusal_codes"],
                          lambda v, i: wrap_list("[", [swift_string(x) for x in v], "]", i), 8)
    out += ["    }", "",
            "    /// The generic refusal kinds it can answer with: `denied`, `not_found`, `invalid`, `conflict` (ERROR with",
            "    /// that `data.code`), `unauthorized` (the router refused) and `error` (ERROR without a code, by design).",
            "    public var refusalKinds: [String] {"]
    out += grouped_switch(commands, lambda c: c.raw.get("refusal_kinds", []),
                          lambda v, i: wrap_list("[", [swift_string(x) for x in v], "]", i), 8)
    out += ["    }", "",
            "    /// The NeedsConfirmation refusals it can answer with (`WsError.needsConfirmation`) and the payload member",
            "    /// a resend sets to accept each; `confirmation(_:)` looks one up by code.",
            "    public var confirmations: [WsConfirmation] {"]
    out += grouped_switch(commands, lambda c: c.raw.get("confirmations", []), confirmations_expr, 8, default="[]")
    out += ["    }", "",
            "    /// The command book's description.",
            "    public var summary: String {",
            "        switch self {"]
    for c in commands:
        out.append(f"        case .{escaped(c.case)}:")
        out.extend(swift_text(c.raw["description"], 12))
    out += ["        }", "    }", "}"]
    return "\n".join(out) + "\n"


def generate_commands_swift(book: Book, segment: str, commands: list[Command], text: str) -> str:
    command_names = {c.name for c in book.commands}
    out = header(book.contract, text, f"the `{segment}.*` requests")
    out.append("")
    # Namespaces: every dotted prefix that is not itself a command.
    seen: set[str] = set()
    for c in commands:
        parts = c.name.split(".")
        for i in range(1, len(parts)):
            prefix = ".".join(parts[:i])
            if prefix not in command_names and prefix not in seen:
                seen.add(prefix)
                ns = [type_name(p) for p in parts[:i]]
                out.append(f"extension {'.'.join(['Ws'] + ns[:-1])} {{ public enum {ns[-1]} {{}} }}")
    for c in commands:
        out.append("")
        out.append(f"extension {'.'.join(['Ws'] + c.segments[:-1])} {{")
        out.extend(c.forms[0].lines(4))
        out.append("}")
        for form in c.forms[1:]:
            out.append("")
            out.append(f"extension {c.swift_path} {{")
            out.extend(form.lines(4))
            out.append("}")
    return "\n".join(out) + "\n"


def model_files(book: Book) -> list[tuple[str, list[Model]]]:
    """Models grouped by initial, consecutive initials merged until a file is big enough: (A-C, models)."""
    by_initial: dict[str, list[tuple[Model, list[str]]]] = {}
    for m in sorted(book.models.values(), key=lambda m: m.name):
        lines = ["", "extension WsModel {", *m.struct.lines(4), "}"]
        by_initial.setdefault(m.name[0].upper(), []).append((m, lines))
    files: list[tuple[list[str], list[tuple[Model, list[str]]]]] = []
    for initial, entries in by_initial.items():
        size = sum(len(lines) for _, lines in entries)
        if files and sum(len(l) for _, l in files[-1][1]) + size <= MODELS_FILE_LINES:
            files[-1][0].append(initial)
            files[-1][1].extend(entries)
        else:
            files.append(([initial], list(entries)))
    out = []
    for initials, entries in files:
        label = initials[0] if len(initials) == 1 else f"{initials[0]}-{initials[-1]}"
        out.append((label, entries))
    return out


def generate_models_swift(book: Book, label: str, entries: list[tuple[Model, list[str]]], text: str) -> str:
    out = header(book.contract, text, f"the server models {label}")
    for _, lines in entries:
        out.extend(lines)
    return "\n".join(out) + "\n"


# ---- samples (test fixtures) -----------------------------------------------------------------------------------

def int_sample(spec: dict[str, Any]) -> int:
    value = spec.get("minimum", 0) + 1
    return min(value, spec["maximum"]) if "maximum" in spec else value


def sample_field(raw: dict[str, Any], full: bool, models: dict[str, Model]) -> Any:
    if not full and raw.get("required", True) and "null" in raw["types"]:
        return None
    return sample_shape(raw, full, models)


def sample_shape(spec: dict[str, Any], full: bool, models: dict[str, Model]) -> Any:
    if spec.get("one_of"):
        # The first alternative: decoding tries them in order, so the sample round-trips as itself.
        return sample_shape(spec["one_of"][0], full, models)
    t = [t for t in spec["types"] if t != "null"][0]
    if t == "string":
        return (spec.get("enum") or ["x"])[0]
    if t == "integer":
        return int_sample(spec)
    if t == "number":
        return 1.5
    if t == "boolean":
        return True
    if t == "object":
        if spec.get("model"):
            return sample_object(models[spec["model"]].raw["fields"], full, models)
        if spec.get("fields"):
            return sample_object(spec["fields"], full, models)
        if spec.get("values"):
            return {"k": sample_shape(spec["values"], full, models)} if full else {}
        return {"k": "v"} if full else {}
    if t == "array":
        if not full:
            return []
        if spec.get("element"):
            return [sample_shape(spec["element"], full, models)]
        items = spec.get("items", "")
        if items == "string":
            return [(spec.get("item_enum") or ["x"])[0]]
        if items == "integer":
            return [int_sample(spec)]
        if items == "number":
            return [1.5]
        if items == "boolean":
            return [True]
        if items == "object":
            if spec.get("model"):
                return [sample_object(models[spec["model"]].raw["fields"], full, models)]
            return [sample_object(spec["fields"], full, models) if spec.get("fields") else {"k": "v"}]
        return ["x"]
    raise ContractError(f"no sample for type {t!r}")


def sample_object(fields: list[dict[str, Any]], full: bool, models: dict[str, Model]) -> dict[str, Any]:
    # The minimal sample leaves out what an older daemon may leave out: it must decode without them.
    return {f["name"]: sample_field(f, full, models) for f in fields
            if full or (f["required"] and not f.get(RELAXED))}


def sample_literal(value: Any, indent: int) -> list[str]:
    """A raw string literal holding `value` as JSON: compact when it fits, else pretty-printed over several lines."""
    pad = " " * indent
    compact = json.dumps(value, separators=(",", ":"), sort_keys=True, ensure_ascii=False)
    if len(pad) + len(compact) + 5 <= LINE_LIMIT:
        return [f'{pad}#"{compact}"#,']
    pretty = json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False).splitlines()
    return [f'{pad}#"""'] + [pad + line for line in pretty] + [f'{pad}"""#,']


def generate_samples(book: Book, text: str) -> str:
    models = book.models
    out = header(book.contract, text, "JSON samples for VHContractTests")
    out += ["", "import VHContract", "",
            "/// A minimal (required members only) and a full sample per payload and response, built from the",
            "/// contract.",
            "/// The input `none`/`token` commands send a null payload.",
            "let contractSamples: [ContractSample] = ["]
    for c in book.commands:
        for form in c.forms:
            if form.payload is not None:
                fields = form.payload.fields_raw()
                payload = [sample_object(fields, False, models), sample_object(fields, True, models)]
            else:
                payload = [{}, {}] if form.payload_input else [None, None]
            response = [sample_object(form.response_raw, False, models),
                        sample_object(form.response_raw, True, models)]
            out.append("    ContractSample(")
            out.append(f"        {form.swift_path}.self,")
            out.append("        payload: [")
            for value in payload:
                out.extend(sample_literal(value, 12))
            out.append("        ],")
            out.append("        response: [")
            for value in response:
                out.extend(sample_literal(value, 12))
            out.append("        ]")
            out.append("    ),")
    out.append("]")
    return "\n".join(out) + "\n"


def generate_model_samples(book: Book, text: str) -> str:
    models = book.models
    out = header(book.contract, text, "model samples for VHContractTests")
    out += ["", "import VHContract", "",
            "/// A minimal (required members only) and a full sample per model, and per merge patch (minimal: no",
            "/// members), built from the contract.",
            "let modelSamples: [ModelSample] = ["]
    entries: list[tuple[str, Any, Any]] = []
    for m in models.values():
        full = sample_object(m.raw["fields"], True, models)
        entries.append((model_type(m.name), sample_object(m.raw["fields"], False, models), full))
        if m.struct.needs_patch:
            entries.append((patch_type(m.name), {}, full))
    for swift, minimal, full in entries:
        out.append("    ModelSample(")
        out.append(f"        {swift}.self,")
        out.append("        minimal:")
        lines = sample_literal(minimal, 12)
        lines[-1] = lines[-1].rstrip(",") + ","
        out.extend(lines)
        out.append("        full:")
        lines = sample_literal(full, 12)
        lines[-1] = lines[-1].rstrip(",")
        out.extend(lines)
        out.append("    ),")
    out.append("]")
    return "\n".join(out) + "\n"


# ---- CLI -------------------------------------------------------------------------------------------------------

def validate(contract: dict[str, Any], label: Any = "contract/wsContract.json") -> None:
    for key in ("contract_version", "ws_hash", "ws", "models_hash", "models"):
        if key not in contract:
            raise ContractError(f"{label} has no {key!r} (contract_version 2 or newer is needed)")
    if contract["contract_version"] not in CONTRACT_VERSIONS:
        raise ContractError(f"{label}: contract_version {contract['contract_version']} is not one this generator "
                            f"knows ({sorted(CONTRACT_VERSIONS)})")
    # Catches a hand-edited vendored copy.
    for section in ("ws", "models"):
        if canonical_hash(contract[section]) != contract[f"{section}_hash"]:
            raise ContractError(f"{label} does not match its {section}_hash (edited by hand?)")


def outputs(text: str) -> dict[Path, str]:
    contract = json.loads(text)
    validate(contract)
    baseline, record = load_baseline()
    book = Book(contract, baseline, record, load_released())
    files: dict[Path, str] = {SWIFT_DIR / "WsContract.swift": generate_contract_swift(book, text)}
    for label, entries in model_files(book):
        files[SWIFT_DIR / f"WsModel+{label}.swift"] = generate_models_swift(book, label, entries, text)
    segments: dict[str, list[Command]] = {}
    for c in book.commands:
        segments.setdefault(c.name.split(".")[0], []).append(c)
    for segment, commands in segments.items():
        files[SWIFT_DIR / f"Ws+{type_name(segment)}.swift"] = generate_commands_swift(book, segment, commands, text)
    files[SAMPLES_DIR / "ContractSamples.swift"] = generate_samples(book, text)
    files[SAMPLES_DIR / "ModelSamples.swift"] = generate_model_samples(book, text)
    return files


def relaxed_count(text: str) -> int:
    baseline, _ = load_baseline()
    contract = json.loads(text)
    relaxed = relax(contract, baseline)
    released = load_released()
    if released is not None:
        relaxed += [path for path in relax(contract, released) if path not in relaxed]
    return len(relaxed)


def stale_files(generated: dict[Path, str]) -> list[Path]:
    """Generated files a previous contract produced that this one doesn't."""
    stale = []
    for directory in (SWIFT_DIR, SAMPLES_DIR):
        for path in sorted(directory.glob("*.swift")) if directory.is_dir() else []:
            if path not in generated and path.read_text(encoding="utf-8").startswith(GENERATED_MARK):
                stale.append(path)
    return stale


def check_source(contract: dict[str, Any]) -> None:
    if not SOURCE_JSON.is_file():
        return
    record = json.loads(SOURCE_JSON.read_text(encoding="utf-8"))
    for key in ("ws_hash", "models_hash"):
        if key in record and record[key] != contract[key]:
            raise ContractError(f"contract/SOURCE.json records {key} {record[key][:12]}, the contract has "
                                f"{contract[key][:12]} (vendor with --from)")


def git(server: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(server), *args], check=True, capture_output=True, text=True).stdout.strip()


def vendor(server: Path, note: str | None) -> None:
    source = server / SERVER_CONTRACT
    if not source.is_file():
        raise ContractError(f"{source} not found (is {server} the vaulthalla repository?)")
    text = source.read_text(encoding="utf-8")
    contract = json.loads(text)
    validate(contract)
    shutil.copyfile(source, CONTRACT_JSON)
    version = (server / "VERSION").read_text(encoding="utf-8").strip() if (server / "VERSION").is_file() else None
    commit = git(server, "rev-parse", "--short", "HEAD")
    if git(server, "status", "--porcelain", "--", SERVER_CONTRACT):
        commit += "+uncommitted"
    branch = git(server, "rev-parse", "--abbrev-ref", "HEAD")
    record: dict[str, Any] = {"server_version": version, "server_commit": commit, "server_branch": branch,
                              "source": SERVER_CONTRACT, "contract_version": contract["contract_version"],
                              "ws_hash": contract["ws_hash"], "models_hash": contract["models_hash"]}
    if note:
        record["note"] = note
    SOURCE_JSON.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    print(f"vendored {SERVER_CONTRACT} from {server} (server {version}, {branch} {commit})")


def vendor_baseline(server: Path, ref: str) -> None:
    """Writes the server's ws contract at `ref` (a release tag) as the compatibility baseline."""
    text = subprocess.run(["git", "-C", str(server), "show", f"{ref}:{SERVER_CONTRACT}"], check=True,
                          capture_output=True, text=True).stdout
    contract = json.loads(text)
    validate(contract, f"{ref}:{SERVER_CONTRACT}")
    BASELINE_JSON.write_text(text, encoding="utf-8")
    try:
        version = git(server, "show", f"{ref}:VERSION")
    except subprocess.CalledProcessError:
        version = ref.removeprefix("v")
    record: dict[str, Any] = {
        "server_version": version, "server_ref": ref, "server_commit": git(server, "rev-parse", "--short",
                                                                            f"{ref}^{{commit}}"),
        "source": SERVER_CONTRACT, "contract_version": contract["contract_version"], "ws_hash": contract["ws_hash"],
        "models_hash": contract["models_hash"],
        "note": "Compatibility baseline: the oldest daemon release Desktop supports. Response members the current "
                "contract requires but this one doesn't guarantee are generated optional (tools/gen-contract.py). "
                f"Vendored with: git -C <server repo> show {ref}:{SERVER_CONTRACT}",
    }
    BASELINE_SOURCE_JSON.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    print(f"vendored the compatibility baseline from {server} at {ref} (server {version})")


def vendor_released(server: Path, ref: str) -> None:
    """Writes the server's ws contract at `ref` (the newest release tag) as the latest-release contract."""
    text = subprocess.run(["git", "-C", str(server), "show", f"{ref}:{SERVER_CONTRACT}"], check=True,
                          capture_output=True, text=True).stdout
    contract = json.loads(text)
    validate(contract, f"{ref}:{SERVER_CONTRACT}")
    RELEASED_JSON.write_text(text, encoding="utf-8")
    try:
        version = git(server, "show", f"{ref}:VERSION")
    except subprocess.CalledProcessError:
        version = ref.removeprefix("v")
    record: dict[str, Any] = {
        "server_version": version, "server_ref": ref,
        "server_commit": git(server, "rev-parse", "--short", f"{ref}^{{commit}}"),
        "source": SERVER_CONTRACT, "contract_version": contract["contract_version"], "ws_hash": contract["ws_hash"],
        "models_hash": contract["models_hash"],
        "note": "Latest release: response members newer than this, on commands and models it already has, are "
                "generated optional (tools/gen-contract.py). Vendor again at every server release. "
                f"Vendored with: git -C <server repo> show {ref}:{SERVER_CONTRACT}",
    }
    RELEASED_SOURCE_JSON.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    print(f"vendored the latest release's contract from {server} at {ref} (server {version})")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true",
                      help="exit 1 when the contract doesn't match its hashes or the committed Swift drifts from it")
    mode.add_argument("--from", dest="server", metavar="SERVER_REPO",
                      help="copy the server's generated contract into contract/, then regenerate")
    parser.add_argument("--note", help="with --from: a note recorded in contract/SOURCE.json")
    parser.add_argument("--baseline-from", metavar="SERVER_REPO",
                        help="vendor the compatibility baseline from the server repository (with --baseline-ref)")
    parser.add_argument("--baseline-ref", metavar="TAG", help="with --baseline-from: the release tag (v1.17.0)")
    parser.add_argument("--released-from", metavar="SERVER_REPO",
                        help="vendor the latest release's contract from the server repository (with --released-ref)")
    parser.add_argument("--released-ref", metavar="TAG", help="with --released-from: the newest release tag (v1.30.0)")
    args = parser.parse_args(argv)
    if args.note and not args.server:
        parser.error("--note goes with --from")
    if bool(args.baseline_from) != bool(args.baseline_ref):
        parser.error("--baseline-from and --baseline-ref go together")
    if args.baseline_from and args.check:
        parser.error("--baseline-from doesn't go with --check")
    if bool(args.released_from) != bool(args.released_ref):
        parser.error("--released-from and --released-ref go together")
    if args.released_from and args.check:
        parser.error("--released-from doesn't go with --check")

    try:
        if args.baseline_from:
            vendor_baseline(Path(args.baseline_from).expanduser().resolve(), args.baseline_ref)
        if args.released_from:
            vendor_released(Path(args.released_from).expanduser().resolve(), args.released_ref)
        if args.server:
            vendor(Path(args.server).expanduser().resolve(), args.note)
        text = CONTRACT_JSON.read_text(encoding="utf-8")
        contract = json.loads(text)
        generated = outputs(text)
        if args.check:
            check_source(contract)
    except (ContractError, OSError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        print(f"gen-contract: {error}", file=sys.stderr)
        return 1

    stale = stale_files(generated)
    if args.check:
        drift = [f"{p.relative_to(ROOT)}: no longer generated (delete it)" for p in stale]
        for path, expected in generated.items():
            committed = path.read_text(encoding="utf-8") if path.exists() else ""
            if committed != expected:
                diff = list(difflib.unified_diff(committed.splitlines(), expected.splitlines(),
                                                 f"{path.relative_to(ROOT)} (committed)",
                                                 f"{path.relative_to(ROOT)} (generated)", lineterm="", n=1))
                changed = sum(1 for d in diff if d[:1] in "+-" and d[:3] not in ("+++", "---"))
                shown = diff[:40] + ([f"... ({len(diff) - 40} more diff lines)"] if len(diff) > 40 else [])
                drift.append(f"{path.relative_to(ROOT)}: {changed} lines differ\n" + "\n".join(shown))
        if drift:
            print("contract drift: the committed Swift is not what contract/wsContract.json generates", file=sys.stderr)
            for d in drift:
                print(d, file=sys.stderr)
            print("fix: python3 tools/gen-contract.py", file=sys.stderr)
            return 1
        print(f"contract: ws_hash and models_hash match contract/wsContract.json and the compatibility baseline "
              f"(contract/compat-baseline.json); the {len(generated)} generated files match them")
        return 0

    for path in stale:
        path.unlink()
    for path, content in generated.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    print(f"wrote {len(generated)} files under {SWIFT_DIR.relative_to(ROOT)} and {SAMPLES_DIR.relative_to(ROOT)} "
          f"({len(contract['ws'])} commands, {len(contract['models'])} models, ws_hash {contract['ws_hash'][:12]}, "
          f"models_hash {contract['models_hash'][:12]}; {relaxed_count(text)} response members optional against the "
          f"baseline)" + (f"; removed {len(stale)} stale" if stale else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
