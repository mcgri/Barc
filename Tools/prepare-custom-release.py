"""Normalize source paths in a disposable arm64 build and sign from the inside out."""
import mmap
from pathlib import Path
import subprocess
import sys

app = Path(sys.argv[1]).resolve()
fw = app / "Contents/Frameworks"
if app.parent == Path("/Applications") or not (fw / "WebKit.framework").is_dir():
    raise SystemExit("Expected a staged custom WebKit app")
roots = [Path.home(), Path.cwd().parent, (Path.home() / "AgentWork").resolve()]
# Preserve byte offsets in compiled diagnostic strings. Never rewrite loader paths.
sign = ["codesign", "--force", "--sign", "-", "--preserve-metadata=identifier,entitlements,flags"]
for path in fw.rglob("*"):
    if path.is_symlink() or not path.is_file() or path.stat().st_size < 4:
        continue
    with path.open("rb") as source:
        if source.read(4) != b"\xcf\xfa\xed\xfe":
            continue
        with mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
            matches = [str(root).encode() for root in roots if data.find(str(root).encode()+b"/") >= 0]
        if not matches:
            continue
        # sizeofcmds in mach_header_64 includes every load command.
        source.seek(20)
        size = int.from_bytes(source.read(4), "little")
        source.seek(32)
        links = source.read(size)
    if any(root in links for root in matches):
        raise SystemExit("Local load command in " + path.name)
    with path.open("r+b") as target, mmap.mmap(target.fileno(), 0) as data:
        for root in matches:
            offset = data.find(root + b"/")
            while offset != -1:
                data[offset:offset+len(root)] = b"/src".ljust(len(root), b"_")
                offset = data.find(root + b"/", offset + len(root))
    subprocess.run(sign + [path], check=True)
for bundle in sorted(fw.glob("*.framework")) + sorted(fw.glob("*.app")) + [app]:
    subprocess.run(sign + [bundle], check=True)
