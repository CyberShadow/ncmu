# The documented commands, read from their source and run by an ordinary user.
document = machine.succeed(f"cat {REPO}/docs/scanning.md")
blocks = [block.split("\n```", 1)[0].splitlines() for block in document.split("```sh\n")[1:]]
installed, uninstalled, save = blocks
assert installed == ["sudo ncmu"], installed
assert uninstalled == ["nix build", "sudo result/bin/ncmu"], uninstalled
assert save == ["sudo ncmu -o scan.json.gz", 'sudo chown "$USER" scan.json.gz',
                "ncmu scan.json.gz"], save
as_user = "runuser -u scanner --"


def user_script(directory, commands):
    """The commands as one that `scanner` runs in the new directory."""
    machine.succeed(f"{as_user} mkdir {directory}")
    return f"{as_user} sh -ec {shlex.quote(chr(10).join([f'cd {directory}', *commands]))}"


# Scan, rescan with r and quit, installed and as built in a checkout. The guest
# has no network: put the already built executable where nix build would.
built = 'mkdir -p result/bin && ln -s "$(command -v ncmu)" result/bin/ncmu'
for name, commands in (("installed", installed), ("uninstalled", [built, uninstalled[1]])):
    # The driver counts frames by their markers, which sudo would not ask for.
    commands = [command.replace("sudo ", "sudo --preserve-env=NCMU_TEST_FRAME_MARKER ")
                for command in commands]
    script = user_script(f"/home/scanner/{name}", commands)
    show(f"{GUEST}/interactive.py trace /dev/null {script}", timeout=600)

# Save, take ownership and browse. The second run is traced.
for run in ("documented", "traced"):
    directory = f"/home/scanner/{run}"
    saving = f"{save[0]} 2>scan.txt"
    if run == "traced":
        saving = saving.replace("sudo ", f"sudo {TRACE} -o /tmp/workstation.trace ")
    script = user_script(directory, [saving, *save[1:]])
    show(f"{GUEST}/interactive.py browse {script}", timeout=600)
    snapshot, log = f"{directory}/scan.json.gz", f"{directory}/scan.txt"
    mode = machine.succeed(f"stat -c '%a %U' {snapshot}").strip()
    assert mode == "600 scanner", mode
    full_scan(show(f"cat {log}"))
    show(f"{GUEST}/check.py totals {snapshot}")
    if run == "traced":
        show(f"{GUEST}/check.py trace /tmp/workstation.trace {snapshot} {log}")
