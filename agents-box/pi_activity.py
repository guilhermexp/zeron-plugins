"""Local Pi jobs. Never run a task or read its output to determine liveness."""
import os
from pathlib import Path
import re
import subprocess
import time

from box_links import BG, UUID, read, single


def display_name(receipt):
    """Only display short task labels. A missing label must never fall back to the command."""
    name = receipt.get('name')
    fallback = 'Tarefa do Pi'
    if not isinstance(name, str) or not re.fullmatch(r'[\w .,:()#-]{1,96}', name):
        return fallback
    name = ' '.join(name.split())
    if (not any(c.isalpha() for c in name) or BG.search(name) or UUID.search(name)
            or re.search(r'[\w-]{25,}|--|\b(?:token|password|senha|secret|bearer|api[ _-]?key)\b', name, re.I)
            or re.match(r'(?:ssh|sh|bash|zsh|gh|curl|env|sudo|python3?|agents-box|box-exec)\b', name, re.I)
            or name == ' '.join(str(receipt.get('command', '')).split())):
        return fallback
    return name


def processes(pids):
    # No arguments, environment or command lines. PID alone is unsafe after a restart.
    try:
        result = subprocess.run(
            ['/bin/ps','-p',','.join(map(str,sorted(pids))),'-o','pid=,ppid=,pgid=,stat=,lstart='],
            env={**os.environ,'LC_ALL':'C'},capture_output=True,text=True,timeout=1)
    except (OSError,subprocess.SubprocessError):
        return {}
    live = {}
    for line in result.stdout.splitlines():
        try:
            pid, parent, group, state, started = line.rstrip().split(None,4)
            if group == pid and state[0] not in 'ZX':
                stamp = time.mktime(time.strptime(started,'%a %b %d %H:%M:%S %Y'))
                live[int(pid)] = (int(parent),int(stamp))
        except (ValueError,OverflowError):
            continue
    return live


def local_activity(candidates, now):
    jobs = {key:single(owners) for key,owners in candidates.items() if len(owners)==1}
    if not jobs:
        return []
    live = processes({pid for _,_,pid in jobs.values()})
    rows = []
    for (sid,host,task),(chat,cwd,pid) in jobs.items():
        if pid not in live or live[pid][0]!=host:
            continue
        folder = f'{sid}-{host}'
        output = Path('.pi/tasks') / folder / (task+'.output')
        try:
            root = Path(cwd).resolve()
            path = root / output.with_suffix('.json')
            if (not path.is_file() or path.stat().st_size>262144 or
                    path.resolve()!=path or (root/output).resolve()!=root/output):
                continue
            rec = read(path)
        except (OSError,RuntimeError):
            continue
        if (rec.get('status')!='running' or rec.get('endTime') or rec.get('id')!=task or
                rec.get('pid')!=pid or rec.get('cwd')!=cwd or rec.get('outputPath')!=str(output) or
                type(rec.get('startTime')) is not int):
            continue
        start = rec['startTime']//1000
        if abs(live[pid][1]-start)>2:
            continue
        rows.append(dict(id=f'pi/{folder}/{task}',kind='pi',origin=chat,chats=[chat],
                         project='Pi',agent='Pi',title=display_name(rec),status='working',started=start,
                         duration=max(0,now-start),pending=False))
    return rows
