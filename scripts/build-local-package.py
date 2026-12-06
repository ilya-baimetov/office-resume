"""Build for this Mac using a persistent, private development identity in the checkout."""
from pathlib import Path
import fcntl
import os
import secrets
import subprocess
import tempfile

repo = Path(__file__).resolve().parent.parent
os.chdir(repo)
os.umask(0o077)
private = repo / ".local-signing"
private.mkdir(mode=0o700, exist_ok=True)
if private.is_symlink() or private.stat().st_mode & 0o077 or private.stat().st_uid != os.getuid():
    raise SystemExit("The development signing directory must be private to this account.")
bundle = private / "identity.p12"
password_file = private / "password"

def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), check=True, **kwargs)

with (private / "lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    with tempfile.TemporaryDirectory(dir=private) as temp:
        work = Path(temp)
        if not password_file.exists():
            if bundle.exists():
                raise SystemExit("Restore the password for the existing signing identity.")
            password_file.write_text(secrets.token_urlsafe(42))
        password = password_file.read_text().strip()
        env = {**os.environ, "P12PASS": password}
        if not bundle.exists():
            if (private / "fingerprint").exists():
                raise SystemExit("Restore the existing signing identity before building an update.")
            config = work / "cert.cnf"
            config.write_text("[req]\ndistinguished_name=dn\nprompt=no\nx509_extensions=usage\n"
                              "[dn]\nCN=Office Resume Local Development\n[usage]\nbasicConstraints=critical,CA:FALSE\n"
                              "keyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n")
            run("/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:3072", "-sha256", "-nodes",
                "-days", "3650", "-config", config, "-keyout", work / "key", "-out", work / "cert",
                stderr=subprocess.DEVNULL)
            run("/usr/bin/openssl", "pkcs12", "-export", "-inkey", work / "key", "-in", work / "cert",
                "-out", work / "identity.p12", "-passout", "env:P12PASS", env=env)
            (work / "identity.p12").replace(bundle)
        run("/usr/bin/openssl", "pkcs12", "-in", bundle, "-clcerts", "-nokeys", "-passin",
            "env:P12PASS", "-out", work / "cert", env=env)
        output = run("/usr/bin/openssl", "x509", "-in", work / "cert", "-noout", "-fingerprint",
                     "-sha1", capture_output=True, text=True).stdout
        fingerprint = output.strip().split("=")[-1].replace(":", "")
        pin = private / "fingerprint"
        if pin.exists() and pin.read_text().strip() != fingerprint:
            raise SystemExit("The certificate differs from the pinned development identity.")
        pin.write_text(fingerprint)
        keychain = work / "build.keychain-db"
        try:
            run("/usr/bin/security", "create-keychain", "-p", secrets.token_urlsafe(36), keychain)
            run("/usr/bin/security", "import", bundle, "-k", keychain, "-P", password, "-x", "-T", "/usr/bin/codesign")
            run("scripts/build-package.sh", "--local", env={**os.environ, "OFFICE_RESUME_SIGNING_IDENTITY": fingerprint,
                                                 "OFFICE_RESUME_SIGNING_KEYCHAIN": str(keychain)})
        finally:
            if keychain.exists():
                run("/usr/bin/security", "delete-keychain", keychain)
