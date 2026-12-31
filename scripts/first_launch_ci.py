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
def start(name,extra=(),args=(),exercise=None,terminal=False):
    log = p/(name+".log")
    shot = p/(name+".png")
    action = p/(name+".actions")
    if terminal:
        sp.Popen(['/Applications/MacTree.app/Contents/MacOS/MacTree', *args], env=dict(os.environ, MACTREE_ENABLE_DEBUG_HOOKS="1", MACTREE_SHOT_PATH=str(shot), MACTREE_DEBUG_ACTION_FILE=str(action)),stderr=log.open("w"))
    else:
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
    send('scan:'+str(fixture)+'\nrestore\nmenu:Select Drive / Folder…')
    desktop('no-scan')
    event('open-settings',6.0)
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
    time.sleep(.7)
    desktop('after-rescan')
    send('status')
def normal(send):
    send('theme:dark')
    desktop('ready-dark')
    send('theme:light')
    send('menu:Select Drive / Folder…')
    time.sleep(1)
    desktop('picker')
    event('cancel-picker',1)
    desktop('after-cancel')
    send('scan:'+str(fixture))
    desktop('partial')
    send('status')
def noaccess(send):
    send('restore\nmenu:Scan\nscan:'+str(fixture))
    desktop('folder-blocked')
    event('close-gate')
    print("gate close return",sp.run(['pgrep','-x','MacTree'],capture_output=True).returncode)
start('first-launch')
start('access',noFDA,exercise=exercise)
start('normal',exercise=normal,terminal=True)
start('blocked-cache-and-folder',noFDA,['--args',str(fixture)],exercise=noaccess)
start('restored',exercise=recovery,terminal=True)
