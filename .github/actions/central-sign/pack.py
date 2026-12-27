"""Run in the unsigned build job. The signing service never executes this code."""
from pathlib import Path
import sys
import tarfile

product = Path(sys.argv[1])
if product.is_symlink() or not product.exists():
    sys.exit("Expected a regular executable or an application directory")
with tarfile.open("payload.tar", "x:", format=tarfile.PAX_FORMAT) as archive:
    for path in [product, *sorted(product.rglob("*"))]:
        if path.is_symlink() or path.is_dir() or path.is_file():
            info = archive.gettarinfo(str(path), arcname=str(path.relative_to(product.parent)))
            if info.islnk():
                # Preserve separate files instead of leaving tar hard links.
                info.type, info.linkname, info.size = tarfile.REGTYPE, "", path.stat().st_size
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            if info.isfile():
                with path.open("rb") as stream:
                    archive.addfile(info, stream)
            else:
                archive.addfile(info)
        else:
            sys.exit("Unsupported input")
