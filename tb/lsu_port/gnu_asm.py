"""Optional WSL GNU assembler backend for plain MIPS test assembly."""
import os
import re
import shlex
import subprocess


def linux_path(path):
    path = os.path.abspath(path).replace('\\', '/')
    if not re.match(r'^[A-Za-z]:/', path):
        raise ValueError('Expected absolute Windows path: ' + path)
    return '/mnt/' + path[0].lower() + path[2:]


def compile_wsl(sfile, outdir):
    os.makedirs(outdir, exist_ok=True)
    obj, elf, binary = [os.path.join(outdir, 'user.' + suffix)
                        for suffix in ('o', 'elf', 'bin')]
    commands = [
        ['mipsel-linux-gnu-as', '-march=mips32r2', '-EL', '-o', linux_path(obj), linux_path(sfile)],
        ['mipsel-linux-gnu-ld', '-EL', '-static', '-Ttext', '0x80100000', '-e', '__start',
         '-o', linux_path(elf), linux_path(obj)],
        ['mipsel-linux-gnu-objcopy', '-j', '.text', '-O', 'binary', linux_path(elf), linux_path(binary)],
    ]
    # One WSL invocation avoids boot/interop overhead for each binutils step.
    script = ' && '.join(shlex.join(command) for command in commands)
    subprocess.run(['wsl', '-e', 'sh', '-c', script], check=True, capture_output=True)
    return binary
