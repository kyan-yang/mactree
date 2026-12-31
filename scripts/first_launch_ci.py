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
    view = sp.check_output(["build/cloud_input","check"], text=True)
    print(view,flush=True)
    sp.run(["screencapture","-x","-m",str(p/(label+"-desktop.png"))],check=True)
    if '378.0, 238.0' in view:
        import re
        rect = re.search(r'com.kyanyang.mactree \(([0-9]+).0, ([0-9]+).0, 378.0, 238.0\)',view)
        if rect:
            x,y = map(int,rect.groups())
            sp.run(['screencapture','-x','-R'+str(x-16)+','+str(y-16)+',410,270',str(p/(label+'-window.png'))],check=True)
    return view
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
csv = pathlib.Path("demo.csv").resolve()
csv.write_text('File Name,Size,Allocated,Modified,Attributes,Files,Folders\n"/Example/",0,0,,16,0,1\n"/Example/Blocked/",,,,536870928,,\n')
def exercise(send):
    send('scan:'+str(fixture)+'\nrestore\nmenu:Select Drive / Folder…')
    event('try-scan')
    sp.run(['open','-a','/Applications/MacTree.app',str(fixture)],timeout=8)
    send('restore\nscan:'+str(fixture)+'\nimport:'+str(csv)+'\ntab:1')
    assert '378.0, 238.0' in desktop('no-scan')
    event('open-settings',6.0)
    desktop('settings')
    event('cancel')
    desktop('drag-cancelled')
    event('shift-settings',.9)
    desktop('moved')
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
    assert 'files=2 | folders=1' in (p/'restored.log').read_text(), 'Reading the recovered file failed'
    blocked.chmod(0)
    send('scan:'+str(blocked))
    send('status')
    desktop('bad-root')
    send('scan:'+str(fixture))
    send('rescan:full')
    send('select:'+str(blocked))
    desktop('unreadable-selected')
    send('export:'+str(p/'unreadable.csv'))
    send('import:'+str(csv))
    desktop('imported')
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
    send('select:'+str(blocked))
    desktop('selected')
    send('status')
def noaccess(send):
    send('restore\nmenu:Scan\nscan:'+str(fixture))
    assert '378.0, 238.0' in desktop('folder-blocked')
    event('close-gate')
    assert sp.run(['pgrep','-x','MacTree'],capture_output=True).returncode != 0, 'Close must quit'
def finder():
    sp.run(['csrutil','status'])
    sp.run(['open','-R','/Applications/MacTree.app'],check=True)
    ready(lambda: 'foreground com.apple.finder ' in sp.check_output(['build/cloud_input','check'],text=True))
    time.sleep(1)
    event('finder-open',2)
    view = desktop('finder')
    if 'foreground com.kyanyang.mactree' not in view:
        print('Finder did not open MacTree',flush=True)
        return
    if '378.0, 238.0' in view:
        event('try-scan')
        sp.run(['open','-a','/Applications/MacTree.app',str(fixture)])
        time.sleep(.65)
        desktop('finder-blocked')
    event('exit')
    ready(lambda: sp.run(['pgrep','-x','MacTree'],capture_output=True).returncode)
finder()
start('first-launch')
start('access',noFDA,exercise=exercise)
start('normal',exercise=normal,terminal=True)
start('blocked-cache-and-folder',noFDA,['--args',str(fixture)],exercise=noaccess)
start('restored',exercise=recovery,terminal=True)

for name in ['access','blocked-cache-and-folder']:
    records = [s for s in (p/(name+'.log')).read_text().splitlines() if s.startswith('MT-STATUS')]
    assert len(records) >= 2 and set(records) == {'MT-STATUS: Full Disk Access required'}, records
assert 'Last scan restored' in (p/'restored.log').read_text()
assert 'Scan failed:' in (p/'restored.log').read_text()
print("Blocked requests, cache restore, retry and denied root passed",flush=True)

def tests(label,args,**opts):
    test = sp.run(['scripts/swift.sh','test',*args],stdout=sp.PIPE,stderr=sp.STDOUT,text=True,timeout=90,**opts)
    (p/(label+'.log')).write_text(test.stdout)
    for line in test.stdout.splitlines():
        if any(key in line for key in ['Test run with','issue','error:', 'losingReadAccess','rescanRejects','Expectation failed']):
            print(label,line[:450])
    return test.returncode
import shutil
shutil.copy('scripts/scan_cli.swift','build/main.swift')
scanner = ['Sources/MacTree/'+n+'.swift' for n in 'DiskAccess Scanner FSNode FileTypes Volumes Formatting CSVExport ChangeTracker ScanCache ChangeMarker'.split()]
sp.run(['swiftc','-typecheck','build/main.swift',*scanner],check=True)
print("Scanner CLI typecheck passed",flush=True)
src = pathlib.Path('Sources/MacTree/Scanner.swift')
after = src.read_bytes()
try:
    sp.run(['git','apply','--unidiff-zero','-R','scripts/rescan.diff'],check=True)
    print('Regressions against the previous scanner',tests('before',['--filter','losingReadAccessRemovesOldFilesAndTotalsUntilRetry|rescanRejectsAnUnreadableRootEvenWithNoFileEvents']),flush=True)
finally:
    src.write_bytes(after)
assert tests('single-worker',['--filter','IncrementalScanTests'],env=dict(os.environ, MACTREE_WORKERS='1')) == 0
