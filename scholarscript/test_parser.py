"""
ScholarScript Test Parser — detects MCQ papers with answer keys
and generates interactive test JSON data + content/tests/ entries.
Supports both table format (| Q | Ans |) and inline format (1. B 2. C ...)

Hardened after production incidents:
  - Question starts may be bold (**N.**) or plain (N.) at line start.
  - Option (D) capture stops at the next question start, heading,
    ordering list "(1) ...", repeated "(A)" block, or [PYQ] tag — so the
    next question can never fuse into the previous option.
  - Duplicate question ids are dropped (first occurrence wins).
  - Non-breaking spaces and [PYQ] tags are cleaned from text.
"""
import json
import re
import sys
from pathlib import Path
from datetime import datetime

CONTENT_DIRS = [
    Path("content") / "papers",
    Path("content") / "creative-writing",
]
DATA_DIR = Path("data")
TESTS_CONTENT_DIR = CONTENT_DIRS[0].parent / "tests"

QUESTION_RE = re.compile(
    r'(?:^|\n)[ \t]*'
    r'(?:\*\*(?P<qbid>\d{1,3})\.\*\*|(?P<qidp>\d{1,3})\.\s)'
    r'(?P<stem>.*?)\n[ \t]*\(A\)[ \t]*(?P<oa>.*?)'
    r'\n[ \t]*\(B\)[ \t]*(?P<ob>.*?)'
    r'\n[ \t]*\(C\)[ \t]*(?P<oc>.*?)'
    r'\n[ \t]*\(D\)[ \t]*(?P<od>.*?)'
    r'(?=\n\s*\n|\n[ \t]*(?:\*\*\d{1,3}\.\*\*|\d{1,3}\.\s|\(\d\)[ \t]|\(A\)[ \t]|#{1,6}[ \t]|\[PYQ)|\Z)',
    re.DOTALL,
)

ANSWER_KEY_RE = re.compile(
    r'##\s*ANSWER\s*KEY.*?\n(.*?)(?=\n##|\Z)',
    re.DOTALL,
)

# Trailing "[PYQ ...]" tags are informational only — never part of a question/option
PYQ_TAIL_RE = re.compile(r'\s*\[PYQ[^\]]*\]\s*$', re.IGNORECASE)


def _clean(s):
    s = s.replace("\u00a0", " ")
    s = PYQ_TAIL_RE.sub('', s)
    return s.strip()


def try_parse_answer_key(text):
    answers = {}
    m = ANSWER_KEY_RE.search(text)
    if not m:
        return answers
    section = m.group(1)

    # Try table format: | Q | Ans | ...
    table_answers = {}
    for line in section.splitlines():
        line = line.strip()
        cells = [c.strip() for c in line.split("|") if c.strip()]
        if not cells:
            continue
        if cells[0] == "Q" and len(cells) >= 2:
            continue
        if cells[0].isdigit() and re.match(r'^[A-D]$', cells[1], re.IGNORECASE):
            table_answers[int(cells[0])] = cells[1].upper()
        for i in range(0, len(cells) - 1, 2):
            if cells[i].isdigit() and re.match(r'^[A-D]$', cells[i + 1], re.IGNORECASE):
                table_answers[int(cells[i])] = cells[i + 1].upper()
    if table_answers:
        return table_answers

    # Fallback: inline format — 1. B 2. B 3. C ... (possibly with ** markers)
    cleaned = re.sub(r'\*\*', '', section)
    inline_pat = re.compile(r'(?<![\d.])(\d{1,3})\s*\.\s*([A-D])(?![A-Za-z])\s*')
    for m_ in inline_pat.finditer(cleaned):
        answers[int(m_.group(1))] = m_.group(2).upper()
    return answers


def try_parse_questions(text):
    questions = []
    seen = set()
    for m in QUESTION_RE.finditer(text):
        qid = int(m.group("qbid") or m.group("qidp"))
        if qid in seen:
            continue  # duplicate (e.g. a bolded list item) — first wins
        seen.add(qid)
        stem = _clean(m.group("stem"))
        if not stem:
            stem = f"Question {qid}"
        questions.append({
            "id": qid,
            "question": stem,
            "options": [
                _clean(m.group("oa")),
                _clean(m.group("ob")),
                _clean(m.group("oc")),
                _clean(m.group("od")),
            ],
        })
    return questions


def slugify(title):
    s = title.lower().strip()
    s = re.sub(r'[^\w\s-]', '', s)
    s = re.sub(r'[\s_]+', '-', s)
    return s[:80]


def process_paper(filepath):
    text = filepath.read_text(encoding="utf-8")
    # Only parse questions from the body BEFORE the answer key
    key_idx = text.find("## ANSWER KEY")
    body_text = text[:key_idx] if key_idx > 0 else text
    questions = try_parse_questions(body_text)
    if not questions:
        return None
    answers = try_parse_answer_key(text)
    if not answers:
        return None
    title_match = re.search(r'^title:\s*["\']?(.+?)["\']?\s*$', text[:500], re.MULTILINE)
    title = title_match.group(1) if title_match else filepath.stem.replace("-", " ").title()
    date_match = re.search(r'^date:\s*["\']?(\S+?)["\']?\s*$', text[:500], re.MULTILINE)
    date = date_match.group(1) if date_match else datetime.now().strftime("%Y-%m-%d")
    fm_end = text.find("---", 3)
    body = text[fm_end + 3:].strip() if fm_end > 0 else text
    description = None
    for h in re.finditer(r'^##\s+(.+)$', body, re.MULTILINE):
        htxt = h.group(1).strip()
        if not re.match(r'(?i)answer\s*key', htxt):
            description = htxt
            break
    if not description:
        description = f"Practice test with {len(questions)} questions"
    marked = 0
    for q in questions:
        q["answer"] = answers.get(q["id"], None)
        if q["answer"]:
            marked += 1
    test_data = {
        "title": title,
        "slug": slugify(title),
        "date": date,
        "description": description,
        "total_questions": len(questions),
        "marked_answers": marked,
        "questions": questions,
    }
    return test_data


def write_test_data(test_data):
    if not test_data:
        return False
    slug = test_data["slug"]
    json_path = DATA_DIR / "tests" / f"{slug}.json"
    json_path.parent.mkdir(parents=True, exist_ok=True)
    with open(json_path, "w", encoding="utf-8") as f:
        json.dump(test_data, f, ensure_ascii=False, indent=2)
    md_path = TESTS_CONTENT_DIR / f"{slug}.md"
    md_path.parent.mkdir(parents=True, exist_ok=True)
    md_content = (
        f"---\n"
        f"title: \"{test_data['title']}\"\n"
        f"date: {test_data['date']}\n"
        f"type: test\n"
        f"tags: [test, mcq, practice]\n"
        f"test_slug: {slug}\n"
        f"total_questions: {test_data['total_questions']}\n"
        f"---\n"
        f"## {test_data['title']}\n\n"
        f"{test_data['description']}\n\n"
        f"**{test_data['total_questions']} questions**"
        f" ({test_data['marked_answers']} with answer keys)\n\n"
        f"[Take the interactive test]({{{{ site.base_url }}}}/test/{slug}/)\n"
    )
    md_path.write_text(md_content, encoding="utf-8")
    return True


def main():
    created = 0
    papers_found = False
    for content_dir in CONTENT_DIRS:
        if not content_dir.exists():
            continue
        for f in sorted(content_dir.glob("*.md")):
            papers_found = True
            try:
                data = process_paper(f)
                if data and write_test_data(data):
                    print(f"  [TEST] {f.name} -> data/tests/{data['slug']}.json")
                    created += 1
            except Exception as e:
                print(f"  [ERROR] {f.name}: {e}", file=sys.stderr)
    if not papers_found:
        print("  No content directories found.")
    elif created:
        print(f"  Created {created} test(s)")
    else:
        print("  No new tests created (no MCQ papers with answer keys found)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
