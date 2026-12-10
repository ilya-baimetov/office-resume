"""Match the signed app's release date and retain public builds eligible for older licenses."""
from datetime import timezone
from email.utils import format_datetime, parsedate_to_datetime
from pathlib import Path
from urllib.parse import urlsplit
import plistlib
import subprocess
import sys
from tempfile import NamedTemporaryFile
import xml.etree.ElementTree as ET

feed, info, previous = map(Path, sys.argv[1:])
sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", sparkle)
version = f"{{{sparkle}}}version"
with info.open("rb") as source:
    metadata = plistlib.load(source)
release = metadata["OfficeResumeReleaseDate"].replace(tzinfo=timezone.utc)
tree = ET.parse(feed)
channel = tree.find("channel")
item = channel.find("item")
build = int(metadata["CFBundleVersion"])
if int(item.findtext(version)) != build:
    raise ValueError("The feed and application build numbers differ")
if item.findtext(f"{{{sparkle}}}hardwareRequirements") != "arm64":
    raise ValueError("The new Sparkle update must require Apple silicon")
item.find("pubDate").text = format_datetime(release, usegmt=True)
for archived in ET.parse(previous).findall("channel/item"):
    old_build = int(archived.findtext(version))
    if old_build > build:
        raise ValueError("The feed already contains a newer release")
    if old_build < build:
        enclosure = archived.find("enclosure")
        url = urlsplit(enclosure.attrib["url"])
        filename = Path(url.path).name
        if (url.scheme, url.netloc, url.path, url.query, url.fragment) != (
                "https", "officeresume.com", "/updates/" + filename, "", ""):
            raise ValueError("Unexpected archive URL in the published feed")
        asset = Path("Website/site/updates") / filename
        length = int(enclosure.attrib["length"])
        if not asset.is_file() or asset.stat().st_size != length:
            asset.parent.mkdir(parents=True, exist_ok=True)
            with NamedTemporaryFile(dir=asset.parent, delete=False) as temporary:
                path = Path(temporary.name)
            try:
                subprocess.run(["curl", "--fail", "--silent", "--show-error", "--max-time", "60", "--range", "0-",
                                "--output", path, enclosure.attrib["url"]], check=True)
                if path.stat().st_size != length:
                    raise ValueError(f"Published archive {filename} has the wrong length")
                path.replace(asset)
            finally:
                path.unlink(missing_ok=True)
        if parsedate_to_datetime(archived.findtext("pubDate")) >= release:
            raise ValueError("Increase OfficeResumeReleaseDate for the new build")
        channel.append(archived)
tree.write(feed, encoding="utf-8", xml_declaration=True)
