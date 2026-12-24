"""Bounded Pi call metadata. Only local activity rows can prove continued work."""
from collections import Counter, defaultdict

from box_links import PI_CALL, UUID, BG
from pi_subagents import PROFILES, Records

TTL = 86400
PER_CHAT = 96
TOTAL = 2048
RESPONSE = 384

DIRECT = {'exec', 'readFile', 'writeFile', 'editFile', 'search', 'glob'}
EXTENSIONS = {'codemode', 'todo', 'subagent', 'subagent_launch', 'bg_run'}
KINDS = DIRECT | EXTENSIONS | {'unknown', 'subagent_status', 'subagent_action'}
TODO = {'list', 'get', 'read', 'create', 'update', 'delete', 'clear', 'add', 'complete', 'set'}
# A short string or an alphabetic token alone could still contain a command or a secret.
WORDS = frozenset(('build test tests check checks review audit lint docs research search analysis '
                   'workflow worker scout reviewer code backend frontend integration validation '
                   'compilação teste testes revisão análise pesquisa validação verificação documentação '
                   'paralelo parallel ci').split())


def safe_label(kind, value):
    if not isinstance(value, str) or not 1 <= len(value) <= 40:
        return False
    if kind == 'todo':
        return value in TODO
    if kind in ('subagent', 'subagent_launch') and value in PROFILES:
        return True
    words = value.lower().split(' ')
    return kind in ('subagent', 'bg_run') and len(words) <= 4 and all(w in WORDS for w in words)


def start(meta, key, tool, at):
    sid = meta.get('pi_session')
    if not sid or not isinstance(key, str) or not PI_CALL.fullmatch(key):
        return
    kind = tool.get('kind', 'unknown')
    args = tool.get('input')
    args = args if isinstance(args, dict) else {}
    action = args.get('action')
    if kind in ('unknown', 'custom'):
        name = tool.get('name')
        kind = name if isinstance(name, str) and name in EXTENSIONS else 'unknown'
        if kind == 'subagent' and action:
            if action in ('list', 'status', 'get', 'check', 'result', 'wait'):
                kind = 'subagent_status'
            elif action in ('approve', 'launch'):
                kind = 'subagent_launch'
            else:
                kind = 'subagent_action'
    elif not isinstance(kind, str) or (kind not in DIRECT and kind != 'todo'):
        return
    item = dict(sid=sid, kind=kind, at=at, finished=False, failed=False)
    if kind == 'todo':
        label = action
    elif kind == 'bg_run':
        label = args.get('label') or args.get('name')
    else:
        agent = args.get('agent')
        label = agent if isinstance(agent, str) and agent in PROFILES else args.get('label')
    command = args.get('command')
    if safe_label(kind, label) and (not isinstance(command, str)
            or label.casefold() != ' '.join(command.split()).casefold()):
        item['label'] = label
    stream = meta.setdefault('pi_stream', {})
    if key not in stream:
        stream[key] = item


def finish(meta, key, error):
    item = meta.get('pi_stream', {}).get(key)
    if item and item['sid'] == meta.get('pi_session') and not item['finished']:
        item.update(finished=True, failed=error is True)
        if error is False:
            return item


def valid_job(job):
    if not isinstance(job, list) or len(job) != 4:
        return False
    sid, host, task, pid = job
    return (isinstance(sid, str) and UUID.fullmatch(sid) and isinstance(task, str)
            and BG.fullmatch(task) and all(type(n) is int and 0 < n < 10**9 for n in (host, pid)))


def clean(meta, now):
    """Revalidate the disk cache even when the journal hasn't grown."""
    stream = meta.get('pi_stream')
    keep = {}
    if isinstance(stream, dict):
        for key, item in stream.items():
            if (not PI_CALL.fullmatch(key) or not isinstance(item, dict)
                    or not isinstance(item.get('sid'), str) or not UUID.fullmatch(item['sid'])
                    or not isinstance(item.get('kind'), str) or item['kind'] not in KINDS
                    or type(item.get('at')) is not int or not 0 <= now-item['at'] < TTL
                    or type(item.get('finished')) is not bool or type(item.get('failed')) is not bool
                    or item['failed'] and not item['finished']):
                continue
            row = {k:item[k] for k in ('sid','kind','at','finished','failed')}
            if safe_label(row['kind'], item.get('label')):
                row['label'] = item['label']
            if (row['kind'] == 'bg_run' and valid_job(item.get('job'))
                    and item['job'][0] == row['sid'] and item['job'] in meta.get('pi_jobs', [])):
                row['job'] = item['job']
            keep[key] = row
    if len(keep) > PER_CHAT:
        # Keep asynchronous receipts ahead of bursts of ordinary commands.
        keys = sorted(keep, key=lambda k:priority(keep[k]))[-PER_CHAT:]
        keep = {k:keep[k] for k in keys}
    if keep:
        meta['pi_stream'] = keep
    else:
        meta.pop('pi_stream', None)


def priority(item):
    return ('job' in item or item['kind'] == 'subagent', item['at'])


def recent(journals, now):
    """Trim only the new projection. Never evict the composer's receipts with it."""
    candidates = []
    for meta in journals.values():
        clean(meta, now)
        for key, item in reversed(meta.get('pi_stream', {}).items()):
            candidates.append((priority(item), meta, key))
    if len(candidates) > TOTAL:
        candidates.sort(key=lambda c:c[0], reverse=True)
        for _, meta, key in candidates[TOTAL:]:
            del meta['pi_stream'][key]


def live_agents(launches, rows):
    """A workflow row identifies a child. Resolve only verified rows, never by chat alone."""
    groups = defaultdict(list)
    records = None
    for row in rows:
        run = row['id'].removeprefix('pi-subagent/')
        owners = launches.get(run)
        mode = 'single'
        if not owners:
            try:
                if records is None:
                    records = Records()
                child = records.read(run)
            except (OSError, RuntimeError):
                continue
            parent = child.get('parentWorkflowRunId')
            start = child.get('startedAt')
            if (not isinstance(parent, str) or type(start) is not int
                    or start//1000 != row['started'] or child.get('state') != 'running'):
                continue
            owners = launches.get(parent)
            mode = 'workflow'
        if owners and len(owners) == 1:
            chat, sid, key, launch_mode = next(iter(owners))
            if chat == row['origin'] and mode == launch_mode:
                groups[chat,sid,key].append(row)
    return groups


def project(calls, launches, jobs, agents):
    groups = live_agents(launches, agents)
    background = {(r['origin'], r['id']):r for r in jobs}
    claims = Counter((chat, *item['job'][:3]) for chat, _, item in calls if 'job' in item)
    rows = []
    for chat, key, item in calls:
        row = dict(chat=chat, id=key, kind=item['kind'], finished=item['finished'],
                   failed=item['failed'], active=False)
        if 'label' in item:
            row['label'] = item['label']
        active = []
        if row['finished'] and not row['failed']:
            if row['kind'] == 'subagent':
                active = groups.get((chat,item['sid'],key), [])
                if active:
                    row['count'] = len(active)
                    names = {r['title'].partition(' ')[0] for r in active}
                    if len(names) == 1 and names <= PROFILES:
                        row.setdefault('label', names.pop())
            elif 'job' in item:
                sid, host, task, _ = item['job']
                job = background.get((chat, f'pi/{sid}-{host}/{task}'))
                if job and claims[chat,sid,host,task] == 1:
                    active = [job]
                    if safe_label('bg_run', job.get('title')):
                        row.setdefault('label', job['title'])
        if active:
            row.update(active=True, started=min(r['started'] for r in active))
        rows.append((row,item['at']))
    rows.sort(key=lambda pair:(pair[0]['active'],pair[1]), reverse=True)
    return [row for row,_ in rows[:RESPONSE]]
