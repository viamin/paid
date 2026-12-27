"""Read expected artifact entries without extracting producer-controlled paths."""

import pathlib
import stat
import sys
import zipfile

LIMIT = 64 * 1024 * 1024


def extract(archive, destination, expected):
    if pathlib.Path(archive).stat().st_size > LIMIT:
        raise ValueError("archive_too_large")
    with zipfile.ZipFile(archive) as source:
        entries = source.infolist()
        if len(entries) > 10000:
            raise ValueError("too_many_entries")
        names = set()
        for entry in entries:
            path = pathlib.PurePosixPath(entry.filename)
            mode = entry.external_attr >> 16
            if (path.is_absolute() or ".." in path.parts or "\\" in entry.filename
                    or entry.filename in names
                    or stat.S_IFMT(mode) not in (0, stat.S_IFREG, stat.S_IFDIR)):
                raise ValueError("unsafe_archive_entry")
            names.add(entry.filename)
        if expected not in names:
            raise ValueError("missing_archive_entry")
        entry = source.getinfo(expected)
        if entry.is_dir() or entry.file_size > LIMIT:
            raise ValueError("invalid_archive_entry")
        with source.open(entry) as stream:
            data = stream.read(LIMIT + 1)
            if len(data) > LIMIT:
                raise ValueError("artifact_too_large")
        pathlib.Path(destination).write_bytes(data)


if __name__ == "__main__":
    try:
        extract(*sys.argv[1:])
    except (ValueError, OSError, zipfile.BadZipFile, RuntimeError):
        print("invalid_archive", file=sys.stderr)
        sys.exit(1)
