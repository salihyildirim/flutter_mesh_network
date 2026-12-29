"""Copies the complete Dart samples of the README and the skills into an app.

A sample that starts with its imports is a whole file: tests go to test/,
everything else to lib/samples/. Fragments (no import) are left alone.

    python3 extract_samples.py <package checkout> <app directory>
"""

import pathlib
import re
import sys

repo, app = (pathlib.Path(p).resolve() for p in sys.argv[1:3])
count = 0
for doc in [*sorted(repo.glob("skills/*/SKILL.md")), repo / "README.md"]:
    text = doc.read_text(encoding="utf-8")
    for body in re.findall(r"```dart\n(.*?)```", text, re.S):
        if not re.search(r"^import ", body, re.M):
            continue
        count += 1
        is_test = "flutter_test" in body
        folder = "test" if is_test else "lib/samples"
        name = f"sample_{count}{'_test' if is_test else ''}.dart"
        out = app / folder / name
        out.parent.mkdir(parents=True, exist_ok=True)
        source = doc.relative_to(repo).as_posix()
        out.write_text(f"// From {source}\n{body}", encoding="utf-8")
        print(f"{folder}/{name} <- {source}")
if count == 0:
    sys.exit("no samples found")
