import os, pathlib, signal, subprocess as sp, time
p = pathlib.Path("snapshots").resolve()
def ready(fn, timeout=12):
    until = time.monotonic()+timeout
    while time.monotonic() < until:
        x = fn()
        if x: return x
        time.sleep(.12)
    raise RuntimeError('UI timeout')
def start(name,extra=(),args=()):
    log = p/(name+".log")
    shot = p/(name+".png")
    action = p/(name+".actions")
    sp.run(['open','-n','--stderr',str(log),'--env','MACTREE_ENABLE_DEBUG_HOOKS=1','--env','MACTREE_SHOT_PATH='+str(shot),'--env','MACTREE_DEBUG_ACTION_FILE='+str(action),*extra,'/Applications/MacTree.app',*args],check=True)
    pid = int(ready(lambda: sp.run(['pgrep','-x','MacTree'],capture_output=True,text=True).stdout.strip()))
    print('Launched',name,pid,flush=True)
    try:
        time.sleep(2)
        os.kill(pid,signal.SIGUSR1)
        ready(lambda: shot.exists() and shot.stat().st_size>5000)
        action.write_text("status\n")
        os.kill(pid,signal.SIGUSR2)
        ready(lambda: log.exists() and 'MT-STATUS:' in log.read_text())
        sp.run(['screencapture','-x','-m',str(p/(name+"-desktop.png"))])
    finally:
        if log.exists(): print(log.read_text()[-2400:])
        if sp.run(['pgrep','-x','MacTree'],capture_output=True,text=True).stdout.strip()==str(pid):
            os.kill(pid, signal.SIGTERM)
            ready(lambda: sp.run(['pgrep','-x','MacTree'],capture_output=True).returncode)
start('first-launch')
fixture=pathlib.Path('/Users/Shared/MacTree Fixture')
fixture.mkdir()
(fixture/'example.txt').write_text('example')
start('folder-open', ['--env','MACTREE_DEBUG_NO_FDA=1'], ['--args',str(fixture)])
