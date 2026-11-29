"""
ScholarScript MCQ Formatter v3 — safe, line-based, idempotent.

Normalizes messy ingested markdown into the canonical test-ready format:
    **N.** question stem
    (A) option
    (B) option
    (C) option
    (D) option

Design goals (lessons from production incidents):
  - Idempotent: running it twice changes nothing.
  - Never truncates or fuses option (D) (the old regex-based version did).
  - Never splits "(A):"-style inline labels (Assertion/Reason questions).
  - Never touches ordering lists like "(1) (A), (C), (B), (D)".
  - Never rewrites answer-key tables (lines starting with "|").
  - Repairs double-mangled headings produced by fix_tables.py
    ("## ## X", "## # X", "## 42. Question...", "## Item | other").

Run after `scholarscript ingest` and `fix_tables.py`.
"""
import re
import sys
from pathlib import Path

CONTENT_DIRS = [
    Path("content") / "papers",
    Path("content") / "creative-writing",
]

NBSP = "\u00a0"

# "(A)" option marker. Only matches when followed by whitespace or end of
# line, so "(A):" inline labels (Assertion questions) and "(A)," entries
# inside ordering lists are never treated as option starts.
MARKER = re.compile(r"\(([A-D])\)(?=\s|$)")
BOLD_Q = re.compile(r"\*\*(\d{1,3})\.\*\*")
PLAIN_Q = re.compile(r"^(\d{1,3})\.\s*(.*)$")
HEAD_Q = re.compile(r"^#{1,6}\s+(\d{1,3})\.\s*(.*)$")
OPTION_START = re.compile(r"^\s*\(A\)\s")


def _prev_nonspace(line, pos):
    i = pos - 1
    while i >= 0 and line[i].isspace():
        i -= 1
    return line[i] if i >= 0 else ""


def structural_markers(line):
    """Option markers that appear in strict A->B->C->D order.

    Inline references like 'Both (A) and (R) are true' and ordering lists
    like '(1) (A), (C), (B), (D)' break the sequence and are ignored.
    """
    result = []
    exp = 0
    for m in MARKER.finditer(line):
        s = m.start()
        if s > 0 and _prev_nonspace(line, s) == ",":
            continue  # part of a comma-separated list
        if m.group(1) == "ABCD"[exp]:
            result.append(m)
            exp += 1
            if exp == 4:
                break
    return result


def normalize_whitespace(text: str) -> str:
    return text.replace(NBSP, " ")


def fix_double_headings(text: str) -> str:
    """'## ## Heading' -> '## Heading'  (double-mangled by fix_tables)."""
    return re.sub(r"(?m)^(#{1,6})\s+(#{1,6})\s+", r"\2 ", text)


def unhead_piped(text: str) -> str:
    """'## Alexander Pope | b. Paradise Lost' -> 'Alexander Pope | b. Paradise Lost'

    Only when the right-hand side starts with a list label like 'b. ' —
    the signature of a list item that was mangled into a heading.
    Legitimate headings containing a pipe are left alone.
    """
    return re.sub(
        r"(?m)^#{1,6}\s+([^\n#]*?\s\|\s*[a-dA-D]\.\s[^\n]*?)\s*$",
        r"\1",
        text,
    )


def split_line(line: str) -> list:
    """Split a crammed line into one line per option / question marker."""
    markers = structural_markers(line)
    cuts = [0]
    # bold question numbers starting mid-line
    for m in BOLD_Q.finditer(line):
        s = m.start()
        if s > 0 and line[s - 1].isspace() and line[:s].strip():
            cuts.append(s)
    if len(markers) >= 2:
        for m in markers:
            s = m.start()
            if s > 0 and line[s - 1].isspace() and line[:s].strip():
                cuts.append(s)
        # plain question number sandwiched between options:
        # "... (D) blah 12. Next question (A) ..."
        first, last = markers[0].start(), markers[-1].end()
        for m in re.finditer(r"(?<=\s)\d{1,3}\.\s(?=\S)", line):
            if first < m.start() < last:
                cuts.append(m.start())
    cuts = sorted(set(cuts))
    if len(cuts) <= 1:
        return [line]
    pieces = []
    for i, s in enumerate(cuts):
        e = cuts[i + 1] if i + 1 < len(cuts) else len(line)
        pieces.append(line[s:e].rstrip())
    return [p for p in pieces if p.strip()]


def split_crammed_lines(lines: list) -> list:
    for _ in range(3):  # fixpoint; splitting never grows text unboundedly
        new_lines = []
        for line in lines:
            new_lines.extend(split_line(line))
        if new_lines == lines:
            break
        lines = new_lines
    return lines


def bold_numbering(lines: list) -> list:
    """Bold plain 'N.' question starts, in strict sequential order.

    A plain or heading-mangled numbered line is only treated as a question
    when its number is exactly the next expected one AND an (A) option line
    follows within the same block. Legitimate numbered headings
    ('### 1. "..." Discuss.') are never followed by (A)-(D) options, so they
    are left untouched. Numbered list items (e.g. '1. John Milton | a. ...'
    inside a match question) never match the expected sequence either.
    """
    out = list(lines)
    n = len(out)
    expected = 1
    i = 0
    while i < n:
        line = out[i]
        mb = BOLD_Q.match(line.strip())
        if mb:
            if int(mb.group(1)) == expected:
                expected += 1
            i += 1
            continue
        mp = PLAIN_Q.match(line) or HEAD_Q.match(line)
        if mp and int(mp.group(1)) == expected:
            # confirm an (A) option follows before the next question/heading
            j = i + 1
            ok = False
            while j < n and j - i <= 40:
                s = out[j].strip()
                if BOLD_Q.match(s) or re.match(r"#{1,6}\s", s) or re.match(r"^-{3,}\s*$", s):
                    break
                if OPTION_START.match(s):
                    ok = True
                    break
                j += 1
            if ok:
                rest = mp.group(2).strip()
                out[i] = f"**{mp.group(1)}.** {rest}".rstrip()
                expected += 1
        i += 1
    return out


def format_mcqs_in_text(text: str) -> str:
    text = normalize_whitespace(text)
    text = fix_double_headings(text)
    text = unhead_piped(text)
    lines = text.split("\n")
    lines = split_crammed_lines(lines)
    lines = bold_numbering(lines)
    return "\n".join(lines)


def fix_mcqs_in_file(filepath: Path) -> bool:
    text = filepath.read_text(encoding="utf-8")
    formatted = format_mcqs_in_text(text)
    if formatted != text:
        filepath.write_text(formatted, encoding="utf-8")
        return True
    return False


def main():
    fixed_any = False
    for d in CONTENT_DIRS:
        if not d.exists():
            continue
        for f in sorted(d.glob("*.md")):
            try:
                if fix_mcqs_in_file(f):
                    print(f"  [FIXED] {f.name}")
                    fixed_any = True
            except Exception as e:
                print(f"  [ERROR] {f.name}: {e}", file=sys.stderr)
    if not fixed_any:
        print("  No MCQs needed reformatting.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
