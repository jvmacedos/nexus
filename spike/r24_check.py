#!/usr/bin/env python3
"""R24 sentence and filler check for Markdown, and a sensitive-content scan for any text file.

usage: python3 -I spike/r24_check.py [--sensitive] PATH...

A PATH that is a directory is scanned recursively.

R24 mode (default) reads Markdown files (*.md in a directory). It skips fenced code blocks, <details> blocks, table
rows and headings. It splits the rest into sentences at ".", "?", "!" and ":" followed by a space, and at blank lines
and list items. It prints `FILE:LINE: N words: TEXT` for a sentence of more than 20 words, and
`FILE:LINE: filler: WORD` for robust, seamless and leverage. It prints `r24: OK` and exits 0 when nothing is wrong,
else it exits 1.

--sensitive mode reads every text file (CSV too) and reports, with `FILE:LINE: sensitive: KIND`: an IPv4 address
(not 127.0.0.1 or 0.0.0.0, and not on a line with the word kernel or version), a home path, an e-mail address, a URL
outside the allowed hosts, a token prefix, a private key header, and the user name and the host name of this machine
as whole words (plus each word in SPIKE_SENSITIVE_WORDS, comma-separated). A directory scan skips tests/fixtures
directories, because those files hold planted hits. It prints `sensitive: OK` and exits 0 when nothing is found,
else it exits 1.

Standard library only.
"""

import os
import pwd
import re
import socket
import sys

MAX_WORDS = 20
FILLER = re.compile(r"\b(robust(?:ly)?|seamless(?:ly)?|leverag(?:e[sd]?|ing))\b", re.IGNORECASE)
LIST_ITEM = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+")
SENTENCE_END = re.compile(r"(?<=[.?!:])\s+")
FENCE = re.compile(r"^\s*(```|~~~)")
SKIP_DIRS = {".git", "target", "__pycache__", "node_modules"}

IPV4 = re.compile(r"(?<![\d.])((?:\d{1,3}\.){3}\d{1,3})(?![\d])")
HOME_PATH = re.compile("/" + "home" + "/")
EMAIL = re.compile(r"[\w.+-]+@[\w-]+(?:\.[\w-]+)+")
URL = re.compile(r"https?://([^/\s\"'<>)\]]+)(/[^\s\"'<>)\]]*)?")
TOKEN = re.compile(r"(?<![A-Za-z0-9_-])(?:ghp_|github_pat_|sk-)[A-Za-z0-9_-]{20,}")
PRIVATE_KEY = re.compile(r"BEGIN [A-Z ]*PRIVATE KEY")
KERNEL_OR_VERSION = re.compile(r"(?<![A-Za-z])(?:kernel|version)(?![A-Za-z])", re.IGNORECASE)
URL_OK_HOSTS = {"docs.kernel.org", "doc.rust-lang.org", "www.gnu.org"}
# The crates.io registry URL is in every Cargo.lock, so spike/jobserver/Cargo.lock needs it.
URL_OK_GITHUB = ("/nexus-xyz/nexus", "/jvmacedos/nexus", "/rust-lang/crates.io-index")
GENERIC_NAMES = {"root", "user", "ubuntu", "debian", "nexus", "runner", "admin", "localhost"}


def read_text(path):
    """The text of a file, or None for a binary file."""
    with open(path, "rb") as handle:
        data = handle.read()
    if b"\0" in data[:8192]:
        return None
    return data.decode("utf-8", errors="replace")


def files_under(path, suffix, skip_fixtures):
    """Yields the files to scan. A file given as an explicit path is always scanned."""
    if os.path.isfile(path):
        yield path
        return
    for root, dirs, names in os.walk(path):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        if skip_fixtures and os.path.normpath(root).endswith(os.path.join("tests", "fixtures")):
            dirs[:] = []
            continue
        for name in sorted(names):
            if suffix is None or name.endswith(suffix):
                yield os.path.join(root, name)


# ---- R24 mode --------------------------------------------------------------------------------------------


def prose_lines(text):
    """Yields (line number, text) for each line that R24 reads: not code, not details, not a table, not a heading."""
    in_fence = False
    in_details = False
    for number, line in enumerate(text.splitlines(), 1):
        if FENCE.match(line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        lowered = line.lower()
        if "<details" in lowered:
            in_details = True
        if in_details:
            if "</details>" in lowered:
                in_details = False
            continue
        stripped = line.strip()
        if stripped.startswith("|") or stripped.startswith("#"):
            continue
        yield number, line


def paragraphs(lines):
    """Groups prose lines into (first line number, text). A blank line or a list item starts a new group."""
    group = []
    start = 0
    for number, line in lines:
        if not line.strip() or LIST_ITEM.match(line):
            if group:
                yield start, " ".join(group)
            group = []
            if not line.strip():
                continue
            line = LIST_ITEM.sub("", line, count=1)
        if not group:
            start = number
        group.append(line.strip())
    if group:
        yield start, " ".join(group)


def check_r24(path):
    """Returns the report lines for one Markdown file."""
    text = read_text(path)
    if text is None:
        return []
    report = []
    lines = list(prose_lines(text))
    for number, line in lines:
        for match in FILLER.finditer(line):
            report.append(f"{path}:{number}: filler: {match.group(1).lower()}")
    for start, paragraph in paragraphs(lines):
        for sentence in SENTENCE_END.split(paragraph):
            words = [w for w in sentence.split() if any(c.isalnum() for c in w)]
            if len(words) > MAX_WORDS:
                report.append(f"{path}:{start}: {len(words)} words: {sentence[:70]}")
    return report


# ---- sensitive mode --------------------------------------------------------------------------------------


def machine_names():
    """The names that must not appear: (kind, name) pairs. A generic name is skipped, with one note on stderr."""
    found = []
    try:
        found.append(("user name", pwd.getpwuid(os.getuid()).pw_name))
    except KeyError:
        pass
    host = socket.gethostname()
    found.append(("host name", host))
    if "." in host:
        found.append(("host name", host.split(".", 1)[0]))
    for word in os.environ.get("SPIKE_SENSITIVE_WORDS", "").split(","):
        if word.strip():
            found.append(("listed word", word.strip()))
    names = []
    noted = set()
    for kind, name in found:
        if len(name) < 4 or name.lower() in GENERIC_NAMES:
            if kind not in noted:
                print(f"sensitive: name not scanned: {kind} is generic", file=sys.stderr)
                noted.add(kind)
            continue
        pattern = re.compile(r"(?<![A-Za-z0-9_])" + re.escape(name) + r"(?![A-Za-z0-9_])", re.IGNORECASE)
        names.append((kind, pattern))
    return names


def url_is_allowed(host, path):
    if host in URL_OK_HOSTS:
        return True
    return host == "github.com" and (path or "").startswith(URL_OK_GITHUB)


def ip_hits(line):
    if KERNEL_OR_VERSION.search(line):
        return
    for match in IPV4.finditer(line):
        text = match.group(1)
        parts = [int(p) for p in text.split(".")]
        if all(p <= 255 for p in parts) and text not in ("127.0.0.1", "0.0.0.0"):
            yield text


def check_sensitive(path, names):
    """Returns the report lines for one text file."""
    text = read_text(path)
    if text is None:
        return []
    report = []
    for number, line in enumerate(text.splitlines(), 1):
        where = f"{path}:{number}: sensitive:"
        for ip in ip_hits(line):
            report.append(f"{where} IPv4 address {ip}")
        if HOME_PATH.search(line):
            report.append(f"{where} home path")
        if EMAIL.search(line):
            report.append(f"{where} e-mail address")
        for match in URL.finditer(line):
            if not url_is_allowed(match.group(1), match.group(2)):
                report.append(f"{where} URL {match.group(1)}")
        for match in TOKEN.finditer(line):
            report.append(f"{where} token {match.group(0)[:6]}...")
        if PRIVATE_KEY.search(line):
            report.append(f"{where} private key header")
        for kind, pattern in names:
            if pattern.search(line):
                report.append(f"{where} {kind}")
    return report


# ---- main ------------------------------------------------------------------------------------------------


def main(argv):
    sensitive = False
    paths = []
    for arg in argv:
        if arg == "--sensitive":
            sensitive = True
        else:
            paths.append(arg)
    if not paths:
        print("usage: python3 -I spike/r24_check.py [--sensitive] PATH...", file=sys.stderr)
        return 2
    names = machine_names() if sensitive else []
    report = []
    for path in paths:
        if not os.path.exists(path):
            print(f"r24_check: no such path: {path}", file=sys.stderr)
            return 2
        if sensitive:
            for found in files_under(path, None, True):
                report.extend(check_sensitive(found, names))
        else:
            for found in files_under(path, ".md", False):
                report.extend(check_r24(found))
    for line in report:
        print(line)
    if report:
        return 1
    print("sensitive: OK" if sensitive else "r24: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
