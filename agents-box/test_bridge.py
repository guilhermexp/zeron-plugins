import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from shipyard.bridge import document

CHAT = '10000000-0000-4000-9000-000000000001'
SID = '20000000-0000-4000-9000-000000000002'
WORK = '12345678abcdef90'
class Bridge(unittest.TestCase):
    def setUp(self):
        tmp=TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=Path(tmp.name)
        self.record=dict(chat=CHAT,workspace=WORK,state='input',kind='agent',title='private')
        self.file=self.root/'org'/'user_a'/'journals'/(CHAT+'.jsonl')
        self.file.parent.mkdir(parents=True)
        self.file.write_text(json.dumps(dict(event=dict(type='sessionStarted',sessionId=SID,
            cwd='/home/agent/projects/repo',harness='claude-code',content='secret')))+'\n')

    def render(self,*rows):
        return document(list(rows),self.root,1000)['items']

    def test_maps_exact_journal_only(self):
        items=self.render(self.record)
        self.assertEqual((items[0]['agentSessionId'],items[0]['chat'],items[0]['state']),(SID,CHAT,'input'))
        for field in ('private','secret','/home/'):
            self.assertNotIn(field,json.dumps(items))
        self.file.unlink()
        self.assertEqual(self.render(self.record),[])

    def test_invalid_and_ambiguous_links_omitted(self):
        for change in [dict(chat='../no'),dict(workspace='abc&query'),dict(state='maybe'),dict(kind='cmd')]:
            self.assertEqual(self.render(dict(self.record,**change)),[])
        self.file.write_text(self.file.read_text()+self.file.read_text().replace(SID,CHAT))
        self.assertEqual(self.render(self.record),[])

    def test_external(self):
        row=dict(self.record,kind='exec',state='working',ref='exec/r_ab1',project='repo')
        items=self.render(row,row)
        self.assertEqual(len(items),1)
        self.assertEqual(items[0]['chat'],CHAT)
        self.assertNotIn('agentSessionId',items[0])
        self.assertNotIn('r_ab1',json.dumps(items))
        self.assertEqual(self.render(row,dict(row,chat=SID)),[])

class Navigation(unittest.TestCase):
    def setUp(self):
        from unittest.mock import patch
        server=patch('box_bridge.SERVER','https://box.example')
        server.start()
        self.addCleanup(server.stop)

    def test_missing_server_never_reads_token(self):
        from unittest.mock import patch
        from box_bridge import open_activity
        with patch('box_bridge.SERVER',''),patch('subprocess.check_output') as ssh:
            with self.assertRaises(RuntimeError):
                open_activity(CHAT,'exec/r_ab1')
            ssh.assert_not_called()

    def test_bare_parent_cannot_open_task(self):
        from unittest.mock import patch
        from box_bridge import open_activity
        row=dict(origin=CHAT,status='working',id='exec/r_ab1')
        with patch('box_activity.present',return_value=dict(activity=[row])), \
             patch('box_links.Links'),patch('subprocess.check_output') as ssh:
            with self.assertRaises(PermissionError):
                open_activity(SID,row['id'])
            row.update(status='succeeded')
            with self.assertRaises(PermissionError):
                open_activity(CHAT,row['id'])
            ssh.assert_not_called()

    def test_launch_and_return_share_one_opaque_key(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        from box_bridge import open_activity, sync_links
        from shipyard.bridge import document
        row=dict(chat=CHAT,state='working',kind='test',ref='test/root.12',
                 workspace=WORK,project='app',title='secret')
        activity=dict(origin=CHAT,status='working',id=row['ref'])
        with patch('box_bridge.store'),patch('box_activity.present',return_value=dict(activity=[activity])), \
             patch('box_links.Links'),patch('subprocess.run') as run, \
             patch('subprocess.check_output',return_value=b'{"token":"fixture"}'):
            run.return_value=SimpleNamespace(returncode=0,stdout='{"count":1}')
            sync_links([row])
            sent=run.call_args.kwargs['input']
            self.assertNotIn('secret',sent)
            self.assertNotIn('test/root.12',sent)
            doc=document(json.loads(sent),Path('.'),100)
            self.assertEqual(doc['items'][0]['chat'],CHAT)
            self.assertEqual(open_activity(CHAT,row['ref']),dict(opened=True))
            self.assertIn('activity='+doc['items'][0]['key'],run.call_args.kwargs['input'])
            self.assertNotIn('fixture',str(run.call_args.args))

    def test_interactive_link_has_precise_generation(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        from box_bridge import sync_links
        row=dict(chat=CHAT,state='input',kind='session',ref='session/example',created=123,workspace=WORK)
        with patch('box_bridge.store'),patch('subprocess.run') as run:
            run.return_value=SimpleNamespace(returncode=0,stdout='{"count":1}')
            sync_links([row])
            item=document(json.loads(run.call_args.kwargs['input']),Path('.'),100)['items'][0]
            self.assertEqual((item['session'],item['created']),('example',123))

    def test_own_agent_link_checks_freshness_and_chat(self):
        from box_bridge import agent_key
        data=dict(at=10,agents=[dict(chat=CHAT,key='e'*24)])
        self.assertEqual(agent_key(CHAT,data,20),'e'*24)
        self.assertIsNone(agent_key(SID,data,20))
        self.assertIsNone(agent_key(CHAT,data,71))
        data['agents'].append(dict(chat=CHAT,key='f'*24))
        self.assertIsNone(agent_key(CHAT,data,20))

class BackgroundBridge(unittest.TestCase):
    def test_only_observed_finished_turn_is_forwarded(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        from box_bridge import sync_links
        row=dict(chat=CHAT,state='working',kind='session',ref='session/example',created=123.0,workspace=WORK,
                 backgroundSince='2026-01-01T00:00:00Z')
        s=dict(name='example',created='1970-01-01T00:02:03Z',state_since='2026-12-19T23:39:42.629134959-05:00',
               agent_state='finished',background=True)
        def read(at=90, **kw):
            with patch('box_bridge.store'),patch('subprocess.run') as run,patch('box_bridge.time.time',return_value=100), \
                 patch('box_bridge.read',return_value=dict(at=at,sessions=[dict(s,**kw)])):
                run.return_value=SimpleNamespace(returncode=0,stdout='{"count":1}')
                sync_links([row])
                return document(json.loads(run.call_args.kwargs['input']),Path('.'),100)['items'][0]
        self.assertEqual(read()['backgroundSince'],s['state_since'])
        for item in (read(10), read(agent_state='waiting'),read(exited=True),read(created='1970-01-01T00:02:04Z')):
            self.assertNotIn('backgroundSince',item)

    def test_pi_rows_never_leave_the_mac(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        from box_bridge import sync_links
        local = [dict(chat=CHAT, state='working', workspace=WORK, kind=k,
                      ref=k+'/child',project='local-only') for k in ('pi', 'pi-subagent')]
        # A misclassified row must also be rejected by its local reference.
        local.append(dict(local[-1],kind='agent'))
        remote = dict(chat=SID,state='working',workspace=WORK,kind='agent',ref='agent/'+SID)
        with patch('box_bridge.store'), patch('subprocess.run') as run, patch('box_bridge.read',return_value={}):
            run.return_value=SimpleNamespace(returncode=0,stdout='{"count":1}')
            sync_links(local+[remote])
            self.assertEqual(json.loads(run.call_args.kwargs['input']),[remote])
