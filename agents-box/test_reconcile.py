import unittest
from shipyard.reconcile import reconcile

AT = '2026-12-19T18:00:00Z'
def note(**more):
    return dict(dict(id='one', path='/a', time=AT, box='agents-us', category='waiting', read=False), **more)

def event(kind, offset, agent='a', path='/a'):
    return dict(type='agent.'+kind, time=f'2026-12-19T18:00:{offset:02}Z',
                data=dict(path=path,agent_session_id=agent,reason='permission'))

class TestReconciliation(unittest.TestCase):
    def test_move_preserves_history(self):
        before=dict(version=1, notes=[note(),note(id='two',category='review')])
        after=reconcile(before,[event('waiting',0),event('started',1,path='/b')])
        self.assertEqual(after,dict(version=1,notes=[note(read=True,resolved=True),before['notes'][1]]))
        self.assertFalse(before['notes'][0]['read'])
        self.assertEqual(reconcile(after,[]),after)

    def test_fail_closed(self):
        before=dict(version=1,notes=[note()])
        for rows in [[],[event('started',2)], [event('waiting',0),event('finished',1,'b')],
                     [event('waiting',0),event('waiting',1,'b'),event('exited',2)],
                     [event('waiting',0),event('waiting',1)], [event('waiting',0,None),event('ready',2,None)]]:
            self.assertEqual(reconcile(before,rows),before)

    def test_named_or_other_box(self):
        before=dict(version=1,notes=[note(box='other'),note(session='native')])
        self.assertEqual(reconcile(before,[event('waiting',0),event('exited',1)]),before)
