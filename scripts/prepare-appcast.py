"""Match the signed app's release date and retain public builds eligible for older licenses."""
from datetime import timezone
from email.utils import format_datetime, parsedate_to_datetime
from pathlib import Path
from urllib.parse import urlsplit
import plistlib
import sys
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
item.find("pubDate").text = format_datetime(release, usegmt=True)
for archived in ET.parse(previous).findall("channel/item"):
    old_build = int(archived.findtext(version))
    if old_build > build:
        raise ValueError("The feed already contains a newer release")
    if old_build < build:
        enclosure = archived.find("enclosure")
        url = urlsplit(enclosure.attrib["url"])
        filename = Path(url.path).name
        if url.hostname != "officeresume.com" or url.path != "/updates/" + filename:
            raise ValueError("Unexpected archive URL in the published feed")
        asset = Path("Website/site/updates") / filename
        if not asset.is_file() or asset.stat().st_size != int(enclosure.attrib["length"]):
            raise ValueError(f"Restore the published archive {enclosure.attrib['url']} to {asset} before packaging")
        if parsedate_to_datetime(archived.findtext("pubDate")) >= release:
            raise ValueError("Increase OfficeResumeReleaseDate for the new build")
        channel.append(archived)
tree.write(feed, encoding="utf-8", xml_declaration=True)
