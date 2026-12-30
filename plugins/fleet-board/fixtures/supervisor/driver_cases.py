"""Card driver contract tests: every script-only action on a local fixture board.

Board scripts (board-move, board-comment, note, board-read) run for real against a seeded local store; the
scripts that need a remote or a worktree (worktree, update-branch, verify-main, ...) are stubbed and recorded.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PLUGIN = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(PLUGIN / 'scripts'))
from supervisor import driver, scripts, state  # noqa: E402

FAKE_ROLE = PLUGIN / 'fixtures' / 'supervisor' / 'fake_role.py'
BRANCH = 'fleet/12-add-subtract'
CONFIG = {'board': {'repo': 'acme/toy'}, 'review': {'stages': [{'name': 'security'}, {'name': 'perf'}]},
          'commands': {}}


def ok(stdout=''):
    return scripts.ScriptResult(0, stdout, '', False)


def fail_with(stderr, rc=1):
    return scripts.ScriptResult(rc, '', stderr, False)


class Board:
    def __init__(self, base, config=None):
        self.root = Path(base).resolve() / 'repo'
        self.root.mkdir()
        subprocess.run(['git', '-C', str(self.root), 'init', '-q'], check=True)
        (self.root / '.fleet-board.yml').write_text(
            'board:\n  repo: acme/toy\nworktrees:\n  dir: .fw\nreview:\n  stages:\n'
            '    - name: security\n      agent: sec-reviewer\n      model: opus\n'
            '    - name: perf\n      agent: perf-reviewer\n      model: sonnet\n')
        (self.root / '.fleet-board' / 'cards').mkdir(parents=True)
        (self.root / '.fleet-board' / 'next').write_text('100\n')
        self.fake = Path(base).resolve() / 'fake'
        self.fake.mkdir()
        os.environ['FLEET_BOARD_CLAUDE'] = str(FAKE_ROLE)
        self.env = {'FLEET_BOARD_USER': 'fleet-bot', 'FAKE_ROLE_DIR': str(self.fake), 'FAKE_ROLE_CARD': '12',
                    'FAKE_ROLE_ROLE': '', 'FAKE_STAGE_DIR': str(self.fake)}
        self.worktree = str(self.root / '.fw' / '12-add-subtract')
        self.config = config or CONFIG
        self.calls = []
        self.gh_calls = []
        self.stubs = {'review-stages.sh': ok('[]\n')}
        self.gh_result = ok()
        self.git_calls = []
        self.git_result = ok('abc1234\n')
        self.state = state.State('run-1')
        self.driver = driver.CardDriver(self.root, lambda: self.config, self.state, run=self.run, gh=self.gh,
                                        git=self.git, env=self.env, log_dir=Path(base).resolve() / 'logs')

    def plans(self, *plans):
        for i, plan in enumerate(plans, 1):
            (self.fake / ('%d.json' % i)).write_text(json.dumps(plan))

    def fake_calls(self, at_least=0):
        path = self.fake / 'log.jsonl'
        end = time.monotonic() + 15
        while True:
            calls = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
            if len(calls) >= at_least or time.monotonic() > end:
                return calls
            time.sleep(0.05)

    def prompt(self, n=1):
        argv = self.fake_calls(n)[n - 1]['argv']
        return argv[argv.index('-p') + 1]

    def git(self, cwd, *args):
        self.git_calls.append((str(cwd),) + tuple(str(a) for a in args))
        r = self.git_result
        return r(*args) if callable(r) else r

    def run(self, root, name, *args, **kw):
        self.calls.append((name,) + tuple(str(a) for a in args))
        if name in self.stubs:
            stub = self.stubs[name]
            return stub(*args) if callable(stub) else stub
        return scripts.run(root, name, *args, env=self.env, **kw)

    def gh(self, root, *args):
        self.gh_calls.append(tuple(args))
        r = self.gh_result
        return r(*args) if callable(r) else r

    def scripts_called(self):
        """Script names in call order, without the note reads and merges."""
        return [c[0] for c in self.calls if c[0] != 'note.sh']

    def seed(self, number, card_state='ready', body='', acceptance=('does it',), blocked_by=()):
        card = {'number': number, 'title': 'Add subtract', 'body': body, 'state': card_state, 'labels': [],
                'acceptance': list(acceptance), 'blocked_by': list(blocked_by), 'next_comment_id': 1, 'comments': [],
                'created_at': '2026-01-01T00:00:00Z'}
        (self.root / '.fleet-board' / 'cards' / ('%d.json' % number)).write_text(json.dumps(card))

    def card(self, number=12):
        return json.loads((self.root / '.fleet-board' / 'cards' / ('%d.json' % number)).read_text())

    def note(self, number=12):
        r = scripts.run(self.root, 'note.sh', 'get', number, env=self.env)
        assert r.rc == 0, r
        return json.loads(r.stdout)

    def put_note(self, patch, number=12):
        path = self.root / 'patch.json'
        path.write_text(json.dumps(patch))
        r = scripts.run(self.root, 'note.sh', 'merge', number, str(path), env=self.env)
        assert r.rc == 0, r

    def comments(self, number=12):
        return [c['body'] for c in self.card(number)['comments'] if 'fleet-board:manager-note' not in c['body']]


def candidate(action, **kw):
    row = {'number': 12, 'action': action, 'reason': 'because', 'state': 'ready', 'branch': BRANCH,
           'worktree': None, 'pr': 34, 'models': {'implementor': 'sonnet', 'reviewer': 'opus', 'fixer': 'sonnet'},
           'escalated': False, 'findings': None, 'waiting_on': None, 'comment_needed': None, 'lint': None,
           'lint_marker': None, 'head_sha': 'abc1234', 'round': None, 'stage': None}
    row.update(kw)
    return row


def board_for(base, card_state='ready', **kw):
    b = Board(base, kw.pop('config', None))
    b.seed(12, card_state, **kw)
    return b


def wait_for(started, limit=30):
    session = started.action.session
    end = time.monotonic() + limit
    while time.monotonic() < end:
        result = session.poll()
        if result is not None:
            return result
        time.sleep(0.05)
    raise AssertionError('role session did not finish')


def run_role(b, started):
    """Wait for the session and hand its result to finish()."""
    return b.driver.finish(started.action, wait_for(started))


def worktree_ok(b):
    b.stubs['worktree.sh'] = lambda *a: ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': 'abc1234',
                                                       'base': 'bace000'})
                                           if a[0] == 'review' else b.worktree + '\n')


LAST_REVIEW = {'round': 1, 'sha': 'abc1234', 'critical': 0, 'important': 1, 'stage': None, 'agent': None,
               'model': None, 'provider': None, 'findings': [{'severity': 'Important', 'text': 'no test'}]}


def begin(b, action, **kw):
    kw.setdefault('worktree', b.worktree)
    return b.driver.begin(candidate(action, **kw))



def test_begin_copies_the_epic_of_the_row(base):
    b = board_for(base, 'in_review')
    started = begin(b, 'block', state='in_review', reason='r', epic=1)
    assert started.action.epic == 1, started.action
    sub = Path(base) / 'bad'
    sub.mkdir()
    b = board_for(sub, 'in_review')
    assert begin(b, 'block', state='in_review', reason='r', epic='1').action.epic is None
    sub = Path(base) / 'none'
    sub.mkdir()
    b = board_for(sub, 'in_review')
    assert begin(b, 'block', state='in_review', reason='r').action.epic is None

def test_start_runs_setup_and_returns_a_session(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    assert started.kind == 'session' and started.action.action == 'start'
    assert started.action.card == 12 and started.action.role == 'implementor'
    assert b.scripts_called() == ['worktree.sh', 'board-move.sh', 'board-read.sh'], b.calls
    assert b.calls[0] == ('worktree.sh', 'create', '12', BRANCH, b.worktree)
    assert b.calls[1] == ('board-move.sh', '12', 'in_progress')
    assert b.card()['state'] == 'in_progress'
    note = b.note()
    assert note['branch'] == BRANCH and note['worktree'] == b.worktree and note['round'] == 0, note
    assert note['implementor_attempts'] == 1 and note['models']['implementor'] == 'sonnet', note
    assert note['state'] == 'in_progress'
    assert b.state.active[12] is started.action and started.action.session is not None
    wait_for(started)
    assert b.fake_calls()[0]['argv'][b.fake_calls()[0]['argv'].index('--agent') + 1] == 'fleet-board:implementor'


def test_failed_step_counts_once_and_stops(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = fail_with('fleet-board: boom\nsecond line\n')
    started = begin(b, 'start')
    assert started.kind == 'done' and 12 not in b.state.active
    assert b.scripts_called() == ['worktree.sh'], b.calls
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'] == 'fleet-board: boom', note
    assert b.card()['state'] == 'ready'
    begin(b, 'start')
    assert b.note()['action_failures'] == 2
    assert [e for e in b.state.events if e['type'] == 'action_failed'], list(b.state.events)


def test_timed_out_step_counts_a_failure(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = scripts.ScriptResult(124, '', '', True)
    begin(b, 'start')
    assert b.note()['last_action_error'] == 'worktree.sh timed out'


def test_start_review_routes_moves_and_notes(base):
    b = board_for(base, 'in_progress')
    b.stubs['review-stages.sh'] = ok('["security"]\n')
    b.stubs['worktree.sh'] = ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': 'abc1234', 'base': 'bace000'}))
    started = begin(b, 'start_review', state='in_progress')
    assert started.kind == 'session' and started.action.role == 'reviewer' and started.action.session
    assert b.scripts_called() == ['review-stages.sh', 'board-move.sh', 'board-read.sh', 'worktree.sh'], b.calls
    assert b.calls[-1] == ('worktree.sh', 'review', '12', '34'), b.calls
    assert b.calls[0] == ('review-stages.sh', 'route', '12', '34')
    assert b.calls[1] == ('board-move.sh', '12', 'in_review')
    assert b.card()['state'] == 'in_review'
    note = b.note()
    assert note['round'] == 1 and note['pr'] == 34 and note['state'] == 'in_review', note


STACK = {'parent': 7, 'base': 'fleet/7-parent-card'}
START_SHA = 'a' * 40


def test_start_with_stack_creates_from_the_parent_branch_and_notes_the_stack(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.git_result = lambda *a: ok(START_SHA + '\n') if a[0] == 'rev-parse' else ok('')
    started = begin(b, 'start', stack=STACK)
    assert started.kind == 'session', b.state.events
    assert b.calls[0] == ('worktree.sh', 'create', '12', BRANCH, b.worktree, 'fleet/7-parent-card'), b.calls
    stack = b.note()['stack']
    assert stack == {'parent': 7, 'base': 'fleet/7-parent-card', 'start': START_SHA, 'attention': None}, stack


def test_start_with_stack_null_makes_the_calls_it_makes_today(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start', stack=None)
    assert started.kind == 'session'
    assert b.scripts_called() == ['worktree.sh', 'board-move.sh', 'board-read.sh'], b.calls
    assert b.calls[0] == ('worktree.sh', 'create', '12', BRANCH, b.worktree)
    assert b.git_calls == [] and b.note()['stack'] is None


def test_start_review_with_stack_retargets_the_pr_before_route(base):
    b = board_for(base, 'in_progress')
    b.put_note({'stack': {'parent': 7, 'base': 'fleet/7-parent-card', 'start': START_SHA, 'attention': None}})
    order = []
    b.stubs['review-stages.sh'] = lambda *a: (order.append('route'), ok('[]\n'))[1]
    b.stubs['worktree.sh'] = ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': 'abc1234', 'base': 'bace000'}))
    b.gh_result = lambda *a: (order.append('gh') if a[:2] == ('pr', 'edit') else None, ok())[1]
    started = begin(b, 'start_review', state='in_progress')
    assert started.kind == 'session'
    assert b.gh_calls[0] == ('pr', 'edit', '34', '--repo', 'acme/toy', '--base', 'fleet/7-parent-card'), b.gh_calls
    assert order == ['gh', 'route'], order


def test_start_review_with_stack_fails_when_the_retarget_fails(base):
    b = board_for(base, 'in_progress')
    b.put_note({'stack': {'parent': 7, 'base': 'fleet/7-parent-card', 'start': START_SHA, 'attention': None}})
    b.gh_result = fail_with('gh broke\n')
    assert begin(b, 'start_review', state='in_progress').kind == 'done'
    assert 'review-stages.sh' not in [c[0] for c in b.calls], b.calls
    assert b.card()['state'] == 'in_progress' and b.note()['action_failures'] == 1


def test_start_review_without_stack_makes_no_gh_pr_edit_call(base):
    b = board_for(base, 'in_progress')
    b.stubs['worktree.sh'] = ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': 'abc1234', 'base': 'bace000'}))
    assert begin(b, 'start_review', state='in_progress').kind == 'session'
    assert not [c for c in b.gh_calls if c[:2] == ('pr', 'edit')], b.gh_calls


def test_start_review_route_failure_moves_nothing(base):
    b = board_for(base, 'in_progress')
    b.stubs['review-stages.sh'] = fail_with('route broke\n')
    assert begin(b, 'start_review', state='in_progress').kind == 'done'
    assert b.card()['state'] == 'in_progress'
    assert b.scripts_called() == ['review-stages.sh']
    note = b.note()
    assert note['action_failures'] == 1 and note['pr'] is None and note['last_action_error'] == 'route broke'


# test_advance_stage_moves_and_records_the_stage is removed: it moved a card into review_security and
# review_perf, the per-stage columns this card retires (owner decision 2026-11-14, card 289).
def test_advance_stage_rejects_an_unknown_stage(base):
    b = board_for(base, 'in_review')
    assert begin(b, 'advance_stage', state='in_review', stage={'name': 'nosuch'}).kind == 'done'
    assert 'board-move.sh' not in b.scripts_called()
    assert b.note()['last_action_error'] == 'invalid state: review_nosuch'


def test_update_branch_runs_worktree_then_script(base):
    b = board_for(base, 'in_review')
    b.put_note({'action_failures': 2, 'last_action_error': 'older'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['update-branch.sh'] = ok()
    assert begin(b, 'update_branch', state='in_review').kind == 'done'
    assert b.scripts_called() == ['worktree.sh', 'update-branch.sh'], b.calls
    assert ('update-branch.sh', '12', '34', BRANCH, b.worktree) in b.calls
    note = b.note()
    assert note['action_failures'] == 0 and note['last_action_error'] is None
    assert b.card()['state'] == 'in_review'


def test_update_branch_conflict_counts_once_and_never_blocks(base):
    b = board_for(base, 'in_review')
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['update-branch.sh'] = fail_with('merge of origin/main into fleet/12 conflicts\n')
    assert begin(b, 'update_branch', state='in_review').kind == 'done'
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'].startswith('merge of origin/main')
    assert b.card()['state'] == 'in_review' and 'board-move.sh' not in b.scripts_called()


def test_land_runs_worktree_then_stack_land(base):
    b = board_for(base, 'in_review')
    b.put_note({'action_failures': 2, 'last_action_error': 'older'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['stack-land.sh'] = ok()
    assert begin(b, 'land', state='in_review').kind == 'done'
    assert b.scripts_called() == ['worktree.sh', 'stack-land.sh'], b.calls
    assert b.calls[0] == ('worktree.sh', 'create', '12', BRANCH, b.worktree)
    assert ('stack-land.sh', '12', '34', BRANCH, b.worktree) in b.calls
    note = b.note()
    assert note['action_failures'] == 0 and note['last_action_error'] is None
    assert b.card()['state'] == 'in_review' and 'board-move.sh' not in b.scripts_called()


def test_a_landing_clears_a_stale_conflicted_files(base):
    # #476 (2026-11-18): a conflict recorded before the parent merged survived a clean landing, so the
    # planner sent a fixer for a conflict that no longer existed and the card blocked itself
    b = board_for(base, 'in_review')
    b.put_note({'conflicted_files': ['plugins/x/scripts.py']})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['stack-land.sh'] = ok()
    assert begin(b, 'land', state='in_review').kind == 'done'
    assert not b.note().get('conflicted_files'), b.note()


def test_a_clean_update_branch_clears_a_stale_conflicted_files(base):
    b = board_for(base, 'in_review')
    b.put_note({'conflicted_files': ['plugins/x/scripts.py']})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['update-branch.sh'] = ok()
    assert begin(b, 'update_branch', state='in_review').kind == 'done'
    assert not b.note().get('conflicted_files'), b.note()


def test_a_landing_that_waits_keeps_conflicted_files(base):
    b = board_for(base, 'in_review')
    b.put_note({'conflicted_files': ['plugins/x/scripts.py']})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['stack-land.sh'] = fail_with('parent not landed yet\n', rc=3)
    assert begin(b, 'land', state='in_review').kind == 'done'
    assert b.note().get('conflicted_files') == ['plugins/x/scripts.py'], b.note()


def test_land_without_a_pr_passes_a_dash(base):
    b = board_for(base, 'in_progress')
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['stack-land.sh'] = ok()
    assert begin(b, 'land', state='in_progress', pr=None).kind == 'done'
    assert ('stack-land.sh', '12', '-', BRANCH, b.worktree) in b.calls, b.calls


def test_land_exits_3_and_4_are_not_failures(base):
    for rc in (3, 4):
        sub = Path(base) / ('rc%d' % rc)
        sub.mkdir()
        b = board_for(sub, 'in_review')
        b.put_note({'action_failures': 1, 'last_action_error': 'older'})
        b.stubs['worktree.sh'] = ok(b.worktree + '\n')
        b.stubs['stack-land.sh'] = fail_with('waiting or attention\n', rc=rc)
        assert begin(b, 'land', state='in_review').kind == 'done'
        note = b.note()
        assert note['action_failures'] == 1 and note['last_action_error'] == 'older', (rc, note)
        assert b.card()['state'] == 'in_review' and 'board-move.sh' not in b.scripts_called()


def test_land_exit_1_counts_one_failure(base):
    b = board_for(base, 'in_review')
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['stack-land.sh'] = fail_with('git push origin fleet/12 was rejected\n', rc=1)
    assert begin(b, 'land', state='in_review').kind == 'done'
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'].startswith('git push'), note
    assert b.card()['state'] == 'in_review' and 'board-move.sh' not in b.scripts_called()


LAST = {'round': 1, 'sha': 'abc', 'critical': 1, 'important': 1,
        'findings': [{'severity': 'Critical', 'text': 'crashes'}, {'severity': 'Minor', 'text': 'nit'},
                     {'severity': 'Important', 'text': 'leaks'}]}


def test_block_lists_surviving_findings(base):
    b = board_for(base, 'in_review')
    b.put_note({'last_review': LAST})
    assert begin(b, 'block', state='in_review', reason='2 findings survive round 3 of 3').kind == 'done'
    assert b.card()['state'] == 'blocked'
    note = b.note()
    assert note['blocked_from'] == 'in_review' and note['state'] == 'blocked', note
    assert note['blocked_findings'] == [{'severity': 'Critical', 'text': 'crashes'},
                                        {'severity': 'Important', 'text': 'leaks'}], note
    (comment,) = b.comments()
    assert '[Critical] crashes' in comment and '[Important] leaks' in comment and 'nit' not in comment, comment
    assert b.scripts_called() == ['board-move.sh', 'board-comment.sh'], b.calls


def test_block_without_findings_uses_the_plan_reason(base):
    b = board_for(base, 'in_progress')
    begin(b, 'block', state='in_progress', reason='implementor produced no PR after 3 attempts')
    note = b.note()
    assert note['blocked_from'] == 'in_progress'
    assert note['blocked_findings'] == [{'severity': 'Important', 'text': 'implementor produced no PR after 3 attempts'}]
    assert 'implementor produced no PR after 3 attempts' in b.comments()[0]


def test_block_for_action_failures_clears_blocking_pr_first(base):
    b = board_for(base, 'review_security')
    b.put_note({'action_failures': 3, 'last_action_error': 'worktree is busy', 'blocking_pr': 9, 'last_review': LAST})
    reason = 'no progress after 3 attempts: worktree is busy'
    assert begin(b, 'block', state='review_security', reason=reason).kind == 'done'
    merges = [c for c in b.calls if c[0] in ('note.sh', 'board-move.sh', 'board-comment.sh')
              and (c[0] != 'note.sh' or c[1] == 'merge')]
    assert [c[0] for c in merges] == ['note.sh', 'board-move.sh', 'note.sh', 'board-comment.sh'], b.calls
    note = b.note()
    assert note['blocking_pr'] is None and note['blocked_from'] == 'review_security', note
    assert note['blocked_findings'] == [{'severity': 'Important', 'text': reason}], note
    assert note['action_failures'] == 0 and note['last_action_error'] is None and note['state'] == 'blocked'
    comment = b.comments()[0]
    assert 'worktree is busy' in comment and '3' in comment and 'move the card back' in comment, comment


def test_block_for_action_failures_stops_when_the_first_merge_fails(base):
    b = board_for(base, 'in_progress')
    b.put_note({'action_failures': 3})
    real = b.run

    def run(root, name, *args, **kw):
        if name == 'note.sh' and args[0] == 'merge' and 'blocking_pr' in Path(args[2]).read_text():
            b.calls.append((name,) + tuple(str(a) for a in args))
            return fail_with('refusing to merge into the invalid manager note\n')
        return real(root, name, *args, **kw)
    b.driver.run = run
    begin(b, 'block', state='in_progress', reason='no progress after 3 attempts: x')
    assert b.card()['state'] == 'in_progress' and 'board-move.sh' not in b.scripts_called()
    assert b.note()['action_failures'] == 4


def test_to_human_qa_moves_before_the_handoff_and_passes_the_summary(base):
    cfg = {'board': {'repo': 'acme/toy'}, 'commands': {'qa_build': 'echo building; exit 3'}}
    b = board_for(base, 'in_review', config=cfg)
    seen = {}

    def handoff(*args):
        assert b.card()['state'] == 'human_qa', 'the move must come first'
        seen['args'] = tuple(str(a) for a in args)
        seen['summary'] = Path(str(args[1])).read_text()
        return ok()
    b.stubs['human-qa-handoff.sh'] = handoff
    Path(b.worktree).mkdir(parents=True)
    assert begin(b, 'to_human_qa', state='in_review').kind == 'done'
    assert seen['args'][0] == '--qa-summary' and seen['args'][2:] == ('12', '34'), seen
    assert 'exit 3' in seen['summary'] and 'building' in seen['summary'] and '```' in seen['summary'], seen
    note = b.note()
    assert note['state'] == 'human_qa' and note['action_failures'] == 0, note


def test_to_human_qa_without_qa_build_and_failed_handoff_still_progresses(base):
    b = board_for(base, 'in_review')
    b.stubs['human-qa-handoff.sh'] = fail_with('cannot post\n')
    assert begin(b, 'to_human_qa', state='in_review').kind == 'done'
    assert b.calls[0] == ('board-move.sh', '12', 'human_qa')
    assert [c for c in b.calls if c[0] == 'human-qa-handoff.sh'][0][-2:] == ('12', '34'), b.calls
    assert b.card()['state'] == 'human_qa' and b.note()['action_failures'] == 0
    assert [e for e in b.state.events if e['type'] == 'warning']


def test_to_human_qa_failed_move_counts_and_posts_nothing(base):
    b = board_for(base, 'in_review')
    b.stubs['board-move.sh'] = fail_with('cannot move\n')
    begin(b, 'to_human_qa', state='in_review')
    assert 'human-qa-handoff.sh' not in b.scripts_called()
    assert b.note()['last_action_error'] == 'cannot move'


def test_mark_ready_runs_gh_and_counts_failures(base):
    b = board_for(base, 'in_review')
    assert begin(b, 'mark_ready', state='in_review').kind == 'done'
    assert b.gh_calls == [('pr', 'ready', '34', '--repo', 'acme/toy')], b.gh_calls
    b.gh_result = fail_with('GraphQL: not allowed\nmore\n')
    begin(b, 'mark_ready', state='in_review')
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'] == 'GraphQL: not allowed'


GOOD = {'commit': 'abc1234', 'ok': True, 'results': []}


def test_verify_main_records_main_check(base):
    b = board_for(base, 'in_review')
    b.stubs['verify-main.sh'] = ok(json.dumps(GOOD))
    assert begin(b, 'verify_main', state='in_review').kind == 'done'
    assert b.calls[0] == ('verify-main.sh', '12', '34')
    assert b.note()['main_check'] == GOOD and b.note()['action_failures'] == 0
    assert b.state.mode == 'running'


def test_verify_main_failure_pauses_the_board(base):
    red = {'commit': 'bad1', 'ok': False, 'results': [], 'p0_card': 77}
    cases = [
        (ok(json.dumps(red)), 'bad1'),
        (fail_with('could not verify\n'), 'could not verify'),
        (ok('not json'), 'malformed'),
        (ok(json.dumps({'commit': '', 'ok': True, 'results': []})), 'malformed'),
        (ok(json.dumps({'commit': 'a', 'ok': 'yes', 'results': []})), 'malformed'),
        (ok(json.dumps({'commit': 'a', 'ok': True, 'results': {}})), 'malformed'),
    ]
    for i, (result, fragment) in enumerate(cases):
        sub = Path(base) / str(i)
        sub.mkdir()
        b = board_for(sub, 'in_review')
        b.stubs['verify-main.sh'] = result
        assert begin(b, 'verify_main', state='in_review').kind == 'done'
        assert b.state.mode == 'paused', i
        assert b.state.pause_reason.startswith('main verification failed for #12: '), b.state.pause_reason
        assert fragment in b.state.pause_reason, (i, b.state.pause_reason)
        assert b.card()['state'] == 'in_review'
        assert b.note()['action_failures'] == 1, i
        if i == 0:
            assert b.note()['main_check'] == red and '#77' in b.state.pause_reason, b.state.pause_reason


def test_finish_without_after_merge_marks_done(base):
    b = board_for(base, 'in_review', body='plain body')
    assert begin(b, 'finish', state='in_review').kind == 'done'
    assert b.scripts_called() == ['board-read.sh', 'board-move.sh', 'cleanup-done.sh'], b.calls
    assert b.card()['state'] == 'done'
    note = b.note()
    assert note['state'] == 'done' and note['action_failures'] == 0


def test_finish_runs_after_merge_and_records_results(base):
    b = board_for(base, 'in_review', body='intro\n\n## After merge\n\n- `make deploy`\n')
    captured = {}

    def after(*args):
        captured['args'] = args[0]
        captured['body'] = Path(str(args[1])).read_text()
        return ok(json.dumps({'outcome': 'done', 'results': [{'command': 'make deploy', 'status': 'ok', 'exit': 0}],
                              'note': ['make deploy: exit 0'], 'comment': ''}))
    b.stubs['after-merge.sh'] = after
    begin(b, 'finish', state='in_review')
    assert captured['args'] == 'run' and captured['body'].startswith('intro')
    assert b.card()['state'] == 'done'
    assert b.note()['after_merge_results'] == [{'command': 'make deploy', 'exit': 0}]


def test_finish_blocked_after_merge_posts_the_comment(base):
    b = board_for(base, 'in_review', body='## After merge\n\n- `rm -rf x`\n')
    b.stubs['after-merge.sh'] = ok(json.dumps({'outcome': 'blocked', 'results': [
        {'command': 'rm -rf x', 'status': 'refused', 'exit': 126}], 'note': ['x'],
        'comment': 'after-merge: rm is not on the allowlist'}))
    begin(b, 'finish', state='in_review')
    assert b.card()['state'] == 'blocked' and b.note()['blocked_from'] == 'in_review'
    assert b.comments() == ['after-merge: rm is not on the allowlist']


def test_finish_of_a_merging_card_blocks_from_merging(base):
    b = board_for(base, 'merging', body='## After merge\n\n- `rm -rf x`\n')
    b.stubs['after-merge.sh'] = ok(json.dumps({'outcome': 'blocked', 'results': [
        {'command': 'rm -rf x', 'status': 'refused', 'exit': 126}], 'note': ['x'],
        'comment': 'after-merge: rm is not on the allowlist'}))
    begin(b, 'finish', state='merging')
    assert b.card()['state'] == 'blocked' and b.note()['blocked_from'] == 'merging', b.note()


def test_finish_after_the_merger_ran_does_not_rerun_after_merge(base):
    b = board_for(base, 'merging', body='## After merge\n\n- `make deploy`\n')
    b.put_note({'merger': {'mode': 'after_merge', 'status': 'done', 'head': 'abc1234'}})
    b.stubs['after-merge.sh'] = lambda *a: (_ for _ in ()).throw(AssertionError('after-merge.sh ran twice'))
    begin(b, 'finish', state='merging')
    assert b.card()['state'] == 'done', b.calls
    assert 'after-merge.sh' not in b.scripts_called()


def test_unblock_resets_the_blocking_fields(base):
    b = board_for(base, 'blocked', body='## Scope\n- src/a.sh\n')
    b.put_note({'blocking_pr': 9, 'blocked_from': 'in_review',
                'blocked_findings': [{'severity': 'Important', 'text': 'x'}],
                'action_failures': 1, 'last_action_error': 'e'})
    assert begin(b, 'unblock', state='blocked').kind == 'done'
    assert b.card()['state'] == 'ready', b.card()
    note = b.note()
    assert note['blocking_pr'] is None and note['blocked_from'] is None and note['blocked_findings'] is None, note
    assert note['action_failures'] == 0 and note['last_action_error'] is None and note['state'] == 'ready'


def test_unblock_returns_a_card_without_scope_to_ready(base):
    # move.sh checks Scope only on the way in from Backlog: an unblock is not refused for a card with
    # no Scope paths (the planner holds it in Ready), so it never stays Blocked on that account
    b = board_for(base, 'blocked')
    b.put_note({'blocking_pr': 9, 'blocked_from': 'in_review', 'action_failures': 1, 'last_action_error': 'e'})
    assert begin(b, 'unblock', state='blocked').kind == 'done'
    assert b.card()['state'] == 'ready', b.card()
    note = b.note()
    assert note['action_failures'] == 0 and note['last_action_error'] is None and note['blocked_from'] is None, note


IMPLEMENTOR_BLOCKED = """## Status
blocked

## Findings
- [Important] The card needs a script that does not exist yet.

## For the card
Declare the dependency, then move the card back to Ready.

## PR
No PR: blocked before any test was written.

VERIFIED: `ls start.sh | wc -l` -> 0 files found
"""


def test_unblock_of_a_card_with_no_pr_counts_the_returns(base):
    b = board_for(base, 'blocked')
    b.put_note({'blocked_from': 'in_progress', 'state': 'blocked', 'branch': BRANCH})
    assert begin(b, 'unblock', state='blocked', pr=None).kind == 'done'
    assert b.card()['state'] == 'ready', b.card()
    assert b.note()['no_pr_returns'] == 1, b.note()
    # a later implementor block keeps the count
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.plans({'report': IMPLEMENTOR_BLOCKED})
    outcome = run_role(b, begin(b, 'start', pr=None))
    assert outcome.progressed is True, b.state.events
    note = b.note()
    assert b.card()['state'] == 'blocked' and note['blocked_from'] == 'in_progress', note
    assert note['no_pr_returns'] == 1 and not note.get('no_progress_block') and note['pr'] is None, note
    assert begin(b, 'unblock', state='blocked', pr=None).kind == 'done'
    note = b.note()
    assert note['no_pr_returns'] == 2 and note['action_failures'] == 0, note
    r = scripts.run(b.root, 'note.sh', 'reset-failures', 12, env=b.env)
    assert r.rc == 0, r
    assert b.note()['no_pr_returns'] == 0, b.note()


def test_unblock_of_a_card_with_a_pr_does_not_count_a_return(base):
    b = board_for(base, 'blocked')
    b.put_note({'blocking_pr': 9, 'blocked_from': 'in_review', 'pr': 34})
    assert begin(b, 'unblock', state='blocked').kind == 'done'
    assert not b.note().get('no_pr_returns'), b.note()


def test_a_no_progress_block_is_marked_and_an_implementor_block_clears_the_mark(base):
    for number, reason in enumerate(('no progress after 3 attempts: worktree is busy',
                                     'implementor produced no PR after 3 attempts')):
        sub = Path(base) / str(number)
        sub.mkdir()
        b = board_for(sub, 'in_progress')
        assert begin(b, 'block', state='in_progress', pr=None, reason=reason).kind == 'done'
        assert b.note()['no_progress_block'] is True, b.note()
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.plans({'report': IMPLEMENTOR_BLOCKED})
    run_role(b, begin(b, 'continue_implementor', state='in_progress', pr=None))
    note = b.note()
    assert note['blocked_from'] == 'in_progress' and not note.get('no_progress_block'), note
    # reset-failures clears the mark too
    b.put_note({'no_progress_block': True})
    r = scripts.run(b.root, 'note.sh', 'reset-failures', 12, env=b.env)
    assert r.rc == 0, r
    assert not b.note().get('no_progress_block'), b.note()


PENDING = {'out_of_scope': [{'title': 'Docs', 'detail': 'd'}, {'title': 'Cache', 'detail': 'c'}],
           'bugs': [{'title': 'Crash', 'repro': 'r', 'expected': 'e', 'observed': 'o'}], 'pr': None}


def test_file_pending_success_clears_pending(base):
    b = board_for(base, 'in_review')
    b.put_note({'pending_followups': PENDING, 'pr': 35})
    filed = {}

    def files(*args):
        filed['args'] = tuple(str(a) for a in args[:2])
        filed['json'] = json.loads(Path(str(args[2])).read_text())
        return ok(json.dumps({'out_of_scope_created': [{'title': 'Docs', 'number': 5, 'existing': False},
                                                       {'title': 'Cache', 'number': 6, 'existing': False}],
                              'bugs_filed': [{'title': 'Crash', 'number': 7, 'existing': False}]}))
    b.stubs['file-followups.sh'] = files
    assert begin(b, 'file_pending', state='in_review').kind == 'done'
    assert filed['args'] == ('12', '35'), filed
    assert filed['json']['bugs'][0]['title'] == 'Crash'
    note = b.note()
    assert note['pending_followups'] is None and [x['number'] for x in note['out_of_scope_created']] == [5, 6]
    assert [x['number'] for x in note['bugs_filed']] == [7] and note['action_failures'] == 0, note


def test_file_pending_partial_keeps_the_rest_and_counts(base):
    b = board_for(base, 'in_review')
    b.put_note({'pending_followups': PENDING, 'pr': 35})
    b.stubs['file-followups.sh'] = scripts.ScriptResult(1, json.dumps(
        {'out_of_scope_created': [{'title': 'docs', 'number': 5, 'existing': False}], 'bugs_filed': []}),
        'one failed\n', False)
    begin(b, 'file_pending', state='in_review')
    note = b.note()
    assert [x['title'] for x in note['pending_followups']['out_of_scope']] == ['Cache'], note
    assert note['pending_followups']['bugs'][0]['title'] == 'Crash' and note['pending_followups']['pr'] == 35
    assert note['out_of_scope_created'][0]['number'] == 5
    assert note['action_failures'] == 1 and note['last_action_error'] == 'one failed'


def test_file_pending_total_failure_counts_only(base):
    b = board_for(base, 'in_review')
    b.put_note({'pending_followups': PENDING, 'pr': 35})
    b.stubs['file-followups.sh'] = fail_with('nothing filed\n')
    begin(b, 'file_pending', state='in_review')
    note = b.note()
    assert note['pending_followups']['out_of_scope'] == PENDING['out_of_scope'] and note['action_failures'] == 1


def test_file_pending_without_any_pr_runs_nothing(base):
    b = board_for(base, 'in_review')
    b.put_note({'pending_followups': PENDING})
    assert begin(b, 'file_pending', state='in_review', pr=None).kind == 'done'
    assert 'file-followups.sh' not in b.scripts_called()
    assert b.note()['action_failures'] == 0


def test_skip_no_acceptance_comments_only_when_needed(base):
    b = board_for(base, 'ready', acceptance=())
    assert begin(b, 'skip_no_acceptance', comment_needed=False).kind == 'done'
    assert b.comments() == []
    begin(b, 'skip_no_acceptance', comment_needed=True)
    (comment,) = b.comments()
    assert comment.startswith('<!-- fleet-board:skip-no-acceptance -->') and 'acceptance' in comment, comment


def test_skip_card_lint_uses_the_marker_and_lists_the_lines(base):
    b = board_for(base, 'ready')
    marker = '<!-- fleet-board:card-lint:abc123 -->'
    lint = ['acceptance-vague: item 1 has no verb', 'title-long: 90 characters']
    begin(b, 'skip_card_lint', comment_needed=True, lint=lint, lint_marker=marker)
    (comment,) = b.comments()
    assert comment.startswith(marker + '\n') and all(line in comment for line in lint), comment
    assert 'Ready' in comment
    begin(b, 'skip_card_lint', comment_needed=False, lint=lint, lint_marker=marker)
    assert len(b.comments()) == 1


def test_wait_comments_once_per_dependency_list(base):
    b = board_for(base, 'ready')
    deps = ['acme/toy#3', 'acme/toy#4']
    assert begin(b, 'wait', waiting_on=deps).kind == 'done'
    assert b.comments() == ['Waiting for acme/toy#3, acme/toy#4']
    assert b.note()['deps_commented'] == deps and b.note()['action_failures'] == 0
    begin(b, 'wait', waiting_on=deps)
    assert len(b.comments()) == 1
    begin(b, 'wait', waiting_on=['acme/toy#4'])
    assert b.comments()[-1] == 'Waiting for acme/toy#4' and len(b.comments()) == 2
    sub = Path(base) / 'other'
    sub.mkdir()
    c = board_for(sub, 'in_review')
    begin(c, 'wait', state='in_review', waiting_on=None)
    assert c.comments() == [] and c.scripts_called() == []


def test_skip_does_nothing(base):
    b = board_for(base)
    assert begin(b, 'skip').kind == 'done' and b.calls == [] and b.gh_calls == []


def test_invalid_values_never_reach_a_script(base):
    bad = [('branch', {'branch': 'main'}), ('branch', {'branch': 'fleet/12-x; rm -rf'}),
           ('branch', {'branch': '-fleet/1-x'}), ('worktree', {'worktree': 'relative/path'}),
           ('worktree', {'worktree': '-/abs'}), ('pr', {'pr': 0}), ('pr', {'pr': '34'}), ('pr', {'pr': True})]
    for i, (field, kw) in enumerate(bad):
        sub = Path(base) / ('c%d' % i)
        sub.mkdir()
        b = board_for(sub, 'in_progress')
        b.stubs['worktree.sh'] = ok()
        b.stubs['review-stages.sh'] = ok('[]')
        row = candidate('update_branch', state='in_progress', worktree=b.worktree)
        row.update(kw)
        assert b.driver.begin(row).kind == 'done'
        note = b.note()
        assert note['last_action_error'].startswith('invalid %s: ' % field), (kw, note)
        assert note['action_failures'] == 1
        assert b.scripts_called() == [], (kw, b.calls)
    sub = Path(base) / 'state'
    sub.mkdir()
    b = board_for(sub, 'in_review')
    begin(b, 'block', state='bogus', reason='r')
    assert b.note()['last_action_error'] == 'invalid state: bogus'
    assert 'board-move.sh' not in b.scripts_called()
    sub = Path(base) / 'pr'
    sub.mkdir()
    b = board_for(sub, 'in_review')
    begin(b, 'mark_ready', state='in_review', pr=-4)
    assert b.gh_calls == [] and b.note()['last_action_error'] == 'invalid pr: -4'
    sub = Path(base) / 'number'
    sub.mkdir()
    b = board_for(sub, 'in_review')
    row = candidate('mark_ready', number=0, worktree=b.worktree)
    assert b.driver.begin(row).kind == 'done' and b.gh_calls == [] and b.calls == []


def test_begin_refuses_merge_and_unknown_actions(base):
    b = board_for(base)
    for action, message in (('merge', 'merge is handled by the merge lane'), ('rm_rf', None), (None, None)):
        try:
            begin(b, action)
        except ValueError as exc:
            if message:
                assert str(exc) == message, exc
            continue
        raise AssertionError('begin accepted ' + repr(action))
    assert b.calls == [] and 12 not in b.state.active
    assert 'skip' in driver.SCRIPT_ACTIONS and 'merge' not in driver.SCRIPT_ACTIONS
    assert driver.SCRIPT_ACTIONS.isdisjoint(driver.ROLE_ACTIONS)
    assert {'start', 'start_review', 'fix', 'review', 'after_merge', 'merge_refusal'} <= set(driver.ROLE_ACTIONS)


def test_a_busy_card_is_refused(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = ok()
    begin(b, 'start')
    try:
        begin(b, 'skip')
    except ValueError:
        return
    raise AssertionError('a card with an active action must be refused')


# --- role dispatch and reconciliation (task 2.7) -------------------------------------------------------

def started_implementor(b, report='implementor-ok', **kw):
    b.plans({'report': report}, *kw.get('more', ()))
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    assert started.kind == 'session' and started.action.session is not None
    return started


def test_implementor_done_records_pr(base):
    b = board_for(base)
    started = started_implementor(b)
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, True, False, None), outcome
    assert 12 not in b.state.active
    note = b.note()
    assert note['pr'] == 12 and note['last_verified'] == "VERIFIED: `node --test test/calc.test.js` -> 3 passing tests"
    assert note['action_failures'] == 0 and note['last_action_error'] is None, note
    call = b.fake_calls()[0]
    assert call['cwd'] == str(b.root) and '--model' in call['argv'] and 'sonnet' in call['argv'], call
    prompt = b.prompt()
    for want in ('Add subtract', 'does it', b.worktree, BRANCH, '12'):
        assert want in prompt, (want, prompt)
    assert any('## Status' in c for c in b.comments()), 'the fake role posted its report'


def test_continue_implementor_counts_the_attempt_first(base):
    b = board_for(base, 'in_progress')
    b.put_note({'implementor_attempts': 1, 'branch': BRANCH, 'worktree': b.worktree, 'round': 0})
    b.plans({'report': 'implementor-ok'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'continue_implementor', state='in_progress')
    assert started.kind == 'session' and started.action.role == 'implementor'
    assert b.note()['implementor_attempts'] == 2
    assert b.scripts_called() == ['worktree.sh', 'board-read.sh'], b.calls
    assert [c[:2] for c in b.calls if c[0] == 'note.sh'][:2] == [('note.sh', 'get'), ('note.sh', 'merge')], b.calls
    assert [i for i, c in enumerate(b.calls) if c[:2] == ('note.sh', 'merge')][0] < b.calls.index(
        [c for c in b.calls if c[0] == 'worktree.sh'][0]), 'the attempt is counted before worktree.sh create'
    assert '"implementor_attempts": 2' in b.prompt(), b.prompt()
    assert run_role(b, started).progressed is True


def test_review_of_a_stacked_card_passes_stack_base_to_worktree_review(base):
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree,
                'stack': {'parent': 7, 'base': 'fleet/7-parent-card', 'start': START_SHA, 'attention': None}})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    started = begin(b, 'review', state='in_review', round=1)
    assert started.kind == 'session' and started.action.role == 'reviewer'
    assert ('worktree.sh', 'review', '12', '34', 'fleet/7-parent-card') in b.calls, b.calls
    assert ('worktree.sh', 'review', '12', '34') not in b.calls, b.calls


def test_review_of_an_unstacked_card_passes_no_base_to_worktree_review(base):
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    assert begin(b, 'review', state='in_review', round=1).kind == 'session'
    assert ('worktree.sh', 'review', '12', '34') in b.calls, b.calls


def test_reviewer_findings_record_last_review(base):
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    started = begin(b, 'review', state='in_review', round=1)
    assert started.kind == 'session' and started.action.role == 'reviewer'
    assert ('worktree.sh', 'review', '12', '34') in b.calls
    assert b.gh_calls[0][:3] == ('pr', 'diff', '34') and '--repo' in b.gh_calls[0], b.gh_calls
    prompt = b.prompt()
    assert '+line' in prompt and 'bace000' in prompt and b.worktree in prompt, prompt
    outcome = run_role(b, started)
    assert outcome.progressed is True and outcome.redispatch is False, outcome
    review = b.note()['last_review']
    assert review == {'round': 1, 'sha': 'abc1234', 'critical': 0, 'important': 1, 'stage': None, 'agent': None,
                      'model': None, 'provider': None,
                      'findings': [{'severity': 'Important', 'text': 'subtract(2, 5) returns -3 is unmapped'}]}, review
    assert b.note()['last_verified'].startswith('VERIFIED:')


def test_reviewer_report_with_findings_on_a_card_moved_out_of_blocked_sets_state_in_review(base):
    # A person moved the card from Blocked to In review: the note still says blocked. The one review that
    # follows must leave state in_review, or the planner plans another review every cycle.
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'state': 'blocked', 'blocked_from': 'in_review', 'branch': BRANCH,
                'worktree': b.worktree})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    started = begin(b, 'review', state='in_review', round=1)
    assert started.kind == 'session' and started.action.role == 'reviewer'
    outcome = run_role(b, started)
    assert outcome.progressed is True, outcome
    assert b.note()['last_review']['important'] == 1
    assert b.note()['state'] == 'in_review', b.note()


def test_reviewer_round_one_uses_the_base_even_after_an_earlier_review(base):
    # Retargeted from the manager agent's review row (test-weakened-test-scope.sh, test-weakened-test-examples.sh):
    # in round 1 prev_sha is the base from worktree.sh review, never note.last_review.sha.
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree,
                'last_review': dict(LAST_REVIEW, sha='feed123')})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-ok'})
    begin(b, 'review', state='in_review', round=1)
    prompt = b.prompt()
    assert 'bace000' in prompt and 'feed123' not in prompt, prompt


def _accepted_note(b, login, rnd=1):
    return {'round': rnd, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree,
            'last_review': dict(LAST_REVIEW, sha='acce123', round=0, critical=0, important=0, findings=[]),
            'accepted': {'login': login, 'at': '2026-11-14T00:00:00Z', 'sha': 'acce123'}}


def test_reviewer_round_one_uses_the_sha_a_person_accepted(base):
    # accept.sh moved the baseline to the accepted head; in round 1 the reviewer must compare against it,
    # not the merge-base, or the accepted test edits are raised again.
    b = board_for(base, 'in_review')
    b.put_note(_accepted_note(b, driver.local_login()))
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-ok'})
    begin(b, 'review', state='in_review', round=1)
    prompt = b.prompt()
    assert 'acce123' in prompt and 'bace000' not in prompt, prompt


def test_reviewer_round_one_checks_the_accepted_sha_is_an_ancestor(base):
    b = board_for(base, 'in_review')
    b.put_note(_accepted_note(b, driver.local_login()))
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-ok'})
    b.git_result = lambda *a: fail_with('not an ancestor') if a[:2] == ('merge-base', '--is-ancestor') else ok('')
    begin(b, 'review', state='in_review', round=1)
    prompt = b.prompt()
    assert 'bace000' in prompt and 'acce123' not in prompt, 'a non-ancestor accept falls back to the merge-base'
    assert any(c[1:] == ('merge-base', '--is-ancestor', 'acce123', 'HEAD') for c in b.git_calls), b.git_calls


def test_a_start_keeps_an_accept(base):
    # accept.sh sends a card blocked from Ready back to Ready; its start must not undo the accept.
    # A new PR or rewritten branch is handled by the ancestor check, not by clearing it here.
    b = board_for(base)
    entry = {'login': driver.local_login(), 'at': '2026-11-14T00:00:00Z', 'sha': 'acce123'}
    b.put_note({'accepted': entry})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    begin(b, 'start')
    assert b.note().get('accepted') == entry, b.note()


def test_reviewer_round_one_ignores_an_accept_by_another_login(base):
    b = board_for(base, 'in_review')
    b.put_note(_accepted_note(b, driver.local_login() + '-someone-else'))
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-ok'})
    begin(b, 'review', state='in_review', round=1)
    prompt = b.prompt()
    assert 'bace000' in prompt and 'acce123' not in prompt, prompt


def test_reviewer_round_two_gets_prev_sha_and_findings_and_a_long_diff_goes_to_a_file(base):
    b = board_for(base, 'in_review')
    b.put_note({'round': 2, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree,
                'last_review': dict(LAST_REVIEW, sha='feed123')})
    worktree_ok(b)
    b.gh_result = ok('\n'.join('+row %d' % i for i in range(1600)) + '\n')
    b.plans({'report': 'reviewer-ok'})
    started = begin(b, 'review', state='in_review', round=2)
    prompt = b.prompt()
    assert 'feed123' in prompt and 'bace000' not in prompt, prompt
    assert '- [Important] no test' in prompt, prompt
    assert '+row 1599' not in prompt and '+row 0' not in prompt, 'a long diff is passed as a path'
    path = [w for w in prompt.split() if w.endswith('.diff')]
    assert path, prompt
    assert run_role(b, started).progressed is True
    assert b.note()['last_review']['round'] == 2 and b.note()['last_review']['important'] == 0


def test_role_prompt_sections_and_diff_file(base):
    text = driver.role_prompt('reviewer', {'number': 12, 'body': 'B', 'diff': 'a\nb', 'round': 1, 'config': {'a': 1}})
    assert '## Card number\n12' in text and '## PR diff\na\nb' in text and '"a": 1' in text, text
    long_diff = '\n'.join('x%d' % i for i in range(1501))
    text = driver.role_prompt('reviewer', {'number': 1, 'diff': long_diff}, tmp=base)
    assert 'x1500' not in text and base in text, text
    try:
        driver.role_prompt('manager', {})
    except ValueError:
        return
    raise AssertionError('an unknown role must be refused')


def test_rejected_report_redispatches_once_with_the_rule_text(base):
    b = board_for(base)
    started = started_implementor(b, 'no-verified', more=[{'report': 'implementor-ok'}])
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, False, True, None), outcome
    assert b.state.active[12] is started.action and started.action.session is not None
    assert b.note()['pr'] is None and b.note()['action_failures'] == 0
    run_role(b, started)
    prompt = b.prompt(2)
    assert prompt.startswith(b.prompt(1)), 'same inputs'
    assert 'Your previous report was rejected by the manager: parse-report: expected exactly one VERIFIED: line, ' \
           'found 0' in prompt, prompt
    assert 'There is exactly one `VERIFIED:` line.' in prompt, prompt
    assert 'The rule: every report contains ## Status, ## Findings, ## For the card, and exactly one line of ' \
           'the form VERIFIED:' in prompt, prompt
    assert [c['argv'][c['argv'].index('--agent') + 1] for c in b.fake_calls()] == ['fleet-board:implementor'] * 2


def test_redispatch_is_declined_when_the_caller_says_so(base):
    b = board_for(base)
    started = started_implementor(b, 'no-verified')
    outcome = b.driver.finish(started.action, wait_for(started), allow_redispatch=False)
    assert outcome.redispatch is False and outcome.progressed is False and 12 not in b.state.active
    assert b.note()['action_failures'] == 1 and 'rejected' in b.note()['last_action_error']


def test_rules_match_the_reporting_skill_table_cell_for_cell(base):
    # The driver's _RULES are the re-dispatch source (the retired manager agent's rule table is gone). Each row
    # of the reporting skill's rejection table is a (message, rule) pair in _RULES, in the same order, with the
    # same text. Only the rows below differ on purpose: the driver words their rules more briefly, so for them
    # only the message is compared.
    import re
    briefer = {'role <role> requires ## <section>', 'out of scope entry needs <title> :: <detail>: <entry>'}
    # A rule the driver adds after the table: parse-report.sh emits it, the skill's table does not list it.
    driver_only = ['status not_reproducible needs no commits since the reviewed head, found <n>',
                   'checker status <s> is not allowed in mode <m>',
                   'checker report needs ## <section> for status <s>',
                   '## Card must hold exactly one card number (#<n>)',
                   '## Proposed scope and ## Proposed acceptance must both be present or both absent',
                   '## Proposed acceptance has no bullet',
                   '## Proposed scope names no repository path',
                   '## Evidence has no entry',
                   '## Evidence item must be an acceptance item number',
                   'malformed ## Evidence line (want - <number> :: `<command>` :: <output>): <line>',
                   'malformed ## Evidence line (want - `<command>` :: <output>): <line>']
    lines = (PLUGIN / 'skills' / 'reporting' / 'SKILL.md').read_text().splitlines()
    start = [i for i, l in enumerate(lines) if l.startswith('| Rejection message')][0]
    rows = []
    for line in lines[start + 2:]:
        if not line.startswith('|'):
            break
        cells = [c.strip().replace('\\|', '|') for c in re.split(r'(?<!\\)\|', line)[1:-1]]
        rows.append((cells[0][1:-1] if cells[0].startswith('`') and cells[0].endswith('`') else cells[0], cells[1]))
    ours = list(driver._RULES)
    assert [m for m, _ in ours[len(rows):]] == driver_only, 'driver-only rows drifted: %r' % ours[len(rows):]
    ours = ours[:len(rows)]
    assert rows and len(ours) == len(rows), 'row count drifted: skill %d, driver %d' % (len(rows), len(ours))
    assert briefer <= {m for m, _ in rows}, 'an exception row is gone from the skill: %r' % briefer
    for (message, rule), (our_message, our_rule) in zip(rows, ours):
        assert our_message == message, 'message drifted: %r != %r' % (our_message, message)
        if message in briefer:
            assert our_rule and our_rule != rule, 'exception row now matches; drop it from the list: %r' % message
        else:
            assert our_rule == rule, 'rule text drifted for %r:\n driver %r\n skill  %r' % (message, our_rule, rule)
    text = driver.rejection_text(['parse-report: expected exactly one VERIFIED: line, found 2'])
    assert '..' not in text.replace('...', ''), text
    assert 'found 2\nThere is exactly one `VERIFIED:` line.\nThe rule: every report' in text, text


def test_second_rejection_without_redispatch_budget_still_records_report_errors(base):
    b = board_for(base)
    started = started_implementor(b, 'no-verified', more=[{'report': 'no-verified'}])
    assert run_role(b, started).redispatch is True
    outcome = b.driver.finish(started.action, wait_for(started), allow_redispatch=False)
    assert outcome == driver.Outcome(12, False, False, None), outcome
    note = b.note()
    assert len(note['report_errors']) == 1 and note['report_errors'][0]['role'] == 'implementor', note
    assert note['last_action_error'] == ('implementor report rejected twice: '
                                         'parse-report: expected exactly one VERIFIED: line, found 0'), note
    assert note['action_failures'] == 1
    assert len([e for e in b.state.events if e['type'] == 'action_failed']) == 1, list(b.state.events)


def test_declined_redispatch_logs_one_failure(base):
    b = board_for(base)
    started = started_implementor(b, 'no-verified')
    b.driver.finish(started.action, wait_for(started), allow_redispatch=False)
    assert len([e for e in b.state.events if e['type'] == 'action_failed']) == 1, list(b.state.events)


def test_second_rejection_records_report_errors(base):
    b = board_for(base)
    started = started_implementor(b, 'no-verified', more=[{'report': 'no-verified'}])
    assert run_role(b, started).redispatch is True
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, False, False, None), outcome
    assert 12 not in b.state.active and len(b.fake_calls()) == 2
    note = b.note()
    assert len(note['report_errors']) == 1, note
    entry = note['report_errors'][0]
    assert entry['role'] == 'implementor' and entry['round'] == 0 and entry['at'], entry
    assert entry['errors'] == ['parse-report: expected exactly one VERIFIED: line, found 0'], entry
    assert note['action_failures'] == 1
    assert note['last_action_error'] == ('implementor report rejected twice: '
                                         'parse-report: expected exactly one VERIFIED: line, found 0'), note
    assert note['pr'] is None and note['last_verified'] is None


def seed_fix(b, **note):
    b.put_note(dict({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree,
                     'last_review': LAST_REVIEW}, **note))
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')


def test_fix_done_increments_round(base):
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.plans({'report': 'fixer-ok'})
    started = begin(b, 'fix', state='in_review', escalated=True, round=1)
    assert started.kind == 'session' and started.action.role == 'fixer'
    assert b.note()['branch'] == BRANCH and ('worktree.sh', 'create') == [c for c in b.calls
                                                                          if c[0] == 'worktree.sh'][-1][:2], b.calls
    assert b.calls[0][:2] == ('note.sh', 'merge'), 'branch and worktree are noted before worktree.sh create'
    assert '- [Important] no test' in b.prompt()
    assert run_role(b, started) == driver.Outcome(12, True, False, None)
    note = b.note()
    assert note['round'] == 2 and note['escalated'] is True and note['escalated_at_round'] == 2, note
    assert note['models']['fixer'] == 'sonnet' and note['action_failures'] == 0, note
    assert note['last_review']['sha'] == 'abc1234', 'review is preserved for the next round'
    assert note['last_verified'].startswith('VERIFIED:')


STAGE_CLEAN = {'round': 1, 'sha': 'abc1234', 'critical': 0, 'important': 0, 'stage': 'security', 'agent': None,
               'model': None, 'provider': 'codex', 'findings': []}


def test_a_fix_in_in_review_takes_the_evidence_findings_when_a_stage_reported_last(base):
    # The evidence reviewer found something, then a stage reported clean at the same head: last_review is the
    # stage's clean record, and the fixer still gets the evidence findings the planner planned the fix on
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.put_note({'last_review': STAGE_CLEAN, 'reviews': {'evidence': LAST_REVIEW, 'security': STAGE_CLEAN}})
    b.plans({'report': 'fixer-ok'})
    started = begin(b, 'fix', state='in_review', round=1)
    assert started.kind == 'session' and started.action.role == 'fixer', started
    assert '- [Important] no test' in b.prompt()


def test_a_two_reviewer_fix_briefs_the_fixer_with_the_plan_rows_findings_and_raises_the_round_once(base):
    # The plan row's findings carry both reviewers' entries, each labelled; the fixer's brief lists both,
    # and the pass raises the round by one, not by one per reviewer
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.put_note({'last_review': STAGE_CLEAN, 'reviews': {'evidence': LAST_REVIEW, 'security': STAGE_CLEAN}})
    b.plans({'report': 'fixer-ok'})
    rows = [{'severity': 'Important', 'text': 'evidence flaw', 'reviewer': 'evidence'},
            {'severity': 'Critical', 'text': 'security flaw', 'reviewer': 'security'}]
    started = begin(b, 'fix', state='in_review', round=1, findings=rows)
    assert started.kind == 'session' and started.action.role == 'fixer', started
    prompt = b.prompt()
    assert '[Important] (evidence) evidence flaw' in prompt and '[Critical] (security) security flaw' in prompt, prompt
    assert run_role(b, started) == driver.Outcome(12, True, False, None)
    note = b.note()
    assert note['round'] == 2, 'one fixer pass raises the round by exactly one: %s' % note
    assert note['last_review']['sha'] == 'abc1234' and note.get('conflicted_files') is None, note


def test_review_for_judges_each_reviewer_on_its_own_record(base):
    baseline = {'round': 0, 'sha': 'abc1234', 'critical': 0, 'important': 0, 'stage': None}
    note = {'last_review': baseline, 'reviews': {'evidence': LAST_REVIEW, 'security': STAGE_CLEAN}}
    assert driver.review_for(note, None, 'in_review') == baseline, 'an accept.sh baseline in last_review is kept'
    note = {'last_review': STAGE_CLEAN, 'reviews': {'evidence': LAST_REVIEW, 'security': STAGE_CLEAN}}
    assert driver.review_for(note, None, 'in_review') == LAST_REVIEW
    assert driver.review_for(note, 'security', 'in_review') == STAGE_CLEAN
    assert driver.review_for(note, 'ux', 'in_review') == {}
    assert driver.review_for({'last_review': STAGE_CLEAN}, None, 'in_review') == {}, 'a stage record is no evidence'
    assert driver.review_for(note, 'security', 'review_security') == STAGE_CLEAN
    assert driver.review_for(note, None, 'merging') == STAGE_CLEAN, 'outside in_review it is last_review'


def test_fix_blocked_with_blocked_by_moves_to_blocked(base):
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.plans({'report': 'fixer-blocked-by'})
    started = begin(b, 'fix', state='in_review')
    outcome = run_role(b, started)
    assert outcome.progressed is True
    note = b.note()
    assert b.card()['state'] == 'blocked' and note['state'] == 'blocked', note
    assert note['blocking_pr'] == 41 and note['blocked_from'] == 'in_review' and note['round'] == 1, note


def test_fix_blocked_without_blocked_by_lists_the_findings(base):
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.plans({'report': 'fixer-blocked-by'})
    report = (PLUGIN / 'fixtures' / 'reports' / 'fixer-blocked-by.md').read_text().replace('Blocked by: #41\n', '')
    b.plans({'report': report})
    outcome = run_role(b, begin(b, 'fix', state='in_review'))
    assert outcome.progressed is True
    note = b.note()
    assert b.card()['state'] == 'blocked' and note['blocking_pr'] is None, note
    assert [f['severity'] for f in note['blocked_findings']] == ['Important'], note
    assert any('Blocked' in c for c in b.comments())


def conflict_board(base, state_name='in_review'):
    b = board_for(base, state_name)
    b.put_note({'round': 2, 'pr': 34, 'state': state_name, 'branch': BRANCH, 'worktree': b.worktree,
                'conflicted_files': ['a.py'], 'last_review': LAST_REVIEW, 'stage': 'security',
                'reviewed_stages': ['perf'], 'action_failures': 1, 'last_action_error': 'old'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['review-stages.sh'] = ok('[]')
    b.gh_result = ok('abc1234\n')
    return b


def test_conflict_fix_resets_review(base):
    b = conflict_board(base)
    b.plans({'report': 'fixer-ok'})
    findings = [{'severity': 'Important', 'text': 'merge conflict in a.py'}]
    started = begin(b, 'fix', state='in_review', findings=findings)
    assert '- [Important] merge conflict in a.py' in b.prompt()
    assert 'no test' not in b.prompt(), 'stale review findings are not passed to a conflict fixer'
    assert run_role(b, started) == driver.Outcome(12, True, False, None)
    assert [c[:2] for c in b.calls if c[0] in ('review-stages.sh', 'board-move.sh')] == \
        [('review-stages.sh', 'route'), ('board-move.sh', '12')], b.calls
    assert b.gh_calls[-1][:3] == ('pr', 'view', '34') and 'headRefOid' in b.gh_calls[-1]
    note = b.note()
    assert note['conflicted_files'] is None and note['last_review'] is None and note['round'] == 1, note
    assert note['stage'] is None and note['reviewed_stages'] == [] and note['state'] == 'in_review', note
    assert note['blocking_pr'] is None and note['blocked_from'] is None and note['blocked_findings'] == []
    assert note['action_failures'] == 0 and note['last_action_error'] is None, note
    assert b.card()['state'] == 'in_review'


def test_conflict_fix_refuses_an_unpushed_resolution(base):
    b = conflict_board(base)
    b.gh_result = ok('9999999\n')
    b.plans({'report': 'fixer-ok'})
    outcome = run_role(b, begin(b, 'fix', state='in_review',
                                findings=[{'severity': 'Important', 'text': 'merge conflict in a.py'}]))
    assert outcome.progressed is False
    note = b.note()
    assert note['conflicted_files'] == ['a.py'] and note['round'] == 2, note
    assert note['action_failures'] == 2 and 'push' in note['last_action_error'], note
    assert 'review-stages.sh' not in [c[0] for c in b.calls]


def test_conflict_fix_blocked_keeps_the_files_and_notes_before_the_move(base):
    b = conflict_board(base)
    b.plans({'report': 'fixer-blocked-by'})
    findings = [{'severity': 'Important', 'text': 'merge conflict in a.py'}]
    assert run_role(b, begin(b, 'fix', state='in_review', findings=findings)).progressed is True
    note = b.note()
    assert note['conflicted_files'] == ['a.py'] and b.card()['state'] == 'blocked', note
    assert note['blocked_from'] == 'in_review' and note['blocked_findings'] == findings, note
    assert note['blocking_pr'] == 41 and note['state'] == 'blocked' and note['action_failures'] == 0, note
    assert any('a.py' in c for c in b.comments())


def test_not_reproducible_records_last_fix(base):
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.git_result = ok('0\n')
    b.plans({'report': 'fixer-not-reproducible'})
    outcome = run_role(b, begin(b, 'fix', state='in_review'))
    assert outcome.progressed is True
    note = b.note()
    assert note['last_fix'] == {'status': 'not_reproducible', 'round': 1}, note
    assert note['round'] == 1, 'no round increment'
    assert any('rev-list' in ' '.join(c) for c in b.git_calls), b.git_calls


def test_not_reproducible_is_rejected_when_the_fixer_committed(base):
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.git_result = ok('3\n')
    b.plans({'report': 'fixer-not-reproducible'}, {'report': 'fixer-ok'})
    outcome = run_role(b, begin(b, 'fix', state='in_review'))
    assert outcome.redispatch is True and b.note().get('last_fix') is None



def test_commits_since_review_counts_only_the_prs_own_commits(base):
    """A not_reproducible fixer on a head that update-branch.sh moved by a merge of main has committed nothing:
    the merge and main's commits behind it are not the fixer's. A fixer commit after that merge still counts."""
    repo = Path(base) / 'repo'
    repo.mkdir()

    def g(*args):
        out = subprocess.run(['git', '-C', str(repo)] + list(args), capture_output=True, text=True, check=True)
        return out.stdout.strip()

    def count():
        return subprocess.run(['git', '-C', str(repo)] + list(driver.commits_since_review_args(reviewed)),
                              capture_output=True, text=True, check=True).stdout.strip()

    g('init', '-q', '-b', 'main')
    g('config', 'user.email', 't@example.invalid')
    g('config', 'user.name', 't')
    (repo / 'f.txt').write_text('base\n')
    g('add', 'f.txt')
    g('commit', '-q', '-m', 'base')
    g('checkout', '-q', '-b', 'feat')
    (repo / 'f.txt').write_text('feature\n')
    g('commit', '-q', '-am', 'feature')
    reviewed = g('rev-parse', 'HEAD')
    g('checkout', '-q', 'main')
    for i in (1, 2):
        (repo / ('m%d.txt' % i)).write_text('main\n')
        g('add', 'm%d.txt' % i)
        g('commit', '-q', '-m', 'main %d' % i)
    g('checkout', '-q', 'feat')
    g('merge', '-q', '--no-edit', '-m', "Merge origin/main into feat", 'main')
    assert count() == '0', 'a merge of main after the review is not a fixer commit: %s' % count()
    (repo / 'g.txt').write_text('fix\n')
    g('add', 'g.txt')
    g('commit', '-q', '-m', 'fix')
    assert count() == '1', 'the fixer commit after the merge counts: %s' % count()

def _version_repo(base, repo=None):
    """A repo with a reviewed head on `feat`, then a merge of main; returns (g, repo, reviewed)."""
    repo = Path(repo) if repo else Path(base) / 'vrepo'
    repo.mkdir(parents=True)

    def g(*args):
        out = subprocess.run(['git', '-C', str(repo)] + list(args), capture_output=True, text=True, check=True)
        return out.stdout.strip()

    g('init', '-q', '-b', 'main')
    g('config', 'user.email', 't@example.invalid')
    g('config', 'user.name', 't')
    (repo / 'plugin.json').write_text('{\n  "name": "x",\n  "version": "1.0.0"\n}\n')
    (repo / 'f.txt').write_text('base\n')
    g('add', '.')
    g('commit', '-q', '-m', 'base')
    g('checkout', '-q', '-b', 'feat')
    (repo / 'f.txt').write_text('feature\n')
    g('commit', '-q', '-am', 'feature')
    reviewed = g('rev-parse', 'HEAD')
    g('checkout', '-q', 'main')
    (repo / 'm.txt').write_text('main\n')
    g('add', 'm.txt')
    g('commit', '-q', '-m', 'main 1')
    g('checkout', '-q', 'feat')
    g('merge', '-q', '--no-edit', '-m', 'Merge origin/main into feat', 'main')
    return g, repo, reviewed


def _count_since(repo, reviewed):
    return driver.commits_since_review(driver._git, str(repo), reviewed, ['plugin.json'])


def test_commits_since_review_leaves_out_a_version_only_commit(base):
    """A merge of main followed by update-branch.sh's one-parent version raise is not a fixer commit."""
    g, repo, reviewed = _version_repo(base)
    (repo / 'plugin.json').write_text('{\n  "name": "x",\n  "version": "1.0.1"\n}\n')
    g('commit', '-q', '-am', 'Raise versions above origin/main')
    assert _count_since(repo, reviewed) == '0', _count_since(repo, reviewed)


def test_fixer_action_passes_version_files_to_the_commit_count(base):
    """A fixer action with supervisor.version_files set, on a real-git worktree holding a version-only commit,
    gets --commits-since-review 0 on its parse-report call."""
    config = dict(CONFIG, supervisor={'version_files': ['plugin.json']})
    b = board_for(base, 'in_review', config=config)
    g, repo, reviewed = _version_repo(base, b.worktree)
    (repo / 'plugin.json').write_text('{\n  "name": "x",\n  "version": "1.0.1"\n}\n')
    g('commit', '-q', '-am', 'Raise versions above origin/main')
    b.driver.git = driver._git
    seed_fix(b, last_review=dict(LAST_REVIEW, sha=reviewed))
    b.plans({'report': 'fixer-ok'})
    run_role(b, begin(b, 'fix', state='in_review'))
    calls = [c for c in b.calls if c[0] == 'parse-report.sh']
    assert calls, b.calls
    assert calls[-1][calls[-1].index('--commits-since-review') + 1] == '0', calls


def test_commits_since_review_counts_a_commit_that_changes_another_line(base):
    """A one-parent commit that changes any other line after the reviewed head still counts."""
    g, repo, reviewed = _version_repo(base)
    (repo / 'plugin.json').write_text('{\n  "name": "y",\n  "version": "1.0.1"\n}\n')
    g('commit', '-q', '-am', 'rename and raise')
    assert _count_since(repo, reviewed) == '1', _count_since(repo, reviewed)
    (repo / 'g.txt').write_text('fix\n')
    g('add', 'g.txt')
    g('commit', '-q', '-m', 'fix')
    assert _count_since(repo, reviewed) == '2', _count_since(repo, reviewed)


def test_provider_failure_does_not_charge_the_card(base):
    b = board_for(base)
    b.plans({'report': '', 'post': False, 'exit': 1, 'is_error': True, 'stderr': 'rate limit exceeded (429)'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, False, False, 'claude'), outcome
    note = b.note()
    assert note['action_failures'] == 0 and note['last_action_error'] is None, note
    assert 12 not in b.state.active
    assert b.card()['state'] == 'in_progress'


def test_card_failure_counts_no_progress_with_the_reason(base):
    b = board_for(base)
    b.plans({'report': 'implementor-ok', 'post': False, 'exit': 1})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, False, False, None), outcome
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'] == 'exit 1', note
    assert note['pr'] is None


def test_permission_mode_mismatch_counts_the_card(base):
    b = board_for(base)
    b.plans({'report': 'implementor-ok', 'post': False, 'sleep': 30, 'permission_mode': 'default'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    result = wait_for(started)
    assert result.cancelled is False and result.reason == 'permission-mode-mismatch', result
    outcome = b.driver.finish(started.action, result)
    assert outcome == driver.Outcome(12, False, False, None), outcome
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'] == 'permission-mode-mismatch', note
    assert 12 not in b.state.active


def test_provider_failure_gives_back_the_implementor_attempt_on_start(base):
    b = board_for(base)
    b.plans({'report': '', 'post': False, 'exit': 1, 'is_error': True, 'stderr': 'rate limit exceeded (429)'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    assert b.note()['implementor_attempts'] == 1
    outcome = run_role(b, started)
    assert outcome.provider_failure == 'claude', outcome
    assert b.note()['implementor_attempts'] == 0, b.note()


def test_provider_failure_gives_back_the_implementor_attempt_on_continue(base):
    b = board_for(base, 'in_progress')
    b.put_note({'implementor_attempts': 2, 'branch': BRANCH, 'worktree': b.worktree, 'round': 0})
    b.plans({'report': '', 'post': False, 'exit': 1, 'is_error': True, 'stderr': 'rate limit exceeded (429)'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'continue_implementor', state='in_progress')
    assert b.note()['implementor_attempts'] == 3
    outcome = run_role(b, started)
    assert outcome.provider_failure == 'claude', outcome
    assert b.note()['implementor_attempts'] == 2, b.note()


def test_a_card_failure_keeps_the_implementor_attempt(base):
    b = board_for(base)
    b.plans({'report': 'implementor-ok', 'post': False, 'exit': 1})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    run_role(b, begin(b, 'start'))
    assert b.note()['implementor_attempts'] == 1 and b.note()['action_failures'] == 1, b.note()


def test_a_launch_that_raises_gives_back_the_implementor_attempt(base):
    import types
    b = board_for(base)
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')

    def boom(*a, **kw):
        raise RuntimeError('no session')
    b.driver.roles = types.SimpleNamespace(command=driver._roles.command, launch=boom, DEFAULT_KILL_GRACE=5.0)
    try:
        begin(b, 'start')
        raise AssertionError('begin should have raised')
    except RuntimeError:
        pass
    assert b.note()['implementor_attempts'] == 0, b.note()
    assert 12 not in b.state.active


def test_a_failing_tempdir_ends_the_action(base):
    b = board_for(base)
    original = driver.tempfile.mkdtemp

    def boom(*a, **kw):
        raise OSError('no space')
    driver.tempfile.mkdtemp = boom
    try:
        begin(b, 'start')
    except OSError:
        pass
    finally:
        driver.tempfile.mkdtemp = original
    assert 12 not in b.state.active, 'the action must end when the temp dir cannot be made'


def test_a_cancelled_session_counts_nothing(base):
    b = board_for(base)
    b.plans({'report': 'implementor-ok', 'sleep': 30})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    started.action.session.cancel(0.2)
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, False, False, None), outcome
    assert b.note()['action_failures'] == 0 and 12 not in b.state.active


def test_followups_are_filed(base):
    b = board_for(base)
    seen = {}

    def file_followups(*args):
        seen['args'] = tuple(str(a) for a in args)
        seen['file'] = json.loads(Path(str(args[2])).read_text())
        return ok(json.dumps({'out_of_scope_created': [{'title': 'Add multiply', 'number': 101, 'existing': False}],
                              'bugs_filed': [{'title': 'add drops a third argument', 'number': 102,
                                              'existing': False}]}))
    b.stubs['file-followups.sh'] = file_followups
    b.put_note({'pr': 34})
    started = started_implementor(b, 'with-oos-and-bugs')
    assert run_role(b, started).progressed is True
    assert seen['args'][:2] == ('12', '34'), seen
    assert [i['title'] for i in seen['file']['out_of_scope']] == ['Add multiply'], seen
    assert [i['title'] for i in seen['file']['bugs']] == ['add drops a third argument'], seen
    note = b.note()
    assert [e['number'] for e in note['out_of_scope_created']] == [101], note
    assert [e['number'] for e in note['bugs_filed']] == [102] and note['pending_followups'] is None, note


def test_followups_partly_filed_stay_pending_and_progress_stands(base):
    b = board_for(base)
    b.stubs['file-followups.sh'] = lambda *a: scripts.ScriptResult(
        1, json.dumps({'out_of_scope_created': [{'title': 'Add multiply', 'number': 101, 'existing': False}],
                       'bugs_filed': []}), 'boom\n', False)
    b.put_note({'pr': 34, 'pending_followups': {'out_of_scope': [{'title': 'Earlier', 'detail': 'd'}],
                                                'bugs': [], 'pr': 34}})
    started = started_implementor(b, 'with-oos-and-bugs')
    assert run_role(b, started).progressed is True
    note = b.note()
    assert [e['number'] for e in note['out_of_scope_created']] == [101], note
    pending = note['pending_followups']
    assert [i['title'] for i in pending['out_of_scope']] == ['Earlier'], pending
    assert [i['title'] for i in pending['bugs']] == ['add drops a third argument'] and pending['pr'] == 34
    assert [e for e in b.state.events if e['type'] == 'warning']


def fake_plugin(b, exit_code, stdout, stderr=''):
    plugin = Path(b.root).parent / 'plugin'
    (plugin / 'scripts').mkdir(parents=True, exist_ok=True)
    script = ('#!/bin/bash\nprintf \'%s\\n\' "$@" > "$FAKE_STAGE_DIR/args.txt"\nprev=""\n'
              'for a in "$@"; do [ "$prev" = --impl-report ] && cp "$a" "$FAKE_STAGE_DIR/impl.txt"; '
              '[ "$prev" = --epic-file ] && cp "$a" "$FAKE_STAGE_DIR/epic.txt"; '
              'prev=$a; done\ncat "$FAKE_STAGE_DIR/stdout.json"\n'
              '[ -f "$FAKE_STAGE_DIR/stderr.txt" ] && cat "$FAKE_STAGE_DIR/stderr.txt" >&2\n'
              'exit "$(cat "$FAKE_STAGE_DIR/exit")"\n')
    for name in ('evidence-review.sh', 'stage-review.sh'):
        (plugin / 'scripts' / name).write_text(script)
    (b.fake / 'exit').write_text('%d\n' % exit_code)
    (b.fake / 'stdout.json').write_text(stdout)
    (b.fake / 'stderr.txt').write_text(stderr)
    b.driver.plugin_dir = plugin


def report_file(b, name):
    path = b.fake / 'report.md'
    path.write_text((PLUGIN / 'fixtures' / 'reports' / (name + '.md')).read_text())
    return str(path)


EVIDENCE_CONFIG = {'board': {'repo': 'acme/toy'}, 'commands': {},
                   'models': {'reviewer': {'provider': 'codex', 'model': 'gpt-5', 'timeout': 600}}}


def test_evidence_reviewer_path(base):
    b = board_for(base, 'in_review', config=EVIDENCE_CONFIG)
    b.put_note({'round': 2, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree,
                'last_review': dict(LAST_REVIEW, sha='feed123')})
    fake_plugin(b, 0, json.dumps({'status': 'posted', 'report_file': report_file(b, 'reviewer-ok'),
                                  'parsed': {}, 'provider': 'codex', 'model': 'gpt-5', 'sha': 'deadbee',
                                  'input_tokens': None, 'output_tokens': None, 'attempts': 1}))
    started = begin(b, 'review', state='in_review', round=2)
    assert started.kind == 'session' and started.action.role == 'reviewer' and started.action.provider == 'codex'
    assert 'worktree.sh' not in b.scripts_called(), 'the evidence runner makes its own review worktree'
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, True, False, None), outcome
    args = (b.fake / 'args.txt').read_text().split('\n')
    assert args[:5] == ['12', '34', '--round', '2', '--impl-report'], args
    assert '--prev-sha' in args and args[args.index('--prev-sha') + 1] == 'feed123', args
    assert '--findings' in args, args
    review = b.note()['last_review']
    assert review['sha'] == 'deadbee' and review['provider'] == 'codex' and review['model'] == 'gpt-5', review
    assert review['stage'] is None and review['agent'] is None and review['important'] == 0, review
    assert b.note()['models']['reviewer'] == 'opus', b.note()
    assert b.fake_calls() == [], 'no claude session'


def test_evidence_reviewer_round_one_passes_the_accepted_sha(base):
    b = board_for(base, 'in_review', config=EVIDENCE_CONFIG)
    b.put_note(_accepted_note(b, driver.local_login()))
    fake_plugin(b, 0, json.dumps({'status': 'posted', 'report_file': report_file(b, 'reviewer-ok'),
                                  'parsed': {}, 'provider': 'codex', 'model': 'gpt-5', 'sha': 'deadbee',
                                  'input_tokens': None, 'output_tokens': None, 'attempts': 1}))
    started = begin(b, 'review', state='in_review', round=1)
    run_role(b, started)
    args = (b.fake / 'args.txt').read_text().split('\n')
    assert args[:4] == ['12', '34', '--round', '1'], args
    assert '--prev-sha' in args and args[args.index('--prev-sha') + 1] == 'acce123', args
    assert '--findings' not in args, args


def test_evidence_reviewer_exit_6_appends_report_errors_without_a_rerun(base):
    b = board_for(base, 'in_review', config=EVIDENCE_CONFIG)
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    fake_plugin(b, 6, '', 'parse-report: missing section: ## Status\nevidence-review: rejected twice\n')
    outcome = run_role(b, begin(b, 'review', state='in_review', round=1))
    assert outcome == driver.Outcome(12, False, False, None), outcome
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'] == 'evidence-review: rejected twice', note
    assert note['report_errors'][0]['role'] == 'reviewer' and note['report_errors'][0]['round'] == 1
    assert note['report_errors'][0]['errors'] == ['parse-report: missing section: ## Status',
                                                  'evidence-review: rejected twice'], note
    assert (b.fake / 'args.txt').exists() and 12 not in b.state.active


def provider_stage_board(base, exit_code, stdout, stderr=''):
    stage = {'name': 'security', 'provider': 'codex', 'model': 'gpt-5', 'agent': None}
    b = board_for(base, 'review_security')
    b.put_note({'round': 1, 'pr': 34, 'state': 'review_security', 'stage': 'security', 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW})
    b.gh_result = ok('abc1234\n')
    fake_plugin(b, exit_code, stdout, stderr)
    return b, stage


def test_provider_stage_exit_7_blocks(base):
    b, stage = provider_stage_board(base, 7, '', 'stage-review: diff exceeds max_diff_bytes\n')
    started = begin(b, 'review_stage', state='review_security', stage=stage, round=1)
    assert started.kind == 'session' and started.action.provider == 'codex'
    assert b.gh_calls[0][:3] == ('pr', 'view', '34') and 'headRefOid' in b.gh_calls[0], b.gh_calls
    outcome = run_role(b, started)
    assert outcome == driver.Outcome(12, True, False, None), outcome
    note = b.note()
    assert b.card()['state'] == 'blocked' and note['blocked_from'] == 'review_security', note
    assert note['blocked_findings'] == [{'severity': 'Important',
                                         'text': 'stage-review: diff exceeds max_diff_bytes'}], note
    assert any('max_diff_bytes' in c for c in b.comments())
    args = (b.fake / 'args.txt').read_text().split('\n')
    assert args[:8] == ['12', '34', '--stage', 'security', '--round', '1', '--prev-sha', 'abc1234'], args
    assert '--impl-report' in args


def test_provider_stage_done_records_the_stage_review(base):
    out = {'status': 'posted', 'report_file': None, 'parsed': {}, 'provider': 'codex', 'model': 'gpt-5',
           'input_tokens': 5, 'output_tokens': 6, 'attempts': 1}
    b, stage = provider_stage_board(base, 0, '')
    out['report_file'] = report_file(b, 'stage-reviewer-findings')
    fake_plugin(b, 0, json.dumps(out))
    outcome = run_role(b, begin(b, 'review_stage', state='review_security', stage=stage, round=1))
    assert outcome == driver.Outcome(12, True, False, None), outcome
    review = b.note()['last_review']
    assert review['stage'] == 'security' and review['agent'] is None and review['provider'] == 'codex', review
    assert review['model'] == 'gpt-5' and review['sha'] == 'abc1234' and review['important'] == 1, review


def test_an_evidence_review_is_kept_in_reviews_under_evidence(base):
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    run_role(b, begin(b, 'review', state='in_review', round=1))
    note = b.note()
    assert note['reviews'] == {'evidence': note['last_review']}, note.get('reviews')
    assert note['reviews']['evidence']['sha'] == 'abc1234' and note['reviews']['evidence']['stage'] is None


def test_a_stage_review_at_the_same_head_keeps_the_evidence_record(base):
    # The evidence reviewer reported at the head, then a stage reports at the same head: last_review is the
    # stage's record, and note.reviews keeps both, so a fresh plan replans neither (test-tick-plan-stages.sh
    # parallel-stage-after-evidence and parallel-all-reported feed the planner this note shape)
    evidence = {'round': 1, 'sha': 'abc1234', 'critical': 0, 'important': 0, 'stage': None, 'agent': None,
                'model': None, 'provider': None, 'findings': []}
    out = {'status': 'posted', 'report_file': None, 'parsed': {}, 'provider': 'codex', 'model': 'gpt-5',
           'input_tokens': 5, 'output_tokens': 6, 'attempts': 1}
    b, stage = provider_stage_board(base, 0, '')
    b.put_note({'state': 'in_review', 'stage': None, 'last_review': evidence, 'reviews': {'evidence': evidence}})
    out['report_file'] = report_file(b, 'stage-reviewer-findings')
    fake_plugin(b, 0, json.dumps(out))
    run_role(b, begin(b, 'review_stage', state='in_review', stage=stage, round=1))
    note = b.note()
    assert note['last_review']['stage'] == 'security', note['last_review']
    assert note['reviews']['evidence'] == evidence, note['reviews']
    assert note['reviews']['security'] == note['last_review'], note['reviews']
    assert note['reviews']['security']['sha'] == 'abc1234' == note['reviews']['evidence']['sha']


def _stage_ledger_line(base, **tokens):
    from supervisor import usage
    out = {'status': 'posted', 'report_file': None, 'parsed': {}, 'provider': 'codex', 'model': 'gpt-5',
           'attempts': 1}
    out.update(tokens)
    b, stage = provider_stage_board(base, 0, '')
    out['report_file'] = report_file(b, 'stage-reviewer-findings')
    fake_plugin(b, 0, json.dumps(out))
    run_role(b, begin(b, 'review_stage', state='review_security', stage=stage, round=1))
    lines, skipped = usage.read(b.root)
    assert len(lines) == 1 and skipped == 0, lines
    return b, lines[0]


def test_stage_review_tokens_reach_the_ledger(base):
    b, line = _stage_ledger_line(base, input_tokens=1200, output_tokens=300)
    assert (line['input'], line['output'], line['cache_write'], line['cache_read']) == (1200, 300, None, None), line
    assert (line['provider'], line['model'], line['role']) == ('codex', 'gpt-5', 'stage-reviewer'), line
    assert line['action'] == 'review_security', line   # spec section 8: review_<stage name>, not the candidate name
    run = b.state.run_tokens
    assert run['input'] == 1200 and run['output'] == 300, run


def test_null_provider_tokens_are_unknown(base):
    b, line = _stage_ledger_line(base, input_tokens=None, output_tokens=None)
    assert [line[k] for k in ('input', 'output', 'cache_write', 'cache_read')] == [None] * 4, line
    assert line['provider'] == 'codex' and line['model'] == 'gpt-5', line
    run = b.state.run_tokens
    assert run['partial'] is True and run['unknown'] == 1 and run['total'] == 0, run


def test_provider_stage_exit_3_is_a_provider_failure(base):
    b, stage = provider_stage_board(base, 3, '', 'first line\nstage-review: KEY is not set\n')
    outcome = run_role(b, begin(b, 'review_stage', state='review_security', stage=stage, round=1))
    assert outcome.progressed is False and outcome.redispatch is False
    assert outcome.provider_failure == 'codex', outcome
    assert b.note()['action_failures'] == 0, 'a provider failure does not charge the card'


def test_provider_stage_exit_1_counts_with_the_last_stderr_line(base):
    b, stage = provider_stage_board(base, 1, '', 'warming up\nstage-review: empty reply\n')
    outcome = run_role(b, begin(b, 'review_stage', state='review_security', stage=stage, round=1))
    assert outcome == driver.Outcome(12, False, False, None), outcome
    note = b.note()
    assert note['action_failures'] == 1 and note['last_action_error'] == 'stage-review: empty reply', note
    assert b.card()['state'] == 'review_security' and note['report_errors'] == []


def test_agent_stage_dispatches_the_stage_agent_with_its_brief(base):
    b = board_for(base, 'review_security')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'Look for token leaks.',
             'provider': None}
    b.put_note({'round': 1, 'pr': 34, 'state': 'review_security', 'stage': 'security', 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW})
    worktree_ok(b)
    b.env['FAKE_ROLE_ROLE'] = 'stage-reviewer'
    b.plans({'report': 'stage-reviewer-ok'})
    started = begin(b, 'review_stage', state='review_security', stage=stage, round=1)
    prompt = b.prompt()
    assert 'Look for token leaks.' in prompt and 'security' in prompt and 'abc1234' in prompt, prompt
    assert 'parse-report.sh --role stage-reviewer' in prompt and 'board-comment.sh' in prompt, prompt
    argv = b.fake_calls()[0]['argv']
    assert argv[argv.index('--agent') + 1] == 'sec-reviewer' and argv[argv.index('--model') + 1] == 'opus'
    assert run_role(b, started).progressed is True
    review = b.note()['last_review']
    assert review['stage'] == 'security' and review['agent'] == 'sec-reviewer' and review['provider'] is None
    assert review['model'] == 'opus' and review['sha'] == 'abc1234', review


def _first_stage_board(base, stage, last_review=None, round_=1):
    b = board_for(base, 'in_review')
    note = {'round': round_, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree}
    if last_review:
        note['last_review'] = last_review
    b.put_note(note)
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    return b


def test_a_round_1_agent_stage_with_no_record_and_no_last_review_starts_from_the_worktree_base(base):
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'b', 'provider': None}
    b = _first_stage_board(base, stage)
    b.env['FAKE_ROLE_ROLE'] = 'stage-reviewer'
    b.plans({'report': 'stage-reviewer-ok'})
    started = begin(b, 'review_stage', state='in_review', stage=stage, round=1)
    assert started.kind == 'session', b.state.events
    assert 'bace000' in b.prompt(), b.prompt()


def test_a_round_1_provider_stage_with_no_record_and_no_last_review_passes_the_worktree_base(base):
    stage = {'name': 'security', 'provider': 'codex', 'model': 'gpt-5', 'agent': None}
    b = _first_stage_board(base, stage)
    b.gh_result = ok('abc1234\n')
    out = {'status': 'posted', 'report_file': report_file(b, 'stage-reviewer-ok'), 'parsed': {},
           'provider': 'codex', 'model': 'gpt-5', 'input_tokens': 5, 'output_tokens': 6, 'attempts': 1}
    fake_plugin(b, 0, json.dumps(out))
    started = begin(b, 'review_stage', state='in_review', stage=stage, round=1)
    assert started.kind == 'session', b.state.events
    run_role(b, started)
    args = (b.fake / 'args.txt').read_text().split('\n')
    assert args[args.index('--prev-sha') + 1] == 'bace000', args
    assert b.note()['action_failures'] == 0, b.note()


def test_a_round_1_stage_with_a_last_review_and_no_record_still_gets_the_last_review_sha(base):
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'b', 'provider': None}
    b = _first_stage_board(base, stage, last_review=dict(LAST_REVIEW, sha='feed123'))
    b.env['FAKE_ROLE_ROLE'] = 'stage-reviewer'
    b.plans({'report': 'stage-reviewer-ok'})
    begin(b, 'review_stage', state='in_review', stage=stage, round=1)
    prompt = b.prompt()
    assert 'feed123' in prompt and 'bace000' not in prompt, prompt


def test_a_round_2_stage_with_no_previous_sha_still_fails_with_no_previous_review_sha(base):
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'b', 'provider': None}
    b = _first_stage_board(base, stage, round_=2)
    started = begin(b, 'review_stage', state='in_review', stage=stage, round=2)
    assert started.kind == 'done', started
    assert 'no previous review sha' in b.note()['last_action_error'], b.note()


def test_the_evidence_and_a_stage_report_of_one_card_both_reach_note_reviews(base):
    # Both reviewers are launched from the same starting note and report back to back: each is applied to the
    # note the other left, so note.reviews ends with both entries
    b = board_for(base, 'in_review')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'Look for token leaks.',
             'provider': None}
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'stage': None, 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings', 'sleep': 1}, {'report': 'stage-reviewer-ok', 'sleep': 1})
    evidence = begin(b, 'review', state='in_review', round=1)
    staged = begin(b, 'review_stage', state='in_review', stage=stage, round=1)
    assert evidence.kind == 'session' and staged.kind == 'session', (evidence.kind, staged.kind, [e['payload'] for e in b.state.events])
    assert ('worktree.sh', 'review', '12', '34', 'security') in b.calls, b.calls
    assert sorted(a.action for a in b.state.actions_for(12)) == ['review', 'review_stage']
    first, second = wait_for(evidence), wait_for(staged)
    b.driver.finish(evidence.action, first)
    b.driver.finish(staged.action, second)
    note = b.note()
    assert sorted(note['reviews']) == ['evidence', 'security'], note.get('reviews')
    assert note['reviews']['evidence']['stage'] is None and note['reviews']['security']['stage'] == 'security'
    assert b.state.actions_for(12) == [], b.state.active


def test_a_stage_report_carrying_pass_is_recorded_in_review_passes_beside_reviews(base):
    # A review_stage row planned for pass 2 of required_passes: the report lands in note.review_passes[stage]
    # at the reviewed head, and note.reviews[stage] still holds the latest record
    head = 'a' * 40
    b = board_for(base, 'in_review')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'Look for token leaks.',
             'provider': None, 'required_passes': 3}
    first = {'pass': 1, 'round': 1, 'sha': head, 'critical': 0, 'important': 0, 'findings': []}
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'stage': None, 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW, 'review_passes': {'security': [first]}})
    b.stubs['worktree.sh'] = lambda *a: ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': head, 'base': 'bace000'})
                                           if a[0] == 'review' else b.worktree + '\n')
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'stage-reviewer-ok', 'sleep': 1})
    started = begin(b, 'review_stage', state='in_review', stage=stage, round=1, head_sha=head, **{'pass': 2})
    assert started.kind == 'session', [e['payload'] for e in b.state.events]
    b.driver.finish(started.action, wait_for(started))
    note = b.note()
    passes = note['review_passes']['security']
    assert [p['pass'] for p in passes] == [1, 2], passes
    assert passes[0] == first, passes
    assert passes[1]['sha'] == head and passes[1]['round'] == 1 and passes[1]['critical'] == 0, passes
    assert note['reviews']['security']['sha'] == head, note['reviews']
    assert note['reviews']['security']['pass'] == 2, note['reviews']


def test_pass_2_of_a_stage_starts_in_its_own_checkout_and_its_prompt_holds_no_other_pass_report(base):
    head = 'a' * 40
    b = board_for(base, 'in_review')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'Look for token leaks.',
             'provider': None, 'required_passes': 3}
    card = b.card()
    report = '## Status\n%s\n\n## Findings\n- none\n\n## For the card\nx\n%s\nVERIFIED: `t` -> 1 test\n'
    card['comments'] = [{'id': 1, 'author': 'a', 'body': report % ('done IMPLEMENTOR-REPORT-MARK', '\n## PR\nDraft PR #34.\n'), 'created_at': '2026-01-01T00:00:00Z'},
                        {'id': 2, 'author': 'a', 'body': report % ('done PASS-ONE-REPORT-MARK', ''), 'created_at': '2026-01-01T00:01:00Z'}]
    card['next_comment_id'] = 3
    (b.root / '.fleet-board' / 'cards' / '12.json').write_text(json.dumps(card))
    first = {'pass': 1, 'round': 1, 'sha': head, 'critical': 0, 'important': 0, 'findings': []}
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'stage': None, 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW, 'review_passes': {'security': [first]}})
    b.stubs['worktree.sh'] = lambda *a: ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': head, 'base': 'bace000'})
                                           if a[0] == 'review' else b.worktree + '\n')
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'stage-reviewer-ok', 'sleep': 1})
    started = begin(b, 'review_stage', state='in_review', stage=stage, round=1, head_sha=head, **{'pass': 2})
    assert started.kind == 'session', [e['payload'] for e in b.state.events]
    assert ('worktree.sh', 'review', '12', '34', 'security', '--pass', '2') in b.calls, b.calls
    prompt = b.prompt()
    assert 'PASS-ONE-REPORT-MARK' not in prompt, 'pass 2 sees no other pass report'
    assert 'IMPLEMENTOR-REPORT-MARK' in prompt, 'the implementor report is still given'
    b.driver.finish(started.action, wait_for(started))


def test_pass_1_of_a_stage_passes_no_pass_flag_to_worktree_review(base):
    b = board_for(base, 'in_review')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'x', 'provider': None,
             'required_passes': 3}
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'stage': None, 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'stage-reviewer-ok', 'sleep': 1})
    started = begin(b, 'review_stage', state='in_review', stage=stage, round=1, **{'pass': 1})
    assert started.kind == 'session'
    assert ('worktree.sh', 'review', '12', '34', 'security') in b.calls, b.calls
    b.driver.finish(started.action, wait_for(started))


def test_a_stage_report_without_pass_leaves_review_passes_alone(base):
    b = board_for(base, 'in_review')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'Look for token leaks.',
             'provider': None}
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'stage': None, 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'stage-reviewer-ok', 'sleep': 1})
    started = begin(b, 'review_stage', state='in_review', stage=stage, round=1)
    b.driver.finish(started.action, wait_for(started))
    assert 'review_passes' not in b.note() or b.note()['review_passes'] in (None, {}), b.note()


def test_exit_2_from_the_checker_pauses_the_supervisor(base):
    b = board_for(base)
    started = started_implementor(b)
    wait_for(started)
    b.stubs['parse-report.sh'] = fail_with('parse-report: cannot read file: x\n', rc=2)
    outcome = b.driver.finish(started.action, started.action.session.poll())
    assert outcome.progressed is False and outcome.redispatch is False
    assert b.state.mode == 'paused' and b.state.pause_reason.startswith('driver bug: '), b.state.pause_reason
    assert b.note()['action_failures'] == 0 and 12 not in b.state.active


# --- findings carried from the 2.6 review ---------------------------------------------------------------

def test_to_human_qa_without_a_qa_build_says_so_in_the_summary(base):
    b = board_for(base, 'in_review')
    seen = {}

    def handoff(*args):
        seen['args'] = tuple(str(a) for a in args)
        seen['summary'] = Path(str(args[1])).read_text()
        return ok()
    b.stubs['human-qa-handoff.sh'] = handoff
    begin(b, 'to_human_qa', state='in_review')
    assert seen['args'][0] == '--qa-summary' and seen['args'][2:] == ('12', '34'), seen
    assert seen['summary'].strip() == 'No QA build is configured.', seen


def test_a_failed_note_read_does_not_write_an_unknown_counter(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = fail_with('boom\n')
    b.put_note({'action_failures': 2, 'last_action_error': 'older'})

    def note_stub(*args):
        if args[0] == 'get':
            return fail_with('cannot read\n')
        return scripts.run(b.root, 'note.sh', *args, env=b.env)
    b.stubs['note.sh'] = note_stub
    assert begin(b, 'start').kind == 'done'
    note = b.note()
    assert note['action_failures'] == 2 and note['last_action_error'] == 'older', note
    messages = [e['payload'].get('message', '') for e in b.state.events]
    assert [m for m in messages if 'cannot read' in m], list(b.state.events)


def test_validation_errors_are_one_line_and_the_repo_regex_is_tight(base):
    cfg = {'board': {'repo': 'acme/toy\nsecond line'}, 'commands': {}}
    b = board_for(base, 'in_review', config=cfg)
    begin(b, 'mark_ready', state='in_review')
    assert b.note()['last_action_error'] == 'invalid repo: acme/toy', b.note()
    for repo in ('acme/to;y', 'ac me/toy', 'a/b/c', '-x/y'):
        sub = Path(base) / ('r%d' % abs(hash(repo)))
        sub.mkdir()
        b = board_for(sub, 'in_review', config={'board': {'repo': repo}, 'commands': {}})
        begin(b, 'mark_ready', state='in_review')
        assert b.gh_calls == [] and b.note()['last_action_error'].startswith('invalid repo: '), repo


def test_record_ignored_checks_appends_to_the_note_with_a_timestamp(base):
    b = board_for(base, 'merging')
    b.driver.clock = lambda: 1794398400  # 2026-11-11T12:00:00Z
    first = {'name': 'lint-docs', 'reason': 'docs lint is flaky', 'until': '2026-12-31'}
    b.driver.record_ignored_checks(12, [first])
    at = '2026-11-11T12:00:00Z'
    assert b.note()['ignored_checks'] == [dict(first, at=at)], b.note()
    second = {'name': 'ci/legacy-lint', 'reason': 'legacy', 'until': '2026-11-11'}
    b.driver.record_ignored_checks(12, [second])
    assert b.note()['ignored_checks'] == [dict(first, at=at), dict(second, at=at)], b.note()
    b.driver.record_ignored_checks(12, [])
    assert len(b.note()['ignored_checks']) == 2, b.note()


def test_record_ignored_checks_records_the_state(base):
    b = board_for(base, 'merging')
    b.driver.clock = lambda: 1794398400  # 2026-11-11T12:00:00Z
    at = '2026-11-11T12:00:00Z'
    red = {'name': 'lint-docs', 'reason': 'flaky', 'until': '2026-12-31', 'state': 'red'}
    pending = {'name': 'e2e', 'reason': 'async', 'until': '2026-12-31', 'state': 'pending'}
    stateless = {'name': 'legacy', 'reason': 'old', 'until': '2026-12-31'}
    odd = {'name': 'deploy', 'reason': 'odd', 'until': '2026-12-31', 'state': 'green'}
    b.driver.record_ignored_checks(12, [red, pending, stateless, odd])
    assert b.note()['ignored_checks'] == [
        dict(red, at=at), dict(pending, at=at),
        {'name': 'legacy', 'reason': 'old', 'until': '2026-12-31', 'at': at},
        {'name': 'deploy', 'reason': 'odd', 'until': '2026-12-31', 'at': at}], b.note()


def test_record_ignored_checks_refuses_a_malformed_entry(base):
    b = board_for(base, 'merging')
    for bad in ([{'name': 'x'}], [{'name': '', 'reason': 'r', 'until': '2026-12-31'}], ['lint'],
                [{'name': 'x', 'reason': 'r', 'until': 'soon'}]):
        try:
            b.driver.record_ignored_checks(12, bad)
        except ValueError:
            continue
        raise AssertionError('accepted %r' % (bad,))
    assert 'ignored_checks' not in b.note() or b.note()['ignored_checks'] in (None, []), b.note()


def test_states_include_merging_and_leaving_it_clears_the_merge_records(base):
    b = board_for(base, 'merging')
    b.put_note({'last_review': LAST, 'pending_merge': {'operation_key': 'k', 'pr': 34, 'head_sha': 'abc1234'},
                'merge_refusal': {'pr': 34, 'head': 'abc1234', 'reason': 'r', 'at': '2026-11-11T00:00:00Z'},
                'merge_retry': {'pr': 34, 'head': 'abc1234', 'after': '2026-11-11T00:01:00Z'}})
    assert begin(b, 'block', state='merging', reason='merge refused for good').kind == 'done'
    assert b.card()['state'] == 'blocked', b.card()
    note = b.note()
    assert note['blocked_from'] == 'merging' and note['pending_merge'] is None and note['merge_refusal'] is None, note
    assert note['merge_retry'] is None, note


def test_a_block_from_review_leaves_the_merge_records_alone(base):
    b = board_for(base, 'in_review')
    b.put_note({'last_review': LAST})
    begin(b, 'block', state='in_review', reason='r')
    assert 'pending_merge' not in b.note() and 'merge_refusal' not in b.note(), b.note()


def _marking_tree(b, out=None):
    """A worktree.sh stub that, like the real `create`, leaves an empty active marker (fb_mark_active)."""
    def tree(*a):
        if a[0] == 'create':
            active = b.root / '.fleet-board' / 'active'
            active.mkdir(parents=True, exist_ok=True)
            with open(str(active / str(a[1])), 'a'):
                pass
        return ok(out if out is not None else b.worktree + '\n')
    return tree


def _nothing_stuck(b):
    from unittest import mock
    from supervisor import stuck
    with mock.patch.dict(os.environ, {'FLEET_BOARD_USER': 'fleet-bot'}):
        found = stuck.find(b.root)
    assert found == [], found
    assert not (b.root / '.fleet-board' / 'active' / '12').exists()


def test_update_branch_leaves_no_empty_marker(base):
    b = board_for(base, 'in_review')
    b.stubs['worktree.sh'] = _marking_tree(b)
    b.stubs['update-branch.sh'] = ok()
    assert begin(b, 'update_branch', state='in_review').kind == 'done'
    _nothing_stuck(b)


def test_a_failed_update_branch_leaves_no_empty_marker(base):
    b = board_for(base, 'in_review')
    b.stubs['worktree.sh'] = _marking_tree(b)
    b.stubs['update-branch.sh'] = fail_with('merge of origin/main into fleet/12 conflicts\n')
    begin(b, 'update_branch', state='in_review')
    _nothing_stuck(b)


def test_a_launch_that_raises_leaves_no_empty_marker(base):
    import types
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'branch': BRANCH, 'worktree': b.worktree})
    b.stubs['worktree.sh'] = _marking_tree(b)
    b.stubs['review-stages.sh'] = ok('[]\n')

    def boom(*a, **kw):
        raise RuntimeError('no session')
    b.driver.roles = types.SimpleNamespace(command=driver._roles.command, launch=boom, DEFAULT_KILL_GRACE=5.0)
    b.seed(12, 'in_progress')
    b.put_note({'implementor_attempts': 1, 'round': 0})
    try:
        begin(b, 'continue_implementor', state='in_progress')
        raise AssertionError('begin should have raised')
    except RuntimeError:
        pass
    assert 12 not in b.state.active
    assert not (b.root / '.fleet-board' / 'active' / '12').exists(), 'the launch failure left an empty marker'


def test_ending_an_action_keeps_a_marker_naming_another_group_and_drops_an_empty_one(base):
    from supervisor import markers
    b = board_for(base)
    path = b.root / '.fleet-board' / 'active' / '12'
    for content, kept in ((json.dumps({'pgid': 4242, 'supervisor_pid': 1}), True), ('', False), ('junk', False)):
        action = state.Action(card=12, action='update_branch', column='in_review', role=None, provider='scripts',
                              paths=[], started_at=0, started_mono=0, kind='script',
                              marker=markers.path(b.root, None, 12))
        b.state.begin(action)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        b.state.end(12)
        assert path.exists() is kept, (content, kept)
        if path.exists():
            path.unlink()


def ledger_column(b):
    """The column of the one ledger line the finished session wrote."""
    from supervisor import usage
    lines, skipped = usage.read(b.root)
    assert len(lines) == 1 and skipped == 0, lines
    return lines[0]['action'], lines[0]['column']


def test_ledger_column_of_start_is_in_progress_not_ready(base):
    b = board_for(base)
    b.plans({'report': 'implementor-ok'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    run_role(b, begin(b, 'start'))
    assert ledger_column(b) == ('start', 'in_progress')


def test_ledger_column_of_continue_implementor_is_in_progress(base):
    b = board_for(base, 'in_progress')
    b.put_note({'implementor_attempts': 1, 'branch': BRANCH, 'worktree': b.worktree, 'round': 0})
    b.plans({'report': 'implementor-ok'})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    run_role(b, begin(b, 'continue_implementor', state='in_progress'))
    assert ledger_column(b) == ('continue_implementor', 'in_progress')


def test_ledger_column_of_start_review_is_in_review_not_in_progress(base):
    b = board_for(base, 'in_progress')
    b.stubs['review-stages.sh'] = ok('["security"]\n')
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-ok'})
    run_role(b, begin(b, 'start_review', state='in_progress'))
    assert ledger_column(b) == ('start_review', 'in_review')


def test_ledger_column_of_review_is_in_review(base):
    b = board_for(base, 'in_review')
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    run_role(b, begin(b, 'review', state='in_review', round=1))
    assert ledger_column(b) == ('review', 'in_review')


def test_ledger_column_of_review_stage_is_the_stage_column(base):
    b = board_for(base, 'review_security')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'Look.', 'provider': None}
    b.put_note({'round': 1, 'pr': 34, 'state': 'review_security', 'stage': 'security', 'branch': BRANCH,
                'worktree': b.worktree, 'last_review': LAST_REVIEW})
    worktree_ok(b)
    b.env['FAKE_ROLE_ROLE'] = 'stage-reviewer'
    b.plans({'report': 'stage-reviewer-ok'})
    run_role(b, begin(b, 'review_stage', state='review_security', stage=stage, round=1))
    assert ledger_column(b) == ('review_security', 'review_security')


def test_ledger_column_of_fix_is_the_column_the_card_is_in(base):
    b = board_for(base, 'in_review')
    seed_fix(b)
    b.plans({'report': 'fixer-ok'})
    run_role(b, begin(b, 'fix', state='in_review', round=1))
    assert ledger_column(b) == ('fix', 'in_review')


def test_the_launch_column_stays_ready_while_the_ledger_column_is_in_progress(base):
    """`Action.column` keeps the launch-time column, which loop._note_cancelled restores on a cancel
    (loop_cases covers the restore itself); the ledger reads `work_column`."""
    b = board_for(base)
    b.plans({'report': 'implementor-ok', 'sleep': 30})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    try:
        assert started.action.column == 'ready', started.action.column
        assert state.ledger_column(started.action) == 'in_progress', state.ledger_column(started.action)
    finally:
        started.action.session.cancel(0)
        wait_for(started)


# premise check (card 473) -------------------------------------------------------------------------------
PREMISE_HEAD = 'c' * 40
CHECK_PROMPT = PLUGIN / 'scripts' / 'supervisor' / 'defaults' / 'premise-check-prompt.md'
FAILED_SUFFIX = '; move the card to Ready to start it without a check'


def premise_board(base, **kw):
    b = board_for(base, **kw)
    b.premise_path = str(b.root / '.fw' / '12-premise_check')
    b.stubs['worktree.sh'] = lambda *a: (ok(json.dumps({'path': b.premise_path, 'head': PREMISE_HEAD}) + '\n')
                                         if a[0] == 'premise' else ok())
    return b


def begin_check(b, **kw):
    kw.setdefault('worktree', None)
    kw.setdefault('reason', 'ground moved: src/calc.js')
    return b.driver.begin(candidate('check_premise', **kw))


def finish_all(b, started):
    """Finish the session, and the one re-dispatch a rejected report earns."""
    outcome = run_role(b, started)
    while outcome.redispatch:
        outcome = b.driver.finish(started.action, wait_for(started))
    return outcome


def check_plan(report, **kw):
    return dict({'report': report, 'post': False}, **kw)


def stamps(b):
    return [c for c in b.calls if c[:2] == ('premise.sh', 'stamp')]


def premise_events(b):
    return [e['payload']['message'] for e in b.state.events if e['type'] == 'premise']


def test_check_premise_starts_a_session_in_a_premise_worktree(base):
    b = premise_board(base)
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    assert started.kind == 'session' and started.action.role == 'checker', started
    assert ('worktree.sh', 'premise', '12') in b.calls, b.calls
    assert not [c for c in b.calls if c[:2] == ('worktree.sh', 'create')], b.calls
    argv = b.fake_calls(1)[0]['argv']
    assert None not in argv and '--agent' not in argv, argv
    assert argv[argv.index('--tools') + 1] == 'Read,Write,Bash,Grep,Glob', argv
    assert argv.index('--tools') < argv.index('--permission-mode'), argv
    assert b.card()['state'] == 'ready' and 'board-move.sh' not in b.scripts_called()
    finish_all(b, started)


def test_the_checker_prompt_carries_the_card_and_the_board(base):
    b = premise_board(base, acceptance=('adds two numbers', 'subtracts them'))
    b.seed(40, 'in_review', acceptance=('x',))
    card = b.card(40)
    card.update(title='Other work', pr_url='https://github.com/acme/toy/pull/9')
    (b.root / '.fleet-board' / 'cards' / '40.json').write_text(json.dumps(card))
    b.seed(41, 'backlog', acceptance=('y',))
    card = b.card(41)
    card['title'] = 'Idea'
    (b.root / '.fleet-board' / 'cards' / '41.json').write_text(json.dumps(card))
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    prompt = b.prompt()
    for want in ('1. adds two numbers', '2. subtracts them',
                 '#40 in_review Other work PR https://github.com/acme/toy/pull/9', '#41 backlog Idea',
                 b.premise_path, CHECK_PROMPT.read_text(), '## Mode\ncheck', 'Add subtract'):
        assert want in prompt, (want, prompt)
    finish_all(b, started)


def test_the_checker_prompt_labels_the_persona_card_writing_rules(base):
    b = premise_board(base)
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    prompt = b.prompt()
    persona = (PLUGIN / 'skills' / 'architect' / 'references' / 'persona.md').read_text()
    assert '## Card-writing rules\n' + persona in prompt, prompt
    assert "Planner's working rules" not in prompt, prompt
    finish_all(b, started)


def test_a_missing_persona_leaves_the_card_writing_rules_out_and_records_the_path(base):
    b = premise_board(base)
    b.plans(check_plan('checker-go'))
    plugin = Path(str(base)) / 'noplugin'
    plugin.mkdir()
    b.driver.plugin_dir = plugin
    started = begin_check(b)
    prompt = b.prompt()
    assert 'Card-writing rules' not in prompt, prompt
    missing = str(plugin / 'skills' / 'architect' / 'references' / 'persona.md')
    events = [e['payload']['message'] for e in b.state.events if missing in json.dumps(e)]
    assert len(events) == 1, [e for e in b.state.events]
    finish_all(b, started)


def test_go_stamps_the_commit_the_session_saw(base):
    b = premise_board(base)
    b.put_note({'action_failures': 2, 'last_action_error': 'older'})
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    outcome = finish_all(b, started)
    assert outcome.progressed is True, outcome
    assert ('premise.sh', 'stamp', '12', '--by', 'check', '--sha', PREMISE_HEAD) in b.calls, b.calls
    assert b.card()['premise']['sha'] == PREMISE_HEAD and b.card()['premise']['by'] == 'check'
    note = b.note()
    assert note['premise_check']['head'] == PREMISE_HEAD and note['premise_check']['verdict'] == 'go', note
    assert note['premise_check']['at'], note
    assert note['action_failures'] == 0 and note['last_action_error'] is None, note
    assert ('worktree.sh', 'remove', '12', b.premise_path) in b.calls, b.calls
    assert b.card()['state'] == 'ready' and 12 not in b.state.active
    assert any('## Status' in c for c in b.comments()), 'the driver posts the accepted report'
    assert premise_events(b) == ['premise #12: go -> stamped'], premise_events(b)
    assert b.state.snapshot()['premise'] == dict(CHECK_COUNTS, checked=1, go=1), b.state.snapshot()['premise']


def assert_one_failed_check(b):
    note = b.note()
    assert note['action_failures'] == 1, note
    assert note['last_action_error'].startswith('premise check failed: '), note
    assert note['last_action_error'].endswith(FAILED_SUFFIX), note
    assert not stamps(b), b.calls
    parses = [c for c in b.calls if c[0] == 'parse-report.sh']
    assert parses and all(c[1:5] == ('--role', 'checker', '--mode', 'check') for c in parses), parses
    assert ('worktree.sh', 'remove', '12', b.premise_path) in b.calls, b.calls
    assert b.card()['state'] == 'ready'
    assert not premise_events(b), premise_events(b)
    assert b.state.snapshot()['premise']['failed'] == 1, b.state.snapshot()['premise']


def test_an_empty_final_reply_counts_one_failure(base):
    b = premise_board(base)
    b.plans(check_plan(''), check_plan(''))
    started = begin_check(b)
    outcome = finish_all(b, started)
    assert outcome.progressed is False, outcome
    assert_one_failed_check(b)


def test_a_report_rejected_twice_counts_one_failure(base):
    b = premise_board(base)
    b.plans(check_plan('not a report'), check_plan('still not a report'))
    started = begin_check(b)
    finish_all(b, started)
    assert_one_failed_check(b)
    assert len([c for c in b.calls if c[0] == 'parse-report.sh']) == 2, b.calls


def test_the_card_changed_during_the_check_drops_the_verdict(base):
    b = premise_board(base)
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    card = b.card()
    card['acceptance'] = ['something else entirely']
    (b.root / '.fleet-board' / 'cards' / '12.json').write_text(json.dumps(card))
    finish_all(b, started)
    assert not stamps(b) and 'board-move.sh' not in b.scripts_called(), b.calls
    note = b.note()
    assert not note.get('action_failures') and note.get('premise_check') is None, note
    dropped = [e for e in b.state.events if 'premise verdict dropped: card changed' in json.dumps(e)]
    assert len(dropped) == 1, list(b.state.events)
    assert not [e for e in b.state.events if e['type'] == 'action_failed'], list(b.state.events)
    assert ('worktree.sh', 'remove', '12', b.premise_path) in b.calls, b.calls
    assert 12 not in b.state.active


def test_a_new_comment_alone_does_not_drop_the_verdict(base):
    b = premise_board(base)
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    note_file = Path(base) / 'comment.txt'
    note_file.write_text('a person wrote this')
    assert scripts.run(b.root, 'board-comment.sh', 12, str(note_file), env=b.env).rc == 0
    finish_all(b, started)
    assert len(stamps(b)) == 1, b.calls
    assert not [e for e in b.state.events if 'verdict dropped' in json.dumps(e)], list(b.state.events)


FOLLOWUP_GO = """## Status
go

## Findings
- none

## For the card
Every item holds.
Out of scope:
- Tidy the readme :: `true` exits 0
Bugs found:
- A crash :: repro: `false` :: expected: exit 0 :: observed: exit 1

VERIFIED: `true` -> 1 command ran
"""


def test_follow_up_lines_in_a_checker_report_file_nothing(base):
    b = premise_board(base)
    b.plans(check_plan(FOLLOWUP_GO))
    started = begin_check(b)
    finish_all(b, started)
    assert 'file-followups.sh' not in b.scripts_called(), b.calls
    assert len(stamps(b)) == 1, b.calls
    assert b.note().get('pending_followups') is None


BUILT_QUESTION = 'Waiting for a person: close as already built?'
REWRITE_QUESTION = 'Waiting for a person: approve this rewrite?'
TWO_ITEMS = ('adds two numbers', 'subtracts them')


def verdict_run(b, report):
    b.plans(check_plan(report))
    finish_all(b, begin_check(b))


def test_built_blocks_with_the_evidence_and_never_closes(base):
    b = premise_board(base, acceptance=TWO_ITEMS)
    verdict_run(b, 'checker-built')
    card = b.card()
    assert card['state'] == 'blocked', card['state']
    assert ('board-move.sh', '12', 'done') not in b.calls, b.calls
    assert [c[:3] for c in b.calls if c[0] == 'premise-settle.sh'] == [('premise-settle.sh', 'propose', '12')], b.calls
    assert card['proposal']['kind'] == 'close' and card['proposal']['head'] == PREMISE_HEAD, card['proposal']
    assert [e['item'] for e in card['proposal']['evidence']] == [1, 2], card['proposal']
    posted = [t for t in b.comments() if t.startswith(BUILT_QUESTION)]
    assert len(posted) == 1, b.comments()
    for item, command, output in (
            ('adds two numbers', 'bash plugins/fleet-board/tests/test-premise.sh', 'failed: 0'),
            ('subtracts them', 'grep -c checker plugins/fleet-board/scripts/parse-report.sh', '4')):
        assert item in posted[0] and command in posted[0] and output in posted[0], posted[0]
    note = b.note()
    assert note['blocked_from'] == 'ready' and note['action_failures'] == 0, note
    assert not stamps(b), b.calls
    assert premise_events(b) == ['premise #12: built -> asked: close as already built'], premise_events(b)
    assert b.state.snapshot()['premise'] == dict(CHECK_COUNTS, checked=1, built=1)


def test_built_missing_evidence_for_an_item_is_a_plain_question(base):
    b = premise_board(base, acceptance=('adds two numbers', 'subtracts them', 'multiplies them'))
    verdict_run(b, 'checker-built')
    assert b.card()['state'] == 'blocked' and not b.card().get('proposal'), b.card()
    assert [t for t in b.comments() if t.startswith(QUESTION)], b.comments()
    assert not [t for t in b.comments() if t.startswith(BUILT_QUESTION)], b.comments()
    assert ('board-move.sh', '12', 'done') not in b.calls and not stamps(b), b.calls


def test_built_evidence_for_an_item_number_the_card_lacks_is_a_plain_question(base):
    b = premise_board(base, acceptance=('adds two numbers',))
    verdict_run(b, 'checker-built')
    assert b.card()['state'] == 'blocked' and not b.card().get('proposal'), b.card()
    assert [t for t in b.comments() if t.startswith(QUESTION)], b.comments()
    assert not [t for t in b.comments() if t.startswith(BUILT_QUESTION)], b.comments()


def test_stale_with_a_proposal_blocks_with_the_rewrite(base):
    b = premise_board(base, acceptance=TWO_ITEMS, body='## Scope\n- `src/calc.js`\n')
    verdict_run(b, 'checker-stale')
    card = b.card()
    assert card['state'] == 'blocked', card['state']
    assert card['proposal']['kind'] == 'rewrite' and card['proposal']['head'] == PREMISE_HEAD, card['proposal']
    assert card['proposal']['acceptance'] == ['stamp writes the head', 'stamp refuses a missing card'], card['proposal']
    posted = [t for t in b.comments() if t.startswith(REWRITE_QUESTION)]
    assert len(posted) == 1, b.comments()
    text = posted[0]
    assert 'plugins/fleet-board/scripts/premise.sh now owns the stamp.' in text, text
    for part in ('src/calc.js', 'adds two numbers', 'Change `plugins/fleet-board/scripts/premise.sh` only.',
                 'stamp writes the head'):
        assert part in text, (part, text)
    assert text.index('now owns the stamp') < text.index('src/calc.js') < text.index('Change `plugins/'), text
    assert ('board-move.sh', '12', 'ready') not in b.calls and not stamps(b), b.calls
    assert premise_events(b) == ['premise #12: stale -> asked: approve rewrite'], premise_events(b)
    assert b.state.snapshot()['premise'] == dict(CHECK_COUNTS, checked=1, stale=1)


def test_stale_without_a_proposal_blocks_with_the_summary(base):
    b = premise_board(base)
    verdict_run(b, 'checker-stale-no-proposal')
    assert b.card()['state'] == 'blocked' and not b.card().get('proposal'), b.card()
    posted = [t for t in b.comments() if t.startswith(QUESTION)]
    assert len(posted) == 1 and 'The script moved.' in posted[0], b.comments()
    assert not stamps(b), b.calls
    assert premise_events(b) == ['premise #12: stale -> asked: could not settle'], premise_events(b)


def test_no_verdict_stamps_except_go(base):
    for report in ('checker-built', 'checker-stale', 'checker-stale-no-proposal'):
        with tempfile.TemporaryDirectory() as sub:
            b = premise_board(Path(sub), acceptance=TWO_ITEMS, body='## Scope\n- `src/calc.js`\n')
            verdict_run(b, report)
            assert not stamps(b), (report, b.calls)
            assert b.card().get('premise') is None, (report, b.card())


CHECK_COUNTS = {'checked': 0, 'go': 0, 'needs': 0, 'built': 0, 'stale': 0, 'drafted': 0, 'failed': 0}
QUESTION = 'Waiting for a person: the premise check could not settle this card.'


def needs_board(base, other_state='in_review', other=40, **kw):
    b = premise_board(base, **kw)
    if other_state is not None:
        b.seed(other, other_state, blocked_by=kw.get('other_blocked_by', ()))
    b.plans(check_plan('checker-needs'))
    return b


def needs_run(b):
    finish_all(b, begin_check(b))


def asked(b, text):
    note = b.note()
    assert b.card()['state'] == 'blocked', b.card()['state']
    assert note['blocked_from'] == 'ready' and note['action_failures'] == 0, note
    posted = [t for t in b.comments() if t.startswith(QUESTION)]
    assert len(posted) == 1 and text in posted[0], b.comments()
    assert not stamps(b), b.calls
    assert not [c for c in b.calls if c[:2] == ('premise.sh', 'add-dep')], b.calls


def test_needs_adds_the_dependency_and_leaves_the_card_ready(base):
    b = needs_board(base, 'in_review')
    needs_run(b)
    assert ('premise.sh', 'add-dep', '12', '40') in b.calls, b.calls
    assert 'Premise check: needs #40, which is in_review. Added as a dependency.' in b.comments(), b.comments()
    assert not [c for c in b.calls if c[0] == 'board-move.sh'], b.calls
    assert b.card()['state'] == 'ready' and 40 in b.card()['blocked_by'], b.card()
    assert not stamps(b), b.calls
    assert b.note()['action_failures'] == 0
    assert premise_events(b) == ['premise #12: needs -> depends on #40'], premise_events(b)
    assert b.state.snapshot()['premise'] == dict(CHECK_COUNTS, checked=1, needs=1)


def test_needs_a_card_already_listed_changes_nothing_and_asks(base):
    b = premise_board(base, blocked_by=[40])
    b.seed(40, 'in_review')
    b.plans(check_plan('checker-needs'))
    needs_run(b)
    asked(b, 'needs #40')


def test_needs_a_backlog_card_asks(base):
    b = needs_board(base, 'backlog')
    needs_run(b)
    asked(b, 'needs #40, which is backlog')


def test_needs_a_closed_card_asks(base):
    for closed in ('done', 'wont_do'):
        sub = Path(base) / closed
        sub.mkdir()
        b = needs_board(sub, closed)
        needs_run(b)
        asked(b, 'needs #40, which is ' + closed)


def needs_text(number):
    return (PLUGIN / 'fixtures' / 'reports' / 'checker-needs.md').read_text().replace('#40', '#%d' % number)


def test_needs_a_missing_card_asks(base):
    b = premise_board(base)
    b.plans(check_plan(needs_text(999)))
    needs_run(b)
    asked(b, 'needs #999, which does not exist')
    assert premise_events(b) == ['premise #12: needs -> asked: could not settle'], premise_events(b)


def test_needs_itself_asks(base):
    b = premise_board(base)
    b.plans(check_plan(needs_text(12)))
    needs_run(b)
    asked(b, 'needs #12, which is the card itself')


def test_needs_a_card_that_depends_on_this_one_asks(base):
    b = premise_board(base)
    b.seed(40, 'in_review', blocked_by=[12])
    b.plans(check_plan('checker-needs'))
    needs_run(b)
    asked(b, 'needs #40')


def test_needs_a_card_that_depends_on_this_one_through_another_asks(base):
    b = premise_board(base)
    b.seed(40, 'in_review', blocked_by=[41])
    b.seed(41, 'in_review', blocked_by=[12])
    b.plans(check_plan('checker-needs'))
    needs_run(b)
    asked(b, 'needs #40')


def test_a_question_resets_the_failure_count_and_records_blocked_from_ready(base):
    b = needs_board(base, 'backlog')
    b.put_note({'action_failures': 2, 'last_action_error': 'old'})
    needs_run(b)
    note = b.note()
    assert note['action_failures'] == 0 and note['last_action_error'] is None, note
    assert note['blocked_from'] == 'ready' and note['state'] == 'blocked', note


# follow-up drafts (card 477) ---------------------------------------------------------------------------
ENTRY = {'title': 'Stamp is lost on a move', 'repro': 'bash tests/stamp.sh', 'expected': 'exit 0', 'observed': 'exit 1'}
DRAFT_FAILED_SUFFIX = '; left as filed. A person writes the criteria and moves it to Ready.'


def draft_config(**followups):
    return {'board': {'repo': 'acme/toy'}, 'review': {'stages': [], 'max_rounds': 3}, 'commands': {},
            'followups': dict({'status': 'ready', 'auto_ready': 'bugs', 'auto_ready_cap': 5}, **followups)}


def add_followup(b, number=12, kind='bug', draft='pending', frm=7):
    path = b.root / '.fleet-board' / 'cards' / ('%d.json' % number)
    card = json.loads(path.read_text())
    card['followup'] = {'draft': draft, 'kind': kind, 'entry': ENTRY if kind == 'bug' else {
        'title': 'Tidy the readme', 'detail': '`true` exits 0'}, 'from': frm}
    path.write_text(json.dumps(card))


def draft_board(base, kind='bug', **followups):
    b = premise_board(base, card_state='backlog', config=draft_config(**followups), body='## Bug\nStamp is lost\n',
                      acceptance=('`bash tests/stamp.sh` gives the expected result: exit 0',))
    add_followup(b, kind=kind)
    b.seed(7, 'in_review', acceptance=('x',))
    return b


def begin_draft(b, number=12):
    return b.driver.begin(candidate('draft_followup', number=number, state='backlog', worktree=None,
                                    reason='follow-up awaits a draft'))


def draft_text(name, **replace):
    text = (PLUGIN / 'fixtures' / 'reports' / ('%s.md' % name)).read_text()
    for old, new in replace.items():
        text = text.replace(old, new)
    return text


def draft_run(b, report, number=12):
    b.plans(check_plan(report))
    return finish_all(b, begin_draft(b, number))


def left_comments(b, number=12):
    return [t for t in b.comments(number) if t.startswith('Drafted; left in Backlog: ')]


def test_the_draft_prompt_carries_the_entry_and_every_card(base):
    b = draft_board(base)
    for number, state_name, title in ((40, 'done', 'Closed one'), (41, 'wont_do', 'Dropped one'), (42, 'ready', 'Open one')):
        b.seed(number, state_name)
        card = b.card(number)
        card['title'] = title
        (b.root / '.fleet-board' / 'cards' / ('%d.json' % number)).write_text(json.dumps(card))
    b.plans(check_plan('checker-drafted'))
    started = begin_draft(b)
    assert started.kind == 'session' and started.action.role == 'checker', started
    prompt = b.prompt()
    for want in ('## Mode\ndraft', 'Stamp is lost on a move', 'bash tests/stamp.sh', '#40 done Closed one',
                 '#41 wont_do Dropped one', '#42 ready Open one', '#7 in_review', CHECK_PROMPT.read_text(),
                 b.premise_path):
        assert want in prompt, (want, prompt)
    assert '7' in prompt.split('## Filed by card\n', 1)[1].split('\n', 1)[0], prompt
    assert ('worktree.sh', 'premise', '12') in b.calls, b.calls
    finish_all(b, started)


def test_draft_duplicate_closes_with_a_link(base):
    b = draft_board(base)
    b.seed(40, 'done')
    outcome = draft_run(b, draft_text('checker-duplicate', **{'#12': '#40'}))
    assert outcome.progressed is True, outcome
    assert b.card()['state'] == 'wont_do', b.card()['state']
    assert ('board-move.sh', '12', 'wont_do') in b.calls, b.calls
    assert 'Follow-up draft: duplicate of #40.' in b.comments(), b.comments()
    assert not stamps(b) and not [c for c in b.calls if c[:2] == ('premise.sh', 'apply-draft')], b.calls
    assert premise_events(b) == ['premise #12: duplicate -> closed as duplicate of #40'], premise_events(b)
    parses = [c for c in b.calls if c[0] == 'parse-report.sh']
    assert parses and all(c[1:5] == ('--role', 'checker', '--mode', 'draft') for c in parses), parses
    assert ('worktree.sh', 'remove', '12', b.premise_path) in b.calls, b.calls


def test_draft_duplicate_of_itself_or_a_missing_card_is_a_failed_draft(base):
    for number in (12, 999):
        sub = Path(base) / ('dup%d' % number)
        sub.mkdir()
        b = draft_board(sub)
        draft_run(b, draft_text('checker-duplicate', **{'#12': '#%d' % number}))
        assert b.card()['state'] == 'backlog', (number, b.card()['state'])
        assert not [c for c in b.calls if c[0] == 'board-move.sh'], b.calls
        assert not [t for t in b.comments() if t.startswith('Follow-up draft:')], b.comments()
        note = b.note()
        assert note['action_failures'] == 1 and note['last_action_error'], (number, note)
        assert not note['last_action_error'].startswith('premise check failed'), note


def test_draft_fixed_closes_with_the_evidence(base):
    b = draft_board(base)
    draft_run(b, draft_text('checker-fixed'))
    assert b.card()['state'] == 'wont_do', b.card()['state']
    posted = [t for t in b.comments() if t.startswith('Follow-up draft: already fixed on the default branch.')]
    assert len(posted) == 1, b.comments()
    assert '`bash plugins/fleet-board/tests/test-premise.sh` :: failed: 0' in posted[0], posted[0]
    assert not stamps(b), b.calls
    assert premise_events(b) == ['premise #12: fixed -> closed as already fixed'], premise_events(b)


def test_drafted_bug_with_a_failing_repro_goes_to_ready(base):
    b = draft_board(base)
    outcome = draft_run(b, draft_text('checker-drafted'))
    assert outcome.progressed is True, outcome
    applied = [c for c in b.calls if c[:3] == ('premise.sh', 'apply-draft', '12')]
    assert len(applied) == 1 and len(applied[0]) == 4, b.calls
    names = [c[:2] for c in b.calls if c[0] in ('premise.sh', 'card-lint.sh', 'board-move.sh')]
    assert names.index(('premise.sh', 'apply-draft')) < names.index(('card-lint.sh', '12')) \
        < names.index(('premise.sh', 'stamp')) < names.index(('board-move.sh', '12')), names
    card = b.card()
    assert card['state'] == 'ready', card['state']
    assert '## Why\nThe stamp is lost on a move.' in card['body'] and '## Scope' in card['body'], card['body']
    assert 'plugins/fleet-board/scripts/premise.sh' in card['body'], card['body']
    assert card['acceptance'] == ['stamp survives a move', 'stamp is read back'], card['acceptance']
    assert card['followup']['draft'] == 'done', card['followup']
    assert ('premise.sh', 'stamp', '12', '--by', 'check', '--sha', PREMISE_HEAD) in b.calls, b.calls
    assert card['premise']['by'] == 'check' and card['premise']['sha'] == PREMISE_HEAD, card['premise']
    assert b.state.followups_auto_ready == 1
    assert not left_comments(b), b.comments()
    assert premise_events(b) == ['premise #12: drafted -> drafted, to Ready'], premise_events(b)
    assert b.state.snapshot()['premise'] == dict(CHECK_COUNTS, drafted=1), b.state.snapshot()['premise']


def stays(b, reason, number=12):
    posted = left_comments(b, number)
    assert len(posted) == 1 and posted[0].endswith(reason), b.comments(number)
    assert b.card(number)['state'] == 'backlog', b.card(number)['state']
    assert ('board-move.sh', str(number), 'ready') not in b.calls, b.calls
    assert b.card(number)['followup']['draft'] == 'done', b.card(number)['followup']


def test_drafted_out_of_scope_stays_in_backlog(base):
    b = draft_board(base, kind='out_of_scope')
    draft_run(b, draft_text('checker-drafted'))
    stays(b, 'not a bug report.')
    assert premise_events(b) == ['premise #12: drafted -> drafted, in Backlog'], premise_events(b)
    assert b.state.followups_auto_ready == 0


def test_drafted_bug_whose_repro_passed_stays(base):
    b = draft_board(base)
    draft_run(b, draft_text('checker-drafted', **{'failed :: 1 case failed': 'passed :: 0 cases failed'}))
    stays(b, 'the repro did not fail on the default branch.')


def test_drafted_bug_with_no_repro_stays(base):
    b = draft_board(base)
    draft_run(b, draft_text('checker-drafted-no-repro'))
    stays(b, 'no repro was run.')


def test_drafted_bug_failing_lint_stays(base):
    b = draft_board(base)
    draft_run(b, draft_text('checker-drafted', **{'- stamp survives a move': '- the stamp survives a move on a device'}))
    stays(b, 'card lint failed: manual-check.')
    assert ('card-lint.sh', '12') in b.calls, b.calls


def test_auto_ready_none_keeps_every_draft_in_backlog(base):
    b = draft_board(base, auto_ready='none')
    draft_run(b, draft_text('checker-drafted'))
    stays(b, 'followups.auto_ready is none.')
    assert b.state.followups_auto_ready == 0


def test_the_cap_admits_exactly_one_of_two_drafts_finishing_together(base):
    b = draft_board(base, auto_ready_cap=1)
    b.seed(13, 'backlog', body='## Bug\nSecond\n', acceptance=('`bash tests/second.sh` gives the expected result: exit 0',))
    add_followup(b, 13)
    b.plans(check_plan('checker-drafted'), check_plan('checker-drafted'))
    first, second = begin_draft(b, 12), begin_draft(b, 13)
    finish_all(b, first)
    finish_all(b, second)
    states = sorted([b.card(12)['state'], b.card(13)['state']])
    assert states == ['backlog', 'ready'], states
    held = 12 if b.card(12)['state'] == 'backlog' else 13
    stays(b, "this run's cap of 1 is used.", held)
    assert b.state.followups_auto_ready == 1


def test_cap_zero_sends_nothing_to_ready(base):
    b = draft_board(base, auto_ready_cap=0)
    draft_run(b, draft_text('checker-drafted'))
    stays(b, "this run's cap of 0 is used.")
    assert b.state.followups_auto_ready == 0


def test_a_draft_that_keeps_failing_is_marked_failed_and_left_as_filed(base):
    b = draft_board(base)
    b.put_note({'action_failures': 1, 'last_action_error': 'older'})
    b.plans(check_plan(''), check_plan(''))
    finish_all(b, begin_draft(b))
    assert not [c for c in b.calls if c[:2] == ('premise.sh', 'set-followup')], b.calls
    assert b.note()['action_failures'] == 2 and b.card()['followup']['draft'] == 'pending'
    sub = Path(base) / 'again'
    sub.mkdir()
    b = draft_board(sub)
    b.put_note({'action_failures': 2, 'last_action_error': 'older'})
    b.plans(check_plan(''), check_plan(''))
    finish_all(b, begin_draft(b))
    assert ('premise.sh', 'set-followup', '12', 'failed') in b.calls, b.calls
    assert b.card()['followup']['draft'] == 'failed', b.card()['followup']
    posted = [t for t in b.comments() if t.startswith('Follow-up draft failed after')]
    assert posted == ['Follow-up draft failed after 3 attempts' + DRAFT_FAILED_SUFFIX], b.comments()
    assert b.card()['state'] == 'backlog' and not stamps(b), b.calls
    assert ('worktree.sh', 'remove', '12', b.premise_path) in b.calls, b.calls
    assert not premise_events(b), premise_events(b)


def test_draft_followup_reserves_no_scope(base):
    from supervisor import scheduler
    assert 'draft_followup' in scheduler.SCOPE_FREE_ACTIONS, scheduler.SCOPE_FREE_ACTIONS


HEAD40 = 'abc1234' + '0' * 33
RED =[{'name': 'test-suite', 'detailsUrl': 'https://github.com/acme/toy/actions/runs/123/job/456'}]


def test_rerun_checks_reruns_the_failed_run_and_records_it_in_the_note(base):
    b = board_for(base, 'in_review')
    begin(b, 'rerun_checks', state='in_review', head_sha=HEAD40, red_checks=RED)
    assert ('run', 'rerun', '123', '--failed', '--repo', 'acme/toy') in b.gh_calls, b.gh_calls
    rerun = b.note()['checks_rerun']
    assert rerun['sha'] == HEAD40 and rerun['checks'] == ['test-suite'] and rerun['at'], rerun
    assert b.note()['action_failures'] == 0


def test_rerun_checks_with_an_unreadable_run_id_still_records_the_re_run(base):
    b = board_for(base, 'in_review')
    begin(b, 'rerun_checks', state='in_review', head_sha=HEAD40,
          red_checks=[{'name': 'ext/ci', 'detailsUrl': 'https://ci.example.com/build/9'}])
    assert not [c for c in b.gh_calls if c[:2] == ('run', 'rerun')], b.gh_calls
    assert b.note()['checks_rerun']['checks'] == ['ext/ci'], b.note()
    assert [e for e in b.state.events if e['type'] == 'action_failed'], list(b.state.events)


def test_checks_failed_hands_the_failure_to_the_fixer_as_an_important_finding(base):
    b = board_for(base, 'in_review')
    b.put_note({'state': 'in_review', 'pr': 34, 'round': 1, 'last_review': LAST_REVIEW | {'important': 0, 'critical': 0},
                'reviews': {'evidence': {'round': 1, 'sha': 'abc1234'}}, 'reviewed_stages': ['security']})
    begin(b, 'checks_failed', state='in_review', head_sha=HEAD40, red_checks=RED)
    note = b.note()
    last = note['last_review']
    assert last['sha'] == HEAD40 and last['important'] == 1 and last['critical'] == 0, last
    assert last['stage'] is None and last['round'] == 1, last
    assert len(last['findings']) == 1 and last['findings'][0]['severity'] == 'Important', last
    text = last['findings'][0]['text']
    assert text.startswith('CI failed at abc1234:') and 'test-suite' in text and RED[0]['detailsUrl'] in text, text
    # the failure is the evidence reviewer's finding; no reviewer's record is dropped (card: a wipe made the
    # planner re-run every reviewer, they reported clean over the finding, and checks_failed fired again)
    assert note['reviews']['evidence']['important'] == 1 and note['reviews']['evidence']['sha'] == HEAD40, note
    assert note['reviews']['evidence']['findings'] == last['findings'], note
    assert note['reviewed_stages'] == [], note
    assert note['state'] == 'in_review'


def test_checks_failed_keeps_every_reviewers_record(base):
    # Built-in stages on: the evidence reviewer and two stage reviewers all reported clean at the head. The failure
    # replaces only the evidence record; the stage records stay, so the planner plans the fixer at once instead of
    # re-running every reviewer (which reported clean again, erased the finding, and looped).
    b = board_for(base, 'in_review')
    clean = lambda stage: {'round': 1, 'sha': HEAD40, 'critical': 0, 'important': 0, 'findings': [], 'stage': stage}
    b.put_note({'state': 'in_review', 'pr': 34, 'round': 1, 'last_review': clean('blast_radius'),
                'reviews': {'evidence': clean(None), 'documentation': clean('documentation'),
                            'blast_radius': clean('blast_radius')}})
    begin(b, 'checks_failed', state='in_review', head_sha=HEAD40, red_checks=RED)
    note = b.note()
    reviews = note['reviews']
    assert set(reviews) == {'evidence', 'documentation', 'blast_radius'}, reviews
    assert reviews['documentation'] == clean('documentation'), reviews
    assert reviews['blast_radius'] == clean('blast_radius'), reviews
    assert reviews['blast_radius']['important'] == 0 and reviews['documentation']['sha'] == HEAD40, reviews
    assert reviews['evidence']['important'] == 1 and reviews['evidence']['stage'] is None, reviews
    assert note['last_review']['important'] == 1 and note['last_review']['stage'] is None, note['last_review']
    assert 'test-suite' in reviews['evidence']['findings'][0]['text'], reviews['evidence']


BUILTIN_CONFIG = {'board': {'repo': 'acme/toy'}, 'commands': {},
                  'review': {'stages': [{'name': 'documentation', 'agent': 'fleet-board:documentation-reviewer',
                                         'model': 'sonnet'},
                                        {'name': 'blast_radius', 'agent': 'fleet-board:blast-radius-reviewer',
                                         'model': 'sonnet'}]}}


def _clean_at(stage, sha=HEAD40):
    return {'round': 1, 'sha': sha, 'critical': 0, 'important': 0, 'findings': [], 'stage': stage, 'agent': None,
            'model': None, 'provider': None}


def _loop_board(base, **note):
    """An in_review card with the built-in stages on, both stage records clean at HEAD40 and no evidence record,
    as card 478's note was during its review loop; worktree.sh review reports HEAD40 as the head."""
    b = board_for(base, 'in_review', config=BUILTIN_CONFIG)
    b.put_note(dict({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree,
                     'last_review': _clean_at('blast_radius'),
                     'reviews': {'documentation': _clean_at('documentation'),
                                 'blast_radius': _clean_at('blast_radius')}}, **note))
    b.stubs['worktree.sh'] = lambda *a: ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': HEAD40,
                                                       'base': 'bace000'}) if a[0] == 'review' else b.worktree + '\n')
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    return b


def test_a_clean_evidence_review_with_builtin_stages_keeps_its_record_beside_the_stage_records(base):
    b = _loop_board(base)
    b.plans({'report': 'reviewer-ok'})
    run_role(b, begin(b, 'review', state='in_review', round=1, head_sha=HEAD40, red_checks=RED))
    reviews = b.note()['reviews']
    assert set(reviews) == {'evidence', 'documentation', 'blast_radius'}, reviews
    assert reviews['evidence']['sha'] == HEAD40 and reviews['evidence']['stage'] is None, reviews['evidence']
    assert reviews['evidence']['critical'] == 0 and reviews['evidence']['important'] == 0, reviews['evidence']
    assert reviews['documentation'] == _clean_at('documentation'), reviews


def test_a_reviewer_report_at_a_new_head_starts_the_lap_count(base):
    b = _loop_board(base)
    b.plans({'report': 'reviewer-ok'})
    run_role(b, begin(b, 'review', state='in_review', round=1, head_sha=HEAD40, red_checks=RED))
    laps = b.note()['review_laps']
    assert laps == {'sha': HEAD40, 'checks': ['test-suite'], 'count': 1, 'seen': ['evidence']}, laps


def test_a_reviewer_reporting_again_at_the_head_counts_one_more_lap(base):
    b = _loop_board(base, review_laps={'sha': HEAD40, 'checks': ['test-suite'], 'count': 1,
                                       'seen': ['documentation', 'blast_radius', 'evidence']})
    b.plans({'report': 'reviewer-ok'})
    run_role(b, begin(b, 'review', state='in_review', round=1, head_sha=HEAD40, red_checks=RED))
    laps = b.note()['review_laps']
    assert laps == {'sha': HEAD40, 'checks': ['test-suite'], 'count': 2, 'seen': ['evidence']}, laps


def test_a_reviewer_first_at_the_head_in_this_lap_joins_it(base):
    b = _loop_board(base, review_laps={'sha': HEAD40, 'checks': ['test-suite'], 'count': 2, 'seen': ['documentation']})
    b.plans({'report': 'reviewer-ok'})
    run_role(b, begin(b, 'review', state='in_review', round=1, head_sha=HEAD40, red_checks=RED))
    laps = b.note()['review_laps']
    assert laps == {'sha': HEAD40, 'checks': ['test-suite'], 'count': 2, 'seen': ['documentation', 'evidence']}, laps


def test_laps_at_another_head_or_with_other_red_checks_start_again(base):
    import tempfile
    other = 'def5678' + '0' * 33
    # each case on its own board directory
    for old in ({'sha': other, 'checks': ['test-suite'], 'count': 2, 'seen': ['evidence']},
                {'sha': HEAD40, 'checks': ['lint'], 'count': 2, 'seen': ['evidence']}):
        b = _loop_board(tempfile.mkdtemp(dir=str(base)), review_laps=old)
        b.plans({'report': 'reviewer-ok'})
        run_role(b, begin(b, 'review', state='in_review', round=1, head_sha=HEAD40, red_checks=RED))
        laps = b.note()['review_laps']
        assert laps == {'sha': HEAD40, 'checks': ['test-suite'], 'count': 1, 'seen': ['evidence']}, (old, laps)


def test_a_fixer_report_clears_the_lap_count(base):
    b = board_for(base, 'in_review')
    seed_fix(b, review_laps={'sha': HEAD40, 'checks': ['test-suite'], 'count': 2, 'seen': ['evidence']})
    b.plans({'report': 'fixer-ok'})
    run_role(b, begin(b, 'fix', state='in_review', round=1))
    assert b.note().get('review_laps') is None, b.note().get('review_laps')


def test_a_not_reproducible_fixer_report_clears_the_lap_count(base):
    b = board_for(base, 'in_review')
    seed_fix(b, review_laps={'sha': HEAD40, 'checks': ['test-suite'], 'count': 2, 'seen': ['evidence']})
    b.git_result = ok('0\n')
    b.plans({'report': 'fixer-not-reproducible'})
    run_role(b, begin(b, 'fix', state='in_review'))
    assert b.note().get('review_laps') is None, b.note().get('review_laps')


def test_each_required_pass_of_a_stage_is_its_own_reviewer_in_a_lap(base):
    # pass 1 of security already reported at the head in this lap; pass 2 joins the lap, it does not end it
    b = board_for(base, 'in_review')
    stage = {'name': 'security', 'agent': 'sec-reviewer', 'model': 'opus', 'brief': 'b', 'provider': None,
             'required_passes': 3}
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'stage': None, 'branch': BRANCH, 'worktree': b.worktree,
                'last_review': LAST_REVIEW,
                'review_laps': {'sha': HEAD40, 'checks': [], 'count': 1, 'seen': ['evidence', 'security#1']}})
    b.stubs['worktree.sh'] = lambda *a: ok(json.dumps({'path': b.worktree, 'copy': None, 'sha': HEAD40,
                                                       'base': 'bace000'}) if a[0] == 'review' else b.worktree + '\n')
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'stage-reviewer-ok'})
    run_role(b, begin(b, 'review_stage', state='in_review', stage=stage, round=1, head_sha=HEAD40, red_checks=[],
                      **{'pass': 2}))
    laps = b.note()['review_laps']
    assert laps == {'sha': HEAD40, 'checks': [], 'count': 1, 'seen': ['evidence', 'security#1', 'security#2']}, laps


def test_a_review_loop_block_moves_the_card_with_one_comment_naming_head_checks_and_release(base):
    b = _loop_board(base, review_laps={'sha': HEAD40, 'checks': ['test-suite'], 'count': 3, 'seen': ['evidence']})
    reason = 'review loop: reviewed 3 times at abc1234 with no fixer between; red checks: test-suite'
    assert begin(b, 'block', state='in_review', reason=reason, head_sha=HEAD40, red_checks=RED).kind == 'done'
    assert b.card()['state'] == 'blocked'
    note = b.note()
    assert note['state'] == 'blocked' and note['blocked_from'] == 'in_review', note
    assert note.get('review_laps') is None, 'a person who moves the card back starts a fresh count'
    assert note['blocked_findings'] == [{'severity': 'Important', 'text': reason}], note['blocked_findings']
    (comment,) = b.comments()
    assert HEAD40 in comment and 'test-suite' in comment and RED[0]['detailsUrl'] in comment, comment
    assert 'To release' in comment and 'In Review' in comment, comment


def test_rerun_checks_and_checks_failed_reserve_no_scope(base):
    from supervisor import scheduler
    assert {'rerun_checks', 'checks_failed'} <= scheduler.SCOPE_FREE_ACTIONS, scheduler.SCOPE_FREE_ACTIONS


def _security_report(b, stage, round_, report):
    out = {'status': 'posted', 'report_file': report_file(b, report), 'parsed': {}, 'provider': 'codex',
           'model': 'gpt-5', 'input_tokens': 5, 'output_tokens': 6, 'attempts': 1}
    fake_plugin(b, 0, json.dumps(out))
    b.put_note({'round': round_})
    run_role(b, begin(b, 'review_stage', state='in_review', stage=stage, round=round_))
    return b.note()


def test_a_stage_report_with_findings_counts_one_finding_round_per_card_round(base):
    b, stage = provider_stage_board(base, 0, '')
    b.put_note({'state': 'in_review', 'stage': None, 'round': 2, 'last_review': LAST_REVIEW,
                'reviews': {'evidence': LAST_REVIEW}})
    note = _security_report(b, stage, 2, 'stage-reviewer-findings')
    assert note['finding_rounds'] == {'security': {'count': 1, 'last_round': 2}}, note.get('finding_rounds')
    note = _security_report(b, stage, 2, 'stage-reviewer-findings')
    assert note['finding_rounds']['security'] == {'count': 1, 'last_round': 2}, note.get('finding_rounds')
    note = _security_report(b, stage, 3, 'stage-reviewer-findings')
    assert note['finding_rounds']['security'] == {'count': 2, 'last_round': 3}, note.get('finding_rounds')
    note = _security_report(b, stage, 4, 'stage-reviewer-ok')
    assert note['finding_rounds']['security'] == {'count': 2, 'last_round': 3}, note.get('finding_rounds')


def test_an_advisory_stage_report_with_findings_is_not_counted(base):
    b, stage = provider_stage_board(base, 0, '')
    stage = dict(stage, advisory=True, max_rounds=1)
    b.put_note({'state': 'in_review', 'stage': None, 'round': 2, 'last_review': LAST_REVIEW,
                'reviews': {'evidence': LAST_REVIEW}})
    note = _security_report(b, stage, 2, 'stage-reviewer-findings')
    assert 'security' not in (note.get('finding_rounds') or {}), note.get('finding_rounds')


# the record session (epics core Task 6) -------------------------------------------------------------------
RECORD_HEAD = 'd' * 40
MERGE_COMMIT = 'e' * 40
RECORD_PROMPT = PLUGIN / 'scripts' / 'supervisor' / 'defaults' / 'epic-record-prompt.md'
PR_URL = 'https://github.com/acme/toy/pull/34'
IMPL_REPORT = ('## Status\ndone\n\n## Findings\n- none\n\n## For the card\nBuilt the subtract.\n\n## PR\n#34\n\n'
               'VERIFIED: `true` -> 1 implementor check\n')
REVIEW_REPORT = ('## Status\nclean\n\n## Findings\n- none\n\n## For the card\nThe reviewer saw it work.\n\n'
                 'VERIFIED: `true` -> 2 reviewer checks\n')
DESIGN_OUT = 'Design out'


def _record_report(name, old=None, new=None):
    text = (PLUGIN / 'fixtures' / 'reports' / (name + '.md')).read_text()
    for a, b_ in zip(old or (), new or ()):
        assert a in text, a
        text = text.replace(a, b_)
    return text


def record_board(base):
    """Card 12 is a Done child of E1 with two role reports and a person's comment; 13 to 16 are its siblings
    (13 Backlog, 14 Ready, 15 In Progress, 16 Backlog with a PR). epic.sh is a fake recording its calls."""
    b = board_for(base, 'done')
    card = b.card()
    card.update(epic=1, pr_url=PR_URL, next_comment_id=4, comments=[
        {'id': 1, 'author': 'fleet-bot', 'body': IMPL_REPORT, 'created_at': '2026-01-01T00:00:00Z'},
        {'id': 2, 'author': 'alice', 'body': 'a person says hello', 'created_at': '2026-01-01T00:01:00Z'},
        {'id': 3, 'author': 'fleet-bot', 'body': REVIEW_REPORT, 'created_at': '2026-01-01T00:02:00Z'}])
    (b.root / '.fleet-board' / 'cards' / '12.json').write_text(json.dumps(card))
    for n, st, extra in ((13, 'backlog', {}), (14, 'ready', {}), (15, 'in_progress', {}),
                         (16, 'backlog', {'pr_url': 'https://github.com/acme/toy/pull/40'})):
        b.seed(n, st, body='## Why\nw\n\n## Scope\n- `src/s%d.js`\n' % n, acceptance=('sibling %d works' % n,))
        sib = b.card(n)
        sib.update(epic=1, title='Sibling %d' % n, **extra)
        (b.root / '.fleet-board' / 'cards' / ('%d.json' % n)).write_text(json.dumps(sib))
    b.record_path = str(b.root / '.fw' / '12-epic_record')
    b.stubs['worktree.sh'] = lambda *a: (ok(json.dumps({'path': b.record_path, 'head': RECORD_HEAD}) + '\n')
                                         if a[0] == 'epic' else ok())
    b.epic_view = {
        'id': 1, 'title': 'Calculator', 'intent': 'A calculator for the toy app.', 'state': 'open',
        'design': '# Calculator design\nEvery operation is a pure function.\n', 'design_rev': 2, 'attention': [],
        'log': [{'card': 7, 'pr': 5, 'merge_commit': 'f' * 40, 'at': '2026-01-01T00:00:00Z', 'built': 'The add operation.',
                 'decisions': ['numbers are integers'], 'departures': ['no floats yet'], 'design_rev': 2}],
        'children': [{'number': n, 'title': 'Sibling %d' % n if n != 12 else 'Add subtract', 'state': st,
                      'pr_url': url, 'repo': None, 'blocked_by': [], 'progress': 'x'}
                     for n, st, url in ((7, 'done', 'https://github.com/acme/toy/pull/5'), (12, 'done', PR_URL),
                                        (13, 'backlog', None), (14, 'ready', None), (15, 'in_progress', None),
                                        (16, 'backlog', 'https://github.com/acme/toy/pull/40'))]}
    b.records, b.designs, b.fail_count, b.record_rc = [], [], '1', 0

    def epic(*a):
        if a[0] == 'read':
            return ok(json.dumps(b.epic_view) + '\n')
        if a[0] == 'record':
            b.records.append(json.loads(Path(a[3]).read_text()))
            if '--design-file' in a:
                b.designs.append(Path(a[list(a).index('--design-file') + 1]).read_text())
            return ok() if b.record_rc == 0 else fail_with('E1 is at design revision 3, not 2', b.record_rc)
        if a[0] == 'fail':
            return ok(b.fail_count + '\n')
        return fail_with('unexpected epic.sh call', 2)

    b.stubs['epic.sh'] = epic
    b.pr_state = 'MERGED'
    b.gh_result = lambda *a: (ok(json.dumps({'state': b.pr_state, 'mergeCommit': {'oid': MERGE_COMMIT}}) + '\n')
                              if a[:2] == ('pr', 'view') else ok())
    return b


def begin_record(b, **kw):
    row = dict(state='done', epic=1, pr_url=PR_URL, pr=None, worktree=None, branch=None, models=None,
               reason='merged child of E1 is not recorded', head_sha=None)
    row.update(kw)
    return b.driver.begin(candidate('record_epic', **row))


def record_plan(report, **kw):
    return dict({'report': report, 'post': False}, **kw)


def epic_calls(b, verb=None):
    return [c for c in b.calls if c[0] == 'epic.sh' and (verb is None or c[1] == verb)]


def epic_events(b):
    return [e['payload'].get('message') for e in b.state.events if e['type'] == 'epic']


def design_out_of(b, n=1):
    lines = b.prompt(n).splitlines()
    return lines[lines.index('## ' + DESIGN_OUT) + 1]


def assert_card_untouched(b):
    assert not [c for c in b.calls if c[0] == 'note.sh'], b.calls
    assert 'board-move.sh' not in b.scripts_called(), b.calls
    assert b.card()['state'] == 'done'


def test_record_epic_starts_a_session_in_an_epic_checkout(base):
    b = record_board(base)
    b.plans(record_plan('architect-no-change'))
    started = begin_record(b)
    assert started.kind == 'session' and started.action.role == 'architect', started
    assert ('worktree.sh', 'epic', '12') in b.calls, b.calls
    # the host from the link too, so a GitHub Enterprise link is read from its own host
    assert ('pr', 'view', '34', '--repo', 'github.com/acme/toy', '--json', 'state,mergeCommit') in b.gh_calls, b.gh_calls
    argv = b.fake_calls(1)[0]['argv']
    assert None not in argv and '--agent' not in argv, argv
    assert argv[argv.index('--tools') + 1] == 'Read,Write,Bash,Grep,Glob', argv
    assert argv.index('--tools') < argv.index('--permission-mode'), argv
    assert argv[argv.index('--model') + 1] == 'sonnet', argv
    finish_all(b, started)


def test_the_record_prompt_carries_the_epic_and_the_reports(base):
    b = record_board(base)
    b.plans(record_plan('architect-no-change'))
    started = begin_record(b)
    prompt = b.prompt()
    for want in ('## Mode\nrecord', 'A calculator for the toy app.', 'E1', 'Calculator',
                 'Every operation is a pure function.', 'revision 2',
                 'C7: The add operation.', 'numbers are integers', 'no floats yet',
                 'Built the subtract.', 'The reviewer saw it work.', '#34', MERGE_COMMIT,
                 'C13 backlog Sibling 13', '- `src/s13.js`', '1. sibling 13 works',
                 b.record_path, RECORD_PROMPT.read_text(), 'Add subtract'):
        assert want in prompt, (want, prompt)
    assert prompt.index('Built the subtract.') < prompt.index('The reviewer saw it work.'), 'oldest report first'
    assert 'a person says hello' not in prompt, 'only role reports'
    out = design_out_of(b)
    assert os.path.isabs(out) and not os.path.exists(out), out
    assert not out.startswith(str(b.root)), 'outside the checkout and the store'
    assert out.startswith(str(b.driver.log_dir)), out
    finish_all(b, started)
    assert not os.path.exists(out)


def test_siblings_leave_out_cards_with_a_pull_request_and_cards_in_flight(base):
    b = record_board(base)
    b.plans(record_plan('architect-no-change'))
    started = begin_record(b)
    prompt = b.prompt()
    section = prompt.split('## Sibling cards\n', 1)[1].split('\n## ', 1)[0]
    assert 'C13 backlog Sibling 13' in section and 'C14 ready Sibling 14' in section, section
    for gone in ('C15', 'C16', 'C12', 'C7'):
        assert gone not in section, (gone, section)
    finish_all(b, started)


def test_a_recorded_report_writes_the_log(base):
    b = record_board(base)
    b.plans(record_plan('architect-no-change'))
    started = begin_record(b)
    out = design_out_of(b)
    outcome = finish_all(b, started)
    assert outcome.progressed is True, outcome
    records = epic_calls(b, 'record')
    assert len(records) == 1 and records[0][:4] == ('epic.sh', 'record', '1', '12'), b.calls
    assert records[0][5:] == ('--expect-rev', '2'), records
    assert b.records == [{'pr': 34, 'merge_commit': MERGE_COMMIT, 'built': 'A typo fix in the README.',
                          'decisions': [], 'departures': [], 'intent': None}], b.records
    parses = [c for c in b.calls if c[0] == 'parse-report.sh']
    assert parses and parses[0][1:5] == ('--role', 'architect', '--mode', 'record'), parses
    assert any('## Status\nno_change' in c for c in b.comments()), 'the driver posts the accepted report'
    assert ('worktree.sh', 'remove', '12', b.record_path) in b.calls, b.calls
    assert not [c for c in b.calls if c[:2] == ('premise.sh', 'clear')], b.calls
    assert not epic_calls(b, 'fail'), b.calls
    assert_card_untouched(b)
    assert not os.path.exists(out)
    assert 12 not in b.state.active


def test_a_revised_design_is_passed_as_a_file(base):
    b = record_board(base)
    b.plans(record_plan('architect-recorded', write_to={'label': DESIGN_OUT, 'text': '# Calculator design v3\n'}))
    started = begin_record(b)
    out = design_out_of(b)
    finish_all(b, started)
    records = epic_calls(b, 'record')
    assert len(records) == 1 and records[0][5:] == ('--expect-rev', '2', '--design-file', out), records
    assert b.designs == ['# Calculator design v3\n'], b.designs
    assert b.records[0]['decisions'] == ['ids are allocated under a lock', 'complete is derived, never stored']
    assert not os.path.exists(out), 'the driver deletes design_out when the action ends'


def test_revised_without_a_design_file_is_a_failure(base):
    b = record_board(base)
    b.plans(record_plan('architect-recorded'))
    finish_all(b, begin_record(b))
    assert not epic_calls(b, 'record'), b.calls
    assert ('epic.sh', 'fail', '1', '12') in b.calls, b.calls
    assert ('worktree.sh', 'remove', '12', b.record_path) in b.calls, b.calls
    assert_card_untouched(b)


def test_affected_siblings_lose_their_stamp(base):
    b = record_board(base)
    report = _record_report('architect-recorded', ('revised', 'C12, #14'), ('unchanged', 'C14, #99'))
    b.plans(record_plan(report))
    finish_all(b, begin_record(b))
    clears = [c for c in b.calls if c[:2] == ('premise.sh', 'clear')]
    assert clears == [('premise.sh', 'clear', '14')], b.calls
    assert b.card(14).get('premise') is None and b.card(14).get('premise_recheck') is True, b.card(14)
    events = epic_events(b)
    assert 'E1: C14 will be checked before it starts' in events, events
    ignored = [e for e in events if '99' in e]
    assert len(ignored) == 1, events
    assert len(epic_calls(b, 'record')) == 1, b.calls


def test_a_closed_pull_request_is_skipped_without_a_session(base):
    b = record_board(base)
    b.pr_state = 'CLOSED'
    started = begin_record(b)
    assert started.kind == 'done', started
    assert b.records == [{'skipped': 'pull request was closed without merging', 'pr': 34}], b.records
    assert not b.fake_calls(), 'no session'
    assert not [c for c in b.calls if c[:2] == ('worktree.sh', 'epic')], b.calls
    assert_card_untouched(b)


def test_an_unreadable_pull_request_writes_nothing(base):
    for i, result in enumerate((fail_with('gh: HTTP 502'), 'OPEN')):
        sub = Path(base) / str(i)
        sub.mkdir()
        b = record_board(sub)
        if result == 'OPEN':
            b.pr_state = 'OPEN'
        else:
            b.gh_result = result
        started = begin_record(b)
        assert started.kind == 'done', started
        assert not epic_calls(b), b.calls
        assert not b.fake_calls(), 'no session'
        assert len(epic_events(b)) == 1, list(b.state.events)
        assert not [e for e in b.state.events if e['type'] == 'action_failed'], list(b.state.events)
        assert_card_untouched(b)


def test_a_failed_record_counts_on_the_epic_not_the_card(base):
    b = record_board(base)
    b.plans(record_plan(''), record_plan(''))
    outcome = finish_all(b, begin_record(b))
    assert outcome.progressed is False, outcome
    assert epic_calls(b, 'fail') == [('epic.sh', 'fail', '1', '12')], b.calls
    assert not epic_calls(b, 'record'), b.calls
    assert ('worktree.sh', 'remove', '12', b.record_path) in b.calls, b.calls
    assert_card_untouched(b)
    assert not b.note().get('action_failures')


def test_the_third_failure_writes_unrecorded(base):
    b = record_board(base)
    b.fail_count = '3'
    b.plans(record_plan(''), record_plan(''))
    finish_all(b, begin_record(b))
    assert b.records == [{'unrecorded': True, 'pr': 34}], b.records
    assert_card_untouched(b)


def test_a_stale_revision_is_a_failure(base):
    b = record_board(base)
    b.record_rc = 4
    b.plans(record_plan('architect-no-change'))
    finish_all(b, begin_record(b))
    assert epic_calls(b, 'fail') == [('epic.sh', 'fail', '1', '12')], b.calls
    assert ('worktree.sh', 'remove', '12', b.record_path) in b.calls, b.calls
    assert_card_untouched(b)


def test_a_failed_epic_checkout_counts_on_the_epic(base):
    b = record_board(base)
    b.stubs['worktree.sh'] = lambda *a: fail_with('cannot add the epic worktree') if a[0] == 'epic' else ok()
    started = begin_record(b)
    assert started.kind == 'done', started
    assert epic_calls(b, 'fail') == [('epic.sh', 'fail', '1', '12')], b.calls
    assert not b.fake_calls(), 'no session'
    assert_card_untouched(b)


def test_a_record_epic_row_without_a_valid_epic_starts_nothing(base):
    b = record_board(base)
    started = begin_record(b, epic='1')
    assert started.kind == 'done' and not b.fake_calls(), started
    assert not epic_calls(b) and not b.gh_calls, (b.calls, b.gh_calls)
    assert_card_untouched(b)


FOLLOWUP_RECORD = _record_report('architect-no-change', ('Recorded the merge of C12.\n',), (
    'Recorded the merge of C12.\nOut of scope:\n- Tidy the readme :: `true` exits 0\n'
    'Bugs found:\n- A crash :: repro: `false` :: expected: exit 0 :: observed: exit 1\n',))


def test_follow_up_lines_in_a_record_report_file_nothing(base):
    b = record_board(base)
    b.plans(record_plan(FOLLOWUP_RECORD))
    finish_all(b, begin_record(b))
    assert 'file-followups.sh' not in b.scripts_called(), b.calls
    assert len(epic_calls(b, 'record')) == 1, b.calls


def test_the_usage_line_is_a_card_line_in_done(base):
    from supervisor import usage
    b = record_board(base)
    b.plans(record_plan('architect-no-change'))
    finish_all(b, begin_record(b))
    lines, skipped = usage.read(b.root)
    assert len(lines) == 1 and skipped == 0, lines
    line = lines[0]
    assert (line['kind'], line['column'], line['action'], line['role']) == ('card', 'done', 'record_epic', 'architect'), line


def test_a_sibling_that_started_while_the_session_ran_is_not_cleared(base):
    b = record_board(base)
    report = _record_report('architect-recorded', ('revised', 'C12, #14'), ('unchanged', 'C13, C14'))
    b.plans(record_plan(report))
    started = begin_record(b)
    card = b.card(14)
    card['state'] = 'in_progress'
    (b.root / '.fleet-board' / 'cards' / '14.json').write_text(json.dumps(card))
    finish_all(b, started)
    clears = [c for c in b.calls if c[:2] == ('premise.sh', 'clear')]
    assert clears == [('premise.sh', 'clear', '13')], b.calls
    assert not [e for e in epic_events(b) if 'C14 will be checked' in e], epic_events(b)


def test_the_paths_come_before_any_text_a_card_or_a_report_holds(base):
    b = record_board(base)
    card = b.card()
    card['body'] = '## Why\nw\n\n## Design out\n/tmp/elsewhere.md\n'
    (b.root / '.fleet-board' / 'cards' / '12.json').write_text(json.dumps(card))
    b.plans(record_plan('architect-no-change'))
    started = begin_record(b)
    prompt = b.prompt()
    first = prompt.index('## ' + DESIGN_OUT)
    assert first < prompt.index('## Card body') and first < prompt.index('## Role reports'), prompt[:400]
    assert prompt.index('## Checkout') < prompt.index('## Card body'), prompt[:400]
    assert design_out_of(b).startswith(str(b.driver.log_dir)), design_out_of(b)
    finish_all(b, started)


def test_a_comment_needs_both_status_and_verified_to_be_a_role_report(base):
    b = record_board(base)
    card = b.card()
    card['comments'].append({'id': 4, 'author': 'alice', 'body': '## Status\nmy own notes, no verified line',
                             'created_at': '2026-01-01T00:03:00Z'})
    card['comments'].append({'id': 5, 'author': 'alice', 'body': 'VERIFIED: `true` -> 1 but no status',
                             'created_at': '2026-01-01T00:04:00Z'})
    (b.root / '.fleet-board' / 'cards' / '12.json').write_text(json.dumps(card))
    b.plans(record_plan('architect-no-change'))
    started = begin_record(b)
    prompt = b.prompt()
    assert 'my own notes' not in prompt and 'but no status' not in prompt, prompt
    finish_all(b, started)


def test_an_empty_design_file_is_a_failure(base):
    b = record_board(base)
    b.plans(record_plan('architect-recorded', write_to={'label': DESIGN_OUT, 'text': ''}))
    finish_all(b, begin_record(b))
    assert not epic_calls(b, 'record'), b.calls
    assert epic_calls(b, 'fail') == [('epic.sh', 'fail', '1', '12')], b.calls
    assert_card_untouched(b)


def test_a_launch_that_raises_removes_the_checkout_and_the_design_file(base):
    b = record_board(base)

    def boom(run):
        raise RuntimeError('launch broke')

    b.driver._launch = boom
    try:
        begin_record(b)
        raise AssertionError('the exception reaches the loop')
    except RuntimeError:
        pass
    assert ('worktree.sh', 'remove', '12', b.record_path) in b.calls, b.calls
    out_dir = b.driver.log_dir / 'epic-record'
    assert not out_dir.exists() or not list(out_dir.iterdir()), list(out_dir.iterdir())
    assert_card_untouched(b)


def test_a_tripped_guard_pauses_without_writing_the_card(base):
    b = record_board(base)
    b.plans(record_plan('architect-no-change', sleep=1))
    started = begin_record(b)
    with open(str(b.root / '.fleet-board.yml'), 'a') as f:
        f.write('# changed by the session\n')
    finish_all(b, started)
    assert b.state.mode == 'paused' and 'architect session changed .fleet-board.yml' in b.state.pause_reason, \
        b.state.pause_reason
    assert not epic_calls(b, 'record'), b.calls
    assert ('worktree.sh', 'remove', '12', b.record_path) in b.calls, b.calls
    assert_card_untouched(b)


def test_the_driver_may_run_the_epic_script_with_its_two_flags(base):
    assert 'epic.sh' in scripts.ALLOWED
    assert {'--design-file', '--expect-rev'} <= driver._FLAGS
    assert driver._ROLE_OF['record_epic'] == 'architect' and 'record_epic' in driver.ROLE_ACTIONS


# --- Task 7: the epic reaches the premise check and the roles -------------------------------------------------------

EPIC_VIEW = {
    'id': 1, 'title': 'Calculator', 'intent': 'A calculator for the toy app.\n', 'state': 'open',
    'design': '# Calculator design\nEvery operation is a pure function.\n', 'design_rev': 2, 'attention': [],
    'log': [{'card': 7, 'pr': 5, 'merge_commit': 'f' * 40, 'at': '2026-01-01T00:00:00Z', 'built': 'The add operation.',
             'decisions': ['numbers are integers'], 'departures': ['no floats yet'], 'design_rev': 2}],
    'children': []}
# the text of the section (the file a provider script is given); the prompt puts it under '## Epic'
EPIC_TEXT = ('E1: Calculator\n\n### Intent\nA calculator for the toy app.\n\n'
             '### Design (revision 2)\n# Calculator design\nEvery operation is a pure function.')
EPIC_SECTION = '## Epic\n' + EPIC_TEXT
EPIC_LOG = '\n\n### As-built log\nC7: The add operation.\n  - decision: numbers are integers\n  - departure: no floats yet'


def child_of_epic(b, epic=1, read=None):
    """Card 12 is a child of E<epic>. epic.sh is a fake: `read` prints EPIC_VIEW, or gives `read` when one is passed."""
    card = b.card()
    card['epic'] = epic
    (b.root / '.fleet-board' / 'cards' / '12.json').write_text(json.dumps(card))
    b.stubs['epic.sh'] = lambda *a: ((read or ok(json.dumps(EPIC_VIEW) + '\n')) if a[0] == 'read'
                                     else fail_with('unexpected epic.sh call', 2))


def test_an_implementor_prompt_for_a_child_carries_the_epic(base):
    b = board_for(base)
    child_of_epic(b)
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    assert started.kind == 'session' and started.action.role == 'implementor', started
    prompt = b.prompt()
    # the last section: the intent and the design are Markdown that may hold any heading
    assert prompt.endswith(EPIC_SECTION + '\n'), prompt
    assert 'The add operation.' not in prompt and 'As-built log' not in prompt, prompt
    assert epic_calls(b) == [('epic.sh', 'read', '1')], b.calls
    assert not epic_events(b), b.state.events
    wait_for(started)


def test_a_reviewer_and_a_fixer_prompt_carry_the_epic(base):
    b = board_for(base, 'in_review')
    child_of_epic(b)
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    started = begin(b, 'review', state='in_review', round=1)
    assert started.kind == 'session' and started.action.role == 'reviewer', started
    prompt = b.prompt()
    assert prompt.endswith(EPIC_SECTION + '\n') and 'As-built log' not in prompt, prompt
    assert epic_calls(b) == [('epic.sh', 'read', '1')], b.calls
    wait_for(started)
    sub = Path(base) / 'fix'
    sub.mkdir()
    b = board_for(sub, 'in_review')
    child_of_epic(b)
    seed_fix(b)
    b.plans({'report': 'fixer-ok'})
    started = begin(b, 'fix', state='in_review', round=1)
    assert started.kind == 'session' and started.action.role == 'fixer', started
    prompt = b.prompt()
    assert prompt.endswith(EPIC_SECTION + '\n') and 'As-built log' not in prompt, prompt
    assert epic_calls(b) == [('epic.sh', 'read', '1')], b.calls
    wait_for(started)


def test_the_checker_prompt_also_carries_the_as_built_log(base):
    b = premise_board(base)
    child_of_epic(b)
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    assert started.kind == 'session' and started.action.role == 'checker', started
    prompt = b.prompt()
    assert prompt.endswith(EPIC_SECTION + EPIC_LOG + '\n'), prompt
    assert CHECK_PROMPT.read_text() in prompt, prompt
    assert epic_calls(b) == [('epic.sh', 'read', '1')], b.calls
    finish_all(b, started)


def test_a_card_without_an_epic_has_no_epic_section(base):
    b = board_for(base)
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    b.stubs['epic.sh'] = fail_with('unexpected epic.sh call', 2)
    started = begin(b, 'start')
    assert started.kind == 'session', started
    assert '\n## Epic\n' not in b.prompt() and not epic_calls(b), (b.prompt(), b.calls)
    wait_for(started)
    sub = Path(base) / 'check'
    sub.mkdir()
    b = premise_board(sub)
    b.stubs['epic.sh'] = fail_with('unexpected epic.sh call', 2)
    b.plans(check_plan('checker-go'))
    started = begin_check(b)
    assert started.kind == 'session', started
    assert '\n## Epic\n' not in b.prompt() and not epic_calls(b), (b.prompt(), b.calls)
    finish_all(b, started)


def test_an_unreadable_epic_gives_no_section_and_one_event(base):
    for name, read in (('absent', fail_with('epic E9 does not exist', 3)), ('no-revision', ok('{"id": 9}\n')),
                       ('bool-revision', ok('{"id": 9, "design_rev": true}\n')),
                       ('failed-with-a-view', fail_with('', 1)._replace(stdout=json.dumps(EPIC_VIEW)))):
        sub = Path(base) / name
        sub.mkdir()
        b = board_for(sub)
        child_of_epic(b, epic=9, read=read)
        b.stubs['worktree.sh'] = ok(b.worktree + '\n')
        started = begin(b, 'start')
        assert started.kind == 'session', (name, started)
        assert '\n## Epic\n' not in b.prompt(), (name, b.prompt())
        assert epic_events(b) == ['E9 could not be read for C12'], (name, b.state.events)
        assert b.card()['state'] == 'in_progress', name
        wait_for(started)


def test_an_epic_with_no_design_yet_still_gives_a_section(base):
    # epic.sh create without a design file gives design_rev 0 and an empty design: the default state of an epic
    b = board_for(base)
    view = dict(EPIC_VIEW, title='Calculator\nsecond line', intent='', design='', design_rev=0, log=[])
    child_of_epic(b, read=ok(json.dumps(view) + '\n'))
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    assert started.kind == 'session', started
    want = '## Epic\nE1: Calculator\n\n### Intent\nnone\n\n### Design (revision 0)\nnone\n'
    assert b.prompt().endswith(want), b.prompt()
    assert not epic_events(b), b.state.events
    wait_for(started)


def child_with_samples(b, samples, listed=True, on_disk=True):
    """Card 12 is a child of E1 and names `samples`. The epic's read lists them when `listed`; their files exist under
    the epic's folder when `on_disk`. Returns {sid: the sample's absolute path}."""
    paths = {}
    view_samples = []
    for sid in samples:
        folder = b.root / '.fleet-board' / 'epics' / '1' / 'samples' / sid
        if on_disk:
            folder.mkdir(parents=True)
            (folder / 'index.html').write_text('<html></html>')
        paths[sid] = str(folder / 'index.html')
        view_samples.append({'sid': sid, 'title': 'Layout ' + sid, 'kind': 'html', 'made_at': '2026-01-01T00:00:00Z', 'head': None})
    view = dict(EPIC_VIEW, samples=view_samples if listed else [])
    child_of_epic(b, read=ok(json.dumps(view) + '\n'))
    card = b.card()
    card['samples'] = list(samples)
    (b.root / '.fleet-board' / 'cards' / '12.json').write_text(json.dumps(card))
    return paths


def samples_line(prompt, sid):
    """The prompt's Samples line for `sid`: its title and path, or None."""
    for line in prompt.splitlines():
        if line.startswith('- Layout %s: ' % sid):
            return line
    return None


def test_an_implementor_prompt_for_a_card_with_one_sample_holds_a_samples_line(base):
    b = board_for(base)
    paths = child_with_samples(b, ['s1'])
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    assert started.kind == 'session' and started.action.role == 'implementor', started
    prompt = b.prompt()
    assert '\n### Samples\n' in prompt, prompt
    line = samples_line(prompt, 's1')
    assert line is not None, prompt
    path = line.split(': ', 1)[1]
    assert path == paths['s1'] and Path(path).is_absolute() and Path(path).exists(), (line, paths)
    assert not epic_events(b), b.state.events
    wait_for(started)


def test_a_reviewer_prompt_for_the_same_card_holds_the_same_line(base):
    b = board_for(base, 'in_review')
    paths = child_with_samples(b, ['s1'])
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    worktree_ok(b)
    b.gh_result = ok('diff --git a/x b/x\n+line\n')
    b.plans({'report': 'reviewer-findings'})
    started = begin(b, 'review', state='in_review', round=1)
    assert started.kind == 'session' and started.action.role == 'reviewer', started
    line = samples_line(b.prompt(), 's1')
    assert line == '- Layout s1: ' + paths['s1'], (line, b.prompt())
    wait_for(started)


def test_a_card_whose_sample_folder_was_removed_gets_no_line_and_one_event(base):
    for name, listed, on_disk in (('unlisted', False, False), ('listed-no-file', True, False)):
        sub = Path(base) / name
        sub.mkdir()
        b = board_for(sub)
        child_with_samples(b, ['s1'], listed=listed, on_disk=on_disk)
        b.stubs['worktree.sh'] = ok(b.worktree + '\n')
        started = begin(b, 'start')
        assert started.kind == 'session', (name, started)
        assert 'Samples' not in b.prompt() and samples_line(b.prompt(), 's1') is None, (name, b.prompt())
        assert epic_events(b) == ['sample s1 of E1 no longer exists for C12'], (name, b.state.events)
        wait_for(started)


def test_a_card_with_an_epic_and_no_samples_has_no_samples_heading(base):
    b = board_for(base)
    child_of_epic(b)
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'start')
    assert started.kind == 'session', started
    assert b.prompt().endswith(EPIC_SECTION + '\n') and 'Samples' not in b.prompt(), b.prompt()
    wait_for(started)


def test_a_continued_implementor_and_a_drafting_checker_carry_the_epic(base):
    b = board_for(base, 'in_progress')
    child_of_epic(b)
    b.put_note({'implementor_attempts': 1, 'branch': BRANCH, 'worktree': b.worktree, 'round': 0})
    b.stubs['worktree.sh'] = ok(b.worktree + '\n')
    started = begin(b, 'continue_implementor', state='in_progress')
    assert started.kind == 'session' and started.action.role == 'implementor', started
    assert b.prompt().endswith(EPIC_SECTION + '\n'), b.prompt()
    wait_for(started)
    sub = Path(base) / 'draft'
    sub.mkdir()
    b = draft_board(sub)
    child_of_epic(b)
    b.plans(check_plan('checker-drafted'))
    started = begin_draft(b)
    assert started.kind == 'session' and started.action.role == 'checker', started
    assert b.prompt().endswith(EPIC_SECTION + EPIC_LOG + '\n'), b.prompt()
    finish_all(b, started)


def test_a_redispatched_role_keeps_the_epic_without_reading_it_again(base):
    b = board_for(base)
    child_of_epic(b)
    started = started_implementor(b, 'no-verified', more=[{'report': 'implementor-ok'}])
    outcome = run_role(b, started)
    assert outcome.redispatch is True, outcome
    b.driver.finish(started.action, wait_for(started))
    assert EPIC_SECTION in b.prompt(2), b.prompt(2)
    assert epic_calls(b) == [('epic.sh', 'read', '1')], b.calls


def test_an_evidence_reviewer_is_given_the_epic_as_a_file(base):
    b = board_for(base, 'in_review', config=EVIDENCE_CONFIG)
    child_of_epic(b)
    b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH, 'worktree': b.worktree})
    fake_plugin(b, 0, json.dumps({'status': 'posted', 'report_file': report_file(b, 'reviewer-ok'),
                                  'parsed': {}, 'provider': 'codex', 'model': 'gpt-5', 'sha': 'deadbee',
                                  'input_tokens': None, 'output_tokens': None, 'attempts': 1}))
    started = begin(b, 'review', state='in_review', round=1)
    assert started.kind == 'session' and started.action.provider == 'codex', started
    run_role(b, started)
    args = (b.fake / 'args.txt').read_text().split('\n')
    assert args[0] == '--epic-file' and args[2:6] == ['12', '34', '--round', '1'], args
    assert (b.fake / 'epic.txt').read_text() == EPIC_TEXT
    assert epic_calls(b) == [('epic.sh', 'read', '1')], b.calls


def test_a_stage_reviewer_is_not_given_the_epic(base):
    out = {'status': 'posted', 'report_file': None, 'parsed': {}, 'provider': 'codex', 'model': 'gpt-5',
           'input_tokens': 5, 'output_tokens': 6, 'attempts': 1}
    b, stage = provider_stage_board(base, 0, '')
    child_of_epic(b)
    out['report_file'] = report_file(b, 'stage-reviewer-findings')
    fake_plugin(b, 0, json.dumps(out))
    run_role(b, begin(b, 'review_stage', state='review_security', stage=stage, round=1))
    args = (b.fake / 'args.txt').read_text().split('\n')
    assert args[:4] == ['12', '34', '--stage', 'security'] and '--epic-file' not in args, args
    assert not epic_calls(b), b.calls


if __name__ == '__main__':
    base = sys.argv[1] if len(sys.argv) > 1 else tempfile.mkdtemp()
    names = sorted(n for n in dict(globals()) if n.startswith('test_'))
    # FLEET_TEST_ONLY=<name> runs that one test (commands.test_case); a name that matches nothing runs none
    only = os.environ.get('FLEET_TEST_ONLY')
    if only:
        names = [n for n in names if n == only]
        # Announce the filter, and fail when it selects nothing (as unittest does), so a stray variable never
        # makes the suite look green while running nothing
        sys.stderr.write('FLEET_TEST_ONLY=%s: %d test(s) selected\n' % (only, len(names)))
        if not names:
            sys.exit(5)
    failed = 0
    for name in names:
        sub = tempfile.mkdtemp(dir=base)
        try:
            globals()[name](sub)
            print('  ok   ' + name)
        except Exception as exc:  # noqa: BLE001
            failed += 1
            print('  FAIL %s: %r' % (name, exc))
    sys.exit(1 if failed else 0)
