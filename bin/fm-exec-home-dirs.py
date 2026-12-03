import os
import sys


def prepare(home):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    parent = os.open(home, flags)
    try:
        for name in ("data", "state", "config", "projects"):
            try:
                os.mkdir(name, 0o700, dir_fd=parent)
            except FileExistsError:
                pass
            child = os.open(name, flags, dir_fd=parent)
            try:
                os.fchmod(child, 0o700)
            finally:
                os.close(child)
    finally:
        os.close(parent)


if __name__ == "__main__":
    try:
        prepare(sys.argv[1])
    except OSError as error:
        sys.exit(f"cannot prepare private execution-home directories: {error}")
