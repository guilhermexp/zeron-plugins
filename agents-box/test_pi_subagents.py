"""Local launch proofs and live Pi runner snapshots, without a remote probe."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

import box_activity
import box_links


def uid():
    return str(uuid4())


class Subagents(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name).resolve()
        self.journals = home/'orgs/org/user_test/journals'
        self.journals.mkdir(parents=True)
        self.index = home/'state/technical-index.json'
        self.index.parent.mkdir()
        self.root = home/f'pi-subagents-uid-{os.getuid()}'/'async-subagent-runs'
        self.root.mkdir(parents=True)
        self.chat, self.parent, self.sid, self.call, self.run, self.boot = [uid() for _ in range(6)]
        self.session = f'/private/pi/2026-12-20T00-00-00-000Z_{self.sid}.jsonl'
        self.now = int(time.time())
        self.start = (self.now - 10)*1000
        self.live = {}
        self.events = [dict(type='sessionStarted',harness='pi',sessionId=self.sid)]
        (self.journals.parent/'delegated-tasks.json').write_text(json.dumps(
            dict(tasks=[dict(childChatId=self.chat,parentChatId=self.parent)])))
        for name,value in [('box_links.ZERON',home), ('box_links.STATE',self.index.parent),
                           ('box_links.HOME',home), ('box_activity.CACHE',home/'empty'),
                           ('tempfile.gettempdir',lambda: str(home))]:
            self.replace(name, value)

    def replace(self, name, obj):
        p = patch(name, obj)
        p.start()
        self.addCleanup(p.stop)

    def write(self, chat=None, events=None, mode='w'):
        path = self.journals/((chat or self.chat)+'.jsonl')
        with path.open(mode) as stream:
            for e in self.events if events is None else events:
                stream.write(json.dumps(dict(event=e))+'\n')
        return path

    def launch(self, workflow=False):
        arg = dict(workflow='PRIVATE') if workflow else dict(agent='researcher',task='PRIVATE')
        headline = 'Async workflow' if workflow else 'Async: researcher'
        self.events += [dict(type='toolCall',id=self.call,call=dict(name='subagent',input=arg)),
                        dict(type='toolResult',id=self.call,isError=False,
                             output=f'Run fan-out: 1/10 used, 9 remaining\n{headline} [{self.run}]\n\nDetached. PRIVATE')]
        return self.write()

    def save(self, rec):
        path = self.root/rec['runId']/'status.json'
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps(rec))
        return path

    def runner(self, pid=221, parent=None):
        run = uid() if parent else self.run
        proof = dict(state='pending',runId=run,runnerProcessInstanceId=uid())
        step = dict(agent='researcher',status='running',startedAt=self.start,
                    description='PRIVATE',sessionName='PRIVATE',processTerminal=proof)
        rec = dict(mode='single',runId=run,sessionId=self.session,state='running',startedAt=self.start,
                   pid=pid,bootId=self.boot,toolCallId=uid() if parent else self.call,
                   completionOwnerProcess=dict(pid=200,bootId=self.boot),
                   processTerminal=proof,steps=[step],cwd='PRIVATE')
        (self.root/run).mkdir(exist_ok=True)
        (self.root/run/'process-terminal.json').write_text(json.dumps(proof))
        self.live[pid] = (200,self.start//1000)
        if parent:
            key = uid()
            rec.update(parentWorkflowRunId=parent['runId'], workflowKey=key)
            parent['steps'].append(dict(runId=run,agent='researcher',status='running',
                workflowKey=key,parentWorkflowRunId=parent['runId'],**{'async':True}))
            parent['workflowChildren']['children'].append(dict(
                runId=run,childId=key,agent='researcher',state='running'))
        self.save(rec)
        return rec

    def workflow(self):
        self.launch(True)
        parent = dict(mode='workflow',runId=self.run,sessionId=self.session,toolCallId=self.call,
                      pid=200,bootId=self.boot,state='running',startedAt=self.start-2000,steps=[],
                      workflowChildren=dict(workflowRunId=self.run,parentToolCallId=self.call,
                                            workflowState='running',inventoryComplete=False,children=[]))
        children = [self.runner(pid,parent) for pid in range(221,224)]
        self.save(parent)
        return parent,children

    def rows(self):
        with patch('pi_subagents.processes',return_value=self.live), \
             patch('pi_subagents.boot_id',return_value=self.boot), \
             patch('time.time',return_value=self.now):
            rows = box_activity.listing(0)['activity']
        self.assertNotIn('PRIVATE',json.dumps(rows)+self.index.read_text())
        return rows

    def test_local_background_survives_lost_subagent_metadata(self):
        self.launch()
        self.runner()
        cwd = self.journals.parent
        self.events[0]['cwd'] = str(cwd)
        task = 'b12345678'
        output = f'.pi/tasks/{self.sid}-200/{task}.output'
        job = (cwd/output).with_suffix('.json')
        job.parent.mkdir(parents=True)
        job.write_text(json.dumps(dict(id=task,pid=222,status='running',cwd=str(cwd),
                                       outputPath=output,startTime=self.start,name='Wait')))
        self.events += [dict(type='toolCall',id='bg',call=dict(name='bg_run',input=dict(command='PRIVATE'))),
                        dict(type='toolResult',id='bg',isError=False,output=(
                            f'Started background task Wait ({task})\nStatus: running\nPID: 222\nOutput: {output}\n'))]
        self.write()
        with patch('pi_activity.processes',return_value={222:(200,self.start//1000)}):
            self.assertEqual([r['kind'] for r in self.rows()],['pi','pi-subagent'])
            (self.root/self.run/'process-terminal.json').unlink()
            self.assertEqual([r['kind'] for r in self.rows()],['pi'])

    def test_workflow_deduplicates_and_removes_each_child(self):
        parent,children = self.workflow()
        markers = self.root/'.active-runs'
        markers.mkdir()
        for rec in [parent,*children]:
            (markers/rec['runId']).touch()
        rows = self.rows()
        self.assertEqual({r['title'] for r in rows},{'researcher 1','researcher 2','researcher 3'})
        self.assertEqual({r['id'] for r in rows},{'pi-subagent/'+c['runId'] for c in children})
        self.assertTrue(all(r['chats']==[self.chat] for r in rows))
        self.save(dict(children[1],state='complete'))
        self.assertEqual({r['id'] for r in self.rows()},{rows[0]['id'],rows[2]['id']})
        parent['steps'][0]['status']='completed'
        self.save(parent)
        self.assertEqual([r['id'] for r in self.rows()],[rows[2]['id']])
        parent['workflowChildren']['children'][2]['state']='failed'
        self.save(parent)
        self.assertFalse(self.rows())

    def test_siblings_keep_their_labels_when_a_child_finishes(self):
        parent,children = self.workflow()
        before = {r['id']:r['title'] for r in self.rows()}
        for child in children[:2]:
            self.save(dict(child,state='complete'))
            del before['pi-subagent/'+child['runId']]
            self.assertEqual({r['id']:r['title'] for r in self.rows()},before)

    def test_workflow_needs_exact_parent_and_child(self):
        parent,children = self.workflow()
        for changes in (dict(state='failed'),dict(pid=201),dict(toolCallId=uid()),
                        dict(sessionId=uid()),dict(endedAt=self.start)):
            self.save(dict(parent,**changes))
            self.assertFalse(self.rows())
        self.save(parent)
        for changes in (dict(workflowKey=uid()),dict(parentWorkflowRunId=uid()),dict(sessionId=uid())):
            self.save(dict(children[0],**changes))
            self.assertEqual(len(self.rows()),2)
        (self.root/children[0]['runId']/'status.json').unlink()
        self.assertEqual(len(self.rows()),2)

    def test_workflow_with_one_projection_and_repeated_children(self):
        parent,children = self.workflow()
        steps = parent.pop('steps')
        parent['workflowChildren']['children'] *= 2
        self.save(parent)
        self.assertEqual(len(self.rows()),3)
        parent.pop('workflowChildren')
        parent['steps'] = steps
        self.save(parent)
        self.assertEqual(len(self.rows()),3)
        self.save(dict(children[1],pid=children[0]['pid']))
        self.assertEqual([row['id'] for row in self.rows()],['pi-subagent/'+children[2]['runId']])

    def test_active_index_filters_history_and_journal_symlinks(self):
        path = self.launch()
        self.runner()
        markers = self.root/'.active-runs'
        markers.mkdir()
        self.assertFalse(self.rows())
        (markers/self.run).touch()
        self.assertEqual(len(self.rows()),1)
        other = path.with_suffix('.moved')
        path.rename(other)
        path.symlink_to(other)
        self.assertFalse(self.rows())

    def test_real_process_exits_before_receipt_changes(self):
        self.launch()
        self.start = int(time.time()*1000)
        with patch('pi_subagents.boot_id',return_value=self.boot):
            with subprocess.Popen(['/bin/cat'],stdin=subprocess.PIPE,start_new_session=True) as child:
                rec = self.runner(child.pid)
                rec['completionOwnerProcess']['pid'] = os.getpid()
                self.save(rec)
                self.assertEqual(len(box_activity.listing(0)['activity']),1)
            self.assertFalse(box_activity.listing(0)['activity'])

    def test_codex_call_syntax(self):
        base = 'call_'+'a'*32
        suffix = '|fc_'+'f'*50
        for valid in (uid(),base,base+suffix,base+suffix.replace('|','%7C')):
            self.assertTrue(box_links.PI_CALL.fullmatch(valid))
        for bad in (base[:-1]+suffix,base+'a'+suffix,base+'|',base+'|fc_',base+suffix[:-1],
                    base+suffix+'a',base+suffix+'\n',base+suffix+suffix,base+suffix[:-1]+'g',
                    base.replace('a'*32,'z'*32)+suffix,base+suffix.replace('|fc_', '|xx_')):
            self.assertIsNone(box_links.PI_CALL.fullmatch(bad))

    def test_codex_workflow_migrates_empty_launch_index_once(self):
        self.call = 'call_'+'1'*32+'|fc_'+'a'*50
        parent,children = self.workflow()
        info = (self.journals/(self.chat+'.jsonl')).stat()
        self.index.write_text(json.dumps({self.chat:dict(inode=info.st_ino,offset=info.st_size,
            mtime=info.st_mtime_ns,pi_jobs=[],pi_session=self.sid,pi_launches=[])}))
        self.assertEqual(len(self.rows()),3)
        cached = json.loads(self.index.read_text())[self.chat]
        self.assertEqual(cached['pi_launches'],[[self.sid,self.call,self.run,'workflow']])
        with patch.object(Path,'open',side_effect=AssertionError('unchanged journal reread')):
            box_links.scan(self.journals/(self.chat+'.jsonl'),cached,info)
        other = self.call[:-1]+'b'
        parent['workflowChildren']['parentToolCallId'] = other
        self.save(dict(parent,toolCallId=other))
        self.assertFalse(self.rows())

    def test_official_v5_scout_title(self):
        self.launch()
        rec = self.runner()
        rec['steps'][0]['agent'] = 'v5-scout'
        self.save(rec)
        self.assertEqual([r['title'] for r in self.rows()],['v5-scout'])

    def test_direct_backfill_and_exact_contract(self):
        path = self.launch()
        self.runner()
        info = path.stat()
        self.index.write_text(json.dumps({self.chat:dict(inode=info.st_ino,offset=info.st_size,
            mtime=info.st_mtime_ns,pi_jobs=[],pi_session=self.sid,runs=['r_prior'])}))
        self.assertEqual(self.rows(),[dict(id='pi-subagent/'+self.run,kind='pi-subagent',
            origin=self.chat,chats=[self.chat],project='Pi',title='researcher',agent='Pi',
            status='working',started=self.start//1000,duration=10,pending=False)])
        self.assertEqual(json.loads(self.index.read_text())[self.chat]['runs'],['r_prior'])
        self.assertFalse(box_activity.present(box_links.Links(),{},self.now)['activity'])
        self.write(self.parent)
        self.assertFalse(self.rows())

    def test_incremental_result_and_independent_jobs(self):
        self.launch()
        self.runner()
        self.write(events=self.events[:-1])
        self.assertFalse(self.rows())
        self.write(events=self.events[-1:],mode='a')
        self.assertEqual(len(self.rows()),1)
        self.run,self.call = uid(),uid()
        self.launch()
        self.runner(222)
        self.assertEqual({r['title'] for r in self.rows()},{'researcher 1','researcher 2'})

    def test_only_successful_receipts_count(self):
        self.launch()
        self.runner()
        start,call,result = self.events
        for events in ([start,dict(call,call=dict(name='subagent_launch')),result],
                       [start,dict(call,call=dict(name='subagent',input=dict(action='list'))),result],
                       [start,call,dict(result,isError=True)], [start,call,dict(result,output='PRIVATE')],
                       [start,call,dict(result,id=uid())], [start,call,dict(start,sessionId=uid()),result],
                       [dict(start,harness='other'),call,result],[dict(start,sessionId=uid()),call,result]):
            self.write(events=events).touch()
            self.assertFalse(self.rows())

    def test_bad_status_process_and_terminal_proof(self):
        self.launch()
        rec = self.runner()
        path = self.save(rec)
        for changes in (dict(pid=0),dict(bootId=uid()),dict(startedAt=1),dict(deadlineAt=self.start),
                        dict(toolCallId=uid()),dict(sessionId=self.session+'.bak'),dict(state='failed'),
                        dict(steps=[None]),dict(steps=[]),dict(steps=[dict(rec['steps'][0],status='completed')]),
                        dict(processTerminal=dict(state='observed')),dict(completionOwnerProcess={}),
                        dict(parentWorkflowRunId=uid()),dict(endedAt=self.start)):
            self.save(dict(rec,**changes))
            self.assertFalse(self.rows(),list(changes))
        path.write_text(json.dumps(dict(rec,runId=uid())))
        self.assertFalse(self.rows())
        self.save(rec)
        for live in ({},{221:(1,self.start//1000)},{221:(200,self.now)}):
            self.live=live
            self.assertFalse(self.rows())
        self.live={221:(200,self.start//1000)}
        self.assertEqual(len(self.rows()),1)
        path.with_name('process-terminal.json').write_text(json.dumps(dict(rec['processTerminal'],state='observed')))
        self.assertFalse(self.rows())

    def test_untrusted_labels_and_files(self):
        self.launch()
        rec = self.runner()
        for name in ('PRIVATE','secret-key','ssh','b01234567','curl -H PRIVATE',uid(),None,[]):
            rec['steps'][0]['agent']=name
            path=self.save(rec)
            self.assertTrue(all(r['title']=='Pi' for r in self.rows()))
        rec['steps'][0]['agent']='researcher'
        self.save(rec)
        other=path.with_suffix('.other')
        path.rename(other)
        path.symlink_to(other)
        self.assertFalse(self.rows())
        path.unlink()
        other.rename(path)
        folder = path.parent
        folder.rename(folder.with_name('moved'))
        folder.symlink_to(folder.with_name('moved'))
        self.assertFalse(self.rows())
        folder.unlink()
        folder.with_name('moved').rename(folder)
        path.write_text(json.dumps(rec)+' '*300000)
        self.assertFalse(self.rows())
        path.write_text('{')
        self.assertFalse(self.rows())
