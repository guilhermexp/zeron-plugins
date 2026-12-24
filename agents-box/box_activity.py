"""Combine the three independent snapshots with local attribution and acceptance."""
import fcntl
import json
from pathlib import Path
import re
import shlex
import subprocess
import time
from box_links import Links, STATE, read, store
from pi_activity import local_activity
from pi_subagents import subagent_activity
from pi_stream import project

CACHE = STATE/'activity.json'
PROBE = Path(__file__).with_name('box_probe.py')
SOURCES = ('exec', 'test', 'ci')
TTL, STALE = 20, 120
HISTORY = 3600
LABELS = {'claude':'Claude Code', 'claude-code':'Claude Code', 'codex':'Codex', 'pi':'Pi',
          'omp':'OMP', 'opencode':'OpenCode', 'grok':'Grok'}
ACTIVE = {'running','working','queued','pending','starting','active'}
FINAL = {'succeeded','failed','timed_out','cancelled','canceled','ended'}


def snapshot(cache, now, deadline, links):
    """One short remote read for all new sources, distinct times of last success."""
    if all(now-cache.get(k,{}).get('at',0)<TTL for k in SOURCES):
        return cache
    if now-cache.get('attempt',0)<5 or deadline-time.monotonic()<2:
        return cache
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STATE/'activity.lock').open('a') as lock:
        try:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:
            return cache
        cache['attempt'] = now
        try:
            script = 'python3 -IB -c '+shlex.quote(PROBE.read_text())
            result = subprocess.run(['agents-box','--sh',script],capture_output=True,
                                    timeout=min(9,deadline-time.monotonic()-1),check=True)
            data = json.loads(result.stdout)
            if not isinstance(data,dict):
                data = {}
        except (OSError,ValueError,subprocess.SubprocessError):
            data = {}
        for k in SOURCES:
            rows = data.get(k)
            prior = cache.setdefault(k,{})
            prior['offline'] = not isinstance(rows,list)
            if prior['offline']:
                continue
            if k=='exec':
                # A terminal result remains true after it rolls out of berth's recent runs.
                seen = {r["id"] for r in rows}
                rows.extend(r for r in prior.get("rows",[]) if r.get("id") not in seen
                            and r.get("id") in links.pending and r.get("status")=="succeeded")
            if k=='ci':
                # Keep the identity through gaps between steps for this specific worker.
                old = {r['worker']:r for r in prior.get('rows',[]) if r.get('worker')}
                rows = [old.get(r.get('worker'),r) if not r.get('job') else r for r in rows]
            cache[k] = dict(at=int(time.time()),rows=rows)
        store(CACHE,cache)
        return cache


def worker_name(record, text, fallback):
    match = re.search(r'\b(codex|claude|opencode|pi|omp|grok)\b',text,re.I)
    name = match[1].lower() if match else record.get('agent')
    return LABELS.get(name, fallback)


def present(links,cache,now):
    rows = {}
    stale = [k for k in SOURCES if now-cache.get(k,{}).get('at',0)>STALE]
    def add(kind,key,project,agent,source,origin,detail,pending=False):
        status = source.get('status','working')
        start, finish = source.get('started'),source.get('finished')
        if status in FINAL:
            if not pending and (not finish or now-finish>HISTORY):
                return
        elif status in ACTIVE and kind not in stale:
            status = 'working'
        else:
            status = 'unknown'
        stop = finish or (cache[kind].get('at') if status=='unknown' else now)
        rows[kind,key] = dict(id=f'{kind}/{key}',kind=kind,project=project or 'agents-us',
            status=status,agent=agent,origin=origin,chats=links.chain(origin),detail=detail,
            pending=bool(pending),started=start,finished=finish,
            duration=max(0,int(stop-start)) if start and stop else None)

    for item in cache.get('exec',{}).get('rows',[]):
        key = item['id']
        rec = links.origins.get(key,{})
        owner = rec.get('origin')
        worker = links.pending.get(key,'')
        if not owner and not worker and item.get('status') in FINAL:
            continue
        add('exec',key,rec.get('project') or item.get('project'),
            worker_name(rec,worker,'box-exec'),item,owner,key,worker and item.get('status')=='succeeded')
    for item in cache.get('test',{}).get('rows',[]):
        area = item['area']
        key = f"{area}.{item.get('stamp',item['started'])}"
        rec = links.origins.get(key,{})
        add('test',key,area.rsplit('-',1)[0],worker_name(rec,'','box-test'),item,
            rec.get('origin'),area)
    for key,rec in links.origins.items():
        if rec.get('kind')=='test' and rec.get('status') in FINAL:
            add('test',key,rec['project'],worker_name(rec,'','box-test'),rec,rec['origin'],key)
    for job in cache.get('ci',{}).get('rows',[]):
        runner = job.get('runner') or job.get('worker')
        key = '/'.join(str(x) for x in (job.get('repo'),job.get('run'),job.get('attempt'),job.get('job'),runner))
        add('ci',key,job.get('repo'),job.get('job') or 'GitHub Actions',job,links.ci_chat(job),
            f"#{job['run']} · {runner}" if job.get('run') else f"Runner.Worker · {runner}")
    return dict(activity=sorted(rows.values(),key=lambda r: (r['status']!='working',not r['pending'],
                -(r.get('finished') or r.get('started') or 0),r['id'])),activity_stale=stale,
                activity_offline=[k for k in SOURCES if cache.get(k,{}).get('offline')])


def listing(deadline):
    links = Links()
    # Reserve the two local process checks and boot identity probe even offline.
    try:
        cache = snapshot(read(CACHE), time.time(), deadline-2, links)
        result = present(links,cache,int(time.time()))
    except (OSError,ValueError,TypeError,KeyError,AttributeError) as error:
        # A damaged remote cache must not remove local evidence from list_sessions.
        result = dict(activity=[], activity_stale=list(SOURCES), activity_offline=list(SOURCES),
                      activity_error=type(error).__name__)
    now = int(time.time())
    jobs = local_activity(links.pi_jobs,now)
    agents = subagent_activity(links.pi_launches,now)
    result['activity'].extend(jobs)
    result['activity'].extend(agents)
    result['pi_stream'] = project(links.pi_stream,links.pi_launches,jobs,agents)
    return result
