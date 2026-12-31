import os, pathlib, signal, subprocess as sp, time
p = pathlib.Path("snapshots").resolve()
def ready(fn, timeout=12):
    until = time.monotonic()+timeout
    while time.monotonic() < until:
        x = fn()
        if x: return x
        time.sleep(.12)
    raise RuntimeError('UI timeout')
assert os.getenv("GITHUB_ACTIONS") == "true" and os.getenv("RUNNER_OS")=="macOS"
sp.run(["swiftc", "scripts/cloud_input.swift", "-o", "build/cloud_input"],check=True)
def desktop(label):
    print("Desktop",label,flush=True)
    sp.run(["build/cloud_input","check"],check=True)
    sp.run(["screencapture","-x","-m",str(p/(label+"-desktop.png"))],check=True)
def event(action,delay=0.6):
    sp.run(["build/cloud_input",action],check=True)
    time.sleep(delay)
def start(name,extra=(),args=(),exercise=None):
    log = p/(name+".log")
    shot = p/(name+".png")
    action = p/(name+".actions")
    sp.run(['open','-n','--stderr',str(log),'--env','MACTREE_ENABLE_DEBUG_HOOKS=1','--env','MACTREE_SHOT_PATH='+str(shot),'--env','MACTREE_DEBUG_ACTION_FILE='+str(action),*extra,'/Applications/MacTree.app',*args],check=True)
    pid = int(ready(lambda: sp.run(['pgrep','-x','MacTree'],capture_output=True,text=True).stdout.strip()))
    print('Launched',name,pid,flush=True)
    def send(cmd):
        action.write_text(cmd+"\nstatus\n")
        os.kill(pid,signal.SIGUSR2)
        ready(lambda: not action.exists())
        time.sleep(.5)
    try:
        time.sleep(2)
        send("status")
        ready(lambda: log.exists() and 'MT-STATUS:' in log.read_text())
        desktop(name)
        if exercise: exercise(send)
    finally:
        if log.exists(): print(log.read_text()[-3200:])
        if sp.run(['pgrep','-x','MacTree'],capture_output=True,text=True).stdout.strip()==str(pid):
            event('app')
            event('exit')
            if sp.run(['pgrep','-x','MacTree'],capture_output=True,text=True).stdout.strip()==str(pid):
                os.kill(pid, signal.SIGTERM)
            ready(lambda: sp.run(['pgrep','-x','MacTree'],capture_output=True).returncode)
noFDA=['--env','MACTREE_DEBUG_NO_FDA=1']
fixture=pathlib.Path('/Users/Shared/MacTree Fixture')
fixture.mkdir()
(fixture/'example.txt').write_text('example')
blocked=fixture/'Protected'
blocked.mkdir()
(blocked/'original.dat').write_text('example')
blocked.chmod(0)
def exercise(send):
    send('theme:dark')
    desktop('first-dark')
    send('theme:light')
    send('menu:Select Drive / Folder…')
    desktop('picker')
    event('escape')
    desktop('after-cancel')
    send('menu:Full Disk Access…')
    time.sleep(3.5)
    desktop('settings')
    event('cancel')
    desktop('drag-cancelled')
    event('drag',1.2)
    desktop('after-drop')
    event('close')
    event('app')
    desktop('return')
def recovery(send):
    blocked.chmod(0o700)
    send('menu:Rescan')
    time.sleep(.5)
    desktop('after-rescan')
    send('status')
def denied(send):
    blocked.chmod(0)
    send('scan:'+str(blocked))
    desktop('denied')
    blocked.chmod(0o700)
    send('menu:Scan')
    desktop('retry')
    send('scan:'+str(fixture/'Missing'))
    desktop('missing')
start('first-launch')
start('limited',noFDA,exercise=exercise)
start('reopened',noFDA)
start('folder-open', noFDA, ['--args',str(fixture)])
start('restored',noFDA,exercise=recovery)
start('unchanged',noFDA,exercise=denied)
