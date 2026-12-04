#!/usr/bin/env python3
"""Runs the Google sign-in step of install.sh in a terminal (a pty) and answers its questions.

Usage: driver.py <install.sh> <answers> [<scenario file> <scenario content>]
<answers> is a comma-separated list: the answer to the 1st question, the 2nd, and so on. A question with no answer left
gets "n". The transcript (everything the step printed, with the answers after each question) goes to stdout. The
exit status is 0 when the step ended, and 99 when it asked more than 12 questions (a loop).
Nothing reaches Google: the PATH has the simulated gcloud and curl of app/test/sim.
ZEUS_TEST_LOGIN_TIMEOUT, when set, is the seconds of the sign-in timeout (EU_LOGIN_TIMEOUT of install.sh).
"""
import os
import pty
import select
import sys
import time

installer, answers = sys.argv[1], [a for a in sys.argv[2].split(",") if a]
command = (
    'ZEUS_INSTALL_SOURCED=1 source "$1"; WORK_DIR="$(mktemp -d)"; '
    'EU_LOGIN_TIMEOUT="${ZEUS_TEST_LOGIN_TIMEOUT:-$EU_LOGIN_TIMEOUT}"; run_install_step google-sign-in; '
    'echo after-eu; printf "%s\\n" "${SUMMARY[@]}"'
)
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", command, "_", installer])
asked = 0
buffer = b""
deadline = time.time() + 100
while time.time() < deadline:
    ready, _, _ = select.select([fd], [], [], 0.2)
    if ready:
        try:
            data = os.read(fd, 4096)
        except OSError:
            break
        if not data:
            break
        sys.stdout.buffer.write(data)
        sys.stdout.flush()
        buffer += data
        if buffer.rstrip().endswith(b"(y/n)"):
            asked += 1
            if asked > 12:
                os.kill(pid, 9)
                print("\nTOO MANY QUESTIONS")
                sys.exit(99)
            answer = answers[asked - 1] if asked <= len(answers) else "n"
            time.sleep(0.2)
            os.write(fd, (answer + "\n").encode())
            buffer = b""
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
