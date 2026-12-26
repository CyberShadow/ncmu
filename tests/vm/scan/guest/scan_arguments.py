# Run by gdb: stops at every ioctl of the program and reads the argument of each
# PAGEMAP_SCAN, which strace does not decode.
#   gdb -batch -nx -x scan_arguments.py --args PROGRAM ARGUMENT...

import struct

import gdb

PAGEMAP_SCAN = 0xC0606610
ENOSYS = 38

for command in ("set pagination off", "set confirm off", "handle all nostop noprint pass",
                "catch syscall ioctl", "run"):
    gdb.execute(command, to_string=True)
flags_seen = []
while gdb.selected_inferior().pid:
    frame = gdb.selected_frame()
    # The catchpoint stops on entry, where the result is still ENOSYS, and on return.
    if int(frame.read_register("rax")) == -ENOSYS \
            and int(frame.read_register("rsi")) & 0xFFFFFFFF == PAGEMAP_SCAN:
        argument = gdb.selected_inferior().read_memory(int(frame.read_register("rdx")), 96)
        size, flags = struct.unpack_from("<QQ", argument)
        assert size == 96, size
        flags_seen.append(flags)
    gdb.execute("continue", to_string=True)
print(f"PAGEMAP_SCAN arguments read: {len(flags_seen)}, flags: {sorted(set(flags_seen))}")
