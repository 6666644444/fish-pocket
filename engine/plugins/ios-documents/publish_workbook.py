"""Publish validated binary bytes, without resolving model paths in Python."""
import errno
import hashlib
import json
import os
import secrets
import sys

MAX_BYTES = 8 * 1024 * 1024


def create_copy(root, relative, payload, version, identity, *, before_link=None):
    """Only a host-authorized canonical workspace root is accepted by the caller."""
    if not os.path.isabs(root) or root == '/' or not isinstance(relative, str):
        raise ValueError('Invalid workspace destination.')
    if not payload or len(payload) > MAX_BYTES or hashlib.sha256(payload).hexdigest() != version:
        raise ValueError('Workbook copy failed byte verification.')
    parts = relative.split('/')
    if any(not p or p.startswith(('.', '~')) or p.endswith((' ', '.')) or any(c in p for c in '\\:\x00') for p in parts):
        raise ValueError('Invalid workspace destination.')
    if not parts[-1].lower().endswith(('.xlsx', '.docx', '.pptx')):
        raise ValueError('Expected an Office copy name.')
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    root_fd = os.open(root, flags)
    folders = [root_fd]
    stage = None
    stage_fd = None
    try:
        root_info = os.fstat(root_fd)
        if [str(root_info.st_dev), str(root_info.st_ino)] != identity:
            raise ValueError('The workspace changed before publication.')
        for component in parts[:-1]:
            folders.append(os.open(component, flags, dir_fd=folders[-1]))
        parent = folders[-1]
        name = f'.firefly-workbook-{secrets.token_hex(16)}.tmp'
        os.mkdir(name, 0o700, dir_fd=parent)
        stage = name
        stage_fd = os.open(stage, flags, dir_fd=parent)
        descriptor = os.open('payload', os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=stage_fd)
        with os.fdopen(descriptor, 'wb') as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
            staged = os.fstat(stream.fileno())
        if before_link is not None:
            before_link()
        # Check the names still resolve to the pinned descriptors. Linking and
        # cleanup use that same parent descriptor, never a replacement symlink.
        current_root = os.stat(root, follow_symlinks=False)
        if (current_root.st_dev, current_root.st_ino) != (root_info.st_dev, root_info.st_ino):
            raise ValueError('The workspace changed during publication.')
        for ancestor, child, component in zip(folders, folders[1:], parts[:-1]):
            live = os.stat(component, dir_fd=ancestor, follow_symlinks=False)
            pinned = os.fstat(child)
            if (live.st_dev, live.st_ino) != (pinned.st_dev, pinned.st_ino):
                raise ValueError('The destination directory changed during publication.')
        current_stage = os.stat('payload', dir_fd=stage_fd, follow_symlinks=False)
        if (current_stage.st_dev, current_stage.st_ino) != (staged.st_dev, staged.st_ino):
            raise ValueError('The staged workbook changed during publication.')
        os.link('payload', parts[-1], src_dir_fd=stage_fd, dst_dir_fd=parent, follow_symlinks=False)
    finally:
        if stage_fd is not None:
            try:
                os.unlink('payload', dir_fd=stage_fd)
            except OSError:
                pass
            os.close(stage_fd)
        if stage is not None:
            try:
                os.rmdir(stage, dir_fd=folders[-1])
            except OSError:
                pass
        for fd in reversed(folders):
            os.close(fd)


def main():
    try:
        request = json.loads(sys.stdin.buffer.readline(8193))
        payload = sys.stdin.buffer.read(MAX_BYTES + 1)
        create_copy(request['root'], request['output'], payload, request['version'], request['identity'])
        response = {'ok': True}
    except ValueError as error:
        response = {'ok': False, 'error': str(error)[:240]}
    except OSError as error:
        message = 'The copy must have a new name.' if error.errno == errno.EEXIST else 'Could not publish the workbook inside the workspace.'
        response = {'ok': False, 'error': message}
    except Exception:
        response = {'ok': False, 'error': 'Could not publish the workbook inside the workspace.'}
    print(json.dumps(response, ensure_ascii=True))


if __name__ == '__main__':
    main()
