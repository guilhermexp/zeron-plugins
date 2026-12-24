"""Exercise listing with temporary Pi journals, process evidence and an offline box."""
import json
from pathlib import Path
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

import box_activity
import box_links
import test_pi_subagents as fixtures


def call(key, extension=None, kind='unknown', **args):
    tool = dict(kind=kind, name=extension, input=args) if extension else dict(kind=kind, **args)
    return dict(type='toolCall', id=key, call=tool)


def result(key, failed=False, output='PRIVATE'):
    return dict(type='toolResult', id=key, isError=failed, output=output)


class Stream(unittest.TestCase):
    def setUp(self):
        f = self.f = fixtures.Subagents()
        self.addCleanup(f.doCleanups)
        f.setUp()
        f.replace('pi_subagents.processes', lambda pids: f.live)
        f.replace('pi_subagents.boot_id', lambda: f.boot)
        f.replace('box_activity.STATE', f.index.parent)
        f.replace('time.time', lambda: f.now)

    def stream(self, deadline=0):
        data = box_activity.listing(deadline)
        self.assertNotIn('PRIVATE', json.dumps(data['pi_stream']) + self.f.index.read_text())
        return data['pi_stream']

    def test_direct_and_nested_ids_incremental_result(self):
        f = self.f
        base = 'call_' + 'a'*32
        key = base + '|ctc_' + 'b'*50
        keys = [key, key+'/0', base+'|fc_'+'c'*50+'/12', f.call+'/3', f.call, 'call_test', base]
        kinds = ['codemode', 'exec', 'readFile', 'editFile', 'search', 'glob', 'writeFile']
        f.events.append(call(key, 'codemode', code='PRIVATE'))
        for k, kind in zip(keys[1:], kinds[1:]):
            f.events.append(call(k, kind=kind, command='PRIVATE', path='PRIVATE', content='PRIVATE'))
        f.write()
        expected = {k:dict(id=k, chat=f.chat, kind=kind, active=False, failed=False, finished=False)
                    for k, kind in zip(keys, kinds)}
        self.assertCountEqual(self.stream(), expected.values())
        f.write(events=[result(keys[1], True), result(key), result(key)], mode='a')
        expected[key]['finished'] = True
        expected[keys[1]].update(finished=True, failed=True)
        self.assertCountEqual(self.stream(), expected.values())

    def test_actions_labels_and_fallback(self):
        f = self.f
        f.events.extend([
            call('call_1', 'subagent', action='list', agent='researcher'),
            call('call_2', 'subagent_launch', agent='reviewer', task='PRIVATE'),
            call('call_3', 'todo', action='update', description='PRIVATE'),
            call('call_4', 'todo', action='PRIVATE'),
            call('call_5', 'subagent', workflow='PRIVATE', label='Review tests'),
            call('call_6', 'subagent', workflow='PRIVATE', label='curl PRIVATE'),
            call('call_7', 'bg_run', name='PRIVATE', command='PRIVATE'),
            call('call_8', 'PRIVATE', code='PRIVATE'),
            call('call_9', 'subagent', agent='researcher', task='PRIVATE'),
            call('call_10', 'subagent', action='approve', task='PRIVATE'),
            call('call_11', 'bg_run', name='Build', command='PRIVATE'),
        ])
        f.write()
        rows = {r['id']:(r['kind'],r.get('label')) for r in self.stream()}
        self.assertEqual(rows, {'call_1':('subagent_status',None), 'call_2':('subagent_launch','reviewer'),
            'call_3':('todo','update'), 'call_4':('todo',None), 'call_5':('subagent','Review tests'),
            'call_6':('subagent',None), 'call_7':('bg_run',None), 'call_8':('unknown',None),
            'call_9':('subagent','researcher'), 'call_10':('subagent_launch',None),
            'call_11':('bg_run','Build')})

    def test_workflows_and_single_in_one_chat_counts_follow_verified_rows(self):
        f = self.f
        first = f.call
        parent, children = f.workflow()
        f.run, f.call = fixtures.uid(), fixtures.uid()
        second = f.call
        f.launch(True)
        other = dict(parent, runId=f.run, toolCallId=f.call, steps=[])
        other['workflowChildren'] = dict(parent['workflowChildren'], workflowRunId=f.run, parentToolCallId=f.call, children=[])
        f.runner(225,other)
        f.save(other)
        f.run, f.call = fixtures.uid(), fixtures.uid()
        f.launch()
        f.runner(226)
        def counts():
            rows = self.stream()
            self.assertEqual(len(rows),3)
            self.assertTrue(all(r['finished'] and not r['failed'] for r in rows))
            self.assertTrue(all(r.get('label') == 'researcher' for r in rows if r['active']))
            return {r['id']:r.get('count',1) for r in rows if r['active']}
        self.assertEqual(counts(), {first:3, second:1, f.call:1})
        del f.live[222]
        self.assertEqual(counts(), {first:2, second:1, f.call:1})
        f.save(dict(parent, state='failed'))
        self.assertEqual(counts(), {second:1, f.call:1})
        f.live.clear()
        self.assertEqual(counts(), {})

    def test_background_job_exact_call_and_termination(self):
        f = self.f
        cwd = f.journals.parent
        f.events[0]['cwd'] = str(cwd)
        task = 'b12345678'
        output = f'.pi/tasks/{f.sid}-200/{task}.output'
        path = (cwd/output).with_suffix('.json')
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(dict(id=task, pid=222, status='running', cwd=str(cwd),
                                      outputPath=output, startTime=f.start, name='Build')))
        receipt = f'Started background task Build ({task})\nStatus: running\nPID: 222\nOutput: {output}\n'
        f.events.extend([call(f.call,'bg_run',command='PRIVATE'), result(f.call, output=receipt),
                         call('call_other','bg_run',command='PRIVATE'), result('call_other', True, receipt)])
        info = f.write().stat()
        f.index.write_text(json.dumps({f.chat:dict(inode=info.st_ino, offset=info.st_size,
            mtime=info.st_mtime_ns, cwd=str(cwd), pi_jobs=[], pi_launches=[], pi_launch_version=2)}))
        with patch('pi_activity.processes',return_value={222:(200,f.start//1000)}):
            rows = {r['id']:r for r in self.stream()}
            self.assertTrue(rows[f.call]['finished'] and rows[f.call]['active'])
            self.assertEqual(rows[f.call]['started'], f.start//1000)
            self.assertEqual(rows[f.call]['label'], 'Build')
            self.assertFalse(rows['call_other']['active'])
            self.assertTrue(rows['call_other']['failed'])
            f.write(events=[call('call_duplicate','bg_run',command='PRIVATE'),
                            result('call_duplicate',output=receipt)],mode='a')
            self.assertFalse(any(r['active'] for r in self.stream()))
            path.unlink()
            self.assertFalse(any(r['active'] for r in self.stream()))

    def test_pi_proof_chat_isolation_and_invalid_data(self):
        f = self.f
        start = f.events[0]
        tool = call(f.call,kind='exec',command='PRIVATE')
        f.write(f.parent, [start, tool, result(f.call, True)])
        f.write(events=[call('call_before',kind='readFile'), dict(start,harness='codex'),
                        call('call_other',kind='exec'), start, tool, call([],kind='exec'),
                        call('PRIVATE',kind='exec'),call('call_1/../2',kind='exec'),
                        call('call_bad',kind=[]), dict(start,sessionId='bad'),result(f.call)])
        self.assertCountEqual([(r['chat'],r['finished'],r['failed']) for r in self.stream()],
                              [(f.chat,False,False),(f.parent,True,True)])

    def test_migration_preserves_receipts_and_does_not_reread_unchanged_files(self):
        f = self.f
        path = f.launch()
        info = path.stat()
        prior = [f.sid, fixtures.uid(), fixtures.uid(), 'single']
        f.index.write_text(json.dumps({f.chat:dict(inode=info.st_ino,offset=info.st_size,
            mtime=info.st_mtime_ns,pi_jobs=[],pi_session=f.sid,pi_launches=[prior],
            pi_launch_version=2,runs=['r_prior'])}))
        self.assertEqual(self.stream()[0]['id'],f.call)
        saved = json.loads(f.index.read_text())[f.chat]
        self.assertIn(prior,saved['pi_launches'])
        self.assertEqual(saved['runs'],['r_prior'])
        with patch.object(Path,'open',side_effect=AssertionError('unchanged journal reread')):
            box_links.scan(path,saved,info)

    def test_offline_timeout_keeps_local_result(self):
        f = self.f
        f.write(events=f.events+[call(f.call,kind='readFile')])
        with patch('box_activity.subprocess.run', side_effect=subprocess.TimeoutExpired('offline',1)) as run:
            self.assertEqual(self.stream(time.monotonic()+6)[0]['id'],f.call)
            self.assertLessEqual(run.call_args.kwargs['timeout'],3)

    def test_recent_limits_and_expiry_preserve_legacy_proof(self):
        f = self.f
        f.launch()
        f.runner()
        many = [call('call_'+str(i),kind='exec') for i in range(160)]
        f.write(events=many,mode='a')
        first = self.stream()
        self.assertLessEqual(len(first),128)
        self.assertIn('call_159',{r['id'] for r in first})
        self.assertTrue(any(r['active'] for r in first))
        for _ in range(24):
            f.write(fixtures.uid(), f.events[:1]+many)
        self.assertLessEqual(len(self.stream()),512)
        saved = json.loads(f.index.read_text())
        self.assertLessEqual(sum(len(v.get('pi_stream',{})) for v in saved.values()),2048)
        f.now += 86401
        self.assertFalse(self.stream())
        self.assertTrue(json.loads(f.index.read_text())[f.chat]['pi_launches'])

    def test_corrupt_stream_cache_cannot_forward_text_or_disable_proof(self):
        f = self.f
        f.launch()
        f.runner()
        self.stream()
        data = json.loads(f.index.read_text())
        data[f.chat]['pi_stream'] = {'call_unknown':dict(kind='exec', label='PRIVATE'), 'call_test':[]}
        data[f.chat]['pi_jobs'] = [None, ['PRIVATE']]
        f.index.write_text(json.dumps(data))
        snapshot = box_activity.listing(0)
        self.assertNotIn('PRIVATE',json.dumps(snapshot)+f.index.read_text())
        self.assertEqual(len(snapshot['activity']),1)

    def test_session_change_and_partial_line_do_not_misattribute_result(self):
        f = self.f
        path = f.write(events=f.events+[call(f.call,kind='exec')])
        with path.open('a') as journal:
            journal.write(json.dumps(dict(event=result(f.call,True))))
        self.assertFalse(self.stream()[0]['finished'])
        cached = json.loads(f.index.read_text())[f.chat]
        with patch.object(Path,'open',side_effect=AssertionError('unchanged partial line')):
            box_links.scan(path,cached,path.stat())
        with path.open('a') as journal:
            journal.write('\n')
        self.assertTrue(self.stream()[0]['failed'])
        f.write(events=[dict(f.events[0],harness='other'),call('call_new',kind='exec')],mode='a')
        self.assertEqual([r['id'] for r in self.stream()],[f.call])

    def test_unsafe_or_invalid_labels_and_actions_are_never_cached(self):
        f = self.f
        f.write(events=f.events+[
            call('call_1','bg_run',name='Build',command='  build  '),
            call('call_2','subagent',agent='PRIVATE',label='token PRIVATE'),
            call('call_3','subagent',action=['PRIVATE'],agent='researcher'),
            call('call_4','todo',action='read',tasks=['PRIVATE']),
            call('call_5','bg_run',name='PRIVATE',command='PRIVATE'),
            call('call_6','codemode',code='PRIVATE'),
            call('PRIVATE','bg_run',command='PRIVATE')])
        self.assertEqual([r['label'] for r in self.stream() if 'label' in r],['read'])

    def test_busy_pass_defers_refresh_without_losing_receipts_or_advancing_cursor(self):
        f = self.f
        f.launch()
        f.runner()
        self.assertTrue(self.stream()[0]['active'])
        cached = json.loads(f.index.read_text())[f.chat]
        f.write(events=[call('call_added',kind='readFile')],mode='a')
        with patch('box_links.time.monotonic', side_effect=[1]+[10]*20):
            box_links.index()
        deferred = json.loads(f.index.read_text())[f.chat]
        self.assertEqual(deferred['offset'],cached['offset'])
        self.assertEqual(deferred['pi_launches'],cached['pi_launches'])
        self.assertEqual({r['id'] for r in self.stream()},{f.call,'call_added'})

    def test_index_drops_untrusted_pi_receipts_without_losing_valid_launch(self):
        f = self.f
        f.launch()
        self.stream()
        data = json.loads(f.index.read_text())
        data[f.chat]['pi_launches'].extend([None,[f.sid,'PRIVATE',f.run,'single']])
        data[f.chat]['calls'] = {'PRIVATE':'pi'}
        f.index.write_text(json.dumps(data))
        self.assertTrue(self.stream()[0]['finished'])
        self.assertEqual(len(json.loads(f.index.read_text())[f.chat]['pi_launches']),1)

    def test_one_invalid_remote_snapshot_cannot_hide_local_pi(self):
        f = self.f
        f.write(events=f.events+[call(f.call,kind='exec')])
        box_activity.CACHE.write_text('{"exec":null}')
        self.assertEqual(self.stream()[0]['id'],f.call)

    def test_list_sessions_entry_point_without_box_executable(self):
        f = self.f
        home = f.journals.parents[3]
        f.write(events=f.events+[call(f.call,kind='exec',command='PRIVATE'),result(f.call,True)])
        raw = subprocess.check_output([sys.executable,'-B',str(Path(__file__).with_name('box.py').resolve())],
            input='{"operation":"list_sessions"}', text=True, timeout=4, cwd=home,
            env=dict(PATH=str(home),HOME=str(home),ZERON_DATA_DIR=str(home)))
        self.assertNotIn('PRIVATE',raw)
        response = json.loads(raw)
        self.assertFalse(response['box_available'])
        self.assertEqual(response['pi_stream'], [dict(chat=f.chat,id=f.call,kind='exec',
            finished=True,failed=True,active=False)])
