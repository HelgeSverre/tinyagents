## `bash(command, timeout_s?)` — shell exec with streamed merged output.
##
## `std/osproc` can't put the child in its own process group, so this spawns
## `bash -c` directly with `posix_spawn`: stdin is `/dev/null`, stdout and
## stderr share one pipe (no back-pressure deadlock), and
## `POSIX_SPAWN_SETPGROUP` makes the child a group leader. Timeout and
## SIGINT kill the whole group: SIGTERM, then SIGKILL after 2 s.

import std/[json, os, posix, times, strutils]
import ../core
import ./registry

const schema = """
{
  "type": "object",
  "properties": {
    "command":   {"type": "string"},
    "timeout_s": {"type": "integer", "description": "default 120s"}
  },
  "required": ["command"]
}
"""

const graceSeconds = 2.0

type
  Ending = enum
    enExited, enTimeout, enCancelled

proc spawnGroup(cmd: string, outFd: cint): Pid =
  ## Spawns `/bin/bash -c cmd` as leader of a new process group.
  var actions: Tposix_spawn_file_actions
  var attr: Tposix_spawnattr
  discard posix_spawn_file_actions_init(actions)
  discard posix_spawnattr_init(attr)
  defer:
    discard posix_spawn_file_actions_destroy(actions)
    discard posix_spawnattr_destroy(attr)
  discard posix_spawn_file_actions_addopen(actions, 0, "/dev/null", O_RDONLY, 0)
  discard posix_spawn_file_actions_adddup2(actions, outFd, 1)
  discard posix_spawn_file_actions_adddup2(actions, outFd, 2)
  discard posix_spawn_file_actions_addclose(actions, outFd)
  var defaults: Sigset
  discard sigemptyset(defaults)
  discard sigaddset(defaults, SIGPIPE)
  discard sigaddset(defaults, SIGINT)
  discard posix_spawnattr_setsigdefault(attr, defaults)
  discard posix_spawnattr_setpgroup(attr, 0)
  discard posix_spawnattr_setflags(attr,
    cint(POSIX_SPAWN_SETPGROUP or POSIX_SPAWN_SETSIGDEF))
  var env: seq[string]
  for k, v in envPairs(): env.add k & "=" & v
  let argv = allocCStringArray(["bash", "-c", cmd])
  let envp = allocCStringArray(env)
  defer:
    deallocCStringArray(argv)
    deallocCStringArray(envp)
  var pid: Pid
  let rc = posix_spawn(pid, "/bin/bash", actions, attr, argv, envp)
  if rc != 0: raise newException(OSError, "posix_spawn: " & $strerror(rc))
  pid

proc groupAlive(pgid: Pid): bool = kill(-pgid, 0) == 0

proc bashTool*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(schema))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  let cmd = input{"command"}.getStr
  let timeout = input{"timeout_s"}.getInt(120)
  var fds: array[2, cint]
  if pipe(fds) != 0:
    return ToolResult(content: "pipe failed: " & $strerror(errno), isError: true)
  discard fcntl(fds[0], F_SETFD, FD_CLOEXEC)
  var pid: Pid
  try: pid = spawnGroup(cmd, fds[1])
  except OSError as e:
    discard close(fds[0]); discard close(fds[1])
    return ToolResult(content: "spawn failed: " & e.msg, isError: true)
  discard close(fds[1])
  gChildPgid = int32(pid)
  let deadline = epochTime() + timeout.float
  var
    output = newStringOfCap(65536)
    total = 0
    buf: array[8192, char]
    ending = enExited
    termAt = 0.0           # when SIGTERM went to the group; 0 = not yet
    exited = false
    status: cint
  while true:
    if termAt == 0.0:
      if gCancel: ending = enCancelled
      elif epochTime() > deadline: ending = enTimeout
      if ending != enExited:
        discard kill(-pid, SIGTERM)
        termAt = epochTime()
    elif epochTime() - termAt > graceSeconds and groupAlive(pid):
      discard kill(-pid, SIGKILL)
    var pfd = TPollfd(fd: fds[0], events: POLLIN)
    let ready = poll(addr pfd, 1, 100)
    if ready > 0:
      let n = posix.read(fds[0], addr buf[0], buf.len)
      if n > 0:
        total += n
        var chunk = newString(n)
        copyMem(addr chunk[0], addr buf[0], n)
        if output.len < 4 * maxToolBytes: output.add chunk
        if gToolEcho != nil: gToolEcho(chunk)
        continue
      if n == 0: break     # every writer closed the pipe
    if not exited and waitpid(pid, status, WNOHANG) == pid:
      exited = true
      # bash is gone; a backgrounded child may still hold the pipe open.
      if ready <= 0: break
  discard close(fds[0])
  if not exited: discard waitpid(pid, status, 0)
  if ending != enExited and groupAlive(pid):
    let until = max(termAt + graceSeconds, epochTime())
    while groupAlive(pid) and epochTime() < until: sleep(20)
    discard kill(-pid, SIGKILL)
  gChildPgid = 0
  if ending == enCancelled:
    # The agent loop logs the spec's fixed "[cancelled by user]" content.
    return ToolResult(content: "[cancelled by user]", isError: true,
                      summary: "cancelled")
  let (body, trunc, _) = truncateOutput(output)
  var lines = 0
  for line in output.splitLines:
    if line.len > 0: inc lines
  # A non-zero exit is an ordinary result: content ends `exit=<n>` and
  # is_error stays false. Only a timeout (or failure to spawn) is an error.
  let sep = if body.len == 0 or body.endsWith("\n"): "" else: "\n"
  if ending == enTimeout:
    return ToolResult(content: body & sep & "[killed after " & $timeout & "s timeout]",
                      isError: true, truncated: trunc or total > output.len,
                      originalBytes: total,
                      summary: "killed after " & $timeout & "s timeout")
  let code = if WIFEXITED(status): WEXITSTATUS(status)
             else: 128 + WTERMSIG(status)   # the shell's convention
  ToolResult(
    content: body & sep & "exit=" & $code,
    truncated: trunc or total > output.len,
    originalBytes: total,
    summary: "exit=" & $code & " · " & $lines & " lines"
  )

proc spec*(): ToolSpec =
  ToolSpec(
    name: "bash",
    description: "Run a bash command, capture merged stdout+stderr, return output.",
    inputSchema: parseJson(schema)
  )
