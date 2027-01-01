"""Prepare a mainline release from its first-parent revision number."""
from pathlib import Path
import hashlib,sys,re
n=int(sys.argv[1])
assert n>0
version=f"{n//10}.{n%10}"
manifest=Path('release.txt')
current=manifest.read_text().split()[0]
assert re.fullmatch(r'[0-9]+[.][0-9]',current)
if current==version:
    print(version)
    sys.exit()
script=Path('install.sh')
text=script.read_text()
assert text.count("GUARDIAN_VERSION="+current+"\n")==1
script.write_text(text.replace("GUARDIAN_VERSION="+current+"\n","GUARDIAN_VERSION="+version+"\n"))
manifest.write_text(version+" "+manifest.read_text().split(' ',1)[1])
sums=Path('SHA256SUMS')
data=sums.read_text()
for path in [script,manifest]:
    data=re.sub(r'^[0-9a-f]{64}  '+re.escape(path.name)+r'$',hashlib.sha256(path.read_bytes()).hexdigest()+'  '+path.name,data,flags=re.M)
sums.write_text(data)
print(version)
