#!/usr/bin/env python3
"""Keeps the translations of an app in step with its code.

Finds every L("...") and say("...") in Sources/, writes en.lproj from them and checks that the other
languages beside it hold the same keys with the same values in them. Exit 1 when a translation is
missing, left over or takes other values, or when a text is not one plain literal.

    Scripts/release/localize.py           write en.lproj, sort and check the other languages
    Scripts/release/localize.py --check   write nothing
    Scripts/release/localize.py --keys    print the keys and their files as JSON, read no tables

The tables are the one Sources/*/Resources/<language>.lproj/Localizable.strings of the app. A key is
the English text with "%@" for each value; "%@ file|%@ files" is a number with its word, which has
three forms (1, 2, 5) in Russian and Ukrainian. "%2$@" in a translation takes the second value.
"""
import glob, json, os, re, sys

NAMES = {"en": "English: written by Scripts/release/localize.py from the code."}
FORMS = {"ru": 3, "uk": 3}  # every other language has two
CALL = re.compile(r'(?<![\w.])(?<!func )(?:L|(?:\w+\.)?say)\(')
FIRST = re.compile(r'(?:[^"\n]*?, )?"')
LINE = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";\s*$')
VALUE = re.compile(r"%(?:\d\$)?@")


def literal(text, i):
    """The key of the string literal that opens at i: every value in it is "%@"."""
    key, i = "", i + 1
    while text[i] != '"':
        if text.startswith("\\(", i):
            key, i, depth = key + "%@", i + 2, 1
            while depth:
                if text[i] == '"':
                    i = literal(text, i)[1]
                    continue
                depth += {"(": 1, ")": -1}.get(text[i], 0)
                i += 1
        elif text[i] == "\\":
            key, i = key + unquote(text[i:i + 2]), i + 2
        else:
            key, i = key + text[i], i + 1
    return key, i + 1


def keys(root):
    """The keys in the order of the code, and the calls whose text cannot be found by reading it."""
    found, odd = {}, []
    for path in sorted(glob.glob(os.path.join(root, "Sources/**/*.swift"), recursive=True)):
        with open(path, encoding="utf-8") as file:
            text = "\n".join("" if line.lstrip().startswith("//") else line for line in file.read().split("\n"))
        for call in CALL.finditer(text):
            first = FIRST.match(text, call.end())
            key, end = literal(text, first.end() - 1) if first else ("", call.end())
            if first and text[end:].lstrip().startswith(")"):
                found.setdefault(key, os.path.basename(path))
            elif call.group().startswith("L("):
                odd.append(f"{os.path.basename(path)}:{text.count(chr(10), 0, call.start()) + 1}: L() takes one plain literal")
    return found, odd


def quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def unquote(text):
    return re.sub(r"\\(.)", lambda m: {"n": "\n"}.get(m.group(1), m.group(1)), text)


def read(path):
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as file:
        lines = [LINE.match(line.strip()) for line in file]
    return {unquote(m.group(1)): unquote(m.group(2)) for m in lines if m}


def render(language, table, order):
    lines, source = [f"/* {NAMES.get(language, language)} */"], None
    for key, file in order.items():
        if file != source:
            source = file
            lines.append(f"\n/* {file} */")
        lines.append(f"{quote(key)} = {quote(table[key])};")
    return "\n".join(lines) + "\n"


def places(text):
    """Which values a text takes: "%@" the next one, "%2$@" the second."""
    out, following = [], 1
    for value in VALUE.findall(text):
        out.append(int(value[1]) if value[1].isdigit() else following)
        following += value == "%@"
    return sorted(out)


def faults(language, table, order):
    count = FORMS.get(language, 2)
    for key, file in order.items():
        if key not in table:
            yield f"missing {key!r} ({file})"
        elif "|" in key:
            forms = table[key].split("|")
            if len(forms) != count or any(len(VALUE.findall(form)) != 1 for form in forms):
                yield f"needs {count} forms with one number each: {key!r}"
        elif places(key) != places(table[key]):
            yield f"other values in {key!r}"
    for key in table:
        if key not in order:
            yield f"no longer in the code {key!r}"


def main():
    root = os.getcwd()
    order, odd = keys(root)
    if "--keys" in sys.argv:
        for fault in odd:
            print(fault, file=sys.stderr)
        print(json.dumps(order, ensure_ascii=False, indent=1))
        sys.exit(1 if odd else 0)
    found = glob.glob(os.path.join(root, "Sources/*/Resources/en.lproj/Localizable.strings"))
    if len(found) != 1:
        sys.exit(f"Run it in the folder of an app with one Sources/*/Resources/en.lproj/Localizable.strings; found {len(found)}.")
    write, failed = "--check" not in sys.argv, bool(odd)
    for fault in odd:
        print(fault)
    folder = os.path.dirname(os.path.dirname(found[0]))
    for path in sorted(glob.glob(os.path.join(folder, "*.lproj/Localizable.strings"))):
        language, table = os.path.basename(os.path.dirname(path)).split(".")[0], read(path)
        if language == "en" and write:
            table = {key: key for key in order}
        wrong = [f"run localize.py: {key!r}" for key in set(table) ^ set(order)] if language == "en" else list(faults(language, table, order))
        for fault in wrong:
            print(f"{language}: {fault}")
        failed = failed or bool(wrong)
        if write and not wrong:
            with open(path, "w", encoding="utf-8") as file:
                file.write(render(language, table, order))
    print(f"{len(order)} phrases")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
