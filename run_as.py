"""Run a command as another user: run_as.py UID GID COMMAND [ARG...].

Drops every supplementary group. The base image has no su-exec, and BusyBox's setpriv
can't change users.
"""

import os
import sys

uid, gid, *command = sys.argv[1:]
os.setgroups([])
os.setgid(int(gid))
os.setuid(int(uid))
os.execv(command[0], command)
